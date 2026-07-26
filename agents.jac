"""The codegen agent graph: planner -> coder -> reviewer.

Each node is a `by llm()` function. The edges live in `main.sv.jac`, which walks
them one hop per request and writes an AgentRun + Step per hop, so the run shows
up on /graph and in every browser instead of being invisible control flow.

The planner and coder **stream**: `by llm(stream=True)` returns a generator of
token chunks, which the server forwards to the browser as SSE frames. That is
why both return `str` rather than a typed obj: byLLM only streams `str` returns,
and streaming is worth more than a schema here, because the compiler
(`jac check`) is the real validator downstream. The reviewer stays typed. It is
advisory, it runs only when a draft fails to compile, and nobody watches it.
"""

import os;
import subprocess;
import from jaclang.byllm.lib { Model }

# The guides that ship with the toolchain, used as the coder's reference. A
# general-purpose model writes fluent Python and near-miss Jac (it reaches for
# `walker pub`, `-->` to connect, Python lambdas), so the fix is not more
# prompt-scolding, it is handing it the actual language reference. `jac guide`
# is authoritative and versioned with the installed jaclang, so it cannot drift
# from the compiler the way a hand-written primer would.
glob PRIMER_GUIDES: list[str] = [
    "jac-core-cheatsheet",
    "jac-node-edge-patterns",
    "jac-walker-patterns",
    "jac-sv-endpoints"
];

def _load_primer() -> str {
    parts: list[str] = [];
    for name in PRIMER_GUIDES {
        try {
            done = subprocess.run(
                ["jac", "guide", name],
                capture_output=True,
                text=True,
                timeout=30
            );
            if done.returncode == 0 and done.stdout {
                parts.append("### " + name + chr(10) + done.stdout.strip());
            }
        } except Exception {
            ;
        }
    }
    return (chr(10) * 2).join(parts);
}

# Loaded once at import, which for the server means once at boot.
glob JAC_PRIMER: str = _load_primer();


def jac_primer() -> str {
    return JAC_PRIMER;
}

# Provider comes from the environment so the studio can be pointed at a
# different backend without touching the agent definitions.
glob coder_llm: Model = Model(
    model_name=os.getenv("VIBEGRAPH_MODEL", "openai/llm")
);

obj Review {
    has approved: bool,
        issues: list[str],
        code: str;
}

sem Review.approved = "True if the code is valid Jac that satisfies the request.";
sem Review.issues = "What is wrong. Empty when approved.";
sem Review.code = "The corrected COMPLETE file contents. When approved, return the code unchanged.";

# --- hop 1: planner, streams ----------------------------------------------

def plan_change(
    path: str,
    current: str,
    request: str,
    siblings: str,
    rules: str
) -> str by coder_llm(stream=True, temperature=0.2, max_tokens=600);

sem plan_change = """Think through how to change one file of a shared Jac web app, out loud.
Write it as a short reasoning pass a teammate can read while you work: one line on
what the file needs to become, then the concrete edits as numbered lines. Name the
Jac constructs you will use (node, edge, walker:pub, def:pub, has fields). Keep it
under 12 lines and do not write the implementation yet. Plan only for the named
file: other people own the sibling files.""";
sem plan_change.path = "The file this pane owns, e.g. 'api/feed.jac'.";
sem plan_change.current = "Current contents of the file. Empty if it does not exist yet.";
sem plan_change.request = "What the pane's owner asked for, in their words.";
sem plan_change.siblings = """The rest of the studio. Three parts, all of which matter:
first, any agents running RIGHT NOW in other panes, with the instruction they were
given and their plan so far; second, what each other pane has already declared;
third, the names that are therefore taken.

You are one of several people building one app at the same time. If another agent
is already mid-run on the thing you need, do not declare it a second time: say in
your plan that you will import it from their file. Redeclaring a name that another
pane owns means one of the two is silently dropped when the app is assembled. Never
edit another pane; you only control your own file.

Importing another pane's type binds you to the fields it actually has, which are
listed for you. You cannot add a field to someone else's type from your file. If
your task needs a field their type does not have, do NOT import it and use the
missing field anyway: that fails to compile. Either declare your own type with a
name nobody has taken and put the field there, or restrict yourself to the fields
that exist. Say which of the two you chose, and why, in your plan.""";
sem plan_change.rules = """The authoritative Jac language reference, taken from the installed toolchain.
Jac is not Python and not JSX. Follow this reference exactly and prefer it over any
habit from another language: it describes the compiler that will reject your output.""";

# --- hop 2: coder, streams ------------------------------------------------

def write_code(
    path: str,
    current: str,
    request: str,
    plan: str,
    siblings: str,
    rules: str
) -> str by coder_llm(stream=True, temperature=0.2, max_tokens=4000);

sem write_code = """Write the complete new contents of one Jac file, following the plan.
Output ONLY the file contents: no markdown fences, no commentary before or after,
no '...rest unchanged' abbreviations. The string you return replaces the file
verbatim.

This file is assembled into a running server, so anything callable over HTTP is
spawned on root: a `walker:pub` must therefore have `can <name> with Root entry`,
never `with SomeNode entry`, or it never fires. Inputs arrive as `has` fields on
the walker (`has action: str;`) and are read as `self.action`, not invented inline.
Report real values with `report`, and create nodes with `here ++> Node(...)`.

Imports have two forms and only one of them takes a semicolon:
    import from models { Snip, Click }      <- selective import, NO semicolon
    import time;                            <- plain module import, semicolon
Writing `import from models { Snip };` is a compile error (E0030, unexpected
semicolon at module level). This matters because importing a name another pane
owns is how you avoid redeclaring it.""";
sem write_code.path = "The file being written.";
sem write_code.current = "Current contents, to edit rather than replace wholesale where sensible.";
sem write_code.request = "What the owner asked for, in their words.";
sem write_code.plan = "The planner's reasoning, read back off the graph.";
sem write_code.siblings = """The rest of the studio: agents running right now with their instructions, what
each other pane has declared, and the names already taken. Import from them rather
than duplicating their definitions, and remember `import from mod { Name }` takes
no trailing semicolon.""";
sem write_code.rules = """The authoritative Jac language reference, taken from the installed toolchain.
Jac is not Python and not JSX. Follow this reference exactly and prefer it over any
habit from another language: it describes the compiler that will reject your output.""";

# --- hop 3: reviewer, typed, runs only when a draft fails to compile -------

def review_code(path: str, code: str, request: str, rules: str) -> Review by coder_llm(temperature=0.0, max_tokens=4000);

sem review_code = """Review generated Jac that failed to compile and return a corrected version.
Reject Python-isms (missing semicolons, `def` where `can` is required, Python lambdas,
colons instead of braces) and JSX-isms.""";
sem review_code.path = "The file being reviewed.";
sem review_code.code = "The candidate file contents.";
sem review_code.request = "What the owner originally asked for.";
sem review_code.rules = """The authoritative Jac language reference. Check the code against this, not
against your recollection of Jac. If the reference shows a form the code already uses,
that form is correct: do not "fix" it.""";

# --- the arbiter: only runs when two panes claim the same name --------------

obj Verdict {
    has winner: str,
        reason: str,
        loser_fix: str;
}

sem Verdict.winner = "The exact path of the pane that should keep the declaration, copied verbatim from the candidates.";
sem Verdict.reason = "One sentence a teammate can read, saying why that pane is the right owner.";
sem Verdict.loser_fix = "A single instruction, addressed to the other pane's agent, telling it to stop declaring the name and import it from the winning pane instead. Name both the symbol and the winning file.";

def arbitrate(name: str, kind: str, candidates: str, rules: str) -> Verdict by coder_llm(temperature=0.0, max_tokens=900);

sem arbitrate = """Two people's agents independently declared the same name in different files of
one shared Jac app, so one of them has to give it up: if both survive, the
assembled app imports one and silently drops the other.

Decide which file should own the declaration. Prefer the file where it belongs by
responsibility (data models with the models, endpoints with the API surface, the
file whose other declarations depend on it), not merely the one that got there
first. Then write the instruction the losing pane's agent will act on, which must
tell it to import the name from the winner rather than declare its own.""";
sem arbitrate.name = "The contested name.";
sem arbitrate.kind = "What kind of declaration it is (node, edge, walker:pub, def:pub).";
sem arbitrate.candidates = "Each contesting pane: its path, its owner, how it declares the name, and the rest of what that file declares.";
sem arbitrate.rules = "The authoritative Jac language reference, for judging which form is correct.";

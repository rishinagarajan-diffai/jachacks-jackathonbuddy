# vibegraph

Multiplayer vibecoding. Several people, each with their own AI agent, build one
Jac app on a shared canvas, and watch it boot.

```bash
cat > .env <<'ENV'                       # optional: everything but codegen works without it
OPENAI_API_BASE=https://your-openai-compatible-host/v1
OPENAI_API_KEY=unused
VIBEGRAPH_MODEL=openai/llm
ENV
jac install
./run.sh
```

Then open **http://localhost:8080** in two or three browser tabs, join with
different handles, and claim a file each.

## The loop

1. **Join**: pick a handle. You appear in everyone's presence bar.
2. **+ pane**: claim a file (`api/feed.jac`). One owner per file; nobody else
   can prompt or edit it while you hold it.
3. **Ship**: describe the change in plain English. The planner's reasoning
   streams into the pane token by token, then the coder types the file into the
   editor in front of you, then `jac check` runs. Each hop shows live elapsed
   time and token count. `[dry run]` walks the same traversal with canned
   outputs and no API key.
4. **Assemble & run**: every pane is written to `preview/`, an entry module is
   generated to wire them together, and the assembled app boots on `:8001` in
   the right-hand iframe.

## Why Jac

Four things this would otherwise need a backend for, that are language features here:

**The graph is the shared state.** One `Studio` hangs off the anonymous root.
Every `walker:pub` call from every browser lands on that same graph and persists
to `.jac/data` automatically: no Postgres, no ORM, no migrations, and no CRDT
library, because conflicts are prevented by ownership rather than merged after
the fact.

```
root --> Studio
Studio -:Holds:->   Pane      (one file, one owner)
Studio -:Present:-> Member    (a human in the room)
Pane   -:History:-> Revision  (append-only, every prompt kept)
Pane   -:Ran:->     AgentRun  (one per prompt)
AgentRun -:Did:->   Step      (planner, coder, reviewer)
```

**Walkers are the multiplayer operations.** `Join`, `Claim`, `Prompt`, `Edit`,
`Release`, `Assemble`: each user action is one walker traversing shared state.
Ordering is the graph's problem, not ours. `Studio.version` is the poll cursor:
the UI asks for a snapshot and repaints when the number moves.

**`by llm()` is the codegen.** No SDK plumbing, no prompt-string assembly, no
JSON parsing. The model call *is* the function body, and the return type *is*
the schema:

```jac
def write_code(path: str, current: str, plan: Plan, siblings: str) -> CodeOut
    by coder_llm(temperature=0.2, max_tokens=4000);
```

**The agent graph.** `agents.jac` is three nodes (planner, coder, reviewer)
with one loop-back edge when the reviewer rejects. Nodes, edges, and state, as
in the graph-engineering framing: the reviewer exists because a graph of weak
nodes is just slop produced in parallel, and an LLM writing an unfamiliar
language needs a second pass.

## How agents avoid stepping on each other

Three mechanisms, in increasing order of how much they actually help:

**1. Ownership locks.** A `Pane` is one file with one owner. Nobody else can
prompt or edit it while you hold it. This is mutual exclusion, and it only covers
the same-file case.

**2. A shared symbol registry.** Every time a pane's code changes, its
declarations are parsed into `Symbol` nodes hanging off the `Pane`
(`Pane -:Declares:-> Symbol`). Each agent's prompt then carries the real
interfaces of every other pane, who owns them, and whether an agent is editing
one right now:

```
models.jac  (owner: rishi)
    node Snip: slug, url, hits, created, tags, last_hit
    edge Owns: Snip --> Snip
    def:pub snip_count() -> dict
api.jac  (owner: mishi)  [an agent is editing this file RIGHT NOW, stage coder:
                          its interface may change under you]
    def:pub ping() -> dict
    ...

These names are already declared by the panes above. Do NOT redeclare any of
them: importing is correct, redeclaring collides and one of the two will be
silently dropped when the app is assembled. Snip, Owns, snip_count, ping, ...
```

Before this, the only cross-agent context was each sibling's declaration lines
truncated to 80 characters, with no field names. That failed twice, both observed
live: a pane asked for a feed of `{title, url}` reused a sibling's `Snip` node
(whose fields were never in the digest), compiled, and died on the first call
with `'Snip' object has no attribute 'title'`. See `GET /function/agent_context`
to print what any pane's agent is told.

**3. Collision detection, because the first two are not enough.** Two owners
independently declared `def:pub health()`. Assemble imported both, the second
shadowed the first, and one owner's endpoint was replaced by the other's with no
warning anywhere. Now:

- the studio shows a red bar naming both offenders and what will happen;
- `Assemble` reports collisions in its result;
- the generated entry module gives the name to the **first** declarer and writes
  the loss into the file as a comment
  (`# probe.jac: health already exported by an earlier pane, not imported here`),
  so resolution is deterministic and visible instead of import-order luck.

The registry is a real improvement and still not a guarantee. Measured on the
prompt that previously produced the `Snip` bug, the agent now names the sibling
and its owner in its plan, but it still tried to delegate to that sibling's
walker and wrote code that failed `jac check`. The gate excluded it and the
collision detector flagged the duplicate name. That is the design working as
intended: layered checks, each catching what the previous one missed, with
humans told plainly when something is wrong.

## Watching the model work

The owner of a pane sees the model think and type, the way a coding agent in a
terminal does: the planner's reasoning streams into a block under the pane, the
coder's output streams into the editor, and each hop reports live elapsed time
and token count.

Getting there ran into two constraints that shape the design, both measured
rather than assumed:

1. **A walker cannot stream.** Its writes commit as one transaction and it
   answers with a single JSON envelope.
2. **A streaming endpoint cannot touch the graph.** A `def:pub` returning a
   `Generator` is Jac's SSE shape, but while that generator is being iterated
   there is no graph context: `root` is the null anchor (`0000...`) with zero
   reachable nodes. It can only read the graph in its *outer* body, before
   handing back the generator.

So a streamed hop is two phases. `stream_hop` resolves the pane, run, plan and
primer up front (in context), then streams model tokens with no graph access at
all; the browser posts the accumulated text back to `CommitHop`, an ordinary
walker that persists it in a real transaction. The model runs exactly once. If
the browser disconnects mid-stream nothing commits and the hop is simply retried,
because `_next_stage` reads the graph rather than any client state.

The browser also passes the hop's elapsed time to `CommitHop`: the tokens were
timed client-side, so without it the trace would report the commit latency and
claim a 20 second hop took 1ms.

Non-streaming clients (`demo.py`, curl) still use `Advance`, which runs the whole
hop server-side. Both paths share the same reviewer logic.

## Watching the agents work

The agent run is graph data, not control flow, so there are two places to see it:

- **In the studio**, under the pane that is running: a live trace of the three
  hops with per-hop timing, visible to every browser, not just the owner's.
- **On `http://localhost:8000/graph`**, Jac's built-in visualizer: `AgentRun`
  and `Step` nodes appear off the `Pane` while the run is in flight, and stay
  afterwards as a record of what each hop produced.

The reason each hop is a separate `Advance` spawn rather than one server-side
loop: **a walker's writes commit as a single transaction.** An orchestrator that
made all three model calls inside one walker would hide every intermediate step
from the rest of the studio until the whole run finished (measured: the studio
version jumped 79 to 87 in one tick, with no observable states in between). One
hop per spawn means each `Step` commits and the room sees it land.

`Advance` is idempotent per hop: it reads the run off the graph, works out which
role has no closed `Step` yet, does that one, and reports `done` when the
reviewer has finished. The client just keeps calling it.

## Layout

| File | What it is |
|---|---|
| `main.sv.jac` | Graph schema + every walker. The whole backend. |
| `agents.jac` | The three agent nodes as `by llm()` functions. The edges live in `Advance`. |
| `demo.py` | Seeds a realistic session so the graph populates without an API key. |
| `ui/index.html` | The studio. Hand-rolled, zero dependencies, no build step. |
| `preview/` | Scratch. `Assemble` overwrites this with the panes and reboots it. |
| `run.sh` | Boots all three processes. |

Three ports: **8000** the shared-state API, **8080** the studio UI, **8001** the
app being built.

## Model backend

The agents go through byLLM, so the provider is one environment variable rather
than a code change. `agents.jac` reads `VIBEGRAPH_MODEL` (default `openai/llm`)
and litellm picks up `OPENAI_API_BASE` / `OPENAI_API_KEY` from `.env`, so any
OpenAI-compatible endpoint works. For Anthropic instead, set
`VIBEGRAPH_MODEL=claude-opus-5` and `ANTHROPIC_API_KEY`.

Typed returns (`-> Plan`, `-> CodeOut`, `-> Review`) need the endpoint to honor
`response_format: json_schema`, which vLLM-backed servers do. A backend without
it will still run, but byLLM has to retry on malformed output.

### Teaching the model Jac

A general-purpose model writes fluent Python and near-miss Jac: it reaches for
`walker pub`, `-->` to connect, Python lambdas, and `def` where `can` is required.
Prompt-scolding does not fix that, and neither does an LLM reviewer, since the
reviewer is the same weak source (measured: it "corrected" a valid `walker:pub`
into an invalid `walker pub` and invented a dozen semicolon errors).

Two things fixed it, and both are in `agents.jac`:

1. **Hand it the real reference.** `jac_primer()` shells out to `jac guide` for
   `jac-core-cheatsheet`, `jac-node-edge-patterns`, `jac-walker-patterns` and
   `jac-sv-endpoints` at boot (about 8k tokens) and passes it to the coder and
   reviewer as the `rules` parameter. It is versioned with the installed
   toolchain, so unlike a hand-written primer it cannot drift from the compiler.
2. **Tell it where the code runs.** Anything reachable over HTTP is spawned on
   root, so a `walker:pub` needs `can <name> with Root entry`; inputs are `has`
   fields read via `self`. Without that line the output compiled but did nothing,
   because the ability was keyed to a node type the walker never visited.

Measured on the same prompt ("add a node AuditEntry and a walker:pub log_action
that creates one off root and reports how many exist"):

| Setup | Result |
|---|---|
| No primer | 15 compile errors, reviewer made it worse, excluded from assemble, 124s |
| Primer | `jac check` clean on the first draft, 56s, but the walker never fired |
| Primer + spawn-on-root rule | clean and correct: returns 1, 2, 3 across three calls, 56s |

The model is not the bottleneck; its knowledge of a niche language is. If you
point `VIBEGRAPH_MODEL` at a model that already knows Jac, the primer is
harmless (it costs input tokens and nothing else).

## Notes and sharp edges

- **`jac check .` is the verification step**: there is no test suite.
- **Panes are API endpoints**, so the preview surface is the assembled app's
  Swagger page. A pane exporting `def:pub feed()` shows up as `POST /function/feed`.
- **An endpoint only registers if the entry module names it.** `Assemble`
  generates `preview/main.jac` with `import from api.feed { feed }` for exactly
  this reason: a bare `import api.feed;` compiles and silently 405s.
- **Claim a pane called `main.jac`** to take over the generated entry module
  yourself; `Assemble` then stops generating it.
- **Editing a node schema invalidates persisted data.** After changing a `node`
  in `main.sv.jac`, `rm -rf .jac/data` or the server 500s on stale anchors.
- **`jac check` is a syntax and type gate, not a correctness proof.** A generated
  pane can compile and still fail at runtime: one asked for a feed of
  `{title, url}` and reused a sibling's `Snip` node, which has no `title`, so it
  passed the gate and then raised `'Snip' object has no attribute 'title'` on
  the first call. Cross-pane semantics are still on the humans.
- **Polling repaints preserve what you are typing.** Prompt boxes, unsaved pane
  edits and the caret survive a repaint; without that the 1.5s poll silently ate
  half-typed input (it did, until it was fixed).
- **No auth.** Handles are self-asserted and every walker is `:pub`, so the
  anonymous shared graph is the studio. Fine for a room of people at a
  hackathon table; not a security boundary.

## Not built yet

- Presence at sub-pane granularity (who is typing where).
- Revision history is recorded on every prompt but has no diff or revert UI.
- A run's `Step` nodes keep only the first 600 characters of each hop's output.
- `preview/` reboots on assemble rather than hot-reloading, so there is a
  ~3 second gap before the iframe is live.

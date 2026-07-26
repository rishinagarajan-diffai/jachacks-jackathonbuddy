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

Four mechanisms, in increasing order of how much they actually help. Run
`python3 reliability.py 3` to check them: it runs the two-user clash scenario
three times with fresh users, panes and type names, and asserts six conditions
per run. Last measured, 18/18.

**1. Ownership locks.** A `Pane` is one file with one owner. Nobody else can
prompt or edit it while you hold it. This is mutual exclusion, and it only covers
the same-file case.

**2. Every agent sees what the others are doing right now.** Declared symbols
only describe what has already landed, so two agents starting a minute apart both
saw an empty studio and both decided they needed `node Item`. Each agent's context
now leads with the runs in flight: who is working, the instruction they were
given, and their plan so far.

**3. A hard constraint in the coder's own instruction, because being told is not
enough.** Told about an in-flight `Widget1`, the coder redeclared it anyway.
Guidance buried in context is advice; the list of names other panes own is now
prepended to the coder's instruction, and a collision is treated exactly like a
compile error: detected deterministically, fed back, retried. Measured across
three runs before and after, collisions went from 1/3 to 0/3, and the second
user's feature landing went from 1/3 to 3/3.

**4. A shared symbol registry.** Every time a pane's code changes, its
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

**5. Consensus on a contested name.** A collision becomes graph data: a
`Conflict` node with a `Contests` edge to every pane claiming the name, and an
`Awarded` edge to the one that keeps it once a decision exists. That is the
branch, and you can traverse it or watch it appear on `/graph`.

Start from an empty studio and watch the whole thing in about two minutes:

```bash
# stop the server first, then
rm -rf .jac/data && ./run.sh
python3 demo_scratch.py
```

Two people, one tiny file each, three lines of Jac apiece, so every change is
visible immediately. It runs the agents one after the other, which is what makes
the *when* precise: nothing is contested while ana is alone, and the conflict
exists the moment bo's code lands.

```
after ana                         after bo: the conflict arises
  store.jac  owner=ana              store.jac  owner=ana
  | node Item {                     | node Item { has name: str; }
  |     has name: str;              cart.jac   owner=bo
  | }                               | node Item { has price: float; }
  conflicts: none                   CONFLICT: node Item [open]
                                              contested by store.jac, cart.jac
```

Where it lives is the point: not a lint pass, not a log line, but a node on the
same graph as everything else.

```
Studio
  -Disputes-> Conflict(Item) status=resolved
      -Contests-> Pane(store.jac) owner=ana
      -Awarded--> Pane(cart.jac)  owner=bo
      -Contests-> Pane(cart.jac)  owner=bo
```

`Resolve` asks a fourth agent, the arbiter, which pane *should* own the name given
what each file is responsible for, then hands the losing pane's agent an
instruction to import from the winner instead of redeclaring. Run
`python3 demo_conflict.py` for the whole arc: two owners' agents running at the
same time, the conflict emerging, the ruling, and the loser converging.

Real rulings from that demo, and note that neither is arrival order:

- `def:pub health`, api.jac vs probe.jac, awarded to **api.jac**: *api.jac
  already owns the other health-check-like endpoints (ping, stats, about), so the
  health declaration belongs with them for API-surface consistency.*
- `walker:pub feed`, feed.jac vs feed2.jac, awarded to **feed2.jac**: *the name is
  declared as a `def:pub` function in feed2.jac, which is the correct form for an
  API endpoint that returns data, whereas feed.jac declares it as a `walker:pub`.*
- `node Item`, store.jac vs cart.jac, awarded to **cart.jac**: *cart.jac declares
  the node with a 'price' field, which is the data model's responsibility, while
  store.jac's 'name' field is a generic attribute.* The loser's pane then became
  a single line, `import from cart { Item }`, and both panes assembled and served.

`[reach consensus]` in the studio does the same thing, and applies the ruling
automatically to any losing pane you own.

**6. Detection and deterministic fallback, because consensus is opt-in.** Two owners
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
- **Checking happens against a mirror of the live canvas, not against
  `preview/`.** This was wrong in both directions for a while and the note here
  used to blame the toolchain for it. Checking in `preview/` (which holds the
  last *assembled* snapshot, often empty) invented phantom errors for a pane
  importing an unassembled sibling, and hid real ones. jac catches cross-pane
  type errors perfectly well when the sibling is on disk: with `store.jac`
  present, `item.price` against a `node Item` that only has `name` reports
  `error[E1030]: Type "Item" has no attribute "price"`. `_mirror` now writes
  every pane at its real path into a temp dir before checking.
- **The gate fails closed and blocks on two warnings.** A checker that could not
  run used to mean "no `error[` in the output", which meant "compiles clean".
  `W2001` (name may be undefined) and `W1100` (module not found) also block,
  because `jac check` exits 0 on both and each predicts a pane that dies at boot.
- **Only `Join` may create a profile.** `Snapshot` and `Advance` used to call the
  get-or-create helper just to refresh presence, which put an edge write on the
  shared Studio inside the polling path and inside 30 second hops: the same
  lost-update hazard documented below. It also meant a stale browser tab
  resurrected its own profile seconds after the graph was cleared. Presence
  refresh is now `_seen`, which updates an existing member and creates nothing.
- **Concurrency cost two lost writes before it was fixed, both observed.** Two
  agents running at once each lost something: a claimed pane vanished from the
  canvas (its `Pane` node and entire run history survived in the store,
  unreachable, because the `Holds` edge was gone), and an opened agent run
  disappeared 0.1s after being created. Both had the same shape: a transaction
  that read the shared `Studio`, stayed open for the length of a model call or a
  poll, and committed a stale snapshot over a concurrent structural change. Two
  changes fixed it: the poll cursor is now **derived** from the panes rather than
  a counter every hop increments (`_cursor`, and `_touch` is deliberately a
  no-op), and `Snapshot` is strictly read-only, with registry repair moved to
  `Join` and the `Reindex` walker. Long hops now write only their own Pane, Step
  and AgentRun nodes. If you add a write to the polling path, you are
  reintroducing this.
- **Excluding a broken pane can strand a healthy one.** `feed.jac` compiled fine
  but imported from a pane that did not, so dropping the broken one left the good
  one importing a module that was never written, and the preview refused to boot.
  `_compiling_panes` now iterates to a fixpoint, excluding dependents of excluded
  panes.
- **`import from mod { name }` takes no trailing semicolon**, while `import mod;`
  does. The model got this wrong every time and it blocked the entire consensus
  mechanism, since importing is exactly what a losing pane must do. It is now
  called out explicitly in the coder's prompt.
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

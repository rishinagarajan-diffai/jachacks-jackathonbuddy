"""vibegraph -- multiplayer vibecoding on a shared Jac graph.

The graph IS the shared state. One `Studio` hangs off the anonymous root, so
every browser that hits a `:pub` walker is looking at the same canvas with no
database, no CRDT library, and no websocket fan-out. Contention is avoided by
ownership rather than merging: a `Pane` is one file, claimed by one `Member`,
and only its owner can prompt against it.

Layout:
    root --> Studio
    Studio -:Holds:->  Pane      (one file on the canvas)
    Studio -:Present:-> Member   (a human in the room)
    Pane   -:History:-> Revision (append-only, newest last)

Every user action is a walker. `version` on Studio is the poll cursor: the UI
asks for a snapshot, compares versions, and repaints when it moves.
"""

import re;
import shutil;
import tempfile;
import hashlib;
import time;
import os;
import subprocess;
import from typing { Generator }
import from agents { plan_change, write_code, review_code, arbitrate, jac_primer }

glob PREVIEW_DIR: str = "preview";
glob PREVIEW_PORT: str = "8001";
glob COLORS: list[str] = [
    "#e6584f", "#3d9970", "#4a7fd4", "#d98d2b", "#8e5bd1", "#2aa9a3"
];

node Studio {
    has name: str = "main",
        version: int = 0;
}

node Member {
    has handle: str,
        color: str = "#888888",
        last_seen: float = 0.0;
}

node Pane {
    has path: str,
        code: str = "",
        owner: str = "",
        status: str = "idle",
        note: str = "",
        version: int = 0,
        updated: float = 0.0;
}

node AgentRun {
    has instruction: str,
        author: str,
        status: str = "planning",
        note: str = "",
        started: float = 0.0,
        finished: float = 0.0;
}

node Step {
    has role: str,
        status: str = "running",
        summary: str = "",
        preview: str = "",
        started: float = 0.0,
        finished: float = 0.0;
}

node Symbol {
    has name: str,
        kind: str,
        detail: str;
}

obj Clash {
    has name: str,
        kind: str,
        panes: list[str];
}

node Conflict {
    has name: str,
        kind: str,
        status: str = "open",
        decision: str = "",
        fix: str = "",
        detected: float = 0.0,
        resolved: float = 0.0;
}

node Revision {
    has prompt: str,
        code: str,
        author: str,
        note: str = "",
        ts: float = 0.0;
}

edge Holds: Studio --> Pane {}

edge Present: Studio --> Member {}

edge History: Pane --> Revision {}

edge Declares: Pane --> Symbol {}

# The branch: one Conflict points at every pane contesting a name, and once the
# arbiter has ruled, an Awarded edge points at the one that keeps it.
edge Disputes: Studio --> Conflict {}

edge Contests: Conflict --> Pane {}

edge Awarded: Conflict --> Pane {}

edge Ran: Pane --> AgentRun {}

edge Did: AgentRun --> Step {}

# --- graph helpers (underscore keeps them off the HTTP surface) ------------

# Get-or-create the one shared studio.
def _studio(r: Root) -> Studio {
    found = [r -->[?:Studio]];
    if found {
        return found[0];
    }
    return (r ++> Studio(name="main")) as Studio;
}

def _member(s: Studio, who: str) -> Member {
    existing = [s ->:Present:->[?handle == who]];
    if existing {
        return existing[0];
    }
    color = COLORS[len([s ->:Present:->]) % len(COLORS)];
    return (s +>:Present():+> Member(handle=who, color=color)) as Member;
}

# Refresh presence WITHOUT creating anything. `_member` creates on miss, which
# writes an edge on the shared Studio: harmless in Join, but on the polling path
# or inside a 30 second hop it is the same lost-update hazard that already cost a
# claimed pane. It also meant a stale browser tab resurrected its own profile
# after the graph was cleared.
def _seen(s: Studio, who: str) {
    if not who {
        return;
    }
    for m in [s ->:Present:->] {
        if m.handle == who {
            m.last_seen = time.time();
            return;
        }
    }
}

def _pane(s: Studio, target: str) -> Pane | None {
    found = [s ->:Holds:->[?path == target]];
    if found {
        return found[0];
    }
    return None;
}

# --- the shared symbol registry --------------------------------------------
#
# Ownership stops two agents writing the same file, but it says nothing about two
# agents writing *different* files that collide. Before this existed, the only
# cross-agent context was a digest of each sibling's declaration lines truncated
# to 80 characters, which was not enough twice over, both observed live:
#
#   1. A pane asked for a feed of {title, url} reused a sibling's `Snip` node,
#      whose fields were never in the digest. It compiled, then died on the first
#      call with 'Snip' object has no attribute 'title'.
#   2. Two owners independently declared `def:pub health()`. Assemble imported
#      both, the second shadowed the first, and mishi's endpoint was silently
#      replaced by rishi's with no warning anywhere.
#
# So declarations are parsed into Symbol nodes hanging off each Pane. That gives
# the agents real interfaces (field names, signatures) instead of a truncated
# line, and gives the studio a collision check that names both offenders.

def _decl_kind(line: str) -> str {
    for kw in [
        "walker:pub ", "walker ", "def:pub ", "def ", "node ", "edge ", "obj ", "enum "
    ] {
        if line.startswith(kw) {
            return kw.strip();
        }
    }
    return "";
}

def _leading_name(text: str) -> str {
    name = "";
    for ch in text {
        if ch.isalnum() or ch == "_" {
            name += ch;
        } else {
            break;
        }
    }
    return name;
}

# Field names declared by a `has` block, so a sibling agent can see that Snip
# carries slug and url rather than guessing at title.
def _has_fields(body: str) -> list[str] {
    fields: list[str] = [];
    for chunk in body.split("has ")[1:] {
        decl = chunk.split(";")[0];
        for part in decl.split(",") {
            token = part.split(":")[0].split("=")[0].strip();
            if token and token not in fields {
                fields.append(token);
            }
        }
    }
    return fields;
}

def _parse_decls(code: str) -> list[dict] {
    out: list[dict] = [];
    lines = code.split(chr(10));
    i = 0;
    while i < len(lines) {
        raw = lines[i].strip();
        kind = _decl_kind(raw);
        if not kind {
            i += 1;
            continue;
        }
        rest = raw[len(kind):].strip();
        name = _leading_name(rest);
        if not name {
            i += 1;
            continue;
        }
        signature = rest.split("{")[0].strip().rstrip(";").strip();
        detail = name;
        if kind in ["def", "def:pub"] {
            detail = signature;
        } elif kind == "edge" {
            detail = signature;
        } else {
            body = "";
            j = i + 1;
            while j < len(lines) and lines[j].strip() != "}" {
                body += lines[j] + chr(10);
                j += 1;
            }
            fields = _has_fields(body);
            if fields {
                detail = name + ": " + ", ".join(fields);
            }
            i = j;
        }
        out.append({"kind": kind, "name": name, "detail": detail});
        i += 1;
    }
    return out;
}

def _reindex(p: Pane) {
    for old in [p ->:Declares:->] {
        del old;
    }
    for d in _parse_decls(p.code) {
        p +>:Declares():+> Symbol(name=d["name"], kind=d["kind"], detail=d["detail"]);
    }
}

# Two panes claiming the same name. Collides on the name alone, because that is
# what the generated entry module imports and therefore what shadows.
def _collisions(s: Studio) -> list[Clash] {
    names: list[str] = [];
    owners: list[list[str]] = [];
    kinds: list[str] = [];
    for p in [s ->:Holds:->] {
        for sym in [p ->:Declares:->] {
            if sym.name in names {
                spot = names.index(sym.name);
                if p.path not in owners[spot] {
                    owners[spot].append(p.path);
                }
            } else {
                names.append(sym.name);
                owners.append([p.path]);
                kinds.append(sym.kind);
            }
        }
    }
    out: list[Clash] = [];
    for k in range(len(names)) {
        if len(owners[k]) > 1 {
            out.append(Clash(name=names[k], kind=kinds[k], panes=owners[k]));
        }
    }
    return out;
}

# Mirror the detected collisions into the graph, so a conflict is something you
# can traverse and hang a decision off, rather than a value recomputed per
# request. This is what makes the branch visible on /graph.
def _sync_conflicts(s: Studio) {
    live = _collisions(s);
    live_names: list[str] = [];
    for c in live {
        live_names.append(c.name);
    }
    existing: list[str] = [];
    for known in [s ->:Disputes:->] {
        existing.append(known.name);
        # a conflict the code no longer contains is settled, however it happened
        if known.name not in live_names and known.status == "open" {
            known.status = "gone";
            known.resolved = time.time();
        }
    }
    for c in live {
        if c.name in existing {
            # A conflict already tracked can still gain contestants: a third pane
            # declaring the same name later must join the dispute, or the arbiter
            # rules on a stale set.
            for known in [s ->:Disputes:->] {
                if known.name != c.name {
                    continue;
                }
                listed: list[str] = [];
                for already in [known ->:Contests:->] {
                    listed.append(already.path);
                }
                for path in c.panes {
                    if path not in listed {
                        joiner = _pane(s, path);
                        if joiner is not None {
                            known +>:Contests():+> joiner;
                        }
                    }
                }
            }
            continue;
        }
        conflict = (s +>:Disputes():+> Conflict(
            name=c.name,
            kind=c.kind,
            detected=time.time()
        )) as Conflict;
        for path in c.panes {
            other = _pane(s, path);
            if other is not None {
                conflict +>:Contests():+> other;
            }
        }
    }
}

def _conflicts_json(s: Studio) -> list[dict] {
    out: list[dict] = [];
    for c in [s ->:Disputes:->] {
        if c.status == "gone" {
            continue;
        }
        panes: list[str] = [];
        for p in [c ->:Contests:->] {
            panes.append(p.path);
        }
        winner = "";
        for w in [c ->:Awarded:->] {
            winner = w.path;
        }
        out.append({
            "name": c.name,
            "kind": c.kind,
            "status": c.status,
            "panes": panes,
            "winner": winner,
            "decision": c.decision,
            "fix": c.fix
        });
    }
    return out;
}

# Work that is happening RIGHT NOW in other panes, with the actual instruction
# behind it.
#
# Declared symbols only describe what has already landed. Two agents that start
# a minute apart both see an empty studio, both decide they need `node Item`,
# and the collision is only discovered after both have committed. Passing the
# in-flight instructions (and the planner's reasoning once hop one is done) lets
# the second agent avoid the clash instead of the studio detecting it afterwards.
def _in_flight(s: Studio, path: str) -> str {
    rows: list[str] = [];
    for p in [s ->:Holds:->] {
        if p.path == path {
            continue;
        }
        run = _latest_run(p);
        if run is None or run.status in ["done", "failed"] {
            continue;
        }
        rows.append(
            "  " + p.path + "  (owner: " + (p.owner or "unclaimed")
            + ", stage: " + run.status + ")"
        );
        rows.append('      they asked for: "' + run.instruction[:300] + '"');
        plan = _step_output(run, "planner");
        if plan {
            rows.append("      their plan so far: " + plan[:400].replace(chr(10), " "));
        }
    }
    if not rows {
        return "";
    }
    return (
        "AGENTS RUNNING RIGHT NOW IN OTHER PANES. Nothing below is committed yet,"
        + chr(10)
        + "so it will not appear in the declarations further down, and it may land"
        + chr(10)
        + "while you are still working:" + chr(10)
        + chr(10).join(rows) + chr(10)
        + "If your task needs the same declaration one of them is about to create,"
        + chr(10)
        + "do NOT declare it yourself. Either import it from their file once it"
        + chr(10)
        + "lands, or pick a name that is unambiguously yours." + chr(10) + chr(10)
    );
}

# What one agent is told about everyone else's work: real interfaces, who owns
# them, what is in flight, and the names it must not redeclare.
def _shared_context(s: Studio, path: str) -> str {
    blocks: list[str] = [];
    reserved: list[str] = [];
    for p in [s ->:Holds:->] {
        if p.path == path {
            continue;
        }
        head = p.path + "  (owner: " + (p.owner or "unclaimed") + ")";
        run = _latest_run(p);
        if run is not None and run.status not in ["done", "failed"] {
            head += "  [an agent is editing this file RIGHT NOW, stage "
                + run.status + ": its interface may change under you]";
        }
        rows: list[str] = [head];
        syms = [p ->:Declares:->];
        if not syms {
            rows.append("    (empty)");
        }
        for sym in syms {
            rows.append("    " + sym.kind + " " + sym.detail);
            if sym.name not in reserved {
                reserved.append(sym.name);
            }
        }
        blocks.append(chr(10).join(rows));
    }
    live = _in_flight(s, path);
    if not blocks {
        if live {
            return live + "(no other panes have committed anything yet)";
        }
        return "(no other panes yet)";
    }
    text = live + chr(10).join(blocks);
    if reserved {
        text += chr(10) + chr(10)
            + "These names are already declared by the panes above. Do NOT redeclare "
            + "any of them: importing is correct, redeclaring collides and one of the "
            + "two will be silently dropped when the app is assembled. "
            + ", ".join(reserved);
    }
    return text;
}

# The live trace of one agent run: the three hops and where it is now. Read
# straight off the graph, so every browser sees the same in-flight state.
def _run_json(r: AgentRun) -> dict {
    steps: list[dict] = [];
    for st in [r ->:Did:->] {
        steps.append({
            "role": st.role,
            "status": st.status,
            "summary": st.summary,
            "preview": st.preview,
            "ms": int((st.finished - st.started) * 1000) if st.finished else 0
        });
    }
    return {
        "instruction": r.instruction,
        "author": r.author,
        "status": r.status,
        "note": r.note,
        "steps": steps
    };
}

def _latest_run(p: Pane) -> AgentRun | None {
    runs = [p ->:Ran:->];
    if runs {
        return runs[-1];
    }
    return None;
}

def _pane_json(p: Pane) -> dict {
    run = _latest_run(p);
    # a hop that has been "running" for minutes is wedged, not slow: the longest
    # real hop measured here is about 40 seconds
    stalled = False;
    # a pane marked generating with no run at all is wedged by definition: that
    # state is only reachable if the run was lost or never opened
    if p.status == "generating" and run is None {
        stalled = True;
    }
    if p.status == "generating" and run is not None {
        newest = run.started;
        for st in [run ->:Did:->] {
            if st.started > newest {
                newest = st.started;
            }
        }
        stalled = (time.time() - newest) > 180.0;
    }
    return {
        "path": p.path,
        "stalled": stalled,
        "code": p.code,
        "owner": p.owner,
        "status": p.status,
        "note": p.note,
        "version": p.version,
        "updated": p.updated,
        "revisions": len([p ->:History:->]),
        "symbols": len([p ->:Declares:->]),
        "runs": len([p ->:Ran:->]),
        "run": _run_json(run) if run is not None else None
    };
}

def _snapshot(s: Studio) -> dict {
    panes: list[dict] = [];
    for p in [s ->:Holds:->] {
        panes.append(_pane_json(p));
    }
    members: list[dict] = [];
    now = time.time();
    for m in [s ->:Present:->] {
        members.append({
            "handle": m.handle,
            "color": m.color,
            "online": (now - m.last_seen) < 20.0
        });
    }
    return {
        "version": _cursor(s),
        "panes": panes,
        "members": members,
        "collisions": _conflicts_json(s),
        "preview": "http://localhost:" + PREVIEW_PORT
    };
}

# The poll cursor, DERIVED rather than stored.
#
# This used to be a counter that every hop incremented (`_touch`). That put a
# write to the single hottest node in the graph inside transactions that stay
# open for the length of a model call, and a measured 37 second hop committed a
# Studio snapshot read before a concurrent claim, silently detaching the other
# owner's pane: its Pane node and entire run history survived in the store,
# unreachable, because the Holds edge was gone.
#
# Computing the cursor from the panes instead means the long hops write only
# their own Pane, Step and AgentRun nodes, never the shared Studio. The
# lost-update window shrinks from the duration of a model call to the duration
# of a claim.
def _cursor(s: Studio) -> int {
    total = 0;
    for p in [s ->:Holds:->] {
        total += p.version * 7 + len([p ->:History:->]) * 3 + len([p ->:Ran:->]);
        if p.status == "generating" {
            total += 1;
        }
        run = _latest_run(p);
        if run is not None {
            total += len([run ->:Did:->]);
        }
    }
    for c in [s ->:Disputes:->] {
        total += 2;
        if c.status == "resolved" {
            total += 1;
        }
    }
    # Presence in coarse buckets, so idle browsers still refresh each other's
    # dots without the cursor churning on every poll. Offset from a fixed epoch
    # purely to keep the number readable: raw unix seconds made the status line
    # read v2856161706.
    for member in [s ->:Present:->] {
        total += int((member.last_seen - 1785000000.0) / 5.0);
    }
    return total;
}

def _touch(s: Studio) {
    # deliberately a no-op: kept so every call site reads as "state changed
    # here" while nothing writes the shared node. See _cursor above.
    ;
}

# --- agent run bookkeeping ------------------------------------------------

def _open_step(r: AgentRun, role: str) -> Step {
    return (r +>:Did():+> Step(role=role, status="running", started=time.time())) as Step;
}

def _close_step(st: Step, summary: str, preview: str) {
    st.status = "done";
    st.summary = summary;
    st.preview = preview[:600];
    st.finished = time.time();
}

def _fail_run(s: Studio, p: Pane, r: AgentRun, st: Step, why: str) {
    st.status = "failed";
    st.summary = why[:200];
    st.finished = time.time();
    r.status = "failed";
    r.note = why[:200];
    r.finished = time.time();
    p.status = "idle";
    _touch(s);
}

# Which hop is next: the first role with no closed Step yet.
def _next_stage(r: AgentRun) -> str {
    done: list[str] = [];
    for st in [r ->:Did:->] {
        if st.status == "done" {
            done.append(st.role);
        }
    }
    for role in ["planner", "coder", "reviewer"] {
        if role not in done {
            return role;
        }
    }
    return "";
}

def _step_output(r: AgentRun, role: str) -> str {
    for st in [r ->:Did:->] {
        if st.role == role {
            return st.preview;
        }
    }
    return "";
}

def _step_summary(r: AgentRun, role: str) -> str {
    for st in [r ->:Did:->] {
        if st.role == role {
            return st.summary;
        }
    }
    return "";
}

def _finish_run(s: Studio, p: Pane, r: AgentRun, code: str, note: str) {
    r.status = "done";
    r.note = note;
    r.finished = time.time();
    p +>:History():+> Revision(
        prompt=r.instruction,
        code=code,
        author=r.author,
        note=note,
        ts=time.time()
    );
    p.code = code;
    p.note = note;
    p.status = "idle";
    p.version += 1;
    p.updated = time.time();
    _reindex(p);
    _sync_conflicts(s);
    _recheck_dependents(s, p);
}

# Streamed output is raw text, so it can arrive wrapped in a markdown fence no
# matter how firmly the prompt says otherwise. Strip it rather than failing.
def _strip_fences(text: str) -> str {
    body = text.strip();
    if not body.startswith("```") {
        return body;
    }
    lines = body.split(chr(10));
    keep: list[str] = [];
    for line in lines {
        if line.strip().startswith("```") {
            continue;
        }
        keep.append(line);
    }
    return chr(10).join(keep).strip();
}

def _first_line(text: str) -> str {
    for line in text.split(chr(10)) {
        clean = line.strip().lstrip("#").strip();
        if clean {
            return clean[:180];
        }
    }
    return "(no summary)";
}

# --- diagnostics ----------------------------------------------------------
#
# Checking happens against a MIRROR of the live canvas, not against preview/.
#
# preview/ holds whatever the last Assemble wrote, which is usually stale and
# often empty, and checking there was wrong in both directions at once. Phantom
# errors: a pane importing a sibling that had not been assembled yet reported
# `Type is Unknown, cannot access attribute`, and that fabricated error was
# pasted into the repair prompt. Missed errors: with the sibling absent, a real
# cross-pane mistake was invisible. Measured, with the sibling present, jac
# reports `error[E1030]: Type "Snip" has no attribute "title"` , the toolchain
# catches cross-pane type errors perfectly well, we were just not letting it.
#
# So: write every pane at its real path into a temp dir, overwrite the one under
# test with the candidate buffer, check there, delete it.
glob CHECK_CACHE: dict = {};

def _canvas_key(s: Studio, path: str, code: str) -> str {
    parts: list[str] = [];
    for p in [s ->:Holds:->] {
        if p.path != path {
            parts.append(p.path + "@" + str(p.version));
        }
    }
    parts.sort();
    blob = path + "|" + "|".join(parts) + "|" + code;
    return hashlib.sha1(blob.encode("utf-8")).hexdigest();
}

def _mirror(s: Studio, path: str, code: str) -> str {
    workdir = tempfile.mkdtemp(prefix="vibegraph_check_");
    try {
        shutil.copyfile(
            os.path.join(PREVIEW_DIR, "jac.toml"), os.path.join(workdir, "jac.toml")
        );
    } except OSError {
        ;
    }
    written: list[str] = [];
    for p in [s ->:Holds:->] {
        body = code if p.path == path else p.code;
        if not body.strip() {
            continue;
        }
        target = os.path.join(workdir, p.path);
        parent = os.path.dirname(target);
        if parent {
            os.makedirs(parent, exist_ok=True);
        }
        fh = open(target, "w");
        fh.write(body);
        fh.close();
        written.append(p.path);
    }
    if path not in written {
        target = os.path.join(workdir, path);
        parent = os.path.dirname(target);
        if parent {
            os.makedirs(parent, exist_ok=True);
        }
        fh = open(target, "w");
        fh.write(code);
        fh.close();
    }
    return workdir;
}

# `jac check` prints a stable two-line shape per problem:
#     ✖ Error: error[E0002]: Missing ';'
#       --> broken.jac:3:5
# Warnings are identical with `warning[W2003]`. Diagnostics from OTHER files in
# the mirror are dropped, so a sibling's errors are never reported on your lines.
def _diagnostics(s: Studio, path: str, code: str) -> list[dict] {
    key = _canvas_key(s, path, code);
    if key in CHECK_CACHE {
        return CHECK_CACHE[key];
    }

    workdir = _mirror(s, path, code);
    blob = "";
    failed_to_run = "";
    try {
        done = subprocess.run(
            ["jac", "check", path],
            cwd=workdir,
            capture_output=True,
            text=True,
            timeout=120
        );
        blob = done.stdout + done.stderr;
    } except Exception as e {
        failed_to_run = str(e);
    }
    try {
        shutil.rmtree(workdir, ignore_errors=True);
    } except OSError {
        ;
    }

    # Fail CLOSED. A checker that did not run used to mean "no error[ substring",
    # which meant "compiles clean", which let anything through the gate.
    if failed_to_run {
        return [{
            "severity": "error",
            "code": "CHK000",
            "message": "the checker did not run: " + failed_to_run[:160],
            "line": 0,
            "col": 0
        }];
    }

    base = os.path.basename(path);
    out: list[dict] = [];
    pending: dict = {};
    mine = True;
    for raw in blob.split(chr(10)) {
        line = raw.strip();
        head = "";
        severity = "";
        if "error[" in line {
            severity = "error";
            head = line.split("error[")[1];
        } elif "warning[" in line {
            severity = "warning";
            head = line.split("warning[")[1];
        }
        if head {
            if pending and mine {
                out.append(pending);
            }
            code_id = head.split("]")[0];
            message = "";
            if "]:" in head {
                message = head.split("]:", 1)[1].strip();
            }
            pending = {
                "severity": severity,
                "code": code_id,
                "message": message,
                "line": 0,
                "col": 0
            };
            mine = True;
            continue;
        }
        if line.startswith("-->") and pending {
            where = line[3:].strip();
            bits = where.split(":");
            # a diagnostic in a sibling file belongs to its owner, not to you
            mine = base in bits[0] or path in where;
            if len(bits) >= 3 {
                try {
                    pending["line"] = int(bits[len(bits) - 2]);
                    pending["col"] = int(bits[len(bits) - 1]);
                } except ValueError {
                    ;
                }
            }
        }
    }
    if pending and mine {
        out.append(pending);
    }

    if len(CHECK_CACHE) > 400 {
        CHECK_CACHE.clear();
    }
    CHECK_CACHE[key] = out;
    return out;
}

# --- the compiler as a reviewer -------------------------------------------
#
# An LLM reviewing its own unfamiliar-language output is not a check, it is a
# second opinion from the same weak source. Measured with DeepSeek-V4-Flash: the
# reviewer "fixed" a valid `walker:pub` into an invalid `walker pub` and invented
# a dozen semicolon errors. `jac check` cannot hallucinate, so it is the gate,
# and the LLM reviewer is demoted to advisory.

# Two Jac syntax mistakes recur in model output no matter what the prompt says,
# and both are mechanical enough to repair without guessing:
#
#   import from store { Item };   ->  import from store { Item }
#       a selective import takes no trailing semicolon (E0030), while a plain
#       `import time;` does. This one blocks cross-pane imports, which is exactly
#       what an agent must write to avoid redeclaring another pane's type.
#   node PricedItem : Item { }    ->  node PricedItem(Item) { }
#       `: Base` is edge-endpoint syntax, valid only on an edge (E2027).
#
# Deterministic repair beats a prompt rule the model keeps missing. Only lines
# that match unambiguously are touched; `edge E: Src --> Tgt {}` is left alone.
def _normalize_jac(code: str) -> str {
    out: list[str] = [];
    for line in code.split(chr(10)) {
        fixed = re.sub(
            r"^(\s*import\s+from\s+[\w\.]+\s*\{[^}]*\})\s*;\s*$",
            r"\1",
            line
        );
        fixed = re.sub(
            r"^(\s*)(node|obj|walker)\s+(\w+)\s*:\s*(\w+)\s*\{\s*$",
            r"\1\2 \3(\4) {",
            fixed
        );
        out.append(fixed);
    }
    return chr(10).join(out);
}

def _clean_code(text: str) -> str {
    return _normalize_jac(_strip_fences(text));
}

# Empty string when the candidate is fit to assemble, otherwise the reasons.
#
# Two warning codes are treated as blocking even though `jac check` exits 0 on
# them, because both predict a pane that compiles and then dies at boot:
#   W2001  name may be undefined
#   W1100  module not found
def _compile_errors(s: Studio, path: str, code: str) -> str {
    blocking: list[str] = [];
    for d in _diagnostics(s, path, code) {
        fatal = str(d["severity"]) == "error" or str(d["code"]) in ["W2001", "W1100"];
        if fatal {
            blocking.append(
                str(d["line"]) + ":" + str(d["col"]) + " "
                + str(d["code"]) + ": " + str(d["message"])
            );
        }
    }
    return chr(10).join(blocking[:20]);
}

# The names another pane owns, phrased as a hard constraint for the coder.
#
# The same list is in the shared context the planner sees, but buried at the end
# of a long block, and telling the coder after the fact costs a repair round
# trip: measured, two runs in three exhausted their repairs on a collision and
# reverted, so the second user got nothing. Putting it at the top of the coder's
# own instruction is what turns "usually avoids the clash" into "cannot make it".
def _forbidden(s: Studio, p: Pane) -> str {
    owned: list[str] = [];
    for other in [s ->:Holds:->] {
        if other.path == p.path {
            continue;
        }
        module = other.path.removesuffix(".jac").replace("/", ".");
        for sym in [other ->:Declares:->] {
            owned.append(sym.name + " (declared by " + other.path
                + ", import it with `import from " + module + " { " + sym.name + " }`)");
        }
    }
    if not owned {
        return "";
    }
    return (
        chr(10) + chr(10)
        + "HARD CONSTRAINT. These names belong to other people's panes. Declaring "
        + "any of them here is an error that will be rejected: " + chr(10)
        + "  " + (chr(10) + "  ").join(owned[:20]) + chr(10)
        + "If you need something one of them does not provide, declare your own "
        + "type under a name that appears nowhere above."
    );
}

# When a pane changes, anything importing it can break without touching a key.
# The gate can legitimately tell pane A to import a symbol from pane B, and B's
# next run can then rename that symbol away, leaving A importing something that
# no longer exists. Assemble would eventually exclude A, but by then the person
# who broke it has moved on. Re-check the dependents immediately and say so on
# the pane that is now broken.
def _recheck_dependents(s: Studio, changed: Pane) -> list[str] {
    module = changed.path.removesuffix(".jac").replace("/", ".");
    hurt: list[str] = [];
    for other in [s ->:Holds:->] {
        if other.path == changed.path or not other.code.strip() {
            continue;
        }
        if module not in _module_deps(other.code) {
            continue;
        }
        errs = _compile_errors(s, other.path, other.code);
        if errs {
            hurt.append(other.path);
            other.note = "broken by a change in " + changed.path + ": " + errs[:160];
        }
    }
    return hurt;
}

# A name another pane already owns is treated exactly like a compile error,
# because being told about it in the prompt is only advice and the model takes it
# most of the time, not every time. Measured: told about an in-flight `Widget1`,
# the coder still redeclared it. Deterministic detection plus a forced retry is
# what makes "do not step on each other" a property rather than a tendency.
def _collision_errors(s: Studio, p: Pane, code: str) -> str {
    owners: dict = {};
    for other in [s ->:Holds:->] {
        if other.path == p.path {
            continue;
        }
        for sym in [other ->:Declares:->] {
            if sym.name not in owners {
                owners[sym.name] = other.path;
            }
        }
    }
    problems: list[str] = [];
    for d in _parse_decls(code) {
        name = str(d["name"]);
        if name in owners {
            home = str(owners[name]);
            module = home.removesuffix(".jac").replace("/", ".");
            problems.append(
                "COLLISION: the name `" + name + "` is already declared by "
                + home + ", which you do not own. Delete your declaration of `"
                + name + "` and write `import from " + module + " { " + name
                + " }` instead, with no trailing semicolon. If you need a field "
                + "that their type does not have, declare your own type under a "
                + "different name and put it there."
            );
        }
    }
    return chr(10).join(problems[:6]);
}

# The reviewer hop, shared by the streaming and non-streaming paths.
#
# `jac check` is the gate; the model only gets a say when the draft is already
# broken. The loop repairs with real diagnostics (line, column, code, message)
# and, crucially, NEVER commits code that does not compile: if every attempt
# fails the pane keeps the last version that did compile. A run can fail, but it
# cannot leave a teammate holding a broken file.
glob REPAIR_ATTEMPTS: int = 2;

def _settle_reviewer(
    s: Studio,
    p: Pane,
    run: AgentRun,
    step: Step,
    siblings: str
) -> dict {
    candidate = _step_output(run, "coder");
    note = _first_line(_step_output(run, "planner"));

    errs = _compile_errors(s, p.path, candidate);
    clash = _collision_errors(s, p, candidate);
    if clash {
        errs = (errs + chr(10) + clash) if errs else clash;
    }
    if not errs {
        _close_step(step, "jac check clean", candidate);
        _finish_run(s, p, run, candidate, note);
        _touch(s);
        return {"summary": "jac check clean", "compiled": True};
    }

    # the reviewer's rewrite counts only if the compiler agrees
    verdict = review_code(p.path, candidate, run.instruction, jac_primer());
    fixed = _clean_code(verdict.code);
    if fixed.strip() and not _compile_errors(s, p.path, fixed)
            and not _collision_errors(s, p, fixed) {
        _close_step(step, "reviewer fixed it, jac check clean", fixed);
        _finish_run(s, p, run, fixed, note + " (reviewer fixed)");
        _touch(s);
        return {"summary": "reviewer fixed it, jac check clean", "compiled": True};
    }

    # then hand the coder the actual diagnostics, more than once
    attempt = 0;
    best = candidate;
    while attempt < REPAIR_ATTEMPTS {
        attempt += 1;
        repaired = "";
        try {
            for tok in write_code(
                p.path,
                best,
                "Rewrite the file below so that these problems are gone, changing "
                + "nothing else. Errors are reported as line:column code: message."
                + chr(10) + errs + chr(10) + chr(10)
                + "For context, the file was originally written for this request: "
                + run.instruction + _forbidden(s, p),
                _step_output(run, "planner"),
                siblings,
                jac_primer()
            ) {
                repaired += tok;
            }
        } except Exception as e {
            _close_step(step, "repair attempt failed: " + str(e)[:120], best);
            _revert_run(s, p, run, "the model failed during repair: " + str(e)[:120]);
            return {"summary": "repair attempt failed", "compiled": False};
        }
        repaired = _clean_code(repaired);
        if not repaired.strip() {
            continue;
        }
        left = _compile_errors(s, p.path, repaired);
        clash_left = _collision_errors(s, p, repaired);
        if clash_left {
            left = (left + chr(10) + clash_left) if left else clash_left;
        }
        if not left {
            _close_step(
                step, "repaired from jac check output on attempt " + str(attempt), repaired
            );
            _finish_run(s, p, run, repaired, note + " (repaired via jac check)");
            _touch(s);
            return {"summary": "repaired from jac check output", "compiled": True};
        }
        best = repaired;
        errs = left;
    }

    # Out of attempts. The pane keeps whatever last compiled: shipping a broken
    # file would poison the shared canvas and everyone else's assemble.
    _close_step(step, "gave up after " + str(REPAIR_ATTEMPTS) + " repairs: " + errs[:120], best);
    _revert_run(
        s, p, run,
        "could not produce code that compiles, so " + p.path + " was left unchanged. "
        + "Last errors: " + errs[:200]
    );
    return {"summary": "did not compile, pane left unchanged", "compiled": False};
}

# Abandon a run without touching the pane's code.
def _revert_run(s: Studio, p: Pane, r: AgentRun, why: str) {
    r.status = "failed";
    r.note = why;
    r.finished = time.time();
    p.status = "idle";
    p.note = why;
    _touch(s);
}

# --- preview: write the canvas to disk and (re)boot the assembled app -----

# Public symbols a pane exports. An endpoint only registers if the entry
# module references it by name (a bare `import mod;` is not enough), so this
# is what makes an assembled pane actually reachable over HTTP.
def _pub_names(code: str) -> list[str] {
    names: list[str] = [];
    for line in code.split(chr(10)) {
        trimmed = line.strip();
        for kw in ["def:pub ", "walker:pub "] {
            if trimmed.startswith(kw) {
                rest = trimmed[len(kw):];
                for sep in ["(", " ", "{", ":"] {
                    rest = rest.split(sep)[0];
                }
                if rest {
                    names.append(rest);
                }
            }
        }
    }
    return names;
}

# Which pane modules a pane imports from, so a dependent is not left importing
# something that got excluded.
def _module_deps(code: str) -> list[str] {
    deps: list[str] = [];
    for line in code.split(chr(10)) {
        trimmed = line.strip();
        if not trimmed.startswith("import") {
            continue;
        }
        rest = "";
        if trimmed.startswith("import from ") {
            rest = trimmed[len("import from "):];
        } elif trimmed.startswith("import ") {
            rest = trimmed[len("import "):];
        }
        mod = rest.split("{")[0].split(" ")[0].strip().rstrip(";").lstrip(".");
        if mod and mod not in deps {
            deps.append(mod);
        }
    }
    return deps;
}

# Panes that do not compile are left out rather than breaking the whole app, and
# so is any pane that imports one of them: excluding a broken pane once took a
# healthy dependent down with it, because the entry module still wired the
# dependent and its import no longer resolved. Iterated to a fixpoint, since
# dropping a dependent can orphan its own dependents.
def _compiling_panes(s: Studio) -> list[Pane] {
    ok: list[Pane] = [];
    for p in [s ->:Holds:->] {
        if p.code.strip() == "" or not _compile_errors(s, p.path, p.code) {
            ok.append(p);
        }
    }
    settled = False;
    while not settled {
        settled = True;
        present: list[str] = [];
        for p in ok {
            present.append(p.path.removesuffix(".jac").replace("/", "."));
        }
        keep: list[Pane] = [];
        for p in ok {
            missing = "";
            for dep in _module_deps(p.code) {
                # only pane-to-pane imports matter; stdlib and jaclang resolve anyway
                for other in [s ->:Holds:->] {
                    mod = other.path.removesuffix(".jac").replace("/", ".");
                    if dep == mod and mod not in present {
                        missing = dep;
                    }
                }
            }
            if missing {
                settled = False;
            } else {
                keep.append(p);
            }
        }
        ok = keep;
    }
    return ok;
}

# Generate the entry module that pulls every pane into the running app. When two
# panes export the same name the first declarer wins and the loss is written into
# the file as a comment, because the alternative (importing both) silently
# replaced one owner's endpoint with another's.
def _entry_module(s: Studio) -> str {
    lines: list[str] = ['"""Generated by vibegraph Assemble. Edited panes overwrite this."""'];
    taken: list[str] = [];
    for p in _compiling_panes(s) {
        if p.path == "main.jac" {
            continue;
        }
        dotted = p.path.removesuffix(".jac").replace("/", ".");
        names = _pub_names(p.code);
        keep: list[str] = [];
        dropped: list[str] = [];
        for n in names {
            if n in taken {
                dropped.append(n);
            } else {
                taken.append(n);
                keep.append(n);
            }
        }
        if dropped {
            lines.append(
                "# " + p.path + ": " + ", ".join(dropped)
                + " already exported by an earlier pane, not imported here"
            );
        }
        if keep {
            lines.append("import from " + dotted + " { " + ", ".join(keep) + " }");
        } elif not names {
            lines.append("import " + dotted + ";");
        }
    }
    lines.append("");
    lines.append("def:pub studio_manifest() -> list[str] {");
    lines.append("    return " + str([p.path for p in _compiling_panes(s)]) + ";");
    lines.append("}");
    return chr(10).join(lines);
}

def _write_preview(s: Studio) -> list[str] {
    written: list[str] = [];
    owns_entry = False;
    for p in _compiling_panes(s) {
        target = os.path.join(PREVIEW_DIR, p.path);
        parent = os.path.dirname(target);
        if parent {
            os.makedirs(parent, exist_ok=True);
        }
        handle = open(target, "w");
        handle.write(p.code);
        handle.close();
        written.append(p.path);
        if p.path == "main.jac" {
            owns_entry = True;
        }
    }
    if not owns_entry {
        entry = open(os.path.join(PREVIEW_DIR, "main.jac"), "w");
        entry.write(_entry_module(s));
        entry.close();
        written.append("main.jac (generated)");
    }
    return written;
}

# Boot (or reboot) the assembled app on PREVIEW_PORT.
def _restart_preview -> str {
    pidfile = os.path.join(PREVIEW_DIR, ".preview.pid");
    if os.path.exists(pidfile) {
        try {
            fh = open(pidfile);
            old = int(fh.read().strip());
            fh.close();
            os.kill(old, 15);
        } except Exception {
            ;
        }
    }
    log = open(os.path.join(PREVIEW_DIR, "preview.log"), "w");
    proc = subprocess.Popen(
        ["jac", "start", "main.jac", "--port", PREVIEW_PORT, "--no-client"],
        cwd=PREVIEW_DIR,
        stdout=log,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL
    );
    out = open(pidfile, "w");
    out.write(str(proc.pid));
    out.close();
    return "booting pid " + str(proc.pid);
}

# --- walkers: every user action ------------------------------------------

# Bring the registry and the conflict set in step with the code. Called when a
# member joins and by the Reindex walker, NOT from _snapshot: the polling path is
# hit every 1.5 seconds by every browser, and a writing transaction there erases
# concurrent structural changes. That cost a claimed pane and an opened agent run
# before it was moved out.
def _repair(s: Studio) {
    for p in [s ->:Holds:->] {
        if p.code.strip() and not [p ->:Declares:->] {
            _reindex(p);
        }
    }
    _sync_conflicts(s);
}

walker:pub Reindex {
    """Re-derive the symbol registry and conflict set from the panes."""
    has reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        for p in [s ->:Holds:->] {
            _reindex(p);
        }
        _sync_conflicts(s);
        report {"panes": len([s ->:Holds:->]), "conflicts": _conflicts_json(s)};
    }
}

walker:pub Join {
    """Enter the studio. Idempotent -- re-joining just refreshes presence."""
    has handle: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        m = _member(s, self.handle);
        m.last_seen = time.time();
        _repair(s);
        report {"me": {"handle": m.handle, "color": m.color}, "studio": _snapshot(s)};
    }
}

walker:pub Snapshot {
    """The poll endpoint. Cheap: no network, no LLM, just a graph read."""
    has handle: str = "",
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        _seen(s, self.handle);
        report _snapshot(s);
    }
}

walker:pub Claim {
    """Take ownership of a pane, creating it if this is the first claim."""
    has path: str,
        handle: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        _seen(s, self.handle);
        p = _pane(s, self.path);
        if p is None {
            p = (s +>:Holds():+> Pane(
                path=self.path,
                owner=self.handle,
                updated=time.time()
            )) as Pane;
        } elif p.owner and p.owner != self.handle {
            report {"error": self.path + " is owned by " + p.owner};
            disengage;
        } else {
            p.owner = self.handle;
        }
        _touch(s);
        report {"pane": _pane_json(p), "version": _cursor(s)};
    }
}

walker:pub Release {
    """Give a pane back so someone else can pick it up."""
    has path: str,
        handle: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        p = _pane(s, self.path);
        if p is None {
            report {"error": "no such pane"};
            disengage;
        }
        if p.owner == self.handle {
            p.owner = "";
            _touch(s);
        }
        report {"pane": _pane_json(p), "version": _cursor(s)};
    }
}

walker:pub Advance {
    """Walk ONE hop of the agent graph, then commit.

    A walker's writes land in a single transaction, so a three-call orchestrator
    inside one walker would only become visible to other browsers after the whole
    run finished. One hop per spawn is what makes the run observable while it is
    still going: the client keeps spawning `Advance` until `done`, and every hop
    commits a `Step` node that the whole studio can see.

    `dry` runs the same traversal with canned outputs and no model calls, so the
    shared view can be demonstrated without an API key.
    """
    has path: str,
        handle: str,
        instruction: str = "",
        dry: bool = False,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        _seen(s, self.handle);
        p = _pane(s, self.path);
        if p is None {
            report {"error": "claim the pane first"};
            disengage;
        }
        if p.owner != self.handle {
            report {"error": self.path + " is owned by " + (p.owner or "nobody")};
            disengage;
        }

        # Start a run, or pick up the one already in flight.
        run = _latest_run(p);
        if run is None or run.status in ["done", "failed"] {
            if not self.instruction {
                report {"error": "nothing in flight; send an instruction to start a run"};
                disengage;
            }
            run = (p +>:Ran():+> AgentRun(
                instruction=self.instruction,
                author=self.handle,
                status="planning",
                started=time.time()
            )) as AgentRun;
            p.status = "generating";
            _touch(s);
            report {"run": _run_json(run), "done": False, "version": _cursor(s)};
            disengage;
        }

        stage = _next_stage(run);
        if stage == "" {
            report {"run": _run_json(run), "done": True, "version": _cursor(s)};
            disengage;
        }

        siblings = _shared_context(s, self.path);
        step = _open_step(run, stage);
        run.status = stage;

        if self.dry {
            _touch(s);
            time.sleep(1.6);
            _close_step(step, "(dry) " + stage + " ok", "no model call");
            _touch(s);
            if stage == "reviewer" {
                _finish_run(s, p, run, p.code, "dry run, no model calls");
            }
            report {"run": _run_json(run), "done": stage == "reviewer", "version": _cursor(s)};
            disengage;
        }

        try {
            if stage == "planner" {
                plan = "";
                for tok in plan_change(
                    self.path, p.code, run.instruction, siblings, jac_primer()
                ) {
                    plan += tok;
                }
                _close_step(step, _first_line(plan), plan);
            } elif stage == "coder" {
                code = "";
                for tok in write_code(
                    self.path,
                    p.code,
                    run.instruction + _forbidden(s, p),
                    _step_output(run, "planner"),
                    siblings,
                    jac_primer()
                ) {
                    code += tok;
                }
                _close_step(
                    step,
                    _first_line(_step_output(run, "planner")),
                    _clean_code(code)
                );
            } else {
                out = _settle_reviewer(s, p, run, step, siblings);
                report {"run": _run_json(run), "done": True, "version": _cursor(s)};
                disengage;
            }
        } except Exception as e {
            _fail_run(s, p, run, step, str(e));
            report {"error": stage + " failed: " + str(e)};
            disengage;
        }

        _touch(s);
        report {"run": _run_json(run), "done": run.status == "done", "version": _cursor(s)};
    }
}

# --- streaming the hop to the owner's browser -------------------------------
#
# Two phases, forced by a hard constraint: a `def:pub` that returns a Generator
# has NO graph context while the generator is being iterated for SSE. Measured
# inside a streamed generator, `root` is the null anchor (`0000...`) with zero
# reachable nodes, so a streaming endpoint can neither read the pane nor write a
# Step. What it can do is read the graph in its *outer* body, before handing back
# the generator.
#
# So: `stream_hop` resolves everything up front, then streams model tokens with
# no graph access at all, and the client posts the accumulated text back to
# `CommitHop`, an ordinary walker that persists it in a proper transaction. The
# model runs exactly once. If the browser disconnects mid-stream nothing is
# committed, and the hop is simply retried, since `_next_stage` reads the graph
# rather than any client state.

def:pub stream_hop(path: str, handle: str) -> Generator {
    def _err(msg: str) -> Generator[dict, None, None] {
        yield {"k": "error", "m": msg};
    }

    def _plan(
        pane_path: str, current: str, instruction: str, siblings: str, rules: str
    ) -> Generator[dict, None, None] {
        yield {"k": "start", "role": "planner"};
        for tok in plan_change(pane_path, current, instruction, siblings, rules) {
            yield {"k": "tok", "t": tok};
        }
        yield {"k": "end", "role": "planner"};
    }

    def _code(
        pane_path: str,
        current: str,
        instruction: str,
        plan: str,
        siblings: str,
        rules: str
    ) -> Generator[dict, None, None] {
        yield {"k": "start", "role": "coder"};
        for tok in write_code(pane_path, current, instruction, plan, siblings, rules) {
            yield {"k": "tok", "t": tok};
        }
        yield {"k": "end", "role": "coder"};
    }

    # everything below runs with graph context, before the generator is returned
    s = _studio(root);
    p = _pane(s, path);
    if p is None {
        report _err("no such pane");
        return;
    }
    if p.owner != handle {
        report _err(path + " is owned by " + (p.owner or "nobody"));
        return;
    }
    run = _latest_run(p);
    if run is None or run.status in ["done", "failed"] {
        report _err("no run in flight");
        return;
    }
    stage = _next_stage(run);
    if stage == "planner" {
        report _plan(
            path, p.code, run.instruction, _shared_context(s, path), jac_primer()
        );
        return;
    }
    if stage == "coder" {
        report _code(
            path,
            p.code,
            run.instruction + _forbidden(s, p),
            _step_output(run, "planner"),
            _shared_context(s, path),
            jac_primer()
        );
        return;
    }
    # the reviewer hop is the compile gate, not a stream: the client calls
    # Advance for it
    report _err("stage " + (stage or "done") + " is not streamable; call Advance");
}

walker:pub CommitHop {
    """Persist a hop whose tokens were streamed to the owner's browser.

    The text comes from the client because the streaming endpoint could not write
    it (see `stream_hop`). That is not a new capability: only the pane's owner may
    call this, and the same owner can already write the pane wholesale with
    `Edit`. The compile gate still runs downstream, so nothing here is trusted
    further than any hand edit would be.
    """
    has path: str,
        handle: str,
        role: str,
        text: str,
        ms: int = 0,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        _seen(s, self.handle);
        p = _pane(s, self.path);
        if p is None {
            report {"error": "no such pane"};
            disengage;
        }
        if p.owner != self.handle {
            report {"error": self.path + " is owned by " + (p.owner or "nobody")};
            disengage;
        }
        run = _latest_run(p);
        if run is None or run.status in ["done", "failed"] {
            report {"error": "no run in flight"};
            disengage;
        }
        if _next_stage(run) != self.role {
            report {"error": "expected hop " + _next_stage(run) + ", got " + self.role};
            disengage;
        }
        # A stream that died mid-flight arrives here as an empty string. Committing
        # it would blank the pane, and an empty pane compiles clean, so the run
        # would report success while destroying the file.
        if not self.text.strip() {
            step = _open_step(run, self.role);
            _fail_run(s, p, run, step, "the model returned nothing for the " + self.role
                + " hop, so the pane was left untouched");
            report {"error": "empty output from the " + self.role + " hop; pane unchanged"};
            disengage;
        }

        step = _open_step(run, self.role);
        run.status = self.role;
        if self.role == "planner" {
            _close_step(step, _first_line(self.text), self.text);
        } else {
            clean = _clean_code(self.text);
            _close_step(
                step,
                "wrote " + str(len(clean.split(chr(10)))) + " lines",
                clean
            );
        }
        # The hop was timed in the browser, since the tokens streamed there and
        # this walker only sees the commit. Without this the trace would report
        # the commit latency and claim a 13 second hop took 1ms.
        if self.ms > 0 {
            step.started = step.finished - (self.ms / 1000.0);
        }
        _touch(s);
        report {"run": _run_json(run), "done": False, "version": _cursor(s)};
    }
}

walker:pub Edit {
    """Save a hand-typed edit -- the escape hatch when the agent is wrong."""
    has path: str,
        handle: str,
        code: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        p = _pane(s, self.path);
        if p is None or p.owner != self.handle {
            report {"error": "you do not own " + self.path};
            disengage;
        }
        p +>:History():+> Revision(
            prompt="(manual edit)",
            code=self.code,
            author=self.handle,
            ts=time.time()
        );
        p.code = self.code;
        p.version += 1;
        p.updated = time.time();
        _reindex(p);
        _sync_conflicts(s);
        _recheck_dependents(s, p);
        _touch(s);
        report {"pane": _pane_json(p), "version": _cursor(s)};
    }
}

# What one agent is told about the others. Exposed because "show me what the
# agent knows" is a fair question to be able to answer at a demo, and it reveals
# nothing the studio UI does not already display.
def:pub agent_context(path: str) -> str {
    return _shared_context(_studio(root), path);
}

walker:pub Resolve {
    """Reach a decision on a contested name, and record it on the graph.

    Deterministic arbitration (first declarer wins) is what `Assemble` falls back
    to, but it is not consensus: it just picks by arrival order, and the loser's
    file is left declaring something that gets dropped. This walker asks the
    arbiter which pane *should* own the name given what each file is responsible
    for, writes the ruling onto the Conflict node, and hands back an instruction
    for the losing pane's agent to act on, so the loser converges on the winner
    instead of being silently overruled.
    """
    has name: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        _sync_conflicts(s);

        target: Conflict | None = None;
        for c in [s ->:Disputes:->] {
            if c.name == self.name and c.status == "open" {
                target = c;
            }
        }
        if target is None {
            report {"error": "no open conflict named " + self.name};
            disengage;
        }
        # the guard above already returned, but the checker needs the narrowing
        dispute = target as Conflict;

        contenders = [dispute ->:Contests:->];
        if len(contenders) < 2 {
            report {"error": "conflict has fewer than two panes"};
            disengage;
        }

        blocks: list[str] = [];
        for p in contenders {
            decl = "";
            for sym in [p ->:Declares:->] {
                if sym.name == self.name {
                    decl = sym.kind + " " + sym.detail;
                }
            }
            others: list[str] = [];
            for sym in [p ->:Declares:->] {
                if sym.name != self.name {
                    others.append(sym.kind + " " + sym.name);
                }
            }
            blocks.append(
                p.path + "  (owner: " + (p.owner or "unclaimed") + ")" + chr(10)
                + "    declares the contested name as: " + (decl or "(unknown)") + chr(10)
                + "    the rest of this file: " + (", ".join(others) or "(nothing else)")
            );
        }

        try {
            verdict = arbitrate(
                self.name, dispute.kind, chr(10).join(blocks), jac_primer()
            );
        } except Exception as e {
            report {"error": "arbiter failed: " + str(e)};
            disengage;
        }

        # The arbiter picks, but the graph decides what is real: an unrecognised
        # winner falls back to the first declarer rather than corrupting state.
        winner: Pane | None = None;
        for p in contenders {
            if p.path == verdict.winner.strip() {
                winner = p;
            }
        }
        fallback = False;
        if winner is None {
            winner = contenders[0];
            fallback = True;
        }

        champion = winner as Pane;
        dispute.status = "resolved";
        dispute.decision = verdict.reason;
        # kept on the node, not just in this response: the pane that has to change
        # usually belongs to the other person, who needs to see the instruction in
        # their own browser
        dispute.fix = verdict.loser_fix;
        dispute.resolved = time.time();
        dispute +>:Awarded():+> champion;

        losers: list[dict] = [];
        for p in contenders {
            if p.path != champion.path {
                losers.append({
                    "path": p.path,
                    "owner": p.owner,
                    "instruction": verdict.loser_fix
                });
            }
        }
        _touch(s);
        report {
            "name": self.name,
            "winner": champion.path,
            "reason": verdict.reason,
            "arbiter_fallback": fallback,
            "losers": losers,
            "version": _cursor(s)
        };
    }
}

walker:pub Check {
    """Compile a buffer and return structured diagnostics.

    Takes the code rather than reading the pane, so the editor can check what you
    are typing instead of what you last saved. Read-only: it never touches the
    pane. Runs in the preview directory so imports from sibling panes resolve.
    """
    has path: str,
        code: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        diags = _diagnostics(s, self.path, self.code);
        errors = 0;
        warnings = 0;
        for d in diags {
            if d["severity"] == "error" {
                errors += 1;
            } else {
                warnings += 1;
            }
        }
        report {
            "path": self.path,
            "ok": errors == 0,
            "errors": errors,
            "warnings": warnings,
            "diagnostics": diags
        };
    }
}

walker:pub Cancel {
    """Unwedge a pane whose run died mid-flight.

    A browser that closes during a streamed hop leaves the pane reading
    "generating" with nothing coming, and until this existed the only cure was
    wiping the graph.
    """
    has path: str,
        handle: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        p = _pane(s, self.path);
        if p is None {
            report {"error": "no such pane"};
            disengage;
        }
        if p.owner and p.owner != self.handle {
            report {"error": self.path + " is owned by " + p.owner};
            disengage;
        }
        run = _latest_run(p);
        if run is not None and run.status not in ["done", "failed"] {
            for st in [run ->:Did:->] {
                if st.status == "running" {
                    st.status = "failed";
                    st.summary = "cancelled";
                    st.finished = time.time();
                }
            }
            run.status = "failed";
            run.note = "cancelled by " + self.handle;
            run.finished = time.time();
        }
        p.status = "idle";
        report {"pane": _pane_json(p), "version": _cursor(s)};
    }
}

walker:pub Drop {
    """Remove a pane and everything hanging off it.

    Boards accumulate: after an afternoon of demos the studio had nineteen panes
    and the graph was unreadable. Deleting a node cascades its edges, so the
    symbols, runs, steps and revisions go with it.
    """
    has path: str,
        handle: str,
        reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        p = _pane(s, self.path);
        if p is None {
            report {"error": "no such pane"};
            disengage;
        }
        if p.owner and p.owner != self.handle {
            report {"error": self.path + " is owned by " + p.owner};
            disengage;
        }
        for sym in [p ->:Declares:->] {
            del sym;
        }
        for rev in [p ->:History:->] {
            del rev;
        }
        for run in [p ->:Ran:->] {
            for st in [run ->:Did:->] {
                del st;
            }
            del run;
        }
        del p;
        _sync_conflicts(s);
        report {"dropped": self.path, "version": _cursor(s)};
    }
}

walker:pub Assemble {
    """Write every pane to disk and reboot the preview app."""
    has reports: list[dict] = [];

    can go with Root entry {
        s = _studio(here);
        written = _write_preview(s);
        status = _restart_preview();
        _touch(s);
        report {
            "written": written,
            "preview": status,
            "collisions": _conflicts_json(s),
            "version": _cursor(s)
        };
    }
}

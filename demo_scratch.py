#!/usr/bin/env python3
"""From an empty studio: where a conflict comes from, and how it gets settled.

Deliberately small. Two people, one tiny file each, three lines of Jac apiece, so
the whole state fits on screen and every change is visible immediately.

    python3 demo_scratch.py

Runs the two agents one after the other, which is what makes the *when* precise:
nothing is contested after the first pane lands, and the conflict exists the
moment the second one does. For the concurrent version, see demo_conflict.py.
"""

import json
import sys
import time
import urllib.request

API = "http://localhost:8000"
T0 = time.time()

CAST = [
    ("ana", "store.jac", "Declare a node Item with a name field. Nothing else: no "
                         "endpoints, no walkers, no imports."),
    ("bo", "cart.jac", "Declare a node Item with a price field. Nothing else: no "
                       "endpoints, no walkers, no imports."),
]


def walker(_walker, **body):
    req = urllib.request.Request(f"{API}/walker/{_walker}", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    env = json.load(urllib.request.urlopen(req, timeout=900))
    if not env.get("ok"):
        return {"error": env["error"]["message"][:200]}
    return (env["data"]["reports"] or [{}])[0]


def stamp(msg):
    print(f"[{time.time() - T0:6.1f}s] {msg}", flush=True)


def state(label):
    """The whole studio, small enough to read in full."""
    snap = walker("Snapshot")
    print(f"\n  --- {label} ---")
    print(f"  profiles : {', '.join(m['handle'] for m in snap['members']) or 'none'}")
    for p in snap["panes"]:
        syms = f"{p['symbols']} sym" if p["symbols"] else "empty"
        print(f"  pane     : {p['path']:<11} owner={p['owner'] or '-':<5} {syms}")
        for line in (p["code"] or "").strip().split("\n"):
            if line.strip():
                print(f"             | {line}")
    if snap["collisions"]:
        for c in snap["collisions"]:
            arrow = f" -> {c['winner']}" if c["winner"] else ""
            print(f"  CONFLICT : {c['kind']} {c['name']} [{c['status']}{arrow}]"
                  f"  contested by {', '.join(c['panes'])}")
            if c["decision"]:
                print(f"             reason: {c['decision']}")
    else:
        print("  conflicts: none")
    return snap


def run_agent(handle, path, instruction):
    walker("Join", handle=handle)
    walker("Claim", path=path, handle=handle)
    stamp(f"{handle} claimed {path}")
    out = walker("Advance", path=path, handle=handle, instruction=instruction)
    for _ in range(4):
        if out.get("done") or out.get("error"):
            break
        out = walker("Advance", path=path, handle=handle)
        if out.get("error"):
            stamp(f"{handle}: {out['error']}")
            return out
        last = out["run"]["steps"][-1]
        stamp(f"{handle} {path}: {last['role']} {last['ms']/1000:.1f}s")
    return out


def branch():
    """Read the conflict branch straight off the graph."""
    import re
    raw = json.load(urllib.request.urlopen(f"{API}/graph/data"))
    nodes = raw.get("nodes") or raw.get("data", {}).get("nodes", [])
    edges = raw.get("edges") or raw.get("links") or raw.get("data", {}).get("edges", [])
    label = {n["id"]: n.get("label", "") for n in nodes}

    def kind(t):
        m = re.match(r"(\w+)\(", t or "")
        return m.group(1) if m else "?"

    def val(t, f):
        m = re.search(f + r"='([^']*)'", t or "")
        return m.group(1) if m else ""

    print(f"\n  graph: {len(nodes)} nodes, {len(edges)} edges")
    for n in nodes:
        if kind(label[n["id"]]) != "Conflict":
            continue
        t = label[n["id"]]
        print(f"\n  Studio")
        print(f"    -Disputes-> Conflict({val(t,'name')}) status={val(t,'status')}")
        for e in edges:
            src = e.get("source") or e.get("from")
            if src != n["id"]:
                continue
            tgt = e.get("target") or e.get("to")
            rel = (e.get("label") or e.get("type") or "").split("(")[0]
            pane = val(label.get(tgt, ""), "path")
            owner = val(label.get(tgt, ""), "owner")
            edge = "-Awarded--> " if "Awarded" in rel else "-Contests-> "
            print(f"        {edge}Pane({pane}) owner={owner or '-'}")


def main():
    snap = walker("Snapshot")
    if snap["panes"] or snap["members"]:
        print("studio is not empty. stop the server, rm -rf .jac/data, restart.")
        sys.exit(1)

    print("=" * 72)
    print("1. an empty studio")
    print("=" * 72)
    state("nothing exists yet")

    print("\n" + "=" * 72)
    print("2. ana builds her feature. no conflict is possible: she is alone")
    print("=" * 72)
    run_agent(*CAST[0])
    state("after ana")

    print("\n" + "=" * 72)
    print("3. bo builds his feature, and needs the same word for a different thing")
    print("=" * 72)
    run_agent(*CAST[1])
    after = state("after bo: THIS is where the conflict arises")

    open_now = [c for c in after["collisions"] if c["status"] == "open"]
    if not open_now:
        print("\n  no conflict this time: bo's agent avoided the name.")
        print("  that is a legitimate outcome. re-run for a different roll.")
        return

    print("\n  where it lives: not in a lint pass or a log, but on the graph")
    branch()

    target = open_now[0]
    print("\n" + "=" * 72)
    print(f"4. consensus on '{target['name']}'")
    print("=" * 72)
    out = walker("Resolve", name=target["name"])
    if out.get("error"):
        print("  arbiter:", out["error"])
        return
    stamp(f"arbiter awarded {target['name']} to {out['winner']}")
    print(f"  reason: {out['reason']}")

    for loser in out["losers"]:
        print(f"\n  {loser['path']} (owner {loser['owner']}) is told:")
        print(f"    {loser['instruction']}")
        res = walker("Advance", path=loser["path"], handle=loser["owner"],
                     instruction=loser["instruction"])
        for _ in range(4):
            if res.get("done") or res.get("error"):
                break
            res = walker("Advance", path=loser["path"], handle=loser["owner"])
            if res.get("error"):
                break
        if res.get("error"):
            print(f"    rewrite failed: {res['error']}")
        else:
            stamp(f"{loser['path']} rewritten: {res['run']['steps'][-1]['summary']}")

    print("\n" + "=" * 72)
    print("5. settled")
    print("=" * 72)
    walker("Reindex")
    state("both panes agree on one Item")
    branch()
    print(f"\n  see it: {API}/graph   and the studio at http://localhost:8080")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Two agents, two features, one contested name, and the consensus that follows.

Runs two owners' agents at the same time on different panes, with prompts that
independently need the same declaration. Shows the overlap, the Conflict node the
studio writes when both land, the arbiter's ruling, and the losing pane
converging on the winner.

    python3 demo_conflict.py

Needs a model endpoint (see .env.example). Takes a few minutes: six agent hops
plus one arbitration, against whatever endpoint you configured.
"""

import json
import sys
import threading
import time
import urllib.request

API = "http://localhost:8000"

# Two features that genuinely need the same thing. Neither prompt mentions the
# other pane, which is the point: the collision is emergent, not staged.
CAST = [
    ("rishi", "billing3.jac",
     "add a node Account with a handle field and a balance field, and a "
     "def:pub credit that adds to a balance"),
    ("pishi", "signup3.jac",
     "add a node Account with a handle field and an email field, and a "
     "def:pub register that creates one"),
]

CONTESTED = "Account"
lock = threading.Lock()
T0 = time.time()


def walker(_walker, **body):
    # the parameter is underscored because several walkers take a field called
    # `name`, which would collide with a plain positional parameter
    req = urllib.request.Request(f"{API}/walker/{_walker}", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    env = json.load(urllib.request.urlopen(req, timeout=900))
    if not env.get("ok"):
        return {"error": env["error"]["message"][:200]}
    return (env["data"]["reports"] or [{}])[0]


def say(who, msg):
    with lock:
        print(f"  [{time.time() - T0:6.1f}s] {who:<8} {msg}", flush=True)


def run_agent(handle, path, instruction, trace):
    """Drive one owner's agent through all three hops."""
    walker("Join", handle=handle)
    got = walker("Claim", path=path, handle=handle)
    if got.get("error"):
        say(handle, f"cannot claim {path}: {got['error']}")
        return
    out = walker("Advance", path=path, handle=handle, instruction=instruction)
    say(handle, f"{path}: run opened")
    for _ in range(4):
        if out.get("done") or out.get("error"):
            break
        out = walker("Advance", path=path, handle=handle)
        if out.get("error"):
            say(handle, f"{path}: {out['error']}")
            return
        steps = out.get("run", {}).get("steps", [])
        if steps:
            last = steps[-1]
            say(handle, f"{path}: {last['role']} done in {last['ms']/1000:.1f}s")
    trace[handle] = out


def overlap_watch(stop):
    """Prove the two runs are actually in flight at the same time."""
    seen_together = False
    while not stop.is_set():
        snap = walker("Snapshot")
        mine = [c[1] for c in CAST]
        busy = [p["path"] for p in snap["panes"]
                if p["status"] == "generating" and p["path"] in mine]
        if len(busy) > 1 and not seen_together:
            seen_together = True
            say("studio", f"OVERLAP: {len(busy)} agents generating at once: {', '.join(busy)}")
        time.sleep(1.5)
    return seen_together


def main():
    print("phase 1: two owners, two features, running at the same time\n")
    stop = threading.Event()
    watcher = threading.Thread(target=overlap_watch, args=(stop,), daemon=True)
    watcher.start()

    trace = {}
    threads = [threading.Thread(target=run_agent, args=(h, p, i, trace))
               for h, p, i in CAST]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    stop.set()
    time.sleep(0.2)

    snap = walker("Snapshot")
    print("\nphase 2: what the studio noticed\n")
    conflicts = snap.get("collisions", [])
    if not conflicts:
        print("  no conflict emerged: both agents avoided the shared name.")
        print("  (that is a legitimate outcome; re-run for a different roll)")
        return
    for c in conflicts:
        state = c["status"] + (f" -> {c['winner']}" if c["winner"] else "")
        print(f"  Conflict '{c['name']}' ({c['kind']}) [{state}]")
        print(f"    contested by: {', '.join(c['panes'])}")

    target = next((c for c in conflicts if c["name"] == CONTESTED and c["status"] == "open"),
                  None)
    if target is None:
        target = next((c for c in conflicts if c["status"] == "open"), None)
    if target is None:
        print("\n  nothing open to resolve")
        return

    print(f"\nphase 3: consensus on '{target['name']}'\n")
    out = walker("Resolve", name=target["name"])
    if out.get("error"):
        print("  arbiter:", out["error"])
        return
    print(f"  winner: {out['winner']}")
    print(f"  reason: {out['reason']}")
    if out["arbiter_fallback"]:
        print("  (arbiter named a pane that does not exist; fell back to first declarer)")

    print("\nphase 4: the losing pane converges\n")
    for loser in out["losers"]:
        print(f"  {loser['path']} (owner {loser['owner']}) told:")
        print(f"    {loser['instruction']}")
        res = walker("Advance", path=loser["path"], handle=loser["owner"],
                     instruction=loser["instruction"])
        for _ in range(4):
            if res.get("done") or res.get("error"):
                break
            res = walker("Advance", path=loser["path"], handle=loser["owner"])
        if res.get("error"):
            print(f"    rewrite failed: {res['error']}")
        else:
            print(f"    rewritten: {res['run']['note'][:100]}")

    final = walker("Snapshot")
    print("\nphase 5: where the studio ended up\n")
    for c in final.get("collisions", []):
        mark = "resolved" if c["status"] == "resolved" else c["status"]
        print(f"  {c['name']:<12} {mark:<9} winner={c['winner'] or '-'}")
    for p in final["panes"]:
        if p["path"] in [c[1] for c in CAST]:
            print(f"\n  --- {p['path']} (owner {p['owner']}) ---")
            print("  " + "\n  ".join(p["code"].strip().split("\n")))
    print(f"\ngraph: {API}/graph  (the Conflict node branches to both panes)")


if __name__ == "__main__":
    main()

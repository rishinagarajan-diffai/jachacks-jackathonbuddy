"""Run the two-user clash scenario N times and assert the same guarantees each time.

One passing run proves nothing about an LLM-backed system. Each iteration uses a
fresh pair of users, a fresh pair of panes and a distinct type name, so the runs
do not contaminate each other, and each is checked against four hard conditions:

  1. both users log in and hold their own pane (ownership refuses the other)
  2. the second agent, starting while the first is uncommitted, is TOLD about it
  3. no name collision survives the run
  4. every pane compiles at the end, and no pane is left broken by a failed run
"""
import json, sys, time, urllib.request

API = "http://localhost:8000"


def w(name, **body):
    r = urllib.request.Request(f"{API}/walker/{name}", data=json.dumps(body).encode(),
                               headers={"Content-Type": "application/json"})
    e = json.load(urllib.request.urlopen(r, timeout=900))
    return (e["data"]["reports"] or [{}])[0] if e.get("ok") else {"error": e["error"]["message"][:160]}


def ctx(path):
    r = urllib.request.Request(f"{API}/function/agent_context",
                               data=json.dumps({"path": path}).encode(),
                               headers={"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(r, timeout=120))["data"]["result"]


RUN = str(int(time.time()) % 100000)


def run_iteration(i):
    # unique per invocation: reusing names across runs contaminated the graph
    tag = f"r{RUN}x{i}"
    a, b = f"{tag}ana", f"{tag}bo"
    pa, pb = f"{tag}_store.jac", f"{tag}_cart.jac"
    kind = f"Widget{RUN}x{i}"
    checks = {}
    t0 = time.time()

    w("Join", handle=a); w("Join", handle=b)
    snap = w("Snapshot")
    here = [m["handle"] for m in snap["members"]]
    checks["both users logged in"] = a in here and b in here

    w("Claim", path=pa, handle=a); w("Claim", path=pb, handle=b)
    steal = w("Claim", path=pa, handle=b)
    checks["ownership refuses the other user"] = "owned by" in str(steal.get("error", ""))

    # user one starts and gets through the planner, uncommitted
    w("Advance", path=pa, handle=a,
      instruction=f"Declare a node {kind} with a name field. Nothing else.")
    w("Advance", path=pa, handle=a)

    # user two starts here: what is it told?
    seen = ctx(pb)
    checks["second agent is told about the in-flight prompt"] = (
        "RUNNING RIGHT NOW" in seen and kind.lower() in seen.lower()
    )

    w("Advance", path=pb, handle=b,
      instruction=f"Declare a node {kind} with a price field, and a def:pub {tag}_total "
                  f"that sums prices.")
    out = w("Advance", path=pb, handle=b)          # planner
    plan = out.get("run", {}).get("steps", [{}])[-1].get("summary", "")

    for _ in range(2):
        w("Advance", path=pa, handle=a)            # user one finishes
    for _ in range(3):
        out = w("Advance", path=pb, handle=b)
        if out.get("done") or out.get("error"):
            break

    snap = w("Snapshot")
    mine = {p["path"]: p for p in snap["panes"] if p["path"] in (pa, pb)}
    # only conflicts involving THIS iteration's panes; a global count would drag
    # in leftovers from earlier runs and fail every iteration
    live = [c for c in snap["collisions"]
            if c["status"] == "open" and set(c["panes"]) & {pa, pb}]
    checks["no unresolved name collision"] = not live

    ok_all = True
    for path, p in mine.items():
        chk = w("Check", path=path, code=p["code"])
        if not chk.get("ok"):
            ok_all = False
    checks["every pane compiles"] = ok_all
    checks["no pane left empty by a failed run"] = all(p["code"].strip() for p in mine.values())

    return checks, time.time() - t0, plan, {k: v["code"] for k, v in mine.items()}


N = int(sys.argv[1]) if len(sys.argv) > 1 else 3
rows = []
for i in range(1, N + 1):
    print(f"\n{'='*70}\niteration {i} of {N}\n{'='*70}", flush=True)
    checks, secs, plan, code = run_iteration(i)
    rows.append(checks)
    for k, v in checks.items():
        print(f"  {'PASS' if v else 'FAIL'}  {k}", flush=True)
    print(f"  ({secs:.0f}s)  second agent's plan: {plan[:150]}", flush=True)
    for path, body in code.items():
        print(f"\n  {path}:")
        print("     " + "\n     ".join(body.strip().split("\n")))

print(f"\n{'='*70}\nsummary over {N} runs\n{'='*70}")
keys = list(rows[0].keys())
for k in keys:
    hits = sum(1 for r in rows if r[k])
    print(f"  {hits}/{N}  {k}")
print("\nALL CONDITIONS HELD" if all(all(r.values()) for r in rows) else "\nSOME CONDITIONS FAILED")

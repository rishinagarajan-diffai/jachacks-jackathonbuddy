#!/usr/bin/env python3
"""Seed the studio with a realistic multi-owner session.

Drives the same :pub walkers the browser does, so the graph populates exactly
as it would with three humans in the room. Does NOT call the agents, so it
needs no API key: every pane here is a hand `Edit`, which is the same code
path the agents write through.

    python3 demo.py            # seed + assemble + verify
    python3 demo.py --no-run   # seed only, skip assemble
"""

import json
import sys
import time
import urllib.error
import urllib.request

API = "http://localhost:8000"
PREVIEW = "http://localhost:8001"


def walker(name, **body):
    req = urllib.request.Request(
        f"{API}/walker/{name}",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=120) as r:
        env = json.load(r)
    reports = (env.get("data") or {}).get("reports") or [{}]
    out = reports[0]
    if isinstance(out, dict) and out.get("error"):
        raise RuntimeError(f"{name}: {out['error']}")
    return out


def step(label, fn):
    try:
        fn()
        print(f"  ok    {label}")
    except Exception as e:
        print(f"  FAIL  {label}: {e}")
        raise


# Three people building one link-shortener, one file each. The panes import
# from each other, which is the constraint the sibling summaries exist for.
MODELS_V1 = """node Snip {
    has slug: str,
        url: str,
        hits: int = 0;
}
"""

MODELS_V2 = """node Snip {
    has slug: str,
        url: str,
        hits: int = 0,
        created: float = 0.0;
}

edge Owns: Snip --> Snip {}
"""

SHORTEN_V1 = """import from models { Snip }

walker:pub add_snip {
    has slug: str,
        url: str,
        reports: list[dict] = [];

    can go with Root entry {
        made = (here ++> Snip(slug=self.slug, url=self.url)) as Snip;
        report {"slug": made.slug, "url": made.url};
    }
}
"""

SHORTEN_V2 = """import time;
import from models { Snip }

walker:pub add_snip {
    has slug: str,
        url: str,
        reports: list[dict] = [];

    can go with Root entry {
        made = (here ++> Snip(
            slug=self.slug,
            url=self.url,
            created=time.time()
        )) as Snip;
        report {"slug": made.slug, "url": made.url};
    }
}

walker:pub list_snips {
    has reports: list[dict] = [];

    can go with Root entry {
        out: list[dict] = [];
        for s in [here -->[?:Snip]] {
            out.append({"slug": s.slug, "url": s.url, "hits": s.hits});
        }
        report {"snips": out, "count": len(out)};
    }
}
"""

API_V1 = """def:pub ping() -> dict {
    return {"ok": True};
}
"""

API_V2 = """import from models { Snip }

def:pub ping() -> dict {
    return {"ok": True, "service": "snip"};
}

def:pub stats() -> dict {
    total = 0;
    for s in [root -->[?:Snip]] {
        total += s.hits;
    }
    return {"snips": len([root -->[?:Snip]]), "hits": total};
}
"""

# (handle, path, [revisions...]) -- multiple entries per pane build history.
CAST = [
    ("rishi", "models.jac", [MODELS_V1, MODELS_V2]),
    ("pishi", "shorten.jac", [SHORTEN_V1, SHORTEN_V2]),
    ("mishi", "api.jac", [API_V1, API_V2]),
]


# --- --history: a long editing session, one revision per real change --------
#
# Each pane is rebuilt from an accumulating list of parts, so every revision is
# valid Jac on its own rather than a truncated diff. Only the newest revision of
# each pane is ever written to disk, but the whole chain persists on the graph.

def models_revs():
    fields = [
        ["slug: str", "url: str"],
        ["slug: str", "url: str", "hits: int = 0"],
        ["slug: str", "url: str", "hits: int = 0", "created: float = 0.0"],
        ["slug: str", "url: str", "hits: int = 0", "created: float = 0.0",
         "tags: list[str] = []"],
        ["slug: str", "url: str", "hits: int = 0", "created: float = 0.0",
         "tags: list[str] = []", "last_hit: float = 0.0"],
    ]
    out = []
    for fs in fields:
        body = ",\n        ".join(fs)
        out.append(f"node Snip {{\n    has {body};\n}}\n")
    # then structure, not just fields
    out.append(out[-1] + "\nedge Owns: Snip --> Snip {}\n")
    out.append(out[-1] + "\nnode Click {\n    has slug: str,\n        ts: float = 0.0;\n}\n")
    return out


def shorten_revs():
    parts = [
        """walker:pub add_snip {
    has slug: str,
        url: str,
        reports: list[dict] = [];

    can go with Root entry {
        made = (here ++> Snip(slug=self.slug, url=self.url, created=time.time())) as Snip;
        report {"slug": made.slug, "url": made.url};
    }
}""",
        """walker:pub list_snips {
    has reports: list[dict] = [];

    can go with Root entry {
        out: list[dict] = [];
        for s in [here -->[?:Snip]] {
            out.append({"slug": s.slug, "url": s.url, "hits": s.hits});
        }
        report {"snips": out, "count": len(out)};
    }
}""",
        """walker:pub find_snip {
    has slug: str,
        reports: list[dict] = [];

    can go with Root entry {
        for s in [here -->[?:Snip]] {
            if s.slug == self.slug {
                report {"found": True, "url": s.url, "hits": s.hits};
                disengage;
            }
        }
        report {"found": False};
    }
}""",
        """walker:pub bump_hits {
    has slug: str,
        reports: list[dict] = [];

    can go with Root entry {
        for s in [here -->[?:Snip]] {
            if s.slug == self.slug {
                s.hits += 1;
                s.last_hit = time.time();
                report {"slug": s.slug, "hits": s.hits};
                disengage;
            }
        }
        report {"error": "no such slug"};
    }
}""",
        """walker:pub tag_snip {
    has slug: str,
        tag: str,
        reports: list[dict] = [];

    can go with Root entry {
        for s in [here -->[?:Snip]] {
            if s.slug == self.slug {
                s.tags.append(self.tag);
                report {"slug": s.slug, "tags": s.tags};
                disengage;
            }
        }
        report {"error": "no such slug"};
    }
}""",
        """walker:pub delete_snip {
    has slug: str,
        reports: list[dict] = [];

    can go with Root entry {
        for s in [here -->[?:Snip]] {
            if s.slug == self.slug {
                del s;
                report {"deleted": self.slug};
                disengage;
            }
        }
        report {"error": "no such slug"};
    }
}""",
        """walker:pub recent_snips {
    has reports: list[dict] = [];

    can go with Root entry {
        rows: list[dict] = [];
        for s in [here -->[?:Snip]] {
            rows.append({"slug": s.slug, "created": s.created});
        }
        rows.sort(key=lambda (r: dict) { r["created"]; }, reverse=True);
        report {"recent": rows[:5]};
    }
}""",
        """walker:pub log_click {
    has slug: str,
        reports: list[dict] = [];

    can go with Root entry {
        here ++> Click(slug=self.slug, ts=time.time());
        report {"logged": self.slug};
    }
}""",
    ]
    header = "import time;\nimport from models { Snip, Click }\n\n"
    return [header + "\n\n".join(parts[: i + 1]) + "\n" for i in range(len(parts))]


def api_revs():
    parts = [
        """def:pub ping() -> dict {
    return {"ok": True, "service": "snip"};
}""",
        """def:pub stats() -> dict {
    total = 0;
    for s in [root -->[?:Snip]] {
        total += s.hits;
    }
    return {"snips": len([root -->[?:Snip]]), "hits": total};
}""",
        """def:pub health() -> dict {
    return {"status": "up", "panes": "assembled by vibegraph"};
}""",
        """def:pub top_slug() -> dict {
    best = "";
    best_hits = -1;
    for s in [root -->[?:Snip]] {
        if s.hits > best_hits {
            best = s.slug;
            best_hits = s.hits;
        }
    }
    return {"slug": best, "hits": best_hits};
}""",
        """def:pub all_tags() -> list[str] {
    seen: list[str] = [];
    for s in [root -->[?:Snip]] {
        for t in s.tags {
            if t not in seen {
                seen.append(t);
            }
        }
    }
    return seen;
}""",
        """def:pub clicks() -> dict {
    return {"clicks": len([root -->[?:Click]])};
}""",
        """def:pub about() -> dict {
    return {
        "name": "snip",
        "built_by": ["rishi", "pishi", "mishi"],
        "how": "three owners, three panes, one assembled app"
    };
}""",
    ]
    header = "import from models { Snip, Click }\n\n"
    return [header + "\n\n".join(parts[: i + 1]) + "\n" for i in range(len(parts))]


def history():
    """Interleave a long session across three owners."""
    plan = [
        ("rishi", "models.jac", models_revs()),
        ("pishi", "shorten.jac", shorten_revs()),
        ("mishi", "api.jac", api_revs()),
    ]
    for handle, path, _ in plan:
        walker("Join", handle=handle)
        try:
            walker("Claim", path=path, handle=handle)
        except RuntimeError:
            pass  # already owned by this handle from an earlier run

    total = sum(len(revs) for _, _, revs in plan)
    print(f"writing {total} revisions across {len(plan)} panes, round-robin:\n")

    cursors = {path: 0 for _, path, _ in plan}
    n = 0
    while any(cursors[p] < len(r) for _, p, r in plan):
        for handle, path, revs in plan:
            i = cursors[path]
            if i >= len(revs):
                continue
            walker("Edit", path=path, handle=handle, code=revs[i])
            cursors[path] = i + 1
            n += 1
            print(f"  {n:>2}. {handle:<6} {path:<13} rev {i + 1}/{len(revs)}")
            time.sleep(0.05)
    return n


def main():
    assemble = "--no-run" not in sys.argv

    if "--history" in sys.argv:
        made = history()
        snap = walker("Snapshot")
        revs = {p["path"]: p["revisions"] for p in snap["panes"] if p["revisions"]}
        print(f"\nwrote {made} revisions. graph now: {len(snap['panes'])} panes, "
              f"{len(snap['members'])} members, v{snap['version']}")
        print(f"revisions per pane: {revs}  (total {sum(revs.values())})")
        if assemble:
            print("\nassemble:")
            out = walker("Assemble")
            print(f"  wrote {out['written']}")
            for attempt in range(30):
                try:
                    with urllib.request.urlopen(f"{PREVIEW}/healthz", timeout=2):
                        print(f"  ok    assembled app up after {attempt + 1}s")
                        break
                except Exception:
                    time.sleep(1)
            else:
                print("  FAIL  never came up (see preview/preview.log)")
        return

    print("join:")
    for handle, _, _ in CAST:
        step(handle, lambda h=handle: walker("Join", handle=h))

    print("claim + edit:")
    for handle, path, revs in CAST:
        step(f"{handle} claims {path}", lambda p=path, h=handle: walker("Claim", path=p, handle=h))
        for i, code in enumerate(revs, 1):
            step(
                f"{handle} edits {path} (rev {i})",
                lambda p=path, h=handle, c=code: walker("Edit", path=p, handle=h, code=c),
            )

    # Hand-off: pishi drops a pane, rishi picks it up. Proves ownership moves.
    print("hand-off:")
    step("pishi releases shorten.jac", lambda: walker("Release", path="shorten.jac", handle="pishi"))
    step("rishi claims shorten.jac", lambda: walker("Claim", path="shorten.jac", handle="rishi"))
    step("pishi reclaims shorten.jac",
         lambda: walker("Release", path="shorten.jac", handle="rishi") or
                 walker("Claim", path="shorten.jac", handle="pishi"))

    # Contention is meant to fail: mishi cannot touch a pane he does not own.
    print("ownership guard (expected to be refused):")
    try:
        walker("Claim", path="models.jac", handle="mishi")
        print("  FAIL  mishi claimed a pane owned by rishi")
    except RuntimeError as e:
        print(f"  ok    refused: {e}")

    snap = walker("Snapshot")
    print(f"\ngraph now: {len(snap['panes'])} panes, {len(snap['members'])} members, "
          f"v{snap['version']}, revisions="
          f"{ {p['path']: p['revisions'] for p in snap['panes']} }")

    if not assemble:
        return

    print("\nassemble:")
    out = walker("Assemble")
    print(f"  wrote {out['written']}")
    print(f"  preview {out['preview']}")

    print("\nwaiting for the assembled app to boot:")
    for attempt in range(30):
        try:
            with urllib.request.urlopen(f"{PREVIEW}/healthz", timeout=2):
                print(f"  ok    up after {attempt + 1}s")
                break
        except Exception:
            time.sleep(1)
    else:
        print("  FAIL  never came up (see preview/preview.log)")
        return

    print("\nexercising the assembled app:")

    def post(path, **body):
        req = urllib.request.Request(
            f"{PREVIEW}{path}",
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=20) as r:
            env = json.load(r)
        return (env.get("data") or {}).get("result")

    print(f"  ping         -> {post('/function/ping')}")
    print(f"  add_snip     -> {post('/walker/add_snip', slug='jac', url='https://jaseci.org')}")
    print(f"  add_snip     -> {post('/walker/add_snip', slug='gh', url='https://github.com')}")
    print(f"  list_snips   -> {post('/walker/list_snips')}")
    print(f"  stats        -> {post('/function/stats')}")
    print(f"  manifest     -> {post('/function/studio_manifest')}")
    print(f"\nstudio graph: {API}/graph")


if __name__ == "__main__":
    main()

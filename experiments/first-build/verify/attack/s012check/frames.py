#!/usr/bin/env python3
# frames.py FILE [FILE...]            each session a fake node was sent (--test-frames), summarised
# frames.py cmp FILEA I FILEB J       session I of FILEA against session J of FILEB
#
# The checker's own reading of the frames: each session's protocol and cluster version, the
# kinds of frames, any key of protocol 16 anywhere in any frame (a walk of the JSON, not a
# search of the text), how each file travels (inline or by digest), and for two sessions: the
# welcome's paths that differ, whether the first sets are the same bytes after the session and
# the set's version, and for every set of B the paths at which it differs from its nearest set
# of A.
import json, re, sys

P16 = {"peers", "callers", "ready", "mesh_key", "mesh_endpoint"}

def walk(x, path=""):
    if isinstance(x, dict):
        for k, v in x.items():
            yield path + "/" + k, k, v
            yield from walk(v, path + "/" + k)
    elif isinstance(x, list):
        for i, v in enumerate(x):
            yield from walk(v, path + "[%d]" % i)

def flat(x, path=""):
    out = {}
    if isinstance(x, dict):
        if not x:
            out[path] = "{}"
        for k, v in x.items():
            out.update(flat(v, path + "/" + k))
    elif isinstance(x, list):
        if not x:
            out[path] = "[]"
        for i, v in enumerate(x):
            key = None
            if isinstance(v, dict):
                key = v.get("name") or v.get("instance") or v.get("id") or v.get("volume") or v.get("path")
            out.update(flat(v, path + "[%s]" % (key if isinstance(key, str) else i)))
    else:
        out[path] = x
    return out

def sessions(p):
    ss = []
    for raw in open(p, "rb"):
        raw = raw.rstrip(b"\n")
        if not raw:
            continue
        d = json.loads(raw)
        k = next(iter(d))
        if k == "welcome":
            ss.append({"welcome": d["welcome"], "frames": [], "raw": []})
        if ss:
            ss[-1]["frames"].append((k, d[k]))
            ss[-1]["raw"].append(raw)
    return ss

def files_of(assign):
    inline = digest = 0
    for a in assign.get("instances") or []:
        for f in a.get("files") or []:
            if f.get("digest"):
                digest += 1
            if f.get("content") or f.get("text") or f.get("base64"):
                inline += 1
    return inline, digest

def compare(a, b, la, lb):
    wa, wb = flat(a["welcome"]), flat(b["welcome"])
    print("  welcome, %s against %s, the paths that differ: %s" % (la, lb, sorted(k for k in set(wa) | set(wb) if wa.get(k) != wb.get(k))))
    print("  welcome's key order: %s" % ("the same" if list(a["welcome"]) == list(b["welcome"]) else "DIFFERS"))
    cut = lambda r: re.sub(rb'^,"version":\d+,', b"", r[r.index(b',"version":'):])
    ra = [r for r in a["raw"] if r.startswith(b'{"assign"')]
    rb = [r for r in b["raw"] if r.startswith(b'{"assign"')]
    print("  first set of A against first set of B, after session and version: %s (%d and %d bytes)" % (
        "the same bytes" if cut(ra[0]) == cut(rb[0]) else "NOT the same bytes", len(cut(ra[0])), len(cut(rb[0]))))
    print("  last set of A against first set of B, after session and version: %s (%d and %d bytes)" % (
        "the same bytes" if cut(ra[-1]) == cut(rb[0]) else "NOT the same bytes", len(cut(ra[-1])), len(cut(rb[0]))))
    sa = set(cut(r) for r in ra)
    n = sum(1 for r in rb if cut(r) in sa)
    print("  of B's %d sets, %d are byte for byte a set A sent (after session and version)" % (len(rb), n))
    seen = {}
    A = [flat(json.loads(r)["assign"]) for r in ra]
    for r in rb:
        fb = flat(json.loads(r)["assign"])
        best = None
        for fa in A:
            d = [k for k in set(fa) | set(fb) if fa.get(k) != fb.get(k) and k not in ("/version", "/session/term", "/session/n", "/session/gen")]
            if best is None or len(d) < len(best):
                best = d
        for k in best:
            seen[k] = seen.get(k, 0) + 1
    print("  each set of B against its nearest set of A, the paths that differ: %s" % (sorted(seen.items()) or "none"))
    ka = [list(json.loads(r)["assign"]) for r in ra]
    kb = [list(json.loads(r)["assign"]) for r in rb]
    print("  key order of every set: %s" % ("the same in A and B" if all(k == ka[0] for k in ka + kb) else "DIFFERS"))
    for name, s in (("A", a), ("B", b)):
        for kind in sorted(set(k for k, _ in s["frames"]) - {"welcome", "assign"}):
            keys = sorted(set(k for kk, v in s["frames"] if kk == kind for k in (v if isinstance(v, dict) else {})))
            print("     %s: %d %s frames, keys %s" % (name, sum(1 for k, _ in s["frames"] if k == kind), kind, keys))

if len(sys.argv) > 1 and sys.argv[1] == "cmp":
    a = sessions(sys.argv[2])[int(sys.argv[3])]
    b = sessions(sys.argv[4])[int(sys.argv[5])]
    print("A = release %s at protocol %s; B = release %s at protocol %s" % (
        a["welcome"]["cluster_version"], a["welcome"]["protocol"], b["welcome"]["cluster_version"], b["welcome"]["protocol"]))
    compare(a, b, "A", "B")
    sys.exit(0)

for p in sys.argv[1:]:
    ss = sessions(p)
    print("== %s: %d sessions" % (p.split("/")[-1], len(ss)))
    for i, s in enumerate(ss):
        w = s["welcome"]
        kinds = {}
        for k, _ in s["frames"]:
            kinds[k] = kinds.get(k, 0) + 1
        hits = sorted(set(path for k, v in s["frames"] for path, key, _ in walk(v) if key in P16))
        texthits = sorted(set(key for key in P16 for r in s["raw"] if ('"%s"' % key).encode() in r))
        assigns = [v for k, v in s["frames"] if k == "assign"]
        last = assigns[-1] if assigns else {}
        topkeys = sorted(set(k for a in assigns for k in a))
        akeys = sorted(set(k for a in assigns for x in (a.get("instances") or []) for k in x))
        fkeys = sorted(set(k for a in assigns for x in (a.get("instances") or []) for f in (x.get("files") or []) for k in f))
        fi = files_of(last)
        print("  session %d: protocol %s, cluster_version %s, welcome keys %s" % (i, w.get("protocol"), w.get("cluster_version"), list(w)))
        print("     frames %s" % kinds)
        print("     keys of protocol 16 found by a walk: %s; as quoted text anywhere: %s" % (hits or "none", texthits or "none"))
        print("     set keys %s" % topkeys)
        print("     instance keys %s" % akeys)
        print("     file keys %s" % fkeys)
        print("     last set: %d instances; files inline %d, by digest %d" % (len(last.get("instances") or []), fi[0], fi[1]))

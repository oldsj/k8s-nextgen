import re, sys
def rows(p):
    out = {}
    for line in open(p):
        f = [x.strip() for x in line.split("|")]
        if len(f) >= 4 and f[0] and not f[0].endswith("DONE"):
            out[f[0]] = f
    return out
s = rows("out/summary.txt"); q = rows("out/quick.txt")
which = sys.argv[1] if len(sys.argv) > 1 else "all"
src = {"lane": s, "quick": q}.get(which, {**q, **s})
for k, f in src.items():
    print(" | ".join([k, f[1], f[2].replace("distinct=", ""), f[3].replace("depth=", ""), f[-1] if f[-1].endswith("s") else f[-2]]))

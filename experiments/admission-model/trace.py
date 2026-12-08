#!/usr/bin/env python3
"""Print a TLC JSON trace (out/NAME.trace.json) as numbered steps showing only what changed."""
import json, sys

SKIP = {"lcCount", "expCount", "envPc", "sent", "nextId"}

def fmt(v):
    return json.dumps(v, separators=(",", ":"))

def diff(path, a, b, out):
    if a == b:
        return
    if isinstance(a, dict) and isinstance(b, dict) and path.count(".") < 3:
        for k in b:
            diff(f"{path}.{k}", a.get(k), b[k], out)
    elif isinstance(a, list) and isinstance(b, list) and path in ("msgs",):
        for m in b:
            if m not in a:
                out.append("+msg " + fmt(m))
    else:
        out.append(f"{path}={fmt(b)}")

def main(path):
    d = json.load(open(path))
    ce = d["counterexample"]
    states = [s[1] for s in ce["state"]]
    acts = {a[0][0]: a[1] for a in ce["action"]} if ce.get("action") else {}
    prev = None
    for i, s in enumerate(states, 1):
        act = acts.get(i - 1)
        name = "Init" if prev is None else (act["name"] + "(" + ",".join(f"{k}={fmt(v)}" for k, v in act.get("context", {}).items()) + ")" if act else "?")
        out = []
        if prev is not None:
            for k in s:
                if k not in SKIP:
                    diff(k, prev[k], s[k], out)
        print(f"{i:2d}. {name}: " + "; ".join(out))
        prev = s

main(sys.argv[1])

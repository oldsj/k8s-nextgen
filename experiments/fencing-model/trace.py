#!/usr/bin/env python3
"""Print a TLC JSON trace as numbered steps with only the changes."""
import json, sys

def fmt(v):
    return json.dumps(v, separators=(",", ":"))

def main(path):
    d = json.load(open(path))
    ce = d["counterexample"]
    states = [s[1] for s in ce["state"]]
    acts = {a[0][0]: a[1] for a in ce["action"]} if ce.get("action") else {}
    prev = None
    for i, s in enumerate(states, 1):
        act = acts.get(i - 1)
        name = "Init" if prev is None else (act["name"] + "(" + ",".join(f"{k}={v}" for k, v in act.get("context", {}).items()) + ")" if act else "?")
        out = []
        if prev is None:
            out.append("epoch=" + fmt(s["epoch"]) + " holder=a")
        else:
            for k in s:
                if k == "msgs":
                    new = [m for m in s[k] if m not in prev[k]]
                    for m in new:
                        out.append("send " + fmt(m))
                elif s[k] != prev[k] and k not in ("nW", "nNet", "nCrash"):
                    if isinstance(s[k], dict) and isinstance(prev[k], dict) and k != "store" and k != "backup":
                        for kk in s[k]:
                            if s[k][kk] != prev[k].get(kk):
                                out.append(f"{k}[{kk}]={fmt(s[k][kk])}")
                    else:
                        out.append(f"{k}={fmt(s[k])}")
        print(f"{i:2d}. {name}: " + "; ".join(out))
        prev = s

main(sys.argv[1])

#!/usr/bin/env python3
"""Print a TLC JSON trace of Upgrade.tla as numbered steps, showing only what changed."""
import json, sys

def ent(e):
    s = f"{e['t']}({e['v']})" if e['t'] in ('expand', 'final', 'contract', 'decide') else e['t']
    if e['t'] == 'write': s += "{" + ",".join(sorted(e['f'])) + "}"
    if e['t'] == 'assign': s += f"({e['a']})"
    return s + f"@bin{e['w']}"

def fmt(v):
    if isinstance(v, list) and all(isinstance(x, str) for x in v): return "{" + ",".join(sorted(v)) + "}"
    return json.dumps(v, separators=(",", ":"))

d = json.load(open(sys.argv[1]))
ce = d["counterexample"]
states = [s[1] for s in ce["state"]]
acts = {a[0][0]: a[1] for a in ce.get("action", [])}
prev = None
for i, s in enumerate(states, 1):
    a = acts.get(i - 1)
    name = "Init" if prev is None else (a["name"] + "(" + ",".join(str(v) for v in a.get("context", {}).values()) + ")" if a else "?")
    out = []
    if prev is None:
        out.append(f"leader={s['leader']}; all members on bin 0")
    else:
        for k in s:
            if k in ('n',) or s[k] == prev[k]: continue
            if k == 'log':
                if len(s[k]) > len(prev[k]) and s[k][:len(prev[k])] == prev[k]:
                    out.append("append " + ", ".join(ent(e) for e in s[k][len(prev[k]):]))
                else:
                    out.append("log := [" + ", ".join(ent(e) for e in s[k]) + "]")
            elif k == 'g':
                out += [f"{kk}={v}" for kk, v in s[k].items() if v != prev[k][kk]]
            elif isinstance(s[k], dict):
                out += [f"{k}[{kk}]={fmt(v)}" for kk, v in s[k].items() if v != prev[k].get(kk)]
            else:
                out.append(f"{k}={fmt(s[k])}")
    print(f"{i:2d}. {name}: " + "; ".join(out))
    prev = s

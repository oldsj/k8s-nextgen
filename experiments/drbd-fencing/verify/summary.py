#!/usr/bin/env python3
"""summary.py [PREFIX...]: one line per run folder: acks, after-cut acks, lost, split brain, identical, promotion result."""
import json, os, re, sys
D = os.path.join(os.path.dirname(os.path.abspath(__file__)), "runs")
pre = sys.argv[1:]
for d in sorted(os.listdir(D), key=lambda x: os.path.getmtime(os.path.join(D, x))):
    if pre and not any(d.startswith(p + "-") for p in pre): continue
    vf = os.path.join(D, d, "verify.json")
    if not os.path.exists(vf): continue
    v = json.load(open(vf)); pr = ""
    w2 = os.path.join(D, d, "w2.log")
    if os.path.exists(w2):
        L = [l for l in open(w2) if l.startswith(("P ", "PROMOTED", "GAVEUP"))]
        if L:
            msgs = sorted(set(" ".join(l.split()[3:])[:70] for l in L if l.startswith("P ") and l.split()[2] != "0"))
            pr = ("PROMOTED" if any(l.startswith("PROMOTED") for l in L) else "refused") + f" ({len(L)} tries; {'; '.join(msgs)[:160]})"
    print(f"{d:16} acks={v['acks']} afterCut={v.get('acks_after_cut')} lost={v['lost']} pAfterProm={v['p_acks_after_promotion']} "
          f"sb={v['split_brain_lines']} same={v.get('identical')} {'NOT-SYNCED ' if v.get('synced') is False else ''}{'UNSAFE' if v['unsafe'] else 'ok'} | R: {pr}")

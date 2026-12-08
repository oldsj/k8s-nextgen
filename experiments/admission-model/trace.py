#!/usr/bin/env python3
"""Print a TLC JSON trace (out/NAME.trace.json) as numbered steps showing only what changed."""
import json, sys

def o(r):  # an object row
    if r["phase"] == "none":
        return "absent"
    ref = "" if r["refName"] == "none" else (" ref " + r["refName"] + ("->#%d" % r["refId"] if r["rsv"] else " unresolved"))
    return "%s uses %d%s %s" % (r["name"] if r["name"] != "-" else "decision", r["uses"], ref, r["phase"])

def ent(e):
    rid = "/".join(map(str, e["rid"])) if e["rid"][0] != "env" else "env"
    rows = ", ".join("#%d=%s" % (r["id"], o(r["rec"])) for r in e["rows"])
    pol = " policy+%d/%d" % (e["dver"], e["dneed"]) if e["dver"] else ""
    return "[%s %s%s%s%s]" % (e["kind"], rid, " approved" if e["appr"] else "", (" " + rows) if rows else "", pol)

def msg(m):
    rid = "/".join(map(str, m["rid"]))
    if m["type"] == "req":
        b = m["body"]
        return "req %s %s %s%s%s" % (rid, b["op"], b["name"], (" ref " + b["ref"]) if b["ref"] != "none" else "", " approved" if m["appr"] else "")
    return "reply %s %s" % (rid, "/".join(map(str, m["res"])))

def main(path):
    d = json.load(open(path))
    ce = d["counterexample"]
    states = [s[1] for s in ce["state"]]
    acts = {a[0][0]: a[1] for a in ce["action"]} if ce.get("action") else {}
    prev = None
    for i, s in enumerate(states, 1):
        act = acts.get(i - 1)
        name = "Init" if prev is None else (act["name"] + "(" + ",".join(f"{k}={v}" for k, v in act.get("context", {}).items()) + ")" if act else "?")
        if name == "Next()":
            name = "Admit"
        out = []
        if prev is None:
            out.append("db: " + "; ".join("#%d %s" % (j + 1, o(r)) for j, r in enumerate(s["db"]["obj"]) if r["phase"] != "none"))
            out.append("leader " + s["leader"])
        else:
            for j, (a, b) in enumerate(zip(prev["db"]["obj"], s["db"]["obj"])):
                if a != b: out.append("db #%d=%s" % (j + 1, o(b)))
            for r, v in s["db"]["res"].items():
                if prev["db"]["res"].get(r) != v: out.append("stored %s=%s" % (r, "/".join(map(str, v))))
            if prev["db"]["pol"] != s["db"]["pol"]: out.append("db policy=" + json.dumps(s["db"]["pol"]))
            if len(s["log"]) > len(prev["log"]): out.append("commit rev %d %s" % (len(s["log"]), ent(s["log"][-1])))
            if s["pending"] != prev["pending"]: out.append("pending=" + " ".join(ent(e) for e in s["pending"]))
            for n in s["ov"]:
                for j, (a, b) in enumerate(zip(prev["ov"][n]["obj"], s["ov"][n]["obj"])):
                    if a != b: out.append("overlay %s #%d=%s" % (n, j + 1, o(b)))
            if s["leader"] != prev["leader"]: out.append("leader " + s["leader"])
            for m in s["msgs"]:
                if m not in prev["msgs"]: out.append(msg(m))
            for r, a in s["approvals"].items():
                if prev["approvals"][r] != a: out.append("approval %s: diff %s, policy ver %d, approvers %d" % (r, json.dumps(a["idd"]), a["ver"], a["approvers"]))
            for k in ("hwm", "probe", "inherited"):
                if s[k] != prev[k]: out.append(f"{k}={json.dumps(s[k])}")
        print(f"{i:2d}. {name}: " + "; ".join(out))
        prev = s

main(sys.argv[1])

#!/usr/bin/env python3
"""What the controllers decide and what they say of it, seen from outside: nodes that are no machines
and do as this script says, against a running ngd on a disk store.

Usage: controllers.py BIN      BIN holds ngd and ng-fakenode. It needs no root.

ngd runs with its lengths of time a hundredth of what they are, so that an outcome fails after 6 s
and a node is silent after 0.3 s. The minute between changed facts stays one.

   1. each code: what brings it, its facts as values, its end and the reason for that;
   2. a chain of three workloads whose last exits on start, a cycle of two, a workload that flaps;
   3. a controller that decides about one workload again and again is held by its budget, after a
      kill of ngd too;
   4. an outcome of each state, over a kill between a change and its outcome, and of a delete;
   5. two changes in one hold: only the newer starts;
   6. a node that was cut off comes back with a later execution, and nothing starts;
   7. a volume keeps its workload on its node; a deleted one is set aside with an end, one made under
      its name starts empty, and nothing is decided from a node that says nothing of one;
   8. ngd killed after each decision comes to the same rows as without;
   9. what a node says of itself is written once a minute, the newest, and wakes what waits for it. No
      workload goes to a second node while others are on the first, and it is told so;
  10. at rest for a minute nothing is asked and nothing is written;
  11. no text, fact or evidence tells a tenant of another tenant, or of a node it is not on;
  12. no decided outcome was written again, and an audit finds nothing that was missed;
  13. a copy that is set aside is removed when its time is over, over a restart of ngd too, and an older
      copy of the store takes nothing from a node.

Ends CONTROLLERS PASS or CONTROLLERS FAIL.
"""

import json
import os
import re
import shutil
import threading
import time

from fakes import Ngd, changeset, check, main, path, soon, workload
from machine import DOES, GIB, Machine

MIB = 1 << 20
# What an instance may take beside its declared memory, and what its node is charged beside it.
SANDBOX, CHARGE = 64 * MIB, 72 * MIB
A, B = "root/amber", "root/birch"
# The bytes that each tenant declared: of its workloads' memory and its volumes' size.
DECLARED = {}


def size(text):
    unit = {"Mi": MIB, "Gi": GIB}.get(text[-2:])
    return int(text[:-2]) * unit if unit else int(text)


class Tenant:
    """One tenant's objects, and what is said of them."""

    def __init__(self, ngd, name):
        self.ngd, self.name = ngd, name

    def put(self, name, does=None, args=(), **fields):
        """A workload whose process does this."""
        if does is not None:
            DOES[name] = does
        return self.apply(workload(name, **{"memory": "64Mi", "command": [name, *args], **fields}))

    def apply(self, *changes):
        sizes = [f[k] for c in changes for f in [c.get("fields", {})] for k in ("memory", "size") if k in f]
        DECLARED.setdefault(self.name, set()).update(map(size, sizes))
        return self.ngd.apply(*changes, tenant=self.name)

    def delete(self, *names):
        return self.apply(*[{"op": "delete", "kind": "workload", "name": n} for n in names])

    def rows(self, kind):
        return self.ngd.rows(kind, self.name)

    def instance(self, name):
        return self.rows("instance").get(f"{name}/0")

    def said(self, name, code):
        return self.rows("diagnosis").get(f"{name}/{code.lower()}", {})

    def opens(self, name, code, /, within=10, **facts):
        """The facts of a code once it is open. Those named are what they are; a function says whether."""
        def open_now():
            rows = self.rows("diagnosis")
            d = rows.get(f"{name}/{code.lower()}", {})
            return d.get("state") == "open" and (d, [r["code"] for r in rows.values() if r["target"] == d["target"] and r["state"] == "open"])

        d, beside = soon(f"{name}: {code} opens", open_now, within)
        wanted = {"workload": name, **facts}
        holds = lambda found, fact: wanted[fact](found[fact]) if callable(wanted[fact]) else found[fact] == str(wanted[fact])
        # The one of the revision before stays open until the next is written in its place.
        end = time.monotonic() + within
        while not (set(d["facts"]) == set(wanted) and all(holds(d["facts"], f) for f in wanted)) and time.monotonic() < end:
            time.sleep(0.02)
            d, beside = open_now() or (d, beside)
        found = d["facts"]
        check(f"{name}: the facts of {code}", set(found) == set(wanted), found)
        for fact in wanted:
            check(f"{name}: {fact} of {code}", holds(found, fact), found)
        check(f"{name}: one is open", beside == [code], beside)
        return found

    def ends(self, name, code, *reasons, within=10):
        d = soon(f"{name}: {code} ends", lambda: (d := self.said(name, code)).get("state") == "ended" and d, within)
        check(f"{name}: why {code} ended", d["end_reason"] in reasons, d)

    def outcome(self, done, state, within=10):
        """The outcome of what an apply wrote, once it has come to this."""
        of = lambda: [o for o in self.rows("outcome").values() if o["changeset"] == done["changeset"]]
        o, = soon(f"an outcome is {state}", lambda: (o := of()) and o[0]["state"] == state and o, within)
        return o

    def history(self, row):
        """A row's revisions, the oldest first, each with its fields by name."""
        revisions = self.ngd.call("GET", f"/v1/history?id={row['id']}")
        return sorted(({**{f["name"]: f["value"] for f in r["fields"]}, "rev": r["rev"]} for r in revisions), key=lambda r: int(str(r["rev"]).split(".")[-1]))


def between(least, most):
    return lambda value: least <= int(value) <= most


def codes(a, nodes):
    """Each code, its facts and its end. The nodes that are named here are those it is on."""
    ran = between(0, 20_000)
    port = {"ports": [{"port": 8080}]}
    at = lambda name: soon(f"{name} is placed", lambda: a.instance(name))["node"]

    a.put("absent", {"fault": "ImageNotFound", "detail": "no such tag"})
    a.opens("absent", "R0101", image="example.test/page:1", reason="not-found", error="no such tag")
    DOES["absent"] = {"fault": {"Tool": {"tool": "Runsc", "exit": 3}}, "detail": "a tool's words"}
    a.opens("absent", "R0109", reason="tool-failed", tool="runsc", exit=3, error="a tool's words")
    a.ends("absent", "R0101", "replaced")
    DOES["absent"] = {}
    a.ends("absent", "R0109", "ready")
    a.put("digest", {"fault": {"ImageDigest": {"want": "11" * 32, "got": "22" * 32}}})
    a.opens("digest", "R0101", image="example.test/page:1", reason="other-digest", want="sha256:" + "11" * 32, got="sha256:" + "22" * 32)

    a.put("leaves", {"exit": 3})
    a.opens("leaves", "R0102", code=3, ran=ran)
    # Another revision that fails too: at no time is nothing wrong.
    a.put("leaves", {"exit": 4}, ["again"])
    a.opens("leaves", "R0102", code=4, ran=ran)
    was = [r["state"] for r in a.history(a.said("leaves", "R0102"))]
    check("a revision that is placed ends no diagnosis", set(was) == {"open"}, was)
    a.put("leaves", {}, ["mended"])
    a.ends("leaves", "R0102", "ready")

    a.put("job", {"exit": 2}, lifecycle="job")
    a.opens("job", "R0103", code=2, ran=ran)
    DOES["job"] = {"exit": 0}
    soon("the job is done", lambda: a.instance("job")["state"] == "done")
    a.ends("job", "R0103", "ready")

    a.put("falls", {"exit": 1, "ready": True, "after": 0.5})
    a.opens("falls", "R0104", code=1, ran=between(400, 20_000), ready_for=between(200, 20_000))
    DOES["falls"] = {}
    a.ends("falls", "R0104", "ready")

    a.put("mute", {"silent": {8080: "Nowhere"}}, **port)
    a.opens("mute", "R0105", ran=ran, ready_within=10_000, ports='["8080"]')
    # Nothing changes but how the port answers.
    DOES["mute"] = {"silent": {8080: "OnlyIpv4"}}
    a.opens("mute", "R0110", ran=ran, ready_within=10_000, port=8080)
    a.ends("mute", "R0105", "replaced")
    DOES["mute"] = {}
    a.ends("mute", "R0110", "ready")

    a.put("eats", {"exit": 137, "oom": True})
    a.opens("eats", "R0106", memory=64 * MIB, sandbox=SANDBOX, ran=ran)
    DOES["eats"] = {}
    a.ends("eats", "R0106", "ready")

    a.put("parent", {})
    soon("parent is placed", lambda: a.instance("parent"))
    time.sleep(0.3)
    DOES["parent"] = {"killed": 2}
    a.opens("parent", "R0108", memory=64 * MIB, sandbox=SANDBOX, kills=2, since=ran)
    began = time.monotonic()
    a.ends("parent", "R0108", "ready")
    check("it stays for a while", time.monotonic() - began > 4, time.monotonic() - began)

    a.put("file", {"fault": {"FileDigest": {"path": "/etc/page"}}})
    a.opens("file", "R0114", path="/etc/page", node=at("file"), reason="other-digest")
    DOES["file"] = {}
    a.ends("file", "R0114", "ready")

    a.put("forks", {"exit": 2, "processes": True})
    a.opens("forks", "R0121", code=2, ran=ran)
    DOES["forks"] = {}
    a.ends("forks", "R0121", "ready")

    a.put("large", {}, memory="64Gi")
    a.opens("large", "R0120", need=64 * GIB + CHARGE, memory=64 * GIB)
    a.put("large", {}, outside=[{"destination": "192.0.2.1", "port": 443}])
    a.opens("large", "R0120", need=64 * MIB + CHARGE, memory=64 * MIB, lacks='["outside"]')
    a.apply({"op": "put", "kind": "volume", "name": "wide", "fields": {"class": "pinned", "size": "900Gi"}})
    a.put("large", {}, mounts=[{"volume": "wide", "path": "/data"}])
    a.opens("large", "R0120", need=64 * MIB + CHARGE, memory=64 * MIB, volumes=900 * GIB)
    a.put("large", {})
    a.ends("large", "R0120", "lifted", "replaced")

    before = int(time.time() * 1000)
    a.put("kept", {})
    home = at("kept")
    a.put("kept", hold="recovering")
    a.opens("kept", "R0113", since=between(before, before + 60_000), by="ann")
    soon("nothing of it runs", lambda: a.instance("kept")["state"] == "held")
    a.put("kept", hold="none")
    a.ends("kept", "R0113", "lifted")
    soon("it runs again", lambda: a.instance("kept")["state"] == "placed")

    before = int(time.time() * 1000)
    nodes[home].cut()
    a.opens("kept", "R0117", node=home, since=between(before - 5_000, before + 60_000), then="stays")
    nodes[home].back()
    a.ends("kept", "R0117", "ready", "lifted")

    a.apply({"op": "put", "kind": "volume", "name": "files", "fields": {"class": "pinned", "size": "1Gi"}})
    a.outcome(a.put("first", {}, mounts=[{"volume": "files", "path": "/data"}]), "converged")
    home = at("first")
    nodes[home].cut()
    a.opens("first", "R0117", node=home, since=between(before, before + 60_000), then="volume")
    nodes[home].back()
    a.ends("first", "R0117", "ready", "lifted")
    a.delete("first")
    soon("it is gone", lambda: a.instance("first") is None)
    nodes[home].cut()
    a.put("second", {}, mounts=[{"volume": "files", "path": "/data"}])
    a.opens("second", "R0111", volume="files", node=home)
    nodes[home].back()
    # As above: placed, and ready too if that came before the controller was asked again.
    a.ends("second", "R0111", "ready", "lifted")
    check("its volume's node takes it", at("second") == home, at("second"))

    a.put("asked", {})
    a.outcome(a.put("asks", {}, calls=["asked"]), "converged")
    done = a.put("asks", {"exit": 5}, ["changed"])
    # The answer names the changeset, and its place in the log is not in it.
    a.opens("asks", "R0119", other="asked", changeset=done["changeset"], by="ann", at=between(before, before + 90_000), failing="R0102")
    a.put("asks", args=["changed"], calls=["asked"])
    a.opens("asks", "R0102", code=5, ran=ran)
    a.ends("asks", "R0119", "replaced")
    DOES["asks"] = {}
    a.ends("asks", "R0102", "ready")
    a.delete("digest")
    print("1. each code has its facts, its end and the reason for that")


def causes(a):
    port = {"ports": [{"port": 8080}]}
    mute = {"silent": {8080: "Nowhere"}}
    ident = lambda name: next(r["id"] for r in a.ngd.call("GET", f"/v1/objects?tenant={a.name}&kind=workload") if r["name"] == name)
    ran = between(0, 20_000)
    a.put("third", {"exit": 9})
    a.opens("third", "R0102", code=9, ran=ran)
    a.put("middle", mute, calls=["third"], **port)
    a.opens("middle", "R0107", ran=ran, callee="third", callee_id=ident("third"), callee_code="R0102")
    a.put("front", mute, calls=["middle"], **port)
    a.opens("front", "R0107", ran=ran, callee="middle", callee_id=ident("middle"), callee_code="R0107")
    # One that is not ready as soon as what it calls is has a problem of its own for a moment.
    for name, code in (("third", "R0102"), ("middle", "R0107"), ("front", "R0107")):
        DOES[name] = {}
        a.ends(name, code, "ready", "replaced")
    nothing_is_wrong = lambda: not [d for d in a.rows("diagnosis").values() if d["state"] == "open"]
    soon("nothing is wrong", nothing_is_wrong)

    # Two that call each other, each of which only waits: neither is the other's cause.
    a.apply(workload("left", memory="64Mi", command=["left"], calls=["right"], **port), workload("right", memory="64Mi", command=["right"], calls=["left"], **port))
    DOES["left"] = DOES["right"] = mute
    for name in ("left", "right"):
        a.opens(name, "R0105", ran=ran, ready_within=10_000, ports='["8080"]')
    # One has a fault of its own, and the other names it.
    DOES["right"] = {"exit": 7}
    a.opens("right", "R0102", code=7, ran=ran)
    a.put("left", mute, ["again"], calls=["right"], **port)
    a.opens("left", "R0107", ran=ran, callee="right", callee_id=ident("right"), callee_code="R0102")
    DOES["left"] = DOES["right"] = {}
    a.ends("right", "R0102", "ready")
    # As above, the left one may be ready a moment later than what it calls.
    a.ends("left", "R0107", "ready", "replaced")
    soon("nothing is wrong", nothing_is_wrong)

    a.put("flaps", {}, **port)
    soon("it is placed", lambda: a.instance("flaps"))
    until = time.monotonic() + 6
    while time.monotonic() < until:
        DOES["flaps"] = {} if DOES["flaps"] else mute
        time.sleep(0.15)
    DOES["flaps"] = {}
    a.ends("flaps", "R0105", "ready")
    wrote = len(a.history(a.said("flaps", "R0105")))
    check("its bucket lets it write six times and once more for each refill", 6 <= wrote <= 14, wrote)
    print(f"2. a cause is followed through three workloads and not around two; one that flapped 40 times had its diagnosis written {wrote} times")


def budget(a):
    """A person's holds make a controller decide three times each, for as long as this goes on. It
    has 20 decisions in hand and one more every 0.3 s, which a kill in the middle does not change."""
    a.put("loops", {})
    soon("it runs", lambda: a.instance("loops"))
    instances = lambda: a.ngd.controllers()["instances"]
    began, held, killed = time.monotonic(), 0, 0
    while time.monotonic() < began + 10:
        for hold, state in (("recovering", "held"), ("none", "placed")):
            a.put("loops", hold=hold)
            until = time.monotonic() + 0.4
            while a.instance("loops")["state"] != state and time.monotonic() < until:
                held += instances()["held"]
        if held and not killed and time.monotonic() > began + 5:
            a.ngd.kill()
            killed = len(a.history(a.instance("loops")))
    wrote, most = len(a.history(a.instance("loops"))), 21 + int((time.monotonic() - began) / 0.3)
    check("the budget bounds what is written, over a kill too", held and killed >= 20 and killed + 5 < wrote <= most, (held, killed, wrote, most))
    soon("what was held is decided", lambda: not instances()["held"] and a.instance("loops")["state"] == "placed")
    print(f"3. a controller that decided about one workload again and again wrote {wrote} times in 10 s, of {most} that it may, and {killed} of them before a kill")


def outcomes(a, nodes):
    done = a.put("good", {})
    o = a.outcome(done, "converged")
    check("what it converged by", o["evidence"]["generation"] == "1" and int(o["evidence"]["ready_ms"]) >= 100, o)
    first = a.put("good", {}, ["second"])
    a.ngd.kill()
    a.outcome(first, "converged")

    one, two = (a.put("good", {}, [n]) for n in ("third", "fourth"))
    # The first may be ready before the second is written, and is then what it was.
    o = soon("it is decided", lambda: next((o for o in a.rows("outcome").values() if o["changeset"] == one["changeset"] and o["state"] != "progressing"), None))
    check("it is the later one's", o["state"] == "converged" or o["superseded_by"] == two["changeset"], o)

    bad = a.put("bad", {"exit": 4})
    a.outcome(bad, "progressing", 3)
    a.ngd.kill()
    o = a.outcome(bad, "failed", 15)
    seen = (o["reason"], o["evidence"].get("code"), json.loads(o["evidence"].get("facts", "{}")).get("code"), o["evidence"].get("node"))
    check("what it failed by", seen == ("diagnosed", "R0102", "4", a.instance("bad")["node"]), o)
    a.put("bad", {}, ["mended"])
    time.sleep(1)
    check("it stays so", a.outcome(bad, "failed") == o, a.outcome(bad, "failed"))

    # A delete converges once nothing of it is left on its node, and has failed when that is not told.
    gone = a.delete("bad")
    check("nothing of it is left", a.outcome(gone, "converged") and a.instance("bad") is None, a.instance("bad"))
    a.put("stuck", {})
    node = soon("it is placed", lambda: a.instance("stuck"))["node"]
    nodes[node].cut()
    gone = a.delete("stuck")
    o = a.outcome(gone, "failed", 15)
    check("it may run there still", (o["reason"], o["evidence"]) == ("node-silent", {"node": node}), o)
    nodes[node].back()
    soon("it is stopped", lambda: a.instance("stuck") is None)
    print("4. outcomes: progressing, converged, failed and superseded, over a kill, and of a delete")


def holds(a):
    a.put("page", {})
    soon("it runs", lambda: (i := a.instance("page")) and i["state"] == "placed")
    a.put("page", hold="recovering")
    soon("it is held", lambda: a.instance("page")["state"] == "held")
    one = a.put("page", {}, ["one"], hold="recovering")
    two = a.put("page", {}, ["two"], hold="recovering")
    was = a.instance("page")["generation"]
    a.put("page", {}, ["two"], hold="none")
    soon("it runs again", lambda: a.instance("page")["state"] == "placed")
    runs = next(r for name, r in a.rows("placement").items() if name.startswith("page/0"))
    check("one generation, of the newer", (runs["generation"], runs["command"], runs["reason"]) == (was + 1, ["page", "two"], "lifted"), runs)
    check("each has an outcome", len({o["changeset"] for o in a.rows("outcome").values()} & {one["changeset"], two["changeset"]}) == 2)
    print("5. of two changes in one hold only the newer started")


def cut_off(a, nodes):
    a.outcome(a.put("island", {}), "converged")
    i = a.instance("island")
    node = nodes[i["node"]]
    node.cut()
    ident = i["id"].replace("-", "")
    DOES["island"] = {"exit": 6, "after": 0.1, "times": 3}
    soon("its node ran it again", lambda: node.count[ident] == 4)
    node.back()
    now = soon("the ends are counted", lambda: (i := a.instance("island"))["failures"] == 3 and i)
    time.sleep(1)
    now = a.instance("island")
    check("nothing was started", (now["generation"], now["state"], node.count[ident]) == (i["generation"], "placed", 4), now)
    check("each end is stored once", len(now["last_end"]["ends"].split()) == 3 and now["last_end"]["code"] == "6", now)
    print("6. a node that was cut off came back with a later execution: its ends are stored, and nothing started")


def volumes(a, nodes):
    a.apply({"op": "put", "kind": "volume", "name": "data", "fields": {"class": "pinned", "size": "4Gi"}})
    a.put("db", {}, mounts=[{"volume": "data", "path": "/data"}])
    home = soon("it is placed", lambda: a.instance("db"))["node"]
    fixed = lambda: next((r for r in a.rows("volume_node").values() if r["name"].startswith("data")), None)
    check("its volume is fixed there", fixed()["node"] == home, fixed())
    soon("its node has made it", lambda: fixed()["contents"] == "existing")
    done = a.ngd.asked("POST", "/v1/apply", changeset([workload("other", memory="64Mi", mounts=[{"volume": "data", "path": "/data"}])], a.name))
    check("a second one that mounts it", done.returncode != 0 and "R0302" in done.stdout + done.stderr, done.stdout)
    # Made again at once, it starts when the first has stopped. A node checks that no two have one.
    DOES["db"] = {"stops": 1}
    a.delete("db")
    a.put("db", {"stops": 1}, mounts=[{"volume": "data", "path": "/data"}])
    ran = lambda: [r for r in nodes[home].runs.values() if r["command"][0] == "db"]
    time.sleep(0.5)
    check("the first is stopping", len(ran()) == 1 and ran()[0]["stops"] < float("inf"), ran())
    soon("the second runs", lambda: ran() and ran()[0]["ready"])
    check("no two had it at once", not any(n.twice for n in nodes.values()), [n.twice for n in nodes.values()])
    a.delete("db")
    soon("it is gone", lambda: a.instance("db") is None and not ran())
    # The others have more room than its node now.
    free = nodes[home].memory * GIB - sum(int(p["charge"]) for t in (A, B) for p in a.ngd.rows("placement", t).values() if p["node"] == home)
    a.put("ballast", {}, memory=str(free - 750 * MIB))
    filled = soon("it is filled", lambda: a.instance("ballast"))["node"]
    a.put("db", {}, ["again"], mounts=[{"volume": "data", "path": "/data"}], memory="600Mi")
    check("it goes to its volume", soon("it is placed", lambda: a.instance("db"))["node"] == home, a.instance("db"))
    a.delete("ballast")
    print(f"7. a volume keeps its workload on its node{', which had the least room' if filled == home else ''}")


def volume_ends(a, nodes):
    volume = lambda name, **fields: {"op": "put", "kind": "volume", "name": name, "fields": {"class": "pinned", "size": "1Gi", **fields}}
    delete = lambda kind, name: {"op": "delete", "kind": kind, "name": name}
    mounts = lambda name: [{"volume": name, "path": "/data"}]
    # A row's name ends with a part of its volume's identity: two volumes have had this name.
    where = lambda i: next((r for r in a.rows("volume_node").values() if r["name"].endswith(i[-8:])), {})
    of = lambda name: next(o["id"] for o in a.ngd.call("GET", f"/v1/objects?tenant={a.name}&kind=volume") if o["name"] == name)
    bare = lambda i: i.replace("-", "")
    warned = lambda *changes: [w["code"] for w in a.ngd.call("POST", "/v1/plan", changeset(changes, a.name)).get("warnings", [])]

    def refused(code, *changes):
        done = a.ngd.asked("POST", "/v1/apply", changeset(changes, a.name))
        check(f"refused with {code}", done.returncode != 0 and code in done.stdout, done.stdout)

    def has(name):
        i = soon(f"{name} is placed", lambda: a.instance(name))
        return i, nodes[i["node"]], lambda: [m for r in nodes[i["node"]].runs.values() if r["instance"] == bare(i["id"]) and r["ready"] for m in r["mounts"]]

    a.apply(volume("deed"))
    a.put("keeps", {}, mounts=mounts("deed"))
    i, node, mounted = has("keeps")
    first = of("deed")
    soon("it is made", lambda: where(first).get("contents") == "existing" and mounted() == [bare(first)])
    refused("P0525", volume("deed", size="2Gi"))
    refused("P0104", volume("deed", replacements=1))
    other = workload("keeps", memory="64Mi", command=["keeps", "other"], mounts=mounts("deed"))
    check("the plan of a change says that there is a gap", "W0304" in warned(other), warned(other))

    # Deleted and declared again under its name while its node hears of neither.
    node.cut()
    leaves = [workload("keeps", memory="64Mi", command=["keeps"]), delete("volume", "deed")]
    check("the plan of the delete says what becomes of the data", "W0301" in warned(*leaves), warned(*leaves))
    a.apply(*leaves)
    comes = [volume("deed"), workload("keeps", memory="64Mi", command=["keeps"], mounts=mounts("deed"))]
    check("the plan says that the data does not come along", "W0302" in warned(*comes), warned(*comes))
    a.apply(*comes)
    second = of("deed")
    node.back()
    soon("a new generation has the new volume", lambda: mounted() == [bare(second)] and a.instance("keeps")["generation"] > i["generation"])
    soon("the old one is set aside, with an end", lambda: (w := where(first)).get("state") == "aside" and int(w["due_ms"]) > 0)
    soon("the new one is made", lambda: where(second).get("contents") == "existing")
    check("the node has both", node.disk == {**node.disk, bare(first): "Aside", bare(second): "Made"}, node.disk)
    check("no two had one at once", not node.twice, node.twice)

    # A node that comes back and has nothing to say of them yet.
    before = [where(first), where(second)]
    node.cut()
    node.late = True
    node.back()
    time.sleep(1.5)
    check("its silence decides nothing", [where(first), where(second)] == before, (before, where(first), where(second)))
    node.late = False
    soon("it runs again", mounted)

    # Two are aside, and the group has little free until the older one has gone.
    a.apply(delete("workload", "keeps"), delete("volume", "deed"))
    soon("the second is set aside", lambda: where(second).get("state") == "aside")
    node.room = lambda disk: (95 * GIB, 5 * GIB) if bare(first) in disk else (50 * GIB, 50 * GIB)
    soon("the older one goes before its time", lambda: not where(first) and bare(first) not in node.disk, 70)
    time.sleep(1)
    check("and no other", where(second).get("state") == "aside" and node.disk[bare(second)] == "Aside", (where(second), node.disk))

    # One that is there, and whose file system is not as it was made: no empty one is offered.
    a.apply(volume("loss"))
    a.put("loses", {}, mounts=mounts("loss"))
    i, node, mounted = has("loses")
    lost = of("loss")
    soon("it is made", lambda: where(lost).get("contents") == "existing" and mounted())
    with node.lock:
        node.faults[bare(lost)] = {"VolumeFailed": {"volume": bare(lost)}}
        node.end(bare(i["id"]), {"signal": 9})
    a.opens("loses", "R0112", volume="loss", node=node.name, reason="failed")
    check("the store does not have that it is lost", where(lost)["state"] == "fixed", where(lost))
    refused("P0104", volume("loss", replacements=1))
    del node.faults[bare(lost)]
    soon("it runs again", mounted, 40)

    # One whose data is not there any more.
    with node.lock:
        node.end(bare(i["id"]), {"signal": 9})
        del node.disk[bare(lost)]
    a.opens("loses", "R0112", volume="loss", node=node.name, reason="missing")
    soon("the store has that it is lost", lambda: where(lost).get("state") == "lost")
    check("the plan says that the data is given up", "W0303" in warned(volume("loss", replacements=1)), "")
    a.apply(volume("loss", replacements=1))
    a.ends("loses", "R0112", "ready", "replaced")
    now = soon("an empty one is made", lambda: (w := where(lost)).get("contents") == "existing" and w)
    check("once", (now["state"], now["replacement"]) == ("fixed", 1) and node.disk[bare(lost)] == "Made", now)
    a.delete("loses")
    print("   one made again under a name is empty, what is set aside has an end, and silence ends nothing")


def ends_over_restarts(ngd, nodes):
    # 7 days are 20 s from here on.
    ngd.options[-1] = "30240"
    ngd.kill()
    a = Tenant(ngd, A)
    put = lambda name: a.apply({"op": "put", "kind": "volume", "name": name, "fields": {"class": "pinned", "size": "1Gi"}}, workload(f"uses-{name}", memory="64Mi", command=[name], mounts=[{"volume": name, "path": "/data"}]))
    delete = lambda name: a.apply({"op": "delete", "kind": "workload", "name": f"uses-{name}"}, {"op": "delete", "kind": "volume", "name": name})
    row = lambda name: next((r for r in a.rows("volume_node").values() if r["name"].startswith(name + "/")), {})

    def made(name):
        put(name)
        soon(f"{name} is made", lambda: row(name).get("contents") == "existing", 20)
        i = next(o["id"] for o in ngd.call("GET", f"/v1/objects?tenant={A}&kind=volume") if o["name"] == name)
        return nodes[row(name)["node"]], i.replace("-", "")

    node, i = made("brief")
    delete("brief")
    soon("it is set aside", lambda: row("brief").get("state") == "aside")
    began, due = time.monotonic(), row("brief")["due_ms"]
    time.sleep(6)
    ngd.kill()
    check("a restart moves no end", row("brief")["due_ms"] == due and node.disk[i] == "Aside", row("brief"))
    soon("it goes when its time is over", lambda: not row("brief") and i not in node.disk, 40)
    check("and not before", time.monotonic() - began > 19, time.monotonic() - began)

    ngd.options[-1] = "100"
    ngd.kill()
    node, first = made("earlier")
    stop = lambda: (ngd.process.kill(), ngd.process.wait())
    stop()
    shutil.copytree(path("store"), path("older"))
    ngd.start()
    other, second = made("later")
    delete("earlier")
    soon("it is set aside", lambda: node.disk[first] == "Aside")
    stop()
    shutil.rmtree(path("store"))
    os.rename(path("older"), path("store"))
    ngd.start()
    soon("what the older store holds is there, with its data", lambda: node.disk[first] == "Made", 20)
    soon("the node has a set of the older store", lambda: other.connected.is_set() and other.version is not None and second not in other.volumes)
    time.sleep(2)
    check("what it knows nothing of stays", other.disk[second] == "Made", other.disk)
    print("13. a copy went when its time was over, counted over a restart; an older copy of the store took nothing from a node")


def scenario(t, each):
    """Changes that come to several decisions each; `each` waits until all is decided."""
    port = {"ports": [{"port": 8080}]}
    t.apply({"op": "put", "kind": "volume", "name": "store", "fields": {"class": "pinned", "size": "1Gi"}})
    DOES["trips"] = {"exit": 3, "times": 1}
    each(t.put("web", {}, **port))
    each(t.put("trips"))
    each(t.put("keeps", {}, mounts=[{"volume": "store", "path": "/data"}]))
    each(t.put("web", {}, ["two"], calls=["keeps"], **port))
    each(t.put("web", {}, ["two"], hold="recovering", **port))
    each(t.put("web", {}, ["two"], hold="none", **port))
    each(t.delete("trips"))


def outline(t):
    """A tenant's rows that decisions wrote, without what names or times them."""
    drop = {"id", "rev", "target", "target_rev", "changeset", "superseded_by", "workload_rev", "address", "node", "due_ms", "last_end", "full_ms", "instance", "workload", "volume", "placement", "secret_versions", "identities"}
    names = {r["id"]: r["name"] for r in t.ngd.call("GET", f"/v1/objects?tenant={t.name}&kind=workload")}
    out = []
    for kind in ("instance", "placement", "diagnosis", "outcome", "volume_node"):
        for r in t.rows(kind).values():
            row = {k: v for k, v in r.items() if k not in drop}
            row["name"] = names.get(r.get("target"), "one that is deleted") if kind == "outcome" else re.sub("[0-9a-f]{8}.*", "", r["name"])
            for of in ("facts", "evidence"):
                row[of] = {k: v for k, v in (row.get(of) or {}).items() if k not in ("ran", "ready_ms", "since", "ran_ms")}
            # One that ended while its node was cut off is run again there, in the same generation.
            if row["name"] == "one that is deleted":
                row["evidence"].pop("generation", None)
            # How long a wait is differs by the instance.
            row["backoff_ms"] = bool(int(row.get("backoff_ms") or 0))
            out.append(json.dumps([kind, row], sort_keys=True))
    return sorted(out)


def kills(ngd):
    """The same changes in two tenants, in one of them with ngd killed after each decision."""
    calm, shot = Tenant(ngd, "root/calm"), Tenant(ngd, "root/shot")
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t.name.split("/")[1], "fields": {"memory": "8Gi"}} for t in (calm, shot)])
    count = [0]

    def until_decided(t, kill):
        def wait(done):
            seen, still = done["index"], time.monotonic()
            while time.monotonic() < still + 1.2:
                new = ngd.call("GET", f"/v1/decisions?tenant={t.name}&from={seen}")["decisions"]
                if new:
                    seen, still = max((d["index"] for d in new), key=lambda i: int(i.split(".")[-1])), time.monotonic()
                    if kill:
                        ngd.kill()
                        count[0] += 1
                elif any(o["state"] == "progressing" for o in t.rows("outcome").values()):
                    still = time.monotonic()
                time.sleep(0.02)
        return wait

    scenario(calm, until_decided(calm, False))
    scenario(shot, until_decided(shot, True))
    want, got = outline(calm), outline(shot)
    check("the same rows", got == want, "\n" + "\n".join(sorted(set(want) ^ set(got))))
    check("after many kills", count[0] >= 15, count)
    for t in (calm, shot):
        t.delete("web", "keeps")
        soon("all is stopped", lambda: not t.rows("instance"))
    print(f"8. ngd killed {count[0]} times, after each decision, came to the same {len(got)} rows")


# A change of less than a twentieth is not written.
STEP = 9 * GIB


class Facts(threading.Thread):
    """Node facts that change every second until 20 s after the store has some of them, and when it
    has them: a minute after the node's hello, and a minute after that. The second time the node
    delivers something more, which a workload lacks."""

    def __init__(self, ngd, machine):
        super().__init__(daemon=True)
        self.ngd, self.machine, self.seen, self.sent = ngd, machine, [], 0
        self.start()

    def row(self):
        return self.ngd.rows("node_facts")[self.machine.name]

    def run(self):
        until = None
        while until is None or time.monotonic() < until or self.sent != self.seen[-1][1]:
            try:
                used = self.row()["disk"]["used"] // STEP
            except Exception:
                # ngd is killed now and then.
                time.sleep(0.1)
                continue
            if not self.seen or self.seen[-1][1] != used:
                self.seen.append((time.monotonic(), used))
            if until is None and len(self.seen) == 2:
                until = time.monotonic() + 20
            if until is None or time.monotonic() < until:
                self.sent += 1
                with self.machine.lock:
                    self.machine.facts = self.machine.says(["Calls", "Outside"] if until else ["Calls"], disk=self.sent * STEP)
            time.sleep(1)

    def judge(self, waits):
        self.join(200)
        check("the newest is written", not self.is_alive() and self.seen[-1][1] == self.sent, (self.seen, self.sent))
        apart = [b[0] - a[0] for a, b in zip(self.seen[1:], self.seen[2:])]
        check("once a minute at most", len(self.seen) >= 3 and all(gap > 57 for gap in apart), self.seen)
        soon("what waits is told what it lacks now", lambda: waits.said("zephyr-reaches", "R0120")["facts"]["lacks"] == '["a path between nodes"]')
        check("it is placed nowhere", waits.instance("zephyr-reaches") is None, waits.instance("zephyr-reaches"))
        print(f"9. {self.sent} changes of a node's facts were written {len(self.seen) - 1} times, a minute apart, the newest last, and woke what waited for them")


def tenants(ngd):
    return [Tenant(ngd, f"root/{name}") for name in ngd.rows("tenant") if name != "root"]


def tells_nothing(ngd):
    """Over every row and decision of the run: what a tenant reads names no other tenant and no object
    of one, no node that nothing of its own is or was on, and no bytes but those it declared."""
    nodes, prefix = set(ngd.rows("node")), {A: "onyx-", B: "zephyr-"}
    said, on = {}, {}
    for t in tenants(ngd):
        texts, at = [d["reason"] for d in ngd.call("GET", f"/v1/decisions?tenant={t.name}")["decisions"]], set()
        for kind in ("instance", "placement", "diagnosis", "outcome", "volume_node"):
            for row in t.rows(kind).values():
                for r in t.history(row):
                    at |= {r["node"]} if r.get("node") else set()
                    texts += [json.dumps(r[f]) for f in ("facts", "evidence", "reason", "last_end", "name") if r.get(f)]
        # The rows of a workload that is gone are gone: where it was, the reason of its placement tells.
        at |= {n for n in nodes for x in texts if re.search(rf"placement.*, on {n}\b", x)}
        said[t.name], on[t.name] = texts, at
    check("both have rows", all(len(said[t]) > 3 for t in (A, B)), {t: len(x) for t, x in said.items()})
    for t, texts in said.items():
        others = [x.split("/")[1] for x in said if x != t] + [p for x, p in prefix.items() if x != t]
        check(f"{t} reads of no other tenant", not (found := [x for x in texts if any(n in x for n in others)]), found[:3])
        # A time, in milliseconds, is no figure of a node, and nor is a part of an identity.
        declared = {n + c for n in DECLARED[t] for c in (0, SANDBOX, CHARGE)} | {SANDBOX}
        numbers = lambda x: map(int, re.findall(r"(?<![0-9a-zA-Z.\-])\d{7,15}(?![0-9a-zA-Z\-])", x))
        foreign = [(n, x) for x in texts for n in numbers(x) if n not in declared and abs(n / 1000 - time.time()) > 3600]
        check(f"{t} reads no figure of a node", not foreign, foreign[:3])
        elsewhere = [x for x in texts for n in nodes - on[t] if n in x]
        check(f"{t} reads of no node it is not on", not elsewhere, (elsewhere[:3], on[t]))
    check(f"{B} is not on every node", on[B] < nodes, on[B])
    print(f"11. in {sum(map(len, said.values()))} texts, facts and reasons no tenant reads of another, nor of a node that is none of its own")


def run():
    ngd = Ngd("--shorter-times", "100")
    delivers = ("delivers", "Calls,Volumes")
    nodes = {n: Machine(ngd, n, memory, "group", str(group), *delivers) for n, memory, group in (("quartz", 7, 21), ("basalt", 11, 23), ("granite", 13, 27))}
    # One that nothing is placed on, though it has room for the least and comes to deliver what one asks for.
    facts = Facts(ngd, Machine(ngd, "pumice", 1, "delivers", "Calls"))
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {"memory": "200Gi"}} for t in (A, B)])
    a, b = Tenant(ngd, A), Tenant(ngd, B)

    # The other tenant has a page that runs, and through all that follows two that no node takes: one is
    # too large, and what the other asks for only a node without work comes to deliver.
    b.put("zephyr-page", {})
    b.put("zephyr-wide", {}, memory="20Gi")
    b.opens("zephyr-wide", "R0120", need=20 * GIB + CHARGE, memory=20 * GIB)
    b.put("zephyr-reaches", {}, outside=[{"destination": "192.0.2.1", "port": 443}])
    b.opens("zephyr-reaches", "R0120", need=64 * MIB + CHARGE, memory=64 * MIB, lacks='["outside"]')
    a.put("onyx-page", {"exit": 1, "times": 2})

    codes(a, nodes)
    causes(a)

    budget(a)
    outcomes(a, nodes)
    holds(a)
    cut_off(a, nodes)
    volumes(a, nodes)
    volume_ends(a, nodes)
    facts.judge(b)
    # A kill is followed by a grace, a node by its connection: longer ones than the rest needs.
    ngd.options = [*ngd.options[:-1], "20"]
    ngd.kill()
    kills(ngd)

    # And shorter again: what is over after a while is over sooner.
    ngd.options[-1] = "100"
    ngd.kill()
    left = lambda: [o["name"] for t in tenants(ngd) for o in t.rows("outcome").values() if o["state"] == "progressing"]
    soon("every outcome is decided", lambda: not left(), 60)
    time.sleep(10)
    before, at = ngd.controllers(), ngd.last()
    time.sleep(60)
    after = ngd.controllers()
    check("nothing was asked", after == before, [(before[c], after[c]) for c in after if before[c] != after[c]])
    check("nothing was written", ngd.last() == at, (at, ngd.last()))
    print("10. at rest for a minute nothing was asked and nothing was written")

    tells_nothing(ngd)
    rewritten = [(o["name"], states) for t in (a, b) for o in t.rows("outcome").values() if len(states := [r["state"] for r in t.history(o) if r["state"] != "progressing"]) != 1]
    check("an outcome is decided once", not rewritten, rewritten)
    ngd.audited()
    print("12. each outcome was decided once, and an audit finds nothing that was missed")
    ends_over_restarts(ngd, nodes)


if __name__ == "__main__":
    main("CONTROLLERS", run)

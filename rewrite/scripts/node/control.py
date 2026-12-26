#!/usr/bin/env python3
"""What wakes a controller and what does not, seen from outside: fake nodes against a running ngd on
a disk store, and what GET /v1/controllers counts.

Usage: control.py BIN      BIN holds ngd and ng-fakenode. It needs no root.

  1. a person's right ends in the store when their token runs out or is taken out of the file, with
     nobody calling the API, and who works on is answered;
  2. a workload that no node has room for is placed when another is deleted and its node has
     stopped it, and 200 reports of another instance in between ask about that one alone;
  3. a node that is not heard yet, after a kill of ngd, and one that went silent start nothing, and
     another that is heard and has more room is given none of their work;
  4. a workload deleted and made again while its node is away is placed once that is back, and the
     first instance is stopped there;
  5. a workload goes only to a node that delivers what it asks for, and what it calls is sent
     there, declared before it or after; a gateway is sent to its own node, again when its address
     changes, and dropped there when it moves to another;
  6. a node is removed, and another machine joins under its name: the first is told so, by its key
     and for good, and the second gets nothing of it. A workload with no volume is placed again with
     its identity and its address, and one whose volume is on the first waits. The break: with
     nodes found by their names again (`node_of` in ng-control) the second is given that one too, and
     has an empty volume to make;
  7. 1,000 changes in one tenant do not hold up one in another;
  8. at rest for a minute nothing is asked, however often the nodes report;
  9. an audit finds nothing that was missed.

Ends CONTROL PASS or CONTROL FAIL.
"""

import os
import queue
import shutil
import subprocess
import time
import uuid

from fakes import BIN, Ngd, Node, check, fresh, main, path, running, soon, workload


class Living(Node):
    """A node that runs what it is asked to."""

    def __init__(self, join, key, *how):
        self.join, self.key = join, key
        super().__init__(join, key, *how)
        check(f"node {key}", "Welcome" in self.opening, self.opening)
        self.has, self.calls, self.gateways, self.version = {}, {}, {}, None

    def lives(self, applied=None):
        self.report([running(i, e, g) for i, (e, g) in self.has.items()], applied or self.version)

    def settle(self, still=0.5):
        """Takes every set that comes, until none has for a while."""
        while True:
            try:
                m = self.heard.get(timeout=still)
            except queue.Empty:
                return
            check(f"node {self.key}", m is not None, "the connection was closed")
            if "SetBegin" in m:
                whole = m["SetBegin"]["from"] is None
                asked = {} if whole else {i: g for i, (_, g) in self.has.items()}
                self.gateways = {} if whole else self.gateways
            elif "Put" in m and "Instance" in m["Put"]:
                asked[m["Put"]["Instance"]["id"]] = m["Put"]["Instance"]["generation"]
            elif "Put" in m and "Call" in m["Put"]:
                self.calls[m["Put"]["Call"]["name"]] = m["Put"]["Call"]
            elif "Put" in m and "Gateway" in m["Put"]:
                self.gateways[m["Put"]["Gateway"]["id"]] = m["Put"]["Gateway"]["address"]
            elif "Drop" in m and "Gateway" in m["Drop"]:
                self.gateways.pop(m["Drop"]["Gateway"], None)
            elif "Drop" in m and "Instance" in m["Drop"]:
                asked.pop(m["Drop"]["Instance"], None)
            elif "SetEnd" in m:
                self.version = m["SetEnd"]["version"]
                kept = {i: x for i, x in self.has.items() if asked.get(i) == x[1]}
                self.has = {**{i: (fresh(), g) for i, g in asked.items()}, **kept}
                self.lives()


def written():
    """When a file of the store was last written: what ngd does, seen with no request that would have it
    do more."""
    return max(os.stat(os.path.join(folder, f)).st_mtime_ns for folder, _, files in os.walk(path("store")) for f in files)


def ends(ngd):
    bob, carol = ngd.person("bob", "6s"), ngd.person("carol")
    granted = lambda: sorted(next(f["value"] for f in r["fields"] if f["name"] == "actor") for r in ngd.call("GET", "/v1/objects?tenant=root&kind=grant"))
    people = lambda: {n: r["id"] for n, r in ngd.rows("actor").items() if n in ("ann", "bob", "carol")}
    was = people()
    check("each has an actor and a grant", len(was) == 3 and granted() == sorted(was.values()), (was, granted()))
    time.sleep(2)
    before = written()
    time.sleep(1.5)
    check("nothing is written at rest", written() == before)
    soon("the end of a line is written", lambda: written() != before)
    time.sleep(1.5)
    before = written()
    ngd.forget(carol)
    soon("the end of a person is written", lambda: written() != before)
    time.sleep(1.5)
    before = written()
    now = people()
    check("who ran out keeps the actor, and who is removed does not", now == {n: was[n] for n in ("ann", "bob")}, now)
    check("neither has a grant", granted() == [was["ann"]], granted())
    check("no request had to write it", written() == before)
    of = {"id": 1, "name": "of", "type": {"base": "ref", "ref": "actor"}}
    ngd.apply({"op": "put", "kind": "kind", "name": "badge", "fields": {"class": "declared", "fields": [of]}})
    ngd.refused("P0402", {"op": "put", "kind": "badge", "name": "b", "fields": {"of": "ann"}})
    owner, ngd.token = ngd.token, bob
    ngd.refused("A0100", workload("w"))
    ngd.token = owner
    print("1. a right that runs out, and one that is taken away, end in the store with nobody asking")


def removed(ngd):
    """A node is removed, and the next one has its name, as much memory and a volume group too."""
    how = ["memory", "120", "group", "100", "delivers", "Volumes"]
    instance = lambda name: ngd.rows("instance").get(f"{name}/0")

    def told(*a):
        n = Node(*a)
        n.close()
        return n.opening.get("Refused")

    first = Living(ngd.join("gone"), "k-gone", *how)
    first.lives()
    ngd.apply({"op": "put", "kind": "volume", "name": "disk", "fields": {"class": "pinned", "size": "60Gi"}})
    # It has the most room by far. Neither fits on another node then: the one by its memory, and the
    # other by its volume.
    stays = lambda **more: workload("stays", memory="64Mi", mounts=[{"volume": "disk", "path": "/data"}], **more)
    ngd.apply(workload("moves", memory="60Gi"), stays())
    soon("both are placed there", lambda: all((r := instance(n)) and r["node"] == "gone" for n in ("moves", "stays")))
    first.settle()
    was = {n: instance(n) for n in ("moves", "stays")}

    asked = ngd.asked("POST", "/v1/node/remove", {"name": "two", "request_id": str(uuid.uuid4())})
    check("a node that a gateway names is not removed", "A0105" in asked.stdout + asked.stderr, asked)
    ngd.refused("P0528", {"op": "delete", "kind": "node", "name": "gone"})
    last = ngd.last()
    plan = ngd.remove("gone", plan=True)
    says = ([w["name"] for w in plan["stops"]], [v["name"] for v in plan["volumes"]])
    check("a plan says what stops and which volumes stay on the machine", says == (["moves", "stays"], ["disk"]), plan)
    check("and writes nothing", ngd.last() == last, ngd.last())
    done = ngd.remove("gone")
    check("the removal says the same", (done["stops"], done["volumes"]) == (plan["stops"], plan["volumes"]), done)
    check("its open session is told", (said := first.until("Refused")) == "Removed", said)
    check("and is over", first.next() is None)
    check("its facts are gone", "gone" not in ngd.rows("node_facts"))
    check("its key is told so again", (said := told(first.join, "k-gone", "no-token")) == "Removed", said)
    for name in was:
        soon(f"{name} waits", lambda: instance(name)["state"] == "waiting")
    why = lambda: [d["facts"] for d in ngd.rows("diagnosis").values() if d["state"] == "open" and d["facts"].get("removed") == "gone"]
    soon("the one with a volume says why", why)

    old = shutil.copy(first.join, path("join-old"))
    second = Living(ngd.join("gone"), "k-next", *how)
    check("the join file of the first is good for nothing", (said := told(old, "k-other")) == "NotAdmitted", said)
    check("and its key is not the second's", (said := told(second.join, "k-gone")) == "Removed", said)
    second.lives()
    moved = soon("the other is placed on the second", lambda: (r := instance("moves"))["state"] == "placed" and r)
    # Which has it decided again, with a node there that has the name and the room.
    ngd.apply(stays(command=["/new"]))
    second.settle(1)
    same = lambda r: (r["id"], r["address"])
    check("it is the same instance, at its address", same(moved) == same(was["moves"]) and moved["generation"] == 2, moved)
    check("the second runs that alone", list(second.has) == [moved["id"].replace("-", "")], second.has)
    waits = instance("stays")
    check("the one with a volume waits still, for no empty one", (waits["state"], waits["generation"]) == ("waiting", 1), waits)
    places = ngd.rows("volume_node").values()
    check("and its volume is where it was", len(places) == 1 and all(v["state"] == "fixed" for v in places), places)

    # Nothing waits for a word of the first.
    ngd.apply(*[{"op": "delete", "kind": k, "name": n} for k, n in (("workload", "stays"), ("volume", "disk"), ("workload", "moves"))])
    soon("what was on the first is forgotten", lambda: instance("stays") is None and not ngd.rows("volume_node"))
    ngd.remove("gone")
    soon("and what was on the second", lambda: instance("moves") is None)
    print("6. nothing of a removed node passes to the next of its name, and its work goes on elsewhere or waits")


def run():
    ngd = Ngd()
    ends(ngd)
    one = Living(ngd.join("one"), "k1")
    one.lives()
    one.settle()
    instance = lambda name: ngd.rows("instance").get(f"{name}/0")
    ident = lambda row: row["id"].replace("-", "")
    figures = lambda name="instances": ngd.controllers()[name]

    def still(what=lambda: figures()["asked"], seconds=0.5):
        """What it is, once it has not moved for a while."""
        while True:
            before = what()
            time.sleep(seconds)
            if what() == before:
                return before

    ngd.apply(workload("big", memory="5Gi"))
    # It is told of as not ready a hundred times. Where that takes longer than the time it has to be
    # ready, each would open a diagnosis, and the last would wait for minutes to end (ADR 0028).
    ngd.apply(workload("small", memory="64Mi", ready_within="10m"))
    soon("both are placed", lambda: instance("big") and instance("small"))
    one.settle()
    ngd.apply(workload("next", memory="4Gi"))
    before = still()
    check("it waits", instance("next") is None and figures()["waiting"] == 1, figures())
    small = ident(instance("small"))
    for n in range(200):
        # It is ready, or it is not: news each time, of this instance alone.
        states = [running(i, e, g) for i, (e, g) in one.has.items()]
        for s in states:
            if s["instance"] == small and n % 2 == 0:
                s["phase"]["Running"]["readiness"] = {"NotReady": {"ports": []}}
        one.report(states, one.version)
        soon("the report is news", lambda: figures()["asked"] > before + n)
    asked = still()
    check("200 reports asked about one instance", asked == before + 200, (before, asked))
    check("it still waits", instance("next") is None, instance("next"))
    ngd.apply({"op": "delete", "kind": "workload", "name": "big"})
    still()
    check("its room is taken for as long as it may run", instance("next") is None, instance("next"))
    one.settle()
    soon("it is placed", lambda: instance("next"), 3)
    one.settle()
    check("the other one is gone", instance("big") is None, instance("big"))
    print("2. room made by a delete places what waits for it once the node has stopped the first, and nothing else asks about it")

    two = Living(ngd.join("two"), "k2", "memory", "16")
    two.lives()
    two.settle()
    ngd.apply(workload("away", memory="1Gi"))
    soon("it is where the rest is", lambda: (r := instance("away")) and r["node"] == "one")
    one.settle()
    rows = lambda: (ngd.rows("instance"), ngd.rows("placement"))
    was = rows()
    one.close()
    ngd.apply(workload("away", memory="1Gi", command=["/new"]), workload("after", memory="64Mi"))
    still()
    check("nothing is started for a node that went silent", rows() == was, rows())
    ngd.kill()
    two = Living(two.join, "k2", "no-token", "memory", "16")
    two.lives()
    two.settle()
    still()
    check("nothing is started for a node that is not heard yet, nor on the one that is", rows() == was, rows())
    print("3. a node that is silent, and one that is not heard yet, start nothing, and no other node has their work")

    first = instance("away")
    ngd.apply({"op": "delete", "kind": "workload", "name": "away"})
    ngd.apply(workload("away", memory="64Mi"))
    # By their whole names, which rows() cuts to one.
    named = lambda: [r["name"] for r in ngd.call("GET", "/v1/objects?tenant=root&kind=instance") if r["name"].startswith("away/")]
    still()
    check("the new one waits, and the first is not forgotten", named() == [first["name"]], named())
    one = Living(one.join, "k1", "no-token")
    one.has = {ident(r): (fresh(), r["generation"]) for r in was[0].values()}
    one.lives()
    one.settle()
    soon("the new one is placed, and the first is gone", lambda: len(named()) == 1 and named() != [first["name"]])
    one.settle()
    has = sorted(ident(r) for r in ngd.rows("instance").values())
    check("the first is stopped", sorted(one.has) == has and ident(first) not in has, one.has)
    soon("what waited for the node is placed there", lambda: (r := instance("after")) and r["node"] == "one")
    check("the second node has none of it", two.has == {}, two.has)
    print("4. a workload made again under its name is placed once its node is back, and the first stops there")

    ngd.apply(workload("callee", memory="64Mi", ports=[{"port": 8080}]), workload("caller", memory="64Mi", calls=["callee"]))
    soon("what is called is placed", lambda: instance("callee"))
    still()
    check("no node delivers calls", instance("caller") is None, instance("caller"))
    one.close()
    one = Living(one.join, "k1", "no-token", "delivers", "Calls")
    one.has = {ident(r): (fresh(), r["generation"]) for r in ngd.rows("instance").values() if r["node"] == "one"}
    one.lives()
    soon("it goes to the node that does", lambda: (r := instance("caller")) and r["node"] == "one")
    one.settle()
    callee = instance("callee")
    call = one.calls.get("callee", {})
    seen = (call.get("ports"), [a["instance"] for a in call.get("at", [])], [a["address"] for a in call.get("at", [])])
    check("what it may reach is sent", seen == ([8080], [ident(callee)], [callee["address"]]), call)
    check("nothing is left out", ngd.call("GET", "/v1/controllers")["left_out"] == 0)
    # Nothing of the caller's changes when what it calls is declared after it runs.
    ngd.apply(workload("early", memory="64Mi", calls=["late"]))
    soon("the caller is placed", lambda: instance("early"))
    one.settle()
    check("nothing is there to call", "late" not in one.calls, one.calls)
    ngd.apply(workload("late", memory="64Gi"))
    one.settle()
    check("a call to what no node has room for", one.calls.get("late", {}).get("at") == [], one.calls)
    ngd.apply(workload("late", memory="64Mi"))
    late = soon("what it calls is placed", lambda: instance("late"))
    one.settle()
    check("and where it is", [a["address"] for a in one.calls["late"]["at"]] == [late["address"]], one.calls["late"])
    print("5. a workload that calls another is placed where calls are delivered, and its node is told whom it may reach")

    def sent(node, address):
        ngd.apply({"op": "put", "kind": "gateway", "name": "edge", "fields": {"node": node, "address": address}})
        for n in (one, two):
            n.settle()
        return ident(ngd.rows("gateway")["edge"]), one.gateways, two.gateways

    edge, at_one, at_two = sent("one", "192.0.2.10")
    check("a gateway is sent to its own node", (at_one, at_two) == ({edge: "192.0.2.10"}, {}), (at_one, at_two))
    _, at_one, at_two = sent("one", "192.0.2.11")
    check("and its new address", (at_one, at_two) == ({edge: "192.0.2.11"}, {}), (at_one, at_two))
    _, at_one, at_two = sent("two", "192.0.2.11")
    check("and to the node it moves to", (at_one, at_two) == ({}, {edge: "192.0.2.11"}), (at_one, at_two))
    print("   and a gateway is sent to its own node alone")
    # What is left of them would have the rest beside it.
    ngd.apply(*[{"op": "delete", "kind": "workload", "name": name.split("/")[0]} for name in ngd.rows("instance")])
    one.settle()
    soon("nothing is left", lambda: not ngd.rows("instance"))
    removed(ngd)

    three = Living(ngd.join("three"), "k3", "memory", "120")
    three.lives()
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t, "fields": {"memory": "70Gi"}} for t in ("a", "b")])
    still()
    for part in range(4):
        ngd.apply(*[workload(f"w{part}-{n}", memory="32Mi") for n in range(250)], tenant="root/a")
    applied = ngd.apply(workload("w", memory="32Mi"), tenant="root/b")["index"]
    number = lambda index: int(index.split(".")[1])
    soon("the other tenant's is placed", lambda: ngd.rows("instance", "root/b"), 20)
    placed = number(ngd.call("GET", "/v1/decisions?tenant=root/b")["decisions"][0]["index"])
    left = 1000 - len(ngd.rows("instance", "root/a"))
    check("the first tenant's are not all placed", left > 0, left)
    check("it waited for two of them at most", placed - number(applied) <= 3, (applied, placed))
    print(f"7. one change was decided {placed - number(applied)} entries after it, with {left} of another tenant's still to do")

    soon("all are placed", lambda: len(ngd.rows("instance", "root/a")) == 1000, 60)
    for n in (one, two, three):
        n.settle(1)
    # Each is ready for a while before that is written.
    left = lambda: [o["name"] for t in ("root", "root/a", "root/b") for o in ngd.rows("outcome", t).values() if o["state"] == "progressing"]
    soon("every outcome is decided", lambda: not left(), 60)
    # A wait of theirs that comes due in the minute would ask.
    soon("no diagnosis waits for a time", lambda: figures("diagnoses")["waiting"] == 0, 120)
    still(seconds=2)
    before = ngd.controllers()
    for _ in range(60):
        for n in (one, two, three):
            n.lives()
        time.sleep(1)
    after = ngd.controllers()
    check("nothing was asked", after == before, [(before[c], after[c]) for c in after if before[c] != after[c]])
    check("hardly a decision was refused", all(c["refused"] < 10 for c in before.values()), before)
    print("8. at rest for a minute nothing was asked, over 180 reports of 1,000 instances")
    ngd.audited()
    print("9. what an audit asks about every object finds nothing that was missed")


main("CONTROL", run)

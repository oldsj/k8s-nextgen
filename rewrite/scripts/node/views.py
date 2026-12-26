#!/usr/bin/env python3
"""What a person reads, seen from outside: nodes that are no machines and do as this script says,
against a running ngd on a disk store. It compares figures and codes, and no sentence.

Usage: views.py BIN      BIN holds ngd, ng-fakenode, nextgen and examples/routes. It needs no root.

ngd runs with its lengths of time a hundredth of what they are, as for controllers.py.

   1. each code that controllers.py brings about: explain and problems have the facts of the stored
      row, the words have the figures of the facts, and each command that is printed runs;
   2. what a problem comes from, against the rows followed here: a chain of three workloads, a circle
      of two and one of three; and a decision that its budget holds, by explain and by the page;
   3. what-if against what then happens: a node that falls silent, and one that starts again;
   4. output by its position, a gap in it, followed, of the last three generations, whether each ended
      by itself or was replaced, and of a node that is away; an actor's two asks at a node, and its
      eight waits;
   5. a declared file goes to the node that runs its workload, and to no other;
   6. a volume by what its node says of it: not ready, in use, each reason that its node cannot give
      it for, lost, and after its deletion until when its data is kept;
   7. what a tenant learns: every route is asked by a reader, a writer and an agent of one tenant
      about what is another's, what is not there and what is its own. What is hidden and what is not
      there give the same bytes, and nothing of the other tenant, of no node but its own, of what a
      node's volume group is called and has free, and of no folder of the control plane is in any. Of a
      secret of its own whose value is lost it is told what the stored diagnosis tells, and of a copy
      of its own that is set aside when it goes, and not that another's goes first; of a fault of its
      node, that there is one and not the node's words; each command that is printed for it is one it
      may run;
   8. after a start what no node has said is not known, and not wrong;
   9. all that was asked wrote nothing.

Ends VIEWS PASS or VIEWS FAIL.
"""

import base64
import hashlib
import json
import os
import re
import shlex
import subprocess
import threading
import time
import uuid
from urllib.parse import urlencode

import controllers
from controllers import CHARGE, GIB, MIB, SANDBOX, Tenant, causes, codes
from fakes import BIN, RUNNING, SERVER, Ngd, check, main, path, soon, workload
from machine import DOES, GROUP, PRINTS, Machine

A, B = controllers.A, controllers.B
# Beside amber in what-if.
C = "root/clover"
# What a node that has no room for a volume says it has.
FREE = 7_654_321
# How long what is deleted is kept, in milliseconds: a hundredth of 7 days.
KEPT = 6_048_000


def credential(ngd, who, token):
    """The file that the command line reads for one of them."""
    file = path(f"credential-{who}")
    with open(os.open(file, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "w") as f:
        json.dump({"server": SERVER, "authority": [ngd.pin], "token": token}, f)
    return file


class Asks:
    """One person's requests, each with its status, its head and its body as it came."""

    def __init__(self, ngd, *who):
        made = subprocess.run([f"{BIN}/ngd", "token", "add", path("tokens"), *who], capture_output=True, text=True, check=True)
        self.token = made.stdout.split()[-1]
        self.process = subprocess.Popen([f"{BIN}/ng-fakenode", "calls", SERVER, ngd.pin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        RUNNING.append(self.process)
        self.lock = threading.Lock()
        soon("the token is known", lambda: self.ask("GET", "/v1/kinds?" + urlencode({"tenant": who[2]}))[0] == 200)

    def ask(self, method, where, body=None):
        with self.lock:
            self.process.stdin.write(json.dumps([self.token, method, where, "" if body is None else json.dumps(body)]) + "\n")
            self.process.stdin.flush()
            line = self.process.stdout.readline()
        check(f"{method} {where} is answered", line, "ng-fakenode ended")
        status, head, text = json.loads(line)
        return status, re.sub("(?im)^date: .*\r?\n?", "", head), text

    def get(self, what, **q):
        """An answer that must be one."""
        status, _, body = self.ask("GET", f"/v1/{what}?{urlencode(q)}")
        check(f"{what} {q}", status == 200, body)
        return json.loads(body)

    def refused(self, what, **q):
        """A refusal's status, code and head."""
        status, head, body = self.ask("GET", f"/v1/{what}?{urlencode(q)}")
        check(f"{what} {q} is refused", status >= 400, body)
        return status, json.loads(body)["code"], head


# ---- What a text says, read back: each figure in it with how exact it is. ----

BYTES = {"bytes": 1, "KiB": 1 << 10, "MiB": 1 << 20, "GiB": 1 << 30, "TiB": 1 << 40}
TIMES = {"d": 86_400_000, "h": 3_600_000, "min": 60_000, "s": 1000}


def sizes(text):
    return [(float(n) * BYTES[u], BYTES[u] / 20 if "." in n else 0) for n, u in re.findall(r"(\d+(?:\.\d+)?) (bytes|[KMGT]iB)", text)]


def lengths(text):
    out = []
    for m in re.finditer(r"(\d+(?:\.\d+)?) (d|h|min|s)\b(?: (\d+) (h|min|s)\b)?", text):
        ms = float(m[1]) * TIMES[m[2]] + (int(m[3]) * TIMES[m[4]] if m[3] else 0)
        out.append((ms, TIMES[m[4] or m[2]] if ms >= 60_000 else 50))
    return out


def moments(text):
    of = lambda t: time.mktime(time.strptime(t + " UTC", "%Y-%m-%d %H:%M:%S %Z")) - time.timezone
    return [(of(t) * 1000, 999) for t in re.findall(r"(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) UTC", text)]


def level(holds):
    """Whether several reads agree. What they are about may have ended between two of them."""
    try:
        return holds()
    except (KeyError, ValueError, IndexError):
        return False


class Told(Tenant):
    """A tenant whose every problem is also read by a person, as it opens."""

    ROOT = None
    DECLARED = {}
    seen, ran = set(), set()

    def opens(self, name, code, /, within=10, **facts):
        found = super().opens(name, code, within, **facts)
        self.reads(name, code)
        return found

    def reads(self, name, code):
        """The words of an open code against its row."""

        def same():
            row = self.said(name, code)
            page = self.ROOT.get("explain", tenant=self.name, kind="workload", name=name)
            listed = [p for p in self.ROOT.get("problems", tenant=self.name)["problems"] if p["name"] == name]
            is_same = row["facts"] == self.said(name, code)["facts"] and [p["code"] for p in page["problems"]] == [p["code"] for p in listed] == [code]
            return is_same and (row, page, listed[0])

        row, page, p = soon(f"{name}: {code} is told", lambda: level(same))
        check(f"{name}: the facts of {code}", p["facts"] == row["facts"] == page["problems"][0]["facts"], (p, row))
        check(f"{name}: both say the same of {code}", p == page["problems"][0], (p, page["problems"][0]))
        self.figures(p)
        self.runs(p)
        self.seen.add(code)

    def figures(self, p):
        """Each fact that the declared text of its code names is in the words, as the figure it is."""
        declared, facts = self.DECLARED[p["code"]], p["facts"]
        names = lambda line: set(re.findall(r"\{([a-z_]+)\}", line))
        lines = declared["message"].split("\n")
        told = [(p["words"], x) for n, x in enumerate(lines) if n == 0 or names(x) <= set(facts)]
        if "help" in p:
            told.append((p["help"], declared["help"]))
        for text, line in told:
            for f in declared["facts"]:
                if f["name"] not in names(line) or f["name"] not in facts:
                    continue
                v, unit = facts[f["name"]], f["type"].get("unit")
                if unit or f["name"] in ("since", "at"):
                    have = (sizes if unit == "bytes" else lengths if unit == "duration" else moments)(text)
                    check(f"{p['code']}: {f['name']} is said", any(abs(int(v) - n) <= by for n, by in have), (v, have, text))
                elif f["type"]["base"] == "list":
                    check(f"{p['code']}: {f['name']} is said", f["name"] == "lacks" or all(x in text for x in json.loads(v)), (v, text))
                elif f["name"] not in ("reason", "part"):
                    check(f"{p['code']}: {f['name']} is said", v in text, (v, text))
        # A number of bytes or of milliseconds as it is stored is no word.
        check(f"{p['code']}: no raw figure", not re.search(r"(?<![0-9a-f:-])\d{7,}(?![0-9a-f-])", p["words"] + p.get("help", "")), p)

    def runs(self, p):
        check(f"{p['code']} has a next command", p["next"], p)
        for command in p["next"]:
            # One for each code, and any that names another object.
            word = (p["code"], command.replace(p["name"], ""))
            if word in self.ran:
                continue
            self.ran.add(word)
            done = subprocess.run([f"{BIN}/{shlex.split(command)[0]}", *shlex.split(command)[1:]], capture_output=True, text=True, env={**os.environ, "NEXTGEN_CREDENTIAL": path("credential-root")})
            check(f"{p['code']}: {command} runs", done.returncode == 0 and done.stdout, done.stdout + done.stderr)

    def deepest(self, name):
        """What a problem comes from, by the rows: its code, its workload, and those on the way."""
        rows = {r["target"]: r for r in self.rows("diagnosis").values() if r["state"] == "open"}
        names = {r["id"]: r["name"] for r in self.ngd.call("GET", f"/v1/objects?tenant={self.name}&kind=workload")}
        at = next(i for i, n in names.items() if n == name)
        way, been = [], {at}
        while "callee_id" in rows[at]["facts"]:
            at = rows[at]["facts"]["callee_id"]
            way.append(names[at])
            if at in been:
                return "cycle", None, way
            been.add(at)
        return "problem", (rows[at]["code"], names[at]), way

    def comes_from(self, name, want=None):
        """The cause that is told is the one that the rows lead to."""

        def same():
            is_, first, way = self.deepest(name)
            p, = [p for p in self.ROOT.get("problems", tenant=self.name)["problems"] if p["name"] == name]
            c = p.get("cause") or {}
            told = (c.get("is", "problem"), (c.get("problem") or p)["code"], (c.get("problem") or p)["name"], c.get("through", []), c.get("steps", 0))
            real = (is_, *(first or (p["code"], name)), way, len(way))
            return told == real and (told[:3] if want is None else told[:3] == want and told)

        return soon(f"{name}: its cause", lambda: level(same))


def rows_open(ngd):
    """Every open diagnosis of the tenants of what-if, without what names a time."""
    out = set()
    for t in (A, C):
        for d in ngd.rows("diagnosis", t).values():
            if d["state"] == "open":
                facts = {k: v for k, v in d["facts"].items() if k not in ("since", "ran", "ran_ms", "ready_for")}
                out.add((t, d["facts"]["workload"], d["code"], json.dumps(facts, sort_keys=True)))
    return out


def told_open(problems):
    return {(p["tenant"], p["name"], p["code"], json.dumps({k: v for k, v in p["facts"].items() if k not in ("since", "ran", "ran_ms", "ready_for")}, sort_keys=True)) for p in problems}


def what_if(ngd, root, nodes, a, c):
    port, large = {"ports": [{"port": 8080}]}, {"memory": "900Mi"}
    for t, prefix in ((a, "onyx"), (c, "petal")):
        t.apply(*[{"op": "put", "kind": "volume", "name": f"{prefix}-disk{n}", "fields": {"class": "pinned", "size": "1Gi"}} for n in range(3)])
        for n in range(3):
            t.put(f"{prefix}-calm{n}", {}, **large)
            t.put(f"{prefix}-mute{n}", {"silent": {8080: "Nowhere"}}, **port, **large)
            t.put(f"{prefix}-keeps{n}", {}, **large, mounts=[{"volume": f"{prefix}-disk{n}", "path": "/data"}])
    where = lambda: {(t.name, n.split("/")[0]): i for t in (a, c) for n, i in t.rows("instance").items()}
    open_ = lambda: soon("all is decided", lambda: not [o for t in (a, c) for o in t.rows("outcome").values() if o["state"] == "progressing"] and rows_open(ngd), 30)
    counts = []
    for form in ("silent", "rebooted"):
        before = open_()
        at = where()
        # The node with the most sorts of them.
        home = max(nodes, key=lambda n: len({k[1].split("-")[-1][:4] for k, i in at.items() if i["node"] == n}))
        its = {k for k, i in at.items() if i["node"] == home and i["state"] == "placed"}
        last = ngd.last()
        told = root.get("what-if", node=home, form=form)
        check("it wrote nothing", ngd.last() == last, (last, ngd.last()))
        check("it says what it leaves out", told["limits"] and told["node"] == home, told)
        opens, ends = told_open(told["opens"]), told_open(told["ends"])
        decided = {(o["tenant"], o["name"]) for o in told["objects"] if o["controller"] == "instances" and "decides" in o["then"]}
        check("each object is on that node", {(o["tenant"], o["name"]) for o in told["objects"] if o["kind"] == "workload"} == its and all(o["node"] == home for o in told["objects"]), (told["objects"], its))
        if form == "silent":
            nodes[home].cut()
        else:
            nodes[home].reboot()
        # Its problems open and end as was told, and nothing else does while it stays so.
        want = (before - ends) | opens
        soon(f"what follows of a node that is {form} is what was told", lambda: rows_open(ngd) == want, 5) if form == "silent" else time.sleep(1)
        for _ in range(8):
            time.sleep(0.2)
            now = rows_open(ngd)
            check(f"nothing else opens of a node that is {form}", now == want, (sorted(now - want), sorted(want - now)))
        moved = {k for k, i in where().items() if i["generation"] != at.get(k, {}).get("generation")}
        check(f"each that is decided about, and no other: {form}", moved == decided and decided == (its if form == "rebooted" else set()), (moved, decided, its))
        counts.append((len(its), len(opens), len(ends)))
        if form == "silent":
            nodes[home].back()
            soon("it is as before", lambda: rows_open(ngd) == before, 20)
    code = root.refused("what-if", node="nothing", form="silent")[:2]
    check("a node that is not there", code == (404, "H0101"), code)
    for t, prefix in ((a, "onyx"), (c, "petal")):
        t.delete(*[f"{prefix}-{w}{n}" for w in ("calm", "mute", "keeps") for n in range(3)])
    soon("they are gone", lambda: not where(), 20)
    print(f"3. a node with {counts[0][0]} workloads fell silent: {counts[0][1]} problems opened and {counts[0][2]} ended, those that were told; one with {counts[1][0]} started again, and each got the generation that was told")


def logs(ngd, root, nodes, b):
    of = lambda name, **q: root.ask("GET", "/v1/logs?" + urlencode({"tenant": B, "name": name, **q}))

    def read(name, **q):
        status, head, body = of(name, **q)
        check(f"the output of {name} {q}", status == 200 and "nosniff" in head.lower(), body)
        line, _, rest = body.partition("\n")
        return json.loads(line), rest

    PRINTS["zephyr-says"] = "".join(chr(97 + n % 26) for n in range(60))
    b.put("zephyr-says", {})
    check("nothing of it has run" , of("zephyr-says")[0] in (200, 404))
    soon("it has output", lambda: of("zephyr-says")[0] == 200)
    text = PRINTS["zephyr-says"]
    head, body = read("zephyr-says", most=10)
    check("its last bytes", body == text[-10:] and (head["from"], head["ended"], head["missing"], head["generation"]) == (50, False, 0, 1), (head, body))
    head, body = read("zephyr-says", **{"from": 5}, most=20)
    check("from a position on", body == text[5:25] and head["from"] == 5, (head, body))
    # It writes on, and its node keeps the last hundred bytes.
    began, more = time.monotonic(), "".join(chr(65 + n % 26) for n in range(100))
    threading.Timer(1.2, lambda: PRINTS.update({"zephyr-says": text + more})).start()
    head, body = read("zephyr-says", **{"from": 60}, wait_ms=8000)
    check("what is followed comes once it is written", body == more and 1 < time.monotonic() - began < 4, (head, body))
    head, body = read("zephyr-says", **{"from": 20})
    check("a gap is told as one", (head["from"], head["missing"]) == (60, 40) and body == more, head)
    began = time.monotonic()
    head, body = read("zephyr-says", **{"from": 160}, wait_ms=1500)
    check("a wait ends with nothing", body == "" and 1 < time.monotonic() - began < 3 and not head["ended"], head)

    # Each ends by itself at once, and its next generation has output of its own.
    DOES["zephyr-ends"] = {"exit": 3, "after": 0.05}
    PRINTS["zephyr-ends"] = "one that ended"
    b.put("zephyr-ends")
    newest = soon("four have ended", lambda: (i := b.instance("zephyr-ends")) and i["generation"] >= 5 and i, 30)["generation"]
    DOES["zephyr-ends"] = {"exit": 3, "after": 1000}
    newest = soon("one runs", lambda: (i := b.instance("zephyr-ends"))["state"] == "placed" and i, 30)["generation"]
    for g in range(newest - 3, newest):
        head, body = read("zephyr-ends", generation=g)
        check(f"generation {g} of {newest}", head["ended"] and head["generation"] == g and body == PRINTS["zephyr-ends"], (head, body))
    status = root.refused("logs", tenant=B, name="zephyr-ends", generation=newest + 7)[:2]
    check("a generation that never was", status == (404, "H0102"), status)

    # Each is replaced by another revision, whose changes leave nothing of its end in the store.
    PRINTS["zephyr-turns"] = "one that was replaced"
    for g in range(1, 6):
        b.put("zephyr-turns", {}, [str(g)])
        i = soon("the next one runs", lambda: (i := b.instance("zephyr-turns")) and i["generation"] == g and i)
        its = lambda of: [e["generation"] for e in list(of.values()) if e["instance"] == i["id"].replace("-", "")]
        soon("and its node has that one alone", lambda: its(nodes[i["node"]].runs) == [g] and not its(nodes[i["node"]].ended))
    for g in (2, 3, 4):
        head, body = read("zephyr-turns", generation=g)
        check(f"generation {g} of 5", head["ended"] and (head["generation"], head["newest"]) == (g, 5) and body == PRINTS["zephyr-turns"], (head, body))
    status = root.refused("logs", tenant=B, name="zephyr-turns", generation=1)[:2]
    check("one that its node has no more", status == (404, "H0102"), status)

    # A node that does not say: an actor has two asks there, and a third is refused at once.
    PRINTS["zephyr-mutes"] = None
    b.put("zephyr-mutes", {})
    home = soon("it is placed", lambda: b.instance("zephyr-mutes"))["node"]
    soon("it runs", lambda: any(r["command"][0] == "zephyr-mutes" for r in list(nodes[home].runs.values())))
    time.sleep(0.2)
    reader = [Asks(ngd, "rhea", "reader", B, "never") for _ in range(3)]
    other, got = Asks(ngd, "otto", "reader", B, "never"), {}
    ask = lambda n, who, name: got.update({n: (time.monotonic(), who.ask("GET", "/v1/logs?" + urlencode({"tenant": B, "name": name})), time.monotonic())})
    two = [threading.Thread(target=ask, args=(n, reader[n], "zephyr-mutes")) for n in (0, 1)]
    for t in two:
        t.start()
    time.sleep(0.5)
    ask(2, reader[2], "zephyr-says")
    ask(3, other, "zephyr-says")
    for t in two:
        t.join()
    code = lambda n: json.loads(got[n][1][2])["code"]
    check("a third ask of one actor", got[2][1][0] == 429 and code(2) == "Q0103" and got[2][2] - got[2][0] < 1, got[2])
    check("another actor's is answered", got[3][1][0] == 200, got[3])
    check("the two are told that nothing came", [got[n][1][0] for n in (0, 1)] == [504, 504] and code(0) == "S0505", (got[0], got[1]))
    retry = lambda head: int(re.search(r"(?im)^retry-after: (\d+)", head)[1])
    check("when to come again is the same figure twice", retry(got[2][1][1]) == -(-json.loads(got[2][1][2])["retry_ms"] // 1000), got[2])
    nodes[home].cut()
    began = time.monotonic()
    soon("its node has no session", lambda: root.refused("logs", tenant=B, name="zephyr-mutes")[:2] == (503, "S0504"), 3)
    check("it is told at once", time.monotonic() - began < 3)
    nodes[home].back()

    # Eight questions of one actor wait, and a ninth is refused.
    b.put("zephyr-waits", {}, memory="30Gi")
    done = b.put("zephyr-waits", {}, memory="31Gi")
    began, waits, many = time.monotonic(), {}, [Asks(ngd, "rhea", "reader", B, "never") for _ in range(9)]
    wait = lambda n: waits.update({n: (many[n].ask("GET", "/v1/outcomes?" + urlencode({"changeset": done["changeset"], "wait_ms": 4000})), time.monotonic() - began)})
    all_ = [threading.Thread(target=wait, args=(n,)) for n in range(9)]
    for t in all_:
        t.start()
    for t in all_:
        t.join()
    refused = [w for w in waits.values() if w[0][0] == 429]
    held = [w for w in waits.values() if w[0][0] == 200 and w[1] > 3.5]
    check("eight wait and the ninth is told so", len(refused) == 1 and len(held) == 8 and refused[0][1] < 3 and retry(refused[0][0][1]) >= 1, {n: (w[0][0], w[1]) for n, w in waits.items()})
    began = time.monotonic()
    done = b.put("zephyr-quick", {})
    of_it, = root.get("outcomes", changeset=done["changeset"], wait_ms=20_000)["outcomes"]
    check("a wait ends when it is decided", of_it["state"] == "converged" and time.monotonic() - began < 5, of_it)
    b.delete("zephyr-waits", "zephyr-mutes", "zephyr-ends", "zephyr-turns", "zephyr-quick")
    print("4. output by its position, a gap, what comes later, and three generations that ended and three that were replaced; the third ask of one actor at a node and the ninth that waits are refused, and another actor's is not")


def files(nodes, b):
    text = "zephyr's file\n"
    sha256 = hashlib.sha256(text.encode()).hexdigest()
    b.put("zephyr-reads", {}, files=[{"path": "/etc/zephyr", "text": text}])
    home = soon("it is placed", lambda: b.instance("zephyr-reads"))["node"]
    others = [n for n in nodes if n != home]
    check("its node has the content", nodes[home].file(sha256) == text, home)
    check("no other node has", [nodes[n].file(sha256) for n in others] == [None, None], others)
    check("nor has any what nobody declared", nodes[home].file("00" * 32) is None)
    b.put("zephyr-reads", {}, files=[{"path": "/etc/zephyr", "text": "another\n"}])
    soon("nor its own once no workload there has it", lambda: nodes[home].file(sha256) is None)
    b.delete("zephyr-reads")
    print("5. a declared file goes to the node that runs its workload, and to no other")


def bare(ident):
    return ident.replace("-", "")


def volume(name, mib):
    return {"op": "put", "kind": "volume", "name": name, "fields": {"class": "pinned", "size": f"{mib}Mi"}}


def ident(t, name):
    return next(o["id"] for o in t.ngd.call("GET", f"/v1/objects?tenant={t.name}&kind=volume") if o["name"] == name)


def lies(t, i):
    """The row of where a volume is. Its name ends with a part of the volume's identity."""
    return next((r for r in t.rows("volume_node").values() if r["name"].endswith(i[-8:])), {})


def uses(t, name):
    """A workload that mounts the volume."""
    return t.put(f"uses-{name}", {}, mounts=[{"volume": name, "path": "/data"}])


def ends_with(t, name):
    """A volume is deleted with the workload that mounts it."""
    t.apply(*[{"op": "delete", "kind": kind, "name": n} for kind, n in (("workload", f"uses-{name}"), ("volume", name))])


def takes(node, t, name, i):
    """The data of a volume that is in use is gone from its node."""
    with node.lock:
        node.end(bare(t.instance(f"uses-{name}")["id"]), {"signal": 9})
        del node.disk[bare(i)]


def volumes(root, nodes, a):
    is_ = lambda i: root.get("explain", id=i)["volumes"][0]
    comes = lambda i, state, data: soon(f"it is {state} and {data}", lambda: level(lambda: (v := is_(i))["state"] == state and v["data"] == data and v))
    # No node has its volume group yet, as after a boot.
    for n in nodes.values():
        n.late = True
    a.apply(volume("onyx-deed", 130))
    deed = ident(a, "onyx-deed")
    done = uses(a, "onyx-deed")
    comes(deed, "fixed", "not_ready")
    of_it, = root.get("outcomes", changeset=done["changeset"])["outcomes"]
    check("an outcome says what it waits for", of_it["state"] == "progressing" and "onyx-deed" in of_it["why"], of_it)
    for n in nodes.values():
        n.late = False
    comes(deed, "fixed", "mounted")
    soon("a workload has its volumes beside it", lambda: root.get("explain", tenant=A, kind="workload", name="uses-onyx-deed")["volumes"] == [is_(deed)])
    a.outcome(done, "converged")

    # Each reason that a node has, and its own words for the root alone.
    for n, (reason, word) in enumerate((("VolumeNoRoom", "no-room"), ("VolumeForeign", "foreign"), ("VolumeHeld", "held"), ("VolumeFailed", "failed"))):
        name, mib = f"onyx-{word}", 131 + n
        a.apply(volume(name, mib))
        i = ident(a, name)
        for node in nodes.values():
            node.faults[bare(i)] = {reason: {"volume": bare(i), **({"need": mib * MIB, "free": FREE} if word == "no-room" else {})}}
        uses(a, name)
        a.opens(f"uses-{name}", "R0112", volume=name, node=lambda n: n in nodes, reason=word, **({"size": mib * MIB} if word == "no-room" else {}))
        page = root.get("explain", tenant=A, kind="workload", name=f"uses-{name}")
        told = page["volumes"][0]
        check("the root has what the node said", told["data"] == "failed" and GROUP in told["words"] and GROUP in page["instances"][0]["words"], page)
    kept = ident(a, "onyx-no-room")
    for node in nodes.values():
        node.faults.clear()
    for word in ("no-room", "foreign", "held", "failed"):
        a.ends(f"uses-onyx-{word}", "R0112", "ready")

    home = nodes[lies(a, deed)["node"]]
    takes(home, a, "onyx-deed", deed)
    a.opens("uses-onyx-deed", "R0112", volume="onyx-deed", node=home.name, reason="missing")
    comes(deed, "lost", "failed")

    # A deleted one is asked for by its identity.
    ends_with(a, "onyx-no-room")
    told = comes(kept, "aside", "aside")
    check("until when its data is kept", abs(told["until"] - time.time() * 1000 - KEPT) < 5000 and any(abs(told["until"] - at) <= by for at, by in moments(told["words"])), told)
    page = root.get("explain", id=kept)
    waits = [w for c in page["controllers"] if "waits" in c["now"] for w in c["now"]["waits"]["until"]]
    check("and its controller waits for no other time", page["object"]["state"] == "retired" and waits == [{"time": {"at": int(lies(a, kept)["due_ms"]), "clock": "running"}}], page)
    a.delete(*[w["name"] for w in a.rows("workload").values()])
    soon("all is stopped", lambda: not a.rows("instance"), 30)
    print("6. a volume was told as its node had it: not ready, in use, five reasons that it could not be given for, and once deleted until when it is kept")


class Things:
    """What is a tenant's, by the parameters that name it."""

    def __init__(self, ngd, of, tenant, each):
        self.queries, self.contents, self.ids = [], [], {tenant["id"]}
        kinds = ("workload", "volume", "file_content", "secret", "registry", "tenant", "instance", "placement", "diagnosis", "outcome", "volume_node")
        for kind in kinds:
            rows = ngd.call("GET", f"/v1/objects?tenant={of.name}&kind={kind}")
            self.ids |= {r["id"] for r in rows}
            self.contents += [r["name"] for r in rows if kind == "file_content"]
            for r in rows[:each]:
                self.queries += [{"tenant": of.name, "kind": kind, "name": r["name"]}, {"id": r["id"]}]
        sets = [c["id"] for c in ngd.call("GET", f"/v1/changesets?tenant={of.name}")]
        self.ids |= set(sets)
        self.queries += [{"changeset": c} for c in sets[-2:]] + [{"tenant": of.name}, {"tenant": of.name, "from": "1.1"}]

    @staticmethod
    def missing(value):
        """A name that nothing has, as long as this one; of an identity, one of the same time."""
        if re.fullmatch("[0-9a-f-]{36}", value):
            return value[:-8] + uuid.uuid4().hex[:8]
        if value.startswith("root/"):
            return "root/" + "q" * (len(value) - 5)
        return "q" * len(value)


def base64_of(text):
    return base64.b64encode(text.encode()).decode()


def secret(tenant, name, **change):
    return {"tenant": tenant, "name": name, "request_id": str(uuid.uuid4()), **change}


def registry(name, address, user, password, field):
    return {"op": "put", "kind": "registry", "name": name, "fields": {"address": address, "user": user, "password": password, "field": field}}


def loses(t, name):
    """A folder in the place of its value's file: that it cannot be read has the file's whole path."""
    ident = t.ngd.call("GET", f"/v1/object?tenant={t.name}&kind=secret&name={name}")["id"].replace("-", "")
    file, = [f for f in os.listdir(path("store.secrets")) if f.split(".")[1:] == [ident, "1"]]
    os.remove(os.path.join(path("store.secrets"), file))
    os.mkdir(os.path.join(path("store.secrets"), file))


def of_its_secret(ngd, root, people, b, index, one, twice):
    """What those who may not read a secret are told of it: what its tenant's rows say, and no more."""
    made = next(c["id"] for c in ngd.call("GET", f"/v1/changesets?tenant={B}") if c["index"] == index)
    kinds = lambda text: [o["kind"] for o in json.loads(text)["outcomes"]]
    check("the root is told the outcome of a secret", kinds(root.ask("GET", f"/v1/outcomes?changeset={made}")[2]) == ["secret"])
    known = root.get("explain", tenant=B, kind="secret", name="zephyr-key")
    check("and why no node has its value", [l["item"] for l in known["left_out"]] == ["secret version"] and "R0501" in known["left_out"][0]["why"], known)
    check("and what shows more", [p["code"] for p in known["problems"]] == ["R0501"] and known["problems"][0]["next"], known)
    printed = 0
    for who in people:
        ask = lambda where, **q: json.loads(one(who, "GET", where, {"tenant": B, **q})[2])
        row = ngd.rows("diagnosis", B)["zephyr-key/r0501"]
        raw, = [r for r in ask("/v1/objects", kind="diagnosis") if r["name"] == "zephyr-key/r0501"]
        check(f"{who}: the row itself keeps its facts to the root", [f["value"] for f in raw["fields"] if f.get("withheld")] == [None] and "facts" in [f["name"] for f in raw["fields"] if f.get("withheld")], raw)
        all_ = ask("/v1/problems")["problems"]
        p, = [p for p in all_ if p["code"] == "R0501"]
        check(f"{who}: a lost value is told as its row tells it", (p["id"], p["facts"], p["name"]) == (row["target"], row["facts"], row["facts"]["secret"]) and set(p["facts"]) == {"secret", "versions", "error"}, (p, row))
        check(f"{who}: no command that is refused", not p["next"], p)
        check(f"{who}: no outcome of a secret", kinds(one(who, "GET", "/v1/outcomes", {"changeset": made})[2]) == [])
        for where in ("/v1/explain", "/v1/view", "/v1/object", "/v1/history"):
            twice(who, "GET", where, {"tenant": B, "kind": "secret", "name": "zephyr-key"}, ["zephyr-key"])
            twice(who, "GET", where, {"id": row["target"]}, [row["target"]])
        for command in sorted({c for p in all_ for c in p["next"]}):
            done = subprocess.run([f"{BIN}/{shlex.split(command)[0]}", *shlex.split(command)[1:]], capture_output=True, text=True, env={**os.environ, "NEXTGEN_CREDENTIAL": credential(ngd, who, people[who].token)})
            check(f"{who}: {command} runs", done.returncode == 0 and done.stdout, done.stdout + done.stderr)
            printed += 1
    return printed


def wears(t, node, prefix, mib):
    """On one node: a volume that is lost, one that it has no room for, and one that is deleted and
    set aside, whose identity this gives."""
    names = [f"{prefix}-{what}" for what in ("lost", "tight", "worn")]
    t.apply(*[volume(name, mib + n) for n, name in enumerate(names)])
    lost, tight, worn = (ident(t, name) for name in names)
    node.faults[bare(tight)] = {"VolumeNoRoom": {"volume": bare(tight), "need": (mib + 1) * MIB, "free": FREE}}
    for name in names:
        uses(t, name)
    soon("two are in use", lambda: {bare(lost), bare(worn)} <= node.mounted() and all(lies(t, i).get("contents") == "existing" for i in (lost, worn)))
    takes(node, t, names[0], lost)
    ends_with(t, names[2])
    soon("one is set aside", lambda: lies(t, worn).get("state") == "aside")
    soon("one is lost", lambda: lies(t, lost).get("state") == "lost")
    for name in names[:2]:
        soon(f"{name}: R0112", lambda: t.said(f"uses-{name}", "R0112").get("state") == "open")
    return worn


# What a node cannot do for a workload, by the word that its tenant is told.
FAULTS = {"internal": "Internal", "no-room-on-disk": {"NoRoom": {"of": "Disk", "need": 3 * GIB, "free": FREE}}, "tool-failed": {"Tool": {"tool": "MkfsErofs", "exit": 1}}}


def of_its_faults(root, people, one):
    """What is told of a fault that is the node's, whose words beside it name what is the node's."""
    for word in FAULTS:
        known = root.get("explain", tenant=B, kind="workload", name=f"zephyr-{word}")
        check(f"{word}: the root has what the node said", GROUP in known["instances"][0]["words"], known)
        for who in people:
            page = json.loads(one(who, "GET", "/v1/explain", {"tenant": B, "kind": "workload", "name": f"zephyr-{word}"})[2])
            p, = page["problems"]
            more = {"no-room-on-disk": {"need"}, "tool-failed": {"tool", "exit"}}.get(word, set())
            check(f"{who}: {word}, and no word of its node", (p["code"], p["facts"]["reason"], set(p["facts"])) == ("R0109", word, {"workload", "reason", *more}), p)


def of_its_volumes(root, people, b, worn, one):
    """What is told of a copy that is set aside while another tenant's goes before it."""
    waits = lambda page: [w for c in page["controllers"] if "waits" in c["now"] for w in c["now"]["waits"]["until"]]
    known = root.get("explain", id=worn)
    check("the root is told what goes first", [w["row"]["name"][:9] for w in waits(known) if "row" in w] == ["onyx-worn"], known)
    for who in people:
        page = json.loads(one(who, "GET", "/v1/explain", {"id": worn})[2])
        (own,), (it,) = page["volumes"], known["volumes"]
        check(f"{who}: when its copy goes", (own["state"], own["data"]) == ("aside", "aside") and abs(own["until"] - it["until"]) < 1000, (own, it))
        check(f"{who}: and not that another goes first", [list(w) for w in waits(page)] == [["time"]], page)
        all_ = json.loads(one(who, "GET", "/v1/problems", {"tenant": B})[2])["problems"]
        facts = {p["facts"]["reason"]: set(p["facts"]) for p in all_ if p["code"] == "R0112"}
        check(f"{who}: nothing of its node's words", facts == {"missing": {"workload", "volume", "node", "reason"}, "no-room": {"workload", "volume", "node", "reason", "size"}}, facts)


def learns(ngd, root, nodes, a, b):
    """Every route, asked by three of birch about amber, about nothing and about birch."""
    # What only amber has: names, sizes, a value and a person.
    value = "peridot-" + uuid.uuid4().hex
    ngd.call("POST", "/v1/secret/apply", secret(A, "garnet", set={"beryl": base64_of(value)}))
    index = ngd.call("POST", "/v1/secret/apply", secret(B, "zephyr-key", set={"password": base64_of("zephyr")}))["index"]
    a.apply(registry("onyx-registry", "jasper.example/team", "citrine", "garnet", "beryl"))
    b.apply(registry("zephyr-registry", "zephyr.example", "zephyr", "zephyr-key", "password"))
    # What a workload has that reads a secret and has its image from a registry.
    private = lambda address, by, name, field: {"image": f"{address}/page:1", "registry": by, "secrets": [{"secret": name, "field": field, "path": "/run/secrets/it"}]}
    opal = subprocess.run([f"{BIN}/ngd", "token", "add", path("tokens"), "opal", "admin", A, "never"], capture_output=True, text=True, check=True).stdout.split()[-1]
    a.apply({"op": "put", "kind": "volume", "name": "onyx-disk", "fields": {"class": "pinned", "size": "13Gi"}})
    PRINTS["onyx-says"], DOES["onyx-fails"] = "onyx was here", {"exit": 9}
    a.put("onyx-says", {}, memory="77Mi", files=[{"path": "/etc/onyx", "text": "onyx\n"}], mounts=[{"volume": "onyx-disk", "path": "/data"}], **private("jasper.example/team", "onyx-registry", "garnet", "beryl"))
    a.put("onyx-fails", memory="79Mi", calls=["onyx-says"])
    a.put("onyx-wide", {}, memory="37Gi")
    # One that opal wrote.
    theirs, ngd.token = ngd.token, opal
    soon("opal writes", lambda: ngd.asked("POST", "/v1/apply", {"tenant": A, "request_id": str(uuid.uuid4()), "changeset": {"changes": [workload("onyx-opal", memory="83Mi")]}}).returncode == 0)
    ngd.token = theirs
    b.apply({"op": "put", "kind": "volume", "name": "zephyr-disk", "fields": {"class": "pinned", "size": "1Gi"}})
    DOES["zephyr-fails"] = {"exit": 4}
    b.put("zephyr-fails", calls=["zephyr-says", "onyx-says"])
    b.put("zephyr-wide", {}, memory="20Gi")
    for word, fault in FAULTS.items():
        b.put(f"zephyr-{word}", {"fault": fault, "detail": f"/dev/{GROUP}/it: Input/output error"})
        b.opens(f"zephyr-{word}", "R0109", reason=word, **({"need": 3 * GIB} if word == "no-room-on-disk" else {"tool": "mkfs.erofs", "exit": 1} if word == "tool-failed" else {}))
    keeps = {"mounts": [{"volume": "zephyr-disk", "path": "/data"}], "files": [{"path": "/etc/zephyr", "text": "zephyr\n"}], **private("zephyr.example", "zephyr-registry", "zephyr-key", "password")}
    b.put("zephyr-keeps", {}, **keeps)
    for t, name, code in ((a, "onyx-fails", "R0102"), (a, "onyx-wide", "R0120"), (b, "zephyr-fails", "R0102"), (b, "zephyr-wide", "R0120")):
        soon(f"{name}: {code}", lambda: t.said(name, code).get("state") == "open")
    soon("both run", lambda: a.instance("onyx-says") and b.instance("zephyr-keeps"))
    holds = lambda n, sort: [i for (kind, _), i in nodes[n].items.items() if kind == sort]
    for t, name in ((a, "onyx-says"), (b, "zephyr-keeps")):
        home = t.instance(name)["node"]
        soon(f"{home} has a value and a login", lambda: holds(home, "SecretVersion") and any(i["login"] for i in holds(home, "Instance")))
    # On one node both have a volume that is lost, one with no room, and one set aside. The group has
    # little free, and the older copy, which is amber's, goes first and does not go.
    home = nodes[b.instance("zephyr-keeps")["node"]]
    group = home.how.index("group") + 1
    for n in nodes.values():
        if n is not home:
            n.cut()
            had, n.how[group] = n.how[group], "0"
            n.back()
            n.how[group] = had
    first, second = wears(a, home, "onyx", 330), wears(b, home, "zephyr", 230)
    home.stuck.add(bare(first))
    home.room = lambda disk: (95 * GIB, 5 * GIB)
    soon("the older copy is to go", lambda: lies(a, first).get("state") == "removing", 20)
    for t, name in ((a, "garnet"), (b, "zephyr-key")):
        loses(t, name)
        soon(f"{name}: R0501", lambda: t.said(name, "R0501").get("state") == "open", 20)
    b.put("zephyr-keeps", {}, ["again"], **keeps)
    soon("no node is sent what is lost", lambda: root.get("explain", tenant=B, kind="secret", name="zephyr-key")["left_out"])
    # What each waits for holds still, so that two answers differ by what is asked alone.
    DOES["onyx-fails"] = DOES["zephyr-fails"] = {"exit": 4, "after": 1000}
    rests = lambda: soon("nothing progresses", lambda: not [o for o in b.rows("outcome").values() if o["state"] == "progressing"], 30)
    rests()

    tenants = {t["name"]: t for t in ngd.call("GET", "/v1/objects?tenant=root&kind=tenant")}
    # Two of each kind are enough of what is hidden, and all is asked of what is its own.
    other, own = (Things(ngd, t, tenants[t.name.split("/")[1]], each) for t, each in ((a, 2), (b, None)))
    for things, gone in ((other, first), (own, second)):
        things.queries.append({"id": gone})
        things.ids.add(gone)
    on = {r["node"] for kind in ("instance", "volume_node") for row in b.rows(kind).values() for r in b.history(row) if r.get("node")}
    # Where one was that is gone, the reasons that the tenant was told have.
    for d in ngd.call("GET", f"/v1/decisions?tenant={B}")["decisions"]:
        on |= {n for n in nodes if re.search(rf", on {n}\b", d["reason"])}
    away = {n: r["id"] for n, r in ngd.rows("node").items() if n not in on}
    check("a node has nothing of birch", away, on)
    declared = [77 * MIB, 79 * MIB, 83 * MIB, 37 * GIB, 13 * GIB, *(n * MIB for n in (330, 331, 332))]
    marks = {"onyx", "amber", "opal", "garnet", "beryl", "jasper", "citrine", *away, *away.values(), *other.ids}
    marks |= {GROUP, str(FREE), *(str(n * GIB) for n in (5, 95, 100)), "95 GiB", "100 GiB"}
    marks |= {value, base64_of(value), value.encode().hex(), path("store")}
    marks |= {of for n in declared for c in (0, SANDBOX, CHARGE) for of in (str(n + c), f"{(n + c) >> 20} MiB")} | {"37 GiB", "37.1 GiB", "13 GiB"}
    marks |= {m.replace("-", "") for m in marks if re.fullmatch("[0-9a-f-]{36}", m)}

    routes = [line.split() for line in subprocess.run([f"{BIN}/examples/routes"], capture_output=True, text=True, check=True).stdout.splitlines()]
    people = {"reader": Asks(ngd, "rhea", "reader", B, "never"), "writer": Asks(ngd, "wren", "admin", B, "never"), "agent": Asks(ngd, "wren", "admin", B, "never", "helper")}
    asked, compared, answered, built = 0, 0, {}, set()

    def found(text, but):
        """The marks in an answer, but for what was named in the question."""
        for word in but:
            text = text.replace(word, "")
        return sorted(m for m in marks if m in text)

    def one(who, method, where, q, body=None):
        nonlocal asked
        while True:
            asked += 1
            status, head, text = people[who].ask(method, f"{where}?{urlencode(q)}", body)
            if status != 429:
                return status, head, text
            time.sleep(json.loads(text)["retry_ms"] / 1000)

    def twice(who, method, where, q, named, body=None):
        """A question about what is hidden, and the same about what is not there."""
        nonlocal compared
        swap = {v: Things.missing(v) for v in named}

        def put(x):
            x = json.dumps(x)
            for v, m in swap.items():
                x = x.replace(json.dumps(v), json.dumps(m))
            return json.loads(x)

        # An entry of a controller's between the two is no difference of theirs: then both are asked again.
        for _ in range(5):
            answers = []
            for query, content, words in ((q, body, swap.keys()), (put(q), body and put(body), swap.values())):
                status, head, text = one(who, method, where, query, content)
                check(f"{who}: {method} {where} {query}: nothing of another", not (m := found(head + text, words)), (m, content, text[:600]))
                for w in sorted(words, key=len, reverse=True):
                    text = text.replace(w, "*")
                # The hash is of what was asked for alone.
                answers.append((status, re.sub("(?im)^content-length: .*", "", head), re.sub('"diff_hash":"[^"]*"', "", text)))
            points = [re.findall('"read_at":"[^"]*"', text) for _, _, text in answers]
            if points[0] == points[1]:
                break
        compared += 1
        check(f"{who}: {method} {where} {q}: hidden is as not there", answers[0] == answers[1], answers)

    page = lambda name, **f: workload(name, memory="64Mi", **f)
    for method, where in routes:
        for who in people:
            if method == "GET":
                for q in other.queries:
                    named = [v for k, v in q.items() if k not in ("kind", "from")]
                    twice(who, method, where, q, named)
                for n in list(away)[:1]:
                    twice(who, method, where, {"tenant": "root", "kind": "node", "name": n, "node": n, "form": "silent"}, [n])
                    twice(who, method, where, {"id": away[n]}, [away[n]])
                for q in [*own.queries, {}]:
                    status, head, text = one(who, method, where, q)
                    # It wrote one name of the other's itself, in what it calls.
                    check(f"{who}: {method} {where} {q}: its own has nothing of another", not (m := found(head + text, ['"onyx-says"'])), (m, text[:3000]))
                    answered[where] = answered.get(where, 0) + (status == 200)
                    if status != 501:
                        built.add(where)
                continue
            name, content = "onyx-says", other.contents[0]
            for changes in ([page(name)], [{"op": "delete", "kind": "workload", "name": name}]):
                body = {"tenant": A, "request_id": str(uuid.uuid4()), "changeset": {"changes": changes}}
                twice(who, method, where, {"tenant": A, "name": name}, [A, name], body)
            for change in ({"set": {"beryl": base64_of("x")}}, {"unset": ["beryl"]}, {"destroy": 1}, {}):
                twice(who, method, where, {}, [A, "garnet", "beryl"], secret(A, "garnet", **change))
            ask = lambda t, volume: {"tenant": t, "volume": volume, "ask": str(uuid.uuid4())}
            twice(who, method, where, {}, [A, "onyx-disk"], ask(A, "onyx-disk"))
            some = next(i for i in other.ids)
            twice(who, method, where, {}, [some], {"tenant": B, "request_id": str(uuid.uuid4()), "approval": some})
            twice(who, method, where, {}, [next(iter(away))], {"name": next(iter(away)), "request_id": str(uuid.uuid4())})
            # What it writes of its own may name what is another's, and is told no more for it.
            fields = [{"calls": [name]}, {"mounts": [{"volume": "onyx-disk", "path": "/d"}]}, {"secrets": [{"secret": "garnet", "field": "beryl", "path": "/run/secrets/s"}]}, {"files": [{"path": "/etc/x", "content": content}]}, {"registry": "onyx-registry"}]
            for change in [*(page("zephyr-tries", **f) for f in fields), registry("zephyr-tries", "zephyr.example", "zephyr", "garnet", "beryl")]:
                # A plan and no write: the second of two writes finds the first one's object.
                if where.endswith("plan") or who == "reader":
                    twice(who, method, where, {}, [name, content, "onyx-disk", "onyx-registry", "garnet", "beryl"], {"tenant": B, "request_id": str(uuid.uuid4()), "changeset": {"changes": [change]}})
            its = ask(B, "zephyr-disk") if where == "/v1/backup/now" else secret(B, f"zephyr-{who}", set={"password": base64_of("x")}) if where.startswith("/v1/secret/") else {"tenant": B, "request_id": str(uuid.uuid4()), "changeset": {"changes": [page(f"zephyr-{who}")]}}
            status, head, text = one(who, method, where, {}, its)
            # What it wrote is decided before two answers are compared again.
            rests()
            check(f"{who}: {method} {where}: its own has nothing of another", not (m := found(head + text, ())), (m, text[:3000]))
            answered[where] = answered.get(where, 0) + (status == 200)
    # A route that answered none of them was not tried. One that has said nothing but that it is not
    # built has nothing to tell, and is asked for here from its first other answer on.
    reads = {w for m, w in routes if m == "GET"} & built - {"/v1/status", "/v1/controllers", "/v1/what-if", "/v1/sign-ins"}
    check("each read was answered of its own", all(answered[w] for w in reads), answered)
    check("the root's own are for the root", not any(answered[w] for w in ("/v1/status", "/v1/controllers", "/v1/what-if", "/v1/sign-ins")), answered)
    check("a plan and an apply were answered", all(answered[w] for w in ("/v1/plan", "/v1/apply", "/v1/secret/plan", "/v1/secret/apply")), answered)
    printed = of_its_secret(ngd, root, people, b, index, one, twice)
    of_its_volumes(root, people, b, second, one)
    of_its_faults(root, people, one)
    print(f"7. {asked:,} questions over {len(routes)} routes by three of one tenant: none had any of {len(marks)} marks of what is not theirs, and {compared:,} times what is hidden was as what is not there; {printed} printed commands ran for them")


def after_a_start(ngd, root, nodes, a):
    a.outcome(a.put("onyx-stays", {}), "converged")
    soon("another has a problem", lambda: len(root.get("explain", tenant=A, kind="workload", name="onyx-fails")["problems"]) == 1)
    ngd.options[-1] = "10"
    for n in nodes.values():
        n.cut()
    ngd.kill()
    page = root.get("explain", tenant=A, kind="workload", name="onyx-stays")
    i, = page["instances"]
    check("what no node has said is not known", i["node_state"] == "not_yet" and "doing" not in i and not page["problems"], page)
    check("an outcome of before says so", page["outcome"]["state"] == "converged" and "not_known" in page["outcome"], page["outcome"])
    marked = {p["name"]: "not_known" in p for p in root.get("problems", tenant=A)["problems"]}
    check("and so does a problem on a node, and none that is on no node", marked["onyx-fails"] and not marked["onyx-wide"], marked)
    check("and no controller finds fault", not [c for c in page["controllers"] if "failed" in c["now"] or "decides" in c["now"]], page["controllers"])
    for n in nodes.values():
        n.back()
    soon("then it is heard", lambda: "not_known" not in root.get("explain", tenant=A, kind="workload", name="onyx-stays")["outcome"] and root.get("view", tenant=A, name="onyx-stays")["instances"][0].get("doing") == "ready")
    i, = root.get("explain", tenant=A, kind="workload", name="onyx-stays")["instances"]
    check("what it uses is told beside what it may take", i["memory"] == {"declared": 64 * MIB, "limit": 64 * MIB + SANDBOX, "used": 1, "peak": 1} and {64 * MIB, 64 * MIB + SANDBOX} <= {n for n, _ in sizes(i["words"])}, i)
    # Two controllers write diagnoses, and each is asked about what it acts on alone.
    check("no controller was asked about what is not its own", "which it does not declare" not in open(path("ngd.log")).read(), "ngd.log")
    print("8. after a start what no node had said yet was told as not known, and as nothing wrong")


def asking_writes_nothing(ngd, root, a, b):
    last = soon("it is at rest", lambda: (l := ngd.last()) and not time.sleep(3) and ngd.last() == l and l, 60)
    before, asked = ngd.controllers(), 0
    for t in (a, b):
        for w in ngd.rows("workload", t.name).values():
            q = {"tenant": t.name, "name": w["name"]}
            for _ in range(5):
                root.get("explain", kind="workload", **q), root.get("view", **q)
                asked += 2
        root.get("problems", tenant=t.name)
    now = ngd.controllers()
    check("nothing was written", ngd.last() == last, (last, ngd.last()))
    check("no controller was moved", all(now[c][f] == before[c][f] for c in now for f in ("written", "refused", "held")), (before, now))
    print(f"9. {asked} explains and pages wrote nothing and moved no controller")


def ring(a):
    port, mute = {"ports": [{"port": 8080}]}, {"silent": {8080: "Nowhere"}}
    names = ["east", "north", "west"]
    a.apply(*[workload(n, memory="64Mi", command=[n], calls=[names[i - 1]], **port) for i, n in enumerate(names)])
    soon("each is ready", lambda: all((i := a.instance(n)) and i["state"] == "placed" for n in names))
    for n in names:
        DOES[n] = mute
    for n in names:
        soon(f"{n}: R0107", lambda: a.said(n, "R0107").get("state") == "open", 15)
    for n in names:
        is_ = a.comes_from(n)
        check("each waits for the next", is_[0] == "cycle", is_)
    # One of them has a fault of its own, which is then the cause of all three.
    DOES["west"] = {"exit": 7}
    soon("it is found", lambda: a.said("west", "R0102").get("state") == "open")
    for n in ("east", "north"):
        a.comes_from(n, ("problem", "R0102", "west"))
    a.delete(*names)


class Followed(Told):
    """And each cause is followed as it opens."""

    count = 0

    def opens(self, name, code, /, within=10, **facts):
        found = super().opens(name, code, within, **facts)
        self.comes_from(name)
        Followed.count += code == "R0107"
        return found


def held(root, a):
    """What a budget holds is told by explain and on the page: a person's holds make a controller
    decide until it may not for the moment."""
    a.put("loops", {})
    soon("it runs", lambda: a.instance("loops"))
    holds = iter(["recovering", "none"] * 60)

    def told():
        a.put("loops", hold=next(holds))
        its = lambda what, by, **q: [c for c in root.get(what, tenant=a.name, name="loops", **q).get(by, []) if "held" in c["now"]]
        return level(lambda: (its("explain", "controllers", kind="workload"), its("view", "held")))

    names = lambda cs: [c["controller"] for c in cs]
    # Both are read within one hold, or they are read again.
    one, page = soon("a decision is held, by explain and on the page", lambda: (t := told()) and "instances" in names(t[0]) and names(t[0]) == names(t[1]) and t, 30)
    for h in (c["now"]["held"] for c in one + page):
        check("until when, and how often it may", (h["budget"], h["refill_ms"]) == (20, 300) and h["reason"] and abs(h["until"] - time.time() * 1000) < 5000, (one, page))
    soon("what was held is decided", lambda: not root.get("view", tenant=a.name, name="loops").get("held"))
    print("   a decision that was held by its budget was told so, and until when")


def run():
    ngd = Ngd("--shorter-times", "100")
    delivers = ("delivers", "Calls,Volumes,Files,Secrets")
    nodes = {n: Machine(ngd, n, memory, "group", str(group), *delivers) for n, memory, group in (("quartz", 7, 21), ("basalt", 11, 23), ("granite", 20, 27))}
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {"memory": "200Gi"}} for t in (A, B, C)])
    root = Told.ROOT = Asks(ngd, "ann", "admin", "root", "never")
    credential(ngd, "root", root.token)
    declared = next(k for k in ngd.call("GET", "/v1/kinds?tenant=root")["kinds"] if k["name"] == "workload")["diagnoses"]
    Told.DECLARED = {d["code"]: d for d in declared}
    a, b, c = Followed(ngd, A), Followed(ngd, B), Followed(ngd, C)

    codes(a, nodes)
    print(f"   {len(Told.seen)} codes were read as they opened: the words have the figures of the rows, and {len(Told.ran)} commands ran")
    causes(a)
    ring(a)
    print(f"   {Followed.count} causes were what the rows lead to, and a circle of three was told as one until one of them failed")
    held(root, a)
    a.delete(*[w["name"] for w in a.rows("workload").values()])
    soon("all is stopped", lambda: not a.rows("instance"), 30)

    what_if(ngd, root, nodes, a, c)
    logs(ngd, root, nodes, b)
    files(nodes, b)
    volumes(root, nodes, a)
    learns(ngd, root, nodes, a, b)
    after_a_start(ngd, root, nodes, a)
    asking_writes_nothing(ngd, root, a, b)


main("VIEWS", run)

#!/usr/bin/env python3
"""The control plane's side of the node link, tried by nodes that are no machines and that lie.

Usage: link.py BIN      BIN holds ngd and ng-fakenode. It needs no root.

What it shows, each against a running ngd on a disk store:

  1. who may join: a wrong proof, an unknown key and a changed token are told only that they are not
     admitted; a used join file is refused to another key and good for the same one;
  2. one session a node: a second process waits for the first, the same process replaces its own;
  3. nothing is decided for a node before its first whole report, after a kill of ngd too;
  4. a report for another session ends the connection;
  5. what a node says of another node's instance counts for nothing;
  6. an end told twice, and told again after a kill of ngd, is one decision;
  7. an image that a node cannot have is one diagnosis, however often it is tried;
  8. a workload that no node has room for is not placed, and is not tried in a loop;
  9. the bulk connection opens to the session's key alone;
 10. an end is stored though the next revision has no room, and a lost supervisor is a failure, of
     which only the first in a row waits for nothing;
 11. a workload that no node can run is not placed, and cuts its node off for no other;
 12. more changes than the store gives at once hide none of them from a node;
 13. a deleted workload is there until its node names a set without it, after a kill of ngd too;
 14. a session writes nothing: 100 of them leave the store where it was, and the number of each
     sorts after every one before, over a kill -9 of ngd too. A machine that started again, and an
     agent of another release, are one decision each.

Ends LINK PASS or LINK FAIL.
"""

import json
import os
import queue
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid

BIN = os.path.abspath(sys.argv[1])
WORK = tempfile.mkdtemp(prefix="nglink.")
PORT = 27850
SERVER = f"127.0.0.1:{PORT}"
RUNNING = []


class Wrong(Exception):
    pass


def check(what, holds, seen=""):
    if not holds:
        raise Wrong(f"{what}: {seen}")


def path(name):
    return os.path.join(WORK, name)


class Ngd:
    def __init__(self):
        key = path("root-key")
        with open(os.open(key, os.O_CREAT | os.O_WRONLY, 0o600), "w") as f:
            f.write(secrets.token_hex(32))
        open(os.open(path("tokens"), os.O_CREAT | os.O_WRONLY, 0o600), "w").close()
        made = subprocess.run([f"{BIN}/ngd", "token", "add", path("tokens"), "ann", "admin", "root", "never"], capture_output=True, text=True, check=True)
        self.token = made.stdout.split()[-1]
        self.start()

    def start(self):
        log = open(path("ngd.log"), "a")
        args = ["--store", path("store"), "--listen", SERVER, "--tokens", path("tokens"), "--root-key", path("root-key")]
        self.process = subprocess.Popen([f"{BIN}/ngd", *args], stdout=subprocess.PIPE, stderr=log, text=True)
        RUNNING.append(self.process)
        line = self.process.stdout.readline()
        self.pin = line.split("authority ")[1].split(",")[0]

    def kill(self):
        self.process.send_signal(signal.SIGKILL)
        self.process.wait()
        self.start()

    def asked(self, method, where, body=None):
        return subprocess.run([f"{BIN}/ng-fakenode", "call", SERVER, self.pin, self.token, method, where], input=json.dumps(body or {}), capture_output=True, text=True)

    def call(self, method, where, body=None):
        done = self.asked(method, where, body)
        check(f"{method} {where}", done.returncode == 0, done.stdout + done.stderr)
        return json.loads(done.stdout)

    def apply(self, *changes):
        return self.call("POST", "/v1/apply", changeset(changes))

    def refused(self, code, *changes):
        done = self.asked("POST", "/v1/apply", changeset(changes))
        check(f"refused with {code}", done.returncode != 0 and code in done.stdout + done.stderr, done.stdout + done.stderr)

    def join(self, name):
        file = path(f"join-{name}")
        with open(file, "w") as f:
            f.write(self.call("POST", "/v1/node/add", {"name": name, "request_id": str(uuid.uuid4())})["join"])
        return file

    def rows(self, kind):
        """The live rows of a decision kind, by name, each with its fields by name."""
        rows = self.call("GET", f"/v1/objects?tenant=root&kind={kind}")
        return {r["name"]: {**{f["name"]: f["value"] for f in r["fields"]}, "id": r["id"], "rev": r["rev"]} for r in rows}

    def last(self):
        return next(f["value"] for f in self.call("GET", "/v1/status") if f["name"] == "last")


class Node:
    """One connection of ng-fakenode."""

    def __init__(self, join, key, *how):
        self.process = subprocess.Popen([f"{BIN}/ng-fakenode", "node", join, path(key), *how], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(path("nodes.log"), "a"), text=True)
        RUNNING.append(self.process)
        self.heard = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        self.seq = 0
        self.opening = self.next()

    def read(self):
        for line in self.process.stdout:
            self.heard.put(json.loads(line))
        self.heard.put(None)

    def next(self, within=10):
        """The next message; None once the connection is closed."""
        try:
            return self.heard.get(timeout=within)
        except queue.Empty:
            raise Wrong("a node heard nothing in time")

    def until(self, sort):
        while True:
            m = self.next()
            check(f"waiting for {sort}", m is not None, "the connection was closed")
            if sort in m:
                return m[sort]

    def silent(self, seconds):
        time.sleep(seconds)
        return self.heard.empty()

    @property
    def session(self):
        return self.opening["Welcome"]["session"]

    def send(self, message):
        self.process.stdin.write(json.dumps(message, separators=(",", ":")) + "\n")
        self.process.stdin.flush()

    def report(self, executions=(), applied=None, session=None):
        self.seq += 1
        self.send({"Report": {"session": session or self.session, "seq": self.seq, "applied": applied, "executions": list(executions), "volumes": [], "gateways": [], "signed_out": [], "facts": None}})

    def set(self):
        """A whole set or a change: its version, its instances."""
        version = self.until("SetBegin")["version"]
        items = []
        while True:
            m = self.next()
            if "SetEnd" in m:
                return version, items
            if "Put" in m:
                items.append(m["Put"]["Instance"])

    def close(self):
        self.process.kill()
        self.process.wait()


def running(instance, execution, generation=1):
    phase = {"Running": {"readiness": {"Ready": {"for_ms": 10}}, "memory": {"used": 1, "peak": 1, "killed": 0}}}
    return {"id": execution, "instance": instance, "generation": generation, "image": None, "for_ms": 10, "phase": phase}


def end(instance, execution, generation=1, how={"Code": 3}):
    return {"Ends": [{"id": execution, "instance": instance, "generation": generation, "exit": how, "ended_at_ms": 1, "ran_ms": 5, "was_ready": False, "out_of_memory": False, "memory_peak": 1, "last_output": "", "not_kept": 0}]}


def fresh():
    return uuid.uuid4().hex


def changeset(changes):
    return {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": list(changes)}}


def workload(name, **fields):
    return {"op": "put", "kind": "workload", "name": name, "fields": {"image": "example.test/page:1", **fields}}


def soon(what, holds, within=10):
    until = time.time() + within
    while True:
        seen = holds()
        if seen:
            return seen
        check(what, time.time() < until, "not in time")
        time.sleep(0.05)


def run():
    ngd = Ngd()
    join = ngd.join("one")

    refused = lambda *a: Node(*a).opening.get("Refused")
    check("a wrong proof", refused(join, "k1", "wrong-proof") == "NotAdmitted")
    check("a key nobody knows", refused(join, "k1", "no-token") == "NotAdmitted")
    j = json.load(open(join))
    token = j["token"]
    for at in (0, len(token) - 1):
        j["token"] = token[:at] + ("1" if token[at] == "0" else "0") + token[at + 1 :]
        json.dump(j, open(path("changed"), "w"))
        check("a changed token", refused(path("changed"), "k1") == "NotAdmitted")
    check("nothing was written for any of them", ngd.rows("node_session") == {})
    run_a = fresh()
    one = Node(join, "k1", "run", run_a)
    check("a join file", "Welcome" in one.opening, one.opening)
    check("a used join file and another key", refused(join, "k2") == "EnrollmentUsed")
    print("1. only the machine that joined first is the node")

    held = refused(join, "k1", "run", fresh())
    check("a second process", "Held" in held, held)
    again = Node(join, "k1", "no-token", "run", run_a)
    check("the same process again", "Welcome" in again.opening, again.opening)
    check("its older connection", one.next() is None)
    one = again
    print("2. a node has one session")

    ngd.apply(workload("page"))
    time.sleep(1)
    check("before the first report", ngd.rows("instance") == {} and one.silent(0), ngd.rows("instance"))
    one.report()
    version, items = one.set()
    if not items:
        version, items = one.set()
    page = items[0]["id"]
    check("the page is placed", items[0]["generation"] == 1, items)
    e1 = fresh()
    one.report([running(page, e1)], version)
    print("3. nothing is decided before the first whole report")

    two = Node(ngd.join("two"), "k3")
    two.report()
    two.set()
    stray = Node(ngd.join("three"), "k4")
    stray.report()
    stray.set()
    stray.report(session=one.session)
    check("a report for another session", stray.next() is None)
    print("4. a report counts for its own session alone")

    before = ngd.rows("instance")["page/0"]
    two.report([running(page, fresh())])
    two.send(end(page, fresh()))
    two.until("EndsStored")
    time.sleep(0.5)
    check("another node's word", ngd.rows("instance")["page/0"] == before, ngd.rows("instance"))
    print("5. what another node says of the instance counts for nothing")

    one.send(end(page, e1))
    check("its end is stored", one.until("EndsStored") == [e1])
    row = ngd.rows("instance")["page/0"]
    check("a failure waits", row["state"] == "backoff" and row["failures"] == 1, row)
    one.send(end(page, e1))
    check("told again", one.until("EndsStored") == [e1])
    _, items = one.set()
    check("the second generation", items[0]["generation"] == 2, items)
    e2 = fresh()
    one.report([running(page, e2, 2)])
    one.send(end(page, e2, 2))
    ngd.kill()
    one = Node(join, "k1", "no-token", "run", run_a)
    check("a session after the kill", "Welcome" in one.opening, one.opening)
    ngd.apply(workload("page", command=["/two"]))
    time.sleep(1)
    row = ngd.rows("instance")["page/0"]
    check("nothing is decided before it reports again", row["generation"] == 2, row)
    one.report([{**running(page, e2, 2), "phase": "Ended"}])
    one.send(end(page, e2, 2))
    one.send(end(page, e2, 2))
    check("its end is stored", one.until("EndsStored") == [e2])
    soon("the new command", lambda: ngd.rows("instance")["page/0"]["generation"] == 3)
    time.sleep(0.5)
    decisions = [d["reason"] for d in ngd.call("GET", "/v1/decisions?tenant=root")["decisions"] if d["reason"].startswith("page: ")]
    wanted = ["first placement", "generation 1 ended", "R0102", "generation 2", "generation 3", "another revision runs"]
    # The second end is stored first when it is told before the new command is decided on.
    second = [d for d in decisions if "generation 2 ended" in d]
    others = [d for d in decisions if d not in second]
    check("one decision for each", len(second) < 2 and len(others) == len(wanted) and all(w in d for w, d in zip(wanted, others)), decisions)
    check("one live placement", list(ngd.rows("placement")) == ["page/0.3"], ngd.rows("placement"))
    print("6. an end told twice, and across a kill of ngd, is one decision")

    ngd.apply(workload("picture"))
    picture = soon("a second workload", lambda: ngd.rows("instance").get("picture/0"))["id"].replace("-", "")
    failed = lambda: {**running(picture, fresh()), "phase": {"Failed": {"reason": "ImageNotFound", "detail": None}}}
    one.report([failed()])
    soon("R0101", lambda: (d := ngd.rows("diagnosis").get("picture/r0101")) and d["state"] == "open")
    last = ngd.last()
    one.report([failed()])
    time.sleep(0.5)
    check("another try of the same", ngd.last() == last, ngd.last())
    one.report([running(picture, fresh())])
    soon("its end", lambda: ngd.rows("diagnosis")["picture/r0101"]["state"] == "ended")
    print("7. an image that cannot be had is one diagnosis, from the first report of it to the first ready")

    ngd.apply(workload("large", memory="16Gi"))
    time.sleep(1)
    check("no room", "large/0" not in ngd.rows("instance"))
    last = ngd.last()
    time.sleep(3)
    check("it is not tried in a loop", ngd.last() == last, ngd.last())
    print("8. a workload with no room waits, and nothing is written for it")

    s = one.session
    number = f"{s['generation']}.{s['term']}.{s['count']}"
    bulk = lambda key: subprocess.run([f"{BIN}/ng-fakenode", "bulk", SERVER, ngd.pin, number, key], capture_output=True, text=True).stdout.strip()
    check("the session's key", bulk(one.opening["Welcome"]["bulk_key"]) == '"NotYours"')
    check("another key", bulk("00" * 32) == "")
    print("9. the bulk connection opens to the session's key alone")

    row = lambda: ngd.rows("instance")["page/0"]
    ngd.apply(workload("page", command=["/two"], memory="16Gi"))
    time.sleep(0.5)
    e3 = fresh()
    one.send(end(page, e3, 3))
    check("an end while the next revision has no room", one.until("EndsStored") == [e3])
    check("the store has it", row()["state"] == "backoff" and row()["last_end"]["execution"].replace("-", "") == e3, row())
    ngd.apply(workload("page", command=["/two"]))
    soon("the same revision again, after its backoff", lambda: row()["generation"] == 4)
    # A new command starts the count again.
    ngd.apply(workload("page", command=["/three"]))
    soon("the third command", lambda: row()["generation"] == 5)
    one.send(end(page, fresh(), 5, "Lost"))
    soon("the first loss waits for nothing", lambda: row()["generation"] == 6, 2)
    check("it is counted", row()["failures"] == 1 and "lost" in row()["last_end"], row())
    one.send(end(page, fresh(), 6, "Lost"))
    soon("the second loss", lambda: row()["state"] == "backoff")
    check("it waits as a failure does", row()["failures"] == 2 and row()["backoff_ms"] == 10_000, row())
    print("10. an end is stored whatever is asked next, and a second loss in a row waits")

    # Everything the node was sent so far is read, so what follows is news.
    while not one.silent(0.5):
        one.heard.get()
    ngd.refused("P0104", workload("named", user="postgres"))
    ngd.apply(workload("numbered", user="70:70"))
    _, items = one.set()
    check("the other one is sent", [i["user"] for i in items] == [{"uid": 70, "gid": 70}], items)
    check("the one with a name is not there", "named/0" not in ngd.rows("instance"))
    print("11. a user that is a name is refused, and keeps nothing from a node")

    for part in range(3):
        ngd.apply(*[{"op": "put", "kind": "volume", "name": f"v{part}-{i}", "fields": {"class": "pinned", "size": "1Gi"}} for i in range(400)])
    ngd.apply(workload("late"))
    late = soon("a workload after them", lambda: ngd.rows("instance").get("late/0"))["id"].replace("-", "")
    sent = lambda: late in [i["id"] for i in one.set()[1]]
    check("it is sent", sent() or sent())
    print("12. after 1,200 changes of other things in a row a node is still sent what is new")

    ngd.apply({"op": "delete", "kind": "workload", "name": "late"})
    soon("it is taken off its node", lambda: ngd.rows("instance")["late/0"]["state"] == "stopped")
    ngd.kill()
    one = Node(join, "k1", "no-token", "run", run_a)
    one.report()
    version, items = one.set()
    time.sleep(1)
    check("it is not asked for", late not in [i["id"] for i in items], items)
    check("the node has not named the set", "late/0" in ngd.rows("instance"))
    one.report([], version)
    soon("nothing of it is left", lambda: "late/0" not in ngd.rows("instance"))
    print("13. a deleted workload goes once its node names a set without it")

    time.sleep(1)
    last = ngd.last()
    numbers = [one.session]
    # The machine's boot stays as the row has it, which is the process for a node that names none.
    connect = lambda *how: Node(join, "k1", "no-token", "run", run_a, *how)
    for n in range(100):
        old, one = one, connect()
        check("a session again", "Welcome" in one.opening, one.opening)
        numbers.append(one.session)
        old.close()
        if n == 49:
            one.report([], version)
            ngd.kill()
    check("100 sessions wrote nothing", ngd.last() == last, f"{last}, then {ngd.last()}")
    order = [(s["generation"], s["term"], s["count"]) for s in numbers]
    check("each number sorts after those before", order == sorted(set(order)), order)
    check("the kill began another term", order[-1][1] > order[0][1], order)
    one.report(session=numbers[0])
    check("a report with an old number", one.next() is None)
    boot = fresh()
    for what, how in (("a machine that started again", ["boot", boot]), ("an agent of another release", ["boot", boot, "release", "2"])):
        decided = lambda: [d["reason"] for d in ngd.call("GET", "/v1/decisions?tenant=root")["decisions"]]
        before = decided()
        for _ in range(2):
            one = connect(*how)
            check(what, "Welcome" in one.opening, one.opening)
        new = decided()[len(before):]
        check(f"{what} is one decision", len(new) == 1 and "opens session" in new[0], new)
    print("14. 100 sessions wrote nothing, over a kill of ngd too, and a new boot and a new release one decision each")


def main():
    try:
        run()
        good = True
    except Wrong as e:
        print(f"link: {e}", file=sys.stderr)
        good = False
    finally:
        for p in RUNNING:
            if p.poll() is None:
                p.kill()
    for log in ("ngd.log", "nodes.log"):
        if not good and os.path.exists(path(log)):
            print(f"--- the end of {log}\n{open(path(log)).read()[-3000:]}", file=sys.stderr)
    shutil.rmtree(WORK)
    print("LINK PASS" if good else "LINK FAIL")
    sys.exit(0 if good else 1)


main()

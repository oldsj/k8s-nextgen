#!/usr/bin/env python3
"""What the control plane orders of backups and what it records, seen from outside: a node that is no
machine, and that says of each run what this script says, against a running ngd on a disk store.

Usage: copies.py BIN      BIN holds ngd, ng-fakenode and nextgen. It needs no root.

ngd runs with its lengths of time a hundredth of what they are: a period of an hour is 36 s, and the
pause after a failed run 3 s.

   1. the volumes of two workloads, one of which calls the other, are ordered in one run, unasked. The
      order has the target, its login and a repository for each volume, and the record both volumes;
      the next order names the backup before of each, and another part to read back;
   2. a call that is added while a run goes on, and joins a third volume to the set, changes nothing of
      what that run's record names; the run after it is of all three;
   3. `nextgen backup now`, asked while another run goes on, with ngd killed before its run is ordered
      and again before that has ended: one run, whose record names who asked;
   4. a target that no longer has the backups opens R0308, which the next good run ends. A target that
      is said to be a new one withdraws the run, and the next order names no backup before;
   5. a run whose node goes away is failed when its time is over, and what the node says when it is back
      changes nothing;
   6. an ask that comes to nothing is refused, and one from who may not write is no ask;
   7. of all this a reader of another tenant is told what they would be of a tenant that is not there,
      and a tenant's own answers have neither the target's address nor its login. No password and no
      repository's key is in the store, in the log or in an answer to the root;
   8. a restore on a node whose release makes no volume from a backup is refused, and changes nothing.
      One who may only read is told nothing of what it would do;
   9. an audit finds nothing that was missed.

Ends COPIES PASS or COPIES FAIL.
"""

import base64
import glob
import json
import os
import re
import time
import uuid

from fakes import Ngd, check, main, path, soon, workload
from machine import Machine

HOME, AWAY = "root/amber", "root/birch"
ADDRESS, USER, PASSWORD = "https://olivine.example:8443/shelf", "jasper-login", "obsidian-password"
GOOD = {"bytes": 200 << 20, "sent": 1 << 20}


def volume(name, **fields):
    return {"op": "put", "kind": "volume", "name": name, "fields": {"class": "pinned", "size": "1Gi", **fields}}


def mounts(name, of, *calls):
    return workload(name, memory="64Mi", mounts=[{"volume": of, "path": "/data"}], calls=list(calls))


def target(**fields):
    return {"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": ADDRESS, "credential": "shelf-login", **fields}}


def bare(i):
    return i.replace("-", "")


def ended(order, reasons=None):
    """That a run has ended: each volume is good but those that a reason is given for."""
    def end(m):
        if reason := (reasons or {}).get(m["volume"]):
            return {"Failed": {"reason": reason, "detail": f"at {ADDRESS}"}}
        # Of the run and the volume, so that each is another.
        backup = f"{int(order['run'], 16) ^ int(m['volume'], 16):032x}" * 2
        return {"Good": {"backup": backup, **GOOD, "read": m["read"]}}

    return {"Ended": {"after_ms": 5, "frozen_ms": 40, "members": [{"volume": m["volume"], "end": end(m)} for m in order["members"]]}}


class Home:
    """The tenant whose volumes are backed up."""

    def __init__(self, ngd, node):
        self.ngd, self.node = ngd, node

    def apply(self, *changes):
        return self.ngd.apply(*changes, tenant=HOME)

    def runs(self):
        """The records, the oldest first."""
        return sorted(self.ngd.rows("backup_run", HOME).values(), key=lambda r: r["ordered_at"])

    def last(self, state="ordered", after=None, within=15):
        """The newest run, once it is in this state and is another than one."""
        newest = lambda: (r := self.runs()) and r[-1]["state"] == state and r[-1]["name"] != (after or {}).get("name") and r[-1]
        return soon(f"a run is {state}", newest, within)

    def comes(self, run, *states):
        """That run, once it has ended as one of these."""
        now = lambda: next(r for r in self.runs() if r["name"] == run["name"])
        return soon(f"{run['name']} is {' or '.join(states)}", lambda: (r := now())["state"] in states and r, 20)

    def order(self, run):
        """What the node was sent for a run."""
        return soon("the node has the order", lambda: self.node.orders.get(bare(run["id"])))

    def row(self, name):
        return self.ngd.rows("volume_backup", HOME)[name]

    def lets(self, copies):
        """What the node says of runs from now on."""
        with self.node.lock:
            self.node.copies = copies


def names(run):
    return sorted(m["name"] for m in run["members"])


def ann(ngd, *words, token=None):
    return ngd.command(HOME, *words, token=token)


def one_run(ngd, home):
    plan = lambda: ngd.call("POST", "/v1/plan", {"tenant": HOME, "changeset": {"changes": [volume("other")]}})
    check("a plan says that nothing backs it up", "W0305" in json.dumps(plan()))
    home.apply(volume("deeds"), volume("maps"), volume("notes"), mounts("ledger", "deeds"), mounts("atlas", "maps", "ledger"), mounts("diary", "notes"))
    soon("all of it runs", lambda: len(home.node.runs) == 3)
    time.sleep(1)
    check("without a target no run is ordered", not home.runs())
    ngd.apply(target())
    check("with one the plan says it no more", "W0305" not in json.dumps(plan()))
    # Each set orders for itself: that of the diary is of one volume.
    good = lambda *of: [r for r in home.runs() if r["state"] == "good" and names(r) == list(of)]
    both = soon("a run of the two", lambda: good("deeds", "maps"))[0]
    alone = soon("and one of the third", lambda: good("notes"))[0]
    check("unasked, and nothing was left out", not both.get("asked_by") and not both.get("left_out"), both)
    order = home.order(both)
    at = {m["volume"]: m for m in order["members"]}
    check("the order is of the record's volumes", set(at) == {bare(m["volume"]) for m in both["members"]}, (order, both))
    check("it has the target and its login", (order["target"]["address"], order["target"]["user"], bytes.fromhex(order["target"]["password"]).decode()) == (ADDRESS, USER, PASSWORD), order["target"])
    all_ = [m for o in (order, home.order(alone)) for m in o["members"]]
    check("each volume has a repository and a key of its own", len({m["repository"] for m in all_}) == len({m["key"] for m in all_}) == 3)
    check("none is said to have a backup before", not any(m["newest"] for m in all_), all_)
    for m in both["members"]:
        row = home.row(m["name"])
        check("a volume's row has what its run made", (row["newest"], row["newest_at"], row["failures"], row.get("run", "")) == (both["name"], both["instant"], 0, ""), (row, both))
        check("and the instant is after the order", 0 <= both["instant"] - both["ordered_at"] < 1000, both)
    # Its period is over.
    home.apply(volume("deeds", backup_every="1m"))
    again = soon("the shortest period is that of the set", lambda: good("deeds", "maps")[1:])[0]
    newest = {bare(m["volume"]): m["backup"] for m in both["members"]}
    order = home.order(again)
    check("the next order names the backup before", {m["volume"]: m["newest"] for m in order["members"]} == newest, order)
    check("and the next part to be read", all(m["read"]["n"] == at[m["volume"]]["read"]["n"] % m["read"]["of"] + 1 or m["read"]["of"] != at[m["volume"]]["read"]["of"] for m in order["members"]), (order, at))
    home.lets(lambda order: None)
    home.last()
    print("1. two volumes were ordered in one run, with the target, two repositories and, from the second on, the backup before")


def what_a_run_holds(ngd, home):
    run = home.last()
    joined = home.apply(mounts("diary", "notes", "ledger"))
    check("its answer says that a volume is backed up more often from now on", "W0307" in json.dumps(joined.get("warnings")), joined)
    time.sleep(0.5)
    home.lets(ended)
    run = home.comes(run, "good", "partial", "failed")
    check("the record names what was ordered", names(run) == ["deeds", "maps"], run)
    now = home.last("good", run)
    check("the next is of all three", names(now) == ["deeds", "maps", "notes"], now)
    print("2. a call that was added while a run went on changed the run after it, and not its record")


def asked_for(ngd, home):
    home.lets(lambda order: None)
    before = home.last()
    # An hour again, so that none is due while this looks.
    home.apply(volume("deeds"))
    asks = ann(ngd, "backup", "now", "notes")
    time.sleep(1.5)
    check("the ask waits for the end of the run", home.last()["name"] == before["name"] and asks.poll() is None)
    ngd.kill()
    home.lets(lambda order: ended(order) if order["run"] == bare(before["id"]) else None)
    mine = home.last(after=before)
    check("its record names who asked", mine["asked_by"] == "ann" and mine["ask"], mine)
    ngd.kill()
    time.sleep(1.5)
    check("it goes on", home.last()["name"] == mine["name"] and asks.poll() is None)
    home.lets(ended)
    said = asks.communicate(timeout=20)[0]
    check("the command ends with its run", asks.returncode == 0 and mine["name"] in said, (asks.returncode, said))
    time.sleep(1)
    of_it = [r["name"] for r in home.runs() if r.get("ask")]
    check("one run came of it", of_it == [mine["name"]], of_it)
    with ann(ngd, "backup", "now", "maps", "--no-wait") as quick:
        check("one that does not wait ends once it is ordered", quick.wait(20) == 0, quick.stdout.read())
    print("3. one run came of an ask over two kills of ngd, and its record names who asked")


def another_target(ngd, home):
    opened = lambda: ngd.rows("diagnosis", HOME).get("deeds/r0308", {}).get("state")
    deeds = bare(next(m["volume"] for m in home.runs()[-1]["members"] if m["name"] == "deeds"))
    soon("no run goes on", lambda: home.runs()[-1]["state"] == "good")
    home.lets(lambda order: ended(order, {deeds: {"HistoryGone": {"volume": deeds}}}))
    good = home.row("deeds")["newest"]
    ann(ngd, "backup", "now", "deeds").wait(20)
    partly = home.last("partial")
    check("the word is in the record", {m["name"]: m.get("why") for m in partly["members"]} == {"deeds": "history-gone", "maps": None, "notes": None}, partly)
    soon("R0308 is open", lambda: opened() == "open")
    check("the newest good one is still known", home.row("deeds")["newest"] == good)
    problem, = [p for p in ngd.call("GET", f"/v1/problems?tenant={HOME}")["problems"] if p["code"] == "R0308"]
    check("what is told of it has no address", ADDRESS not in json.dumps(problem), problem)
    # The node's own words name the target, which is the root's.
    explains = lambda token=None: json.dumps(ngd.call("GET", f"/v1/explain?tenant={HOME}&kind=volume&name=deeds", token=token))
    check("the root is told what the node said beside it", ADDRESS in explains())
    check("the tenant is not", "history-gone" in (told := explains(ngd.person("eve", tenant=HOME))) and "olivine" not in told, told)
    home.lets(ended)
    soon("the next run is good, after a pause", lambda: home.runs()[-1]["state"] == "good")
    soon("R0308 ends", lambda: opened() == "ended")

    home.lets(lambda order: None)
    going = ann(ngd, "backup", "now", "deeds")
    run = home.last()
    ngd.apply(target(replacements=1))
    gone = home.comes(run, "withdrawn")
    check("the command says that it was", going.wait(20) == 5, going.stdout.read())
    first = home.last(after=gone)
    soon("the node is to carry out the new one alone", lambda: list(home.node.copied) == [bare(first["id"])])
    check("at the new target there is no backup before", not any(m["newest"] for m in home.order(first)["members"]), home.order(first))
    home.lets(ended)
    soon("it is good", lambda: home.runs()[-1]["state"] == "good")
    print("4. a target without the backups opened R0308 until a run was good, and one that is a new one withdrew the run")


def away(ngd, home):
    # A day is 4.3 s.
    ngd.options[-1] = "20000"
    home.lets(lambda order: None)
    ngd.kill()
    run = home.last()
    home.order(run)
    home.node.cut()
    failed = home.comes(run, "failed")
    check("for that reason", {m["why"] for m in failed["members"]} == {"time"}, failed)
    was = home.row("deeds")
    # The node had ended it, and says so in its first report.
    with home.node.lock:
        home.node.copied = {i: ended(home.node.orders[i]) for i in home.node.copied}
    home.node.back()
    after = home.last(after=run)
    now = home.row("deeds")
    check("what it says then changes nothing", (now["newest"], home.comes(run, "failed")["rev"]) == (was["newest"], failed["rev"]), (was, now))
    check("and another run is ordered", after["ordered_at"] > run["ordered_at"], after)
    ngd.options[-1] = "100"
    ngd.kill()
    home.lets(ended)
    soon("it is good", lambda: home.runs()[-1]["state"] == "good")
    print("5. a run whose node went away ended when its time was over, and a late report changed nothing")


def nobodys(ngd, home):
    now = lambda name, token=None, tenant=HOME: ngd.asked("POST", "/v1/backup/now", {"tenant": tenant, "volume": name, "ask": str(uuid.uuid4())}, token)
    refused = lambda done, code: check(f"refused with {code}", done.returncode != 0 and code in done.stdout + done.stderr, done.stdout + done.stderr)
    count = len(home.runs())
    home.apply(volume("spare"), volume("off", backup="off"), mounts("idle", "off"))
    refused(now("spare"), "P0526")
    refused(now("off"), "P0526")
    home.apply(workload("diary", memory="64Mi", hold="recovering", mounts=[{"volume": "notes", "path": "/data"}], calls=["ledger"]))
    refused(now("notes"), "P0526")
    reader = ngd.person("bea", role="reader", tenant=HOME)
    refused(now("deeds", reader), "A0101")
    check("a reader sees the runs", ngd.call("GET", f"/v1/backup/list?tenant={HOME}", token=reader)["runs"])
    time.sleep(1)
    check("and none was ordered", len(home.runs()) == count and not home.node.copied, home.runs()[-1])
    print("6. an ask for what no run takes was refused, and so was one of who may only read")


def who_is_told(ngd, home):
    other, own = ngd.person("cal", tenant=AWAY), ngd.person("dot", tenant=HOME)
    # What is another's and what is not there give the same.
    for method, there, body in (
        ("GET", "/v1/backup/list?tenant={tenant}", None),
        ("GET", "/v1/backup/list?tenant={tenant}&volume=deeds", None),
        ("POST", "/v1/backup/now", {"volume": "deeds", "ask": str(uuid.uuid4())}),
    ):
        answers = [ngd.asked(method, there.format(tenant=t), body and {"tenant": t, **body}, other) for t in (HOME, "root/no-such")]
        check(f"{there}: as what is not there", answers[0].returncode != 0 and (answers[0].stdout, answers[0].stderr) == (answers[1].stdout, answers[1].stderr), answers)
    mine = ngd.call("GET", f"/v1/backup/list?tenant={AWAY}", token=other)
    check("their own has nothing of it", not mine["runs"] and not mine["volumes"], mine)

    index = ngd.call("GET", f"/v1/backup/list?tenant={HOME}")["index"]
    generation = index.split(".")[0]
    reads = [f"/v1/{r}?tenant={HOME}" for r in ("backup/list", "decisions", "changesets", "problems", "usage", "objects&kind=backup_run", "objects&kind=volume_backup", "objects&kind=diagnosis")]
    reads = [re.sub(r"^(/v1/objects)&(kind=\w+)\?(.*)$", r"\1?\3&\2", r) for r in reads]
    reads += [f"/v1/{r}?tenant={HOME}&kind=volume&name=deeds" for r in ("object", "history", "explain", "referrers")]
    reads += [f"/v1/{r}?tenant={HOME}&kind=backup_run&name={home.runs()[-1]['name']}" for r in ("object", "history", "explain")]
    reads.append(f"/v1/diff?tenant={HOME}&from={generation}.2")
    secret = [PASSWORD, PASSWORD.encode().hex(), base64.b64encode(PASSWORD.encode()).decode()]
    keys = {m["key"] for o in home.node.orders.values() for m in o["members"]}
    told = ""
    for r in reads:
        answer = json.dumps(ngd.call("GET", r, token=own))
        told += answer
        check(f"{r} does not tell a tenant of the target", not (m := [x for x in (ADDRESS, "olivine", USER, *secret, *keys) if x in answer]), m)
    check("those were answers", "deeds" in told and "history-gone" in told and home.runs()[-1]["name"] in told)
    for r in [*reads, "/v1/explain?tenant=root&kind=backup_target&name=default", "/v1/object?tenant=root&kind=backup_target&name=default", "/v1/decisions?tenant=root"]:
        answer = json.dumps(ngd.call("GET", r))
        check(f"{r} has no password and no key", not any(x in answer for x in (*secret, *keys)), r)
    files = [f for f in glob.glob(path("store") + "/**", recursive=True) if os.path.isfile(f)] + [path("ngd.log")]
    for file in files:
        held = open(file, "rb").read()
        found = [x for x in secret if x.encode() in held] + [k for k in keys if k.encode() in held or bytes.fromhex(k) in held]
        check(f"{os.path.basename(file)} has no password and no key", not found, len(found))
    check("those were files", len(files) > 2 and len(keys) == 3, (files, len(keys)))
    for words in (("backup", "list"), ("backup", "list", "--volume", "deeds"), ("volume", "list"), ("explain", "volume", "deeds")):
        with ann(ngd, *words, token=own) as said:
            text = said.stdout.read()
        check(f"nextgen {' '.join(words)}", said.returncode == 0 and "deeds" in text and "olivine" not in text, text)
    print(f"7. {len(reads)} answers to a tenant had nothing of the target, another tenant was told as of what is not there, and {len(files)} files and the root's answers had no password and no key")


def cannot_restore(ngd, home):
    was = {n: r["id"] for n, r in ngd.rows("volume", HOME).items()}
    asks = lambda *words, token=None: (p := ann(ngd, "volume", "restore", "deeds", *words, token=token), p.communicate(timeout=20)[0], p.returncode)[1:]
    said, code = asks("--yes")
    check("refused with P0531", code == 2 and "P0531" in said, (code, said))
    check("and nothing has changed", {n: r["id"] for n, r in ngd.rows("volume", HOME).items()} == was)
    said, code = asks("--plan", token=ngd.person("fay", role="reader", tenant=HOME))
    check("a reader is refused", code == 2 and "A0101" in said and "20" not in said, (code, said))
    print("8. a restore was refused for its node's release, and to a reader")


def run():
    ngd = Ngd("--shorter-times", "100")
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {}} for t in (HOME, AWAY)])
    value = lambda text: base64.b64encode(text.encode()).decode()
    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "shelf-login", "request_id": str(uuid.uuid4()), "set": {"username": value(USER), "password": value(PASSWORD)}})
    node = Machine(ngd, "quartz", 20, "group", "50", "delivers", "Calls,Volumes,Secrets,Backups")
    home = Home(ngd, node)
    home.lets(ended)
    for part in (one_run, what_a_run_holds, asked_for, another_target, away, nobodys, who_is_told, cannot_restore):
        part(ngd, home)
    ngd.audited()
    print("9. an audit found nothing that was missed")


main("COPIES", run)

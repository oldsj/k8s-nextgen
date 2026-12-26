#!/usr/bin/env bash
# The values of secrets from outside: the API of a running ngd on a disk store, and every byte it
# leaves on the disk.
#
# Usage: scripts/secrets.sh BIN     BIN holds ngd and ng-fakenode (the client). It needs python3,
# strace, and to be root or to have a sudo that asks nothing: ngd's memory is closed to its own user,
# and with it the paths of its calls. It touches nothing outside a folder it makes and removes.
#
#   1. a secret set, generated, imported, staged, rolled out, held, destroyed and deleted, with a
#      value looked for in plain, hex and base64: in every file of the store, the folder of values,
#      the log, and every answer there is, refusals of malformed requests among them. The secret's
#      name is looked for in the same places and is found, so the look sees what is there;
#   2. what ngd leaves when it aborts: no core file, and its memory is closed to its own user;
#   3. another root key is refused and nothing is written; so is a folder of values with no key;
#   4. a value changed on the disk and one taken away: each is told when something would run it, no
#      other version is touched, and R0501 names both for as long as they are not put back;
#   5. ngd killed at each step of keeping a version, of destroying one and of deleting a secret, and
#      then 40 times at a moment nobody chose: the same request afterward gives one version, no
#      number has two values, and no value stays that the store says is gone. And 40 clients killed
#      while they wait: each change is made whole or not begun, so no value is there that the store
#      does not name;
#   6. an older copy of the store beside the values as they are: no number is used twice, and the
#      values it knows nothing of are kept, counted and not served;
#   7. each limit, with one below it that is taken;
#   8. eight changes of one secret at once, and the time a set takes with ten workloads to move.
#
# Ends SECRETS PASS or SECRETS FAIL. The break: a secret's change made to answer with the values it was
# given (`plan` in ng-admission's secrets.rs), and 1 finds one.
set -u
die() {
	echo "secrets.sh: $*" >&2
	echo "SECRETS FAIL"
	exit 1
}
[ "$#" -eq 1 ] && [ -x "$1/ngd" ] && [ -x "$1/ng-fakenode" ] || die "usage: secrets.sh BIN, a folder with ngd and ng-fakenode"
command -v strace >/dev/null || die "strace is needed"
[ "$(id -u)" -eq 0 ] || sudo -n true || die "it needs root, or sudo that asks nothing"
HERE=$(cd "$(dirname "$0")" && pwd)
exec python3 -Iu - "$1" "$HERE/node" <<'PY'
import base64
import hashlib
import json
import os
import random
import resource
import secrets
import shutil
import signal
import statistics
import subprocess
import sys
import threading
import time
import uuid

sys.path.insert(0, sys.argv[2])
from fakes import RUNNING, SERVER, BIN, Ngd, check, main, path  # noqa: E402

HELD = path("store.secrets")
IMAGE = "example.test/page:1"
ANSWERS = []


class Cluster(Ngd):
    def start(self):
        log = open(path("ngd.log"), "a")
        args = ["--store", path("store"), "--listen", SERVER, "--tokens", path("tokens"), "--root-key", path("root-key"), "--shorter-times", "300"]
        core = lambda: resource.setrlimit(resource.RLIMIT_CORE, (resource.getrlimit(resource.RLIMIT_CORE)[1],) * 2)
        self.process = subprocess.Popen([f"{BIN}/ngd", *args], stdout=subprocess.PIPE, stderr=log, text=True, preexec_fn=core, cwd=path("."))
        RUNNING.append(self.process)
        line = self.process.stdout.readline()
        check("ngd starts", "authority " in line, line or open(path("ngd.log")).read()[-600:])
        self.pin = line.split("authority ")[1].split(",")[0]

    def stop(self, how=signal.SIGTERM):
        self.process.send_signal(how)
        return self.process.wait()

    def asked(self, method, where, body=None, token=None):
        done = super().asked(method, where, body, token)
        ANSWERS.append(f"{method} {where}\n{done.stdout}{done.stderr}")
        return done

    def change(self, name, plan=False, request=None, **f):
        """Asks for a change of a secret; gives its answer, or None if ngd went away."""
        f["set"] = {k: base64.b64encode(v if isinstance(v, bytes) else v.encode()).decode() for k, v in f.get("set", {}).items()}
        body = {"tenant": "root", "name": name, "request_id": request or str(uuid.uuid4()), **f}
        done = self.asked("POST", "/v1/secret/" + ("plan" if plan else "apply"), body)
        try:
            return json.loads(done.stdout)
        except ValueError:
            return None

    def made(self, name, **f):
        got = self.change(name, **f)
        check(f"a change of {name}", got and "index" in got, got)
        return got

    def not_made(self, code, words, name, **f):
        got = self.change(name, **f)
        text = json.dumps(got)
        check(f"refused with {code}", got and "rejections" in got and code in [r["code"] for r in got["rejections"]] and words in text, text[:600])

    def versions(self, name):
        """What the store says of each version of a secret."""
        fields = self.call("GET", f"/v1/object?tenant=root&kind=secret&name={name}")["fields"]
        return {v["n"]: v for f in fields if f["name"] == "versions" for v in f["value"]}

    def opens(self, name, version, field="password"):
        """Whether a version's value is there and opens: a workload held at it could be written."""
        reads = [{"secret": name, "field": field, "version": version, "path": "/run/secrets/x"}]
        got = self.call("POST", "/v1/plan", {"tenant": "root", "changeset": {"changes": [workload("probe", reads)]}})
        return not got["rejections"]

    def lost(self, name, state, versions):
        """Waits until R0501 stands so on a secret, and gives its facts."""
        for _ in range(200):
            row = self.rows("diagnosis").get(f"{name}/r0501", {})
            if (row.get("state"), row.get("facts", {}).get("versions")) == (state, versions):
                return row["facts"]
            time.sleep(0.05)
        check(f"R0501 on {name}: {state} for {versions}", False, row)

    def figure(self, name):
        return int(next(f["value"] for f in self.call("GET", "/v1/status") if f["name"] == name))


def workload(name, reads, **fields):
    return {"op": "put", "kind": "workload", "name": name, "fields": {"image": IMAGE, "secrets": reads, **fields}}


def file(secret, field="password", **f):
    return {"secret": secret, "field": field, "path": f"/run/secrets/{secret}/{field}", **f}


def sealed():
    """Every file of the folder of values: its name, and what tells its content."""
    return {n: hashlib.sha256(open(os.path.join(HELD, n), "rb").read()).hexdigest() for n in os.listdir(HELD)}


def values(name, cluster):
    """The files of one secret, by version, with how long each is."""
    secret = cluster.call("GET", f"/v1/object?tenant=root&kind=secret&name={name}")["id"].replace("-", "")
    return {int(n.split(".")[2]): os.path.getsize(os.path.join(HELD, n)) for n in os.listdir(HELD) if n.split(".")[1:2] == [secret]}


def forms(marker):
    """A text as it could be written: plain, in hex, and in base64 wherever it starts."""
    raw = marker.encode()
    found = {raw, raw.hex().encode(), raw.hex().upper().encode()}
    for before in range(3):
        for code in (base64.b64encode, base64.urlsafe_b64encode):
            whole = code(b"\0" * before + raw)
            found.add(whole[(before * 8 + 5) // 6 : (before + len(raw)) * 8 // 6])
    return found


def look(marker):
    """Where a text is, in any form, below the script's folder and in the answers."""
    places = []
    for folder, _, names in os.walk(path(".")):
        for n in names:
            with open(os.path.join(folder, n), "rb") as f:
                content = f.read()
            if any(form in content for form in forms(marker)):
                places.append(os.path.relpath(os.path.join(folder, n), path(".")))
    said = [a.split("\n")[0] for a in ANSWERS if any(form in a.encode() for form in forms(marker))]
    return places, said


def everything(cluster, names):
    """Asks for every answer that could hold something of a secret."""
    for where in ("changesets", "decisions", "usage", "files", "secret/list", "problems", "kinds"):
        cluster.asked("GET", f"/v1/{where}?tenant=root")
    for where in ("status", "outcomes", "controllers"):
        cluster.asked("GET", f"/v1/{where}")
    cluster.asked("GET", "/v1/diff?tenant=root&from=1.1")
    for kind, name in names:
        for where in ("object", "history", "referrers", "explain", "view"):
            cluster.asked("GET", f"/v1/{where}?tenant=root&kind={kind}&name={name}")
        cluster.asked("GET", f"/v1/objects?tenant=root&kind={kind}")


def life(c):
    marker = "MARK" + secrets.token_hex(12)
    name = "named-" + secrets.token_hex(4)
    first = c.made(name, set={"password": marker, "login": "app"})
    places, said = look(marker)
    check("a value is nowhere once it is set", not places and not said, f"in {places}, in the answers to {said}")
    check("the first version", first["version"] == 1 and {"field": "password", "what": "set", "bytes": len(marker)} in first["fields"], first)
    c.apply(workload("follows", [file(name)], env={"A": "b"}), workload("held", [file(name, version=1)]), workload("whole", [{"secret": name, "deliver": "environment"}]))
    runs = lambda w: next(f["value"] for f in c.call("GET", f"/v1/object?tenant=root&kind=workload&name={w}")["fields"] if f["name"] == "secret_versions")
    c.change(name, plan=True, set={"password": marker + "x"})
    check("a set moves what follows", c.made(name, set={"password": marker + "x"})["version"] == 2 and runs("follows") == {name: 2} and runs("held") == {name: 1}, runs("follows"))
    c.made(name, set={"extra": marker}, stage=True)
    check("stage moves nothing", runs("follows") == {name: 2}, runs("follows"))
    c.made(name)
    check("and then it is moved to", runs("follows") == {name: 3} == runs("whole"), runs("follows"))
    c.not_made("P0545", "held", name, destroy=1)
    check("generated", {"field": "password", "what": "generated"} in c.made(name, generate=["password"])["fields"])
    c.made(name, set={"password": marker}, imported=True)
    check("how each was made", [v["how"] for v in c.versions(name).values()] == ["set", "set", "set", "generated", "imported"], c.versions(name))
    c.made(name, destroy=2)
    check("a destroyed version's file is gone", sorted(values(name, c)) == [1, 3, 4, 5] and c.versions(name)[2]["destroyed_by"] == "ann", values(name, c))
    c.made("gone", set={"password": marker + "y"})
    c.apply({"op": "delete", "kind": "secret", "name": "gone"})
    check("a deleted secret leaves its number", sorted(os.path.getsize(os.path.join(HELD, n)) for n in os.listdir(HELD))[0] == 0)
    # What is not a change of a secret, with a value in it where one could be said back.
    for body in ({"set": {"password": marker}}, {"set": marker}, {"set": [marker]}, {marker: 1}, {"generate": marker}, {"set": {"p": marker}, "destroy": 1}):
        c.asked("POST", "/v1/secret/apply", {"tenant": "root", "name": name, "request_id": str(uuid.uuid4()), **body})
    c.change(name, set={"password": marker, "bad/name": marker})
    c.apply(workload("other", []))
    everything(c, [("secret", name), ("workload", "follows"), ("workload", "whole")])
    c.kill()
    everything(c, [("secret", name)])
    places, said = look(marker)
    check("a value is nowhere", not places and not said, f"in {places}, in the answers to {said}")
    places, said = look(name)
    check("and the look sees what is there", any(p.startswith("store/") for p in places) and len(said) > 20, f"{places} {said}")
    check("each file is its owner's alone", {os.stat(HELD).st_mode & 0o777, *(os.stat(os.path.join(HELD, n)).st_mode & 0o777 for n in os.listdir(HELD))} == {0o700, 0o600})
    print(f"1. five versions, {len(ANSWERS)} answers and every file: no value")
    return marker, name


def core(c, marker):
    pid = c.process.pid
    if os.getuid() != 0:
        check("its memory is closed", os.stat(f"/proc/{pid}/mem").st_uid == 0 and os.stat("/proc/self/mem").st_uid == os.getuid())
    c.process.send_signal(signal.SIGABRT)
    _, status = os.waitpid(pid, 0)
    check("it ended by the signal", os.WIFSIGNALED(status) and os.WTERMSIG(status) == signal.SIGABRT, status)
    check("no core", not os.WCOREDUMP(status))
    c.start()
    print("2. aborted: no core file, and its memory is not its user's to read")


def tree(*roots):
    """Every file below some folders, with what tells whether it was written."""
    out = {}
    for root in roots:
        for folder, _, names in os.walk(root):
            out[folder] = os.stat(folder).st_mtime_ns
            for n in names:
                f = os.path.join(folder, n)
                out[f] = (os.stat(f).st_mtime_ns, os.path.getsize(f))
    return out


def keys(c):
    c.stop()
    before = tree(path("store"), HELD)
    key = open(path("root-key")).read()

    def refused(words):
        args = ["--store", path("store"), "--listen", SERVER, "--tokens", path("tokens"), "--root-key", path("root-key")]
        done = subprocess.run([f"{BIN}/ngd", *args], capture_output=True, text=True, timeout=30)
        check("ngd refuses to start", done.returncode != 0 and words in done.stderr and "listening" not in done.stdout, done.stdout + done.stderr)

    with open(path("root-key"), "w") as f:
        f.write(secrets.token_hex(32))
    refused("not the one")
    with open(path("root-key"), "w") as f:
        f.write(key)
    check("nothing was written", tree(path("store"), HELD) == before)
    os.rename(os.path.join(HELD, "key"), path("key-aside"))
    refused("no file `key`")
    os.rename(path("key-aside"), os.path.join(HELD, "key"))
    c.start()
    print("3. another root key, and values with no key: refused, and not a byte written")


def damage(c, name):
    secret = c.call("GET", f"/v1/object?tenant=root&kind=secret&name={name}")["id"].replace("-", "")
    file_of = lambda n: next(os.path.join(HELD, f) for f in os.listdir(HELD) if f.endswith(f".{secret}.{n}"))
    c.stop()
    changed, gone, moved = file_of(1), file_of(4), file_of(5)
    whole = open(changed, "rb").read()
    with open(changed, "r+b") as f:
        f.seek(20)
        f.write(bytes([f.read(1)[0] ^ 1]))
    kept = open(gone, "rb").read()
    os.remove(gone)
    c.start()
    check("one that was changed does not open", not c.opens(name, 1))
    check("one that is gone is not there", not c.opens(name, 4))
    check("the others are as they were", c.opens(name, 3) and c.opens(name, 5))
    c.apply(workload("other", [], env={"A": "c"}))
    row = c.lost(name, "open", "1, 4")
    check("and says why", "does not open" in row["error"], row)
    with open(gone, "wb") as f:
        f.write(open(moved, "rb").read())
    c.kill()
    check("another version's value in its place does not open", not c.opens(name, 4) and c.lost(name, "open", "1, 4"))
    # What is put back is found with no start between.
    with open(gone, "wb") as f:
        f.write(kept)
    c.lost(name, "open", "1")
    check("one that is put back opens", c.opens(name, 4))
    with open(changed, "wb") as f:
        f.write(whole)
    c.lost(name, "ended", "1")
    check("and so does the other", c.opens(name, 1))
    os.remove(gone)
    c.lost(name, "open", "4")
    check("one that goes while ngd runs is told in a plan too", not c.opens(name, 4))
    c.made(name, destroy=4)
    c.lost(name, "ended", "4")
    print("4. a value changed, one taken away and one moved: told, nothing else is touched, and R0501 opens and ends with them")


def killed(c):
    """Kills ngd at a system call on one path, while it keeps, destroys or deletes."""
    c.made("k", generate=["password", "other"])
    for n in range(3):
        c.made("k", generate=["password"])
    ids = [c.call("GET", f"/v1/object?tenant=root&kind={k}&name={n}")["id"].replace("-", "") for k, n in (("tenant", "root"), ("secret", "k"))]
    latest, content, orphans = 4, sealed(), 0
    at = lambda n: os.path.join(HELD, f"{ids[0]}.{ids[1]}.{n}")
    # What stays of the newest number is an empty file, so nothing is written in it. The last of these
    # is after the whole of it, and before the entry in the store.
    write = [("openat", ".part"), ("write", ".part"), ("fsync", ".part"), ("rename", ".part"), ("fsync", None), ("close", None)]
    steps = [("keep", *s) for s in write] + [("destroy", "unlink", "")] + [("destroy newest", *s) for s in write if s[0] != "write"]

    def under(call, target, request):
        """Has ngd killed at the next such call, asks, and starts it again."""
        tasks = f"/proc/{c.process.pid}/task"
        calls = {"rename": "?rename,?renameat,?renameat2", "unlink": "?unlink,?unlinkat"}.get(call, call)
        # ngd's memory is closed to its own user, so only root sees which path a call is for.
        tracer = subprocess.Popen([*(() if os.getuid() == 0 else ("sudo", "-n")), "strace", "-f", "-qq", "-o", "/dev/null", "-P", target,
                                   "-e", f"trace={calls}", "-e", f"inject={calls}:signal=KILL:when=1", "-p", str(c.process.pid)], stderr=subprocess.DEVNULL)
        for _ in range(200):
            if all("TracerPid:\t0" not in open(f"{tasks}/{t}/status").read() for t in os.listdir(tasks)):
                break
            time.sleep(0.05)
        request()
        try:
            c.process.wait(5)
        except subprocess.TimeoutExpired:
            c.process.kill()
            check(f"it was killed at {call} of {os.path.basename(target)}", False)
        tracer.wait()
        c.start()

    for what, call, end in steps:
        rid = str(uuid.uuid4())
        highest = max(v for v in values("k", c))
        n = highest + 1 if what == "keep" else min(v for v, e in c.versions("k").items() if not e.get("destroyed_at")) if what == "destroy" else latest
        ask = lambda: c.change("k", request=rid, **({"generate": ["password"]} if what == "keep" else {"destroy": n}))
        under(call, HELD if end is None else at(n) + end, ask)
        check("nothing half written is left", not any(f.endswith(".part") for f in os.listdir(HELD)), os.listdir(HELD))
        before = c.versions("k")
        got = ask()
        after = c.versions("k")
        if what == "keep":
            check(f"one version after a kill at {call}", got["version"] == max(after) and len(after) == len(before) + (max(before) == latest), (got, before, after))
            check("and it opens", c.opens("k", got["version"]) and c.opens("k", got["version"], "other"))
            latest = got["version"]
        else:
            check(f"destroyed after a kill at {call}", got.get("replayed") and after[n]["destroyed_at"] and not values("k", c).get(n), (got, after[n], values("k", c)))
            if n == latest:
                latest = c.made("k", generate=["password", "other"])["version"]
                check("a number that is gone is not used again", latest == n + 1, latest)
        now = sealed()
        check("no number got a second value", all(now.get(f, h) == h or os.path.getsize(os.path.join(HELD, f)) == 0 for f, h in content.items()))
        content = {**content, **now}
    for call, end in [("openat", ".part"), ("rename", ".part"), ("unlink", "")]:
        name = f"d{call}"
        for _ in range(3):
            c.made(name, generate=["password"])
        secret = c.call("GET", f"/v1/object?tenant=root&kind=secret&name={name}")["id"].replace("-", "")
        which = 3 if end else 1
        under(call, os.path.join(HELD, f"{ids[0]}.{secret}.{which}{end}"), lambda: c.asked("POST", "/v1/apply", {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": [{"op": "delete", "kind": "secret", "name": name}]}}))
        left = [os.path.getsize(os.path.join(HELD, f)) for f in os.listdir(HELD) if f".{secret}." in f]
        check(f"a deleted secret has no value after a kill at {call}", left == [0], left)
    content = sealed()
    seen = {"no answer": 0, "answered": 0}
    # The client takes most of a request's time to start, so the moment is chosen around a whole one.
    began = time.time()
    c.made("k", generate=["password"])
    whole, content = time.time() - began, sealed()
    # The first is long before the answer and the last long after it.
    for wait in [0.1, *(random.uniform(0.6, 1.2) for _ in range(38)), 4]:
        rid = str(uuid.uuid4())
        timer = threading.Timer(wait * whole, lambda: c.process.send_signal(signal.SIGKILL))
        timer.start()
        first = c.change("k", request=rid, generate=["password"])
        timer.join()
        c.process.wait()
        c.start()
        before = c.versions("k")
        got = c.change("k", request=rid, generate=["password"])
        seen["answered" if first and "index" in first else "no answer"] += 1
        check("what was answered stands", not (first and "index" in first) or got["version"] == first["version"] and got.get("replayed"), (first, got))
        check("one version, not two", got["version"] == max(c.versions("k")) and len(c.versions("k")) - len(before) == (0 if got.get("replayed") else 1), got)
        now = sealed()
        check("no number got a second value", all(now[f] == h for f, h in content.items()))
        content = now
    check("some kills came before the answer and some after", all(seen.values()), seen)
    held, named = values("k", c), [n for n, v in c.versions("k").items() if not v.get("destroyed_at")]
    check("every version the store names is there", all(held.get(n) for n in named), (held, named))
    check("and what it does not know is counted", c.figure("secret_versions_the_store_does_not_know") == len([n for n, size in held.items() if size and n not in named]) , held)
    print(f"5. killed at {len(steps) + 3} chosen steps and 40 times by chance ({seen}): one version a request, no number twice; {len([n for n in held if n not in named])} values nobody names are kept")

    c.made("left", generate=["password"])
    before = c.figure("secret_versions_the_store_does_not_know")
    # Two go at once and two when it is long over, so that there are some of either kind on any machine.
    waits = [0, 0, *(random.uniform(0.4, 1.1) for _ in range(36)), 4, 4]
    for wait in waits:
        body = json.dumps({"tenant": "root", "name": "left", "request_id": str(uuid.uuid4()), "generate": ["password"]})
        client = subprocess.Popen([f"{BIN}/ng-fakenode", "call", SERVER, c.pin, c.token, "POST", "/v1/secret/apply"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
        client.stdin.write(body)
        client.stdin.close()
        time.sleep(wait * whole)
        client.kill()
        client.wait()
    # One more, whose turn comes after all of theirs.
    last = c.made("left", generate=["password"])["version"]
    held, named = values("left", c), c.versions("left")
    check("a client that goes leaves no value behind", sorted(held) == sorted(named) == list(range(1, last + 1)), (held, sorted(named)))
    check("nor one the store does not know", c.figure("secret_versions_the_store_does_not_know") == before)
    check("some of them were made and some never began", 2 < last < 42, last)
    print(f"   40 clients killed while they waited: {last - 2} changes were made, each whole")


def older(c):
    c.made("old", set={"password": "one"})
    c.stop()
    shutil.copytree(path("store"), path("store.copy"))
    c.start()
    base = c.figure("secret_versions_the_store_does_not_know")
    c.made("old", set={"password": "two"})
    c.made("old", set={"password": "three"})
    c.made("old", destroy=3)
    c.made("newer", set={"password": "four"})
    c.stop()
    before = sealed()
    shutil.rmtree(path("store"))
    os.rename(path("store.copy"), path("store"))
    c.start()
    check("what the older store does not know is kept and counted", sealed() == before and c.figure("secret_versions_the_store_does_not_know") == base + 2)
    check("it is not served", not c.opens("old", 2) and c.opens("old", 1))
    check("no number is used twice", c.made("old", set={"password": "five"})["version"] == 4)
    now = sealed()
    check("and no value is another", all(now.get(f, h) == h for f, h in before.items() if os.path.exists(os.path.join(HELD, f))) and len(now) == len(before), (len(before), len(now)))
    c.made("newer", set={"password": "six"})
    print("6. an older store beside newer values: they are kept, counted and not served, and numbers go on above them")


def limits(c):
    big = "x" * (64 << 10)
    c.made("l", set={"a": big, "b": big, "c": big, "d": big})
    c.not_made("P0104", "65536", "l", set={"a": big + "x"})
    c.not_made("P0104", "262144", "l", set={"e": "x"})
    c.made("many", generate=[f"f{i}" for i in range(64)])
    c.not_made("P0104", "at most 64", "many", generate=["f64"])
    # What a workload may take: variables of 256 KiB in all, and 1 MiB of a node for everything.
    c.made("v", set={"a": "x" * 65000, "b": "x" * 65000})
    variables = lambda *fields: [{"secret": "v", "field": f, "deliver": "environment", "variable": f"V{i}"} for i, f in enumerate(fields)]
    c.apply(workload("env", variables("a", "b", "a")))
    over = c.asked("POST", "/v1/apply", {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": [workload("env2", variables("a", "b", "a", "b", "a"))]}})
    check("variables past 256 KiB", "P0111" in over.stdout and "256 KiB" in over.stdout, over.stdout)
    files = lambda n: [{"secret": "l", "field": "abcd"[i % 4], "path": f"/run/secrets/{i}"} for i in range(n)]
    c.apply(workload("files", files(7)))
    over = c.asked("POST", "/v1/apply", {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": [workload("files2", files(8))]}})
    check("a node's memory past 1 MiB", "P0111" in over.stdout and "1024 KiB" in over.stdout, over.stdout)
    # A set that would take a workload past a limit is refused for it, and one at rest is not.
    c.made("grows", set={"a": "x"})
    c.apply(workload("grown", [{"secret": "grows", "path": f"/run/secrets/{i}"} for i in range(9)]))
    c.not_made("P0111", "grown", "grows", set={"a": big, "b": big})
    # The tenant's quota of files, for the values by themselves.
    c.apply({"op": "put", "kind": "tenant", "name": "small", "fields": {"files": 100_000}})
    small = lambda **f: c.asked("POST", "/v1/secret/apply", {"tenant": "root/small", "name": "s", "request_id": str(uuid.uuid4()), **f})
    check("within the quota", small(set={"a": base64.b64encode(big.encode()).decode()}).returncode == 0)
    over = small(set={"a": base64.b64encode(big.encode()).decode()})
    check("past the quota", "Q0203" in over.stdout, over.stdout)
    for n in range(2, 257):
        c.made("h", generate=["password"]) if n > 2 else (c.made("h", generate=["password"]), c.made("h", generate=["password"]))
    c.not_made("P0104", "destroy", "h", generate=["password"])
    c.made("h", destroy=1)
    c.made("h", generate=["password"])
    row = len(c.asked("GET", "/v1/object?tenant=root&kind=secret&name=h").stdout)
    print(f"7. each limit is refused with its figure; a secret of 256 versions is {row} bytes of JSON")


def many(c):
    c.made("m", generate=["password"])

    def one():
        # A person has five writes in hand at most, and the next is told to try again.
        request = str(uuid.uuid4())
        while (c.change("m", request=request, generate=["password"]) or {}).get("code") == "Q0101":
            time.sleep(0.03)
    threads = [threading.Thread(target=one) for _ in range(8)]
    [t.start() for t in threads]
    [t.join() for t in threads]
    check("eight at once are eight versions", sorted(c.versions("m")) == list(range(1, 10)), sorted(c.versions("m")))
    c.made("ten", generate=["password"])
    c.apply(*[workload(f"ten{i}", [file("ten")]) for i in range(10)])
    c.made("none", generate=["password"])
    took = {"ten": [], "none": []}
    for _ in range(20):
        for name, times in took.items():
            at = time.time()
            got = c.made(name, generate=["password"])
            times.append((time.time() - at) * 1000)
            check("what moved", len(got["plan"]["objects"]) == (11 if name == "ten" else 1), got)
    start = time.time()
    c.asked("GET", "/v1/status")
    call = (time.time() - start) * 1000
    print(f"8. a set with ten workloads to move takes {statistics.median(took['ten']):.1f} ms and one with none {statistics.median(took['none']):.1f} ms, by the client's clock, whose start and connection take {call:.1f} ms of it (median of 20)")


def run():
    c = Cluster()
    marker, name = life(c)
    core(c, marker)
    keys(c)
    damage(c, name)
    killed(c)
    older(c)
    limits(c)
    many(c)
    places, said = look(marker)
    check("a value is nowhere at the end", not places and not said, f"in {places}, in the answers to {said}")


main("SECRETS", run)
PY

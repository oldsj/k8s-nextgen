"""An ngd on a disk store and nodes that are no machines, for the scripts beside this one. Its first
argument is the folder that holds ngd and ng-fakenode. It needs no root."""

import json
import os
import queue
import re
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
WORK = tempfile.mkdtemp(prefix="ngfake.")
PORT = int(os.environ.get("FIRST_PORT", 27850))
SERVER = f"127.0.0.1:{PORT}"
RUNNING = []
# ngd does not run as root. A script that does, for its node, has it run as nobody.
USER = 65534 if os.geteuid() == 0 else None
# The threads that start more of them, and what tells those to end.
LIVING, OVER = [], threading.Event()


class Wrong(Exception):
    pass


def check(what, holds, seen=""):
    if not holds:
        raise Wrong(f"{what}: {seen}")


def path(name):
    return os.path.join(WORK, name)


class Ngd:
    def __init__(self, *options):
        self.options = ["--audit-every", "5", *options]
        key = path("root-key")
        with open(os.open(key, os.O_CREAT | os.O_WRONLY, 0o600), "w") as f:
            f.write(secrets.token_hex(32))
        open(os.open(path("tokens"), os.O_CREAT | os.O_WRONLY, 0o600), "w").close()
        self.program = f"{BIN}/ngd"
        if USER:
            os.chmod(WORK, 0o755)
            self.program = shutil.copy(self.program, path("ngd"))
            for folder in ("store", "store.secrets"):
                os.mkdir(path(folder), 0o700)
            for name in ("root-key", "tokens", "store", "store.secrets"):
                os.chown(path(name), USER, USER)
        self.token = self.person("ann")
        self.start()

    def person(self, name, expires="never", role="admin", tenant="root"):
        """A token of a new line of the credential file, which ngd is not told of."""
        made = subprocess.run([f"{BIN}/ngd", "token", "add", path("tokens"), name, role, tenant, expires], capture_output=True, text=True, check=True)
        return made.stdout.split()[-1]

    def forget(self, token):
        """Takes its line out again, and tells ngd nothing."""
        subprocess.run([f"{BIN}/ngd", "token", "remove", path("tokens"), token], check=True)

    def start(self):
        log = open(path("ngd.log"), "a")
        args = ["--store", path("store"), "--listen", SERVER, "--tokens", path("tokens"), "--root-key", path("root-key"), *self.options]
        self.process = subprocess.Popen([self.program, *args], stdout=subprocess.PIPE, stderr=log, text=True, user=USER, group=USER, extra_groups=[] if USER else None)
        RUNNING.append(self.process)
        line = self.process.stdout.readline()
        self.pin = line.split("authority ")[1].split(",")[0]

    def kill(self):
        self.process.send_signal(signal.SIGKILL)
        self.process.wait()
        self.start()

    def asked(self, method, where, body=None, token=None):
        return subprocess.run([f"{BIN}/ng-fakenode", "call", SERVER, self.pin, token or self.token, method, where], input=json.dumps(body or {}), capture_output=True, text=True)

    def call(self, method, where, body=None, token=None):
        done = self.asked(method, where, body, token)
        check(f"{method} {where}", done.returncode == 0, done.stdout + done.stderr)
        return json.loads(done.stdout)

    def command(self, tenant, *words, token=None):
        """The command line as a person has it, begun."""
        file = path("credential")
        with open(os.open(file, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "w") as f:
            json.dump({"server": SERVER, "authority": [self.pin], "token": token or self.token, "tenant": tenant}, f)
        return subprocess.Popen([f"{BIN}/nextgen", *words], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env={**os.environ, "NEXTGEN_CREDENTIAL": file})

    def apply(self, *changes, tenant="root"):
        return self.call("POST", "/v1/apply", changeset(changes, tenant))

    def refused(self, code, *changes):
        done = self.asked("POST", "/v1/apply", changeset(changes))
        check(f"refused with {code}", done.returncode != 0 and code in done.stdout + done.stderr, done.stdout + done.stderr)

    def join(self, name):
        file = path(f"join-{name}")
        with open(file, "w") as f:
            f.write(self.call("POST", "/v1/node/add", {"name": name, "request_id": str(uuid.uuid4())})["join"])
        return file

    def remove(self, name, plan=False):
        """Removes a node, or says what that would do."""
        return self.call("POST", "/v1/node/remove", {"name": name, "request_id": str(uuid.uuid4()), "plan": plan})

    def rows(self, kind, tenant="root"):
        """The live rows of a decision kind, by name, each with its fields by name. An instance's
        name ends with a part of its workload's identity (page/0-1a2b3c4d), which is left out."""
        rows = self.call("GET", f"/v1/objects?tenant={tenant}&kind={kind}")
        name = lambda r: re.sub("/0-[0-9a-f]{8}", "/0", r["name"])
        return {name(r): {**{f["name"]: f["value"] for f in r["fields"]}, "id": r["id"], "rev": r["rev"], "name": r["name"]} for r in rows}

    def controllers(self):
        """Each controller's figures, by its name."""
        return {c["name"]: c for c in self.call("GET", "/v1/controllers")["controllers"]}

    def audited(self):
        """Every object is asked about once more, from now on, and nothing was missed."""
        figures = lambda: self.call("GET", "/v1/controllers")
        before = figures()["audits"]
        # One that is under way began earlier.
        now = soon("an audit", lambda: (f := figures())["audits"] >= before + 2 and f, 60)
        check("no cause was missed", not any(c["missed"] for c in now["controllers"]) and "stopped" not in now, now)
        # With what the audit then wrote, which tells what the cause was.
        found = [line.strip() for line in open(path("ngd.log")) if "the audit found" in line or ": audit: " in line]
        check("nor before a kill", not found, found)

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

    def report(self, executions=(), applied=None, session=None, signed_out=()):
        self.seq += 1
        self.send({"Report": {"session": session or self.session, "seq": self.seq, "applied": applied, "executions": list(executions), "volumes": [], "gateways": [], "signed_out": list(signed_out), "backups": [], "facts": None}})

    def set(self):
        """A whole set or a change: its version, its instances. The other items are in `others`."""
        version = self.until("SetBegin")["version"]
        items, self.others = [], []
        while True:
            m = self.next()
            if "SetEnd" in m:
                return version, items
            if "Put" in m:
                (items if "Instance" in m["Put"] else self.others).append(next(iter(m["Put"].values())))

    def close(self):
        self.process.kill()
        self.process.wait()


SINCE = {}


def running(instance, execution, generation=1):
    """An execution that is ready, and has been since it was first told."""
    ms = 10 + int((time.monotonic() - SINCE.setdefault(execution, time.monotonic())) * 1000)
    phase = {"Running": {"readiness": {"Ready": {"for_ms": ms}}, "memory": {"used": 1, "peak": 1, "killed": 0}}}
    return {"id": execution, "instance": instance, "generation": generation, "image": None, "runtime": None, "for_ms": ms, "phase": phase}


def end(instance, execution, generation=1, how={"Code": 3}):
    return {"Ends": [{"id": execution, "instance": instance, "generation": generation, "exit": how, "ended_at_ms": 1, "ran_ms": 5, "was_ready": False, "out_of_memory": False, "process_limit": False, "memory_peak": 1, "last_output": "", "not_kept": 0}]}


def fresh():
    return uuid.uuid4().hex


def changeset(changes, tenant="root"):
    return {"tenant": tenant, "request_id": str(uuid.uuid4()), "changeset": {"changes": list(changes)}}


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


def main(name, run):
    """Runs a script's cases, and ends with NAME PASS or NAME FAIL."""
    try:
        run()
        good = True
    except Wrong as e:
        print(f"{name.lower()}: {e}", file=sys.stderr)
        good = False
    finally:
        OVER.set()
        # A node that was on its way back starts one more.
        for _ in range(2):
            for p in list(RUNNING):
                if p.poll() is None:
                    p.kill()
            for t in LIVING:
                t.join(5)
    for log in ("ngd.log", "nodes.log"):
        if not good and os.path.exists(path(log)):
            print(f"--- the end of {log}\n{open(path(log)).read()[-3000:]}", file=sys.stderr)
    shutil.rmtree(WORK)
    print(f"{name} {'PASS' if good else 'FAIL'}")
    sys.exit(0 if good else 1)

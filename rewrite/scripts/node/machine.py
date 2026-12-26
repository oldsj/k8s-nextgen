"""A node that is no machine and lives as one does: it runs what it is asked to, tells how each ended
until that is stored, and goes on alone while it is cut off."""

import json
import queue
import subprocess
import threading
import time

from fakes import BIN, LIVING, OVER, RUNNING, SERVER, check, fresh, path, soon

GIB = 1 << 30


def named(item):
    """What tells an item from the others of its kind: its identity, a call's two ends, or a
    secret and its version."""
    return item if isinstance(item, str) else item.get("id") or item.get("run") or json.dumps([item[k] for k in ("caller", "callee", "secret", "version") if k in item])


# What each workload's process does, by the word its command begins with. One that is not here is
# ready at once.
DOES = {}
# What each has written by now, by the same word. One that is not here has written nothing, and of
# one that has None its node never says.
PRINTS = {}
# The volume group of every node, which its own words beside a volume's fault name.
GROUP = "feldspar"


def failed(reason):
    return {"Failed": {"reason": reason, "detail": f"volume group {GROUP}: it is not on /dev/{GROUP}"}}


class Machine:
    """A node that keeps what it runs over its connections, as an agent does. It reports what is
    new, and what it reported before after so many seconds."""

    def __init__(self, ngd, name, memory, *how, every=1):
        self.ngd, self.name, self.memory, self.every, self.join = ngd, name, memory, every, ngd.join(name)
        self.how = ["run", fresh(), "memory", str(memory), *how]
        self.runs, self.ended, self.ends = {}, {}, []
        self.items, self.volumes, self.version = {}, {}, None
        # What its disk has of each volume, `Made` or `Aside`. Its group may come late, as after a boot.
        self.disk, self.late, self.lacks = {}, False, {}
        # Why it cannot give a volume, by the volume, and those that it does not remove when asked.
        self.faults, self.stuck = {}, set()
        # The runs of backups that it was ordered, each as it came. `copies` says what became of one, or
        # None while it goes on; it is told for as long as the order is there.
        self.orders, self.copies, self.copied = {}, lambda order: None, {}
        # Used and free of its volume group, by what its disk has, once that is another than its hello said.
        self.room, self.told_room = None, None
        self.delivers = how[how.index("delivers") + 1].split(",") if "delivers" in how else ["Calls", "Volumes"]
        # What was started on a volume that another one had still.
        self.twice, self.away = [], False
        self.token, self.facts, self.count = [], None, {}
        # What each execution's command was, and the connection that its output goes out on.
        self.commands, self.bulk = {}, None
        self.lock = threading.RLock()
        self.connected = threading.Event()
        LIVING.append(threading.Thread(target=self.live, daemon=True))
        LIVING[-1].start()
        check(f"node {name}", self.connected.wait(10), "no session")

    def cut(self):
        self.away = True
        self.process.kill()
        soon(f"{self.name} is cut off", lambda: not self.connected.is_set())

    def reboot(self):
        """Its machine starts again: what it ran is lost, and it says so when it is back."""
        self.cut()
        with self.lock:
            for i in list(self.runs):
                self.end(i, {"lost": True})
            self.version, self.how[1] = None, fresh()
        self.back()

    def back(self):
        self.away = False
        check(f"node {self.name}", self.connected.wait(10), "no session")

    def live(self):
        """Its loop: a connection for as long as one lasts, and what it runs goes on without."""
        while not OVER.is_set():
            with self.lock:
                self.tick()
            if self.away or not self.connect():
                time.sleep(0.02)

    def connect(self):
        with open(path("nodes.log"), "a") as log:
            self.process = subprocess.Popen([f"{BIN}/ng-fakenode", "node", self.join, path(f"key-{self.name}"), *self.how, *self.token], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True)
        RUNNING.append(self.process)
        first = self.process.stdout.readline()
        if "Welcome" not in first:
            self.process.stdout.close()
            self.gone()
            return False
        self.token = ["no-token"]
        heard = queue.Queue()
        threading.Thread(target=self.hear, args=(self.process.stdout, heard), daemon=True).start()
        self.welcome = json.loads(first)["Welcome"]
        self.session, self.seq, self.version, told, at = self.welcome["session"], 0, None, None, 0
        try:
            while True:
                try:
                    line = heard.get(timeout=0.02)
                except queue.Empty:
                    line = ""
                if line is None:
                    return True
                with self.lock:
                    if line:
                        self.take(json.loads(line))
                    self.tick()
                    now = self.said()
                    if now != told or time.monotonic() > at + self.every:
                        self.report()
                        told, at = now, time.monotonic()
                self.connected.set()
        except OSError:
            return True
        finally:
            self.connected.clear()
            if self.bulk:
                self.bulk.kill()
                self.bulk.wait()
                self.bulk = None
            self.process.kill()
            self.gone()

    def beside(self, server, pin):
        """A connection for contents and output, for its session."""
        s = self.session
        number = f"{s['generation']}.{s['term']}.{s['count']}"
        return subprocess.Popen([f"{BIN}/ng-fakenode", "bulk", server, pin, number, self.welcome["bulk_key"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

    def file(self, sha256):
        """What the control plane answers it for a content: the content, or None."""
        with self.beside(SERVER, self.ngd.pin) as bulk:
            answer, _, text = bulk.communicate(json.dumps({"file": sha256}))[0].partition("\n")
        return None if json.loads(answer) == "NotYours" else text[:-1]

    def tell(self, wanted):
        """What an execution has written, from where it is asked for. It keeps the last 100 bytes."""
        text = PRINTS.get(self.commands.get(wanted["exec"]), "a line\n")
        if text is None:
            return
        kept = max(0, len(text) - 100)
        start = min(len(text), max(kept, wanted["from"]["Byte"] if wanted["from"] != "End" else len(text) - wanted["most"]))
        self.bulk = self.bulk or self.beside(SERVER, self.ngd.pin)
        ended = wanted["exec"] not in [r["id"] for r in self.runs.values()]
        self.bulk.stdin.write(json.dumps({"output": [wanted["ask"], start, ended, text[start : start + wanted["most"]]]}) + "\n")
        self.bulk.stdin.flush()

    def hear(self, stdout, heard):
        with stdout:
            for line in stdout:
                heard.put(line)
        heard.put(None)

    def gone(self):
        """Gives back what a connection held: there are hundreds of them while ngd is away."""
        self.process.wait()
        try:
            self.process.stdin.close()
        except OSError:
            pass
        RUNNING.remove(self.process)

    def take(self, m):
        """A message: the items of the set as they are asked for, once a change of it is whole."""
        if "SetBegin" in m:
            self.asked = {} if m["SetBegin"]["from"] is None else dict(self.items)
        elif "Put" in m:
            (kind, item), = m["Put"].items()
            self.asked[(kind, named(item))] = item
        elif "Drop" in m:
            (kind, item), = m["Drop"].items()
            self.asked.pop((kind, named(item)), None)
        elif "SetEnd" in m:
            self.items, self.version = self.asked, m["SetEnd"]["version"]
            asks = {i: item for (kind, i), item in self.items.items() if kind == "Instance"}
            for i, r in self.runs.items():
                if i not in asks or asks[i]["generation"] != r["generation"]:
                    r["stops"] = min(r["stops"], time.monotonic() + self.does(r).get("stops", 0))
            self.volumes = {i: item for (kind, i), item in self.items.items() if kind == "Volume"}
            orders = {i: item for (kind, i), item in self.items.items() if kind == "Backup"}
            self.orders.update(orders)
            self.copied = {i: self.copied.get(i) for i in orders}
            self.forget()
        elif "EndsStored" in m:
            for e in m["EndsStored"]:
                if e in self.ended:
                    self.ended[e]["stored"] = True
            self.ends = [e for e in self.ends if e["id"] not in m["EndsStored"]]
            self.forget()
        elif "OutputWanted" in m:
            self.tell(m["OutputWanted"])

    def forget(self):
        self.lacks = {i: e for i, e in self.lacks.items() if self.asks(i)}
        asks = lambda e: self.asks(e["instance"]).get("generation") == e["generation"]
        self.ended = {x: e for x, e in self.ended.items() if not e["stored"] or asks(e)}

    def asks(self, instance):
        return self.items.get(("Instance", instance), {})

    def mounted(self):
        return {v for r in self.runs.values() for v in r["mounts"]}

    def keep(self):
        """Does what is asked of each volume that nothing here has."""
        mounted = self.mounted()
        for i, v in self.volumes.items():
            was = self.disk.get(i)
            if self.late or i in mounted or i in self.faults:
                continue
            if v["want"] == "Here" and (was or not v["existing"]):
                self.disk[i] = "Made"
            elif v["want"] == "Aside" and was:
                self.disk[i] = "Aside"
            elif v["want"] == "Gone" and was == "Aside" and i not in self.stuck:
                del self.disk[i]

    def phases(self):
        mounted = self.mounted()

        def phase(i):
            asked = self.volumes.get(i, {"want": "Here", "existing": False})
            if self.late:
                return "NotReady"
            if i in mounted:
                return "Mounted"
            if i in self.faults:
                return failed(self.faults[i])
            missing = failed({"VolumeMissing": {"volume": i}}) if asked["existing"] else "NotReady"
            return self.disk.get(i) or (missing if asked["want"] == "Here" else "Gone")

        return {i: phase(i) for i in [*self.volumes, *(i for i in self.disk if i not in self.volumes)]}

    def start(self, instance):
        asked, now = self.asks(instance), time.monotonic()
        mounts = {m["volume"] for m in asked["mounts"]}
        self.lacks.pop(instance, None)
        phases = self.phases()
        if lacks := [phases[v] for v in mounts if phases.get(v) not in ("Made", "Mounted") or self.volumes[v]["want"] != "Here" or not self.volumes[v]["existing"]]:
            if fault := next((p for p in lacks if isinstance(p, dict)), None):
                self.lacks[instance] = {"id": instance, "instance": instance, "generation": asked["generation"], "phase": fault}
            return
        self.twice += [asked for r in self.runs.values() if mounts & r["mounts"]]
        self.runs[instance] = {"id": fresh(), "instance": instance, "generation": asked["generation"], "command": asked["command"], "mounts": mounts, "since": now, "ready": None, "stops": float("inf")}
        self.count[instance] = self.count.get(instance, 0) + 1
        self.commands[self.runs[instance]["id"]] = (asked["command"] or [""])[0]

    def does(self, r):
        does = DOES.get(r["command"][0] if r["command"] else "", {})
        return {} if self.count[r["instance"]] > does.get("times", 1 << 30) else does

    def end(self, instance, does):
        r, now = self.runs.pop(instance), time.monotonic()
        how = "Lost" if "lost" in does else {"Signal": does["signal"]} if "signal" in does else {"Code": does["exit"]}
        ran = int((now - r["since"]) * 1000)
        self.ended[r["id"]] = {"id": r["id"], "instance": instance, "generation": r["generation"], "stored": False}
        self.ends.append({"id": r["id"], "instance": instance, "generation": r["generation"], "exit": how, "ended_at_ms": int(time.time() * 1000), "ran_ms": ran, "was_ready": r["ready"] is not None, "out_of_memory": does.get("oom", False), "process_limit": does.get("processes", False), "memory_peak": 1, "last_output": "", "not_kept": 0})
        return r

    def tick(self):
        """What its processes came to since the last time."""
        now = time.monotonic()
        self.keep()
        self.copied = {i: ended or self.copies(self.orders[i]) for i, ended in self.copied.items()}
        for i, r in list(self.runs.items()):
            does = self.does(r)
            if now >= r["stops"]:
                self.end(i, {"signal": 15})
                continue
            if "fault" in does or "silent" in does:
                r["ready"] = None
            elif r["ready"] is None and does.get("ready", "exit" not in does):
                r["ready"] = now
            if "exit" in does and now >= r["since"] + does.get("after", 0.02):
                self.end(i, does)
                # With nobody to ask, it runs again what it was asked for last.
                if not self.connected.is_set() and self.version is not None:
                    self.start(i)
        for i in [i for kind, i in self.items if kind == "Instance"]:
            if i not in self.runs and not any(e["instance"] == i and e["generation"] == self.asks(i)["generation"] for e in self.ended.values()):
                self.start(i)

    def said(self):
        """What a report says beside lengths of time: one is sent when it changes."""
        runs = [(r["id"], r["ready"], r["stops"], json.dumps(self.does(r))) for r in self.runs.values()]
        return (self.version, runs, list(self.ended), [e["id"] for e in self.ends], self.phases(), list(self.lacks), json.dumps(self.copied), self.facts, self.room and self.room(self.disk))

    def report(self):
        now = time.monotonic()
        ms = lambda since: int((now - since) * 1000)

        def phase(r):
            does = self.does(r)
            if r["stops"] < float("inf"):
                return "Stopping"
            if "fault" in does:
                return {"Failed": {"reason": does["fault"], "detail": does.get("detail")}}
            silent = [{"port": port, "answers": how} for port, how in does.get("silent", {}).items()]
            ready = {"NotReady": {"ports": silent}} if r["ready"] is None else {"Ready": {"for_ms": ms(r["ready"])}}
            return {"Running": {"readiness": ready, "memory": {"used": 1, "peak": 1, "killed": does.get("killed", 0)}}}

        state = lambda r, for_ms, phase: {"id": r["id"], "instance": r["instance"], "generation": r["generation"], "image": None, "runtime": None, "for_ms": for_ms, "phase": phase}
        executions = [state(r, ms(r["since"]), phase(r)) for r in self.runs.values()] + [state(e, 1, "Ended") for e in self.ended.values()] + [state(e, 1, e["phase"]) for e in self.lacks.values()]
        self.seq += 1
        volumes = [{"volume": i, "phase": p} for i, p in self.phases().items()]
        facts, self.facts = self.facts, None
        if self.room and self.told_room != (room := self.room(self.disk)):
            self.told_room, facts = room, self.says(self.delivers, dict(zip(("used", "free"), room)))
        backups = [{"run": i, "phase": ended or "Running"} for i, ended in self.copied.items()]
        report = {"Report": {"session": self.session, "seq": self.seq, "applied": self.version, "executions": executions, "volumes": volumes, "gateways": [], "signed_out": [], "backups": backups, "facts": facts}}
        ends = [{"Ends": self.ends[:100]}] if self.ends else []
        # A session begins with a report. After that an end may be told before the report that has it.
        for message in [report, *ends] if self.seq == 1 else [*ends, report]:
            self.send(message)

    def says(self, delivers, group=None, disk=0):
        """The node's facts."""
        return {"arch": "Amd64", "kernel": "none", "bundle": 0, "runtime": {"id": "0" * 64, "version": "none"}, "classes": ["Sandbox"], "delivers": delivers, "cpus": 4, "memory": {"offered": self.memory * GIB, "kept": GIB}, "group": group, "disk": {"used": disk, "free": 100 * GIB}}

    def send(self, message):
        self.process.stdin.write(json.dumps(message, separators=(",", ":")) + "\n")
        self.process.stdin.flush()

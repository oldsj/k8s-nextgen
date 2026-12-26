"""See ../budget.sh."""
import base64, glob, json, os, statistics, subprocess, sys, threading, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPTS = os.path.dirname(HERE)
sys.path[:0] = [HERE, HERE + "/agent"]
import fakes  # noqa: E402
from fakes import BIN, SERVER, Ngd, Wrong, changeset, check, path  # noqa: E402
from node import SLICE, W, Node, busybox_image, machine, read  # noqa: E402

SETTLE, SAMPLE, EVERY = 180, 600, 5
APPLIES, CLIENTS, LISTS, LISTED, SECRETS = 5000, 8, 20, 1000, 300
STARTS = 10
PLAIN = os.path.dirname(BIN) + "/plain"
LOOK = 600  # how often the values of secrets are looked at
OVER, NEAR, FAILED = [], [], []
MIB, CPU, MS, S = "MiB", "% of a CPU", "ms", "s"
# PLAN.md, section 5. Those of a1 and a2 are this disk's.
BUDGETS = {
    "m1": (24, MIB), "m2": (32, MIB), "m3.load": (40, MIB), "m3.lists": (48, MIB), "m3.growth": (8, MIB), "m3.secrets": (48, MIB),
    "m4.1": (14, MIB), "m4.24": (28, MIB), "m5.idle": (10, MIB), "m5.each": (32, "KiB"), "m5.closed": (60, MIB), "m6": (2, MIB), "m7": (16, MIB),
    "c1.0": (0.3, CPU), "c1.24": (0.6, CPU), "c2": (2, CPU),
    "s1.empty": (150, MS), "s1.kill": (500, MS), "s2": (900, MS), "s3": (20, MS), "s4": (200, MS),
    "b1.ngd": (18, MIB), "b1.ng-agent": (7, MIB), "b1.ng-super": (1, MIB), "b1.ng-edge": (8, MIB), "b1.ng-fetch": (10, MIB), "b1.nextgen": (16, MIB), "b1.all": (60, MIB),
    "b3": (114, MIB), "i1": (25, S), "n1.place": (3, S), "n1.change": (20, MS), "n1.start": (2, S),
}
AT_LEAST = {"a2"}


def row(name, value):
    budget, unit = BUDGETS[name]
    missed, near = (value < budget, value < budget * 1.1) if name in AT_LEAST else (value > budget, value > budget * 0.9)
    (OVER if missed else NEAR if near else []).append(name)
    print(f"{name}\t{value:.2f}\t{budget:g}\t{unit}\t{machine()}\t{os.environ['COMMIT']}", flush=True)


def note(words):
    print(f"# {words}", flush=True)


def kib(pid, key):
    return int(next(l.split()[1] for l in read(f"/proc/{pid}/status").splitlines() if l.startswith(key + ":")))


def resident(pid):
    return kib(pid, "VmRSS") / 1024


def parts(pid):
    return ", ".join(f"{word} {kib(pid, key) / 1024:.1f}" for word, key in (("its own", "RssAnon"), ("mapped files", "RssFile"), ("most so far", "VmHWM")))


def ticks(pid):
    """The CPU a process took, in clock ticks: its own and that of the tools it has run, in user and in
    kernel mode."""
    f = read(f"/proc/{pid}/stat").rsplit(")", 1)[1].split()
    return sum(map(int, f[11:15]))


def rest(state, **pids):
    """Each process's memory and its share of a CPU, once `state` has stood for a while."""
    time.sleep(SETTLE)
    began, before = time.monotonic(), {name: ticks(pid) for name, pid in pids.items()}
    seen = {name: [] for name in pids}
    while time.monotonic() < began + SAMPLE:
        for name, pid in pids.items():
            seen[name].append(resident(pid))
        time.sleep(EVERY)
    took = (time.monotonic() - began) * os.sysconf("SC_CLK_TCK")
    out = {name: (statistics.median(seen[name]), 100 * (ticks(pid) - before[name]) / took) for name, pid in pids.items()}
    for name, pid in pids.items():
        note(f"{state}: {name} {out[name][0]:.1f} MiB ({parts(pid)}), {out[name][1]:.2f}% of a CPU")
    return out


def emptied():
    """The next ngd starts with a store of its own."""
    for name in os.listdir(fakes.WORK):
        subprocess.run(["rm", "-rf", path(name)], check=True)


# ---- An ngd with no node. ----


def together(ngd, requests):
    """Sends files of requests, each file by a client of its own and each request on a connection of
    its own."""
    wrong = []

    def client(name):
        with open(name) as f, subprocess.Popen([f"{BIN}/ng-fakenode", "calls", SERVER, ngd.pin], stdin=f, stdout=subprocess.PIPE, text=True) as ask:
            answers = [json.loads(line)[0] for line in ask.stdout]
        if answers != [200] * read(name).count("\n"):
            wrong.append((name, answers[-3:]))
    clients = [threading.Thread(target=client, args=(name,)) for name in requests]
    for c in clients:
        c.start()
    for c in clients:
        c.join()
    check("a client of the load", not wrong, wrong)


def load(tenant, count, each=1):
    """A file of requests that apply `count` workloads in a tenant, as scripts/harness makes them, by
    a person of its own: one has a share of the turns."""
    name = path(f"load-{tenant}")
    made = subprocess.run([f"{BIN}/ngd", "token", "add", path("tokens"), tenant, "admin", f"root/{tenant}", "never"], capture_output=True, text=True, check=True)
    token = made.stdout.split()[-1]
    put = lambda n: {"op": "put", "kind": "workload", "name": f"w{n}", "fields": {"image": "docker.io/library/busybox:1.37"}}
    with open(name, "w") as f:
        for n in range(0, count, each):
            body = changeset([put(m) for m in range(n, n + each)], f"root/{tenant}")
            f.write(json.dumps([token, "POST", "/v1/apply", json.dumps(body)]) + "\n")
    return name


def calm(ngd):
    """Waits until the controllers write no more, and a little longer."""
    last = None
    while last != (last := ngd.last()):
        time.sleep(3)
    time.sleep(10)


def lists(secrets):
    """Row m3: what ngd holds after a load and after long answers."""
    ngd = Ngd("--audit-every", "3600")
    began, pid = time.monotonic(), ngd.process.pid
    for n in range(secrets):
        value = base64.b64encode(os.urandom(64)).decode()
        ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": f"s{n}", "request_id": str(uuid.uuid4()), "set": {"password": value, "user": value}})
    tenants = [f"load-{k}" for k in range(CLIENTS)]
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t, "fields": {}} for t in [*tenants, "read"]])
    at = time.monotonic()
    together(ngd, [load(t, APPLIES // CLIENTS) for t in tenants])
    took = time.monotonic() - at
    calm(ngd)
    beside = f", beside {secrets} secrets" if secrets else ""
    note(f"m3: {APPLIES} applies in {took:.0f} s{beside}: {parts(pid)}")
    if not secrets:
        row("m3.load", resident(pid))
    together(ngd, [load("read", LISTED, 50)])
    calm(ngd)
    made = resident(pid)
    long = 0
    for _ in range(LISTS):
        got = ngd.asked("GET", "/v1/objects?tenant=root/read&kind=workload").stdout
        check("a list", len(json.loads(got)) == LISTED, got[:200])
        long = len(got)
    time.sleep(10)
    note(f"m3: {made:.1f} MiB with the {LISTED} workloads made, and after {LISTS} lists of them, of {long / (1 << 20):.1f} MiB each{beside}: {parts(pid)}")
    if not secrets:
        row("m3.lists", resident(pid))
        row("m3.growth", resident(pid) - made)
    else:
        before = resident(pid)
        # The look comes this long after the one at the start.
        time.sleep(max(0, began + LOOK + 30 - time.monotonic()))
        note(f"m3: the look at the values of {secrets} secrets, {LOOK} s after the start: {before:.1f} MiB before it, {resident(pid):.1f} after ({parts(pid)})")
        row("m3.secrets", resident(pid))
    ngd.process.terminate()
    ngd.process.wait()
    emptied()


# ---- An ngd and its node. ----


class Real(Node):
    """The node on this machine, under an ngd in place of the stand-in."""

    def open(self):
        self.ngd = Ngd("--audit-every", "3600")
        # `clean` ends it with the agent.
        self.standin = self.ngd.process
        os.rename(self.ngd.join("one"), W + "/join")

    def joined(self):
        return "ng-agent: session" in read(W + "/agent.log")


def whole():
    node = Real(BIN, BIN + "/runsc")
    ngd, pids = node.ngd, {"ngd": node.ngd.process.pid, "ng-agent": node.agent.pid}
    image = f"example.test/image@sha256:{busybox_image(node)}"
    # A small machine is given more than it has: none of these uses what it declares.
    ngd.apply({"op": "put", "kind": "node", "name": "one", "fields": {"actor": ngd.rows("node")["one"]["actor"], "memory_overcommit": "2.0"}})

    def run(name, *command, **fields):
        return {"op": "put", "kind": "workload", "name": name, "fields": {"image": image, "command": command, "memory": "32Mi", **fields}}

    def runs(count, *changes):
        made = ngd.apply(*changes)["changeset"]
        said = lambda: ngd.call("GET", f"/v1/outcomes?changeset={made}&wait_ms=20000")["outcomes"]
        try:
            fakes.soon("all of it runs", lambda: all(o["state"] == "converged" for o in said()), 180)
        except Wrong:
            for o in [o for o in said() if o["state"] != "converged"][:3]:
                note(f"not yet: {json.dumps(o)[:600]}")
            raise
        there = [g for g in glob.glob(SLICE + "/i-*/") if read(g + "cgroup.procs")]
        check(f"{count} instances are on the machine", len(there) == count, there)

    found = rest("one node, nothing on it", **pids)
    row("m1", found["ngd"][0])
    row("c1.0", found["ngd"][1])

    httpd = ["/bin/busybox", "httpd", "-f", "-p", "[::]:8080", "-h", "/www"]
    runs(1, run("data", *httpd, ports=[{"port": 8080}]))
    found = rest("1 instance", **pids)
    row("m4.1", found["ng-agent"][0])

    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "word", "request_id": str(uuid.uuid4()), "set": {"word": base64.b64encode(b"a word").decode()}})
    runs(2, run("page", *httpd, ports=[{"port": 8080}], calls=["data"], secrets=[{"secret": "word", "field": "word", "path": "/run/secrets/word"}]))
    found = rest("a page, what it calls and its secret", **pids)
    row("m2", found["ngd"][0])

    # As many as a machine of 2 GiB has room for, with what is set beside the memory of each.
    runs(24, *[run(f"idle-{n}", "/bin/busybox", "sleep", "1000000") for n in range(22)])
    found = rest("24 instances", **pids)
    row("m4.24", found["ng-agent"][0])
    row("c1.24", found["ngd"][1])
    row("c2", found["ng-agent"][1])

    # Room for those that are timed.
    ngd.apply(*[{"op": "delete", "kind": "workload", "name": f"idle-{n}"} for n in range(STARTS)])
    fakes.soon("they are gone", lambda: len([g for g in glob.glob(SLICE + "/i-*/") if read(g + "cgroup.procs")]) == 24 - STARTS, 60)
    took = []
    for n in range(STARTS):
        ngd.apply(run(f"new-{n}", *httpd, ports=[{"port": 8080}]))
        since = time.monotonic()
        doing = lambda: [i.get("doing") for i in ngd.call("GET", f"/v1/explain?tenant=root&kind=workload&name=new-{n}")["instances"]]
        while doing() != ["ready"]:
            check("it is ready", time.monotonic() < since + 30, doing())
        took.append((time.monotonic() - since) * 1000)
    note(f"s2: from the answer to an apply until it is told ready: {', '.join(f'{t:.0f}' for t in took)} ms")
    row("s2", statistics.median(took))
    node.clean()
    emptied()


# ---- The rows that other scripts take. ----


def told(*command, user=None, **env):
    """Runs a script and judges its lines `row ID VALUE`. Its other lines are shown if it fails."""
    done = subprocess.run([str(c) for c in command], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=os.environ | env, user=user, group=user, extra_groups=None if user is None else [])
    lines = done.stdout.splitlines()
    rows = [line.split("\t") for line in lines if line.startswith("row\t")]
    if done.returncode or not rows:
        print("\n".join(f"# {line}" for line in lines[-60:]))
        FAILED.append(" ".join(os.path.basename(str(c)) for c in command[:2]))
    for _, name, value in rows:
        row(name, float(value))
    return lines


def sizes():
    of = lambda *names: sum(os.path.getsize(f"{BIN}/{n}") for n in names) / (1 << 20)
    ours = ["ngd", "ng-agent", "ng-super", "ng-edge", "ng-fetch", "nextgen"]
    for program in ours:
        row(f"b1.{program}", of(program))
    row("b1.all", of(*ours))
    row("b3", of("runsc", "mkfs.erofs", "restic", *(f"gvisor-bin/{n}" for n in os.listdir(BIN + "/gvisor-bin"))))


def load_alone():
    lists(0)
    lists(SECRETS)


def sandbox():
    for line in told(SCRIPTS + "/node/figures.sh", BIN, RUNSC=BIN + "/runsc"):
        if line.startswith(("s2 ", "s4 ", "m7 ", "m6 ")):
            note(line)


def store():
    """The disk's own synced writes first: 4 KiB at the end of a file, as the store's log is written."""
    took = []
    with open(path("synced"), "wb", buffering=0) as f:
        for _ in range(500):
            at = time.monotonic()
            f.write(b"x" * 4096)
            os.fdatasync(f.fileno())
            took.append((time.monotonic() - at) * 1000)
    emptied()
    sync = statistics.median(took)
    note(f"this disk: a synced write of 4 KiB takes {sync:.2f} ms, and {1000 * len(took) / sum(took):.0f} are done a second")
    BUDGETS["a1"] = (round(sync + 3, 2), MS)
    BUDGETS["a2"] = (round(600 * len(took) / sum(took)), "a second")
    for line in told(PLAIN + "/measure.sh", "--programs", PLAIN, user=fakes.USER):
        if line.startswith("measure: rust."):
            note(line)


PARTS = {
    "sizes": sizes,
    "sandbox": sandbox,
    "store": store,
    "place": lambda: told(sys.executable, HERE + "/placing.py", BIN),
    "names": lambda: told(SCRIPTS + "/node/names.sh", BIN, PARTS="own", RUNSC=BIN + "/runsc"),
    "install": lambda: told(SCRIPTS + "/node/install.sh", BIN, sys.argv[2], "timed"),
    "edge": lambda: told(SCRIPTS + "/edge.sh", EDGE=BIN + "/ng-edge", JUDGE=PLAIN + "/judge"),
    "node": whole,
    "load": load_alone,
}


def budgets():
    parts = sys.argv[3:] or list(PARTS)
    if wrong := [p for p in parts if p not in PARTS]:
        raise Wrong(f"no such part: {' '.join(wrong)}")
    has = lambda key: int(next(l.split()[1] for l in read("/proc/meminfo").splitlines() if l.startswith(key + ":"))) // 1024
    note(f"this machine has {has('MemTotal')} MiB, of which {has('Hugetlb')} are set aside and of no use to a program")
    for part in parts:
        try:
            PARTS[part]()
        except (Wrong, SystemExit) as e:
            note(f"{part}: {e}")
            FAILED.append(part)
            for left in fakes.RUNNING:
                left.kill()
                left.wait()
            emptied()
    note(f"over the budget: {', '.join(OVER) or 'none'}; within a tenth of it: {', '.join(NEAR) or 'none'}")
    check("a part failed", not FAILED, ", ".join(FAILED))
    check("over its budget", not OVER, ", ".join(OVER))


fakes.main("BUDGET", budgets)

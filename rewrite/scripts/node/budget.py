"""See ../budget.sh."""
import base64, glob, json, os, statistics, subprocess, sys, threading, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/agent"]
if len(sys.argv) not in (2, 3) or sys.argv[2:] not in ([], ["m3"]):
    sys.exit("usage: budget.sh BIN [m3]")
import fakes  # noqa: E402
from fakes import BIN, SERVER, Ngd, Wrong, changeset, check, path  # noqa: E402
from node import SLICE, W, Node, busybox_image, machine, read  # noqa: E402

SETTLE, SAMPLE, EVERY = 180, 600, 5
APPLIES, CLIENTS, LISTS, LISTED, SECRETS = 5000, 8, 20, 1000, 300
LOOK = 600  # how often the values of secrets are looked at
OVER = []


def row(name, value, budget, unit):
    if value > budget:
        OVER.append(name)
    print(f"{name}\t{value:.2f}\t{budget}\t{unit}\t{machine()}\t{os.environ['COMMIT']}", flush=True)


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
    """The row m3: what ngd holds after a load and after long answers."""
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
        row("m3.load", resident(pid), 40, "MiB")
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
        row("m3.lists", resident(pid), 48, "MiB")
        row("m3.growth", resident(pid) - made, 8, "MiB")
    else:
        before = resident(pid)
        # The look comes this long after the one at the start.
        time.sleep(max(0, began + LOOK + 30 - time.monotonic()))
        note(f"m3: the look at the values of {secrets} secrets, {LOOK} s after the start: {before:.1f} MiB before it, {resident(pid):.1f} after ({parts(pid)})")
        row("m3.secrets", resident(pid), 48, "MiB")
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
    node = Real(BIN, os.environ.get("RUNSC"))
    ngd, pids = node.ngd, {"ngd": node.ngd.process.pid, "ng-agent": node.agent.pid}
    image = f"example.test/image@sha256:{busybox_image(node)}"
    # A small machine is given more than it has: none of these uses what it declares.
    ngd.apply({"op": "put", "kind": "node", "name": "one", "fields": {"actor": ngd.rows("node")["one"]["actor"], "memory_overcommit": "2.0"}})

    def run(name, *command, **fields):
        return {"op": "put", "kind": "workload", "name": name, "fields": {"image": image, "command": command, "memory": "32Mi", **fields}}

    def runs(count, *changes):
        made = ngd.apply(*changes)["changeset"]
        said = lambda: ngd.call("GET", f"/v1/outcomes?changeset={made}&wait_ms=20000")["outcomes"]
        fakes.soon("all of it runs", lambda: all(o["state"] == "converged" for o in said()), 180)
        there = [g for g in glob.glob(SLICE + "/i-*/") if read(g + "cgroup.procs")]
        check(f"{count} instances are on the machine", len(there) == count, there)

    found = rest("one node, nothing on it", **pids)
    row("m1", found["ngd"][0], 24, "MiB")
    row("c1.0", found["ngd"][1], 0.3, "% of a CPU")

    httpd = ["/bin/busybox", "httpd", "-f", "-p", "[::]:8080", "-h", "/www"]
    runs(1, run("data", *httpd, ports=[{"port": 8080}]))
    found = rest("1 instance", **pids)
    row("m4.1", found["ng-agent"][0], 14, "MiB")

    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "word", "request_id": str(uuid.uuid4()), "set": {"word": base64.b64encode(b"a word").decode()}})
    runs(2, run("page", *httpd, ports=[{"port": 8080}], calls=["data"], secrets=[{"secret": "word", "field": "word", "path": "/run/secrets/word"}]))
    found = rest("a page, what it calls and its secret", **pids)
    row("m2", found["ngd"][0], 32, "MiB")

    runs(26, *[run(f"idle-{n}", "/bin/busybox", "sleep", "1000000") for n in range(24)])
    found = rest("26 instances", **pids)
    row("m4.26", found["ng-agent"][0], 28, "MiB")
    row("c1.26", found["ngd"][1], 0.6, "% of a CPU")
    row("c2", found["ng-agent"][1], 2, "% of a CPU")
    node.clean()
    emptied()


def budgets():
    has = lambda key: int(next(l.split()[1] for l in read("/proc/meminfo").splitlines() if l.startswith(key + ":"))) // 1024
    note(f"this machine has {has('MemTotal')} MiB, of which {has('Hugetlb')} are set aside and of no use to a program")
    try:
        if sys.argv[2:] != ["m3"]:
            whole()
        lists(0)
        lists(SECRETS)
    except SystemExit as e:
        raise Wrong(e)
    check("over its budget", not OVER, ", ".join(OVER))


fakes.main("BUDGET", budgets)

"""A machine that is raised to a newer bundle, from outside. `raise.sh` says what of."""
import hashlib, http.client, json, os, shutil, signal, socket, subprocess, sys, threading, time, urllib.parse, urllib.request, uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# It runs as root, and leaves nothing beside the scripts either.
sys.dont_write_bytecode = True
from backups import PASSWORD, USER, Target
from node import SLICE, Checks, read, run
from volumes import F, Db, Load, image

# A folder that a unit sees too, which has a /var/tmp of its own.
W = "/opt/nextgen-raise-test"
ETC, STATE, LIB = "/etc/nextgen", "/var/lib/nextgen", "/usr/local/lib/nextgen"
SERVER, AGENT, DRAIN = (f"nextgen-{n}.service" for n in ("server", "agent", "drain"))
UNITS = "/etc/systemd/system/"
CLUSTER, COMMAND, OPEN = "home", "/usr/local/bin/nextgen", STATE + "/raise.json"
# There as long as an agent holds a volume still for a backup.
FREEZE = "/run/nextgen/backup/freeze"
# Where a build with the feature `test-key` reads whom to trust. The key is made as this runs.
TRUSTED = "/etc/nextgen-test-key.pem"
HELPERS = ["gvisor-bin/gvisor-proc-umounter", "gvisor-bin/gvisor-sentry-prewarmer", "gvisor-bin/gvisor_sentry"]
RUNTIME = [*HELPERS, "ng-super", "runsc"]
LISTEN = "use IO::Socket::IP; my $s = IO::Socket::IP->new(LocalHost => '::', LocalPort => 8080, Listen => 64, ReuseAddr => 1) or die; "
PAGE = LISTEN + r'$SIG{INT} = sub { exit 0 }; while (1) { my $c = $s->accept or next; sysread $c, my $x, 4096; print $c "HTTP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nIt works.\n"; close $c }'
# It is done once somebody has sent it a word. A look at its port is none.
JOB = LISTEN + "while (1) { my $c = $s->accept or next; exit 0 if sysread $c, my $x, 1 }"
# The steps, as the raise's file names them.
THERE = ("look", "stopped", "copied", "judged", "started")
BACK, FORWARD = ("back", "returned"), ("opened", "node", "renewed")


def content(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def tree(folder):
    """All that is in it: names, owners, modes and what each file holds."""
    found = {}
    for at, folders, files in os.walk(folder):
        for name in folders + files:
            path = os.path.join(at, name)
            s = os.lstat(path)
            found[os.path.relpath(path, folder)] = (oct(s.st_mode), s.st_uid, s.st_gid, content(path) if name in files else None)
    return found


def running():
    """What runs of any runtime: each process, with the program that it is."""
    found = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            exe = os.readlink(f"/proc/{pid}/exe")
        except OSError:
            continue
        if exe.startswith(LIB + "/r/"):
            found[int(pid)] = exe.removeprefix(LIB + "/r/")
    return found


def answers(address):
    c = http.client.HTTPConnection(address, 8080, timeout=2)
    try:
        c.request("GET", "/")
        return c.getresponse().read() == b"It works.\n"
    except http.client.HTTPException:
        return False
    finally:
        c.close()


class Prober(threading.Thread):
    """Asks a page ten times a second, and keeps the longest time between two answers."""

    def __init__(self, address):
        super().__init__(daemon=True)
        self.address, self.over, self.longest = address, False, 0
        self.start()

    def run(self):
        last = time.monotonic()
        while not self.over:
            at = time.monotonic()
            try:
                if answers(self.address):
                    now = time.monotonic()
                    self.longest, last = max(self.longest, now - last), now
            except OSError:
                pass
            time.sleep(max(0, at + 0.1 - time.monotonic()))


class Bundles:
    """Bundles made of the one that was built, each with a number one higher than the last."""

    def __init__(self, base, programs, older):
        self.programs, self.n = programs, 0
        for name in ("base", "older"):
            os.mkdir(f"{W}/{name}")
        run("tar", "-C", W + "/base", "--strip-components=1", "--no-same-owner", "-xzf", base, check=True)
        run("tar", "-C", W + "/older", "--no-same-owner", "-xjf", older, "runsc", *HELPERS, check=True)
        self.older = {n: f"{W}/older/{n}" for n in ("runsc", *HELPERS)}
        self.sums = dict(reversed(l.split("  ", 1)) for l in read(W + "/base/SHA256SUMS").splitlines())
        for key in ("key", "other"):
            run("openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-384", "-out", f"{W}/{key}", check=True)
        run("openssl", "pkey", "-in", W + "/key", "-pubout", "-out", TRUSTED, check=True)
        os.chmod(TRUSTED, 0o644)

    def make(self, release, files=None, key="key", number=None, claims=None):
        """`files`: others in the place of its own, by a path or as bytes."""
        if number is None:
            self.n += 1
            number = self.n
        folder = f"{W}/{number}-{uuid.uuid4().hex[:6]}"
        # What it does not change is the same file.
        run("cp", "-al", W + "/base", folder, check=True)
        sums = dict(self.sums)

        def put(name, data, mode=0o755):
            os.remove(f"{folder}/{name}")
            with open(f"{folder}/{name}", "wb") as f:
                f.write(data)
            os.chmod(f"{folder}/{name}", mode)
            sums[name] = hashlib.sha256(data).hexdigest()
        new = {"nextgen": self.programs + "/nextgen"} | {n: f"{self.programs}/2/{n}" for n in ("ngd", "ng-agent") if release == 2} | (files or {})
        for name, data in new.items():
            if not isinstance(data, bytes):
                with open(data, "rb") as f:
                    data = f.read()
            put(name, data)
        says = json.loads(read(W + "/base/BUNDLE")) | {"bundle": number, "release": claims or release}
        says["runtime"] = hashlib.sha256("".join(f"{sums[n]}  {n}\n" for n in RUNTIME).encode()).hexdigest()
        put("BUNDLE", json.dumps(says).encode(), 0o644)
        os.remove(folder + "/SHA256SUMS")
        with open(folder + "/SHA256SUMS", "w") as f:
            f.writelines(f"{sums[n]}  {n}\n" for n in sorted(sums))
        if key:
            run("openssl", "dgst", "-sha384", "-sign", f"{W}/{key}", "-out", folder + "/SHA256SUMS.sig", folder + "/SHA256SUMS", check=True)
        return folder

    def number(self, folder):
        return int(os.path.basename(folder).split("-")[0])

    def broken(self):
        """A control plane that writes what its release brings into the store, and then ends, each time. It
        still judges a store and says its release as the real one does."""
        real = W + "/real"
        if not os.path.exists(real):
            os.mkdir(real)
            shutil.copy(self.programs + "/2/ngd", real)
        text = f"""#!/bin/bash
case $1 in judge | release | token) exec {real}/ngd "$@" ;; esac
cp {real}/ngd "$(dirname "$(realpath "$0")")/BUNDLE" /tmp/
# Not where a raise would see it before it ends.
/tmp/ngd "${{@/#[0-9]*.*:*/127.0.0.1:27899}}" >/tmp/said 2>&1 &
for n in $(seq 200); do grep -q "door closed" /tmp/said && break; kill -0 $! || break; sleep 0.1; done
kill -9 $!
echo "a control plane of a test that ends: $(tail -1 /tmp/said)" >&2
exit 1
"""
        return self.make(2, {"ngd": text.encode()})


class Case:
    def __init__(self, programs, base, older):
        self.ok, self.programs, self.written = Checks("RAISE"), programs, []
        self.images = os.environ.get("IMAGES")
        if os.geteuid() != 0 or run("systemd-detect-virt", "--vm").returncode != 0:
            sys.exit("it needs root, and a virtual machine that nobody uses")
        if there := [p for p in (W, F, ETC, STATE, LIB, SLICE, TRUSTED) if os.path.exists(p)]:
            sys.exit(f"this machine has a node, or what is left of one: {there}")
        os.mkdir(W, 0o755)
        self.env = {n: v for n, v in os.environ.items() if not n.startswith(("XDG_", "NEXTGEN_"))} | {"HOME": W}
        self.make = Bundles(base, programs, older)

    def nextgen(self, *words, by=COMMAND):
        return run(by, *words, env=self.env)

    def done(self, what, *words, by=COMMAND):
        out = self.nextgen(*words, by=by)
        if not self.ok.is_so(what, out.returncode == 0, out.stdout + out.stderr):
            self.ok.end()
        return out.stdout

    def call(self, method, path, body=None):
        c = json.loads(read(ETC + "/credential"))
        out = run(self.programs + "/ng-fakenode", "call", c["server"], c["authority"][0], c["token"], method, path, input=json.dumps(body) if body else "")
        if out.returncode != 0:
            raise OSError(f"{path}: {out.stdout}{out.stderr}")
        return json.loads(out.stdout)

    def objects(self, kind):
        rows = self.call("GET", "/v1/objects?" + urllib.parse.urlencode({"tenant": "root", "kind": kind}))
        return {r["name"]: {f["name"]: f.get("value") for f in r["fields"]} for r in rows}

    def put(self, kind, name, **fields):
        self.call("POST", "/v1/apply", {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": [{"op": "put", "kind": kind, "name": name, "fields": fields}]}})

    def until(self, what, holds, seconds):
        until = time.monotonic() + seconds
        while True:
            try:
                if got := holds():
                    return got
            except (OSError, StopIteration, KeyError):
                pass
            if time.monotonic() > until:
                print("".join(run("journalctl", "-u", u, "-n", "20", "--no-pager").stdout for u in (SERVER, AGENT)), file=sys.stderr)
                self.ok.is_so(what, False)
                self.ok.end()
            time.sleep(0.1)

    # ---- A raise, and what cuts it off. ----

    def step(self):
        try:
            return json.loads(read(OPEN) or "{}").get("step")
        except ValueError:
            return None

    def raised(self, *words, at=()):
        """`nextgen raise`, which stands still as soon as its file names one of these steps. `at` has each
        with what is done then; if that is nothing, the raise is killed there."""
        p = subprocess.Popen([COMMAND, "raise", *words], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True, env=self.env)
        met = []

        def watch():
            for step, then in at:
                while self.step() != step:
                    if p.poll() is not None:
                        return
                os.killpg(p.pid, signal.SIGSTOP)
                met.append(step)
                try:
                    if then:
                        then()
                finally:
                    os.killpg(p.pid, signal.SIGCONT if then else signal.SIGKILL)
        watcher = threading.Thread(target=watch)
        watcher.start()
        out = p.communicate()[0]
        watcher.join()
        if met != [step for step, _ in at]:
            self.ok.is_so(f"it came to {[step for step, _ in at]}", False, (met, out))
        return p.returncode, out

    def cut(self, new, at):
        """A raise that is killed there, and then a start of the machine, as far as the units see one.
        Whether a write was taken after it."""
        self.raised(new, at=[(at, None)])
        for what in ("stop", "reset-failed", "start"):
            run("systemctl", what, SERVER, AGENT)
        return self.write()

    def write(self, seconds=3):
        """An object and a secret's version, if the control plane takes them by then. Whatever it said yes to
        has to be there from now on."""
        name, until = f"w{len(self.written)}-{uuid.uuid4().hex[:6]}", time.monotonic() + seconds
        while time.monotonic() < until:
            try:
                self.put("tenant", name)
            except OSError:
                time.sleep(0.2)
                continue
            with open(W + "/value", "w") as f:
                f.write(name)
            secret = self.nextgen("secret", "set", name, f"x=@{W}/value", "--tenant", "root")
            self.written.append((name, secret.returncode == 0))
            if secret.returncode != 0:
                self.ok.is_so("the secret beside it is taken too", False, secret.stdout + secret.stderr)
            return True
        return False

    def all_there(self):
        tenants, secrets = self.objects("tenant"), self.objects("secret")
        lost = [name for name, secret in self.written if name not in tenants or secret and name not in secrets]
        self.ok.equal(f"  all {len(self.written)} writes that were acknowledged are there", lost, [])

    def is_on(self, what, folder):
        """This bundle runs, no other is here, and no raise is open."""
        number = str(self.make.number(folder))
        links = [os.path.basename(os.path.realpath(f"{LIB}/{n}")) for n in ("server", "node")]
        left = [p for p in (OPEN, STATE + "/before", STATE + "/judged") if os.path.exists(p)]
        self.ok.equal(what, (links, sorted(os.listdir(LIB + "/b")), left), ([number] * 2, [number], []))

    # ---- What runs here. ----

    def instance(self, workload):
        return next(r for n, r in self.objects("instance").items() if n.startswith(workload + "/"))

    def generations(self):
        return {n.split("/")[0]: int(r["generation"]) for n, r in self.objects("instance").items()}

    def ready(self, *workloads):
        """These answer, each at its address."""
        for w in workloads:
            address = self.instance(w)["address"]
            if w == "db":
                Db(address).close()
            elif not answers(address):
                return False
        return True

    def declared(self):
        return {kind: self.objects(kind) for kind in ("tenant", "workload", "volume", "domain", "gateway", "secret")}

    def rows(self):
        db = Db(self.instance("db")["address"])
        there = {int(r) for r in db.ask("select n from kept")}
        db.close()
        acked = set(self.load.acked)
        # One that was acknowledged after the look above is not in it.
        acked = {n for n in acked if n <= max(there, default=0)} if not self.load.over else acked
        self.ok.is_so(f"  all {len(acked)} rows that the database acknowledged are there", acked and not acked - there, sorted(acked - there)[:5])

    def begin(self, apps=True):
        print("A cluster, with the gVisor before this one")
        self.at = self.make.make(1, self.make.older)
        self.done("an install", "install", "--cluster", CLUSTER, "--person", "ann", "--volumes", "file:3GiB", by=self.at + "/nextgen")
        self.ok.is_so("a write is taken", self.write(20))
        if not apps:
            return
        if self.images:
            os.makedirs(self.images, 0o700, exist_ok=True)
            run("systemctl", "stop", AGENT)
            shutil.rmtree(STATE + "/node/images")
            os.symlink(self.images, STATE + "/node/images")
            run("systemctl", "start", AGENT)
        self.image = image()
        self.put("volume", "pg", size="1Gi", **{"class": "pinned"})
        self.put("workload", "db", image=self.image, env={"POSTGRES_HOST_AUTH_METHOD": "trust"}, ports=[{"port": 5432}], memory="512Mi", root_size="1Gi", mounts=[{"volume": "pg", "path": "/var/lib/postgresql"}], stop_grace="30s")
        for page in ("page", "other"):
            self.put("workload", page, image=self.image, command=["perl", "-e", PAGE], ports=[{"port": 8080}], memory="64Mi", stop_grace="2s")
        self.until("the database and the pages do not answer", lambda: self.ready("db", "page", "other"), 300)
        db = Db(self.instance("db")["address"])
        db.ask("create table kept (n int primary key, x text)")
        db.close()
        self.load, self.prober = Load(self.instance("db")["address"]), Prober(self.instance("page")["address"])
        with open(UNITS + AGENT, "a") as f:
            f.write("# A person's line.\n")
        run("systemctl", "daemon-reload", check=True)
        self.changed = content(UNITS + AGENT)

    # ---- The parts. ----

    def refused(self):
        print("1. Refused, with nothing changed")
        # By names, times and sizes.
        here = lambda: (run("find", LIB, ETC, UNITS, "-printf", "%p %T@ %s %l\n").stdout, run("systemctl", "show", "-p", "MainPID", SERVER, AGENT).stdout, os.path.exists(OPEN))
        before = here()
        flawed = self.make.make(2, number=99)
        with open(flawed + "/ngd", "r+b") as f:
            f.seek(-1, 2)
            byte = f.read(1)[0]
            f.seek(-1, 2)
            f.write(bytes([byte ^ 1]))
        for what, folder, says in (
            ("a changed byte", flawed, "ngd in the bundle"),
            ("a signature of another key", self.make.make(2, number=99, key="other"), "whose the bundle is cannot be told"),
            ("no signature", self.make.make(2, number=99, key=None), "whose the bundle is cannot be told"),
            ("a number that is not higher", self.make.make(2, number=1), "is not newer"),
            ("a bundle two releases ahead", self.make.make(2, number=99, claims=3), "is of release 3"),
        ):
            code, out = self.raised(folder)
            self.ok.is_so(what, code == 2 and says in out, out)
        now = here()
        self.ok.is_so("nothing here is another file or another process", now[1:] == before[1:] and set(now[0].splitlines()) ^ set(before[0].splitlines()) <= self.touched(before[0], now[0]), set(now[0].splitlines()) ^ set(before[0].splitlines()))

    def touched(self, before, now):
        """The folder of the bundles alone has another time: one was put there and taken away again."""
        return {l for l in before.splitlines() + now.splitlines() if l.split(" ")[0] in (LIB, LIB + "/b", LIB + "/r")}

    def comes_to_nothing(self):
        print("2. A new control plane that does not come up")
        was, bad, seen = (self.generations(), running()), self.make.broken(), []
        look = lambda: seen.append([tree(STATE + "/store"), tree(STATE + "/store.secrets")])
        code, out = self.raised(bad, at=[("copied", look), ("returned", look)])
        self.ok.is_so("it goes back by itself, and says why", code == 1 and "did not come up" in out and "a control plane of a test" in out, out)
        self.ok.is_so("and it names the unit that a person changed", UNITS + AGENT + " is not as" in out, out)
        self.ok.is_so("the store and the secrets are what the copy was made of, byte for byte", len(seen) == 2 and seen[0] == seen[1] and all(seen[0]), seen)
        self.is_on("the earlier bundle runs", self.at)
        self.ok.equal("no instance was started again", (self.generations(), running()), was)
        self.all_there()

    def killed_on_the_way_back(self):
        print("3. A raise that leads to nothing, killed at each of its steps")
        was = running()
        for at in THERE + BACK:
            bad = self.make.broken()
            took = self.cut(bad, at)
            # From `started` on nobody may take what the way back would undo.
            self.ok.equal(f"killed at {at}: a write is {'taken' if took else 'not taken'} after it", took, at not in ("started", "back"))
            code, out = self.raised(bad)
            self.ok.is_so("  the same command ends it", code == 1 and "serves again, with the store as it was" in out, out)
            self.is_on("  the earlier bundle runs", self.at)
            self.all_there()
        for at in ("judged", "started"):
            self.cut(self.make.make(2), at)
            self.done(f"killed at {at}: --back ends it", "raise", "--back")
            self.is_on("  the earlier bundle runs", self.at)
            self.all_there()
        self.ok.equal("no instance was started again in any of them", running(), was)

    def snapshot(self):
        """`ngd` makes one by itself every 10,000 changes. This is the store's own program, on the same store."""
        run("systemctl", "stop", SERVER, check=True)
        with open(W + "/ngstore.log", "w") as log:
            store = subprocess.Popen(["setpriv", "--reuid", "nextgen", "--regid", "nextgen", "--clear-groups", self.programs + "/ngstore", "run", "--dir", STATE + "/store", "--listen", "127.0.0.1:27801"], stdout=log, stderr=log, cwd="/")
        ask = lambda method, path: urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:27801" + path, method=method), timeout=10).read()
        self.until("the store does not open", lambda: ask("GET", "/status"), 20)
        ask("POST", "/snapshot")
        self.until("there is no snapshot", lambda: json.loads(ask("GET", "/status"))["snapshot"], 20)
        ask("POST", "/stop")
        store.wait(20)

    def day(self):
        print("4. As on a real day")
        self.snapshot()
        serves = lambda: self.call("GET", "/v1/status")
        run("systemctl", "start", SERVER)
        self.until("the control plane does not serve", serves, 30)
        self.ok.is_so("a write is taken", self.write(10))
        run("systemctl", "kill", "-s", "KILL", SERVER)
        self.until("a control plane that was killed does not come back", serves, 60)
        run("systemctl", "restart", SERVER)
        run("systemctl", "stop", SERVER)
        run("systemctl", "start", SERVER)
        self.until("one that was stopped as it started does not come back", serves, 60)
        self.put("workload", "job", image=self.image, command=["perl", "-e", JOB], lifecycle="job", ports=[{"port": 8080}], memory="64Mi")
        self.until("the job does not run", lambda: socket.create_connection((self.instance("job")["address"], 8080), 2).close() is None, 60)
        old, = os.listdir(LIB + "/r")
        before, was, started = self.declared(), self.generations(), time.monotonic()
        new = self.make.make(2)
        out = self.done("a raise to another release, with another gVisor", "raise", new)
        self.ok.is_so(f"  it took {time.monotonic() - started:.1f} s, and names what is started again", all(f"{w}/" in out for w in ("db", "page", "other")) and "job/" not in out, out)
        self.is_on("  the new bundle runs", new)
        self.at = new
        self.until("nothing is started again", lambda: self.generations() != was, 60)
        run("systemctl", "kill", "-s", "KILL", AGENT)
        want = {w: n + (w != "job") for w, n in was.items()}
        self.until(f"not all came back, of {was}", lambda: self.generations() == want and self.ready("db", "page", "other"), 120)
        time.sleep(1)
        self.ok.equal("each instance but the job was started once more, with an agent that was killed in the middle", self.generations(), want)
        self.ok.equal("  no object and no secret's version is another", self.declared(), before)
        self.all_there()
        self.rows()
        self.ok.is_so(f"  a page was away for {self.prober.longest:.1f} s at most, asked all the time", self.prober.longest < 30)
        new, = set(os.listdir(LIB + "/r")) - {old}
        by = {}
        for exe in running().values():
            runtime, program = exe.split("/", 1)
            by.setdefault(runtime, set()).add(program)
        self.ok.is_so("  what runs is of the new gVisor, and the job's of the old", set(by) == {old, new}, by)
        with socket.create_connection((self.instance("job")["address"], 8080), 5) as s:
            s.sendall(b".")
        self.until("the old gVisor stays after the job", lambda: os.listdir(LIB + "/r") == [new] and self.instance("job")["state"] == "done", 30)
        self.ok.is_so("  the job came to its end, and the old gVisor is gone", {e.split("/")[0] for e in running().values()} == {new})
        self.ok.equal("  no problem is open", self.call("GET", "/v1/problems?tenant=root")["problems"], [])
        self.ok.is_so("  the unit that a person changed is as it was", content(UNITS + AGENT) == self.changed)

    def killed_on_the_way(self):
        print("5. A raise killed at each of its steps, that goes on to its end")
        was = running()
        for at in THERE + FORWARD:
            new = self.make.make(2)
            took = self.cut(new, at)
            self.ok.equal(f"killed at {at}: a write is {'taken' if took else 'not taken'} after it", took, at != "started")
            if at == "opened":
                back = self.nextgen("raise", "--back")
                self.ok.is_so("  the door was open, and there is no way back", back.returncode == 2 and "no way back" in back.stderr, back.stdout + back.stderr)
            self.done("  the same command ends it", "raise", new)
            self.is_on("  the new bundle runs", new)
            self.at = new
            self.all_there()
        self.opened_alone(self.make.make(2), quick=True)
        self.ok.equal("the gVisor is the same one, and no instance was started again", running(), was)

    def opened_alone(self, new, quick):
        """A control plane that waits for a raise that was cut off, before the unit went over to it, and then
        opens its door by itself."""
        self.ok.is_so("killed at started: a write is not taken", not self.cut(new, "started"))
        since = time.monotonic()
        if quick:
            # What it writes once ten minutes are over.
            run("systemctl", "stop", SERVER)
            mark = STATE + "/store/raised"
            with open(mark, "w") as f:
                f.write(json.loads(read(OPEN))["id"])
            shutil.chown(mark, "nextgen", "nextgen")
            run("systemctl", "start", SERVER)
        self.until("it does not open its door", lambda: self.write(1), 30 if quick else 700)
        self.ok.is_so(f"  by itself it opens, after {time.monotonic() - since:.0f} s", quick or time.monotonic() - since > 500)
        back = self.nextgen("raise", "--back")
        self.ok.is_so("  from then on there is no way back", back.returncode == 2 and "no way back" in back.stderr, back.stdout + back.stderr)
        self.ok.is_so("  and it serves on", self.write(30))
        self.done("  the raise goes on to its end", "raise", "--go-on")
        self.is_on("  the new bundle runs", new)
        self.at = new
        self.all_there()

    def left_of_a_run(self):
        """What is frozen or suspended, and every snapshot, its mount, its timer and the programs of a run."""
        rows = [l.split() for l in run("dmsetup", "info", "-c", "--noheadings", "--separator", " ", "-o", "name,attr").stdout.splitlines()]
        devices = [r for r in rows if len(r) == 2 and ("ngsnap" in r[0] or r[0].endswith("-real") or "s" in r[1] or "I" in r[1])]
        units = run("systemctl", "list-units", "--all", "--plain", "--no-legend", "nextgen-thaw-*").stdout.splitlines()
        snapshots = [n for n in run("lvs", "--noheadings", "-o", "lv_name").stdout.split() if n.startswith("ngsnap-")]
        mounts = [l for l in read("/proc/self/mounts").splitlines() if "/run/nextgen/snapshots" in l]
        programs = read(SLICE + "/restic/cgroup.procs").split() + run("pgrep", "-f", "ng-agent (freeze|thaw)").stdout.split()
        return devices + units + snapshots + mounts + programs + [p for p in (FREEZE,) if os.path.exists(p)]

    def in_a_run(self):
        print("6. A raise in the middle of a run of backups")
        os.mkdir(F, 0o700)
        target = Target(self.programs)
        # An lvcreate that the agent finds before the system's own. Once it is told to, it hangs at a snapshot.
        tools, own = W + "/tools", UNITS + AGENT + ".d"
        for folder in (tools, own):
            os.mkdir(folder)
        with open(tools + "/lvcreate", "w") as f:
            f.write(f'#!/bin/sh\ncase "$*" in *--snapshot*) if [ -e {tools}/hold ]; then rm {tools}/hold; touch {tools}/held; sleep 60; fi ;; esac\nexec /usr/sbin/lvcreate "$@"\n')
        os.chmod(tools + "/lvcreate", 0o755)
        with open(own + "/path.conf", "w") as f:
            f.write(f"[Service]\nEnvironment=PATH={tools}:/usr/sbin:/usr/bin:/sbin:/bin\n")
        run("systemctl", "daemon-reload", check=True)
        run("systemctl", "restart", AGENT, check=True)
        for name, value in (("username", USER), ("password", PASSWORD)):
            with open(f"{W}/{name}", "w") as f:
                f.write(value)
        self.done("a login for the target", "secret", "set", "target-login", f"username=@{W}/username", f"password=@{W}/password", "--tenant", "root")
        self.put("backup_target", "default", address="https://%s:%d/" % target.ADDRESS, credential="target-login", ca=read(F + "/ca.pem"))
        newest = lambda: max(self.objects("backup_run").values(), key=lambda r: r["ordered_at"])
        self.until("no run is good", lambda: newest()["state"] == "good", 90)

        def asks():
            self.asks = subprocess.Popen([COMMAND, "backup", "now", "pg", "--tenant", "root"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=self.env)

        def sends():
            target.holds()
            asks()
            self.until("nothing is sent", target.sending.is_set, 60)

        def freezes():
            open(tools + "/hold", "w").close()
            asks()
            self.until("nothing is held still", lambda: os.path.exists(tools + "/held"), 60)
            os.killpg(next(json.loads(l)["Begins"]["pid"] for l in read(FREEZE).splitlines() if "Begins" in l), signal.SIGSTOP)
            threading.Thread(target=comes_back, args=[os.path.realpath(LIB + "/node")]).start()
            # The raise has systemd read its units again, and the time that the thaw has must not begin anew by it.
            time.sleep(2)

        def comes_back(earlier):
            """Then the new agent has let the volume go. This is as if it could not: what lets a volume go in the
            end is the earlier agent's program."""
            self.until("the volume is not let go", lambda: not os.path.exists(FREEZE), 60)
            with open(FREEZE, "w") as f:
                f.write("{}\n")
            self.until("the raise does not wait for that", lambda: self.step() == "renewed", 60)
            time.sleep(2)
            self.ok.is_so("  as long as that is not sure, the earlier agent's program is there", os.path.exists(earlier + "/ng-agent") and self.step() == "renewed")
            os.remove(FREEZE)

        for what, does, least in (("while restic sends", sends, 0), ("with a volume frozen, and what froze it stopped", freezes, 5)):
            new, self.load.longest = self.make.make(2), 0
            code, out = self.raised(new, at=[("node", does)])
            self.ok.is_so(what + ": the raise goes to its end", code == 0, out)
            self.is_on("  the new bundle runs", new)
            self.at = new
            said = self.asks.communicate(timeout=90)[0]
            last = newest()
            self.ok.equal(f"  the control plane has it as cut, and whoever asked is told: {said.splitlines()[-1:]}", (last["state"], [(m["name"], m["why"]) for m in last["members"]], self.asks.returncode != 0), ("failed", [("pg", "cut")], True))
            left, until = self.left_of_a_run(), time.monotonic() + 10
            while left and time.monotonic() < until:
                time.sleep(0.2)
                left = self.left_of_a_run()
            self.ok.equal("  what is left of it", left, [])
            if target.hold:
                target.lets_go()
            count = len(self.load.acked)
            self.until("the database does not go on", lambda: len(self.load.acked) > count + 20, 20)
            self.ok.is_so(f"  the database goes on, and waited for {self.load.longest:.1f} s at most", least < self.load.longest < 10)
        self.done("the next run is good", "backup", "now", "pg", "--tenant", "root")
        shutil.rmtree(own)
        run("systemctl", "daemon-reload", check=True)

    def starts_nothing(self):
        print("7. A gVisor that starts nothing")
        was, before = self.generations(), running()
        text = f"""#!/bin/sh
case " $* " in *" run "*) echo "a gVisor of a test that starts nothing" >&2; exit 1 ;; esac
exec {W}/base/runsc "$@"
"""
        self.at = self.make.make(2, {"runsc": text.encode()})
        self.done("the raise itself comes to its end", "raise", self.at)
        since = time.monotonic()
        self.until("the agent does not stop", lambda: "did not come back" in run("journalctl", "-u", AGENT, "-n", "200", "-o", "cat", "--no-pager").stdout, 200)
        now = self.generations()
        self.lost = [w for w in now if now[w] != was[w]]
        self.ok.is_so(f"after {time.monotonic() - since:.0f} s one did not come back, and none after it was touched: {self.lost}", len(self.lost) == 1 and set(running().items()) < set(before.items()), (was, now))
        self.rest = [w for w in ("db", "page", "other") if w not in self.lost]
        self.ok.is_so("the others answer", self.ready(*self.rest))
        self.ok.is_so("problems names the one", self.lost[0] in self.nextgen("problems", "--tenant", "root").stdout)
        said = self.nextgen("explain", "workload", self.rest[0], "--tenant", "root").stdout
        self.ok.is_so("explain says of another that its gVisor is not the node's", "another gVisor" in said, said)

    def mended(self):
        print("8. A control plane that ends at each start, and the raise that mends it")
        was = self.generations()
        path = f"{LIB}/b/{self.make.number(self.at)}/ngd"
        os.remove(path)
        with open(path, "w") as f:
            f.write("#!/bin/sh\nexit 1\n")
        os.chmod(path, 0o755)
        run("systemctl", "restart", SERVER)
        new = self.make.make(2)
        code, out = self.raised(new)
        self.ok.is_so("a raise is refused, and names --mend", code == 2 and "--mend" in out, out)
        self.done("with it, it goes to its end", "raise", new, "--mend")
        self.is_on("the new bundle runs", new)
        self.all_there()
        self.until("the instance that was lost does not come back", lambda: self.ready("db", "page", "other"), 330)
        now = self.generations()
        self.ok.equal("the one that was lost is back, and the others were never touched", {w: now[w] for w in self.rest}, {w: was[w] for w in self.rest})
        self.load.stop()
        self.prober.over = True
        self.rows()

    def removed(self):
        print("9. Remove, in a raise that is open")
        self.raised(self.make.make(2), at=[("started", None)])
        out = self.nextgen("remove")
        self.ok.is_so("remove is refused", out.returncode == 2 and "raise" in out.stderr and os.path.exists(STATE + "/before"), out.stdout + out.stderr)
        self.end()

    def alone(self):
        print("A control plane whose raise was cut off")
        self.opened_alone(self.make.make(2), quick=False)
        self.end()

    def end(self):
        self.done("remove --purge", "remove", "--purge", CLUSTER)
        self.ok.equal("leaves nothing", [p for p in (ETC, STATE, LIB, COMMAND, SLICE, *(UNITS + u for u in (SERVER, AGENT, DRAIN))) if os.path.lexists(p)], [])
        if not self.ok.failed:
            for folder in (W, F):
                shutil.rmtree(folder, ignore_errors=folder == F)
            os.remove(TRUSTED)

    def all(self):
        began = time.monotonic()
        for part in (self.begin, self.refused, self.comes_to_nothing, self.killed_on_the_way_back, self.day, self.killed_on_the_way, self.in_a_run, self.starts_nothing, self.mended, self.removed):
            at = time.monotonic()
            part()
            print(f"        {time.monotonic() - at:.0f} s, {time.monotonic() - began:.0f} s in all", flush=True)


if len(sys.argv) not in (4, 5) or sys.argv[4:] not in ([], ["alone"]):
    sys.exit("usage: raise.sh PROGRAMS BUNDLE [alone]")
case = Case(os.path.abspath(sys.argv[1]), *sys.argv[2:4])
if sys.argv[4:]:
    case.begin(apps=False)
    case.alone()
else:
    case.all()
case.ok.end()

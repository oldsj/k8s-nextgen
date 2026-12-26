"""An install, a join and a remove, from outside. `install.sh` says what of."""
import fcntl, glob, hashlib, json, os, random, re, shutil, signal, socket, stat, subprocess, sys, time, urllib.parse, urllib.request, uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
# It runs as root, and leaves nothing beside the scripts either.
sys.dont_write_bytecode = True
from node import SLICE, Checks, our_rules, read, run, settings
from volumes import Db, Load

W = "/var/tmp/nextgen-install-test"
BUNDLE = W + "/nextgen"
ACKED = W + "/acked"
ETC, STATE, RUN, LIB = "/etc/nextgen", "/var/lib/nextgen", "/run/nextgen", "/usr/local/lib/nextgen"
UNITS = [f"nextgen-{n}.service" for n in ("server", "agent", "drain")]
SERVER = "/etc/systemd/system/nextgen-server.service"
CLUSTER, PERSON = "home", "ann"
INSTALL = ("install", "--cluster", CLUSTER, "--person", PERSON, "--volumes", "file:3GiB")
CREDENTIAL = ETC + "/credential"
DRAIN = [LIB + "/ng-agent", "drain", "--state", STATE + "/node", "--run", RUN, "--programs", LIB, "--group", "nextgen"]
# The same image at two registries, each with the way to an anonymous token. A machine that many share, as
# a hosted one is, can be told by either that it asked too often.
IMAGES = {
    "registry-1.docker.io/library/postgres": "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/postgres:pull",
    "public.ecr.aws/docker/library/postgres": "https://public.ecr.aws/token/?service=public.ecr.aws&scope=repository:docker/library/postgres:pull",
}
# What the system has of its own doing. What useradd and userdel write beside a file that they change,
# and its locks (NAME.lock, NAME.PID) when one was killed, which hold its process id and nothing else;
# the folders that LVM and `ip netns` make once and keep; and the firmware's service, which a timer starts.
THEIRS = re.compile(r"/etc/(passwd|group|shadow|gshadow|subuid|subgid)(-|\.lock|\.\d+)$|/etc/lvm/(archive|backup)$|/run/(netns|motd\.d)$|/run/dmeventd(\.pid|-client|-server)$|/(etc|var/lib|run)/fwupd")
# PLAN.md, row i1, to the first changeset.
I1 = 25


def image():
    """Postgres, by the name of the first registry that gives it to this machine now. It is asked for the
    manifest itself: one was seen to answer for its head alone, and then to refuse all else for minutes."""
    for at, token in IMAGES.items():
        host, repository = at.split("/", 1)
        try:
            with urllib.request.urlopen(token, timeout=20) as r:
                headers = {"Authorization": "Bearer " + json.load(r)["token"], "Accept": "application/vnd.oci.image.index.v1+json"}
            urllib.request.urlopen(urllib.request.Request(f"https://{host}/v2/{repository}/manifests/18", headers=headers), timeout=20).close()
            return at.replace("registry-1.docker.io", "docker.io") + ":18"
        except OSError as e:
            print(f"        {host} does not give the image: {e}")
    sys.exit("no registry gives this machine the image of Postgres now")


def content(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def start_of(path):
    """What the first 16 MiB hold."""
    with open(path, "rb") as f:
        return hashlib.sha256(f.read(16 << 20)).hexdigest()


def account():
    return [run("getent", kind, "nextgen").stdout for kind in ("passwd", "group")]


def empty(disk):
    """Whether the rest of it is zeros."""
    return not any(part.strip(b"\0") for part in iter(lambda: disk.read(1 << 24), b""))


def half_made(path):
    """The next /etc/shadow or the like, which a useradd that was killed left. The next change of a user
    writes it anew. It has what the file itself has, so it may be open to nobody else."""
    if not re.search(r"^/etc/(passwd|group|shadow|gshadow|subuid|subgid)\+$", path):
        return False
    new, file = os.lstat(path), os.lstat(path[:-1])
    return stat.S_ISREG(new.st_mode) and new.st_uid == 0 and new.st_gid in (0, file.st_gid) and not stat.S_IMODE(new.st_mode) & ~stat.S_IMODE(file.st_mode)


def machine():
    """All that an install could have left on this machine, each in a line of its own."""
    found = []
    for folder, folders, files in os.walk("/etc"):
        for path in [os.path.join(folder, n) for n in folders + files]:
            s = os.lstat(path)
            is_file = stat.S_ISREG(s.st_mode)
            if not THEIRS.search(path) and not half_made(path):
                found.append(f"{path} {s.st_mode:o} {s.st_uid} {s.st_gid} " + (content(path) if is_file else os.readlink(path) if stat.S_ISLNK(s.st_mode) else ""))
    for folder in ("/usr/local", "/usr/local/bin", "/usr/local/lib", "/var/lib", "/var/lib/systemd", "/run"):
        found += [p for p in (f"{folder}/{n}" for n in os.listdir(folder)) if not THEIRS.search(p)]
    found += [f"unit {l}" for l in run("systemctl", "list-units", "--all", "--plain", "--no-legend", "*nextgen*").stdout.splitlines()]
    for p in glob.glob("/proc/[0-9]*/exe"):
        try:
            found += [f"process {p}: {os.readlink(p)}"] if "nextgen/" in os.readlink(p) and W not in os.readlink(p) else []
        except OSError:
            pass
    found += [f"mount {l}" for l in read("/proc/self/mounts").splitlines() if "nextgen" in l]
    found += [f"loop {l}" for l in run("losetup", "-a").stdout.splitlines() if W not in l]
    found += [f"group {l}" for l in run("vgs", "--noheadings", "-o", "vg_name,vg_tags").stdout.splitlines()]
    found += [f"disk {l}" for l in run("pvs", "--noheadings", "-o", "pv_name").stdout.splitlines()]
    found += [f"{folder}/{n}" for folder in ("/dev/mapper", "/run/netns", "/sys/class/net") if os.path.isdir(folder) for n in os.listdir(folder)]
    found += [f"rules {l}" for l in run("nft", "list", "tables").stdout.splitlines()]
    found += [f"routing rule {l}" for l in our_rules()] + [f"setting {n} {v}" for n, v in settings().items()]
    return sorted(found + ([SLICE] if os.path.exists(SLICE) else []))


class Case:
    def __init__(self, programs, bundle, mode):
        self.ok, self.mode = Checks("INSTALL"), mode
        self.fakenode = programs + "/ng-fakenode"
        # Whoever installs has a credential of another cluster in use, and an empty home.
        self.person = {n: v for n, v in os.environ.items() if n != "XDG_CONFIG_HOME"} | {"HOME": W + "/person"}
        self.env = self.person | {"NEXTGEN_CREDENTIAL": W + "/other"}
        if mode == "rebooted":
            self.before = json.load(open(W + "/before"))
            return
        if os.geteuid() != 0 or run("systemd-detect-virt", "--vm").returncode != 0:
            sys.exit("it needs root, and a virtual machine that nobody uses")
        if there := [p for p in (W, ETC, STATE, LIB, SLICE) if os.path.exists(p)]:
            sys.exit(f"this machine has a node, or what is left of one: {there}")
        os.mkdir(W, 0o755)
        run("tar", "-C", W, "--no-same-owner", "-xzf", bundle, check=True)
        os.mkdir(W + "/person", 0o755)
        self.other = socket.create_server(("127.0.0.1", 0))
        self.other.setblocking(False)
        self.credential("other", "127.0.0.1:%d" % self.other.getsockname()[1], "sha384:" + os.urandom(48).hex(), "a-token-of-theirs")
        self.before = machine()

    def credential(self, name, server, pin, token):
        with open(f"{W}/{name}", "w", opener=lambda path, flags: os.open(path, flags, 0o600)) as f:
            json.dump({"server": server, "authority": [pin], "token": token}, f)

    # ---- The command line and the API. ----

    def nextgen(self, *words, before=(), env=None):
        """That of the unpacked bundle, which is the one it installs from where no --bundle is given."""
        return run(*before, BUNDLE + "/nextgen", *words, env=env or self.env)

    def done(self, what, *words):
        out = self.nextgen(*words)
        self.ok.is_so(what, out.returncode == 0, out.stdout + out.stderr)
        if out.returncode != 0:
            self.ok.end()
        return out.stdout

    def missing(self, what, out, *parts):
        """It said exactly these, in one answer, and changed nothing."""
        said = re.findall(r"^missing: .*\n  next: .*", out.stderr, re.M)
        named = all(any(p in l for l in said) for p in parts) and out.stderr.endswith("refused: nothing was changed\n")
        self.ok.is_so(what, out.returncode == 2 and named and len(said) == len(parts) and " ...\n" not in out.stdout, out.stdout + out.stderr)

    def unchanged(self, what, before=None):
        now, before = machine(), before or self.before
        self.ok.equal(what, [f"+ {l}" for l in now if l not in before] + [f"- {l}" for l in before if l not in now], [])

    def call(self, method, path, body=None, credential=None):
        c = json.load(open(credential or CREDENTIAL))
        out = run(self.fakenode, "call", c["server"], c["authority"][0], c["token"], method, path, input=json.dumps(body) if body else "")
        if out.returncode != 0:
            raise OSError(f"{path}: {out.stdout}{out.stderr}")
        return json.loads(out.stdout)

    def objects(self, kind):
        rows = self.call("GET", "/v1/objects?" + urllib.parse.urlencode({"tenant": "root", "kind": kind}))
        return {r["name"]: {f["name"]: f.get("value") for f in r["fields"]} for r in rows}

    def until(self, what, holds, seconds):
        until = time.monotonic() + seconds
        while True:
            try:
                if got := holds():
                    return got
            except (OSError, StopIteration):
                pass
            if time.monotonic() > until:
                print("".join(run("journalctl", "-u", u, "-n", "20", "--no-pager").stdout for u in UNITS), file=sys.stderr)
                self.ok.is_so(what, False)
                self.ok.end()
            time.sleep(0.1)

    # ---- 1. ----

    def requirements(self):
        print("1. What is missing")
        os.makedirs(W + "/over/up")
        for name, text in (("os-release", 'ID=debian\nVERSION_ID="13"\nPRETTY_NAME="Debian 13"\n'), ("osrelease", "5.15.0-1-generic\n")):
            with open(f"{W}/over/{name}", "w") as f:
                f.write(text)
        with open(W + "/disk", "wb") as f:
            f.write(b"a letter")
            f.truncate(1 << 30)
        disk = run("losetup", "--find", "--show", W + "/disk", check=True).stdout.strip()
        # This machine with less, for one process: the rest of it sees none of this.
        less = f"""set -e
            mount -t tmpfs none {W}/over/up; mkdir {W}/over/up/up {W}/over/up/work
            mount -t overlay -o lowerdir=/usr/sbin,upperdir={W}/over/up/up,workdir={W}/over/up/work none /usr/sbin; rm /usr/sbin/nft
            mount --bind {W}/over/os-release /etc/os-release
            mount --bind {W}/over/osrelease /proc/sys/kernel/osrelease
            mount -t tmpfs -o size=64M none /var/lib
            exec "$@\""""
        # At the address that install takes. Another program may have the port at one of loopback, as on GitHub's machines.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as far:
            far.connect(("192.0.2.1", 9))
            own = far.getsockname()[0]
        with socket.create_server((own, 443)):
            out = self.nextgen(*INSTALL[:-1], disk, before=("unshare", "--mount", "sh", "-c", less, "sh"))
        self.missing("six things are missing, and each is told", out, "Debian 13", "5.15.0", "apt-get install --yes nftables", "MiB free", "port 443", disk)
        with open(W + "/disk", "rb") as f:
            self.ok.is_so("the disk holds what it held", f.read(8) == b"a letter" and empty(f))
        run("losetup", "-d", disk, check=True)
        nobody = ("setpriv", "--reuid", "65534", "--regid", "65534", "--clear-groups")
        run("useradd", "--system", "nextgen", check=True)
        theirs = account()
        self.missing("nor for whoever is not root, at an address of another machine, with no name, where somebody else has the account", self.nextgen("install", "--cluster", "Not_One", "--person", PERSON, "--address", "192.0.2.9", before=nobody), "root", "192.0.2.9", "Not_One", "an account nextgen")
        self.missing("a purge where nothing was installed", self.nextgen("remove", "--purge", CLUSTER), "nothing on this machine")
        self.ok.equal("and the account stays", account(), theirs)
        run("userdel", "nextgen")
        bad = W + "/bad"
        run("cp", "-a", BUNDLE, bad, check=True)
        with open(bad + "/ng-agent", "w") as f:
            f.write(f"#!/bin/sh\ntouch {W}/started\n")
        with open(bad + "/runsc", "r+b") as f:
            f.seek(-1, 2)
            byte = f.read(1)[0]
            f.seek(-1, 2)
            f.write(bytes([byte ^ 1]))
        self.missing("a bundle with changed bytes is refused by its files' names", self.nextgen(*INSTALL, "--bundle", bad), "ng-agent in the bundle", "runsc in the bundle")
        self.ok.is_so("and nothing of it was started", not os.path.exists(W + "/started"))
        shutil.rmtree(bad)
        self.unchanged("the machine is as it was")

    # ---- 2, 3, 4. ----

    def killed(self):
        print("2. An install that is killed, and goes on")
        steps, keys = 8, set()
        for n in range(1, steps + 1):
            p = subprocess.Popen([BUNDLE + "/nextgen", *INSTALL], stdout=subprocess.PIPE, text=True, start_new_session=True, env=self.env)
            begun = (l[:-5] for l in p.stdout if l.endswith(" ...\n"))
            names = [next(begun, None) for _ in range(n)]
            wait = random.random() / 10
            time.sleep(wait)
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            p.wait()
            print(f"        killed {wait * 1000:.0f} ms after it began: {names[-1]}")
            self.ok.is_so(f"step {n} was begun", names[-1] is not None)
            if os.path.exists(ETC + "/root-key"):
                keys.add(content(ETC + "/root-key"))
        out = self.done("the next run goes on to its end", *INSTALL)
        self.ok.is_so("with the root key that was made first", keys == {content(ETC + "/root-key")})
        self.again("once more changes nothing")
        try:
            self.other.accept()
            asked = True
        except BlockingIOError:
            asked = False
        self.ok.is_so("none of them asked the cluster that NEXTGEN_CREDENTIAL names", not asked)
        self.told(out)

    def told(self, out):
        """What it says comes next is typed as it is said."""
        node, command = run("hostname", "-s").stdout.strip().lower(), "/usr/local/bin/nextgen"
        lists = lambda ran: ran.returncode == 0 and ran.stdout.startswith(node + "  ")
        after = run("sh", "-c", re.search(r"^next: (sudo .*)", out, re.M)[1], env=self.env)
        self.ok.is_so("the command that it tells next works, beside a credential of another cluster", lists(after), after.stdout + after.stderr)
        after = run("sudo", "nextgen", "node", "list", env=self.person)
        self.ok.is_so("and so does sudo nextgen node list", lists(after), after.stdout + after.stderr)
        after = run("setpriv", "--reuid", "65534", "--regid", "65534", "--clear-groups", command, "node", "list", env=self.person)
        self.ok.is_so("whoever is not root is told of sudo and of a copy", after.returncode == 1 and "with sudo" in after.stderr and CREDENTIAL + ' "${XDG_CONFIG_HOME' in after.stderr, after.stderr)
        own = W + "/person/.config/nextgen/credential"
        run("sh", "-c", re.search(r"^  (mkdir .*)", out, re.M)[1], env=self.person)
        self.ok.is_so("the copy that it tells how to make is closed to others", os.path.exists(own) and stat.S_IMODE(os.stat(own).st_mode) == 0o600 and read(own) == read(CREDENTIAL))
        with open(own, "w") as f:
            f.write("{}")
        after = run(command, "node", "list", env=self.person)
        self.ok.is_so("an own file wins, one of no use too", after.returncode == 1 and own in after.stderr, after.stdout + after.stderr)
        shutil.rmtree(W + "/person/.config")

    def again(self, what):
        pids = [run("systemctl", "show", "-p", "MainPID,ActiveEnterTimestampMonotonic", u).stdout for u in UNITS]
        before, changesets = machine(), self.call("GET", "/v1/changesets?tenant=root")
        self.done(what, *INSTALL)
        self.unchanged("no file, unit or process is another", before)
        self.ok.equal("nor has the store another changeset", self.call("GET", "/v1/changesets?tenant=root"), changesets)
        self.ok.equal("nor was a program started again", [run("systemctl", "show", "-p", "MainPID,ActiveEnterTimestampMonotonic", u).stdout for u in UNITS], pids)

    def kept(self):
        print("3. Nothing is written over")
        self.missing("another cluster's name", self.nextgen("install", "--cluster", "other", "--person", PERSON), "the cluster home")
        for path in (ETC + "/root-key", ETC + "/cluster"):
            os.rename(path, W + "/away")
            self.missing(f"a store without {path}", self.nextgen(*INSTALL), path)
            self.ok.is_so("none was made", not os.path.exists(path))
            os.rename(W + "/away", path)
        os.rename(CREDENTIAL, W + "/away")
        shutil.copy(W + "/other", CREDENTIAL)
        self.missing("a credential of another cluster in the place of this one's", self.nextgen(*INSTALL), CREDENTIAL)
        os.rename(W + "/away", CREDENTIAL)
        with open(SERVER, "a") as f:
            f.write("# A person's line.\n")
        changed = content(SERVER)
        out = self.done("a unit that a person changed stays", *INSTALL)
        self.ok.is_so("and is told", content(SERVER) == changed and f"{SERVER} is not as the bundle has it" in out, out)
        shutil.copyfile(BUNDLE + "/nextgen-server.service", SERVER)
        run("systemctl", "daemon-reload", check=True)

    def confined(self):
        print("4. The control plane's bounds, and the first changeset")
        show = lambda unit, *names: dict(l.split("=", 1) for l in run("systemctl", "show", "-p", ",".join(names), unit).stdout.splitlines())
        said = run("systemd-analyze", "security", "--no-pager", UNITS[0]).stdout.splitlines()[-1]
        level = re.search(r": ([\d.]+)", said)
        self.ok.is_so(f"systemd reads its exposure as {level and level[1]}, of 10", level and float(level[1]) <= 1.5, said)
        pid = show(UNITS[0], "MainPID")["MainPID"]
        status = dict(l.split(":\t", 1) for l in read(f"/proc/{pid}/status").splitlines() if ":\t" in l)
        user = run("id", "-u", "nextgen").stdout.strip()
        self.ok.equal("ngd is its user's, in all four", status["Uid"].split(), [user] * 4)
        self.ok.equal("it has no capability, and gets none", [int(status[n], 16) for n in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb")] + [status["NoNewPrivs"], status["Seccomp"]], [0] * 5 + ["1", "2"])
        own = ("nsenter", "-t", pid, "-m", "--", "setpriv", "--reuid", "nextgen", "--regid", "nextgen", "--clear-groups")
        # AppArmor's own files are open to all by their modes, and the kernel asks for a capability.
        apart = [w for p in ("/proc", "/tmp", "/var/tmp", "/sys/kernel/security/apparmor", "/sys/fs/cgroup/system.slice/" + UNITS[0], STATE + "/store", STATE + "/store.secrets") for w in ("-path", p, "-prune", "-o")]
        writes = run(*own, "find", "/", *apart, "(", "-type", "d", "-o", "-type", "f", ")", "-writable", "-print").stdout.split()
        self.ok.equal("it can write in the store's folders alone, and in a /tmp of its own", writes, [])
        for path, mode in (("root-key", 0o400), ("tokens", 0o600), ("credential", 0o600), ("join", None)):
            path = f"{ETC}/{path}"
            self.ok.equal(f"the mode of {path}", stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else None, mode)
        self.ok.equal("the agent's unit is as it has to be", show(UNITS[1], "Delegate", "KillMode", "MemorySwapMax", "KeyringMode"), {"Delegate": "yes", "KillMode": "process", "MemorySwapMax": "0", "KeyringMode": "private"})
        root = run(LIB + "/ngd", "--store", W + "/roots", "--listen", "127.0.0.1:27800", "--tokens", ETC + "/tokens", "--root-key", ETC + "/root-key")
        self.ok.is_so("ngd refuses root, and makes nothing", root.returncode != 0 and "root" in root.stderr and not os.path.exists(W + "/roots"), root.stderr)
        got = {kind: self.objects(kind).get(CLUSTER) for kind in ("domain", "gateway", "tenant")}
        self.ok.is_so("the first changeset is applied", all(got.values()) and got["domain"]["domain"] == "home.internal" and got["gateway"]["sign_in_host"] == "sign-in.home.internal" and got["tenant"]["gateway"], got)

    # ---- 5, 6. ----

    def database(self, grace="30s"):
        put = lambda kind, name, **fields: {"op": "put", "kind": kind, "name": name, "fields": fields}
        db = put("workload", "db", image=image(), env={"POSTGRES_HOST_AUTH_METHOD": "trust"}, ports=[{"port": 5432}], memory="512Mi", root_size="1Gi", mounts=[{"volume": "pg", "path": "/var/lib/postgresql"}], stop_grace=grace)
        changes = [put("volume", "pg", size="1Gi", **{"class": "pinned"}), db]
        self.call("POST", "/v1/apply", {"tenant": "root", "request_id": str(uuid.uuid4()), "changeset": {"changes": changes}})
        self.answers(300).close()

    def address(self):
        return next(r["address"] for n, r in self.objects("instance").items() if n.startswith("db/") and r.get("address"))

    def answers(self, seconds=120):
        def ask():
            db = Db(self.address())
            db.ask("create table if not exists kept (n int primary key, x text)")
            return db
        return self.until("Postgres does not answer", ask, seconds)

    def all_there(self, what):
        acked = {int(l) for l in read(ACKED).split()}
        db = self.answers()
        rows = {int(r) for r in db.ask("select n from kept")}
        db.close()
        self.ok.is_so(f"{what}: {len(acked)} rows acknowledged, and each is there", acked and not acked - rows, sorted(acked - rows)[:5])

    def undisturbed(self):
        """A drain says nothing against what it ended."""
        gone = next(i for n, i in self.objects("instance").items() if n.startswith("db/"))
        now = next(p for n, p in self.objects("placement").items() if n.startswith("db/"))
        self.ok.is_so("the end that the drain asked for is told as its machine's", (gone["last_end"] or {}).get("lost") == "true", gone)
        self.ok.equal("the database was asked to run again at once", int(now["backoff_ms"] or 0), 0)
        self.ok.equal("no problem is open", self.call("GET", "/v1/problems?tenant=root")["problems"], [])

    def load(self):
        first = max([int(l) for l in read(ACKED).split()] or [0])
        load = Load(self.address(), ACKED, first)
        self.until("nothing is written", lambda: len(load.acked) > 200, 60)
        return load

    def ended_whole(self, what, journal):
        """Postgres ends with 0 for its signal, SIGINT, and only once all is on the disk."""
        ended = re.search(r"instance \w+: generation \d+ ended: (.*), asked with signal (\d+)", journal)
        self.ok.is_so(what, ended and "Code(0)" in ended[1] and ended[2] == "2", journal)

    def control(self):
        """What Postgres last wrote of itself, read with no mount. 1 is shut down, 6 in production."""
        name = run("lvs", "--noheadings", "-o", "lv_name", "nextgen").stdout.split()[0]
        run("debugfs", "-R", f"dump /data/18/docker/global/pg_control {W}/pg_control", f"/dev/nextgen/{name}")
        with open(W + "/pg_control", "rb") as f:
            return int.from_bytes(f.read()[16:20], "little")

    def drained(self):
        print("5. A drain, with a database under load")
        # With no time to stop, and then with some. The drain finds the second, or kills at once.
        self.database("0s")
        self.database()
        load = self.load()
        # It has a view of the mounts of its own, from now with the volume in it.
        run("systemctl", "restart", UNITS[0], check=True)
        out = run(*DRAIN)
        self.ok.is_so("it is refused while an agent runs", out.returncode != 0 and "agent" in out.stderr, out.stderr)
        run("systemctl", "stop", UNITS[1], check=True)
        count = len(load.acked)
        self.until("no database without an agent", lambda: len(load.acked) > count + 100, 20)
        self.ok.is_so("the database goes on with no agent", True)
        since, start = f"@{int(time.time())}", time.monotonic()
        run("systemctl", "stop", UNITS[2])
        took = time.monotonic() - start
        load.stop()
        self.ok.equal(f"the drain has ended, after {took:.1f} s", run("systemctl", "show", "-p", "Result", "--value", UNITS[2]).stdout.strip(), "success")
        self.ended_whole("the database ended by its own signal", run("journalctl", "-u", UNITS[2], "--since", since, "-o", "cat", "--no-pager").stdout)
        self.ok.equal("no mount is left, no sandbox and no network", [l for l in read("/proc/self/mounts").splitlines() if RUN + "/volumes" in l] + glob.glob(SLICE + "/*/") + glob.glob("/run/netns/ng-*") + glob.glob("/sys/class/net/nextgen0"), [])
        server = run("systemctl", "show", "-p", "MainPID", "--value", UNITS[0]).stdout.strip()
        self.ok.equal("nor does the control plane keep the volume's disk in use", [l for l in read(f"/proc/{server}/mountinfo").splitlines() if RUN + "/volumes" in l], [])
        self.ok.equal("the volume holds a database that was shut down", self.control(), 1)
        run("systemctl", "start", UNITS[1], check=True)
        self.all_there("the next agent")
        self.undisturbed()
        self.ok.equal("and it has armed the drain", run("systemctl", "is-active", UNITS[2]).stdout.strip(), "active")

    def removed(self):
        print("6. Remove, install again, purge")
        load = self.load()
        count = len(load.acked)
        self.missing("a purge with another name", self.nextgen("remove", "--purge", "homer"), "homer")
        os.rename(ETC + "/cluster", W + "/away")
        self.missing("a purge where nothing says whose the store is", self.nextgen("remove", "--purge", CLUSTER), STATE + "/store")
        os.rename(W + "/away", ETC + "/cluster")
        self.until("the database has stopped", lambda: len(load.acked) > count + 100, 20)
        self.ok.is_so("has stopped nothing", True)
        before, key = self.objects("instance"), content(ETC + "/root-key")
        self.done("remove", "remove")
        load.stop()
        self.ok.equal("the volume holds a database that was shut down", self.held(), 1)
        gone = [p for p in machine() if p not in self.before and not p.startswith((ETC, STATE, "/etc ", "/etc/passwd ", "/etc/group ", "/etc/shadow ", "/etc/gshadow ", "/etc/lvm"))]
        self.ok.equal("what is left is the settings, the state and the user", gone, [])
        os.rename(STATE + "/store", W + "/away")
        os.mkdir(STATE + "/store")
        self.missing("an install where the disk of the store is not mounted", self.nextgen(*INSTALL), STATE + "/store is empty")
        os.rmdir(STATE + "/store")
        os.rename(W + "/away", STATE + "/store")
        theirs = STATE + "/node/theirs"
        os.mkdir(theirs)
        run("mount", "-t", "tmpfs", "none", theirs, check=True)
        self.missing("a purge with a disk of somebody below what it deletes", self.nextgen("remove", "--purge", CLUSTER), theirs)
        run("umount", theirs, check=True)
        self.done("an install goes on from it", *INSTALL)
        self.ok.equal("with the key that it had", content(ETC + "/root-key"), key)
        self.all_there("after it")
        self.ok.equal("and with the same instance", set(self.objects("instance")), set(before))
        other = "/etc/lvm/archive/nextgen_media_00000-1.vg"
        open(other, "w").close()
        self.done("remove --purge", "remove", "--purge", CLUSTER)
        self.ok.is_so("what LVM keeps of a group whose name begins the same stays", os.path.exists(other))
        if os.path.exists(other):
            os.remove(other)
        self.unchanged("the machine is as it was")

    def held(self):
        """The group is off after a remove, so its file is attached for as long as this looks."""
        device = run("losetup", "--find", "--show", STATE + "/node/volumes.img", check=True).stdout.strip()
        run("vgchange", "-q", "-ay", "nextgen", check=True)
        try:
            return self.control()
        finally:
            run("vgchange", "-q", "-an", "nextgen", check=True)
            run("losetup", "-d", device, check=True)

    # ---- 7, 8. ----

    def timed(self):
        print("7. The time of an install, with volumes on a disk")
        with open(W + "/disk", "wb") as f:
            f.truncate(2 << 30)
        # It stands for a disk that no agent had before. A kernel of 7.0 keeps for a loop device that the
        # agent of the parts before had it discard nothing, until the device itself is gone.
        for device in glob.glob("/sys/block/loop*"):
            if not os.path.exists(device + "/loop") and read(device + "/queue/discard_granularity").strip() == "0":
                with open("/dev/loop-control", "rb+", buffering=0) as control:
                    fcntl.ioctl(control, 0x4C81, int(device.removeprefix("/sys/block/loop")))  # LOOP_CTL_REMOVE
        disk = run("losetup", "--find", "--show", W + "/disk", check=True).stdout.strip()
        start = time.monotonic()
        self.done("an install with nothing in its way", *INSTALL[:-1], disk)
        took = time.monotonic() - start
        print(f"row\ti1\t{took:.1f}")
        self.ok.is_so(f"it takes {took:.1f} s, of {I1}", took <= I1)
        self.ok.equal("the disk has the volume group", run("vgs", "--noheadings", "-o", "pv_name", "nextgen").stdout.strip(), disk)
        run("lvcreate", "-q", "-y", "-L", "64M", "-n", "a-persons", "nextgen", check=True)
        self.missing("a purge of a group with a volume of someone else", self.nextgen("remove", "--purge", CLUSTER), "nextgen/a-persons")
        # What a purge trusts LVM with, for a volume that comes after its last look.
        self.ok.is_so("LVM itself removes no group with a volume in it", run("vgremove", "-qq", "nextgen", stdin=subprocess.DEVNULL).returncode != 0 and "a-persons" in run("lvs", "--noheadings", "-o", "lv_name", "nextgen").stdout)
        run("lvremove", "-q", "-y", "nextgen/a-persons", check=True)
        # A volume with a snapshot of a run of backups, both this cluster's by their tags, which no agent took away.
        cluster = "nextgen.cluster=" + json.loads(read(STATE + "/node/identity"))["network"]["prefix"]
        run("lvcreate", "-q", "-y", "-L", "64M", "-n", "ngv-" + "1" * 32, "--addtag", cluster, "nextgen", check=True)
        self.done("remove", "remove")
        # As the agent has it made: with no `dmeventd` started, which would stay on the machine.
        run("lvcreate", "--config", "activation{monitoring=0}", "-q", "-y", "-s", "-p", "r", "-L", "16M", "-n", "ngsnap-" + "1" * 32, "--addtag", cluster, "nextgen/ngv-" + "1" * 32, check=True)
        purge = subprocess.Popen([BUNDLE + "/nextgen", "remove", "--purge", CLUSTER], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=self.env)
        next(l for l in purge.stdout if l == "what runs here ...\n")
        # It has looked by now, and has removed nothing.
        purge.send_signal(signal.SIGSTOP)
        run("lvcreate", "-q", "-y", "-L", "64M", "-n", "a-persons", "nextgen", check=True)
        purge.send_signal(signal.SIGCONT)
        said = purge.communicate()[1]
        there = run("lvs", "--noheadings", "-o", "lv_name", "nextgen").stdout.split()
        self.ok.is_so("a volume of someone else that came after the purge began stops it, and stays", purge.returncode == 1 and "nextgen/a-persons" in said and sorted(there) == ["a-persons", "ngsnap-" + "1" * 32, "ngv-" + "1" * 32], (said, there))
        run("lvremove", "-q", "-y", "nextgen/a-persons", check=True)
        with open(W + "/cut", "w") as f:
            f.write("#!/bin/sh\nkill -9 $PPID\n")
        os.chmod(W + "/cut", 0o755)
        cut = self.nextgen("remove", "--purge", CLUSTER, before=("unshare", "--mount", "sh", "-c", f'mount --bind {W}/cut /usr/sbin/blkdiscard; exec "$@"', "sh"))
        with open(W + "/disk", "rb") as f:
            self.ok.is_so("a purge is cut off once the group is gone, and before its disk is cleared", cut.returncode == -signal.SIGKILL and not run("vgs", "--noheadings", "-S", "vg_name=nextgen").stdout and not empty(f), cut.stdout + cut.stderr)
        self.another(disk)
        said = self.done("remove --purge after it", "remove", "--purge", CLUSTER)
        with open(W + "/disk", "rb") as f:
            self.ok.is_so("the disk is empty", empty(f), said)
        run("losetup", "-d", disk, check=True)
        self.unchanged("the machine is as it was")

    def another(self, disk):
        """The purge goes on while another disk of the same size has the name. All that it needs to go on
        once more, with the disk that it began with, is put back after that."""
        run("cp", "-a", ETC, W + "/cut-etc", check=True)
        run("cp", "-a", STATE, W + "/cut-state", check=True)
        with open(W + "/another", "wb") as f:
            f.write(os.urandom(16 << 20))
            f.truncate(os.path.getsize(W + "/disk"))
        self.behind(disk, W + "/another")
        run("pvcreate", "-q", "-y", disk, check=True)
        holds = start_of(W + "/another")
        out = self.nextgen("remove", "--purge", CLUSTER)
        self.ok.is_so("another disk that has its name by then keeps what it holds", start_of(W + "/another") == holds)
        self.ok.is_so("the purge says so, does all else, and does not end with 0", out.returncode == 1 and disk in out.stderr and not os.path.exists(ETC), out.stdout + out.stderr)
        self.behind(disk, W + "/disk")
        os.rename(W + "/cut-etc", ETC)
        os.rename(W + "/cut-state", STATE)

    def behind(self, disk, file):
        run("udevadm", "settle")
        run("losetup", "-d", disk, check=True)
        run("losetup", disk, file, check=True)

    def joined(self):
        print("8. A machine that joins")
        far, user = W + "/far", ("setpriv", "--reuid", "65534", "--regid", "65534", "--clear-groups")
        os.mkdir(far, 0o700)
        shutil.copy(BUNDLE + "/ngd", far)
        with open(far + "/root-key", "w") as f:
            f.write(os.urandom(32).hex())
        open(far + "/tokens", "w").close()
        for path in (far, far + "/root-key", far + "/tokens"):
            os.chown(path, 65534, 65534)
        os.chmod(far + "/root-key", 0o400)
        os.chmod(far + "/tokens", 0o600)
        token = run(far + "/ngd", "token", "add", far + "/tokens", PERSON, "admin", "root", "never", check=True).stdout.split()[-1]
        with open(W + "/far.log", "w") as log:
            ngd = subprocess.Popen([*user, far + "/ngd", "--store", far + "/store", "--listen", "127.0.0.1:27800", "--tokens", far + "/tokens", "--root-key", far + "/root-key"], stdout=log, stderr=log)
        try:
            pin = self.until("the other control plane does not listen", lambda: re.search(r"authority ([^,\s]+)", read(W + "/far.log")), 20)[1]
            self.credential("far-credential", "127.0.0.1:27800", pin, token)
            self.until("the other control plane does not answer", lambda: self.call("GET", "/v1/status", credential=W + "/far-credential"), 20)
            add = lambda file: self.nextgen("node", "add", "two", "--out", f"{BUNDLE}/{file}", env=self.person | {"NEXTGEN_CREDENTIAL": W + "/far-credential"})
            ask = lambda path, body: self.call("POST", path, body | {"request_id": str(uuid.uuid4())}, credential=W + "/far-credential")
            # A file that opens nothing any more, as one does after its hour: its node is another by now.
            add("late.join")
            ask("/v1/apply", {"tenant": "root", "changeset": {"changes": [{"op": "delete", "kind": "node", "name": "two"}]}})
            late = subprocess.Popen([BUNDLE + "/nextgen", "join", BUNDLE + "/late.join"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=self.env)
            self.until("a join file that came too late is not refused", lambda: "refused: NotAdmitted" in run("journalctl", "-u", UNITS[1], "-n", "3", "-o", "cat", "--no-pager").stdout, 30)
            late.kill()
            late.wait()
            added = add("two.join")
            told = re.search(r"into the folder of the unpacked bundle, and there: (sudo .*)", added.stdout)
            self.ok.is_so("node add tells how to join", told, added.stdout + added.stderr)
            after = run("sh", "-c", told[1] if told else "false", cwd=BUNDLE, env=self.person)
            self.ok.is_so("it joins by that file, as it was told, after one that came too late", after.returncode == 0, after.stdout + after.stderr)
            before = machine()
            self.done("once more changes nothing", "join", BUNDLE + "/two.join")
            self.unchanged("nor does the machine have more", before)
            self.ok.is_so("it has no control plane, and no join file", not any(os.path.exists(p) for p in (LIB + "/ngd", SERVER, ETC + "/join")))
            self.missing("a cluster on a node of another", self.nextgen(*INSTALL), "a node of another cluster")
            key = lambda: json.load(open(STATE + "/node/identity"))["key"]
            run("systemctl", "stop", UNITS[1], check=True)
            old = key()
            ask("/v1/node/remove", {"name": "two"})
            add("again.join")
            self.done("a node that was removed while it was away joins by a new file", "join", BUNDLE + "/again.join")
            self.ok.is_so("with a new key, and a session", key() not in (None, old) and os.path.exists(RUN + "/session"))
            with open(ETC + "/a-persons", "w") as f:
                f.write("theirs\n")
            run("useradd", "--system", "nextgen", check=True)
            theirs = account()
            self.missing("a purge with another name", self.nextgen("remove", "--purge", CLUSTER), "two")
            os.rename(STATE + "/node/identity", W + "/away")
            with open(STATE + "/node/identity", "w") as f:
                f.write("{}")
            self.missing("a purge where nothing says whose node it is", self.nextgen("remove", "--purge", "two"), STATE + "/node/identity")
            os.rename(W + "/away", STATE + "/node/identity")
            out = self.done("remove --purge", "remove", "--purge", "two")
            self.ok.is_so("a person's file stays, and is told", os.path.exists(ETC + "/a-persons") and ETC + " stays, with a-persons in it" in out, out)
            self.ok.equal("and so does an account that no install made", account(), theirs)
            run("userdel", "nextgen")
            shutil.rmtree(ETC)
        finally:
            ngd.kill()
            ngd.wait()
        self.unchanged("the machine is as it was")

    # ---- The run. ----

    def rebooted(self):
        print("A restart under load")
        self.all_there("nobody did anything, and the database is back")
        print(f"        {float(read('/proc/uptime').split()[0]):.1f} s after the start of the machine, or sooner")
        self.undisturbed()
        last = run("journalctl", "-b", "-1", "-u", UNITS[2], "-o", "cat", "--no-pager").stdout
        self.ended_whole("the database ended by its own signal", last)
        self.ok.is_so("and the drain ended well", "Deactivated successfully" in last, last)
        self.done("remove --purge", "remove", "--purge", CLUSTER)
        # /run is a new one, and need not have again what it had.
        now = machine()
        self.unchanged("the machine is as it was", [l for l in self.before if l in now or not l.startswith("/run/")])

    def all(self):
        if self.mode == "reboot":
            with open(W + "/before", "w") as f:
                json.dump(self.before, f)
            self.done("an install", *INSTALL)
            self.database()
            self.load()
            print("restarting under load", flush=True)
            run("systemctl", "reboot")
            time.sleep(600)
        elif self.mode == "rebooted":
            self.rebooted()
        elif self.mode == "timed":
            self.timed()
        else:
            for part in (self.requirements, self.killed, self.kept, self.confined, self.drained, self.removed):
                part()
            if self.mode != "short":
                self.timed()
                self.joined()
        if not self.ok.failed:
            shutil.rmtree(W)
        self.ok.end()


if len(sys.argv) not in (3, 4) or sys.argv[3:] not in ([], ["short"], ["timed"], ["reboot"], ["rebooted"]):
    sys.exit("usage: install.sh BIN BUNDLE [short|timed|reboot|rebooted]")
Case(os.path.abspath(sys.argv[1]), sys.argv[2], *(sys.argv[3:] or ["whole"])).all()

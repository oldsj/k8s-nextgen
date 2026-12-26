"""A node's volumes. `volumes.sh` says what of."""
import atexit, hashlib, json, os, re, secrets, shutil, socket, stat, struct, subprocess, sys, threading, time, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import *
from filter import opens

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
CACHE = os.environ.get("CACHE")
POSTGRES = {"Oci": {"repository": "docker.io/library/postgres", "at": {"Tag": "18"}}}
# The same image at two registries, each with the way to an anonymous token. A machine that many share, as
# a hosted one is, can be told by either that it asked too often.
IMAGES = {
    "registry-1.docker.io/library/postgres": "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/postgres:pull",
    "public.ecr.aws/docker/library/postgres": "https://public.ecr.aws/token/?service=public.ecr.aws&scope=repository:docker/library/postgres:pull",
}
F = "/var/lib/nextgen-volumes-test"
GB = 1 << 30
TOOLS = ("vgs", "lvs", "lvcreate", "lvchange", "lvrename", "lvremove", "mkfs.ext4", "mount", "losetup")
WRITES = ("lvcreate", "lvchange", "lvrename", "lvremove", "mkfs.ext4", "mount")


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


def files_of(device):
    found = json.loads(run("losetup", "-J", "-l", "-O", "NAME,BACK-FILE").stdout or "{}").get("loopdevices", [])
    return [l["back-file"] for l in found if l["name"] == device]


def own(device):
    """The device, which is a loop on a file of this script's. Anything else ends the script."""
    files = files_of(device)
    if len(files) != 1 or not files[0].startswith((F + "/", STATE + "/")):
        sys.exit(f"{device} is no disk of this script: {files}")
    return device


class Disks:
    """The script's loop devices, each on a file in its own folder, and its volume groups on them."""

    def __init__(self, again):
        if run("systemd-detect-virt", "--vm").returncode != 0:
            sys.exit("this is no virtual machine: nothing here touches the disks of a real one")
        if os.path.exists(F) != again:
            sys.exit(f"{F}: {'nothing was begun here' if again else 'there already'}")
        os.environ["LVM_SYSTEM_DIR"] = F + "/lvm"
        self.loops, self.groups = [], []
        if not again:
            os.makedirs(F + "/lvm", 0o700)
            os.mkdir(F + "/state", 0o700)
            self.allow()
        atexit.register(self.clean)

    def allow(self, *devices):
        """The only devices that LVM looks at, in this script and in what it starts."""
        accept = ", ".join(f'"a|^{d}$|"' for d in devices)
        with open(F + "/lvm/lvm.conf", "w") as f:
            f.write(f"devices {{\n global_filter = [ {accept + ', ' if accept else ''}\"r|.*|\" ]\n use_devicesfile = 0\n}}\n")

    def new(self, name, size):
        """A loop device on a new file, with nothing in it."""
        with open(f"{F}/{name}", "xb") as f:
            f.truncate(size)
        return self.attach(name)

    def attach(self, name, device=None):
        at = run("losetup", "--show", *([device] if device else ["-f"]), f"{F}/{name}", check=True).stdout.strip() or device
        self.loops.append(at)
        return own(at)

    def group(self, name, *of):
        self.groups.append(name)
        self.allow(*of)

    def detach(self, group, device):
        """Takes the group away, as before a slow disk has come."""
        for d in self.on(group):
            own(d)
        run("vgchange", "-q", "-an", group, check=True)
        run("losetup", "-d", own(device), check=True)

    def on(self, group):
        return run("pvs", "--noheadings", "-o", "pv_name", "-S", f"vg_name={group}").stdout.split()

    def clean(self):
        run("umount", F + "/at")
        for g in self.groups:
            for d in self.on(g):
                own(d)
            run("vgchange", "-q", "-an", g)
        for l in json.loads(run("losetup", "-J", "-l", "-O", "NAME,BACK-FILE").stdout or "{}").get("loopdevices", []):
            if l["back-file"].startswith((F + "/", STATE + "/volumes.img")):
                run("losetup", "-d", l["name"])
        if left_over := [l for l in run("losetup", "-a").stdout.splitlines() if F in l]:
            print(f"left: {left_over}", file=sys.stderr)
        else:
            run("rm", "-rf", "--one-file-system", F)


def content(device):
    h = hashlib.sha256()
    with open(device, "rb") as f:
        while part := f.read(4 * MB):
            h.update(part)
    return h.hexdigest()


class Db:
    """A connection to Postgres, which trusts whoever comes: its simple protocol, and no more."""

    def __init__(self, address):
        self.s = socket.create_connection((address, 5432), 5)
        self.s.settimeout(20)
        self.f = self.s.makefile("rb")
        words = b"user\0postgres\0database\0postgres\0\0"
        self.s.sendall(struct.pack("!ii", 8 + len(words), 196608) + words)
        self.rows()

    def ask(self, text):
        text = text.encode() + b"\0"
        self.s.sendall(b"Q" + struct.pack("!i", 4 + len(text)) + text)
        return self.rows()

    def rows(self):
        rows, wrong = [], None
        while True:
            head = self.f.read(5)
            if len(head) < 5:
                raise OSError("it closed the connection")
            sort, body = head[:1], self.f.read(struct.unpack("!i", head[1:])[0] - 4)
            if sort == b"D":
                rows.append(body[6:].decode())
            elif sort == b"E":
                wrong = body.replace(b"\0", b" ").decode()
            elif sort == b"Z":
                if wrong:
                    raise OSError(wrong)
                return rows

    def close(self):
        self.f.close()
        self.s.close()


class Load(threading.Thread):
    """Writes a row after the other, and keeps the number of each that Postgres has acknowledged: on
    this machine's own disk, synced, if it has to outlive a cut."""

    def __init__(self, address, kept=None, first=0):
        super().__init__(daemon=True)
        self.address, self.acked, self.over, self.n = address, [], False, first
        # The longest time between two that it acknowledged. Whoever asks sets it back first.
        self.longest = 0
        self.kept = open(kept, "a") if kept else None
        self.start()

    def run(self):
        last = time.monotonic()
        while not self.over:
            try:
                db = Db(self.address)
                while not self.over:
                    self.n += 1
                    db.ask(f"insert into kept values ({self.n}, repeat('x', 200))")
                    self.acked.append(self.n)
                    now = time.monotonic()
                    self.longest, last = max(self.longest, now - last), now
                    if self.kept:
                        self.kept.write(f"{self.n}\n")
                        self.kept.flush()
                        os.fsync(self.kept.fileno())
                db.close()
            except OSError:
                time.sleep(0.05)

    def stop(self):
        self.over = True
        self.join()


# Writes a file and syncs it, one opened to sync each write, one through memory, and one with no sync.
SYNCS = r"""
use strict; use Fcntl; use IO::Handle;
my $mark = shift;
my ($read, $mmap, $msync) = `uname -m` =~ /aarch64/ ? (63, 222, 227) : (0, 9, 26);
sub made { sysopen(my $f, "/data/$_[0]", O_RDWR | O_CREAT | ($_[1] // 0)) or die "$_[0]: $!"; $f }
sub put { my ($f, $text) = @_; syswrite($f, $text) == length $text or die "write: $!" }
my $f = made("fsync"); put($f, "fsync $mark"); $f->sync or die "fsync: $!";
my $d = made("dsync", 0x1000); put($d, "dsync $mark");
my $m = made("mapped"); truncate($m, 4096) or die "truncate: $!";
my $at = syscall($mmap, 0, 4096, 3, 1, fileno($m), 0); $at != -1 or die "mmap: $!";
pipe(my $out, my $in) or die; put($in, "mapped $mark");
syscall($read, fileno($out), $at, 4096) > 0 or die "into the memory: $!";
syscall($msync, $at, 4096, 4) == 0 or die "msync: $!";
my $u = made("unsynced"); put($u, "unsynced $mark");
$| = 1; print "written\n"; sleep 1000000;
"""


class Case:
    def __init__(self, programs, mode):
        self.ok = Checks("VOLUMES")
        self.programs, again = programs, mode == "after"
        self.disks = Disks(again)
        self.made = self.group_name = None
        self.node = None

    # ---- What is asked of the node. ----

    def volume(self, name, want="Here", existing=False, size=128 * MB, path=None):
        self.node.items["volume " + name] = {"Volume": {"id": identity("volume " + name), "name": path or "root/shop/" + name, "class": "Pinned", "bytes": size, "existing": existing, "want": want, "from": None}}

    def phase(self, name, *want):
        """Its phase, or whether it is one of these."""
        phase = next((v["phase"] for v in self.node.report["volumes"] if v["volume"] == identity("volume " + name)), None)
        return phase in want if want else phase

    def reason(self, name):
        phase = self.phase(name)
        return next(iter(phase["Failed"]["reason"])) if isinstance(phase, dict) else None

    def put(self, name, volume, script="exec sleep 1000000", image=None, **more):
        self.node.put(name, image or self.image, ["/bin/sh", "-c", script] if isinstance(script, str) else script, **{"mounts": [{"volume": identity("volume " + volume), "path": "/data"}], **more})

    def runs(self, name, seconds=40):
        return self.node.until(f"{name} does not run", lambda: self.node.ready(name), seconds)

    def start(self, name, volume, script="exec sleep 1000000", **more):
        self.put(name, volume, script, **more)
        self.node.set()
        return self.runs(name)

    def says(self, name, what, seconds=20):
        """Waits until its output has this, and gives all of it."""
        has = lambda: (o := self.node.output(self.node.ready(name), {"Byte": 0})[1].decode()) and what in o and o
        return self.node.until(f"{name} does not say {what!r}", has, seconds)

    def gone(self, name):
        self.node.drop(name)
        self.node.set()
        self.node.until(f"{name} does not go", lambda: not self.node.executions(name), 60)

    def as_asked(self, name, *phases, seconds=40):
        self.node.set()
        return self.node.until(f"volume {name} is not {phases}", lambda: self.phase(name, *phases), seconds)

    def known(self, name, **more):
        """Declares it, and has in the store that it was made once its node says so, as the control plane does."""
        self.volume(name, **more)
        self.as_asked(name, "Made")
        self.volume(name, existing=True, **more)

    def next_agent(self, tools=""):
        """Waits for what the next agent says once it has looked at its group."""
        reports = self.node.reports
        self.node.start_agent(tools)
        self.node.until("the next agent does not report", lambda: self.node.reports > reports, 90)

    # ---- What is on the disk. ----

    def lvs(self):
        """Every logical volume of the group, by its name, with its tags."""
        rows = json.loads(run("lvs", "--reportformat", "json", "-o", "lv_name,lv_tags", self.group_name, check=True).stdout)["report"][0]["lv"]
        return {r["lv_name"]: r["lv_tags"].split(",") for r in rows}

    def of(self, name):
        """What is there of one volume: `here`, `aside`, and whether it is still being made."""
        i = identity("volume " + name)
        words = {f"ngv-{i}": "here", f"ngv-aside-{i}": "aside"}
        return [words.get(n, n) + (" unfinished" if "nextgen.being-made" in tags else "") for n, tags in self.lvs().items() if i in n]

    def by_hand(self, *command):
        """An LVM command of the script's, on its own disk."""
        for d in self.disks.on(self.group_name):
            own(d)
        return run(*command, check=True)

    # ---- The parts. ----

    def disk_that_becomes_a_group(self):
        ok, disks = self.ok, self.disks
        print("1. the disk of a volume group")
        make = lambda name, on, *more: run(self.programs + "/ng-agent", "volume-group", "--state", F + "/state", "--group", name, "--on", on, *more)
        in_use = disks.new("in-use", GB)
        run("mkfs.ext4", "-q", own(in_use), check=True)
        os.mkdir(F + "/at")
        # Read-only: the kernel writes to a new file system on its own for a while after a mount, and what
        # the disk holds is compared below.
        run("mount", "-o", "ro", own(in_use), F + "/at", check=True)
        written = disks.new("written", GB)
        with open(own(written), "r+b") as f:
            f.seek(GB // 2 + 12345)
            f.write(b"x")
        wiped = disks.new("wiped", GB)
        run("mkfs.ext4", "-q", "-E", f"offset={MB}", own(wiped), "900M", check=True)
        for what, device, word in ("a byte in its middle", written, "is not zero"), ("a file system and no partition table any more", wiped, "is not zero"), ("a file system that is mounted", in_use, "in use"):
            disks.allow(device)
            os.sync()
            before = content(device)
            done = make(self.name("refused"), device)
            ok.is_so(f"{what}: refused, and it holds what it held", done.returncode != 0 and word in done.stderr and "nothing was written" in done.stderr and content(device) == before, done)
        run("umount", F + "/at", check=True)
        for device in (in_use, written, wiped):
            run("losetup", "-d", own(device), check=True)
        self.device = disks.new("disk", 6 * GB)
        self.group_name = self.name("disk")
        disks.group(self.group_name, self.device)
        done = [make(self.group_name, self.device) for _ in range(2)]
        ok.is_so("an empty one is taken, and asked for again it is there", [d.returncode for d in done] == [0, 0] and "every one of its" in done[0].stdout and "already" in done[1].stdout, done)
        print("        " + done[0].stdout.strip())

    def name(self, what):
        """A group of this run's own."""
        if not hasattr(self, "run"):
            self.run = secrets.token_hex(3)
        return f"ngtest-{what}-{self.run}"

    def made_once(self):
        ok, node = self.ok, self.node
        print("2. made once")
        # As deep as tenants nest, and as long as names are.
        self.volume("kept", path="/".join(["root"] + ["t" * 63] * 64 + ["v" * 63]))
        before = time.monotonic()
        self.as_asked("kept", "Made")
        print(f"        made after {time.monotonic() - before:.1f} s")
        tags = self.lvs()["ngv-" + identity("volume kept")]
        words = dict(t.split("=", 1) for t in tags if "=" in t)
        fs = run("blkid", "-p", "-o", "value", "-s", "UUID", f"/dev/{self.group_name}/ngv-{identity('volume kept')}").stdout.strip()
        ok.is_so("its label names it, its cluster, its tenant and its file system, and no mark is left", words == {
            "nextgen.volume": identity("volume kept"), "nextgen.cluster": "fd00:6e67:b5::/48", "nextgen.name": node.items["volume kept"]["Volume"]["name"], "nextgen.fs": fs} and len(tags) == 4, tags)
        # The control plane goes away before it has heard that, and the agent is another one meanwhile.
        first = f"id -u; echo first >/data/first; sync; echo done; exec sleep 1000000"
        self.put("app", "kept", first, user={"uid": 1000, "gid": 1000})
        node.set()
        time.sleep(3)
        node.kill_agent()
        self.next_agent()
        time.sleep(3)
        ok.is_so("while the store does not know that it was made, nobody is given it, and none fails", self.phase("kept", "Made") and not node.executions("app", "Running") and not node.failure("app"), (node.report["volumes"], node.executions("app")))
        self.volume("kept", existing=True, path=node.items["volume kept"]["Volume"]["name"])
        node.set()
        self.runs("app")
        ok.is_so("whoever it starts as may write it", self.says("app", "done").split() == ["1000", "done"], "")
        node.until("it is not said to be mounted", lambda: self.phase("kept", "Mounted"))
        after = "cat /data/first || echo lost; stat -c %u /data; echo done; exec sleep 1000000"
        before = time.monotonic()
        self.start("app", "kept", after)
        print(f"        the next generation runs {time.monotonic() - before:.1f} s after it was asked for")
        ok.equal("the next generation has it, as another user, with the owner it had", self.says("app", "done").split(), ["first", "1000", "done"])
        node.kill_agent()
        self.next_agent()
        self.gone("app")
        self.start("app", "kept", after)
        ok.is_so("so has one after another agent", "first" in self.says("app", "done"), "")
        self.gone("app")
        self.as_asked("kept", "Made")
        # What a set leaves out by mistake, or a store that was put back from an older copy.
        item = node.items.pop("volume kept")
        node.set()
        node.kill_agent()
        self.next_agent()
        time.sleep(2)
        ok.is_so("a set that does not name it asks nothing: it stays, and is told", self.of("kept") == ["here"] and self.phase("kept", "Made"), (self.lvs(), node.report["volumes"]))
        node.items["volume kept"] = item
        self.as_asked("kept", "Made")
        ok.is_so("its workload is deleted, and it stays, with no mount", self.of("kept") == ["here"] and not [l for l in open("/proc/self/mounts") if RUN + "/volumes" in l], self.of("kept"))

    # ---- How the sandbox reaches it. ----

    def kernel(self, execution):
        """The process that is gVisor's kernel."""
        return next(p for p in self.node.processes(execution) if "boot" in read(f"/proc/{p}/cmdline").split("\0") and read(f"/proc/{p}/comm").strip() != "ng-super")

    def by_the_gofer(self):
        """gVisor's kernel opens nothing of a volume itself (ADR 0013), and what is synced is on the disk."""
        ok = self.ok
        print("   how the sandbox reaches it")
        self.known("reached")
        # At two paths: `runsc` takes one annotation for a source, and refuses two.
        both = [{"volume": identity("volume reached"), "path": p} for p in ("/data", "/more")]
        idle = self.start("reaches", "reached", "exec sleep 1000000", mounts=both)
        kernel, disk = self.kernel(idle), f"/dev/{self.group_name}/ngv-{identity('volume reached')}"
        device = os.stat(disk).st_rdev

        def held():
            """What it holds of the volume, by its kind and name. An `O_PATH` descriptor counts too."""
            found = []
            for n in os.listdir(f"/proc/{kernel}/fd"):
                of = os.stat(f"/proc/{kernel}/fd/{n}")
                if of.st_dev == device:
                    found.append(("folder" if stat.S_ISDIR(of.st_mode) else "file", os.path.basename(os.readlink(f"/proc/{kernel}/fd/{n}"))))
            return found

        users = {int(u) for l in read(f"/proc/{kernel}/status").splitlines() if l.startswith("Uid") for u in l.split()[1:]}
        ok.is_so("gVisor's kernel runs as a user of the instance's own range", all(FIRST_USER <= u < FIRST_USER + 1000 * RANGE for u in users), users)
        ok.equal("calls by which it could open, list, make or remove a file", opens(kernel), [])
        ok.equal("descriptors of the volume it holds, of which the application has opened nothing", held(), [])
        # The gofer hands over a file that the application opens, and the folder that is the mount itself.
        script = "ls /data; mkdir /data/d; ls /data/d; exec 3>/data/d/open; echo x >&3; exec sleep 1000000"
        subprocess.run([RUNSC, "--root", f"{PRIVATE}/x/{idle}", "exec", "--detach", idle, "/bin/sh", "-c", script],
                       check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
        self.node.until("the file is not opened", lambda: ("file", "open") in held(), 10)
        ok.is_so("once it has listed two folders and opened a file: the file, and at most the mount's own folder", {("file", "open")} <= set(held()) <= {("file", "open"), ("folder", "data")}, held())
        ok.equal("calls that are allowed now", opens(kernel), [])
        self.gone("reaches")
        # What was synced each way is on the volume's own device, and what was not is not there yet.
        mark = secrets.token_hex(16)
        self.put("syncs", "reached", ["perl", "-e", SYNCS, mark], image=POSTGRES)
        self.node.set()
        self.runs("syncs", 600)
        self.says("syncs", "written", 60)
        there = subprocess.run(["dd", f"if={disk}", "bs=4M", "iflag=direct", "status=none"], check=True, capture_output=True, timeout=60).stdout
        ok.equal("on the disk", [w for w in ("fsync", "dsync", "mapped", "unsynced") if f"{w} {mark}".encode() in there], ["fsync", "dsync", "mapped"])
        self.gone("syncs")

    # ---- Postgres. ----

    def database(self, **more):
        self.put("db", "pg", (), image=POSTGRES, env=[{"name": "POSTGRES_HOST_AUTH_METHOD", "value": "trust"}], ports=[5432], memory=512 * MB, root_bytes=GB,
                 mounts=[{"volume": identity("volume pg"), "path": "/var/lib/postgresql"}], stop_grace_ms=30000, **more)
        self.node.set()

    def answers(self, seconds=180):
        def ask():
            try:
                db = Db(self.node.address("db"))
                db.ask("create table if not exists kept (n int primary key, x text)")
                return db
            except OSError:
                return None
        return self.node.until("Postgres does not answer", ask, seconds)

    def all_there(self, what, acked):
        db = self.answers()
        rows = set(map(int, db.ask("select n from kept")))
        db.close()
        lost = sorted(set(acked) - rows)
        return self.ok.is_so(f"{what}: {len(acked)} rows acknowledged, and each is there", not lost, f"{len(lost)} are not, from {lost[:5]}")

    def files_are_sound(self):
        """Postgres's own check of every page, once it has ended."""
        self.gone("db")
        self.put("check", "pg", ["sh", "-c", 'exec gosu postgres pg_checksums --check --pgdata "$PGDATA"'], image=POSTGRES, memory=256 * MB,
                 mounts=[{"volume": identity("volume pg"), "path": "/var/lib/postgresql"}], lifecycle="Job")
        self.node.set()
        end = self.node.until("the check does not end", lambda: self.node.ends_of("check"), 120)[-1]
        said = bytes.fromhex(end["last_output"]).decode()
        self.ok.is_so("Postgres's own check of its files is clean", end["exit"] == {"Code": 0} and re.search(r"Bad checksums:\s+0", said), said)
        print("        " + ", ".join(l.strip() for l in said.splitlines() if "scanned" in l or "Bad" in l))
        self.gone("check")

    def postgres(self):
        node = self.node
        print("3. Postgres under load, through ten kills")
        self.known("pg", size=GB)
        self.database()
        self.answers(600).close()
        load = Load(node.address("db"))

        def killed(boot):
            """The sandbox's kernel, or all there is of the instance."""
            e, ended = self.runs("db", 180), len(node.ends_of("db"))
            if boot:
                os.kill(self.kernel(e), signal.SIGKILL)
            else:
                with open(f"{SLICE}/i-{e}/cgroup.kill", "w") as f:
                    f.write("1")
            node.until("its end is not told", lambda: len(node.ends_of("db")) > ended, 60)
            self.database()

        for n in range(10):
            # Under load for a while, another length each time.
            count = len(load.acked)
            node.until("nothing is written", lambda: len(load.acked) > count + 50 + 37 * n, 120)
            if n % 3 == 1:
                node.kill_agent()
                self.next_agent()
            else:
                killed(n % 3 == 2)
            self.all_there(f"kill {n + 1}, of {('the instance', 'the agent', 'the kernel of its sandbox')[n % 3]}", list(load.acked))
        load.stop()
        self.all_there("in the end", load.acked)
        self.files_are_sound()

    # ---- The agent killed at each tool. ----

    def tools(self):
        """Programs in the place of what the agent runs, which kill it at a call that is named before."""
        self.calls, self.at, folder = W + "/tool-calls", W + "/kill-at", W + "/tools"
        os.mkdir(folder)
        for tool in TOOLS:
            real = shutil.which(tool)
            with open(f"{folder}/{tool}", "w") as f:
                f.write(f'''#!/bin/sh
of=$PPID
[ "$(cat /proc/$of/comm)" != timeout ] || of=$(cut -d" " -f4 /proc/$of/stat)
exec 9>>{self.calls}
flock 9
echo {tool} >&9
n=$(wc -l <{self.calls})
read at how <{self.at}
exec 9>&-
if [ "$n" = "$at" ]; then
    kill -KILL $of
    [ "$how" = during ] || exit 1
    sleep 0.3
fi
exec {real} "$@"
''')
            os.chmod(f"{folder}/{tool}", 0o755)
        self.arm(0)
        return folder

    def arm(self, at, how="before"):
        with open(self.at, "w") as f:
            f.write(f"{at} {how}\n")
        open(self.calls, "w").close()

    def killed_at_each(self, what, prepare, order, done, right):
        """Orders the same again and again, and kills the agent at its first tool, at its second and so on,
        until it comes to an end without; then once more while each tool runs that writes."""
        node, wrong, ran = self.node, [], []

        def once(at, how):
            prepare()
            time.sleep(0.3)
            self.arm(at, how)
            order()
            node.until(f"{what}, killed at tool {at}: neither done nor killed", lambda: node.agent.poll() is not None or done(), 90)
            ran[:] = read(self.calls).split()
            # The report that says it is done may come before the last look.
            time.sleep(0.3 if node.agent.poll() is None else 0)
            killed = node.agent.poll() is not None
            self.arm(0)
            if killed:
                node.agent.wait()
                self.next_agent(self.folder)
                node.until(f"{what}, killed at tool {at} ({ran[-1]}): not done by the next agent", done, 90)
            seen = right()
            if seen is not None:
                wrong.append((at, how, ran[-1], seen))
            return killed

        at = 1
        while once(at, "before"):
            at += 1
        writes = [n + 1 for n, tool in enumerate(ran) if tool in WRITES]
        during = sum(once(n, "during") for n in writes)
        return self.ok.is_so(f"{what}: killed before each of {at - 1} tools, and during {during} that write", at > 3 and not wrong, wrong)

    def kills(self):
        node, one = self.node, {}
        print("4. the agent killed at each of its tools")
        self.folder = self.tools()
        node.kill_agent()
        self.next_agent(self.folder)
        look = "[ -e /data/full ] && echo full || echo EMPTY; date >/data/full; sync; echo done; exec sleep 1000000"

        def is_one(name, *state):
            """None, or what is wrong: there is one of it, in this state."""
            return None if (seen := self.of(name)) == list(state) else seen

        def new():
            one["n"] = one.get("n", 0) + 1
            one["name"] = f"new-{one['n']}"

        def make():
            self.volume(one["name"], size=64 * MB)
            node.set()

        def away(name):
            """Out of the way, and out of the set."""
            self.volume(name, "Aside", True)
            self.as_asked(name, "Aside", "Gone")
            self.volume(name, "Gone", True)
            self.as_asked(name, "Gone")
            node.drop("volume " + name)

        self.killed_at_each("a making", new, make, lambda: self.phase(one["name"], "Made"), lambda: is_one(one["name"], "here"))
        for n in range(1, one["n"] + 1):
            away(f"new-{n}")

        self.known("full", size=64 * MB)
        self.start("reader", "full", "echo full >/data/full; sync; echo done; exec sleep 1000000")
        self.says("reader", "done")
        kept = lambda: is_one("full", "here") or (None if "EMPTY" not in self.says("reader", "done") else "it is empty")
        self.killed_at_each("a mount", lambda: self.gone("reader"), lambda: (self.put("reader", "full", look), node.set()), lambda: node.ready("reader"), kept)
        self.killed_at_each("a new generation", lambda: None, lambda: (self.put("reader", "full", look), node.set()), lambda: node.ready("reader") and len(node.executions("reader")) == 1, kept)
        self.gone("reader")
        there = lambda want: (self.volume("full", want, True), self.as_asked("full", "Made" if want == "Here" else want))
        ask = lambda want: (self.volume("full", want, True), node.set())
        self.killed_at_each("a setting aside", lambda: there("Here"), lambda: ask("Aside"), lambda: self.phase("full", "Aside"), lambda: is_one("full", "aside"))
        self.killed_at_each("a taking back", lambda: there("Aside"), lambda: ask("Here"), lambda: self.phase("full", "Made"), lambda: is_one("full", "here"))
        self.start("reader", "full", look)
        self.ok.is_so("it holds what it held", "EMPTY" not in self.says("reader", "done"))
        self.gone("reader")

        def aside():
            new()
            self.volume(one["name"], size=64 * MB)
            self.as_asked(one["name"], "Made")
            self.volume(one["name"], "Aside", True)
            self.as_asked(one["name"], "Aside")
        self.killed_at_each("a removal", aside, lambda: (self.volume(one["name"], "Gone", True), node.set()), lambda: self.phase(one["name"], "Gone"), lambda: is_one(one["name"]))
        for name in [n for n in node.items if n.startswith("volume new-")]:
            node.drop(name)
        self.ok.is_so("no other volume was touched", self.of("kept") == ["here"] and self.of("pg") in (["here"], []) and self.of("full") == ["here"], self.lvs())
        node.kill_agent()
        self.next_agent()

    # ---- One writer. ----

    def one_writer(self):
        ok, node = self.ok, self.node
        print("5. one writer")
        for name in ("shared", "apart"):
            self.known(name, size=64 * MB)
        writes = "while :; do echo $$ >>/data/log; sleep 0.1; done"
        device = f"/dev/{self.group_name}/ngv-{identity('volume shared')}"

        # A process that has the file system of its sandbox still, when all of the sandbox is over. What
        # gVisor's own processes have, they have in such a namespace, and `umount` sees nothing of it.
        first = self.start("writer", "shared", writes)
        number = "%d:%d" % (os.major(os.stat(device).st_rdev), os.minor(os.stat(device).st_rdev))
        inside = [(p, l.split()[4]) for p in node.processes(first) for l in read(f"/proc/{p}/mountinfo").splitlines() if l.split()[2] == number]
        ok.is_so("the sandbox has it in a mount namespace of its own", len(inside) > 0, node.processes(first))
        pid, at = inside[0]
        late = subprocess.Popen([sys.executable, "-I", "-c", f"""
import os, time
f = os.open("/proc/{pid}/root{at}/log", os.O_WRONLY | os.O_APPEND)
print("here", flush=True)
while True:
    os.write(f, b"late\\n")
    os.fsync(f)
    time.sleep(0.05)
"""], stdout=subprocess.PIPE, text=True)
        node.held.append(late)
        ok.equal("another process writes there", late.stdout.readline().strip(), "here")
        self.put("writer", "shared", writes)
        self.put("other", "shared", writes)
        self.put("third", "apart", writes)
        node.set()
        self.runs("third")
        ok.is_so("a third, with a volume of its own, starts", True)
        node.until("the volume is not said to be held", lambda: self.reason("shared") == "VolumeHeld", 40)
        time.sleep(3)
        own_mount = [l for l in open("/proc/self/mounts") if RUN + "/volumes/" + identity("volume shared") in l]
        ok.is_so("while it writes, neither the next generation nor another workload starts, and nothing is mounted", late.poll() is None and not node.ready("writer") and not node.ready("other") and not own_mount, (node.executions("writer"), node.executions("other"), own_mount))
        self.volume("shared", "Aside", True, size=64 * MB)
        node.set()
        time.sleep(2)
        ok.equal("nor is it set aside when it is deleted", self.of("shared"), ["here"])
        self.volume("shared", "Here", True, size=64 * MB)
        node.drop("other")
        node.set()
        node.let_go()
        self.runs("writer", 90)
        ok.is_so("once that has gone, the next generation starts", True)

        # An execution of which something stays. Its record says what it had, until it says nothing.
        hold = lambda e: node.held.append(os.open(f"{STATE}/x/{e}/f", os.O_RDONLY | os.O_DIRECTORY))
        first = node.ready("writer")
        hold(first)
        self.put("writer", "shared", writes)
        self.put("other", "shared", writes)
        node.set()
        node.until("the volume is not said to be held", lambda: self.reason("shared") == "VolumeHeld", 60)
        ok.is_so("one that cannot be given back holds its volume, for its own workload and for another", not node.ready("writer") and not node.ready("other") and node.ready("third"), node.report["executions"])
        node.kill_agent()
        with open(f"{STATE}/x/{first}/record", "w") as f:
            f.write("{}")
        self.next_agent()
        ok.is_so("one whose record says nothing holds every volume but those that others have", node.until("no phase", lambda: self.reason("shared") == "VolumeHeld" and self.reason("kept") == "VolumeHeld" and self.phase("apart", "Mounted"), 30), node.report["volumes"])
        node.drop("other")
        node.set()
        node.let_go()
        self.runs("writer", 120)
        ok.is_so("once it is let go, all goes on", node.until("they stay held", lambda: self.phase("kept", "Made") and self.phase("shared", "Mounted"), 60))

    def an_image_that_is_not_there(self):
        node = self.node
        print("6. a start that is sure to fail")
        before = node.ready("writer")
        self.put("writer", "shared", "exec sleep 1000000", image="9" * 64)
        node.set()
        node.until("no failure is told", lambda: node.failure("writer"), 60)
        time.sleep(2)
        self.ok.is_so("the older generation goes on", before in [e["id"] for e in node.executions("writer", "Running")], node.executions("writer"))
        for name in ("writer", "third"):
            self.gone(name)

    def not_ours(self):
        ok, node, g = self.ok, self.node, self.group_name
        print("7. what is not touched")
        theirs = "ngv-" + identity("another store's")
        self.by_hand("lvcreate", "-q", "-y", "-L", "64M", "-n", theirs, *[w for t in (f"nextgen.volume={identity(chr(97))}", "nextgen.cluster=fd99::/48", "nextgen.name=root/shop/taken", "nextgen.fs=1") for w in ("--addtag", t)], g)
        bare = "ngv-" + identity("volume bare")
        self.by_hand("lvcreate", "-q", "-y", "-L", "64M", "-n", bare, g)
        for name in (theirs, bare):
            for d in self.disks.on(g):
                own(d)
            with open(f"/dev/{g}/{name}", "r+b") as f:
                f.write(b"what somebody keeps" * 1000)
        os.sync()
        before = {n: content(f"/dev/{g}/{n}") for n in (theirs, bare)}
        self.volume("taken", size=64 * MB)
        self.volume("bare", size=64 * MB)
        self.volume("large", size=64 * GB)
        node.set()
        node.until("no reason is told", lambda: self.reason("taken") and self.reason("bare") and self.reason("large"), 40)
        ok.equal("another store's volume of the name, one of its name with no label, and no room", (self.reason("taken"), self.reason("bare"), self.reason("large")), ("VolumeForeign", "VolumeForeign", "VolumeNoRoom"))
        room = self.phase("large")["Failed"]["reason"]["VolumeNoRoom"]
        ok.is_so("with the figures", room["need"] == 64 * GB and 0 < room["free"] < 6 * GB, room)
        self.volume("bare", "Aside", True)
        node.set()
        time.sleep(2)
        self.volume("bare", "Gone", True)
        node.set()
        time.sleep(2)
        ok.is_so("both hold what they held, also once a deleted one is asked for", {n: content(f"/dev/{g}/{n}") for n in (theirs, bare)} == before and not self.of("taken") and not self.of("large"), self.lvs())
        node.drop("volume taken", "volume bare", "volume large")
        node.set()

        # The kernel finds an error, as of a disk that goes bad.
        self.known("ill", size=64 * MB)
        self.start("patient", "ill", "echo here >/data/first; sync; echo done; exec sleep 1000000")
        self.says("patient", "done")
        name = os.path.basename(os.path.realpath(f"/dev/{g}/ngv-{identity('volume ill')}"))
        with open(f"/sys/fs/ext4/{name}/trigger_fs_error", "w") as f:
            f.write("the script's own")
        node.until("a file system with an error is not told", lambda: self.reason("ill") == "VolumeFailed", 30)
        self.gone("patient")
        self.put("patient", "ill")
        node.set()
        fault = node.until("nothing is said of it", lambda: node.failure("patient"), 40)
        ok.is_so("one that has failed is said to have, starts nothing, and nobody repairs it", "VolumeFailed" in fault["reason"] and "clean with errors" in run("dumpe2fs", "-h", f"/dev/{g}/ngv-{identity('volume ill')}").stdout, fault)
        node.drop("patient", "volume ill")
        node.set()

        # One that is here with another file system than was made for it, or with none that is known.
        self.known("other", size=64 * MB)
        node.set()
        device = f"/dev/{g}/ngv-{identity('volume other')}"
        for what, command in ("another file system", ("mkfs.ext4", "-q", "-F", device)), ("no file system", ("dd", "if=/dev/zero", f"of={device}", "bs=64K", "count=1", "conv=fsync", "status=none")):
            self.by_hand(*command)
            before = content(device)
            self.put("patient", "other")
            node.set()
            fault = node.until("nothing is said of it", lambda: node.failure("patient"), 40)
            # Also for a store that asks for a new one in its place.
            self.volume("other", size=64 * MB)
            node.set()
            time.sleep(2)
            ok.is_so(f"one with {what} has failed and is not missing, and nothing is made in its place", "VolumeFailed" in fault["reason"] and self.reason("other") == "VolumeFailed" and self.of("other") == ["here"] and content(device) == before, (fault, self.phase("other")))
            self.volume("other", existing=True, size=64 * MB)
            self.gone("patient")
        node.drop("volume other")
        node.set()

    def late_group(self):
        ok, node = self.ok, self.node
        print("8. a group that comes late")
        self.volume("full", "Aside", True, size=64 * MB)
        self.as_asked("full", "Aside")
        node.until("the room is not told", lambda: node.facts and node.facts["group"], 20)
        rows = self.of("full"), self.of("kept")
        node.kill_agent()
        self.disks.detach(self.group_name, self.device)
        self.next_agent()
        self.put("app", "kept", "cat /data/first; echo done; exec sleep 1000000")
        node.set()
        seen = set()
        until = time.monotonic() + 6
        while time.monotonic() < until:
            seen |= {json.dumps(v["phase"]) for v in node.report["volumes"]}
            time.sleep(0.05)
        ok.is_so("meanwhile nothing is said to be missing or gone, also of one that is set aside, and nothing starts or fails", seen == {'"NotReady"'} and {e["phase"] for e in node.executions("app")} <= {"Fetching"} and len(node.report["volumes"]) >= 2, (seen, node.executions("app")))
        self.disks.attach("disk", self.device)
        self.runs("app", 90)
        ok.is_so("then it runs, with its data", "first" in self.says("app", "done"))
        node.until("the volumes are not as they were", lambda: self.phase("full", "Aside") and self.phase("kept", "Mounted"), 60)
        ok.equal("and each volume is what it was", (self.of("full"), self.of("kept")), rows)
        node.until("the room is not told again", lambda: node.facts and node.facts["group"], 20)
        self.gone("app")

    def group_on_a_file(self):
        ok, node = self.ok, self.node
        print("9. a group on a file")
        node.kill_agent()
        node.items.clear()
        name = self.name("file")
        # The loop device that the agent will take is the first that is free: LVM is told of it alone.
        device = run("losetup", "-f").stdout.strip()
        self.disks.group(name, self.device, device)
        make = lambda size: run(self.programs + "/ng-agent", "volume-group", "--state", STATE, "--group", name, "--on", f"file:{size}")
        free = os.statvfs(STATE)
        too_large = make(f"{free.f_bavail * free.f_frsize // GB}GiB")
        ok.is_so("one that would leave the node no room is refused, and leaves nothing", too_large.returncode != 0 and not os.path.exists(STATE + "/volumes.img"), too_large)
        done = [make("2GiB"), make("2GiB")]
        size = os.stat(STATE + "/volumes.img")
        ok.is_so("it is made, with every block taken, and asked for again it is there", [d.returncode for d in done] == [0, 0] and "already" in done[1].stdout and size.st_blocks * 512 >= size.st_size == 2 * GB, done)
        own(device)
        self.group_name = name
        node.more = ["--group", name]
        self.next_agent()
        self.known("in-file", size=256 * MB)
        self.start("app", "in-file", "echo first >/data/first; sync; echo done; exec sleep 1000000")
        self.says("app", "done")
        ok.is_so("nothing that was reserved is given back", os.stat(STATE + "/volumes.img").st_blocks * 512 >= 2 * GB)

    def after_a_boot(self):
        """The same group with an agent that finds it on no disk, as after a boot."""
        self.gone("app")
        self.node.kill_agent()
        self.disks.detach(self.group_name, run("losetup", "-n", "-O", "NAME", "-j", STATE + "/volumes.img").stdout.strip())
        self.next_agent()
        self.start("app", "in-file", "cat /data/first; echo done; exec sleep 1000000")
        self.ok.is_so("an agent that starts attaches it itself", "first" in self.says("app", "done"))

    def nothing_left(self):
        node = self.node
        node.items.clear()
        node.set()
        node.until("something is left", lambda: not node.executions("app") and not [l for l in left() if "volumes.img" not in l], 60)
        self.ok.equal("nothing is mounted, and nothing runs", [l for l in left() if "volumes.img" not in l], [])

    # ---- A cut of the power, by the machine itself. ----

    def cut(self, **state):
        """Ends this machine at once, under load. What is written to its disk by then is on a virtual
        one: a real drive that loses its cache is not shown."""
        with open(F + "/cut.json", "w") as f:
            json.dump(state | {"run": self.run, "group": self.group_name, "items": self.node.items}, f)
            f.flush()
            os.fsync(f.fileno())
        os.sync()
        load = Load(self.node.address("db"), F + "/acked", first=state["first"])
        self.node.until("nothing is written", lambda: len(load.acked) > 500, 120)
        print("the power is cut now: when the machine is up again, `volumes.sh BIN after`", flush=True)
        with open("/proc/sys/kernel/sysrq", "w") as f:
            f.write("1")
        with open("/proc/sysrq-trigger", "w") as f:
            f.write("b")
        time.sleep(60)

    def begin(self, group=None):
        self.node = Node(self.programs, RUNSC, images=CACHE and CACHE + "/images", arguments=["--group", self.group_name])
        self.image = busybox_image(self.node)

    def main(self, mode):
        print(f"volumes: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}, {run('lvs', '--version').stdout.splitlines()[0].strip()}")
        if mode == "after":
            return self.after()
        self.disk_that_becomes_a_group()
        self.begin()
        if mode == "cut":
            self.known("pg", size=GB)
            self.database()
            self.answers(600).close()
            self.volume("aside", "Here", size=64 * MB)
            self.as_asked("aside", "Made")
            self.volume("aside", "Aside", True)
            self.as_asked("aside", "Aside")
            self.cut(first=0, times=1)
        self.made_once()
        self.by_the_gofer()
        self.postgres()
        self.kills()
        self.one_writer()
        self.an_image_that_is_not_there()
        self.not_ours()
        self.late_group()
        self.group_on_a_file()
        self.after_a_boot()
        self.nothing_left()
        self.ok.end()

    def after(self):
        """What the cut left, with the disk of the group attached some time after the agent has started."""
        with open(F + "/cut.json") as f:
            was = json.load(f)
        self.run, self.group_name = was["run"], was["group"]
        self.device = run("losetup", "-f").stdout.strip()
        self.disks.group(self.group_name, self.device)
        self.node = node = Node(self.programs, RUNSC, arguments=["--group", self.group_name], again=True)
        self.image = None
        node.items = was["items"]
        node.set()
        # The machine has started anew, so what ran has ended: the next generation is the control plane's.
        node.until("the end is not told", lambda: node.ends_of("db"), 60)
        self.database()
        acked = [int(n) for n in read(F + "/acked").split("\n")[:-1] if n]
        print(f"cut {was['times']}: {len(acked)} rows were acknowledged before it")
        on_file = was["times"] == 2
        if not on_file:
            seen, until = set(), time.monotonic() + 8
            while time.monotonic() < until:
                seen |= {json.dumps(v["phase"]) for v in node.report["volumes"]}
                time.sleep(0.05)
            self.ok.is_so("until the disk is there, nothing is missing, gone or started", seen == {'"NotReady"'} and not node.ready("db"), (seen, node.report))
            self.disks.attach("disk", self.device)
        self.all_there("after the cut", acked)
        node.until("the volumes are not as they were", lambda: self.phase("pg", "Mounted") and (on_file or self.phase("aside", "Aside")), 60)
        if on_file:
            own(self.device)
            self.ok.is_so("the agent attached the file of its group itself", self.disks.on(self.group_name) == [self.device])
            self.files_are_sound()
            self.ok.end()
        self.files_are_sound()
        # Once more, with the group on a file, which the agent has to attach.
        node.kill_agent()
        node.items.clear()
        name, device = self.name("file"), run("losetup", "-f").stdout.strip()
        self.disks.group(name, device)
        made = run(self.programs + "/ng-agent", "volume-group", "--state", STATE, "--group", name, "--on", "file:3GiB")
        self.ok.is_so("a group on a file", made.returncode == 0, made)
        self.group_name, node.more = name, ["--group", name]
        if self.ok.failed:
            self.ok.end()
        os.remove(F + "/acked")
        self.next_agent()
        self.known("pg", size=GB)
        self.database()
        self.answers(600).close()
        self.cut(first=0, times=2)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3) or sys.argv[2:] not in ([], ["cut"], ["after"]):
        sys.exit("usage: volumes.sh BIN [cut|after]")
    MODE = sys.argv[2] if len(sys.argv) == 3 else ""
    Case(sys.argv[1], MODE).main(MODE)

"""Runs of backups on a node. `backups.sh` says what of."""
import base64, hashlib, http.client, http.server, json, os, re, secrets, signal, ssl, stat, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import *
from filter import allows, filters
from volumes import Case, Db, Disks, F, GB, POSTGRES, RUNSC, own

TENANT = "7e" * 16
USER = "nodes@home"
PASSWORD = secrets.token_hex(8) + "/%@ü"
KEYS = {}

# n into the database, then into the file, each synced. The time is taken after the first and before the
# second, so the number before is on both disks by then.
WRITER = r"""
use strict; use IPC::Open2; use IO::Handle; use Time::HiRes qw(time sleep);
my $n = 0;
if (open(my $f, "<", "/data/numbers")) { while (<$f>) { $n = $1 if /^(\d+) / } }
open(my $f, ">>", "/data/numbers") or die "open: $!";
my ($out, $in);
for (1 .. 300) {
  open2($out, $in, "psql -h db -U postgres -qAt -v ON_ERROR_STOP=1 2>&1");
  print $in "set client_min_messages = error; create table if not exists kept (n int primary key, x text); select 'ready';\n"; $in->flush;
  my $said = <$out> // ""; last if $said =~ /ready/; close $in; close $out; sleep 0.2;
}
while (1) {
  $n++;
  print $in "insert into kept values ($n, repeat('x', 200)) on conflict do nothing; select $n;\n"; $in->flush;
  my $got = <$out> // "nothing"; chomp $got; $got eq $n or die "the database says $got and not $n";
  printf $f "%d %d\n", $n, time() * 1000; $f->flush or die "write: $!"; $f->sync or die "fsync: $!";
  sleep 0.005;
}
"""


class Target:
    """`rest-server` behind a proxy of the script's, which has the TLS."""
    ADDRESS, BEHIND = ("127.0.0.1", 27812), ("127.0.0.1", 27811)

    def __init__(self, programs):
        self.folder, self.lose, self.hold, self.sending = F + "/target", False, None, threading.Event()
        # What a restore reads: the repositories whose packs are gone, and as `hold` for the rest.
        self.lost, self.read_hold, self.reading, self.first = set(), None, threading.Event(), 0
        os.mkdir(self.folder, 0o700)
        sha = base64.b64encode(hashlib.sha1(PASSWORD.encode()).digest()).decode()
        with open(F + "/htpasswd", "w") as f:
            f.write(f"{USER}:{{SHA}}{sha}\n")
        new = ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "2"]
        run(*new, "-subj", "/CN=an authority of a test", "-keyout", F + "/ca.key", "-out", F + "/ca.pem", check=True)
        run(*new, "-subj", "/CN=target", "-CA", F + "/ca.pem", "-CAkey", F + "/ca.key", "-addext", "subjectAltName=IP:127.0.0.1",
            "-addext", "basicConstraints=critical,CA:FALSE", "-keyout", F + "/target.key", "-out", F + "/target.pem", check=True)
        self.server = subprocess.Popen([programs + "/rest-server", "--path", self.folder, "--listen", "%s:%d" % self.BEHIND, "--append-only", "--htpasswd-file", F + "/htpasswd"],
                                       stdout=open(F + "/target.log", "w"), stderr=subprocess.STDOUT)
        atexit.register(self.end)
        target = self

        class Proxy(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def pass_on(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if self.command == "POST" and "/data/" in self.path:
                    if target.hold:
                        target.sending.set()
                        target.hold.wait()
                    if target.lose:
                        target.lose = False
                        return self.answer(200, [], b"")
                if self.command == "GET" and "/data/" in self.path and not self.path.endswith("/"):
                    if any(repository in self.path for repository in target.lost):
                        return self.answer(404, [], b"")
                    target.first -= 1
                    if (hold := target.read_hold) and target.first < 0:
                        target.reading.set()
                        hold.wait()
                try:
                    c = http.client.HTTPConnection(*target.BEHIND, timeout=60)
                    c.request(self.command, self.path, body, {k: v for k, v in self.headers.items() if k.lower() in ("authorization", "range", "accept", "content-type")})
                    r = c.getresponse()
                    self.answer(r.status, r.getheaders(), r.read(), r.getheader("Content-Length"))
                    c.close()
                except OSError:
                    self.close_connection = True

            def answer(self, status, headers, body, length=None):
                try:
                    self.send_response(status)
                    for k, v in headers:
                        if k.lower() in ("content-type", "content-range", "www-authenticate"):
                            self.send_header(k, v)
                    self.send_header("Content-Length", length if self.command == "HEAD" and length else str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                except OSError:
                    self.close_connection = True

            do_GET = do_HEAD = do_POST = do_DELETE = pass_on

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True

            def handle_error(self, *_):
                pass  # a client that was killed

        self.proxy = Server(self.ADDRESS, Proxy)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(F + "/target.pem", F + "/target.key")
        self.proxy.socket = context.wrap_socket(self.proxy.socket, server_side=True, do_handshake_on_connect=False)
        threading.Thread(target=self.proxy.serve_forever, daemon=True).start()

    def holds(self):
        """From now on what is sent does not arrive, until `lets_go`."""
        self.sending.clear()
        self.hold = threading.Event()

    def lets_go(self):
        hold, self.hold = self.hold, None
        hold.set()

    def holds_reads(self, first=0):
        """From now on no pack is given but so many first ones, until `lets_read`."""
        self.reading.clear()
        self.first, self.read_hold = first, threading.Event()

    def lets_read(self):
        hold, self.read_hold = self.read_hold, None
        hold.set()

    def end(self):
        if self.hold:
            self.lets_go()
        if self.read_hold:
            self.lets_read()
        self.proxy.shutdown()
        self.server.kill()
        self.server.wait()

    def content(self):
        return sorted(os.path.join(at, f) for at, _, files in os.walk(self.folder) for f in files)


def repository(volume, of=""):
    return f"{TENANT}-{identity('repository ' + volume + of)}"


def key(name):
    return KEYS.setdefault(name, secrets.token_hex(32))


class Backups(Case):
    def __init__(self, programs):
        super().__init__(programs, "")
        self.ok = Checks("BACKUPS")
        self.runs_made, self.newest, self.peak, self.over = 0, {}, {}, False

    # ---- Runs. ----

    def order(self, *volumes, newest=None, of="", read=(1, 1)):
        """A run as the control plane orders it. `of`: another repository than the volume's own. Its name."""
        self.runs_made += 1
        name = f"run {self.runs_made}"
        newest = self.newest if newest is None else newest
        members = [{"volume": identity("volume " + v), "repository": repository(v, of), "key": key(repository(v, of)), "newest": newest.get(v) if not of else None,
                    "read": {"n": read[0], "of": read[1]}} for v in volumes]
        target = {"address": "https://%s:%d/" % Target.ADDRESS, "user": USER, "password": PASSWORD.encode().hex(), "ca": read_whole(F + "/ca.pem")}
        self.node.items[name] = {"Backup": {"run": identity(name), "tenant": TENANT, "ordered_at_ms": int(time.time() * 1000), "target": target, "members": members}}
        self.node.set()
        return name

    def state(self, name):
        return next((b["phase"] for b in self.node.report.get("backups", []) if b["run"] == identity(name)), None)

    def ended(self, name, seconds=120):
        """How it ended: a word for all of it, or how each volume did. The store has it then, and asks no more."""
        phase = self.node.until(f"{name} does not end", lambda: isinstance(self.state(name), dict) and self.state(name), seconds)
        self.last = self.node.items[name]["Backup"]["ordered_at_ms"], phase
        self.node.drop(name)
        self.node.set()
        if "Failed" in phase:
            return word(phase["Failed"])
        names = {identity("volume " + v): v for v in ("pg", "files")}
        ends = {names[m["volume"]]: m["end"] for m in phase["Ended"]["members"]}
        self.good = {v: e["Good"] for v, e in ends.items() if "Good" in e}
        return {v: "good" if "Good" in e else word(e["Failed"]) for v, e in ends.items()}

    def backed_up(self, what, *volumes, **more):
        """A run that is good, which the next one goes on from."""
        name = self.order(*volumes, **more)
        got = self.ended(name)
        if self.ok.equal(what, got, {v: "good" for v in volumes}):
            self.newest |= {v: g["backup"] for v, g in self.good.items()}
        else:
            print("\n".join(read(W + "/agent.log").splitlines()[-12:]))

    def restic(self, volume, *arguments):
        address = "rest:https://" + USER.replace("@", "%40") + ":" + "".join(f"%{b:02x}" for b in PASSWORD.encode()) + "@%s:%d/" % Target.ADDRESS + repository(volume) + "/"
        env = os.environ | {"RESTIC_REPOSITORY": address, "RESTIC_PASSWORD": key(repository(volume)), "RESTIC_CACHE_DIR": F + "/cache"}
        return run(self.programs + "/restic", "--cacert", F + "/ca.pem", *arguments, env=env, check=True)

    def watch(self):
        """The most memory that a restic of the agent's took, by what it did."""
        while not self.over:
            pids = read(SLICE + "/restic/cgroup.procs").split()
            words = read(f"/proc/{pids[0]}/cmdline").split("\0") if pids else []
            if words[:1] == ["/restic"] and (peak := read(SLICE + "/restic/memory.peak").strip()):
                self.peak[words[1]] = max(self.peak.get(words[1], 0), int(peak))
            time.sleep(0.01)

    # ---- The two workloads. ----

    def numbers(self, path=None):
        """The numbers in the file, each with its time in milliseconds."""
        text = read(path or f"{RUN}/volumes/{identity('volume files')}/data/numbers")
        return [tuple(map(int, l.split())) for l in text.split("\n")[:-1]]

    def workloads(self):
        self.database()
        self.answers(600).close()
        self.put("app", "files", ["perl", "-e", WRITER], image=POSTGRES, memory=256 * MB)
        self.node.call("app", "db", 5432)
        self.node.set()
        self.runs("app", 60)
        self.goes_on("the writer does not write", 60)

    def goes_on(self, what, seconds=30):
        count = len(self.numbers())
        its = lambda: [e for e in self.node.ends_of("app") if e["generation"] == self.node.items["app"]["Instance"]["generation"]]
        self.node.until(what, lambda: len(self.numbers()) > count + 5 or its(), seconds)
        if ends := its():
            sys.exit(f"the writer has ended: {ends[-1]['exit']} {bytes.fromhex(ends[-1]['last_output']).decode(errors='replace')}")

    # ---- What the kernel has. ----

    def suspended(self):
        """Every device that is suspended or has a table that waits, and every snapshot."""
        rows = [l.split() for l in run("dmsetup", "info", "-c", "--noheadings", "--separator", " ", "-o", "name,attr").stdout.splitlines()]
        return [r for r in rows if len(r) == 2 and ("s" in r[1] or "I" in r[1])]

    def left_of_a_run(self):
        devices = [n for n in run("dmsetup", "ls").stdout.split() if "ngsnap" in n or n.endswith("-real")]
        units = [l.split()[0] for l in run("systemctl", "list-units", "--all", "--plain", "--no-legend", "nextgen-thaw-*").stdout.splitlines()]
        return self.suspended() + devices + units + [n for n in self.lvs() if n.startswith("ngsnap-")] + [l.split()[1] for l in open("/proc/self/mounts") if RUN + "/snapshots" in l]

    # ---- The parts. ----

    def one_run(self):
        ok, node = self.ok, self.node
        print("1. a run of two volumes")
        self.goes_on("the writer does not write")
        self.backed_up("both are good", "pg", "files")
        ordered, phase = self.last
        ended, good = phase["Ended"], self.good
        print(f"        held still for {ended['frozen_ms']} ms; " + ", ".join(f"{v}: {g['bytes'] // MB} MiB, {g['sent'] // MB} of them sent" for v, g in good.items()))
        self.goes_on("the writer does not go on")
        live, instant = self.numbers(), ordered + ended["after_ms"]
        ok.equal("the run is told to nobody who does not ask, and its record is gone", node.until("a record stays", lambda: not os.listdir(STATE + "/backup/runs") and "gone", 10), "gone")
        for v in good:
            self.restic(v, "restore", good[v]["backup"], "--target", f"{F}/restored-{v}")
        file = [n for n, _ in self.numbers(F + "/restored-files/data/numbers")]
        # The database is put on a new volume, and started there.
        self.known("back", size=GB)
        at, disk = F + "/at", f"/dev/{self.group_name}/ngv-{identity('volume back')}"
        os.makedirs(at, exist_ok=True)
        run("mount", disk, at, check=True)
        run("cp", "-a", F + "/restored-pg/data/.", at + "/data/", check=True)
        run("umount", at, check=True)
        node.put("db2", POSTGRES, (), env=[{"name": "POSTGRES_HOST_AUTH_METHOD", "value": "trust"}], ports=[5432], memory=512 * MB, root_bytes=GB,
                 mounts=[{"volume": identity("volume back"), "path": "/var/lib/postgresql"}])
        node.set()

        def ask():
            try:
                return Db(node.address("db2"))
            except OSError:
                return None
        db = node.until("the restored database does not answer", ask, 60)
        base = set(map(int, db.ask("select n from kept")))
        db.close()
        self.gone("db2")
        ok.is_so(f"the database has {len(base)} numbers to {max(base)}, and the file to {file[-1]}: the same, or one more", max(base) - file[-1] in (0, 1), (max(base), file[-1]))
        # When number n was written down, all before it were on both disks.
        acked = {n for (n, _), (_, after) in zip(live, live[1:]) if after < instant}
        ok.is_so(f"each of the {len(acked)} that were acknowledged before the instant it states is in both", acked and acked <= base and acked <= set(file), (sorted(acked - base)[:5], sorted(acked - set(file))[:5]))
        # A restic's cache and records hold no login.
        self.backed_up("a second one is good, and goes on in the same repositories", "pg", "files")

    def lost(self):
        print("2. a target that loses a pack")
        self.target.lose = True
        got = self.ended(self.order("files", of=" that is lost"))
        self.ok.is_so("it has lost one", not self.target.lose)
        self.ok.equal("the volume has no good backup", got, {"files": "CheckFailed"})
        # Most of the database is as it was at the next run, which so rests on the packs that were cut.
        of = " that is cut"
        self.ok.equal("another repository has a good one", self.ended(self.order("pg", of=of)), {"pg": "good"})
        for at, _, packs in os.walk(f"{self.target.folder}/{repository('pg', of)}/data"):
            for pack in packs:
                os.chmod(f"{at}/{pack}", 0o600)
                os.truncate(f"{at}/{pack}", os.path.getsize(f"{at}/{pack}") // 2)
        self.ok.equal("with its packs cut short it has none, and the volume after it has", self.ended(self.order("pg", "files", of=of)), {"pg": "CheckFailed", "files": "good"})

    def held(self):
        """Orders a run, and gives the freezer's process once an `lvcreate` hangs at the second volume, both
        frozen. It goes on when `W/held` is gone."""
        with open(W + "/hold", "w") as f:
            f.write("2")
        name = self.order("pg", "files")
        self.node.until("nothing is held", lambda: os.path.exists(W + "/held"), 60)
        begins = next(json.loads(l)["Begins"] for l in read(RUN + "/backup/freeze").splitlines() if "Begins" in l)
        return name, begins["pid"]

    def ten_seconds(self):
        ok, node = self.ok, self.node
        print("3. no write waits for 10 s")
        ends = lambda: node.ends_of("app") + node.ends_of("db")
        before = ends()

        def case(what, do, then, want):
            self.goes_on("the writer does not write")
            count = len(self.numbers())
            name, freezer = self.held()
            do(freezer)
            until = time.monotonic() + 15
            before = len(self.numbers())
            while len(self.numbers()) <= before + 5 and time.monotonic() < until:
                time.sleep(0.05)
            at = self.numbers()
            still = len(at) <= before + 5
            # The agent may be removing the snapshots by now, which has a table wait for a moment too.
            stuck = self.settled(2, self.suspended)
            then(freezer)
            got = self.ended(name)
            os.remove(W + "/held")
            self.goes_on("the writer does not go on")
            times = [t for _, t in self.numbers()[count - 1:]]
            gap = max(b - a for a, b in zip(times, times[1:]))
            ok.is_so(f"{what}: the longest wait was {gap} ms, and nothing stays suspended", not still and gap < 10_000 and not stuck, (still, gap, stuck))
            ok.equal("  the run is told as", got, want)
            ok.equal("  what is left of it", self.settled(), [])

        nothing = lambda _: None
        to = lambda pid, sig: os.kill(pid, sig)

        def go_on(freezer):
            to(node.agent.pid, signal.SIGCONT)

        def next_agent(freezer):
            self.next_agent(self.tools)

        case("an lvcreate hangs", nothing, nothing, "NotFrozen")
        case("the agent is stopped", lambda _: to(node.agent.pid, signal.SIGSTOP), go_on, "NotFrozen")
        case("the freezer is stopped", lambda f: os.killpg(f, signal.SIGSTOP), nothing, "NotFrozen")
        case("both are stopped", lambda f: (os.killpg(f, signal.SIGSTOP), to(node.agent.pid, signal.SIGSTOP)), go_on, "NotFrozen")
        case("the freezer is stopped and the agent killed", lambda f: (os.killpg(f, signal.SIGSTOP), node.kill_agent()), next_agent, "Cut")

        # Of a removal: the volume is suspended, and what did it is gone.
        self.goes_on("the writer does not write")
        count = len(self.numbers())
        open(W + "/cut", "w").close()
        self.backed_up("an lvremove is killed with the volume suspended: the run is good", "pg", "files")
        ok.is_so("  it was killed", not os.path.exists(W + "/cut"))
        self.goes_on("the writer does not go on")
        times = [t for _, t in self.numbers()[count - 1:]]
        gap = max(b - a for a, b in zip(times, times[1:]))
        ok.is_so(f"  the longest wait was {gap} ms", gap < 10_000)
        ok.equal("  what is left of it", self.settled(), [])
        # Either ends at the first write that fails.
        ok.equal("no write failed", [e for e in ends() if e not in before], [])

    def settled(self, seconds=10, look=None):
        """What is left of a run, or of what `look` gives, once the agent has had its time."""
        end = time.monotonic() + seconds
        while (left := (look or self.left_of_a_run)()) and time.monotonic() < end:
            time.sleep(0.2)
        return left

    def sends(self, *volumes):
        """A run whose first pack is on its way, and does not arrive."""
        self.target.holds()
        name = self.order(*volumes)
        self.node.until("nothing is sent", self.target.sending.is_set, 60)
        return name

    def cut_off(self):
        ok, node = self.ok, self.node
        print("4. the agent killed while restic sends")
        name = self.sends("pg", "files")
        ok.is_so("two snapshots are there", len([n for n in self.lvs() if n.startswith("ngsnap-")]) == 2, self.lvs())
        node.kill_agent()
        self.next_agent(self.tools)
        ok.equal("the run is told as", self.ended(name), "Cut")
        ok.equal("what is left of it", self.settled(), [])
        ok.equal("nor does its restic run", read(SLICE + "/restic/cgroup.procs"), "")
        self.target.lets_go()
        self.backed_up("the run after it is good", "pg", "files")

        name = self.sends("pg", "files")
        node.drop(name)
        node.set()
        ok.equal("a run that is withdrawn, while its target does not answer, leaves", self.settled() + read(SLICE + "/restic/cgroup.procs").split(), [])
        self.target.lets_go()
        self.backed_up("the run after it is good", "pg", "files")

        name = self.sends("files")
        node.kill_agent()
        for g in glob.glob(SLICE + "/*/"):
            with open(g + "cgroup.kill", "w") as f:
                f.write("1")
        time.sleep(1)
        for m in sorted((l.split()[1] for l in open("/proc/self/mounts") if RUN + "/volumes" in l or RUN + "/snapshots" in l), reverse=True):
            run("umount", m, check=True)
        self.by_hand("vgchange", "-q", "-an", self.group_name)
        ok.is_so("as after a power cut: no device of the group is there, and LVM has the snapshot", not [n for n in run("dmsetup", "ls").stdout.split() if "ngsnap" in n] and [n for n in self.lvs() if n.startswith("ngsnap-")], self.lvs())
        self.next_agent(self.tools)
        ok.equal("the run is told as", self.ended(name), "Cut")
        ok.equal("what is left of it", self.settled(), [])
        self.target.lets_go()
        self.workloads()
        self.backed_up("the run after it is good", "pg", "files")

    def thawed(self):
        print("5. a volume that somebody else thaws while the snapshots are made")
        self.goes_on("the writer does not write")
        name, _ = self.held()
        run("fsfreeze", "-u", f"{RUN}/volumes/{identity('volume pg')}", check=True)
        os.remove(W + "/held")
        self.ok.equal("the run, whose volumes would be of two instants, is told as", self.ended(name), "NotFrozen")
        self.ok.equal("what is left of it", self.settled(), [])

    def came_back_empty(self):
        ok, folder = self.ok, self.target.folder
        print("6. a target that comes back empty")
        os.rename(folder, folder + ".away")
        os.mkdir(folder, 0o700)
        got = self.ended(self.order("pg", "files"))
        ok.equal("both are told as a loss", got, {"pg": "HistoryGone", "files": "HistoryGone"})
        ok.equal("what was written there", os.listdir(folder), [])
        os.rmdir(folder)
        os.rename(folder + ".away", folder)
        before = self.target.content()
        got = self.ended(self.order("files", newest={"files": "ab" * 32}))
        ok.equal("so is one that lacks the newest backup, of which it has others", got, {"files": "HistoryGone"})
        ok.equal("what was written there", [f for f in self.target.content() if f not in before], [])
        self.backed_up("once it is back as it was, the next run is good", "pg", "files")

    def reaches(self):
        ok, node = self.ok, self.node
        print("7. what restic can reach")
        name = self.sends("files")
        pid = int(node.until("restic is not there", lambda: read(SLICE + "/restic/cgroup.procs").split(), 5)[0])
        root = f"/proc/{pid}/root"
        ok.equal("what is in its root", sorted(os.listdir(root)), ["ca.pem", "cache", "data", "etc", "key", "repository", "restic"])
        ok.equal("what is in its /etc", sorted(os.listdir(root + "/etc")), ["hosts", "resolv.conf"])
        mounts = {l.split()[4]: l.split()[5].split(",") for l in read(f"/proc/{pid}/mountinfo").splitlines()}
        ok.equal("its mounts, and which it can write to", {m: "rw" in how for m, how in mounts.items()}, {"/": False, "/restic": False, "/cache": True, "/data": False})
        snapshot = os.stat(f"{RUN}/snapshots/{identity('volume files')}/data")
        ok.equal("its /data is the volume's snapshot", os.stat(root + "/data")[:3], snapshot[:3])
        says = dict(l.split(":\t") for l in read(f"/proc/{pid}/status").splitlines() if ":\t" in l)
        ok.equal("its user, its capabilities (4: CAP_DAC_READ_SEARCH), and that it gains no more",
                 [says[w].split()[0].lstrip("0") for w in ("Uid", "CapEff", "CapPrm", "CapInh", "CapBnd", "CapAmb", "NoNewPrivs")], [str(FIRST_USER - 100 + 52)] + ["4"] * 5 + ["1"])
        ok.equal("it sees no process but its own", says["NSpid"].split()[1:], ["1"])
        found = filters(pid)
        x32 = [("x32 open_by_handle_at", 3, 1, 0), ("x32 io_uring_setup", 8, 1), ("x32 socket", 1, 1, 0)] if platform.machine() == "x86_64" else []
        refused = [("open_by_handle_at", 3, 1, 0), ("io_uring_setup", 8, 1), ("socket", 1, 1, 0), ("socket", 1, 0x80801, 0), ("socketpair", 1, 1, 0, 1)] + x32
        ok.equal("a file by its handle, io_uring and a Unix socket, that its filter allows", [t[0] for t in refused if allows(found, *t)], [])
        ok.is_so("and it allows the network", allows(found, "socket", 2, 1, 0) and allows(found, "socket", 10, 1, 0))
        # In every process of the machine, while it runs.
        words = [PASSWORD, "".join(f"%{b:02X}" if not chr(b).isalnum() or b > 127 else chr(b) for b in PASSWORD.encode()), PASSWORD.encode().hex(), key(repository("files"))]
        tells = lambda text: any(w in text for w in words)
        in_sight = [p for p in glob.glob("/proc/[0-9]*") if tells(read_whole(p + "/cmdline")) or tells(read_whole(p + "/environ"))]
        ok.equal("processes that have a login or a key among their arguments or in their environment", [read(p + "/comm") for p in in_sight], [])
        self.target.lets_go()
        ok.equal("the run is good", self.ended(name), {"files": "good"})
        self.newest |= {v: g["backup"] for v, g in self.good.items()}
        kept = [W + "/agent.log", *glob.glob(STATE + "/backup/**", recursive=True)]
        ok.equal("nor is one in the log or on the disk", [f for f in kept if os.path.isfile(f) and tells(read_whole(f))], [])

    def drained(self):
        ok, node = self.ok, self.node
        print("9. a drain in a run")

        def drain(what):
            node.kill_agent()
            began = time.monotonic()
            done = run(self.programs + "/ng-agent", "drain", "--state", STATE, "--run", RUN, "--programs", PROGRAMS, "--group", self.group_name)
            ok.is_so(f"{what}: it has ended well {time.monotonic() - began:.1f} s after the agent", done.returncode == 0, done)
            ok.equal("  what is left", self.left_of_a_run() + [l for l in open("/proc/self/mounts") if RUN + "/volumes" in l] + glob.glob(SLICE + "/*/") + run("pgrep", "-f", "ng-agent freeze").stdout.split(), [])

        name = self.sends("pg", "files")
        drain("while restic sends")
        self.target.lets_go()
        self.next_agent(self.tools)
        ok.equal("  the run is told as", self.ended(name), "Cut")
        self.workloads()
        _, freezer = self.held()
        os.killpg(freezer, signal.SIGSTOP)
        drain("in the freeze, with what freezes stopped")

    def let_go(self):
        """Before the script takes anything away, when it ends in the middle of a freeze."""
        if os.path.exists(RUN + "/backup/freeze"):
            run(self.programs + "/ng-agent", "thaw", RUN + "/backup/freeze")

    # ---- ----

    def stand_ins(self):
        """What the agent finds before the system's own tools, and does as those do until it is told to."""
        self.tools = W + "/tools"
        os.mkdir(self.tools)
        for tool, does in {
            # With N in `hold`, the Nth snapshot from then on is never made, and it does not end.
            "lvcreate": f'case "$*" in *--snapshot*) if [ -e {W}/hold ]; then n=$(cat {W}/hold); if [ "$n" -gt 1 ]; then echo $((n - 1)) >{W}/hold; else rm {W}/hold; touch {W}/held; while [ -e {W}/held ]; do sleep 0.05; done; fi; fi;; esac',
            # As one that is killed halfway leaves it.
            "lvremove": f'if [ -e {W}/cut ]; then rm {W}/cut; for of; do :; done; v=${{of##*/ngsnap-}}; dmsetup suspend {self.group_name}-ngv--$v; kill -KILL $$; fi',
        }.items():
            with open(f"{self.tools}/{tool}", "w") as f:
                f.write(f'#!/bin/sh\n{does}\nexec {shutil.which(tool)} "$@"\n')
            os.chmod(f"{self.tools}/{tool}", 0o755)

    def main(self):
        print(machine())
        self.group_name = "ngtest" + secrets.token_hex(3)
        device = self.disks.new("disk", 8 * GB)
        self.disks.group(self.group_name, device)
        run(self.programs + "/ng-agent", "volume-group", "--state", F + "/state", "--group", self.group_name, "--on", own(device), check=True)
        self.target = Target(self.programs)
        self.node = Node(self.programs, RUNSC, images=os.environ.get("CACHE"), arguments=["--group", self.group_name])
        atexit.register(self.let_go)
        self.stand_ins()
        self.node.kill_agent()
        self.next_agent(self.tools)
        threading.Thread(target=self.watch, daemon=True).start()
        self.known("pg", size=GB)
        self.known("files", size=512 * MB)
        # The group's room is another now, and with that all the facts come again.
        self.node.until("the node does not say that it runs backups", lambda: self.node.facts and "Backups" in self.node.facts["delivers"])
        self.workloads()
        for part in (self.one_run, self.lost, self.thawed, self.came_back_empty, self.reaches, self.cut_off, self.ten_seconds, self.drained):
            began = time.monotonic()
            part()
            print(f"        {time.monotonic() - began:.0f} s", flush=True)
        self.over = True
        print("the most memory that restic took, in MiB: " + ", ".join(f"{what} {most / MB:.0f}" for what, most in self.peak.items()))
        self.ok.end()


def word(fault):
    reason = fault["reason"]
    return reason if isinstance(reason, str) else next(iter(reason))


def read_whole(path):
    """What `read` gives of a file that may not be text."""
    try:
        with open(path, "rb") as f:
            return f.read().decode(errors="replace")
    except OSError:
        return ""


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: backups.sh BIN")
    Backups(os.path.abspath(sys.argv[1])).main()

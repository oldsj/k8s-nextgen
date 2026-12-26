"""See ../stolen-node.sh."""
import glob, json, os, shutil, socket, subprocess, sys, threading, time, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from fakes import Ngd, Wrong, check, end, fresh, running, soon, workload  # noqa: E402
from joined import Joined  # noqa: E402
from node import PROGRAMS, RUN, SLICE, STATE, W, busybox_image, left, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
IDENTITY = STATE + "/identity"
GROUP = f"ng-stolen-{os.getpid()}"
LVM = "/var/lib/nextgen-stolen-lvm"
# How the agent ends on a machine that is no node any more.
OUT = 3


class WithGroup(Joined):
    """A node with a volume group on a file in its state, which goes with the rest."""

    def open(self):
        super().open()
        if os.path.exists(LVM):
            sys.exit(f"{LVM}: there already")
        os.mkdir(LVM, 0o700)
        # The loop device that the agent will take is the first that is free: LVM is told of it alone.
        self.device = run("losetup", "-f").stdout.strip()
        with open(LVM + "/lvm.conf", "w") as f:
            f.write(f'devices {{\n global_filter = [ "a|^{self.device}$|", "r|.*|" ]\n use_devicesfile = 0\n}}\n')
        os.environ["LVM_SYSTEM_DIR"] = LVM
        made = run(self.programs + "/ng-agent", "volume-group", "--state", STATE, "--group", GROUP, "--on", "file:1GiB")
        check("a volume group on a file", made.returncode == 0, made)

    def clean(self):
        super().clean()
        # The file is gone, and the device has it for as long as it is attached.
        if hasattr(self, "device") and STATE in run("losetup", "-n", "-O", "BACK-FILE", self.device).stdout:
            run("vgchange", "-q", "-an", GROUP)
            run("losetup", "-d", self.device)
        if self.on_loops():
            print(f"left: {self.on_loops()}", file=sys.stderr)
        else:
            shutil.rmtree(LVM, ignore_errors=True)

    def on_loops(self):
        return [l for l in run("losetup", "-a").stdout.splitlines() if STATE in l]


class Clone:
    """Another machine with a copy of this one's disk, its machine ID too: the node's agent on a copy of its
    state, in a network, a /run and a slice of its own. The control plane is at the same address for it."""
    AT, OWN, LOG = W + "/clone", "/sys/fs/cgroup/nextgen-clone.slice", W + "/clone.log"

    def __init__(self, programs):
        os.mkdir(self.AT, 0o700)
        # Not the volumes: one kernel cannot have one group twice.
        run("cp", "-ax", "--sparse=always", *(f"{STATE}/{n}" for n in os.listdir(STATE) if not n.startswith("volumes.")), self.AT, check=True)
        os.mkdir(self.OWN)
        self.had, self.port = self.has(), None
        apart = f"""set -e
            mount --bind {self.AT} {STATE}
            mount -t tmpfs none /run; mkdir /run/netns
            mount -t sysfs none /sys; mount -t cgroup2 none /sys/fs/cgroup; mount --bind {self.OWN} {SLICE}
            ip link set lo up; exec "$@\""""
        with open(self.LOG, "w") as log:
            self.agent = subprocess.Popen(["unshare", "--mount", "--net", "sh", "-c", apart, "sh", programs + "/ng-agent", "--state", STATE, "--run", RUN, "--programs", PROGRAMS], stdout=log, stderr=log)
        soon("the clone has no way to the control plane", self.listens)
        threading.Thread(target=self.serve, daemon=True).start()

    def has(self):
        """Its executions, those that have ended too, and what runs in its slice."""
        return set(os.listdir(self.AT + "/x")) | {os.path.basename(g) for g in glob.glob(self.OWN + "/i-*")}

    def listens(self):
        def there():
            # Its port stays in that network, and this script does not.
            try:
                with open(f"/proc/{self.agent.pid}/ns/net") as f:
                    if os.fstat(f.fileno()).st_ino == os.stat("/proc/self/ns/net").st_ino:
                        return
                    os.setns(f.fileno(), os.CLONE_NEWNET)
                self.port = socket.create_server(("127.0.0.1", fakes.PORT))
            except OSError:
                pass
        t = threading.Thread(target=there)
        t.start()
        t.join()
        return self.port

    def serve(self):
        def pump(a, b):
            try:
                while some := a.recv(65536):
                    b.sendall(some)
            except OSError:
                pass
            for s in (a, b):
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
        try:
            while True:
                here, _ = self.port.accept()
                there = socket.create_connection(("127.0.0.1", fakes.PORT))
                for pair in ((here, there), (there, here)):
                    threading.Thread(target=pump, args=pair, daemon=True).start()
        except OSError:
            pass

    def end(self):
        self.agent.kill()
        self.agent.wait()
        if self.port:
            self.port.close()
        with open(self.OWN + "/cgroup.kill", "w") as f:
            f.write("1")
        time.sleep(0.5)
        run("find", self.OWN, "-depth", "-type", "d", "-exec", "rmdir", "{}", ";")
        for line in run("losetup", "-n", "-O", "NAME,BACK-FILE").stdout.splitlines():
            if self.AT in line:
                run("losetup", "-d", line.split()[0])
        run("rm", "-rf", self.AT, check=True)


def run_it():
    if run("systemd-detect-virt", "--vm").returncode != 0:
        sys.exit("this is no virtual machine: nothing here touches the disks of a real one")
    ngd = Ngd()
    node = WithGroup(ngd, fakes.BIN, RUNSC, arguments=["--group", GROUP])
    print(f"stolen-node: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    instance = lambda name: ngd.rows("instance").get(f"{name}/0")

    def get(name):
        """What it answers, or None."""
        row = instance(name)
        try:
            with urllib.request.urlopen(f"http://[{row['address']}]:8080/", timeout=3) as r:
                return r.read().decode().strip()
        except (OSError, TypeError):
            return None

    def told(*how):
        """What a node with no machine is refused with."""
        n = fakes.Node(*how)
        n.close()
        said = n.opening.get("Refused")
        return next(iter(said)) if isinstance(said, dict) else said

    def over(what):
        """The agent has ended, as one that is no node any more, and nothing runs here."""
        try:
            how = node.agent.wait(60)
        except subprocess.TimeoutExpired:
            raise Wrong(f"{what}: the agent runs still: {read(W + '/agent.log')[-2000:]}")
        check(f"{what}: the agent ends as no node", how == OUT, (how, read(W + "/agent.log")[-2000:]))
        check(f"{what}: nothing runs here, and nothing is mounted", (l := [x for x in left() if "volumes.img" not in x]) == [], l)
        check(f"{what}: the identity is there with no key", json.loads(read(IDENTITY))["key"] is None)
        check(f"{what}: the key is nowhere in the state", (f := run("grep", "-rlF", key, STATE, "--exclude=volumes.img").stdout) == "", f)

    def on_the_disk():
        """The words in the volume, read with no agent. It is the only one there is."""
        run("vgchange", "-q", "-ay", GROUP, check=True)
        paths = run("lvs", "--noheadings", "-o", "lv_path", GROUP, check=True).stdout.split()
        check("there is one volume", len(paths) == 1, paths)
        at = W + "/at"
        os.makedirs(at, exist_ok=True)
        run("mount", "-o", "ro,noload", paths[0], at, check=True)
        try:
            return [read(os.path.join(folder, "words")).strip() for folder, _, files in os.walk(at) if "words" in files]
        finally:
            run("umount", at, check=True)
            run("vgchange", "-q", "-an", GROUP, check=True)

    image = f"example.test/image@sha256:{busybox_image(node)}"
    serves = 'exec httpd -f -p [::]:8080 -h /tmp/w'
    words = uuid.uuid4().hex
    more = {"image": image, "ports": [{"port": 8080}], "memory": "64Mi", "stop_grace": "2s"}
    ngd.apply({"op": "put", "kind": "volume", "name": "disk", "fields": {"class": "pinned", "size": "256Mi"}})
    ngd.apply(
        workload("stays", **more, mounts=[{"volume": "disk", "path": "/data"}], command=["/bin/sh", "-c", f"mkdir /tmp/w; [ -s /data/words ] || echo {words} >/data/words; sync; cp /data/words /tmp/w/index.html; {serves}"]),
        workload("moves", **more, command=["/bin/sh", "-c", f"mkdir /tmp/w; echo a page >/tmp/w/index.html; {serves}"]),
    )
    soon("both run", lambda: (get("stays"), get("moves")) == (words, "a page"), 60)
    was = {n: instance(n) for n in ("stays", "moves")}
    session = ngd.rows("node_session")
    goes_on = lambda: (get("stays"), get("moves")) == (words, "a page") and node.agent.poll() is None and ngd.rows("node_session") == session

    print("1. the identity on another machine")
    copy, elsewhere = W + "/copy", W + "/another-id"
    os.mkdir(copy, 0o700)
    shutil.copy(IDENTITY, copy)
    with open(elsewhere, "w") as f:
        f.write(uuid.uuid4().hex + "\n")
    # Another machine is this one with another ID, for this agent alone.
    there = ["unshare", "--mount", "sh", "-c", f'mount --bind {elsewhere} /etc/machine-id && exec "$@"', "sh"]
    try:
        done = run(*there, fakes.BIN + "/ng-agent", "--state", copy, "--run", W + "/copy-run", "--programs", PROGRAMS, "--join", W + "/join", timeout=20)
    except subprocess.TimeoutExpired as e:
        raise Wrong(f"the agent there goes on: {e.stdout} {e.stderr}")
    check("the agent there refuses it", done.returncode not in (0, OUT) and "another machine" in done.stderr, done)
    check("and has not connected", "session" not in done.stdout + done.stderr, done)
    check("the node goes on", goes_on())
    print(f"   {done.stderr.strip().splitlines()[-1]}")

    print("2. the key and the used join file, beside the node")
    key = json.loads(read(IDENTITY))["key"]
    with open(os.open(fakes.path("stolen"), os.O_CREAT | os.O_WRONLY, 0o600), "w") as f:
        f.write(key)
    join = fakes.path("join-one")
    check("the key waits for the node's session to end", (said := told(join, "stolen", "no-token")) == "Held", said)
    check("the join file takes no other key", (said := told(join, "k-other")) == "EnrollmentUsed", said)
    check("the node goes on", goes_on())

    print("3. a copy of the machine's whole disk, on another machine")
    clone = Clone(fakes.BIN)
    try:
        soon("it is told that the node has its session", lambda: "refused: Held" in read(clone.LOG), 20)
        # A node that is cut off starts its work again by itself after 30 s.
        time.sleep(40)
        check("it has started nothing", clone.agent.poll() is None and clone.has() <= clone.had, (clone.has() - clone.had, read(clone.LOG)[-2000:]))
    finally:
        clone.end()
    check("the node goes on", goes_on())
    check("the control plane's log tells of it", "calls itself one is refused: another process" in read(fakes.path("ngd.log")), read(fakes.path("ngd.log"))[-2000:])

    print("4. another node's word")
    # It has the most room by far. All work stays with the first until that is removed.
    two = fakes.Node(ngd.join("two"), "k2", "memory", "64", "group", "64", "delivers", "Volumes,Outside,Calls")
    check("it joins", "Welcome" in two.opening, two.opening)
    session = ngd.rows("node_session")
    ident = was["moves"]["id"].replace("-", "")
    two.report([running(ident, fresh())])
    two.send(end(ident, fresh()))
    two.until("EndsStored")
    time.sleep(1)
    check("nothing comes of it", {n: instance(n) for n in was} == was and goes_on(), (was, instance("moves")))

    print("5. the node is removed")
    old = fakes.path("old-join")
    shutil.copy(join, old)
    began = time.monotonic()
    done = ngd.remove("one")
    check("it says what stops and what stays", ([w["name"] for w in done["stops"]], [v["name"] for v in done["volumes"]]) == (["moves", "stays"], ["disk"]), done)
    over("removed")
    print(f"   all has stopped, and the agent has ended, {time.monotonic() - began:.1f} s after it")
    check("the volume has its data", (found := on_the_disk()) == [words], found)
    same = lambda r: (r["id"], r["address"])
    moved = soon("what has no volume is placed on another node", lambda: (r := instance("moves"))["state"] == "placed" and r["node"] == "two" and r)
    check("with its identity and its address", same(moved) == same(was["moves"]), (was["moves"], moved))
    waits = lambda: (r := instance("stays"))["state"] == "waiting" and same(r) == same(was["stays"])
    soon("what has a volume waits", waits)

    print("6. what the removed node had")
    check("its key opens nothing", (said := told(old, "stolen", "no-token")) == "Removed", said)
    check("nor does its join file", (said := told(old, "k-other")) == "NotAdmitted", said)
    os.remove(W + "/join")
    node.start_agent()
    over("started again")
    shutil.copy(copy + "/identity", IDENTITY)
    node.start_agent()
    over("given its old identity")
    # Another node has its name from here on.
    shutil.copy(ngd.join("one"), W + "/join")
    check("its key is not that one's", (said := told(join, "stolen")) == "Removed", said)
    check("nor is its join file", (said := told(old, "k-other")) == "NotAdmitted", said)
    sessions = lambda: read(W + "/agent.log").count("ng-agent: session")
    before = sessions()
    node.start_agent()
    soon("the machine joins again by a new file", lambda: sessions() > before, 20)
    time.sleep(5)
    check("it is given nothing of what it had", (l := os.listdir(STATE + "/x")) == [] and waits() and instance("moves") == moved, (l, instance("stays")))
    check("and goes on", node.agent.poll() is None)
    node.kill_agent()
    check("the volume has its data still", (found := on_the_disk()) == [words], found)


fakes.main("STOLEN-NODE", run_it)

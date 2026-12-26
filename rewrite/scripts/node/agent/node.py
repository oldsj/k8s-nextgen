"""One node under a control plane that a script plays: `ng-standin` and `ng-agent` on this machine,
in folders of their own, and what `isolate.py`, `limits.py` and `images_run.py` ask of both.

The machine must be no node: `Node` stops where it finds anything of one, and removes all it made.
"""
import atexit, collections, glob, hashlib, json, os, platform, shutil, signal, subprocess, sys, threading, time, urllib.request

W = "/var/lib/nextgen-standin"
STATE = W + "/state"
RUN = "/run/nextgen-standin"
PRIVATE = RUN + "/s"
PROGRAMS = W + "/programs"
SLICE = "/sys/fs/cgroup/nextgen.slice"
MB = 1 << 20
FIRST_USER = 1_000_000_000
RANGE = 65_536


def identity(name):
    return hashlib.sha256(name.encode()).hexdigest()[:32]


def ipv4(port):
    """A port whose application listens on IPv4 alone, as an instance declares it."""
    return {"port": port, "ipv4": True}


def run(*command, **how):
    return subprocess.run([str(c) for c in command], capture_output=True, text=True, **how)


def read(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


class Checks:
    """What a script found, one line each."""

    def __init__(self, name):
        self.name, self.failed = name, 0

    def is_so(self, what, holds, seen=""):
        print(f"  {'ok  ' if holds else 'FAIL'}  {what}" + ("" if holds or seen == "" else f": {seen}"), flush=True)
        self.failed += not holds
        return holds

    def equal(self, what, got, want):
        return self.is_so(what, got == want, f"{got!r} and not {want!r}")

    def end(self):
        print(f"{self.name} {'FAIL' if self.failed else 'PASS'}")
        sys.exit(1 if self.failed else 0)


def settings():
    """What the agent may change of the machine's own, and gives back."""
    names = ["/proc/sys/net/ipv4/ip_forward", "/proc/sys/net/ipv6/conf/all/forwarding"]
    names += [n for n in glob.glob("/proc/sys/net/ipv6/conf/*/accept_ra") if "/ng" not in n and "/nextgen0/" not in n]
    return {n: read(n).strip() for n in names}


BEFORE = settings()


def our_rules():
    return [l for l in run("ip", "-6", "rule", "show").stdout.splitlines() if l.startswith("7000:")]


def left():
    """What is on this machine of a node of ours."""
    now = settings()
    found = [f"setting {n}: {v} and not {BEFORE[n]}" for n, v in now.items() if n in BEFORE and v != BEFORE[n]]
    found += [f"routing rule {l}" for l in our_rules()]
    found += [l for l in run("losetup", "-a").stdout.splitlines() if W in l]
    found += [f"mount {l.split()[1]}" for l in open("/proc/self/mounts") if W in l or (RUN in l and l.split()[1] != PRIVATE)]
    found += [f"cgroup {g}" for g in glob.glob(SLICE + "/*/")]
    found += [f"namespace {n}" for n in glob.glob("/run/netns/ng-*")]
    found += [f"link {n}" for n in glob.glob("/sys/class/net/ng[vp]*") + glob.glob("/sys/class/net/nextgen0")]
    found += [f"rule {l}" for l in run("nft", "list", "tables").stdout.splitlines() if "nextgen" in l]
    for folder in (STATE + "/x", PRIVATE + "/x", PRIVATE + "/b", PRIVATE + "/v", RUN + "/edge", RUN + "/net", RUN + "/relay", RUN + "/resolver"):
        found += [f"in {folder}: {n}" for n in (os.listdir(folder) if os.path.isdir(folder) else [])]
    return found


class Node:
    def __init__(self, programs, runsc=None, images=None, disk=None, arguments=(), env=None, again=False):
        """`programs` holds ng-agent, ng-standin, ng-super and, for a script that needs them, ng-fetch,
        ng-edge, mkfs.erofs and restic. `images`: a folder to keep fetched images in between runs. `disk`: the
        MiB of a filesystem of its own for the state. `arguments` and `env`: the agent's besides its own.
        `again`: the machine has started anew, and this is the node that it was."""
        if os.geteuid() != 0:
            sys.exit("it needs root")
        if os.path.exists(W) != again or os.path.exists(RUN) or [l for l in left() if not again or STATE not in l]:
            sys.exit(f"this machine has a node, or what is left of one: {W} {RUN} {left()}")
        atexit.register(self.clean)
        # A hosted runner has Docker, whose rules drop what others forward. The script makes room and
        # takes it back: the agent changes no table but its own.
        self.docker = [t for t in ("iptables", "ip6tables") if shutil.which(t) and run(t, "-I", "DOCKER-USER", "-j", "ACCEPT").returncode == 0]
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(1))
        os.makedirs(W, 0o711, exist_ok=again)
        os.makedirs(RUN, 0o700)
        for folder in (STATE, W + "/files"):
            os.makedirs(folder, 0o700, exist_ok=again)
        if disk:
            with open(W + "/disk", "wb") as f:
                f.truncate(disk * MB)
            # Nothing is kept for root, as on a filesystem that knows no such thing.
            subprocess.run(["mkfs.ext4", "-q", "-m0", W + "/disk"], check=True)
            subprocess.run(["mount", "-o", "loop", W + "/disk", STATE], check=True)
        os.makedirs(PROGRAMS, 0o755, exist_ok=again)
        if images and not again:
            os.makedirs(images, 0o700, exist_ok=True)
            os.symlink(images, STATE + "/images")
        for name in ("ng-super", "ng-fetch", "ng-edge", "mkfs.erofs", "restic"):
            if os.path.exists(f"{programs}/{name}"):
                shutil.copy(f"{programs}/{name}", PROGRAMS)
        self.programs, self.agent, self.items = programs, None, {}
        self.more, self.env = list(arguments), env or {}
        self.held = []  # open folders and processes of the script that keep something from being given back
        self.reports, self.ends, self.outputs, self.said = 0, [], {}, collections.Counter()
        self.report = {"executions": [], "volumes": [], "applied": None, "gateways": [], "signed_out": []}
        self.facts = None  # the last that a report had
        self.changed = threading.Condition()
        self.arguments = W + "/arguments"
        # Every call of runsc, with its arguments and its environment: no secret may be in either.
        runsc = runsc or "/usr/local/bin/runsc"
        with open(PROGRAMS + "/runsc", "w") as f:
            f.write(f'#!/bin/sh\n{{ echo "$@"; env; }} >>{self.arguments}\nexec {runsc} "$@"\n')
        os.chmod(PROGRAMS + "/runsc", 0o755)
        self.open()
        self.start_agent()
        self.until("the agent has no session", self.joined, 20)

    def open(self):
        """Starts the control plane, which writes `W/join`."""
        self.standin = subprocess.Popen([self.programs + "/ng-standin", "127.0.0.1:27801", W + "/join", W + "/files"],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(W + "/standin.log", "w"), text=True)
        threading.Thread(target=self._hear, daemon=True).start()
        self.until("the stand-in does not listen", lambda: self.said["Listening"], 10)

    def joined(self):
        return self.reports

    # ---- The two programs. ----

    def start_agent(self, tools=""):
        """`tools`: a folder with programs it finds before the system's."""
        log = open(W + "/agent.log", "a")
        env = os.environ | self.env | ({"PATH": f"{tools}:{os.environ['PATH']}"} if tools else {})
        self.agent = subprocess.Popen([self.programs + "/ng-agent", "--state", STATE, "--run", RUN, "--programs", PROGRAMS, "--join", W + "/join", *self.more],
                                      stdout=log, stderr=log, stdin=subprocess.DEVNULL, env=env)

    def kill_agent(self):
        self.agent.kill()
        self.agent.wait()

    def program(self, name, text):
        """Puts a script in the place of a program of the bundle: what that does once it is taken over."""
        path = f"{PROGRAMS}/{name}"
        if os.path.exists(path):
            os.remove(path)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, 0o755)

    def slow_tools(self, *names):
        """Has every such tool of an agent that starts with them wait a little, and say when it begins and
        when it has ended. With a file `W/broken` there, `nft` loads nothing."""
        self.slow, self.calls = W + "/slow", W + "/calls"
        os.mkdir(self.slow)
        for tool in names:
            broken = f'[ -e {W}/broken ] && [ "$1" = -f ] && {{ cat >/dev/null; echo "broken by the script" >&2; s=1; }} || ' if tool == "nft" else ""
            with open(f"{self.slow}/{tool}", "w") as f:
                # What only looks changes nothing, and may run beside anything.
                f.write(f'#!/bin/sh\ncase "$*" in list*|*show*) exec {shutil.which(tool)} "$@";; esac\nof=$PPID\n'
                        # `timeout` may stand between the agent and its tool.
                        f'[ "$(cat /proc/$of/comm)" != timeout ] || of=$(cut -d" " -f4 /proc/$of/stat)\necho "$of in {tool}" >>{self.calls}\nsleep 0.2\ns=0\n{broken}{{ {shutil.which(tool)} "$@"; s=$?; }}\n'
                        f'echo "$of out {tool}" >>{self.calls}\nexit $s\n')
            os.chmod(f"{self.slow}/{tool}", 0o755)
        open(self.calls, "w").close()

    def killed_in(self, tool, times=1):
        """Sends the set, and kills the agent while this tool runs that it started from now on: the
        first such, or a later one."""
        before, agent = read(self.calls).splitlines(), self.agent.pid
        seen = len(before)
        # One that runs already ends among the new ones.
        already = before.count(f"{agent} in {tool}") - before.count(f"{agent} out {tool}")
        self.set()

        def runs():
            new = read(self.calls).splitlines()[seen:]
            begun = new.count(f"{agent} in {tool}")
            return begun >= times and begun + already > new.count(f"{agent} out {tool}")
        self.until(f"{tool} is not run", runs)
        self.kill_agent()

    def crossed(self):
        """How many tools ran of how many agents, and those that ran beside one of another agent."""
        runs, crossed, count = {}, [], 0
        for line in read(self.calls).splitlines():
            agent, what, _ = line.split()
            if what == "in":
                count += 1
                runs[agent] = runs.get(agent, 0) + 1
                crossed += [line for other, n in runs.items() if other != agent and n]
            else:
                runs[agent] -= 1
        return count, len(runs), crossed

    def _hear(self):
        for line in self.standin.stdout:
            said = json.loads(line)
            if isinstance(said, str):
                said = {said: True}
            (what, value), = said.items()
            with self.changed:
                self.said[what] += 1
                if what == "Report":
                    self.report, self.reports, self.facts = value, self.reports + 1, value["facts"] or self.facts
                elif what == "Ends":
                    self.ends += value
                elif what == "Output":
                    self.outputs[value["ask"]] = value
                self.changed.notify_all()

    def _order(self, order):
        self.standin.stdin.write(json.dumps(order) + "\n")
        self.standin.stdin.flush()

    def until(self, what, holds, seconds=30):
        """Waits until it holds, and gives what it was."""
        end = time.monotonic() + seconds
        while True:
            got = holds()
            if got:
                return got
            if time.monotonic() > end:
                print(f"--- {W}/agent.log\n" + "\n".join(read(W + "/agent.log").splitlines()[-25:]), file=sys.stderr)
                sys.exit(f"after {seconds} s: {what}")
            with self.changed:
                self.changed.wait(0.02)

    # ---- What the node should have. ----

    def set(self):
        """Sends the set as `items` has it."""
        self._order({"Set": list(self.items.values())})

    def sessions(self, may):
        self._order({"Sessions": may})

    def put(self, name, image, command=(), **more):
        """An instance of this name, at another generation if there was one."""
        i = identity(name)
        before = self.items.get(name)
        at = image if isinstance(image, dict) else {"Oci": {"repository": "example.test/image", "at": {"Digest": image}}}
        instance = {
            "id": i, "tenant": "7e" * 16, "workload": i, "generation": before["Instance"]["generation"] + 1 if before else 1, "image": at, "private": False,
            "command": list(command), "env": [], "user": None, "ports": [], "memory": 128 * MB, "root_bytes": 64 * MB,
            "scratch": [], "mounts": [], "files": [], "secrets": [], "outside": [],
            "address": f"fd00:6e67:b5:0:{i[:4]}:{i[4:8]}:{i[8:12]}:{i[12:16]}", "isolation": "Sandbox", "lifecycle": "Service",
            "stop_grace_ms": 1000,
        } | more
        # As ng-decide works it out: what is declared, and 64 MiB for the sandbox.
        instance.setdefault("limit", instance["memory"] + 64 * MB)
        instance["ports"] = [p if isinstance(p, dict) else {"port": p, "ipv4": False} for p in instance["ports"]]
        self.items[name] = {"Instance": instance}
        return instance

    def call(self, caller, callee, *ports, name=None, placed=True):
        """The one may reach the other on these ports, by this name. `placed`: the other is somewhere."""
        at = [{"instance": identity(callee), "address": self.address(callee)}] if placed else []
        self.items[f"{caller} calls {callee}"] = {"Call": {"caller": identity(caller), "callee": identity(callee), "name": name or callee, "ports": list(ports), "at": at}}

    def drop(self, *names):
        for name in names:
            self.items.pop(name, None)

    def file(self, path, content, mode=0o644, owner=None, served=None):
        """A declared file, as an instance names it. `served`: what the control plane sends for it."""
        name = hashlib.sha256(content).hexdigest()
        with open(f"{W}/files/{name}", "wb") as f:
            f.write(content if served is None else served)
        return {"path": path, "mode": mode, "owner": owner, "sha256": name, "bytes": len(content)}

    # ---- What it says and what is on the machine. ----

    def executions(self, name, phase=None):
        i = identity(name)
        phases = lambda e: e["phase"] if isinstance(e["phase"], str) else next(iter(e["phase"]))
        return [e for e in self.report["executions"] if e["instance"] == i and (phase is None or phases(e) == phase)]

    def ready(self, name):
        """The execution of its newest generation, if that answers, or has started and has no port."""
        want = self.items[name]["Instance"]["generation"]
        for e in self.executions(name, "Running"):
            if e["generation"] == want and "Ready" in e["phase"]["Running"]["readiness"]:
                return e["id"]
        return None

    def ends_of(self, name):
        return [e for e in self.ends if e["instance"] == identity(name)]

    def failure(self, name):
        for e in self.executions(name, "Failed"):
            return e["phase"]["Failed"]
        return None

    def address(self, name):
        return self.items[name]["Instance"]["address"]

    def get(self, name, path="/", port=8080, seconds=3):
        """What it answers, or None."""
        try:
            with urllib.request.urlopen(f"http://[{self.address(name)}]:{port}{path}", timeout=seconds) as r:
                return r.read().decode()
        except OSError:
            return None

    def output(self, execution, start="End", most=65536):
        ask = len(self.outputs) + 1000
        self._order({"Output": {"ask": ask, "exec": execution, "from": start, "most": most}})
        got = self.until("no output came", lambda: self.outputs.get(ask), 10)
        return got["from"], bytes.fromhex(got["hex"]), got["ended"]

    def processes(self, execution):
        return [int(p) for p in read(f"{SLICE}/i-{execution}/cgroup.procs").split()]

    def image(self, folder, **config):
        """Puts an image that is this folder on the node, as if it had been fetched from where `put` has
        it. Its digest."""
        name = f"{STATE}/new.erofs"
        subprocess.run(["mkfs.erofs", "--quiet", "--all-root", name, folder], check=True, stdout=subprocess.DEVNULL)
        with open(name, "rb") as f:
            digest = hashlib.sha256(f.read()).hexdigest()
        words = {"manifest": digest, "sha256": digest, "bytes": os.path.getsize(name), "config": {
            "command": [], "env": [{"name": "PATH", "value": "/bin"}], "user": {"uid": 0, "gid": 0}, "groups": [], "folder": "/",
            "stop_signal": 15, "tmp_is_empty": True} | config}
        os.rename(name, f"{STATE}/images/{digest}.erofs")
        with open(f"{STATE}/images/{digest}.json", "w") as f:
            json.dump(words, f, separators=(",", ":"))
        with open(f"{STATE}/images/{digest}.rights", "w") as f:
            json.dump([{"repository": "example.test/image", "login": None}], f)
        return digest

    def let_go(self):
        while self.held:
            it = self.held.pop()
            if isinstance(it, int):
                os.close(it)
            elif it.poll() is None:
                run("pkill", "-KILL", "-P", it.pid)
                it.kill()
                it.wait()

    def clean(self):
        self.let_go()
        for tables in self.docker:
            run(tables, "-D", "DOCKER-USER", "-j", "ACCEPT")
        for p in (self.agent, getattr(self, "standin", None)):
            if p and p.poll() is None:
                p.kill()
                p.wait()
        for g in glob.glob(SLICE + "/*/"):
            try:
                with open(g + "cgroup.kill", "w") as f:
                    f.write("1")
            except OSError:
                pass
        time.sleep(0.5)
        for g in glob.glob(SLICE + "/*/"):
            try:
                os.rmdir(g)
            except OSError as e:
                print(f"left: {e}", file=sys.stderr)
        for m in sorted((l.split()[1] for l in open("/proc/self/mounts") if W in l or RUN in l), reverse=True):
            run("umount", m)
        for n in glob.glob("/run/netns/ng-*"):
            run("ip", "netns", "del", os.path.basename(n))
        run("ip", "link", "del", "nextgen0")
        for l in our_rules():
            run("ip", "-6", "rule", "del", *l.split()[1:])
        now = settings()
        for n, v in BEFORE.items():
            if n in now and now[n] != v:
                with open(n, "w") as f:
                    f.write(v)
        run("nft", "delete", "table", "inet", "nextgen")
        run("nft", "delete", "table", "arp", "nextgen")
        # Not by Python, which gives up on a folder some thousand levels deep.
        run("rm", "-rf", "--one-file-system", RUN, W)
        if os.path.exists(W) or os.path.exists(RUN):
            print(f"left: {W} or {RUN}", file=sys.stderr)
        try:
            os.rmdir(SLICE)
        except OSError:
            pass


def busybox_image(node, folder=None, **config):
    """An image of a static busybox, with whatever `folder` holds beside it."""
    tree = W + "/tree"
    shutil.rmtree(tree, ignore_errors=True)
    if folder:
        shutil.copytree(folder, tree, symlinks=True)
    for f in ("bin", "www", "tmp", "etc", "data"):
        os.makedirs(f"{tree}/{f}", exist_ok=True)
    os.chmod(tree + "/tmp", 0o1777)
    os.chmod(tree + "/data", 0o777)
    shutil.copy(shutil.which("busybox"), tree + "/bin/busybox")
    for applet in run(tree + "/bin/busybox", "--list").stdout.split():
        if applet != "busybox":
            os.symlink("busybox", f"{tree}/bin/{applet}")
    with open(tree + "/www/index.html", "w") as f:
        f.write("a page\n")
    return node.image(tree, **config)


def machine():
    return f"{platform.machine()}, {os.cpu_count()} CPUs, {os.sysconf('SC_PHYS_PAGES') * os.sysconf('SC_PAGE_SIZE') // MB} MiB, kernel {platform.release()}"

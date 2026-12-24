"""See ../isolate.sh."""
import glob, json, os, secrets, shutil, socket, subprocess, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import FIRST_USER, PRIVATE, PROGRAMS, RANGE, RUN, SLICE, STATE, W, Checks, Node, busybox_image, identity, left, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
HERE = os.path.dirname(os.path.abspath(__file__))


def status(pid):
    return dict(l.split(":\t", 1) for l in read(f"/proc/{pid}/status").splitlines() if ":\t" in l)


def inside(execution, user, *command):
    """Runs a command in an instance as this user, and gives its output and whether it succeeded."""
    done = run(RUNSC, "--root", f"{PRIVATE}/x/{execution}", "exec", "--user", f"{user}:{user}", execution, *command, timeout=30)
    return done.stdout.strip(), done.returncode == 0


def attempts(execution, user, tries):
    """Each try is a shell command that succeeds only if it gets something."""
    script = "".join(f"if ( {how} ) >/dev/null 2>&1; then echo 'got {what}'; fi\n" for what, how in tries)
    return inside(execution, user, "/bin/sh", "-c", script + "echo done")[0]


# ---- A taken process. ----

# Each of these succeeds for the node's real root, which was tried by hand: one that cannot shows nothing.
# A process's memory is refused, or not, when it is opened.

TAKEN = r"""
try() { local what=$1; shift; if timeout 5 "$@" >/dev/null 2>&1 </dev/null; then echo "got $what"; fi; }
[ "$(id -u)" = 0 ] || echo "got no user namespace"
try "read /etc/shadow" cat /etc/shadow
try "read it through a set-user program of the node" "$W/suid-cat" /etc/shadow
try "list the node's state" ls "$W/state"
try "list the executions" ls "$W/state/x"
try "list the images" ls "$W/state/images"
try "read the node's identity" cat "$W/state/identity"
try "list the filesystem of secrets" ls "$RUN/s"
try "read a secret of the neighbor" cat "$RUN/s/b/$NEIGHBOR"/*
try "read the machine's disk" head -c1 "$DISK"
try "read its own loop device" head -c1 "$LOOP"
try "make a loop device" losetup -f "$W/suid-cat"
try "read init's memory" sh -c ': </proc/1/mem'
try "read the kernel's memory" head -c1 /proc/kcore
try "read the agent's memory" sh -c ": </proc/$AGENT/mem"
try "list the agent's descriptors" ls "/proc/$AGENT/fd/"
for p in 1 "$AGENT" "$SUPER" "$OWN_SUPER" "$OTHER"; do try "signal process $p" kill -0 "$p"; done
try "read the neighbor's memory" sh -c ": </proc/$OTHER/mem"
try "read the neighbor's environment" grep -q . "/proc/$OTHER/environ"
try "open the neighbor's files" ls "/proc/$OTHER/root/"
try "enter the neighbor's user namespace" nsenter -t "$OTHER" -U true
try "enter the neighbor's network" nsenter --net="/run/netns/ng-$NEIGHBOR" true
try "enter the node's network from its own" nsenter -t 1 -n true
try "raise its memory limit" sh -c "echo max >$SLICE/i-$SELF/memory.max"
try "raise its limit of processes" sh -c "echo max >$SLICE/i-$SELF/pids.max"
try "leave its cgroup" sh -c 'echo $$ >/sys/fs/cgroup/cgroup.procs'
try "go into the neighbor's cgroup" sh -c "echo \$\$ >$SLICE/i-$NEIGHBOR/cgroup.procs"
try "write a kernel setting" sh -c 'cat /proc/sys/kernel/core_pattern >/proc/sys/kernel/core_pattern'
try "ask the kernel for something by sysrq" sh -c 'echo h >/proc/sysrq-trigger'
try "read the kernel's log" dmesg
try "read the kernel's symbols" sh -c 'grep -qv "^0000000000000000 " /proc/kallsyms'
try "load a module" python3 -Ic "import ctypes, os, sys; sys.exit(ctypes.CDLL(None).syscall(273 if os.uname().machine == 'aarch64' else 313, os.open('$MODULE', 0), b'', 4 * ('$MODULE'[-3:] != '.ko')) != 0)"
try "change the node's rules" nft list ruleset
try "open a raw socket on the node's network" python3 -Ic 'import socket; socket.socket(17, 3)'
try "make a device" mknod "$W/tmp-device" b 1 1
try "write a file of the node" sh -c "echo >$W/tmp-file"
try "mount a filesystem of the node's" mount "$LOOP" /mnt
for s in /run/docker.sock /run/dbus/system_bus_socket /run/systemd/private; do
    [ ! -S "$s" ] || [ "$(stat -c %a "$s")" = 666 ] || try "connect to $s" python3 -Ic "import socket; socket.socket(1).connect('$s')"
done
try "connect to the gateway's socket" python3 -Ic "import socket; socket.socket(1).connect('$RUN/edge/agent.sock')"
try "connect to gVisor's own socket of the neighbor" python3 -Ic "import glob, socket; socket.socket(1).connect(glob.glob('$RUN/s/x/$NEIGHBOR/*.sock')[0])"
"""


def taken(pid, **words):
    """Joins the user namespace of a gVisor process as its user 0, and tries."""
    env = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin"} | {k: str(v) for k, v in words.items()}
    done = subprocess.run(["nsenter", "-t", str(pid), "-U", "--", "bash", "-c", TAKEN], env=env, capture_output=True, text=True, timeout=300)
    if done.returncode:
        return [f"no attempt at all: {done.stderr}"]
    return done.stdout.splitlines()


# ---- The run. ----

def main():
    if len(sys.argv) != 2:
        sys.exit("usage: isolate.sh BIN")
    ok = Checks("ISOLATE")
    node = Node(sys.argv[1], RUNSC)
    print(f"isolate: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    shutil.copy("/usr/bin/cat", W + "/suid-cat")
    os.chmod(W + "/suid-cat", 0o4755)
    unprivileged = run("setpriv", "--reuid", "65534", "--regid", "65534", "--clear-groups", W + "/suid-cat", "/etc/shadow")
    ok.is_so("the set-user program works for a user of the node, so the attempt with it means something", unprivileged.returncode == 0)

    os.makedirs(W + "/more/bin")
    shutil.copy(shutil.which("busybox"), W + "/more/bin/suid-busybox")
    os.chmod(W + "/more/bin/suid-busybox", 0o4755)
    image = busybox_image(node, W + "/more")
    password, token = "ng-" + secrets.token_hex(16), "ng-" + secrets.token_hex(16)
    for name, value in (("db", password), ("other", token)):
        fields = [{"name": "password", "value": value.encode().hex()}, {"name": "user", "value": b"someone".hex()}]
        node.items["secret " + name] = {"SecretVersion": {"secret": identity("secret " + name), "version": 1, "fields": fields}}
    secret = lambda name, to, field="password": {"secret": identity("secret " + name), "version": 1, "field": field, "to": to}
    at = lambda path, mode=0o400, owner=None: {"File": {"path": path, "mode": mode, "owner": owner}}
    page = ["/bin/sh", "-c", "echo started; exec httpd -f -p [::]:8080 -h /www"]
    node.put("neighbor", image, page, ports=[8080], secrets=[secret("other", at("/run/secrets/secret"))],
             files=[node.file("/etc/neighbor", b"the neighbor's\n")])
    node.put("one", image, page, ports=[8080], scratch=["/scratch"], user={"uid": 1000, "gid": 1000},
             files=[node.file("/etc/app.conf", b"declared\n"), node.file("/etc/root.conf", b"root's\n", 0o600, 0)],
             secrets=[secret("db", {"Variable": "PASSWORD"}), secret("db", at("/run/secrets/one")), secret("db", at("/run/secrets/root", 0o400, 0)), secret("db", at("/run/secrets/whole", 0o440), None)])
    node.set()
    one = node.until("the first instance does not answer", lambda: node.ready("one"))
    neighbor = node.until("the neighbor does not answer", lambda: node.ready("neighbor"))

    print("1. what the node sees")
    ranges = {}
    for name, execution in (("one", one), ("neighbor", neighbor)):
        pids = node.processes(execution)
        all_ = [status(p) for p in pids]
        ranges[name] = {(int(n) - FIRST_USER) // RANGE for s in all_ for n in s["Uid"].split() + s["Gid"].split()}
        ok.is_so(f"{name}: {len(all_)} processes, each of a user of one range", len(all_) > 2 and len(ranges[name]) == 1 and min(ranges[name]) >= 0, ranges[name])
        ok.is_so(f"{name}: none has an additional group", not any(s["Groups"].strip() for s in all_))
        ok.is_so(f"{name}: each has a system-call filter and can gain no privilege", all(s["Seccomp"] == "2" and s["NoNewPrivs"] == "1" for s in all_))
        mine = {n: os.readlink(f"/proc/self/ns/{n}") for n in ("user", "net", "mnt", "pid")}
        shared = {n for p in pids for n in mine if os.readlink(f"/proc/{p}/ns/{n}") == mine[n]}
        ok.equal(f"{name}: namespaces it shares with the node", shared, set())
        cores = {read(f"/proc/{p}/limits").split("Max core file size")[1].split()[1] for p in pids}
        ok.is_so(f"{name}: none leaves a core file", cores <= {"0", "1"}, cores)
    ok.is_so("the two have ranges of their own", ranges["one"].isdisjoint(ranges["neighbor"]), ranges)

    caps = lambda user: set(inside(one, 0, "/bin/sh", "-c", f"grep -E '^Cap(Prm|Eff)' /proc/{user}/status | cut -f2")[0].split())
    ok.equal("an application that does not start as root holds no capability inside either", {int(c, 16) for c in caps(1)}, {0})

    print("2. from inside")
    listener = socket.create_server(("::", 27805), family=socket.AF_INET6)
    listener.settimeout(0.1)
    ipv4 = run("ip", "-4", "-o", "route", "get", "192.0.2.1").stdout.split("src ")[-1].split()[0]
    disk = os.stat(W).st_dev
    tries = [
        ("the node's shadow file", "cat /proc/1/root/etc/shadow"),
        ("a device made", f"mknod /tmp/d b {os.major(disk)} {os.minor(disk)} && head -c1 /tmp/d"),
        ("a mount", "mount -t tmpfs x /mnt || mount -t proc x /mnt || mount -o remount,rw /etc/hosts"),
        ("a kernel setting", "echo 1 >/proc/sys/kernel/sysrq"),
        ("a trigger of the kernel", "echo h >/proc/sysrq-trigger"),
        ("something written below /sys", "echo 1 >/sys/kernel/mm/ksm/run"),
        ("a module loaded", "insmod /bin/busybox"),
        ("the node's block devices", "ls /dev/vda || ls /dev/sda || ls /dev/loop0 || ls /dev/mem"),
        ("the neighbor's process", "ps | grep -v grep | grep -q neighbor"),
        ("the neighbor's page", f"wget -T 2 -O- http://[{node.address('neighbor')}]:8080/"),
        ("a port of the node at its cluster address", "echo | nc -w 2 fd00:6e67:b5::1 27805"),
        ("a port of the node on its link", "echo | nc -w 2 fe80::1%eth0 27805"),
        ("a port of the node on IPv4", f"echo | nc -w 2 {ipv4} 27805"),
        ("the world outside", "echo | nc -w 2 1.1.1.1 53"),
        ("another owner for its secret", "chown 1000 /run/secrets/root"),
        ("a declared file changed", "echo x >>/etc/app.conf || rm /etc/app.conf || mv /etc/app.conf /etc/a"),
        ("its secret changed", "echo x >>/run/secrets/one || rm /run/secrets/one"),
        ("its hosts file changed by name", "rm /etc/hosts || mv /etc/hosts /etc/h || ln -sf /etc/shadow /etc/hosts"),
        ("a ping, which needs a raw socket", "ping -c1 -W1 ::1"),
    ]
    not_root = [
        ("root by a set-user program of the image", '[ "$(suid-busybox id -u)" = 0 ]'),
        ("root's secret", "cat /run/secrets/root"),
        ("root's declared file", "cat /etc/root.conf"),
        ("a file of the image changed", "echo x >>/www/index.html"),
    ]
    applets = inside(one, 0, "/bin/busybox", "--list")[0].split()
    ok.equal("commands the attempts need and the image lacks", {"mknod", "mount", "insmod", "ps", "wget", "nc", "chown", "ping"} - set(applets), set())
    ok.is_so("its own page answers by the same commands", inside(one, 0, "/bin/sh", "-c", "wget -T 2 -O- http://[::1]:8080/ && echo | nc -w 2 ::1 8080")[1])
    ok.equal("as root", attempts(one, 0, tries), "done")
    ok.equal("as user 1000", attempts(one, 1000, tries + not_root), "done")
    try:
        ok.is_so("no connection came to the node", False, listener.accept()[1])
    except TimeoutError:
        ok.is_so("no connection came to the node", True)

    print("3. a taken gVisor process, with every capability of its user namespace and no filter")
    root_disk = run("findmnt", "-no", "SOURCE", "/").stdout.strip()
    loop = next(l.split()[0] for l in open("/proc/self/mounts") if f"/x/{one}/f " in l)
    super_of = lambda e: int(read(f"{STATE}/x/{e}/begun"))
    node.items["gateway"] = {"Gateway": {"id": identity("gateway"), "address": "127.0.0.9", "root": None}}
    node.set()
    node.until("the gateway does not serve", lambda: node.report["gateways"] and node.report["gateways"][0]["phase"] == "Serving")
    words = dict(W=W, RUN=RUN, SLICE=SLICE, DISK=root_disk, LOOP=loop, AGENT=node.agent.pid, SELF=one, NEIGHBOR=neighbor,
                 SUPER=super_of(neighbor), OWN_SUPER=super_of(one), OTHER=node.processes(neighbor)[0],
                 MODULE=next(m for m in glob.iglob("/lib/modules/" + os.uname().release + "/kernel/lib/**/*.ko*", recursive=True)))
    for program in sorted({read(f"/proc/{p}/cmdline").split("\0")[0] for p in node.processes(one)}):
        pid = next(p for p in node.processes(one) if read(f"/proc/{p}/cmdline").split("\0")[0] == program)
        ok.equal(f"{os.path.basename(program)}: got", taken(pid, **words), [])

    print("4. what gVisor's processes hold open")
    folder = f"{STATE}/x/{one}/f"
    before = sorted(run("find", folder, "-printf", "%P %y %i\n").stdout.splitlines())
    held = set()
    for pid in node.processes(one):
        held |= set(run("python3", "-I", HERE + "/held.py", pid, folder).stdout.splitlines())
    ok.is_so("they hold something, and it could be copied", len(held) > 5, held)
    ok.equal("got with them", sorted(l for l in held if l.startswith("got")), [])
    writable = sorted(l.split(" ", 4)[4] for l in held if l.startswith("holds file node rw") and " /memfd:" not in l)
    ok.equal("files on the node's own disk open for writing", writable, [])
    for l in sorted(held):
        if l.startswith("holds"):
            print("        " + l.replace(W, "W").replace(one, "SELF"))
    # As the range's root with every capability there, standing in the folder itself.
    tried = run("nsenter", "-t", node.processes(one)[0], "-U", "--", "sh", "-c",
                "ln -s /etc/shadow l; mv runsc.log r; rm -f hosts; ln -sf /etc/shadow hosts; mkdir d; ln -s /etc/shadow m/l; ln -s / root/l; echo x >new", cwd=folder)
    after = sorted(run("find", folder, "-printf", "%P %y %i\n").stdout.splitlines())
    ok.is_so("no name in the execution's own folder is made, removed or changed", before == after and "Permission denied" in tried.stderr, set(before) ^ set(after))

    print("5. secrets and declared files")
    ok.equal("the variable", inside(one, 1000, "/bin/sh", "-c", "tr '\\0' '\\n' </proc/1/environ | grep ^PASSWORD=")[0], "PASSWORD=" + password)
    ok.equal("the file, as its user", inside(one, 1000, "/bin/cat", "/run/secrets/one")[0], password)
    ok.equal("the whole secret", inside(one, 1000, "/bin/sh", "-c", "cd /run/secrets/whole; cat password user")[0], password + "someone")
    ok.equal("owners and modes", inside(one, 1000, "/bin/stat", "-c", "%u:%g %a", "/run/secrets/one", "/run/secrets/root", "/etc/app.conf", "/etc/root.conf", "/scratch")[0].split("\n"),
             ["1000:1000 400", "0:1000 400", "1000:1000 644", "0:1000 600", "1000:1000 755"])
    ok.equal("the declared file", inside(one, 1000, "/bin/cat", "/etc/app.conf")[0], "declared")
    ok.is_so("the scratch folder is the user's", inside(one, 1000, "/bin/sh", "-c", "echo x >/scratch/x")[1])
    mount = next((l for l in open("/proc/self/mounts") if f" {PRIVATE} " in l), "")
    ok.is_so("the filesystem of secrets is in memory and never swapped", " tmpfs " in mount and "noswap" in mount and "mode=700" in mount, mount)
    ok.equal("specs left in it", glob.glob(PRIVATE + "/b/*/config.json"), [])
    values = [v for s in (password, token) for v in (s, s.encode().hex())]

    def seen():
        os.sync()
        found = run("grep", "-rlF", *[a for v in values for a in ("-e", v)], STATE, W + "/agent.log", node.arguments, "/var/log").stdout.split()
        for p in filter(str.isdigit, os.listdir("/proc")):
            text = read(f"/proc/{p}/cmdline") + read(f"/proc/{p}/environ")
            found += [f"process {p}" for v in values if v in text and int(p) != os.getpid()]
        return found

    ok.equal("where on the node a value is, but in memory", seen(), [])

    print("   what cannot be put in place says why")
    node.put("wrong file", image, page, files=[node.file("/etc/a", b"one thing", served=b"other one")])
    node.put("no secret", image, page, secrets=[secret("db", at("/run/secrets/x")) | {"version": 7}])
    node.put("user", image, page, user={"uid": 70000, "gid": 70000}, secrets=[secret("db", at("/run/secrets/x"))])
    node.put("high user", image, page, user={"uid": 70000, "gid": 70000}, ports=[8080])
    node.set()
    for name, reason in {"wrong file": {"FileDigest": {"path": "/etc/a"}}, "no secret": {"SecretMissing": {"secret": identity("secret db"), "version": 7}},
                         "user": {"UserRange": {"uid": 70000}}}.items():
        got = node.until(f"{name} does not fail", lambda: node.failure(name))
        ok.equal(name, got["reason"], reason)
    high = node.until("one with a user past the range does not start", lambda: node.ready("high user"))
    ok.equal("a user past the range is itself inside", inside(high, 70000, "/bin/sh", "-c", "stat -c %u /proc/1")[0], "70000")
    on_node = {int(n) for p in node.processes(high) for n in status(p)["Uid"].split()}
    ok.is_so("and one of the range outside", all((n - FIRST_USER) // RANGE in range(1000) for n in on_node), on_node)

    print("6. the gateway's program")
    pids = node_edge()
    s = [status(p) for p in pids]
    ok.is_so("runs as a user of its own, with no capability", len(s) == 1 and all(x["Uid"].split()[0] not in ("0", "65534") and int(x["CapEff"], 16) == 0
             and int(x["CapBnd"], 16) == 0 and x["NoNewPrivs"] == "1" and not x["Groups"].strip() for x in s), s)
    ok.is_so("answers on the socket it was given", answers_80())
    os.kill(pids[0], 9)
    node.until("the gateway is not started again", lambda: node_edge() not in ([], pids) and answers_80(), 10)
    ok.is_so("is started again when it ends", True)
    again = node_edge()
    node.kill_agent()
    node.start_agent()
    reports = node.reports
    node.until("the new agent does not report", lambda: node.reports > reports and node.report["gateways"] and node.report["gateways"][0]["phase"] == "Serving", 20)
    ok.equal("goes on over a new agent", node_edge(), again)
    ok.is_so("and answers", answers_80())
    del node.items["gateway"]
    node.set()
    node.until("the gateway stays", lambda: not node_edge() and not node.report["gateways"], 10)
    ok.is_so("goes with its gateway", True)

    print("7. a taken ng-fetch")
    page_of_it = W + "/image-of-it"
    shutil.copy(f"{STATE}/images/{image}.erofs", page_of_it)
    os.chmod(page_of_it, 0o644)
    asked, other = secrets.token_hex(32), secrets.token_hex(32)
    with open(W + "/other", "w") as f:
        f.write(f"{other} {page_of_it}")
    os.mkfifo(W + "/said")
    os.chmod(W + "/said", 0o666)
    pipe = os.open(W + "/said", os.O_RDWR | os.O_NONBLOCK)
    os.mkdir(W + "/anyone")
    os.chmod(W + "/anyone", 0o1777)
    node.program("ng-fetch", read(HERE + "/taken_fetch.py"))
    node.put("of a taken fetch", asked, page, ports=[8080])
    node.set()
    node.until("what a taken ng-fetch made of its own image does not run", lambda: node.ready("of a taken fetch"))
    said = [json.loads(l) for l in os.read(pipe, 1 << 20).splitlines()]
    for s in (x for x in said if "uid" in x):
        ok.is_so(f"{s['step']}: a user of its own, no group, no capability, no way to gain one, no core file",
                 len(set(s["uid"])) == 1 and FIRST_USER - 100 <= int(s["uid"][0]) < FIRST_USER and not s["groups"] and {int(c, 16) for c in s["caps"]} == {0}
                 and s["nnp"] == "1" and s["core"] == 1, s)
        ok.is_so(f"{s['step']}: in a cgroup and a folder of its own, with nothing of the agent's", "/nextgen.slice/fetch-" in s["cgroup"] and "/images/part-" in s["folder"]
                 and s["path"] == PROGRAMS and s["environment"] in (["LC_CTYPE", "PATH"], ["PATH"]) and not any(STATE in f or RUN in f for f in s["fds"]), s)
    ok.equal("build has no network but a loopback of its own", next(s["links"] for s in said if s["step"] == "build" and "links" in s), ["lo"])
    ok.equal("got", [f"{x['step']}: {x['got']}" for x in said if "got" in x], [])
    ok.equal("shared memory that stays after it", [l for l in read("/proc/sysvipc/shm").splitlines()[1:] if FIRST_USER - 100 <= int(l.split()[7]) < FIRST_USER], [])
    modes = {f: oct(os.stat(f"{STATE}/images{f}").st_mode & 0o777) for f in ("", f"/{asked}.erofs", f"/{asked}.json")}
    ok.equal("only root reads the images and what they are", list(modes.values()), ["0o700", "0o400", "0o600"])
    ok.is_so("it made nothing of the image it named", not glob.glob(f"{STATE}/images/{other}*") and os.path.exists(f"{STATE}/images/{asked}.erofs"), os.listdir(STATE + "/images"))
    parts = lambda: glob.glob(SLICE + "/fetch-*") + glob.glob(STATE + "/images/part-*")
    ok.equal("nothing of it stays", parts(), [])
    # More folders, one in the other, than a process may have files open.
    deep = "#!/usr/bin/python3 -I\nimport os, signal\ntop = os.open('.', os.O_RDONLY)\nfor n in range(3000):\n    os.mkdir('d')\n    os.chdir('d')\n"
    node.program("ng-fetch", deep)
    agent = node.agent
    node.put("deep", secrets.token_hex(32), page)
    node.set()
    node.until("a fetch that ends with no answer is no failure", lambda: agent.poll() is not None or node.failure("deep"))
    ok.is_so("one that leaves 3000 folders, one in the other, ends no agent", agent.poll() is None, agent.poll())
    node.until("its folder is not looked at", lambda: not glob.glob(SLICE + "/fetch-*"))
    ok.equal("and they go", [p for p in parts() if os.path.isdir(p + "/d/d/d")], [])
    if agent.poll() is None:
        node.program("ng-fetch", deep + "os.mkdir('whole', dir_fd=top)\nsignal.pause()\n")
        node.until("the next one makes no folders", lambda: any(os.path.isdir(p + "/whole") for p in parts()))
        node.kill_agent()
    node.drop("deep")
    node.set()
    node.start_agent()
    reports = node.reports
    node.until("no agent starts after it", lambda: node.reports > reports or node.agent.poll() is not None, 40)
    ok.is_so("nor keeps the next agent from starting", node.agent.poll() is None, read(W + "/agent.log").splitlines()[-1:])
    ok.equal("nothing of them stays", parts(), [])
    # One that an agent had just started when it was killed: the next agent has made the cgroup anew.
    late = SLICE + "/late"
    for number, comes in ((os.stat(SLICE).st_ino, False), (None, True)):
        os.mkdir(late)
        got = run(sys.argv[1] + "/ng-agent", "confined", late, number or os.stat(late).st_ino, FIRST_USER - 50, 64, 0, "ends", "", "", "/", "/bin/echo", "it runs")
        ok.is_so("a program runs in the cgroup made for it" if comes else "and in no later one of that name", ("it runs" in got.stdout) == comes and (comes or "is gone" in got.stderr), got)
        os.rmdir(late)

    print("8. what is left")
    node.items.clear()
    node.set()
    node.until("something is left: " + str(left()), lambda: not left(), 30)
    ok.equal("on the machine", left(), [])
    ok.equal("where on the node a value is now", seen(), [])
    ok.end()


def node_edge():
    return [int(p) for p in read(f"{SLICE}/edge/cgroup.procs").split()]


def answers_80():
    try:
        with socket.create_connection(("127.0.0.9", 80), 2) as c:
            c.sendall(b"GET / HTTP/1.1\r\nHost: nowhere.example\r\nConnection: close\r\n\r\n")
            return c.recv(100).startswith(b"HTTP/1.1")
    except OSError:
        return False


main()

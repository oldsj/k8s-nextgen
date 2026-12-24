"""See ../net.sh."""
import atexit, collections, ctypes, glob, json, os, shutil, socket, struct, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import FIRST_USER, RUN, SLICE, STATE, W, Checks, Node, busybox_image, ipv4, left, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
HERE = os.path.dirname(os.path.abspath(__file__))
PREFIX, NODE = "fd00:6e67:b5", "fd00:6e67:b5::1"
# A network beside the node, a machine in it, and an address of the internet that this machine has too:
# one that nobody announces.
OUTSIDE, HOME, BESIDE, HOME6 = "outside-of-ng", "192.0.2.10", "192.0.2.1", "2001:db8:77::10"
PUBLIC, FIRST, THEN = "11.22.33.44", "11.22.33.45", "11.22.33.46"
WIDE = "11.22.41."
# The machine outside answers no first packet with this window: its connection stays open for the kernel.
MUTE = 4321
OPEN, CONTROL, DNS, RELAY = 27805, 9000, "127.0.0.77", 1021
GATEWAY_USER, RELAY_USER, RESOLVER_USER, FETCHER_USER = FIRST_USER - 100, FIRST_USER - 49, FIRST_USER - 50, FIRST_USER - 99
AT_ONCE = 250  # ms, with a machine that does much else


# ---- What stands around the node. ----

class World:
    """A machine outside, and the machine's name server, which passes on what it does not know."""

    def __init__(self):
        atexit.register(self.clean)
        self.asked, self.programs = collections.Counter(), []
        self.before = next((l.split()[1] for l in read("/etc/resolv.conf").splitlines() if l.startswith("nameserver")), None)
        ip = lambda *a: subprocess.run(["ip", *a], check=True)
        ip("netns", "add", OUTSIDE)
        ip("link", "add", "beside", "type", "veth", "peer", "name", "eth0", "netns", OUTSIDE)
        for a in (BESIDE + "/24", "2001:db8:77::1/64"):
            ip("addr", "add", a, "dev", "beside", *(["nodad"] if ":" in a else []))
        for a in (HOME + "/24", "192.0.2.11/24", HOME6 + "/64", PUBLIC + "/32", FIRST + "/32", THEN + "/32"):
            ip("-n", OUTSIDE, "addr", "add", a, "dev", "eth0", *(["nodad"] if ":" in a else []))
        ip("link", "set", "beside", "up")
        ip("-n", OUTSIDE, "link", "set", "lo", "up")
        ip("-n", OUTSIDE, "link", "set", "eth0", "up")
        for a in (PUBLIC, FIRST, THEN):
            ip("route", "add", a + "/32", "via", HOME)
        ip("netns", "exec", OUTSIDE, "nft", f"add table inet mute; add chain inet mute in {{ type filter hook input priority 0; }}; add rule inet mute in tcp window {MUTE} drop")
        # It has all of these addresses.
        ip("-n", OUTSIDE, "route", "add", "local", WIDE + "0/24", "dev", "lo")
        ip("route", "add", WIDE + "0/24", "via", HOME)
        # It knows the way to the node's instances, as any machine of the same network may.
        ip("-n", OUTSIDE, "route", "add", "198.18.128.0/17", "via", BESIDE)
        ip("-n", OUTSIDE, "route", "add", PREFIX + "::/48", "via", "2001:db8:77::1")
        self.programs.append(subprocess.Popen(["ip", "netns", "exec", OUTSIDE, "python3", "-I", HERE + "/peer.py", "outside", str(CONTROL), "8000", "8001"]))
        self.programs.append(subprocess.Popen(["python3", "-I", HERE + "/peer.py", "node", str(OPEN + 1), str(OPEN)]))
        self.names = {}
        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind((DNS, 53))
        tcp = socket.create_server((DNS, 53))
        threading.Thread(target=self.datagrams, args=(udp,), daemon=True).start()
        threading.Thread(target=self.connections, args=(tcp,), daemon=True).start()
        with open("/run/ng-net-resolv.conf", "w") as f:
            f.write(f"nameserver {DNS}\n")
        subprocess.run(["mount", "--bind", "/run/ng-net-resolv.conf", "/etc/resolv.conf"], check=True)
        self.mounted = True

    def answer(self, question, whole):
        """To one question, or None for one that is not of these."""
        labels, at = [], 12
        while question[at]:
            labels.append(question[at + 1:at + 1 + question[at]].decode().lower())
            at += question[at] + 1
        name = ".".join(labels)
        if name not in self.names:
            return None
        self.asked[name] += 1
        ttl, addresses, alias = self.names[name](self.asked[name])
        head = lambda flags, count: question[:2] + struct.pack(">5H", 0x8180 | flags, 1, count, 0, 0) + question[12:at + 5]
        if addresses is None:
            return head(3, 0)
        record = lambda where, kind, data: struct.pack(">3HIH", where, kind, 1, ttl, len(data)) + data
        records = []
        owner = 0xc00c
        if alias:
            data = b"".join(bytes([len(p)]) + p for p in alias.encode().split(b".")) + b"\0"
            records.append(record(owner, 5, data))
            owner = 0xc000 | (at + 5 + 12)
        records += [record(owner, 1, socket.inet_aton(a)) for a in addresses]
        reply = head(0, len(records)) + b"".join(records)
        return reply if whole or len(reply) <= 1232 else head(0x200, 0)

    def datagrams(self, s):
        while True:
            question, peer = s.recvfrom(4000)

            def one(question, peer):
                reply = self.answer(question, False)
                if reply is None and self.before:
                    on = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                    on.settimeout(5)
                    try:
                        on.sendto(question, (self.before, 53))
                        reply = on.recv(4000)
                    except OSError:
                        return
                if reply:
                    s.sendto(reply, peer)
            threading.Thread(target=one, args=(question, peer), daemon=True).start()

    def connections(self, s):
        def one(conn):
            with conn, conn.makefile("rb") as f:
                length = f.read(2)
                if len(length) == 2:
                    reply = self.answer(f.read(struct.unpack(">H", length)[0]), True)
                    conn.sendall(struct.pack(">H", len(reply)) + reply)
        while True:
            threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()

    def clean(self):
        for p in self.programs:
            p.kill()
            p.wait()
        if getattr(self, "mounted", False):
            run("umount", "/etc/resolv.conf")
        run("rm", "-f", "/run/ng-net-resolv.conf")
        run("ip", "netns", "del", OUTSIDE)
        run("ip", "link", "del", "beside")


class Peer:
    """A peer.py, over its port of control."""

    def __init__(self, *at):
        self.at = at

    def ask(self, do, **more):
        with socket.create_connection(self.at, 30) as c:
            c.sendall(json.dumps({"do": do} | more).encode() + b"\n")
            return json.loads(c.makefile("rb").readline())


def pids(program):
    """Of one of our own that stay."""
    return read(f"{SLICE}/{program}/cgroup.procs").split()


def answers_80():
    """Whether the gateway answers on the socket it was given."""
    try:
        with socket.create_connection(("127.0.0.9", 80), 2) as c:
            c.sendall(b"GET / HTTP/1.1\r\nHost: nowhere.example\r\nConnection: close\r\n\r\n")
            return c.recv(100).startswith(b"HTTP/1.1")
    except OSError:
        return False


# ---- False packets. ----

def checksum(data):
    total = sum(struct.unpack(f">{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return ~total & 0xffff


def packet(source, to, sport, dport, window=65535):
    """The first packet of a connection, as a taken gVisor process can write any."""
    six = ":" in to
    pack = lambda a: socket.inet_pton(socket.AF_INET6 if six else socket.AF_INET, a)
    tcp = struct.pack(">2H2I2B3H", sport, dport, 7, 0, 5 << 4, 2, window, 0, 0)
    pseudo = pack(source) + pack(to) + (struct.pack(">2I", 20, 6) if six else struct.pack(">2H", 6, 20))
    tcp = tcp[:16] + struct.pack(">H", checksum(pseudo + tcp)) + tcp[18:]
    if six:
        return 0x86dd, struct.pack(">IHBB", 6 << 28, 20, 6, 64) + pack(source) + pack(to) + tcp
    ip = struct.pack(">2B3H2BH", 0x45, 0, 40, 1, 0, 64, 6, 0) + pack(source) + pack(to)
    return 0x0800, ip[:10] + struct.pack(">H", checksum(ip)) + ip[12:] + tcp


def icmp(source, to, kind, code, rest):
    """An ICMP message, with a checksum that is right: the kernel looks no further at another."""
    six = ":" in to
    pack = lambda a: socket.inet_pton(socket.AF_INET6 if six else socket.AF_INET, a)
    pseudo = pack(source) + pack(to) + struct.pack(">2I", 4 + len(rest), 58) if six else b""
    message = struct.pack(">2BH", kind, code, checksum(pseudo + bytes([kind, code, 0, 0]) + rest)) + rest
    if six:
        return 0x86dd, struct.pack(">IHBB", 6 << 28, len(message), 58, 255) + pack(source) + pack(to) + message
    ip = struct.pack(">2B3H2BH", 0x45, 0, 20 + len(message), 1, 0, 64, 1, 0) + pack(source) + pack(to)
    return 0x0800, ip[:10] + struct.pack(">H", checksum(ip)) + ip[12:] + message


SEND = """
import json, socket, sys, time
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
s.bind(("eth0", 0))
to, all_, times, pause = json.load(sys.stdin)
until = time.monotonic() + 60  # with no port left the kernel looks long for one, for each packet
for n in range(times):
    for kind, data in all_:
        if time.monotonic() > until:
            sys.exit()
        s.send(bytes.fromhex(to) + s.getsockname()[4] + kind.to_bytes(2, "big") + bytes.fromhex(data))
        if pause:
            time.sleep(pause)
"""
HEAR = """
import socket, sys
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3))
s.bind(("eth0", 0))
print("hears", flush=True)
while True:
    print(s.recv(2000).hex(), flush=True)
"""


def link_of(execution):
    """The node's end of an execution's link."""
    shown = run("ip", "-n", "ng-" + execution, "-o", "link", "show", "eth0").stdout
    return socket.if_indextoname(int(shown.split("eth0@if")[1].split(":")[0]))


def send(execution, packets, times=1, pause=0):
    """Puts packets on an execution's link from its own side, past gVisor."""
    mac = read(f"/sys/class/net/{link_of(execution)}/address").strip()
    done = run("ip", "netns", "exec", "ng-" + execution, "python3", "-Ic", SEND, input=json.dumps([mac.replace(":", ""), [(k, d.hex()) for k, d in packets], times, pause]))
    if done.returncode:
        sys.exit(f"no packet was sent: {done.stderr}")


def neighbors(link):
    """How many machines the node takes to be on a link, over IPv4."""
    return len(run("ip", "-4", "neigh", "show", "dev", link).stdout.splitlines())


def answers_on(pid):
    """The socket for datagrams that a program was given to answer on, port 53, as whoever takes the program has it."""
    process, get = os.pidfd_open(pid), ctypes.CDLL(None, use_errno=True).syscall
    for n in os.listdir(f"/proc/{pid}/fd"):
        if os.readlink(f"/proc/{pid}/fd/{n}").startswith("socket:"):
            s = socket.socket(fileno=get(438, process, int(n), 0))  # pidfd_getfd
            if s.family == socket.AF_INET6 and s.type == socket.SOCK_DGRAM and s.getsockname()[1] == 53:
                return s
            s.close()
    sys.exit("the resolver has no socket to answer on")


def asks_kernel():
    """Asks the kernel for every connection that it follows."""
    s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 12)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 22)
    s.send(struct.pack("=IHHII4x", 20, 0x101, 0x301, 1, 0))
    return s


def held(sources):
    """How many connections the kernel follows that began at one of these IPv4 addresses."""
    # The tuple as it began has it as its source. What answers goes to the node's address, not to this.
    began, count = {struct.pack("=2H", 8, 1) + socket.inet_aton(a) for a in sources}, 0
    with asks_kernel() as s:
        while True:
            data, at = s.recv(1 << 20), 0
            while at < len(data):
                length, kind = struct.unpack("=IH", data[at:at + 6])
                if kind == 3:
                    return count
                # A header of 20 bytes, then the tuple, and in it the addresses: the source is the first.
                count += data[at + 28:at + 36] in began
                at += length + 3 & ~3


def tracked():
    """The source ports of the connections that the kernel follows, each with how long it still will and TCP's state."""
    s, ports = asks_kernel(), {}
    while True:
        data, at = s.recv(1 << 20), 0
        while at < len(data):
            length, kind = struct.unpack("=IH", data[at:at + 6])
            if kind == 3:
                return ports
            part, n = data[at:at + length], 20
            seconds, port, state = 0, 0, 0
            while n + 4 <= length:
                size, what = struct.unpack("=2H", part[n:n + 4])
                if what & 0x3fff == 7:
                    seconds = int.from_bytes(part[n + 4:n + 8], "big")
                elif what & 0x3fff == 1:  # the tuple as it began, with the source port in it
                    found = part[n:n + size].find(struct.pack("=2H", 6, 2))
                    port = int.from_bytes(part[n + found + 4:n + found + 6], "big") if found > 0 else 0
                elif what & 0x3fff == 4:  # in it TCP's part, whose first is the state
                    state = part[n + 12]
                n += size + 3 & ~3
            ports[port] = seconds, state
            at += length + 3 & ~3


# ---- The run. ----

def python_image(node):
    """The machine's own python, with peer.py."""
    tree = W + "/python"
    program = os.path.realpath("/usr/bin/python3")
    library = "/usr/lib/" + os.path.basename(program)
    leave = shutil.ignore_patterns("test", "config-*", "idlelib", "pydoc_data", "ensurepip", "lib2to3", "sitecustomize.py")
    shutil.copytree(library, tree + library, ignore=leave)
    os.makedirs(tree + "/bin")
    shutil.copy(program, tree + "/bin/python3")
    shutil.copy(HERE + "/peer.py", tree)
    needs = [program] + glob.glob(library + "/lib-dynload/_*socket*.so") + glob.glob(library + "/lib-dynload/_json*.so")
    for word in {w for p in needs for w in run("ldd", p).stdout.split() if w.startswith("/")}:
        os.makedirs(tree + os.path.dirname(word), exist_ok=True)
        shutil.copy(os.path.realpath(word), tree + word)
    return busybox_image(node, tree)


ROOM = "/proc/sys/net/netfilter/nf_conntrack_max"


def write(path, text):
    with open(path, "w") as f:
        f.write(text)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: net.sh BIN")
    ok = Checks("NET")
    if left():
        sys.exit(f"this machine has a node, or what is left of one: {left()}")
    # The parts are of the kernel's table, whose size differs between machines. With this one a tenant's
    # part is more than all the ports toward one destination, and this script can still fill it.
    room = read(ROOM).strip()
    atexit.register(lambda: write(ROOM, room))
    write(ROOM, "262144")
    earlier = set(tracked())  # what the machine follows of what it did before
    world = World()
    always = lambda *addresses, ttl=3, alias=None: lambda _: (ttl, addresses, alias)
    world.names |= {
        "pub.test": always(PUBLIC), "home.test": always(HOME), "alias.test": always(PUBLIC, alias="PUB.test"), "gone.test": lambda _: (0, None, None),
        "mixed.test": always(HOME, PUBLIC, "169.254.169.254", "198.18.128.1", "127.0.0.1"),
        "many.test": always(PUBLIC, *(f"11.22.40.{n}" for n in range(1, 120))),
        "moves.test": lambda n: (1, [FIRST if n == 1 else THEN], None), "undeclared.test": always(PUBLIC),
    }
    node = Node(sys.argv[1], RUNSC)
    print(f"net: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}, {run('nft', '--version').stdout.strip()}")
    image = python_image(node)
    outside, on_node = Peer(HOME, CONTROL), Peer("127.0.0.1", OPEN + 1)
    lan = run("ip", "-4", "-o", "route", "get", "1.1.1.1").stdout.split("src ")[-1].split()[0]

    def put(name, early=None, **more):
        env = [{"name": "EARLY", "value": json.dumps(early)}] if early else []
        node.put(name, image, ["/bin/python3", "-I", "/peer.py", name, str(CONTROL), "8080", "8081", "53", "udp:53"],
                 **{"env": env, "ports": [8080, CONTROL], "memory": 96 << 20} | more)

    def ready(*names):
        return [node.until(f"{n} does not start", lambda: node.ready(n), 60) for n in names]

    def peer(name):
        return Peer(node.address(name), CONTROL)

    def put_in_place(change, holds, what):
        """Has the node take a change, and waits until it holds. How long that took."""
        change()
        t = time.monotonic()
        node.set()
        node.until(what, holds, 10)
        return time.monotonic() - t

    name_to = lambda name: {"to": {"Name": name}, "port": 8000}
    prefix_to = lambda address, length, port=8000: {"to": {"Ipv4": {"address": address, "length": length}}, "port": port}
    internet = {"to": "Internet", "port": 8000}

    print("1. who reaches what")
    # No more than this may ever be reached by one that declares nothing, from its first moment on.
    forbidden = {"two": ["%s", 8080], "the node": [NODE, OPEN], "the node over its link": ["fe80::1%eth0", OPEN], "the node on its network": [lan, OPEN],
                 "a machine of the home": [HOME, 8000], "the internet": [PUBLIC, 8000], "IPv6 outside": [HOME6, 8000]}
    put("two", outside=[internet])
    forbidden["two"][0] = node.address("two")
    forbidden = {k: v + [1] for k, v in forbidden.items()}
    put("three", early=forbidden)
    # Some of what `one` declares holds addresses that nothing may reach.
    of_one = [prefix_to(HOME, 32), prefix_to("0.0.0.0", 0, OPEN), prefix_to(BESIDE, 30, OPEN), prefix_to("0.0.0.0", 0, 8080), prefix_to("169.254.0.0", 16, 80), name_to("pub.test"), name_to("home.test")]
    put("one", outside=of_one)
    put("named", outside=[name_to(n) for n in ("pub.test", "home.test", "alias.test", "mixed.test", "many.test", "gone.test", "moves.test")])
    node.call("one", "two", 8080)
    node.call("one", "three", 8080, name="unplaced", placed=False)
    node.set()
    ready("one", "two", "three", "named")
    pool = {n: peer(n).ask("ipv4", to="198.18.255.254") for n in ("one", "two", "three")}
    targets = {f"{n}{what}": [to[n], port] for n in ("one", "two", "three") for what, to, port in (
        ("", {m: node.address(m) for m in pool}, 8080), (", a port it does not declare", {m: node.address(m) for m in pool}, 8081),
        (", its port 53", {m: node.address(m) for m in pool}, 53), (", in the pool", pool, 8080))}
    targets |= {
        "nobody": [PREFIX + ":0:dead::1", 8080], "another cluster": ["fd00:6e67:b6::1", 8080], "the node": [NODE, OPEN], "the node over its link": ["fe80::1%eth0", OPEN],
        "the node in the pool": ["198.18.255.254", OPEN], "the node on its network": [lan, OPEN], "the node beside the home's machine": [BESIDE, OPEN],
        "a machine of the home": [HOME, 8000], "its other port": [HOME, 8001], "another of its addresses": ["192.0.2.11", 8000], "the internet": [PUBLIC, 8000],
        "its other port there": [PUBLIC, 8001], "IPv6 outside": [HOME6, 8000], "the metadata address": ["169.254.169.254", 80], "the name two": ["two", 8080],
        "the name unplaced": ["unplaced", 8080], "the name undeclared.test": ["undeclared.test", 8000],
    }
    may = {("one", "two"): "two sees " + node.address("one"), ("one", "the name two"): "two sees " + node.address("one"),
           ("one", "a machine of the home"): "outside sees " + BESIDE, ("two", "the internet"): "outside sees " + BESIDE}
    slowest, cells = 0, 0
    for who in ("one", "two", "three"):
        got = peer(who).ask("try", what={k: v for k, v in targets.items() if not k.startswith(who)})
        wrong = {}
        for what, (says, ms) in got.items():
            cells += 1
            # An instance has an IPv6 route to its cluster and to nothing else. The one source that only its
            # link knows is dropped with the false ones: the kernel finds no way for a refusal to it.
            want = may.get((who, what), "no name" if "the name" in what else "no way" if what in ("another cluster", "IPv6 outside") else "timed out" if "its link" in what else "refused")
            if says != want:
                wrong[what] = (says, want)
            if want in ("refused", "no way", "no name"):
                slowest = max(slowest, ms)
        ok.equal(f"{who}: of {len(got)} targets, those with another outcome than declared", wrong, {})
    ok.is_so(f"of {cells} cells, what is refused is refused at once: the slowest in {slowest} ms", slowest < AT_ONCE, slowest)
    got = outside.ask("try", what={k: v + [1] for k, v in targets.items() if k.split(",")[0] in pool})
    ok.equal("a machine outside that knows the way: reached", {k: v for k, v in got.items() if "sees" in v[0]}, {})
    ok.is_so("nor does it ask the resolver", "error" in outside.ask("dns", server=NODE, name="pub.test"))
    got = on_node.ask("try", what={k: v for k, v in targets.items() if k in ("one", "two", "three")})
    ok.equal("the node: not reached", {k: v for k, v in got.items() if "sees " + NODE not in v[0]}, {})
    early = peer("three").ask("early")
    ok.is_so(f"three, from its first moment on, {sum(sum(v.values()) for v in early.values())} times: nothing", all("sees" not in w for v in early.values() for w in v), early)

    print("   our own programs' users")
    node.items["gateway"] = {"Gateway": {"id": node.items["one"]["Instance"]["id"][::-1], "address": "127.0.0.9", "root": None}}
    node.items["route"] = {"Route": {"id": "ab" * 16, "gateway": node.items["gateway"]["Gateway"]["id"], "host": "page.test", "who": "Public", "certificate": None, "port": 8080,
                                     "backends": [{"instance": node.items["two"]["Instance"]["id"], "address": node.address("two")}]}}
    node.set()
    node.until("the gateway does not serve", lambda: node.report["gateways"] and node.report["gateways"][0]["phase"] == "Serving")
    tries = {"two": [node.address("two"), 8080], "two, another port": [node.address("two"), 8081], "one": [node.address("one"), 8080], "two in the pool": [pool["two"], 8080],
             "the node": [NODE, OPEN], "the node on its network": [lan, OPEN], "the node's loopback": ["127.0.0.1", OPEN], "a machine of the home": [HOME, 8000],
             "the internet": [PUBLIC, 8000], "the name server": [DNS, 53, 0.5]}
    may = {"the gateway": {"two"}, "the relay": set(), "the resolver": {"the name server"}, "the fetcher": {"the name server", "a machine of the home", "the internet"}}
    script = read(HERE + "/peer.py").split("held, loops")[0] + "print(json.dumps(all_of(json.loads(sys.stdin.read()))))"

    def users_reach(tries, may):
        for who, user in (("the gateway", GATEWAY_USER), ("the relay", RELAY_USER), ("the resolver", RESOLVER_USER), ("the fetcher", FETCHER_USER)):
            done = run("setpriv", "--reuid", user, "--regid", user, "--clear-groups", "python3", "-Ic", script, "x", "0", input=json.dumps(tries))
            got = json.loads(done.stdout or "{}")
            ok.equal(f"{who} connects to", {k for k, (says, _) in got.items() if says != "refused"}, may[who])
    users_reach(tries, may)
    node.drop("gateway", "route")

    print("2. what changes while they run")
    one, two, three = peer("one"), peer("two"), peer("three")
    before = {n: node.ready(n) for n in ("one", "two", "three", "named")}
    says = lambda who, to: who.ask("try", what={"it": to})["it"][0]
    to_two, to_home = [node.address("two"), 8080], [HOME, 8000]
    one.ask("hold", **{"as": "call", "to": to_two})
    one.ask("hold", **{"as": "home", "to": to_home})
    took = [put_in_place(lambda: node.call("three", "two", 8080), lambda: says(three, ["two", 8080]).startswith("two sees"), "a new call does not hold")]
    took.append(put_in_place(lambda: node.drop("one calls two"), lambda: says(one, to_two) == "refused", "a call taken away still holds"))
    node.until("its name stays", lambda: says(one, ["two", 8080]) == "no name", 2)

    def without_home():
        node.items["one"]["Instance"]["outside"] = of_one[1:]
    took.append(put_in_place(without_home, lambda: says(one, to_home) == "refused", "a destination taken away still holds"))

    def with_home():
        node.items["three"]["Instance"]["outside"] = [prefix_to(HOME, 32)]
    took.append(put_in_place(with_home, lambda: says(three, to_home).startswith("outside"), "a new destination does not hold"))
    ok.is_so("a call and a destination, each given and taken away, hold in " + ", ".join(f"{t * 1000:.0f}" for t in took) + " ms", max(took) < 1, took)
    ok.equal("what was open stays open", [one.ask("say", **{"as": k, "text": "still"}) for k in ("call", "home")], ["two heard still", "outside heard still"])
    ok.equal("nothing was started again", {n: node.ready(n) for n in before}, before)
    node.call("one", "two", 8080)
    node.items["one"]["Instance"]["outside"] = of_one
    node.drop("three calls two")
    node.items["three"]["Instance"]["outside"] = []
    node.set()
    node.until("the call does not come back", lambda: says(one, to_two).startswith("two"))
    node.until("three still reaches two", lambda: says(three, to_two) == "refused")

    link = link_of(before["two"])
    run("ip", "link", "set", link, "mtu", "1300")
    one.ask("hold", **{"as": "big", "to": to_two})
    one.ask("say", **{"as": "big", "text": "small"})
    ok.equal("a packet too big for the way is told of, and what it was part of arrives", one.ask("say", **{"as": "big", "text": "take 200000", "then": 200000}), "took 200000")
    run("ip", "link", "set", link, "mtu", "1500")

    # A folder that is held open keeps its filesystem in use, so its end cannot be taken.
    put("over", outside=[internet])
    node.call("one", "over", 8080)
    node.set()
    over, = ready("over")
    to_over, link = [node.address("over"), 8080], link_of(over)
    node.until("what is called does not answer", lambda: says(one, to_over).startswith("over"))
    folder = os.open(f"{STATE}/x/{over}/f", os.O_RDONLY | os.O_DIRECTORY)
    # Beside it a newer one, which is never ready, so that nothing is sent to it yet.
    put("over", outside=[internet], ports=[8080, CONTROL, 9999])
    node.set()
    node.until("no newer one starts", lambda: len(node.executions("over", "Running")) == 2)
    with open(f"{SLICE}/i-{over}/cgroup.kill", "w") as f:
        f.write("1")
    node.until("its end is taken all the same", lambda: "its end cannot be taken" in read(W + "/agent.log"))
    ok.equal("one that is over, while something of it is left: its link, the rules for it",
             (os.path.exists("/sys/class/net/" + link), link in run("nft", "list", "table", "inet", "nextgen").stdout), (False, False))
    node.until("the newer one gets nothing", lambda: says(one, to_over).startswith("over"), 10)
    ok.is_so("and the newer one, now alone, is called in its place", not node.ends_of("over"))
    node.drop("one calls over", "over")
    node.set()
    os.close(folder)
    node.until("its end is never taken", lambda: node.ends_of("over"))

    print("3. an application on IPv4 alone")
    on_ipv4 = ["/bin/python3", "-I", "/peer.py"]
    node.put("mute", image, on_ipv4 + ["mute", str(CONTROL), "v4:8080"], ports=[8080], memory=96 << 20)
    node.set()
    silent = lambda: [e["phase"]["Running"]["readiness"].get("NotReady", {}).get("ports") for e in node.executions("mute", "Running")]
    node.until("one with no relay is not told as that", lambda: silent() == [[{"port": 8080, "answers": "OnlyIpv4"}]])
    ok.is_so("where no relay is declared, that is what is said of it, and no program runs for it", not os.path.exists(f"{SLICE}/relay"))
    node.drop("mute")
    for name in ("old", "older"):
        node.put(name, image, on_ipv4 + [name, str(CONTROL), "v4:8080", "v4:8081", "v4:8082"], ports=[ipv4(8080), ipv4(8082), CONTROL], memory=96 << 20)
    node.call("one", "old", 8080)
    node.call("two", "old", 8080)
    node.set()
    ready("old", "older")
    to_old, at_old = [node.address("old"), 8080], peer("old").ask("ipv4", to="198.18.255.254")
    node.until("no relay", lambda: says(one, to_old).startswith("old"), 10)
    ok.equal("with its relay, one that may call it: by address and by name", [says(one, to_old), says(one, ["old", 8080])], ["old sees 198.18.255.254"] * 2)
    tries = {"it": to_old, "its port that no call names": [to_old[0], 8082], "its port that is not declared": [to_old[0], 8081], "it in the pool": [at_old, 8080],
             "the relay itself": [NODE, RELAY], "the relay over the link": ["fe80::1%eth0", RELAY, 1], "the relay in the pool": ["198.18.255.254", RELAY]}
    refused = lambda who, but=(): {k: v for k, v in peer(who).ask("try", what=tries).items() if k not in but and (v[0] != "refused" or v[1] >= AT_ONCE) and "over the link" not in k or "sees" in v[0] and k not in but}
    ok.equal("one that may call another port of it, or none, as another tenant's: not refused at once", (refused("one", ["it"]), refused("three")), ({}, {}))
    got = outside.ask("try", what={k: v + [1] for k, v in tries.items() if "%" not in str(v)})
    ok.equal("a machine outside: reached", {k: v for k, v in got.items() if v[0] not in ("timed out", "refused")}, {})
    ok.equal("the node itself", on_node.ask("try", what={"it": to_old})["it"][0], "old sees 198.18.255.254")
    tries = {"it": to_old, "it in the pool": [at_old, 8080], "another relayed port there": [at_old, 8082], "one there that is not": [at_old, 8081], "the relay itself": [NODE, RELAY]}
    may = {"the gateway": set(), "the relay": {"it in the pool", "another relayed port there"}, "the resolver": set(), "the fetcher": set()}
    users_reach(tries, may)
    node.items["gateway"] = {"Gateway": {"id": "cd" * 16, "address": "127.0.0.9", "root": None}}
    node.items["route"] = {"Route": {"id": "ab" * 16, "gateway": "cd" * 16, "host": "page.test", "who": "Public", "certificate": None, "port": 8080,
                                     "backends": [{"instance": node.items["old"]["Instance"]["id"], "address": to_old[0]}]}}
    relay = pids("relay")
    node.set()
    node.until("the gateway does not serve", lambda: node.report["gateways"] and node.report["gateways"][0]["phase"] == "Serving")
    print("   with a route to it")
    users_reach(tries, may | {"the gateway": {"it"}})
    one.ask("hold", **{"as": "relayed", "to": to_old})
    node.drop("gateway", "route")
    node.set()
    node.until("the gateway stays", lambda: not node.report["gateways"])
    ok.equal("a gateway comes and goes, and the relay goes on in the same process", (one.ask("say", **{"as": "relayed", "text": "still"}), pids("relay")), ("old heard still", relay))
    status = dict(l.split(":\t", 1) for l in read(f"/proc/{relay[0]}/status").splitlines() if ":\t" in l)
    ok.is_so("a process of a user of its own, with no capability", len(relay) == 1 and set(status["Uid"].split()) == {str(RELAY_USER)} and int(status["CapEff"], 16) == 0 == int(status["CapBnd"], 16), status)
    ok.equal("a large body passes whole", one.ask("say", **{"as": "relayed", "text": "take 3000000", "then": 3000000}), "took 3000000")

    send(node.ready("three"), [packet(source, to_old[0], 3100 + n, 8080) for n, source in enumerate((node.address("one"), to_old[0], NODE, node.address("three")))])
    send(node.ready("one"), [packet(node.address("one"), to_old[0], 3110, 8080)])
    time.sleep(0.3)
    ok.equal("first packets with the source of one that may call, the callee's, the node's, its own, and one that is right: those followed", [p for p in (3100, 3101, 3102, 3103, 3110) if p in tracked()], [3110])

    node.call("one", "older", 8080)
    put_in_place(lambda: None, lambda: says(one, [node.address("older"), 8080]).startswith("older"), "a second relay does not hold")
    ok.equal("from one port of its own to two that are relayed", [one.ask("hold", **{"as": f"port {n}", "to": [node.address(n), 8080], "from": 23456}) for n in ("old", "older")], ["old sees 198.18.255.254", "older sees 198.18.255.254"])
    put_in_place(lambda: node.drop("one calls old"), lambda: says(one, to_old) == "refused", "a call taken away still holds")
    ok.equal("a call taken away: what is open stays", one.ask("say", **{"as": "relayed", "text": "still"}), "old heard still")
    node.call("one", "old", 8080)
    put_in_place(lambda: None, lambda: says(one, to_old).startswith("old"), "the call does not come back")

    got = collections.Counter(two.ask("hold many", **{"as": "many", "to": to_old, "count": 400}))
    ok.equal("400 connections that one holds: those relayed", got["old sees 198.18.255.254"], 250)
    took = one.ask("try", what={str(n): to_old for n in range(50)})
    ok.is_so(f"beside them, another's 50 are, in {max(ms for _, ms in took.values())} ms at most", all(w.startswith("old") for w, _ in took.values()), took)
    two.ask("let go", **{"as": "many"})
    two.ask("loop", **{"as": "churn", "what": {str(n): to_old for n in range(40)}, "pause": 0})
    time.sleep(3)
    took = [one.ask("try", what={"it": to_old})["it"] for _ in range(50)]
    churn = sum(sum(v.values()) for v in two.ask("loop ends", **{"as": "churn"}).values())
    ok.is_so(f"beside {churn} that one opens and closes, another's 50 are, in {max(ms for _, ms in took)} ms at most", all(w.startswith("old") for w, _ in took), took)

    one.ask("loop", **{"as": "relay", "what": {"it": to_old}, "pause": 0.01})
    os.kill(int(relay[0]), 9)
    time.sleep(3)
    got = one.ask("loop ends", **{"as": "relay"})["it"]
    ok.is_so(f"its program is killed: those open end, and those that come wait for the next: {got}", got.get("old sees 198.18.255.254", 0) > 20 and sum(got.values()) - got["old sees 198.18.255.254"] <= 1
             and pids("relay") not in ([], relay), got)
    long = [s for port, (s, state) in tracked().items() if state in (7, 8) and s > 10 and port not in earlier]
    ok.is_so(f"of what is over, {len(long)} are followed for longer than 10 s, beside the {churn} that were opened", len(long) < churn // 3, len(long))
    one.ask("hold", **{"as": "relayed", "to": to_old})
    ended = node.ready("old")
    with open(f"{SLICE}/i-{ended}/cgroup.kill", "w") as f:
        f.write("1")
    node.until("its end is not told", lambda: node.ends_of("old"))
    ok.is_so("the application is gone: so is what was open to it", "heard" not in (got := one.ask("say", **{"as": "relayed", "text": "still"})), got)
    node.drop("old", "older", "one calls old", "two calls old", "one calls older")
    node.set()
    node.until("with nothing to relay its program stays", lambda: not os.path.exists(f"{SLICE}/relay"))

    print("4. names")
    named = peer("named")
    dns = lambda who, name, **more: who.ask("dns", server=NODE, name=name, **more)
    ok.equal("the address of a name, before it is looked up", says(named, [PUBLIC, 8000]), "refused")
    ok.equal("the name", says(named, ["pub.test", 8000]), "outside sees " + BESIDE)
    ok.equal("its address then, and another port of it", [says(named, [PUBLIC, 8000]), says(named, [PUBLIC, 8001])], ["outside sees " + BESIDE, "refused"])
    ok.is_so("for no other", says(three, [PUBLIC, 8000]) == "refused" == says(one, [PUBLIC, 8000]))
    got = dns(named, "pub.test")
    ok.is_so(f"an answer that holds 3 s is held 30 s, and says how long is left ({got['ttl']} s)", got["code"] == 0 and got["addresses"] == [PUBLIC] and 25 < got["ttl"] <= 30, got)
    ok.equal("the machine's name server was asked", world.asked["pub.test"], 1)
    ok.equal("over a connection", dns(named, "PUB.test", connected=True)["addresses"], [PUBLIC])
    ok.equal("an IPv6 address of it: none, and it exists", {k: v for k, v in dns(named, "pub.test", kind=28).items() if k in ("code", "addresses")}, {"code": 0, "addresses": []})
    got = [dns(who, name) for who, name in ((named, "undeclared.test"), (three, "pub.test"), (named, "gone.test"), (named, "two"))]
    ok.is_so("undeclared, declared by another, unknown, a workload: no such name, and at once", all(g.get("code") == 3 and g["ms"] < AT_ONCE for g in got), got)
    ok.equal("the undeclared one was asked of no server", world.asked["undeclared.test"], 0)
    ok.equal("a private address, declared by its name alone", dns(named, "home.test")["addresses"], [])
    ok.equal("and with the prefix it is in", dns(one, "home.test")["addresses"], [HOME])
    ok.equal("public, private, metadata, pool and loopback behind one name", dns(named, "mixed.test")["addresses"], [PUBLIC])
    ok.equal("one that stands for another", dns(named, "alias.test")["addresses"], [PUBLIC])
    got = dns(named, "many.test")
    ok.is_so("120 addresses, which no datagram holds: the first 16", len(got.get("addresses", [])) == 16 and got["addresses"][0] == PUBLIC, got)
    flood = threading.Thread(target=dns, args=(three, "pub.test"), kwargs={"flood": 50000})
    flood.start()
    took = [dns(named, "pub.test") for _ in range(20)]
    ok.is_so(f"beside one that sends 50,000 questions, another has its answers in {max(t['ms'] for t in took)} ms at most",
             flood.is_alive() and all(t.get("addresses") == [PUBLIC] and t["ms"] < AT_ONCE for t in took), took)
    flood.join()
    before = world.asked["pub.test"]
    ok.equal("what one has looked up is not known for another: the server is asked again", (dns(one, "pub.test")["addresses"], world.asked["pub.test"] - before), ([PUBLIC], 1))
    got = dns(named, "pub.test", connected=True, flood=400)
    ok.is_so(f"400 questions over one connection take {got['ms']} ms: 200 at once, and then 100 a second", got.get("addresses") == [PUBLIC] and 1800 < got["ms"] < 6000, got)
    ok.equal("a name whose address will change", says(named, ["moves.test", 8000]), "outside sees " + BESIDE)
    opened = time.monotonic()
    put_in_place(lambda: node.call("three", "two", 8081), lambda: says(three, ["two", 8081]).startswith("two"), "a new call does not hold")
    ok.equal("its address stays open when the rules are filled anew", says(named, [FIRST, 8000]), "outside sees " + BESIDE)
    node.drop("three calls two")
    put_in_place(lambda: None, lambda: says(three, [node.address("two"), 8081]) == "refused", "a call that was taken away holds")

    print("5. a taken gVisor process")
    a, b = node.address("one"), node.address("two")
    execution, callee = node.ready("one"), node.ready("two")
    mac = run("ip", "-n", "ng-" + execution, "-o", "link", "show", "eth0").stdout.split("link/ether ")[1].split()[0]
    octets = [int(x, 16) for x in mac.split(":")]
    near = "fe80::" + ":".join(f"{x:x}" for x in struct.unpack(">4H", bytes([octets[0] ^ 2, *octets[1:3], 0xff, 0xfe, *octets[3:]])))
    listens = {n: subprocess.Popen(["ip", "netns", "exec", n, "python3", "-Ic", HEAR], stdout=subprocess.PIPE, text=True) for n in ("ng-" + callee, "ng-" + execution, "ng-" + node.ready("three"), OUTSIDE)}
    heard = collections.defaultdict(list)
    for n, p in listens.items():
        p.stdout.readline()
        threading.Thread(target=lambda p=p, n=n: [heard[n].append(l.strip()) for l in p.stdout], daemon=True).start()
    cases = [("its own, which is true", a, b), ("its own over IPv4, which is true", pool["one"], HOME), ("another instance's", node.address("three"), b), ("the callee's own", b, b), ("the node's", NODE, b),
             ("nobody's", PREFIX + ":0:dead::1", b), ("one outside", HOME6, b), ("the node's on the link", "fe80::1", b), ("its own on the link", near, b), ("none", "::", b), ("loopback", "::1", b),
             ("the node's, to the node", NODE, NODE), ("another's over IPv4", pool["three"], HOME), ("the node's over IPv4", lan, HOME), ("the node's in the pool", "198.18.255.254", HOME),
             ("loopback over IPv4", "127.0.0.1", HOME), ("one of the home", "192.0.2.11", HOME), ("IPv4 in the pool, to the node", pool["three"], lan)]
    counted = lambda: sum(int(l.split("packets ")[1].split()[0]) for l in run("nft", "list", "chain", "inet", "nextgen", "source").stdout.splitlines() if "packets" in l)
    dropped = counted()
    # Ports that no program here or there chooses by itself.
    sent = [(case, 3000 + n, packet(source, to, 3000 + n, 8080 if ":" in to else 8000)) for n, (case, source, to) in enumerate(cases)]
    send(execution, [p for _, _, p in sent])
    time.sleep(0.5)
    ports = tracked()
    arrived = {port for n, lines in heard.items() if n != "ng-" + execution for l in list(lines) for port in (3000 + n for n in range(len(cases))) if f"{port:04x}{8080:04x}" in l or f"{port:04x}{8000:04x}" in l}
    for case, port, _ in sent:
        true = "which is true" in case
        ok.equal(f"with a source that is {case}: arrives, is followed", (port in arrived, port in ports), (true, true))
    # But for the two that are true, and loopback, which the kernel drops.
    ok.equal("dropped before anything else reads them", counted() - dropped, len(cases) - 3)
    # What the kernel lets pass without a connection of its own. Each carries words for whoever listens.
    c, told = node.address("three"), []
    for n, (what, who, message) in enumerate([
            ("a neighbor's question to an instance it does not call", "one", lambda w: icmp(a, c, 135, 0, bytes(4) + socket.inet_pton(socket.AF_INET6, c) + b"\x0e\x03" + w)),
            ("a neighbor's answer to it", "one", lambda w: icmp(a, c, 136, 0, bytes(4) + socket.inet_pton(socket.AF_INET6, a) + b"\x02\x03" + w)),
            ("an error that quotes a connection of two others", "three", lambda w: icmp(c, a, 2, 0, struct.pack(">I", 1280) + packet(a, b, 3000, 8080)[1] + w)),
            ("one that quotes another's to the outside", "three", lambda w: icmp(pool["three"], HOME, 3, 4, struct.pack(">2H", 0, 1280) + packet(HOME, pool["one"], 8000, 3001)[1] + w)),
            ("one that quotes its own, which is right", "two", lambda w: icmp(b, a, 2, 0, struct.pack(">I", 1280) + packet(a, b, 3000, 8080)[1] + w)),
            ("one that quotes its own to the outside, which is right", "one", lambda w: icmp(pool["one"], HOME, 3, 4, struct.pack(">2H", 0, 1280) + packet(HOME, pool["one"], 8000, 3001)[1] + w))]):
        words = b"words for another %04d" % n
        send(node.ready(who), [message(words)])
        told.append((what, words.hex(), who))
    time.sleep(0.5)
    for what, words, who in told:
        ok.equal(f"{what}: arrives", any(words in l for n, lines in heard.items() for l in list(lines) if n != "ng-" + node.ready(who)), "which is right" in what)
    # A taken resolver has the socket that it answers on, which the agent opened as root.
    resolver = [int(p) for p in pids("resolver")]
    given = answers_on(resolver[0])
    for n, (what, by) in enumerate([("the node's own address", NODE), ("another of the machine's", "2001:db8:77::1")]):
        words = b"words from port 53 %04d" % n
        try:
            given.sendmsg([words], [(socket.IPPROTO_IPV6, socket.IPV6_PKTINFO, socket.inet_pton(socket.AF_INET6, by) + bytes(4))], 0, (HOME6, 8000))
        except PermissionError:
            pass  # what the rules drop on its way out
        time.sleep(0.3)
        ok.equal(f"the resolver's socket sends to a machine that asked nothing, from {what}: arrives", any(words.hex() in l for l in list(heard[OUTSIDE])), False)
    given.close()
    for p in listens.values():
        p.kill()
        p.wait()
    link, before = link_of(execution), neighbors(link_of(execution))
    claims = lambda who: struct.pack(">2H2BH", 1, 0x0800, 6, 4, 1) + bytes(octets) + socket.inet_aton(who) + bytes(6) + socket.inet_aton("198.18.255.254")
    send(execution, [(0x0806, claims(f"198.18.{200 + n // 250}.{1 + n % 250}")) for n in range(1500)])
    time.sleep(0.5)
    ok.is_so("of 1,500 machines that one says are on its link the node remembers none, since it has one table for all links", neighbors(link) <= max(before, 1), neighbors(link))

    # First packets without end, to where it may connect: the kernel's table has room for the others.
    size = int(read(ROOM))
    start = int(read("/proc/sys/net/netfilter/nf_conntrack_count"))
    many = [packet(pool["two"], f"{WIDE}{port % 16}", port, 8000) for port in range(20000, 60000)]
    most = 0
    flood = threading.Thread(target=send, args=(node.ready("two"), many, 25))
    flood.start()
    while flood.is_alive():
        most = max(most, int(read("/proc/sys/net/netfilter/nf_conntrack_count")) - start)
        time.sleep(0.05)
    ok.is_so(f"of 1,000,000 first packets that one sends, at most {most} connections are followed at a time, of the {size} there is room for", size // 32 < most < size // 5, most)
    ok.is_so("and another connects as before", says(one, to_two).startswith("two") and says(one, to_home).startswith("outside"))
    time.sleep(1)
    over = [s for p, (s, state) in tracked().items() if state in (7, 8) and p in range(20000, 32768) and p not in earlier]
    ok.is_so(f"{len(over)} that are over are still followed, none for longer than 10 s", over and max(over) <= 10, sorted(over)[-20:])

    node.set()
    print("   a tenant of many executions")
    greedy = [f"greedy {n}" for n in range(16)]
    for n in greedy:
        node.put(n, image, ["/bin/sh", "-c", "exec sleep 1000000"], tenant="9d" * 16, memory=32 << 20, outside=[internet])
    node.set()
    from_ = dict(zip(greedy, ready(*greedy)))
    sources = {e: next(w for w in run("ip", "-4", "route", "show", "table", "all", "dev", link_of(e)).stdout.split() if w.startswith("198.18.") and w != "198.18.255.254") for e in from_.values()}

    def flooded(to, enough, tries, window=65535, times=25, each=8000, pause=0):
        """All of them open connections to these addresses. The most that the kernel follows of theirs, and once that is
        `enough`, what comes of these tries of others meanwhile, each with its time."""
        floods = [threading.Thread(target=send, args=(e, [packet(source, to[port % len(to)], port, 8000, window) for port in range(20000, 20000 + each)], times, pause)) for e, source in sources.items()]
        most, took = 0, []
        [f.start() for f in floods]
        while any(f.is_alive() for f in floods):
            most = max(most, held(sources.values()))
            if most > enough:
                got = [who.ask("try", what={"it": where})["it"] for who, where, _ in tries]
                took.append((all(said.startswith(name) for (said, _), (*_, name) in zip(got, tries)), max(ms for _, ms in got)))
            time.sleep(0.05)
        return most, took

    # `two` is another tenant's, and asks for the same address and port. What is over makes room for it, so
    # theirs stay open: each is begun once, since one that is refused a second time is over. They come over
    # 30 s, for a tenant begins half of what it may have open at once, and the rest in ten; and slowly, since
    # a machine of two processors that is flooded faster lets a tenant begin less than its part.
    time.sleep(11)  # what is over of the flood before is followed no more, and is not in the count
    most, took = flooded([PUBLIC], 7000, [(two, [PUBLIC, 8000, 1], "outside")], MUTE, 1, 10000, 0.003)
    ok.is_so(f"16 executions of one tenant hold {most} of the 64512 ports toward one destination", 7000 < most <= 64512 // 4, most)
    ok.is_so(f"and another tenant's new connection to it opens each of {len(took)} times meanwhile, in {max((ms for _, ms in took), default=0)} ms at most", took and all(good for good, _ in took), collections.Counter(good for good, _ in took))
    time.sleep(11)  # what a tenant may begin at once comes back whole in 10 s
    most, took = flooded([f"{WIDE}{n}" for n in range(16)], size // 12, [(one, to_two, "two"), (one, to_home, "outside")])
    ok.is_so(f"16 executions of one tenant, whose own parts are the whole table, hold {most} of {size} together", size // 12 < most <= size // 4, most)
    ok.is_so(f"and another tenant's new connection opens each of {len(took)} times meanwhile, in {max((ms for _, ms in took), default=0)} ms at most", took and all(good for good, _ in took), took)
    node.drop(*greedy)
    node.set()
    node.until("they do not go", lambda: not any(node.executions(n) for n in greedy), 60)

    print("6. the resolver ends, and the agent")
    status = dict(l.split(":\t", 1) for l in read(f"/proc/{resolver[0]}/status").splitlines() if ":\t" in l) if resolver else {}
    ok.is_so("the resolver is one process, of a user of its own, with no capability and no way to gain one", len(resolver) == 1 and set(status["Uid"].split()) == {str(RESOLVER_USER)}
             and int(status["CapEff"], 16) == 0 == int(status["CapBnd"], 16) and status["NoNewPrivs"] == "1" and status["Seccomp"] == "2", status)
    os.mkdir(W + "/disk")
    run("mount", "-t", "tmpfs", "disk", W + "/disk")
    # Only its number is kept: a socket held here would stay open after the kill, and the kernel would
    # give it a part of the questions, which nobody reads there.
    with answers_on(resolver[0]) as first:
        had = os.fstat(first.fileno()).st_ino
    os.kill(resolver[0], 9)
    got = dns(named, "pub.test")
    again = "timed out" in got.get("error", "")  # lost with the socket of the one that ended, as below
    if again:
        got = dns(named, "pub.test")
    ok.is_so(f"it was killed: a question meanwhile is answered in {got['ms']} ms{', asked again' if again else ''}", got.get("addresses") == [PUBLIC], got)
    pid = pids("resolver")[0]
    anew = answers_on(int(pid))
    ok.is_so("the next has another socket, not the one that the first had", os.fstat(anew.fileno()).st_ino != had)
    anew.close()
    mounted = lambda: {l.split()[4]: l.split()[5].split(",")[0] for l in read(f"/proc/{pid}/mountinfo").splitlines()}
    before = mounted()
    run("umount", W + "/disk")
    ok.equal("the machine's folders are read-only to it, and a disk that the machine lets go of it does too", (before["/"], before[W + "/disk"], W + "/disk" in mounted()), ("ro", "ro", False))
    node.slow_tools("ip", "nft", "mount")
    three.ask("loop", **{"as": "tries", "what": forbidden, "pause": 0.01})
    one.ask("loop", **{"as": "calls", "what": {"it": to_two}, "pause": 0.01})
    one.ask("hold", **{"as": "over it", "to": to_two})
    node.kill_agent()
    ok.equal("with no agent, what is known is answered", dns(named, "pub.test").get("addresses"), [PUBLIC])
    node.start_agent(node.slow)
    reports = node.reports
    node.until("the next agent has no session", lambda: node.reports > reports)
    time.sleep(1)
    seen = read(node.calls)
    took = [dns(named, "pub.test") for _ in range(100)]
    ok.is_so("100 questions for a name whose address is open start no tool", read(node.calls) == seen and all(t.get("addresses") == [PUBLIC] for t in took), read(node.calls)[len(seen):])
    kills = 0
    for tool, times in [("nft", 1), ("ip", 1), ("ip", 2), ("ip", 3), ("ip", 4), ("ip", 5), ("ip", 6), ("mount", 1)]:
        kills += 1
        node.drop(f"late {kills - 1}")
        put(f"late {kills}", early=forbidden, outside=[name_to("pub.test")])
        (node.call if kills % 2 else lambda *_: node.drop("three calls one"))("three", "one", 8080)
        node.killed_in(tool, times)
        node.start_agent(node.slow)
        ready(f"late {kills}")
        early = peer(f"late {kills}").ask("early")
        ok.is_so(f"killed in {tool} number {times} of a start: the one that starts reaches nothing at any time", all("sees" not in w for v in early.values() for w in v), early)
    got = three.ask("loop ends", **{"as": "tries"})
    ok.is_so(f"nor did three, over {kills} kills and {sum(sum(v.values()) for v in got.values())} tries", all("sees" not in w for v in got.values() for w in v), got)
    got = one.ask("loop ends", **{"as": "calls"})["it"]
    ok.equal(f"what one may call answered it each of {sum(got.values())} times", list(got), ["two sees " + a])
    ok.equal("and a connection stayed open over all of it", one.ask("say", **{"as": "over it", "text": "still"}), "two heard still")
    node.put("old", image, on_ipv4 + ["old", str(CONTROL), "v4:8080"], ports=[ipv4(8080), CONTROL], memory=96 << 20)
    node.call("one", "old", 8080)
    node.set()
    ready("old")
    node.until("no relay for a new one", lambda: says(one, to_old).startswith("old"), 10)
    one.ask("hold", **{"as": "relayed", "to": to_old})
    relay = pids("relay")
    one.ask("loop", **{"as": "relay", "what": {"it": to_old}, "pause": 0.01})
    node.kill_agent()
    time.sleep(0.5)
    reports = node.reports
    node.start_agent(node.slow)
    node.until("the next agent has no session", lambda: node.reports > reports)
    time.sleep(1.5)
    got = one.ask("loop ends", **{"as": "relay"})["it"]
    ok.equal(f"the agent is replaced: each of {sum(got.values())} is answered, one that is open stays, and the process is the same",
             (list(got), one.ask("say", **{"as": "relayed", "text": "still"}), pids("relay")), (["old sees 198.18.255.254"], "old heard still", relay))
    ok.is_so("and it is ready all the while, for the next agent too", node.ready("old"))
    node.items["gateway"] = {"Gateway": {"id": "ce" * 16, "address": "127.0.0.9", "root": None}}
    node.set()
    node.until("the gateway does not serve", lambda: node.report["gateways"] and node.report["gateways"][0]["phase"] == "Serving" and answers_80())
    asked, lost, over = [], [], threading.Event()

    def ask_on():
        while not over.is_set():
            got = dns(named, "pub.test")
            # One that comes in the moment before the agent sees its resolver end is lost with that one's
            # socket, which no other program gets. Whoever asks names asks again.
            if "timed out" in got.get("error", ""):
                lost.append(got)
                got = dns(named, "pub.test")
            asked.append(got)
            time.sleep(0.02)  # the rules let 100 a second through
    # The first of them is of an agent before.
    asking = threading.Thread(target=ask_on)
    asking.start()
    stays = []
    programs = ("resolver", "edge", "relay")
    for n in range(40):
        killed = "relay" if n % 2 else programs[n // 2 % 2]
        was, beside = pids(killed), [pids(p) for p in programs if p != killed]
        os.kill(int(was[0]), 9)
        node.until(f"{killed} does not come back", lambda: pids(killed) not in ([], was) and dns(named, "pub.test").get("addresses") == [PUBLIC]
                   and answers_80() and says(one, to_old).startswith("old"), 10)
        stays.append([pids(p) for p in programs if p != killed] == beside and (killed == "relay" or one.ask("say", **{"as": "relayed", "text": "still"}) == "old heard still"))
        if killed == "relay":
            one.ask("hold", **{"as": "relayed", "to": to_old})
    over.set()
    asking.join()
    ok.equal("the relay killed 20 times, the resolver and the gateway 10 times each: each comes back with all it served, and the others go on with what is open", stays, [True] * 40)
    ok.is_so(f"each of {len(asked)} questions meanwhile is answered, {len(lost)} of them when asked again", asked and all(a.get("addresses") == [PUBLIC] for a in asked) and len(lost) <= 10,
             (lost, [a for a in asked if a.get("addresses") != [PUBLIC]][:5]))
    sockets = {p: run("find", f"/proc/{pids(p)[0]}/root/run/", "-type", "s", "-printf", "%P\\n").stdout.split() for p in programs}
    ok.equal("of the sockets in the machine's /run each sees its own", sockets, {p: [f"{RUN}/{p}/agent.sock".removeprefix("/run/")] for p in programs})
    rests = {p: next(l.split(":")[1].strip() for l in read(f"/proc/{pids(p)[0]}/status").splitlines() if l.startswith("VmRSS")) for p in programs}
    print(f"   resident, with little to do: {rests}")
    # A name server of the machine's own, which was there first: the agent cannot have the port.
    node.kill_agent()
    os.kill(int(pids("resolver")[0]), 9)
    others, theirs = [], socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    node.until("the port is not free", lambda: not pids("resolver"))
    theirs.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)  # the machine's own has the port over IPv4

    def bound():
        try:
            theirs.bind(("::", 53))
        except OSError:
            return False
        return True
    # A process that ends is out of its group before its sockets are closed.
    node.until("the port stays taken", bound)
    listens = socket.create_server(("::", 53), family=socket.AF_INET6)
    for s in theirs, listens:
        s.setblocking(False)
    reports = node.reports
    node.start_agent(node.slow)
    node.until("the next agent has no session", lambda: node.reports > reports)
    node.until("nothing is said of the port", lambda: "no name outside the cluster can be looked up here" in read(W + "/agent.log"))
    got = [dns(named, "pub.test", connected=c) for c in (False, True)]
    for what in (lambda: theirs.recv(100)), listens.accept:
        try:
            others.append(what())
        except BlockingIOError:
            pass
    ok.is_so("another name server that has port 53 of every address of the machine: no instance reaches it", all("refused" in g.get("error", "").lower() for g in got) and not others, (got, others))
    theirs.close(), listens.close()
    node.until("the resolver does not get its port once it is free", lambda: dns(named, "pub.test").get("addresses") == [PUBLIC], 10)
    node.drop("old", "one calls old", "gateway")
    node.set()
    node.until("with nothing to relay its program stays", lambda: not os.path.exists(f"{SLICE}/relay"))
    count, agents, crossed = node.crossed()
    ok.equal(f"of {count} tools of {agents} agents, those that ran beside one of an agent before", crossed, [])

    print("7. rules that fail to load")
    node.until("an agent has no set", lambda: node.report["applied"])
    open(W + "/broken", "w").close()
    applied = node.report["applied"]
    node.call("three", "two", 8080)
    node.drop("one calls two", f"late {kills}")
    put("new")
    node.set()
    fault = node.until("the new one is said to start", lambda: node.failure("new"))
    time.sleep(2)
    ok.is_so("the ones before stay", says(three, to_two) == "refused" and says(one, to_two).startswith("two"))
    ok.is_so("nothing new starts, and why is said", "Tool" in str(fault["reason"]) and not node.executions("new", "Running"), fault)
    ok.equal("the set is not reported as applied", node.report["applied"], applied)
    os.unlink(W + "/broken")
    node.until("the set is not applied after", lambda: node.report["applied"] != applied, 10)
    ok.is_so("once they load, all of it holds", says(three, to_two).startswith("two") and says(one, to_two) == "refused")
    ready("new")

    print("8. rules of another program")
    # As when a firewall is loaded again, which empties everyone's.
    run("nft", "delete", "table", "inet", "nextgen")
    t = time.monotonic()
    node.until("the rules do not come back", lambda: "inet nextgen" in run("nft", "list", "tables").stdout, 5)
    ok.is_so(f"that take ours away: they are back after {(time.monotonic() - t) * 1000:.0f} ms, 200 of them this script's", says(three, to_home) == "refused" and says(one, to_home).startswith("outside"))
    open(W + "/broken", "w").close()
    run("nft", "delete", "table", "inet", "nextgen")
    time.sleep(1.5)
    os.unlink(W + "/broken")
    node.until("rules that could not be put back at once never are", lambda: "inet nextgen" in run("nft", "list", "tables").stdout, 5)
    ok.is_so("and also when they do not load at first", says(three, to_home) == "refused" and says(one, to_home).startswith("outside"))
    # Another's rules that look at connections have the kernel follow them while ours are gone.
    run("nft", "-f", "-", input="table inet other {\n chain looks { type filter hook prerouting priority 0; ct state established accept; }\n}\n")
    three.ask("hold", **{"as": "before", "to": to_two})
    open(W + "/broken", "w").close()
    run("nft", "delete", "table", "inet", "nextgen")
    got = one.ask("hold", **{"as": "meanwhile", "to": to_two})
    os.unlink(W + "/broken")
    node.until("rules that were taken away do not come back", lambda: "inet nextgen" in run("nft", "list", "tables").stdout, 5)
    after = one.ask("say", **{"as": "meanwhile", "text": "still"})
    ok.is_so("one that may not call connects while they are gone, and is cut off once they are back", got.startswith("two sees") and "heard" not in after, (got, after))
    ok.equal("what was open before stays", three.ask("say", **{"as": "before", "text": "still"}), "two heard still")
    run("nft", "delete", "table", "inet", "other")
    run("nft", "-f", "-", input="table inet other {\n chain in_its_way { type filter hook forward priority 10; policy drop; }\n}\n")
    node.kill_agent()
    node.start_agent()
    node.until("nothing is said of them", lambda: "inet other in_its_way" in read(W + "/agent.log"), 20)
    ok.is_so("that drop what is forwarded are named in the log, and stay", "in_its_way" in run("nft", "list", "table", "inet", "other").stdout)
    run("nft", "delete", "table", "inet", "other")

    time.sleep(max(0, opened + 37 - time.monotonic()))
    ok.equal("the address of a name whose answer has run out", says(named, [FIRST, 8000]), "refused")
    ok.equal("the name, now where it has moved to, and there alone", [says(named, ["moves.test", 8000]), says(named, [THEN, 8000]), says(named, [FIRST, 8000])], ["outside sees " + BESIDE] * 2 + ["refused"])

    print("9. what is left")
    node.items.clear()
    node.set()
    node.until("something is left: " + str(left()), lambda: not left(), 40)
    ok.equal("on the machine, its settings included", left(), [])
    ok.end()


main()

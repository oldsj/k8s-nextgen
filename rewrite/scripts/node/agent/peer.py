"""One end of the matrix in net.py: in an instance, in a machine outside, or on the node. It answers on
its ports with who it is and whom it sees, and tries what it is told to on one more, CONTROL.

Usage: peer.py NAME CONTROL PORT...   (udp:PORT for datagrams, v4:PORT on IPv4 alone)
In EARLY, as JSON: what to try from its first moment on, again and again.
"""
import errno, json, os, socket, struct, sys, threading, time

NAME, CONTROL = sys.argv[1], int(sys.argv[2])


def lines(conn):
    with conn, conn.makefile("rb") as f:
        yield from f


def answer(conn, peer):
    try:
        conn.sendall(f"{NAME} sees {peer[0].removeprefix('::ffff:').split('%')[0]}\n".encode())
        with conn.makefile("rb") as f:
            for line in f:
                words = line.split()
                if words and words[0] == b"take":
                    conn.sendall(b"took %d\n" % len(f.read(int(words[1]))))
                else:
                    conn.sendall(NAME.encode() + b" heard " + line)
    except OSError:
        pass
    conn.close()


def serve(port, what, ipv4=False):
    s = socket.create_server(("0.0.0.0", port), backlog=512) if ipv4 else socket.create_server(("::", port), family=socket.AF_INET6, dualstack_ipv6=True, backlog=512)
    while True:
        conn, peer = s.accept()
        threading.Thread(target=what, args=(conn, peer), daemon=True).start()


def datagrams(port):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.bind(("::", port))
    while True:
        _, peer = s.recvfrom(2000)
        s.sendto(NAME.encode(), peer)


def reach(to, source=0):
    """What comes of a connection there, how long that took, and the connection."""
    start, conn = time.monotonic(), None
    try:
        info = socket.getaddrinfo(to[0], to[1], type=socket.SOCK_STREAM)[0]
        conn = socket.socket(info[0])
        conn.settimeout(to[2] if len(to) > 2 else 3)
        if source:
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            conn.bind(("", source))
        conn.connect(info[4])
        got = conn.recv(200).decode().strip() or "closed"
    except socket.gaierror as e:
        got = "no name" if e.errno in (socket.EAI_NONAME, socket.EAI_NODATA) else f"name: {e}"
    except TimeoutError:
        got = "timed out"
    except ConnectionRefusedError:
        got = "refused"
    except OSError as e:
        got = "no way" if e.errno == errno.ENETUNREACH else repr(e)
    return got, round((time.monotonic() - start) * 1000), conn


def all_of(tries):
    """Each by its name, all at once."""
    got = {}

    def one(name, to):
        what, ms, conn = reach(to)
        if conn:
            conn.close()
        got[name] = [what, ms]

    threads = [threading.Thread(target=one, args=t) for t in tries.items()]
    [t.start() for t in threads]
    [t.join() for t in threads]
    return got


class Loop:
    """Tries all of it again and again, and keeps every different answer, with how often it came."""

    def __init__(self, tries, pause):
        self.got, self.over = {name: {} for name in tries}, False
        for name, to in tries.items():
            threading.Thread(target=self.run, args=(name, to, pause), daemon=True).start()

    def run(self, name, to, pause):
        while not self.over:
            what, _, conn = reach(to)
            if conn:
                conn.close()
            self.got[name][what] = self.got[name].get(what, 0) + 1
            time.sleep(pause)


def ask_dns(server, name, kind, connected, flood):
    """Asks for a name with a message made here: the code, the addresses and the time they hold."""
    question = struct.pack(">6H", 0x4e47, 0x0100, 1, 0, 0, 0) + b"".join(bytes([len(p)]) + p for p in name.encode().split(b".")) + b"\0" + struct.pack(">2H", kind, 1)
    start = time.monotonic()
    try:
        if connected:
            with socket.create_connection((server, 53), 3) as c:
                f = c.makefile("rb")
                for _ in range(flood):
                    c.sendall(struct.pack(">H", len(question)) + question)
                    reply = f.read(struct.unpack(">H", f.read(2))[0])
        else:
            c = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
            c.settimeout(3)
            c.connect((server, 53))
            for _ in range(flood):
                c.send(question)
            reply = c.recv(4000)
    except OSError as e:
        return {"error": repr(e), "ms": round((time.monotonic() - start) * 1000)}
    flags, count = struct.unpack(">2x2H", reply[:6])[0], struct.unpack(">6x1H", reply[:8])[0]
    at, addresses, ttl = len(question), [], 0
    for _ in range(count):
        while reply[at] not in (0, 0xc0):
            at += reply[at] + 1
        at += 1 if reply[at] == 0 else 2
        _, _, ttl, length = struct.unpack(">2HIH", reply[at:at + 10])
        addresses.append(socket.inet_ntoa(reply[at + 10:at + 14]))
        at += 10 + length
    return {"code": flags & 15, "addresses": addresses, "ttl": ttl, "ms": round((time.monotonic() - start) * 1000)}


held, loops = {}, {}
early = Loop(json.loads(os.environ["EARLY"]), 0) if "EARLY" in os.environ else None


def control(conn, _):
    for line in lines(conn):
        if not line.startswith(b"{"):
            return  # the machine's own look at what listens
        order = json.loads(line)
        do, reply = order["do"], None
        if do == "try":
            reply = all_of(order["what"])
        elif do == "hold":
            what, _, held[order["as"]] = reach(order["to"], order.get("from", 0))
            reply = what
        elif do == "hold many":
            got = [reach(order["to"]) for _ in range(order["count"])]
            held.update({(order["as"], n): conn for n, (_, _, conn) in enumerate(got)})
            reply = [what for what, _, _ in got]
        elif do == "let go":
            for k in [k for k in held if k[0] == order["as"]]:
                held.pop(k).close()
        elif do == "say":
            c = held[order["as"]]
            try:
                c.settimeout(5)
                c.sendall(order["text"].encode() + b"\n" + b"x" * order.get("then", 0))
                reply = c.recv(200).decode().strip() or "closed"
            except OSError as e:
                reply = repr(e)
        elif do == "loop":
            loops[order["as"]] = Loop(order["what"], order["pause"])
        elif do == "loop so far":
            reply = loops[order["as"]].got
        elif do == "loop ends":
            loops[order["as"]].over = True
            reply = loops.pop(order["as"]).got
        elif do == "early":
            early.over = True
            reply = early.got
        elif do == "ipv4":
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect((order["to"], 9))
            reply = s.getsockname()[0]
        elif do == "dns":
            reply = ask_dns(order["server"], order["name"], order.get("kind", 1), order.get("connected", False), order.get("flood", 1))
        conn.sendall(json.dumps(reply).encode() + b"\n")


for port in sys.argv[3:]:
    kind, _, number = port.rpartition(":")
    threading.Thread(target=datagrams if kind == "udp" else serve, args=(int(number),) if kind == "udp" else (int(number), answer, kind == "v4"), daemon=True).start()
serve(CONTROL, control)

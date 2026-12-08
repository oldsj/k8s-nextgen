#!/usr/bin/env python3
# An on-path attacker for the author's key exchange (4-byte big-endian length framing, three messages).
#   proxy MODE LISTEN_PORT UPSTREAM_HOST UPSTREAM_PORT FILE
#     MODE record : forward everything, save msg1 and msg3 to FILE
#     MODE drop3  : forward msg1 and msg2, swallow msg3 (as a lost packet or a reset would)
#   replay HOST PORT FILE : send the saved msg1 (then the saved msg3) to a responder, report what happens
import socket, struct, sys, time

def rd(s):
    h = b""
    while len(h) < 4:
        c = s.recv(4 - len(h))
        if not c: return None
        h += c
    n = struct.unpack(">I", h)[0]
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: return None
        b += c
    return b

def wr(s, b): s.sendall(struct.pack(">I", len(b)) + b)

def proxy(mode, lport, host, port, path):
    ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", int(lport))); ls.listen(4)
    c, _ = ls.accept()
    u = socket.create_connection((host, int(port)))
    m1 = rd(c); wr(u, m1)
    m2 = rd(u); wr(c, m2)
    m3 = rd(c)
    if mode == "record":
        wr(u, m3)
        tail = u.recv(16)  # the "installed" message, if the responder runs with -ack
        if tail: c.sendall(tail)
        open(path, "wb").write(struct.pack(">I", len(m1)) + m1 + struct.pack(">I", len(m3)) + m3)
        print(f"recorded msg1 {len(m1)} B, msg2 {len(m2)} B, msg3 {len(m3)} B")
    else:
        print(f"forwarded msg1 {len(m1)} B and msg2 {len(m2)} B; swallowed msg3 {len(m3)} B")
    time.sleep(0.5); u.close(); c.close()

def replay(host, port, path):
    d = open(path, "rb").read()
    n1 = struct.unpack(">I", d[:4])[0]; m1 = d[4:4+n1]
    m3 = d[8+n1:]
    s = socket.create_connection((host, int(port)))
    t = time.time(); wr(s, m1); m2 = rd(s)
    print(f"replayed msg1: responder answered with msg2 of {len(m2) if m2 else 0} B after {1000*(time.time()-t):.1f} ms (it did the decapsulation and three ECDHs)")
    wr(s, m3)
    s.settimeout(3)
    try:
        r = s.recv(16)
        print("after replayed msg3: responder sent", r if r else "nothing and closed")
    except socket.timeout:
        print("after replayed msg3: no answer in 3 s")
    s.close()

if __name__ == "__main__":
    if sys.argv[1] == "proxy": proxy(*sys.argv[2:7])
    else: replay(*sys.argv[2:5])

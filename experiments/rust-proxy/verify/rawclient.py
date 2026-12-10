"""Sends one hostile or awkward HTTP/1.1 request over TLS and reports what came back.

  python3 rawclient.py PORT NAME CAFILE CASE [SECONDS TO WAIT FOR THE ANSWER, 3]

Prints the status lines received, the bytes received, and when the server closed.
"""
import socket
import ssl
import sys
import threading
import time

port, name, ca, case = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
wait = float(sys.argv[5]) if len(sys.argv) > 5 else 3.0
H = b"Host: " + name.encode() + b"\r\n"
WS = (b"Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n"
      b"Sec-WebSocket-Key: MDEyMzQ1Njc4OWFiY2RlZg==\r\n")
SMUGGLED = b"0\r\n\r\nGET /smuggled HTTP/1.1\r\n" + H + b"\r\n"
cases = {
    # Both framings. The second request rides in the body if a hop reads Content-Length.
    "cl-te": b"POST / HTTP/1.1\r\n" + H + b"Content-Length: %d\r\nTransfer-Encoding: chunked\r\n\r\n" % len(SMUGGLED)
             + SMUGGLED,
    "te-cl": b"POST / HTTP/1.1\r\n" + H + b"Transfer-Encoding: chunked\r\nContent-Length: 3\r\n\r\n"
             b"5\r\nhello\r\n0\r\n\r\n",
    "cl-cl": b"POST / HTTP/1.1\r\n" + H + b"Content-Length: 3\r\nContent-Length: 5\r\n\r\nhello",
    "te-obfuscated": b"POST / HTTP/1.1\r\n" + H + b"Transfer-Encoding: chunked, identity\r\n\r\n0\r\n\r\n",
    "dup-host": b"GET / HTTP/1.1\r\n" + H + b"Host: b.test\r\n\r\n",
    "dup-host-other-first": b"GET / HTTP/1.1\r\nHost: b.test\r\n" + H + b"\r\n",
    "big-header": b"GET / HTTP/1.1\r\n" + H + b"X-Big: " + b"a" * (70 << 10) + b"\r\n\r\n",
    "big-header-300k": b"GET / HTTP/1.1\r\n" + H + b"X-Big: " + b"a" * (300 << 10) + b"\r\n\r\n",
    "big-header-2m": b"GET / HTTP/1.1\r\n" + H + b"".join(b"X-Big-%d: " % i + b"a" * (60 << 10) + b"\r\n" for i in range(34)) + b"\r\n",
    "many-headers": b"GET / HTTP/1.1\r\n" + H + b"".join(b"X-H-%d: v\r\n" % i for i in range(150)) + b"\r\n",
    "ws-refused": b"GET /ws HTTP/1.1\r\n" + H + WS + b"\r\n",
    "ws-bad101": b"GET /bad101 HTTP/1.1\r\n" + H + WS + b"\r\n",
    "slow": b"GET / HTTP/1.1\r\n" + H + b"X-Slow: " + b"a" * 40,
}
req = cases[case]
ctx = ssl.create_default_context(cafile=ca)
ctx.set_alpn_protocols(["http/1.1"])
raw = socket.create_connection(("127.0.0.1", port))
s = ctx.wrap_socket(raw, server_hostname=name)
t0 = time.monotonic()
got, closed = [b""], [None]


def reader():
    try:
        while True:
            b = s.recv(65536)
            if not b:
                break
            got[0] += b
    except OSError:
        pass
    closed[0] = time.monotonic() - t0


threading.Thread(target=reader, daemon=True).start()
try:
    if case == "slow":  # one byte a second, for at most 30 s
        for i in range(30):
            if closed[0] is not None:
                break
            s.send(req[i:i + 1] if i < len(req) else b"a")
            time.sleep(1)
    else:
        s.sendall(req)
except OSError as e:
    print(f"{case}: send failed after {time.monotonic() - t0:.1f} s: {e.__class__.__name__}")
deadline = time.monotonic() + wait
while closed[0] is None and time.monotonic() < deadline:
    time.sleep(0.05)
status = [l.decode(errors="replace") for l in got[0].split(b"\r\n") if l.startswith(b"HTTP/1.1 ")]
when = f"closed by the server after {closed[0]:.1f} s" if closed[0] is not None else "still open"
print(f"{case}: {status or 'no response'}, {len(got[0])} bytes, {when}")

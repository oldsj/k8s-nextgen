"""A test app that records the raw bytes each proxied connection carries, for probes.sh.

  python3 rawbackend.py PORT LOGFILE

Each connection is read until it has been quiet for 0.3 s, written to LOGFILE, and answered
once: a 101 with a wrong Sec-WebSocket-Accept when the request line has /bad101, otherwise
200 "ok" with Connection: close. A WebSocket handshake therefore gets a 200: an upgrade the
app refuses.
"""
import socket
import sys
import threading

port, path = int(sys.argv[1]), sys.argv[2]
log = open(path, "ab", buffering=0)
lock = threading.Lock()


def handle(c):
    data = b""
    c.settimeout(2.0)
    try:
        while True:
            b = c.recv(65536)
            if not b:
                break
            data += b
            c.settimeout(0.3)
    except (socket.timeout, OSError):
        pass
    with lock:
        log.write(b"=== connection, %d bytes\n" % len(data) + data + b"\n")
    first = data.split(b"\r\n", 1)[0]
    if b"/bad101" in first:
        resp = (b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                b"Sec-WebSocket-Accept: d3Jvbmc=\r\n\r\n")
    else:
        resp = b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\nConnection: close\r\n\r\nok\n"
    try:
        c.sendall(resp)
    except OSError:
        pass
    c.close()


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", port))
s.listen(128)
while True:
    conn, _ = s.accept()
    threading.Thread(target=handle, args=(conn,), daemon=True).start()

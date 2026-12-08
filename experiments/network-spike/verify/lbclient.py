#!/usr/bin/env python3
# New TCP connection every INTERVAL to [ADDR]:PORT, one line each; logs time, outcome and which
# node answered. Usage: lbclient.py ADDR PORT SECONDS INTERVAL
import socket, sys, time
addr, port, secs, iv = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
t0 = time.time(); i = 0
while time.time() - t0 < secs:
    t = time.time(); i += 1
    try:
        s = socket.create_connection((addr, port), timeout=1)
        s.settimeout(1); s.sendall(b"%d\n" % i)
        r = s.recv(100).decode().split()
        out = r[1] if len(r) > 1 else "empty"
        s.close()
    except Exception as e:
        out = "ERR:" + type(e).__name__ + ":" + str(getattr(e, "errno", ""))
    print(f"{t - t0:.3f} {out} {1000*(time.time()-t):.1f}ms", flush=True)
    time.sleep(max(0, iv - (time.time() - t)))

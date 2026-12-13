# writer.py A B LOG: appends "n time" to A, then to B, each write synced; logs stalls over 0.3 s.
import os, sys, time
a, b, log = sys.argv[1:4]
def last(p):
    try:
        with open(p, "rb") as f:
            ls = f.read().splitlines()
        return int(ls[-1].split()[0]) if ls else 0
    except Exception:
        return 0
n = max(last(a), last(b))
fa = os.open(a, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
fb = os.open(b, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
out = open(log, "a", buffering=1)
prev = time.time()
out.write("start %.3f at %d\n" % (prev, n))
while True:
    n += 1
    t = time.time()
    s = ("%d %.6f\n" % (n, t)).encode()
    os.write(fa, s)
    os.fsync(fa)
    os.write(fb, s)
    os.fsync(fb)
    now = time.time()
    if now - t > 0.3:
        out.write("stall %.3f %.3f %.3f %d\n" % (t, now, now - t, n))
    time.sleep(0.001)

#!/usr/bin/env python3
"""v-writer.py DEV RUN NODE START COUNT NTHREADS [PAUSE_FROM PAUSE_TO]
NTHREADS threads write 4 KiB blocks START..START+COUNT-1 once each, O_DIRECT|O_DSYNC, each block tagged
"v=RUN node=NODE blk=B". Prints "B blk t" before and "A blk t" / "E blk t err" after each write (stdout, line
buffered). Retries opening the device until it can (a Secondary refuses). Optional pause window in epoch seconds.
Stops when /var/tmp/vstop-RUN exists."""
import mmap, os, random, sys, threading, time
dev, run, node, start, count, nt = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
pf, pt = (float(sys.argv[7]), float(sys.argv[8])) if len(sys.argv) > 8 else (0, 0)
stop = "/var/tmp/vstop-" + run
SL = float(os.environ.get("VSLEEP", "0.004"))
lk = threading.Lock()
LOC = open("/var/tmp/vw-%s-%s.log" % (run, node), "a", buffering=1)
def out(s):
    with lk:
        LOC.write(s + "\n")
        try: sys.stdout.write(s + "\n"); sys.stdout.flush()
        except OSError: pass
def worker(t):
    buf = mmap.mmap(-1, 4096); fd = None
    for b in range(start + t, start + count, nt):
        if os.path.exists(stop): break
        while pf <= time.time() < pt: time.sleep(0.01)
        while fd is None:
            if os.path.exists(stop): return
            try: fd = os.open(dev, os.O_WRONLY | os.O_DIRECT | os.O_DSYNC)
            except OSError as e:
                out("O %d %.6f %s" % (b, time.time(), e.strerror)); time.sleep(0.05)
        hdr = ("v=%s node=%s blk=%d" % (run, node, b)).encode().ljust(4095) + b"\n"
        buf.seek(0); buf.write(hdr)
        out("B %d %.6f" % (b, time.time()))
        try:
            os.pwrite(fd, buf, b * 4096); out("A %d %.6f" % (b, time.time()))
        except OSError as e:
            out("E %d %.6f %s" % (b, time.time(), e.strerror)); time.sleep(0.2)
            try: os.close(fd)
            except OSError: pass
            fd = None
        time.sleep(random.uniform(0, SL))
ths = [threading.Thread(target=worker, args=(t,), daemon=True) for t in range(nt)]
for th in ths: th.start()
while any(th.is_alive() for th in ths) and not os.path.exists(stop): time.sleep(0.1)
out("END %.6f" % time.time())
os._exit(0)

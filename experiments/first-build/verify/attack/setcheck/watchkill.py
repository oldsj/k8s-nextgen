# watchkill.py PID WORD [NTH] [SIGNAL]: scans /proc until the NTH distinct process whose command
# line holds WORD (and "snapshot" for lvcreate, "backup" for restic) appears, then sends SIGNAL
# (9 by default) to PID, and prints the time and what it saw.
import os, sys, time, signal
pid, word = int(sys.argv[1]), sys.argv[2]
nth = int(sys.argv[3]) if len(sys.argv) > 3 else 1
sig = int(sys.argv[4]) if len(sys.argv) > 4 else 9
second = sys.argv[5].encode() if len(sys.argv) > 5 else {"lvcreate": b"snapshot", "restic": b"backup"}.get(word, b"")
seen = set()
end = time.time() + 120
while time.time() < end:
    for e in os.listdir("/proc"):
        if not e.isdigit() or e in seen:
            continue
        try:
            c = open("/proc/%s/cmdline" % e, "rb").read()
        except OSError:
            continue
        a = c.split(b"\0")
        if not a or word.encode() not in os.path.basename(a[0]):
            continue
        if second and second not in c:
            continue
        seen.add(e)
        if len(seen) == nth:
            os.kill(pid, sig)
            print("%.3f signal %d to %d at process %s: %s" % (time.time(), sig, pid, e, c.replace(b"\0", b" ").decode()[:300]))
            sys.exit(0)
    time.sleep(0.0005)
print("no such process seen in 120 s")
sys.exit(1)

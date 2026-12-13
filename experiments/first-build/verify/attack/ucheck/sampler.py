#!/usr/bin/env python3
# sampler.py DEVICE OUT [LOGFILE]: until OUT.stop exists, one line a sample, as fast as it goes:
#   t_ms  gens-with-device-in-mountinfo  gens-with-an-fd-on-the-volume  gens-of-runsc-processes  logsize  [runsc-list  open-count]
# A "gen" is the ten-digit generation in a runsc process's command line (the execution's id),
# followed by s (sandbox), g (gofer) or o (other). Every process outside the host's mount
# namespace is read, and every runsc process. The last two columns are read every tenth sample
# (a fork each): `runsc list -q` and dmsetup's open count.
import os, re, subprocess, sys, time
dev, out = sys.argv[1], sys.argv[2]
logf = sys.argv[3] if len(sys.argv) > 3 else ""
st = os.stat(dev)
mm = " %d:%d " % (os.major(st.st_rdev), os.minor(st.st_rdev))
rdev = st.st_rdev
hostns = os.readlink("/proc/1/ns/mnt")
gre = re.compile(r"-(\d{10})(?:\D|$)")
i = 0
with open(out, "a") as f:
    while not os.path.exists(out + ".stop"):
        t = time.time()
        mnt, fds, procs = set(), set(), set()
        for p in os.listdir("/proc"):
            if not p.isdigit():
                continue
            try:
                cmd = open("/proc/%s/cmdline" % p, "rb").read().replace(b"\0", b" ").decode("utf8", "replace")
                ns = os.readlink("/proc/%s/ns/mnt" % p)
            except OSError:
                continue
            isr = "runsc" in cmd and "sampler" not in cmd and " list" not in cmd
            if ns == hostns and not isr:
                continue
            m = gre.search(cmd)
            g = m.group(1).lstrip("0") if m else "pid%s:%s" % (p, cmd[:40].replace(" ", "_"))
            role = "s" if "runsc-sandbox" in cmd or " boot " in cmd else ("g" if "gofer" in cmd else "o")
            if isr:
                procs.add(g + role)
            try:
                if mm in open("/proc/%s/mountinfo" % p).read():
                    mnt.add(g + role)
            except OSError:
                pass
            if isr:
                try:
                    for fd in os.listdir("/proc/%s/fd" % p):
                        try:
                            if os.stat("/proc/%s/fd/%s" % (p, fd)).st_dev == rdev:
                                fds.add(g + role)
                                break
                        except OSError:
                            pass
                except OSError:
                    pass
        try:
            size = os.stat(logf).st_size if logf else -1
        except OSError:
            size = -1
        extra = ""
        if i % 10 == 0:
            try:
                rl = subprocess.run(["runsc", "--root", "/run/nextgen/runsc", "list", "-quiet"], capture_output=True, text=True, timeout=5).stdout.split()
                oc = subprocess.run(["dmsetup", "info", "-c", "--noheadings", "-o", "open", dev], capture_output=True, text=True, timeout=5).stdout.strip()
                names = []
                for x in rl:
                    m = gre.search(x + " ")
                    names.append(m.group(1).lstrip("0") if m else x)
                extra = "\t%s\t%s" % (",".join(sorted(names)) or "-", oc)
            except Exception as e:
                extra = "\terr\t%s" % e
        f.write("%d\t%s\t%s\t%s\t%d%s\n" % (t * 1000, ",".join(sorted(mnt)) or "-", ",".join(sorted(fds)) or "-", ",".join(sorted(procs)) or "-", size, extra))
        f.flush()
        i += 1

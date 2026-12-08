#!/usr/bin/env python3
# v-at.py T CMD...: sleep until epoch time T, run CMD with sh, log "time CMD" to /var/tmp/vnet.log.
import os, subprocess, sys, time
t = float(sys.argv[1]); time.sleep(max(0, t - time.time()))
c = " ".join(sys.argv[2:]); t1 = time.time(); subprocess.run(c, shell=True)
open("/var/tmp/vnet.log", "a").write("%.6f %.6f %s\n" % (t1, time.time(), c))

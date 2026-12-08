#!/bin/bash
# w23.sh : one hold: w3.sh (checkpoint/restore timings and wake) then kq1g.sh (gVisor vs runc)
bash /work/_v/w3.sh; echo "== $(date +%T) gVisor rows"; bash /work/_v/kq1g.sh

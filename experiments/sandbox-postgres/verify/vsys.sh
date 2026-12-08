#!/bin/bash
# vsys.sh : syscall cost (4M one-byte read/write syscalls via dd) and a getpid-heavy loop, 3 times
for i in 1 2 3; do t0=$EPOCHREALTIME; dd if=/dev/zero of=/dev/null bs=1 count=2000000 2>/dev/null; echo "$(hostname) dd_ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}')"; done
t0=$EPOCHREALTIME; for i in $(seq 20000); do /bin/true; done; echo "$(hostname) 20k fork+exec ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}')"

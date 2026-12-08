#!/bin/bash
# q2a.sh : Q2 warm (x3) and idle checkpoint/restore cycles (node pod, under the bench lock)
cd /work
export R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
for i in 1 2 3; do echo "== warm $i"; ./ckpt.sh a 10.77.1.2 /work/img/q2-warm$i 1; done
echo "== idle"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle 0
echo "== idle background=false"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle-nobg 0 "" "--background=false"
echo "== Q1 extra: runc read-only over loopback inside its netns (like-for-like with the kata rows)"
for i in 1 2; do out=$(ip netns exec sbr pgbench -h 127.0.0.1 -U postgres -S -c 4 -j 2 -T 60 -n postgres 2>&1)
  echo "a-runc-loopback ro run$i tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$out" | head -1) lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$out")"; done

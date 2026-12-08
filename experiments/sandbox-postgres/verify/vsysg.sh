#!/bin/bash
# vsysg.sh : the dd system-call test inside the runsc sandboxes (systrap; host network and netstack), untimed
for x in rs:c rs-ns:b; do r=${x%%:*}; id=${x#*:}; n=$([ $r = rs-ns ] && echo sandbox || echo host)
  t0=$EPOCHREALTIME; /work/gv/runsc --root=/work/$r --network=$n --platform=systrap exec $id dd if=/dev/zero of=/dev/null bs=1 count=200000 2>/dev/null
  echo "runsc $id: 400k syscalls ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}') (includes exec start)"; done
t0=$EPOCHREALTIME; /work/gv/runsc --root=/work/rs --network=host --platform=systrap exec c true; echo "exec start alone ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}')"

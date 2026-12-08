#!/bin/bash
# writer.sh DEV RUN NODE START [MAX]: one 4 KiB O_DIRECT|O_DSYNC write per block, block START+i.
# Prints "BEGIN i t" before and "ACK i t" / "ERR i t rc" after each write. Stops when /var/tmp/stop-RUN exists.
DEV=$1 RUN=$2 NODE=$3 START=$4 MAX=${5:-100000}
i=0
while [ ! -e /var/tmp/stop-$RUN ] && [ $i -lt $MAX ]; do
  echo "BEGIN $i $(date +%s.%N)"
  if printf '%-4095s\n' "run=$RUN node=$NODE seq=$i" | dd of=$DEV bs=4096 seek=$((START+i)) count=1 oflag=direct,dsync iflag=fullblock status=none 2>/tmp/werr-$RUN; then
    echo "ACK $i $(date +%s.%N)"
  else
    echo "ERR $i $(date +%s.%N) $(tr '\n' ' ' </tmp/werr-$RUN)"; sleep 0.5
  fi
  i=$((i+1)); sleep 0.05
done
echo "END $i $(date +%s.%N)"

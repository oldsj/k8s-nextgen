#!/usr/bin/env bash
# What happens under runsc when a process exceeds its memory limit.
#   vm/mem-test.sh <variant> [limit_mb]
# variants:
#   cg        OCI memory.limit only (runsc creates /sys/fs/cgroup/<id>)
#   cgswap    OCI memory.limit and memory.swap = limit (no swap)
#   ignore    same spec as cgswap, runsc --ignore-cgroups
#   helper    cgswap, but the allocator is a child; PID 1 (sh) survives it
# Runs busybox awk that keeps 1 MiB strings, 1 per 20 ms, in a sandbox, in the
# machine, and prints: exit status, time to death, cgroup memory.events and
# memory.peak, the kernel log, and the OOM lines of runsc's debug log.
set -uo pipefail
v=${1:?variant}; lim=${2:-64}
M=${TB_MACHINE:-nextgen-node}
orb -m "$M" -u root bash -s "$v" "$lim" <<'IN'
v=$1; lim=$(( $2 * 1024 * 1024 ))
id=tb-memtest-$v
B=/var/lib/tb/bundles/$id
D=/var/lib/tb/logs/$id.debug
R="runsc --root /run/tb-runsc"
$R delete --force $id 2>/dev/null; rm -rf $B $D; mkdir -p $D
umoci unpack --image /var/lib/tb/oci:${TB_BUSYBOX_TAG:-b606ab8238fb2ffb1f1bfea94c26a872} $B >/dev/null || exit 1
alloc='awk "BEGIN{while(1){a[n++]=sprintf(\"%1048576s\",\"\"); if(n%8==0){print n \" MiB\"; fflush()}; system(\"sleep 0.02\")}}"'
case $v in
  helper) args='echo pid1 starts; '"$alloc"' ; echo "allocator ended with $?"; sleep 2; echo pid1 still here; exit 0' ;;
  *) args="echo starting; exec $alloc" ;;
esac
swap=null; [ "$v" != cg ] && swap=$lim
jq --arg a "$args" --argjson l $lim --argjson s $swap '.process.terminal=false | .process.args=["sh","-c",$a]
  | .linux.resources.memory = ({limit:$l} + (if $s then {swap:$s} else {} end))' $B/config.json > $B/c && mv $B/c $B/config.json
flags="--debug --debug-log=$D/"
[ $v = ignore ] && flags="$flags --ignore-cgroups"
dmesg -c >/dev/null 2>&1 || true
t0=$(date +%s.%N)
$R $flags run --bundle $B $id > /var/lib/tb/logs/$id.log 2>&1 &
rp=$!
sleep 0.5
cg=/sys/fs/cgroup/$id
[ -d $cg ] && echo "cgroup $cg: memory.max=$(cat $cg/memory.max) memory.swap.max=$(cat $cg/memory.swap.max 2>/dev/null)" || echo "no cgroup $cg"
peak=0
while kill -0 $rp 2>/dev/null; do
  if [ -d $cg ]; then p=$(cat $cg/memory.peak 2>/dev/null || echo 0); ev=$(tr '\n' ' ' < $cg/memory.events); sw=$(cat $cg/memory.swap.current 2>/dev/null); fi
  sleep 0.1
  awk -v a=$(date +%s.%N) -v b=$t0 'BEGIN{exit !(a-b>60)}' && { echo "still alive after 60 s, killing"; $R kill $id SIGKILL; sleep 1; }
done
wait $rp; rc=$?
t1=$(date +%s.%N)
echo "variant=$v limit_mb=$2 exit_status=$rc seconds=$(awk -v a=$t1 -v b=$t0 'BEGIN{printf "%.2f", a-b}')"
echo "last cgroup sample: memory.peak=${p:-?} swap.current=${sw:-?} events: ${ev:-?}"
echo "--- container output (last 4)"; tail -n 4 /var/lib/tb/logs/$id.log
echo "--- kernel log"; dmesg 2>/dev/null | grep -iE "oom|killed process|memory cgroup" | head -8
echo "--- runsc debug log, oom/memory/exit lines"
grep -hiE "oom|out of memory|killed|exit status|WaitStatus|signal 9|memory usage|totalmem|MemTotal" $D/* 2>/dev/null | grep -v -iE "flag|config" | cut -c1-220 | head -20
$R state $id 2>/dev/null | jq -c '{status}' ; $R delete --force $id 2>/dev/null
rm -rf $B
IN

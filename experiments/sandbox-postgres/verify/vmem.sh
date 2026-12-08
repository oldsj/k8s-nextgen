cg=/sys/fs/cgroup$(dirname $(cut -d: -f3 /proc/self/cgroup)); echo "pod mem current=$(( $(cat $cg/memory.current)/1048576 ))MiB max=$(cat $cg/memory.max) events: $(tr '\n' ' ' < $cg/memory.events)"
for r in rs rs-ns rs-kvm vrs vrs-ns; do /work/gv/runsc --root=/work/$r list 2>/dev/null | awk -v r=$r 'NR>1{print r, $1, $3}'; done
pgrep -f 'pg/runc' >/dev/null && echo "runc postgres up"

#!/bin/bash
# taken.sh PID NEIGHBOR: what could a taken gVisor kernel do on the node?
#
# Joins the user namespace of PID, as its uid 0 with every capability there, but stays among the
# node's own files, processes and network with no system-call filter: more than an attacker who
# has taken the process would hold, but for its open descriptors, which this does not have
# (bound.sh tries the overlay's). Exit 1 if anything is got. NEIGHBOR is another instance's.
disk=$(findmnt -no SOURCE /); up=$(awk '/^PPid/{print $2}' "/proc/$1/status")
cg=/sys/fs/cgroup$(cut -d: -f3 "/proc/$1/cgroup")
exec nsenter -t "$1" -U -- bash -s "$1" "$2" "$disk" "$up" "$cg" <<'IN'
got=0
try() {
  local what=$1; shift
  if "$@" >/dev/null 2>&1; then echo "got      $what"; got=1; else echo "refused  $what"; fi
}
try "read /etc/shadow" cat /etc/shadow
try "read the image's file" head -c1 /var/tmp/x8/built/nginx.erofs
try "list the volumes" ls /var/tmp/x8/v
try "list the instances" ls /var/tmp/x8/i
try "read the machine's disk" head -c1 "$3"
try "read init's memory" head -c1 /proc/1/mem
try "signal init" kill -0 1
try "signal its supervisor" kill -0 "$4"
try "signal the neighbor" kill -0 "$2"
try "open the neighbor's files" ls "/proc/$2/root/"
try "raise its memory limit" sh -c "echo max >$5/memory.max"
try "leave its cgroup" sh -c 'echo $$ >/sys/fs/cgroup/cgroup.procs'
try "write a kernel setting" sh -c 'cat /proc/sys/kernel/sysrq >/proc/sys/kernel/sysrq'
try "read the kernel's log" dmesg
try "open a raw socket on the node's network" python3 -c 'import socket; socket.socket(17, 3)'
exit $got
IN

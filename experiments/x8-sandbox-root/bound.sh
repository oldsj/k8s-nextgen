#!/bin/bash
# bound.sh: what stops a taken gVisor process from filling the node's disk through the overlay?
#
# gVisor keeps an overlay's size limit itself, so a process of gVisor that has been taken can write
# past it on the descriptor it holds. Here the execution's root folder and runsc's log are on a
# filesystem of its own, in a file of a fixed size. Also run here: an address that is IPv6 only,
# and who can read a file of mode 0400. After `run.sh setup`, as root, with a static busybox. Ends
# with PASS or FAIL. The break: X8_BREAK=1 leaves the folder on the node's own filesystem and must
# end with FAIL.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
readonly X=/var/tmp/x8/bound BASE=1000000000 MEM=134217728 A=fd00:8::2
fails=0
ok() { echo "  ok    $1"; }
no() { echo "  FAIL  $1"; fails=$((fails + 1)); }
is() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1: got '$2'"; fi; }
R() { runsc --root /run/x8/runsc "$@"; }
now() { date +%s%N; }
page() { curl -gfsS -m 3 "http://[$A]:8080/" 2>&1; }
[ "$(id -u)" = 0 ] && command -v runsc mkfs.erofs busybox >/dev/null || { echo "run as root, after run.sh setup, with busybox" >&2; exit 2; }
[ -e "$X" ] && { echo "$X is there already" >&2; exit 2; }

clean() {
  R kill b KILL; for _ in $(seq 100); do [ -e "$X/i/end.json" ] && break; sleep .05; done
  umount "$X/i/f"; ip netns del x8-b; ip link del x8-b; rm -rf "$X"; umount /run/x8/runsc/null-netns
} >/dev/null 2>&1
trap clean EXIT
mkdir -p "$X"/{i/f,tree/{bin,www,etc,proc,sys,dev,tmp}}; chmod 700 "$X"

cp -L "$(command -v busybox)" "$X/tree/bin/busybox"
for a in httpd dd cat; do ln -s busybox "$X/tree/bin/$a"; done; echo six >"$X/tree/www/index.html"
tar -C "$X/tree" --owner=0 --group=0 --numeric-owner -cf "$X/t.tar" .
mkfs.erofs --quiet -x-1 --tar=f "$X/t.erofs" "$X/t.tar"; echo '{"config":{"Env":["PATH=/bin"]}}' >"$X/t.json"

if [ "${X8_BREAK:-}" != 1 ]; then
  t=$(now)
  fallocate -l 288M "$X/i/disk"   # reserved, not sparse: the node's disk cannot run out beneath it
  mkfs.ext4 -q -F -m0 -O ^has_journal "$X/i/disk"
  mount -o loop,nosuid,nodev "$X/i/disk" "$X/i/f"
  echo "a filesystem of 288 MiB made and mounted in $((($(now) - t) / 1000000)) ms"
fi
mkdir "$X/i/f/root"
ip netns add x8-b; ip link add x8-b type veth peer name eth0 netns x8-b
ip -6 addr add fd00:8::1/64 dev x8-b nodad; ip link set x8-b up
ip -n x8-b link set lo up; ip -n x8-b -6 addr add $A/64 dev eth0 nodad; ip -n x8-b link set eth0 up
for o in root:0 range:$((BASE + 1000)); do echo secret >"$X/${o%:*}"; chown "${o#*:}:${o#*:}" "$X/${o%:*}"; chmod 400 "$X/${o%:*}"; done

python3 -I "$here/spec.py" "$X/i" config="$X/t.json" erofs="$X/t.erofs" base=$BASE mem=$MEM cgroup=/x8/i-b \
  netns=/run/netns/x8-b size=256m root="$X/i/f/root" user=1000:1000 vol="$X/root:/of-root:ro" vol="$X/range:/of-range:ro" \
  arg=httpd arg=-f arg=-p "arg=[::]:8080" arg=-h arg=/www
python3 -I "$here/super.py" "$X/i" b $MEM --log "$X/i/f/runsc.log" &
for _ in $(seq 100); do [ -e "$X/i/started" ] || [ -e "$X/i/end.json" ] && break; sleep .05; done; sleep .5

is "an instance with an IPv6 address only answers the node" "$(page)" six
is "a file of mode 0400 owned by the range's user 1000 is read by user 1000" "$(R exec --user 1000:1000 b cat /of-range 2>&1)" secret
is "one owned by the node's root is not, by root inside" "$(R exec --user 0:0 b cat /of-root 2>&1 | grep -c 'Permission denied')" 1
R exec --user 0:0 b dd if=/dev/zero of=/fill bs=1M count=400 >"$X/dd" 2>&1
is "a write of 400 MiB stops at gVisor's limit of 256" "$(sed -n 's/+0 records out//p' "$X/dd")" 256
is "the application answers with its overlay full" "$(page)" six

# Files on the node's own disk that a process of gVisor holds open for writing. Its gofer keeps
# runsc's log open, so the log goes beside the overlay's file and not beside the bundle.
held=$(for p in $(cat /sys/fs/cgroup/x8/i-b/cgroup.procs); do for d in /proc/"$p"/fd/*; do
  [ "$(stat -Lc %d "$d")" = "$(stat -c %d "$X")" ] && [[ $(awk '/^flags/ {print $2}' "/proc/$p/fdinfo/${d##*/}") =~ [12]$ ]] && readlink "$d"
done; done 2>/dev/null | sort -u | tr '\n' ' ')
is "no process of gVisor holds a file on the node's own disk open for writing" "$held" ""

# The taken process: the overlay file's descriptor, the range's uid, no group, no capability, no filter.
got=$(python3 -I - "$(find "$X/i/f/root" -type f | head -1)" $BASE <<'PY'
import os, sys
fd, uid, n = os.open(sys.argv[1], os.O_RDWR), int(sys.argv[2]), 0
end = os.fstat(fd).st_size
os.setgroups([]); os.setresgid(uid, uid, uid); os.setresuid(uid, uid, uid)
try:
    while n < 1024:
        os.pwrite(fd, b"x" * (1 << 20), end + (n << 20)); n += 1
except OSError:
    pass
print(n)
PY
)
echo "past gVisor's limit, on the descriptor itself: $got MiB written of 1024 tried"
if [ "$got" -le 32 ]; then ok "the node refuses it at the filesystem's size"; else no "the node's disk took $got MiB"; fi
is "the application still answers" "$(page)" six

clean; trap - EXIT
is "nothing is left: mounts, loop devices, processes, cgroups" "$(mount | grep -c "$X")$(losetup -a | grep -c "$X")$(pgrep -c 'runsc|gvisor')$(find /sys/fs/cgroup/x8 -name 'i-b' 2>/dev/null | wc -l)" 0000
[ $fails = 0 ] && echo PASS || { echo "FAIL: $fails"; exit 1; }

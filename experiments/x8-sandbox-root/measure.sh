#!/bin/bash
# measure.sh: start time and memory of one instance, as root on a machine that run.sh has set up.
# One line a variant. Short single runs: enough to choose by, no benchmark.
set -u
grep -q "^Groups:.*[0-9]" /proc/self/status && exec setpriv --clear-groups "$0" "$@"
here=$(cd "$(dirname "$0")" && pwd)
X=/var/tmp/x8 I=nginx N=${N:-10} HOSTS=/var/tmp/x8/etc/hosts
# An unpacked root is reached by path, as a user of the range, so its parents must let it through.
chmod 711 "$X" "$X/built"; trap 'chmod 700 /var/tmp/x8 /var/tmp/x8/built' EXIT
E="erofs=$X/built/$I.erofs vol=$HOSTS:/etc/hosts:ro"
U="root=$X/built/$I.root"
mkdir -p "$X/etc" "$X/m"; echo "127.0.0.1 localhost" >"$HOSTS"
if [ ! -e "$X/built/$I.root/etc" ]; then
  mkdir -p "$X/built/$I.root"; chown 1000000000:1000000000 "$X/built/$I.root"
  python3 -I "$here/inrange.py" 1000000000 tar -xpf - --exclude='dev/*' --numeric-owner -C "$X/built/$I.root" <"$X/built/$I.tar"
fi
[ -d "$X/built/$I.raw" ] || { mkdir "$X/built/$I.raw"; tar -xpf "$X/built/$I.tar" --numeric-owner -C "$X/built/$I.raw"; }

rt() { case $1 in runc) runc --root /run/x8/runc "${@:2}" ;; *) runsc --root /run/x8/runsc --network=none "${@:2}" ;; esac; }
spec() { mkdir -p "$X/m/$1/root"; python3 -I "$here/spec.py" "$X/m/$1" config="$X/built/$I.json" cgroup="/x8/m-$1" "${@:2}"; }
avail() { sync; echo 3 >/proc/sys/vm/drop_caches; sleep 1; awk '/^MemAvailable/{print $2}' /proc/meminfo; }

variant() { # LABEL RUNTIME spec keys
  local label=$1 r=$2 t=() n i s a b cg=0; shift 2
  spec t "$@" arg=/bin/true
  for i in 1 2 3 4 5 6 7 8 9; do
    s=$(date +%s%N); rt "$r" run --bundle "$X/m/t" t </dev/null >"$X/m/err" 2>&1 || { echo "$label FAILED: $(tail -1 "$X/m/err")"; return; }
    t+=($((($(date +%s%N) - s) / 1000000)))
  done
  a=$(avail)
  for n in $(seq "$N"); do
    spec "$n" "$@" base=$([[ "$*" == *base=none* ]] && echo none || echo 1000000000) arg=sleep arg=1000
    rt "$r" run --detach --bundle "$X/m/$n" "$n" </dev/null >/dev/null 2>&1
  done
  sleep 2; b=$(avail)
  for n in $(seq "$N"); do cg=$((cg + $(cat "/sys/fs/cgroup/x8/m-$n/memory.current"))); done
  echo "$label | $(printf '%s\n' "${t[@]}" | sort -n | sed -n 5p) ms ($(printf '%s\n' "${t[@]}" | sort -n | sed -n '1p;9p' | paste -sd-)) | $((cg / N >> 20)) MiB in its cgroup | $(((a - b) / N / 1024)) MiB of the machine"
  for n in $(seq "$N"); do rt "$r" kill "$n" KILL; rt "$r" delete --force "$n"; done >/dev/null 2>&1
  rm -rf /var/tmp/x8/m
}
echo "$(uname -m), $N instances of sleep, /bin/true started and ended 9 times (median, range)"
variant "EROFS, overlay in its folder (recommended)" runsc $E
variant "EROFS, overlay in memory, no gofer" runsc erofs=$X/built/$I.erofs overlay=memory
variant "unpacked root in the user range" runsc $U
variant "unpacked root, no user range (Go's way)" runsc root=$X/built/$I.raw base=none
variant "runc, unpacked root in the user range" runc $U

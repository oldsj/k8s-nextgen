#!/bin/bash
# run.sh [all|setup|check|clean]: can an image that declares root run with nobody outside?
#
# On a clean Ubuntu 24.04 machine, amd64 or arm64, as root. It installs what it needs, runs four
# published images that start as root, and ends with PASS or FAIL. What it makes is under
# /var/tmp/x8 and /run/x8; `clean` removes it. The break: X8_BREAK=1 run.sh check starts every
# instance with no user mapping and must end with FAIL.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
readonly X=/var/tmp/x8
BASE=1000000000 fails=0
[ "${X8_BREAK:-}" = 1 ] && BASE=none
REL=20261222.0
declare -A GVISOR=(
  [x86_64]=31e62ce6ba3725149fc4f9012794d5922fde798af6961ef17f39021f71fcf18e5db670dc0963fd79d816c88cb4efd883e3e8c329399363eb27f4bc25f8a8930c
  [aarch64]=f37977f9b9dc5854832312ecc3dfdf5ae02a9cbadb229dfc01e748ae33757360e75f82d89772fd344ab1f7a663ccba773bd11eb0f10c389ede44f3a50b2dbc17)
IMAGES="postgres=library/postgres@sha256:84962f84a57fd2e6333de040999ad81cb6497e10bbf428579955fec06c5db325
nginx=library/nginx@sha256:1881968aff6f7cdcc4b888c00a11f4ce241ad7ec957e0cb4a9e19e93a3ff87ea
redis=library/redis@sha256:f0f308ce3b9a22a57e11df9e8d7fdfc48daf4351c3ca3d2c017a2fb0e9df071a
s6=linuxserver/nginx@sha256:989a40c65e631267d3c196e6dc4e8bf72bde7e7a25c43e1e0b2b178a47e32a5b"

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 2; }
ok() { echo "  ok    $1"; }
no() { echo "  FAIL  $1"; fails=$((fails + 1)); }
check() { local what=$1; shift; if "$@" >"$X/last" 2>&1; then ok "$what"; else no "$what: $(tail -1 "$X/last" | cut -c1-200)"; fi; }
R() { runsc --root /run/x8/runsc "$@"; }

setup() {
  set -e
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
  apt-get update -q >/dev/null
  apt-get install -yq --no-install-recommends skopeo erofs-utils e2fsprogs jq bzip2 curl ca-certificates python3 iproute2 zstd >/dev/null
  mkdir -p "$X/built" "$X/etc" "$X/get"; chmod 700 "$X"
  if ! runsc --version 2>/dev/null | grep -q "release-$REL"; then
    curl -fsSL -o "$X/get/gvisor.tar.bz2" "https://storage.googleapis.com/gvisor/releases/release/$REL/$(uname -m)/gvisor.tar.bz2"
    echo "${GVISOR[$(uname -m)]}  $X/get/gvisor.tar.bz2" | sha512sum -c --quiet
    # Three of its seven sidecars are needed. A fourth, runsc-fd-parking, would run as the node's
    # root beside every instance, to make its end faster; the others serve features not used.
    tar -xjf "$X/get/gvisor.tar.bz2" -C "$X/get" runsc gvisor-bin/gvisor_sentry gvisor-bin/gvisor-sentry-prewarmer gvisor-bin/gvisor-proc-umounter
    mkdir -p /usr/local/bin/gvisor-bin; cp -a "$X/get/gvisor-bin/." /usr/local/bin/gvisor-bin/
    install -m 755 "$X/get/runsc" /usr/local/bin/runsc
  fi
  local i n
  for i in $IMAGES; do
    n=${i%%=*}; [ -f "$X/built/$n.erofs" ] && continue
    [ -f "$X/get/$n/index.json" ] || skopeo copy -q --retry-times 3 --src-no-creds "docker://docker.io/${i#*=}" "oci:$X/get/$n:x"
    python3 -I "$here/merge.py" "$X/get/$n" "$X/built/$n.tar" "$X/built/$n.json" >/dev/null
    mkfs.erofs --quiet -x-1 --tar=f "$X/built/$n.new" "$X/built/$n.tar"
    chmod 600 "$X/built/$n.new"; mv "$X/built/$n.new" "$X/built/$n.erofs"
  done
  echo "127.0.0.1 localhost" >"$X/etc/hosts"
  set +e
  echo "$(uname -m), kernel $(uname -r), $(runsc --version | head -1), erofs-utils $(dpkg-query -Wf '${Version}' erofs-utils), $(skopeo --version)"
}

# up NAME IMAGE MEMORY spec-keys...: an instance on its own network, 10.201.N.2, as super.py starts it
N=0
up() {
  local n=$1 i=$2 mem=$3; shift 3; N=$((N + 1)); IP=10.201.$N.2
  ip netns add "x8-$n"; ip link add "x8-$n" type veth peer name eth0 netns "x8-$n"
  ip addr add "10.201.$N.1/30" dev "x8-$n"; ip link set "x8-$n" up
  ip -n "x8-$n" addr add "$IP/30" dev eth0; ip -n "x8-$n" link set eth0 up; ip -n "x8-$n" link set lo up
  ip -n "x8-$n" route add default via "10.201.$N.1"
  mkdir -p "$X/i/$n/root"
  python3 -I "$here/spec.py" "$X/i/$n" config="$X/built/$i.json" erofs="$X/built/$i.erofs" base=$BASE mem="$mem" \
    cgroup="/x8/i-$n" netns="/run/netns/x8-$n" vol="$X/etc/hosts:/etc/hosts:ro" "$@"
  python3 -I "$here/super.py" "$X/i/$n" "$n" "$mem" &
  for _ in $(seq 100); do [ -e "$X/i/$n/started" ] || [ -e "$X/i/$n/end.json" ] && return; sleep 0.05; done
}
ended() { for _ in $(seq 200); do [ -e "$X/i/$1/end.json" ] && return; sleep 0.05; done; return 1; }
down() { [ -e "$X/i/$1/end.json" ] || R kill "$1" KILL 2>/dev/null; ended "$1"; ip netns del "x8-$1"; ip link del "x8-$1" 2>/dev/null; true; }
soon() { for _ in $(seq 160); do "$@" >/dev/null 2>&1 && return; sleep 0.25; done; "$@"; }
within() { timeout 10 runsc --root /run/x8/runsc exec "$1" sh -c "$2"; }
vol() { mkdir -p "$X/v/$1"; truncate -s 1G "$X/v/$1.img"; mkfs.ext4 -q -F "$X/v/$1.img"; mount -o loop,nosuid,nodev "$X/v/$1.img" "$X/v/$1"; mkdir "$X/v/$1/data"; }
owner() { [ "$(stat -c %u:%g "$1")" = "$2" ] || { stat -c '%n is %u:%g on disk' "$1"; return 1; }; }
nobody_outside() { # in its cgroup, and nowhere else on the node a process of gVisor's as uid 0
  python3 -I "$here/procs.py" "/x8/i-$1" || return
  ! pgrep -u 0 -l 'runsc|gvisor'
}
answers() { curl -fsS -m 3 "http://$1/" | grep -qi "<html\|<!doctype"; }
port() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2"; }
refused() { ! "$@"; }
not_root_by() { # a set-uid shell on the volume, started as the node's user nobody
  chmod 711 "$X" "$X/v"; local u; u=$(setpriv --reuid 65534 --regid 65534 --clear-groups "$1" -p -c 'id -u' 2>&1); chmod 700 "$X"
  echo "it ran as $u"; [ "$u" = 65534 ]
}
nothing_left() { # but the folder that the agent removes
  ! pgrep -l 'runsc|gvisor' && [ -z "$(R list -quiet)" ] && [ -z "$(find /sys/fs/cgroup/x8 -name "i-*")" ] &&
    [ -z "$(ls -A "$X/i/$1/root")" ] && ! grep "$X/i" /proc/mounts
}
unmount() { local m; for m in $(awk -v x="$X/" 'index($2, x) == 1 {print $2}' /proc/mounts); do umount "$m"; done; }

checks() {
  local f other=1000065536; [ $BASE = none ] && other=none
  unmount; rm -rf /var/tmp/x8/i /var/tmp/x8/v
  mkdir -p "$X/i" "$X/v"; chmod 700 "$X" "$X/i"
  echo "== four images that declare root, each on an EROFS root, a sized overlay and an id-mapped volume"
  vol pg
  up pg postgres 536870912 env=POSTGRES_PASSWORD=x vol="$X/v/pg/data:/var/lib/postgresql/data:idmap"
  check "postgres answers a query, on TCP" soon within pg 'PGPASSWORD=x psql -h 127.0.0.1 -U postgres -tc "select 41+1" | grep -q 42'
  check "postgres takes a connection from the node" soon port "$IP" 5432
  check "postgres runs as uid 70 inside, as the image sets" within pg 'grep -q "^Uid:.70" /proc/1/status'
  check "postgres keeps a row" within pg 'psql -U postgres -qc "create table t as select 7 n" -c checkpoint'
  check "on the node, no process of it has uid 0, group 0, an additional group or a capability" nobody_outside pg
  sed 's/^/        /' "$X/last"
  check "the volume holds the image's own numbers" owner "$X/v/pg/data/PG_VERSION" 70:70
  down pg
  up pg2 postgres 536870912 base=$other env=POSTGRES_PASSWORD=x vol="$X/v/pg/data:/var/lib/postgresql/data:idmap"
  check "a later start in another range reads the row" soon within pg2 'psql -U postgres -tc "select n from t" | grep -q 7'
  down pg2

  up web nginx 268435456
  check "nginx answers the node" soon answers "$IP"
  check "nginx's workers are uid 101 inside" within web 'cat /proc/[0-9]*/status | grep -q "^Uid:.101"'
  check "nobody outside" nobody_outside web; down web

  vol kv; up kv redis 268435456 vol="$X/v/kv/data:/data:idmap"
  check "redis writes to its volume" soon within kv 'redis-cli set a b && redis-cli save'
  check "the volume holds uid 999" owner "$X/v/kv/data/dump.rdb" 999:999
  check "nobody outside" nobody_outside kv; down kv

  vol s6; up s6 s6 536870912 env=PUID=1000 env=PGID=1000 vol="$X/v/s6/data:/config:idmap"
  check "an s6 image (its init is root, and writes and runs from /run) answers the node" soon answers "$IP"
  check "the volume holds the uid it was told, 1000" owner "$X/v/s6/data/www" 1000:1000
  check "nobody outside" nobody_outside s6; down s6

  echo "== what the range, the groups and the volume's mount hold back"
  mkdir -p "$X/v/shared"; chmod 755 "$X/v/shared"
  for f in 600 640; do echo node-secret >"$X/v/shared/mode$f"; chmod $f "$X/v/shared/mode$f"; done
  vol in; up in nginx 268435456 vol="$X/v/shared:/shared" vol="$X/v/in/data:/data:idmap"
  check "it runs" soon answers "$IP"
  for f in 600 640; do
    check "root inside cannot read the node's root:root file of mode $f in a mounted folder" refused R exec in cat "/shared/mode$f"
  done
  R exec in sh -c 'cp /bin/sh /data/sh; chmod 4755 /data/sh' >/dev/null 2>&1
  check "a set-uid root program it leaves on its volume is one on the node's disk too" test -u "$X/v/in/data/sh"
  up near nginx 268435456 base=$other
  check "gVisor's own process, taken, with every capability of its range, gets nothing of the node" \
    "$here/taken.sh" "$(cat "$X/i/in/pid")" "$(cat "$X/i/near/pid")"
  grep -c refused "$X/last" | sed 's/$/ attempts refused/; s/^/        /'; grep '^got' "$X/last" | sed 's/^/        /'
  down near; down in
  check "that program raises nobody, since the volume is mounted nosuid" not_root_by "$X/v/in/data/sh"
  mount -o remount,suid "$X/v/in"
  check "and would raise anyone if it were not" refused not_root_by "$X/v/in/data/sh"

  echo "== limits, output, ends"
  up big nginx 134217728 size=300m
  check "it runs" soon answers "$IP"
  check "200 MiB written to the root at 128 MiB of memory: the overlay is on disk" within big 'dd if=/dev/zero of=/fill bs=1M count=200 && test $(stat -c %s /fill) = 209715200'
  check "a write past the overlay's size is refused" refused R exec big dd if=/dev/zero of=/fill2 bs=1M count=200
  check "it still answers" soon answers "$IP"
  R exec big perl -e '$x = "A" x 400000000; sleep 9' >/dev/null 2>&1; ended big
  check "past its memory, the end counts an oom_kill" jq -e '.oom_kill > 0 and .exit == -9' "$X/i/big/end.json"; down big
  up self nginx 134217728 arg=sh arg=-c 'arg=echo to-out; echo to-err >&2; kill -9 $$'; ended self
  check "killed by its own hand, it counts none" jq -e '.oom_kill == 0 and (.exit == 137 or .exit == -9)' "$X/i/self/end.json"
  check "both outputs are kept" sh -c 'grep -q to-out "$1" && grep -q to-err "$1"' - "$X/i/self/out"; down self
  up seven nginx 134217728 arg=sh arg=-c 'arg=exit 7'; ended seven
  check "exit status 7 arrives" jq -e '.exit == 7' "$X/i/seven/end.json"; down seven
  up scr nginx 268435456 user=1000:1000 scratch=/run scratch=/var/cache/nginx
  check "nginx as user 1000 runs with scratch folders at /run and /var/cache/nginx" soon answers "$IP"; down scr
  up nos nginx 268435456 user=1000:1000; ended nos
  check "and does not without" jq -e '.exit == 1' "$X/i/nos/end.json"; down nos
  up kil nginx 268435456
  check "it runs" soon answers "$IP"
  echo 1 >/sys/fs/cgroup/x8/i-kil/cgroup.kill; ended kil; down kil
  check "after a kill of the cgroup nothing is left" nothing_left kil

  echo "== the check itself: an instance with no user mapping must be caught"
  up bad nginx 268435456 base=none; soon answers "$IP"
  check "uid 0 is seen on the node" refused nobody_outside bad
  grep runsc-sandbox "$X/last" | cut -c1-90 | sed 's/^/        /'; down bad
  unmount
}

clean() {
  local n
  for n in $(R list -quiet 2>/dev/null); do R delete --force "$n"; done
  for n in $(ip netns list | awk '/^x8-/{print $1}'); do ip netns del "$n"; done
  unmount; umount /run/x8/runsc/null-netns 2>/dev/null # one empty network namespace runsc keeps
  find /sys/fs/cgroup/x8 -depth -type d -delete 2>/dev/null
  rm -rf /var/tmp/x8 /run/x8
}

case ${1:-all} in
all) setup && checks ;;
setup) setup; exit ;;
check) checks ;;
clean) clean; exit ;;
*) sed -n 2,8p "$0"; exit 2 ;;
esac
[ $fails = 0 ] && echo "PASS" || { echo "FAIL ($fails)"; exit 1; }

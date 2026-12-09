#!/usr/bin/env bash
# Stage 4's Linux machine (plans/stage4.md, "Where it runs").
#
#   scripts/stage4-vm.sh install   install what is missing and fill the image cache (setup is
#                                  the same command)
#   scripts/stage4-vm.sh check     print each requirement as met or missing; exit 1 if any is
#                                  missing
#   scripts/stage4-vm.sh clean     remove what stage 4 leaves on the machine: containers under
#                                  /run/nextgen/runsc, ng-* namespaces, ngh* links, cgroups under
#                                  nextgen, table inet nextgen. It refuses on a machine marked live
#                                  (/etc/nextgen/live, scripts/home-trial/install.sh --live).
#
# Which machine, in this order:
# - On Linux, run as root: the machine it runs on.
# - STAGE4_SSH, from the environment or experiments/local.env (uncommitted): any Linux VM
#   reached with `ssh "$STAGE4_SSH"`, as root or as a user with passwordless sudo. install
#   needs apt (Debian or Ubuntu); on another distribution check still runs and names what is
#   missing.
# - STAGE4_VM: the OrbStack machine of that name, which must start with "nextgen-". The
#   script creates it only when STAGE4_CREATE=1, and never starts, stops or deletes a machine.
# What it installs: skopeo, umoci, nftables, iproute2, bzip2, curl and ca-certificates from
# the distribution, and runsc at the pinned gVisor release below, checked against its sha512.
set -euo pipefail

GVISOR_REL=20261130.0
CACHE=/var/tmp/nextgen-images      # the shared OCI layout, outside any agent's DIR
IMAGES="busybox:1.37 busybox:1.36"
here=$(cd "$(dirname "$0")" && pwd)
cmd=${1:-check}
case $cmd in check | setup | clean) ;; install) cmd=setup ;; *)
	echo "usage: $0 check|install|clean" >&2
	exit 1
	;;
esac

# The part that runs inside the machine, as root. $1 is check or setup.
inside() {
cat <<'IN'
set -uo pipefail
cmd=$1 REL=$2 CACHE=$3 IMAGES=$4
missing=0
req() { # req NAME TEST...
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then echo "met      $name"; else echo "missing  $name"; missing=1; fi
}
# The image package's tag: the first 32 hex of sha256 of the qualified reference.
qualify() { case $1 in */*) echo "$1" ;; *) echo "docker.io/library/$1" ;; esac; }
tagof() { printf %s "$(qualify "$1")" | sha256sum | cut -c1-32; }
cached() { grep -q "\"org.opencontainers.image.ref.name\":\"$(tagof "$1")\"" "$CACHE/index.json"; }

if [ "$cmd" = clean ]; then
  if [ -e /etc/nextgen/live ]; then echo "refusing: /etc/nextgen/live marks this machine live" >&2; exit 1; fi
  n=0
  for id in $(runsc --root /run/nextgen/runsc list -q 2>/dev/null); do
    runsc --root /run/nextgen/runsc delete --force "$id" >/dev/null 2>&1 && n=$((n + 1))
  done
  for ns in $(ip netns list 2>/dev/null | awk '$1 ~ /^ng-/ {print $1}'); do ip netns delete "$ns" && n=$((n + 1)); done
  for l in $(ip -o link show 2>/dev/null | awk -F': ' '$2 ~ /^ngh/ {sub(/@.*/, "", $2); print $2}'); do ip link delete "$l" 2>/dev/null && n=$((n + 1)); done
  if [ -d /sys/fs/cgroup/nextgen ]; then
    for c in /sys/fs/cgroup/nextgen/*/; do [ -d "$c" ] && rmdir "$c" 2>/dev/null && n=$((n + 1)); done
    rmdir /sys/fs/cgroup/nextgen 2>/dev/null
  fi
  nft delete table inet nextgen 2>/dev/null && n=$((n + 1))
  echo "removed $n"
  exit 0
fi
if [ "$cmd" = setup ]; then
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    need=""
    for p in skopeo umoci nftables iproute2 bzip2 curl ca-certificates; do dpkg -s "$p" >/dev/null 2>&1 || need="$need $p"; done
    if [ -n "$need" ]; then apt-get update -q && apt-get install -yq $need; fi
  else
    echo "install uses apt (Debian or Ubuntu); install skopeo, umoci, nftables, iproute2 and curl by hand" >&2
  fi
  if ! runsc --version 2>/dev/null | grep -q "release-$REL"; then
    url="https://storage.googleapis.com/gvisor/releases/release/$REL/$(uname -m)"
    tmp=$(mktemp -d /var/tmp/ng-gvisor.XXXXXX)
    # Older releases publish runsc alone. Newer ones publish only a tarball, whose runsc
    # needs the sidecars in gvisor-bin/ beside it (it looks for /usr/local/bin/gvisor-bin).
    ( cd "$tmp" && { { curl -fsSLO "$url/runsc" && curl -fsSLO "$url/runsc.sha512" && sha512sum -c runsc.sha512; } \
      || { curl -fsSLO "$url/gvisor.tar.bz2" && curl -fsSLO "$url/gvisor.tar.bz2.sha512" \
           && sha512sum -c gvisor.tar.bz2.sha512 && tar -xjf gvisor.tar.bz2 runsc gvisor-bin \
           && rm -rf /usr/local/bin/gvisor-bin && cp -a gvisor-bin /usr/local/bin/; }; } \
      && install -m 755 runsc /usr/local/bin/runsc ) || { rm -rf "$tmp"; echo "runsc install failed" >&2; exit 1; }
    rm -rf "$tmp"
  fi
  mkdir -p "$CACHE"
  for i in $IMAGES; do
    cached "$i" || skopeo copy --retry-times 2 "docker://$(qualify "$i")" "oci:$CACHE:$(tagof "$i")" >/dev/null
  done
fi

req "root" test "$(id -u)" = 0
req "arm64 or amd64 ($(uname -m))" sh -c 'case $(uname -m) in aarch64|x86_64) true ;; *) false ;; esac'
req "cgroup v2" test -f /sys/fs/cgroup/cgroup.controllers
req "memory controller enabled at the root" grep -qw memory /sys/fs/cgroup/cgroup.subtree_control
req "memory.peak" sh -c 'ls /sys/fs/cgroup/*/memory.peak | head -1 | grep -q .'
req "IPv6" sh -c 'test -f /proc/net/if_inet6 && test "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6)" = 0'
req "nftables" nft --version
req "iproute2 with netns" ip netns list
req "skopeo" skopeo --version
req "umoci" umoci --version
req "runsc release-$REL" sh -c "runsc --version | grep -q release-$REL"
req "1 GiB of free memory" sh -c 'test "$(awk "/MemAvailable/{print \$2}" /proc/meminfo)" -ge 1048576'
req "1 GB free under /var/tmp" sh -c 'test "$(df -Pk /var/tmp | awk "NR==2{print \$4}")" -ge 1000000'
for i in $IMAGES; do req "image cache holds $i ($CACHE)" cached "$i"; done
exit $missing
IN
}

run_inside() {
  if [ "$(uname -s)" = Linux ]; then
    [ "$(id -u)" = 0 ] || { echo "missing  root (run as root on Linux)"; exit 1; }
    bash -c "$(inside)" inside "$cmd" "$GVISOR_REL" "$CACHE" "$IMAGES"
    return
  fi
  local env="$here/../../local.env" ssh_host=${STAGE4_SSH:-}
  # shellcheck disable=SC1090
  [ -f "$env" ] && . "$env"
  ssh_host=${ssh_host:-${STAGE4_SSH:-}}
  if [ -n "$ssh_host" ]; then
    # The host's name stays in local.env or the environment; nothing here prints it.
    echo "met      a host named by STAGE4_SSH"
    inside | ssh -o BatchMode=yes "$ssh_host" \
      "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S bash -s -- $cmd $GVISOR_REL $CACHE '$IMAGES'"
    return
  fi
  local vm=${STAGE4_VM:-}
  command -v orb >/dev/null || { echo "missing  orb"; exit 1; }
  [ -n "$vm" ] || { echo "missing  STAGE4_VM (experiments/local.env)"; exit 1; }
  case $vm in nextgen-*) ;; *) echo "missing  STAGE4_VM starting with nextgen-"; exit 1 ;; esac
  local st
  st=$(orb list 2>/dev/null | awk -v m="$vm" '$1==m{print $2}')
  if [ -z "$st" ] && [ "$cmd" = setup ] && [ "${STAGE4_CREATE:-}" = 1 ]; then
    orb create ubuntu:noble "$vm"
    st=$(orb list 2>/dev/null | awk -v m="$vm" '$1==m{print $2}')
  fi
  [ -n "$st" ] || { echo "missing  the machine named by STAGE4_VM (STAGE4_CREATE=1 setup creates it)"; exit 1; }
  [ "$st" = running ] || { echo "missing  the machine is $st; this script does not start it"; exit 1; }
  echo "met      the machine named by STAGE4_VM, running"
  orb -m "$vm" -u root bash -c "$(inside)" inside "$cmd" "$GVISOR_REL" "$CACHE" "$IMAGES"
}

run_inside

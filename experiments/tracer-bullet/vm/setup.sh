#!/usr/bin/env bash
# Idempotent setup of the tracer-bullet node: an OrbStack machine with gVisor,
# skopeo and umoci. Run on the laptop. Touches only the machine named below.
set -euo pipefail
M=${TB_MACHINE:-nextgen-node}
GVISOR_REL=20261130.0

if ! orb list | awk '{print $1}' | grep -qx "$M"; then
  orb create ubuntu:noble "$M"
fi

orb -m "$M" -u root bash -s "$GVISOR_REL" <<'IN'
set -euo pipefail
REL=$1
export DEBIAN_FRONTEND=noninteractive
need=""
for p in bzip2 skopeo umoci jq curl; do dpkg -s "$p" >/dev/null 2>&1 || need="$need $p"; done
if [ -n "$need" ]; then apt-get update -q && apt-get install -yq $need; fi

if ! runsc --version 2>/dev/null | grep -q "release-$REL"; then
  arch=$(uname -m)   # aarch64 or x86_64, as the release bucket names them
  url="https://storage.googleapis.com/gvisor/releases/release/$REL/$arch"
  tmp=$(mktemp -d); cd "$tmp"
  curl -fsSLO "$url/gvisor.tar.bz2"
  curl -fsSLO "$url/gvisor.tar.bz2.sha512"
  sha512sum -c gvisor.tar.bz2.sha512
  tar -xjf gvisor.tar.bz2
  # The tarball holds runsc, containerd-shim-runsc-v1 and gvisor-bin/.
  find . -maxdepth 2 -name runsc -type f -exec install -m 755 {} /usr/local/bin/runsc \;
  find . -maxdepth 2 -name containerd-shim-runsc-v1 -type f -exec install -m 755 {} /usr/local/bin/ \;
  d=$(find . -maxdepth 2 -name gvisor-bin -type d | head -1)
  [ -n "$d" ] && rm -rf /usr/local/bin/gvisor-bin && cp -r "$d" /usr/local/bin/gvisor-bin
  cd /; rm -rf "$tmp"
fi
mkdir -p /var/lib/tb/oci /var/lib/tb/bundles /var/lib/tb/logs /var/lib/tb/state
runsc --version | head -1
skopeo --version
umoci --version
jq --version
echo -n "runsc smoke: "; runsc --network=none do echo ok
IN

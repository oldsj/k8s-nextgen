#!/usr/bin/env bash
# setup.sh, on the test VM as root: what scripts/stage4-vm.sh setup installs (skopeo, umoci,
# bzip2 from the distribution; runsc at the pinned gVisor release, checked against its SHA-512),
# a volume group made by hand on the data disk, then one server and one agent of the binary
# under test, a tenant, a Pinned volume and the workload, running busybox 1.36.
# UCHECK_HOST must name this throwaway machine's hostname: the script refuses any other.
set -u
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
REL=20261130.0
[ -e /etc/nextgen/live ] && { say "refusing: this machine is marked live"; exit 1; }
[ -n "${UCHECK_HOST:-}" ] && [ "$(hostname)" = "$UCHECK_HOST" ] || { say "refusing: UCHECK_HOST does not name this machine"; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 update -q >/dev/null 2>&1
apt-get -o DPkg::Lock::Timeout=300 install -yq skopeo umoci bzip2 lvm2 nftables curl >"$RD/apt.out" 2>&1 || { say "apt failed: $(tail -3 "$RD/apt.out")"; exit 1; }
if ! runsc --version 2>/dev/null | grep -q "release-$REL"; then
	url="https://storage.googleapis.com/gvisor/releases/release/$REL/$(uname -m)"
	tmp=$(mktemp -d /var/tmp/ng-gvisor.XXXXXX)
	(cd "$tmp" && { { curl -fsSLO "$url/runsc" && curl -fsSLO "$url/runsc.sha512" && sha512sum -c runsc.sha512; } ||
		{ curl -fsSLO "$url/gvisor.tar.bz2" && curl -fsSLO "$url/gvisor.tar.bz2.sha512" &&
			sha512sum -c gvisor.tar.bz2.sha512 && tar -xjf gvisor.tar.bz2 runsc gvisor-bin &&
			rm -rf /usr/local/bin/gvisor-bin && cp -a gvisor-bin /usr/local/bin/; }; } &&
		install -m 755 runsc /usr/local/bin/runsc) >"$RD/runsc.out" 2>&1 || { say "runsc install failed: $(tail -3 "$RD/runsc.out")"; exit 1; }
	rm -rf "$tmp"
fi
say "runsc: $(runsc --version | head -1)"
# The data disk: the one whole disk with no partition, no mount and no signature.
DISK=""
for d in $(lsblk -dn -o NAME,TYPE | awk '$2 == "disk" {print $1}'); do
	[ "$(lsblk -n "/dev/$d" | wc -l)" = 1 ] && [ -z "$(blkid -o value -s TYPE "/dev/$d")" ] && DISK=/dev/$d
done
[ -n "$DISK" ] || { say "no empty data disk: $(lsblk -dn -o NAME,SIZE,TYPE | tr '\n' ';')"; exit 1; }
pvcreate -qq "$DISK" >/dev/null && vgcreate -qq $VG "$DISK" >/dev/null || { say "vgcreate on $DISK failed"; exit 1; }
say "volume group $VG on $DISK ($(lsblk -dn -o SIZE "$DISK"))"
mkdir -p "$W/images" "$D" "$A" && chmod 755 "$W"
d=$(printf %s "$IMG_A" | sha256sum | cut -c1-32)
skopeo copy "docker://$IMG_A" "oci:$W/images:$d" >"$W/pull.out" 2>&1 ||
	skopeo copy "docker://mirror.gcr.io/library/busybox:1.36" "oci:$W/images:$d" >"$W/pull.out" 2>&1 || { say "seeding the cache failed: $(tail -2 "$W/pull.out")"; exit 1; }
d=$(skopeo inspect --raw docker://mirror.gcr.io/library/busybox:1.37 | sha256sum | cut -c1-64)
[ ${#d} = 64 ] || { say "no digest for busybox 1.37"; exit 1; }
echo "mirror.gcr.io/library/busybox@sha256:$d" >"$W/img_b"
say "image A $IMG_A (in the cache); image B $(img_b) (pulled by the agent)"
"$BIN" token add --file "$TOK" --person owner --role admin | tail -1 >"$W/token.owner"
"$BIN" token add --file "$TOK" --node node-b | tail -1 >"$W/token.node"
start_server || exit 1
"$BIN" authority --dir "$D" --secret-key "$D.secrets.key" >"$W/pin" || { say "authority: $(cat "$W/pin")"; exit 1; }
start_agent
sleep 2
kill -0 "$(cat "$W/agent.pid")" || { say "the agent exited: $(tail -5 "$A.out")"; exit 1; }
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by the ucheck check"}}]}' $T >"$W/tenant.json"
nx apply -f "$W/tenant.json" --tenant root --no-wait | tail -2
printf '{"changes":[{"op":"put","kind":"volume","name":"appdata","fields":{"class":"pinned","size":"64Mi"}}]}' >"$W/vol.json"
nx apply -f "$W/vol.json" --tenant $T --no-wait | tail -2
ap "$IMG_A" 1 term 3
i=0
until [ -n "$(vlog)" ] && [ "$(wc -l <"$(vlog)")" -gt 10 ]; do
	i=$((i + 1))
	[ $i -gt 240 ] && { say "the workload wrote nothing in 120 s"; nx view workload app --tenant $T | head -20; tail -20 "$A.out"; exit 1; }
	sleep 0.5
done
say "the workload writes: $(vlog): $(tail -1 "$(vlog)")"
say "device $(vdev) -> $(readlink -f "$(vdev)"); findmnt: $(findmnt -rn -o TARGET,SOURCE,FSTYPE -S "$(readlink -f "$(vdev)")" | tr '\n' ';')"
say "runsc list: $(runsc --root /run/nextgen/runsc list 2>&1 | tr '\n' ';')"
say "the agent's log:"
cat "$A.out" | cut -c1-200

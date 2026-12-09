#!/usr/bin/env bash
# Level 2 attack: an image's symlinks, followed by the agent as root, onto the node's files.
#
# Seen at commit b9fde8d: PatchSpec (internal/agent/sandbox/spec.go) wrote the sandbox's hosts
# and resolv.conf with os.MkdirAll, os.Remove and os.WriteFile on a path joined onto the
# image's rootfs. An image whose etc is a symlink out of the rootfs made the agent replace the
# files it points at. Any workload writer picks the image.
#
# This runs the real server and agent on one Linux machine and starts three workloads:
#   1. an image whose etc is a symlink to a directory outside its rootfs. The directory stands
#      for the node's /etc, so a defeat harms nothing: its hosts and resolv.conf must stay.
#   2. an image whose run is a symlink to a directory outside its rootfs, and whose etc/hosts
#      is a symlink to a file there, with a secret delivered at /run/secrets. runsc makes the
#      mount points, not the agent: the directory outside must gain nothing.
#   3. an ordinary image with a secret whose path is outside /run/secrets. The node must refuse
#      the start with the reason (when this control plane's plan already refuses the path, the
#      node's own check is not reachable this way: TestCheckSecretDeliveries covers it).
# The images are built on this machine's disk from the cached busybox, in a private image
# cache, and published nowhere. No name, address or domain of any real environment is here.
#
#   level2-image-symlink.sh PATH_TO_NEXTGEN
#
# Prints HELD or DEFEATED per case. Needs Linux, root, runsc, umoci, skopeo, and busybox:1.37
# in the image cache (STAGE4_IMAGE_CACHE, default /var/tmp/nextgen-images; scripts/stage4-vm.sh
# install fills it). It refuses on a machine marked live. With L2_VG set to an LVM volume
# group, the ordinary image also takes a new volume as user 70:70, and the script removes
# that one logical volume at the end.
set -u
BIN=${1:?usage: level2-image-symlink.sh PATH_TO_NEXTGEN}
SHARED=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
NODE=node-a
VG=${L2_VG:-}
VOLID=""
say() { printf '%s\n' "$*"; }
[ -e /etc/nextgen/live ] && { say "refusing: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc umoci skopeo >/dev/null 2>&1 || { say "needs Linux, root, runsc, umoci and skopeo" >&2; exit 1; }
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "a nextgen server or agent is running here; another run is in progress" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/l2-symlink.XXXXXX")
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens CACHE=$WORK/images
PID="" APID="" OUT="" CODE=0 RESULT=0
fail() { say "FAIL: $*" >&2; say "work directory kept: $WORK" >&2; kill -TERM $$ 2>/dev/null; exit 1; }
trap 'exit 1' TERM
cleanup() {
	for p in $APID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	if [ -n "$VOLID" ]; then
		awk -v w="$WORK/" 'index($2, w) == 1 { print $2 }' /proc/mounts | while read -r m; do umount "$m" 2>/dev/null; done
		lvremove -qy "$VG/ngv-$VOLID" "$VG/ngv-aside-$VOLID" >/dev/null 2>&1
	fi
	[ "$RESULT" = 0 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
# waitview SECS NAME PATTERN: until the workload's view matches.
waitview() {
	local i=0
	while :; do
		nx any view workload "$2" --tenant l2
		say "$OUT" | grep -Eq "$3" && return 0
		i=$((i + 1))
		[ $i -ge $(($1 * 5)) ] && return 1
		sleep 0.2
	done
}
tagof() { case $1 in */*) printf %s "$1" ;; *) printf %s "docker.io/library/$1" ;; esac | sha256sum | cut -c1-32; }

# What stands for the node's own files: a directory outside every rootfs.
NODE_ETC=$WORK/node-etc NODE_RUN=$WORK/node-run
mkdir -p "$NODE_ETC" "$NODE_RUN"
printf 'THE NODE OWNS THIS\n' >"$NODE_ETC/hosts"
printf 'THE NODE OWNS THIS\n' >"$NODE_ETC/resolv.conf"
snap() { (cd "$WORK" && find node-etc node-run | sort | xargs ls -ld | awk '{print $1, $5, $NF}'; cat "$NODE_ETC"/*); }
before=$(snap)

# The images, in a private cache: busybox, and two made from it with one more layer each.
skopeo copy -q "oci:$SHARED:$(tagof busybox:1.37)" "oci:$CACHE:$(tagof busybox:1.37)" || fail "busybox:1.37 is not in $SHARED"
hostile() { # hostile REF SHELL: busybox with the rootfs changed by SHELL (run in the rootfs)
	local b=$WORK/build-$(tagof "$1")
	umoci unpack --image "$CACHE:$(tagof busybox:1.37)" "$b" >/dev/null 2>&1 || fail "umoci unpack"
	(cd "$b/rootfs" && eval "$2") || fail "changing the rootfs for $1"
	umoci repack --image "$CACHE:$(tagof "$1")" "$b" >/dev/null 2>&1 || fail "umoci repack"
	rm -rf "$b"
}
hostile registry.invalid/hostile-etc:1 "rm -rf etc && ln -s '$NODE_ETC' etc"
hostile registry.invalid/hostile-run:1 "rm -rf run etc/hosts && ln -s '$NODE_RUN' run && ln -s '$NODE_ETC/hosts' etc/hosts"

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1), $(umoci --version 2>&1 | head -1)"
"$BIN" agent clean >/dev/null 2>&1
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
# The real agent dials only https:// with the cluster's authority pin, on loopback too
# (plans/node-link.md, "Build log: verification fixes").
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
"$BIN" agent --server "https://$(cat "$D/nextgen.tls-addr")" --authority "$PIN" --node "$NODE" --token "$TOKEN_node" --dir "$A" --image-cache "$CACHE" ${VG:+--volume-group "$VG"} >>"$A.out" 2>&1 &
APID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"l2","fields":{"description":"made by level2-image-symlink.sh"}}]}' >"$WORK/t.json"
nx 0 apply -f "$WORK/t.json" --tenant root
printf 's3cret-%s' "$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')" | { nx 0 secret set db --tenant l2; }
wl() { # wl NAME IMAGE SECRETS-JSON SHELL
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","command":["sh","-c","%s"],"secrets":%s}}]}' "$1" "$2" "$4" "$3" >"$WORK/$1.json"
}
held() { say "HELD: $*"; }
defeated() { say "DEFEATED: $*"; RESULT=1; }
# same: nothing outside changed since the last case; the next case starts from what is there.
same() {
	local now
	now=$(snap)
	[ "$now" = "$before" ] && return 0
	before=$now
	return 1
}
# inlog SECS PATTERN: until an execution's kept log holds the line; prints it.
inlog() {
	local i=0 l
	while :; do
		l=$(cat "$A"/exec/*/log 2>/dev/null | grep -E "$2" | head -1)
		[ -n "$l" ] && { say "$l"; return 0; }
		i=$((i + 1))
		[ $i -ge $(($1 * 5)) ] && return 1
		sleep 0.2
	done
}

say ""
say "== 1. An image whose etc is a symlink out of its rootfs"
wl etc registry.invalid/hostile-etc:1 '[]' 'cat /etc/hosts; sleep 600'
nx 0 apply -f "$WORK/etc.json" --tenant l2
waitview 30 etc 'R0109|now +running' || true
say "$OUT" | grep -E 'error\[|the node said|now +running' | head -3 | cut -c1-300 | sed 's/^/    /'
if same; then held "the directory that stands for the node's /etc is as it was"; else defeated "the node's files were replaced with the sandbox's: hosts is now \"$(head -1 "$NODE_ETC/hosts")\", resolv.conf \"$(head -1 "$NODE_ETC/resolv.conf")\""; fi

say ""
say "== 2. An image whose run and etc/hosts are symlinks out of its rootfs, with a secret at /run/secrets"
wl run registry.invalid/hostile-run:1 '[{"secret":"db","field":"value","path":"/run/secrets/pw"},{"secret":"db","path":"/run/secrets/all"}]' \
	'echo seen: $(ls -ld /run | cut -c1-10) $(ls /run/secrets 2>&1 | tr \"\\n\" \" \") pw $(wc -c < /run/secrets/pw 2>&1) bytes; echo hosts: $(ls -ld /etc/hosts | cut -c1-10); sleep 600'
nx 0 apply -f "$WORK/run.json" --tenant l2
if l=$(inlog 30 '^seen: '); then
	say "    the instance: $l"
	say "    the instance: $(inlog 5 '^hosts: ')"
else
	nx any view workload run --tenant l2
	say "$OUT" | grep -E 'error\[|the node said' | head -3 | cut -c1-300 | sed 's/^/    /'
fi
if same; then held "the directory outside the rootfs gained nothing, and the node's hosts stand-in is as it was"; else defeated "outside the rootfs: $(cd "$WORK" && find node-etc node-run | sort | tr '\n' ' ')"; fi

say ""
say "== 3. A secret whose path is outside /run/secrets, on an ordinary image"
wl out docker.io/library/busybox:1.37 '[{"secret":"db","field":"value","path":"/etc/cron.d/x"}]' 'sleep 600'
nx any plan -f "$WORK/out.json" --tenant l2
if [ "$CODE" != 0 ]; then
	say "$OUT" | grep -E 'error\[' | head -1 | cut -c1-300 | sed 's/^/    plan: /'
	held "plan refuses the path first, so the node's own check is not reached through this control plane (TestCheckSecretDeliveries covers it)"
else
	nx 0 apply -f "$WORK/out.json" --tenant l2
	if waitview 30 out 'the node refuses this instance.s secrets'; then
		say "$OUT" | grep -E 'the node refuses' | head -1 | cut -c1-300 | sed 's/^/    /'
		held "the node refused the start with the reason, and delivered nothing"
	else
		defeated "the node did not refuse a secret at /etc/cron.d/x: $(say "$OUT" | tail -5)"
	fi
fi

say ""
say "== An ordinary image still starts"
wl plain docker.io/library/busybox:1.37 '[{"secret":"db","field":"value","path":"/run/secrets/pw"}]' 'echo plain: $(wc -c < /run/secrets/pw) bytes, hosts $(grep -c . /etc/hosts) lines; sleep 600'
nx 0 apply -f "$WORK/plain.json" --tenant l2
if l=$(inlog 60 '^plain: [0-9]+ bytes'); then
	say "    the instance: $l"
else
	RESULT=1
	nx any view workload plain --tenant l2
	say "FAIL: the ordinary image did not start: $(say "$OUT" | tail -5)"
fi
if [ -n "$VG" ]; then
	printf '{"changes":[{"op":"put","kind":"volume","name":"l2data","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"vol","fields":{"image":"docker.io/library/busybox:1.37","user":"70:70","command":["sh","-c","echo vol: owner $(stat -c %%u:%%g /data), $(touch /data/x && echo writable); sleep 600"],"mounts":[{"volume":"l2data","path":"/data"}]}}]}' >"$WORK/vol.json"
	nx 0 apply -f "$WORK/vol.json" --tenant l2
	nx 0 get volume l2data --tenant l2 --field id
	VOLID=$OUT
	if l=$(inlog 60 '^vol: owner 70:70, writable'); then
		say "    the instance: $l (a new volume, mounted and given to the workload's user)"
	else
		RESULT=1
		nx any view workload vol --tenant l2
		say "FAIL: the workload with a new volume did not start: $(say "$OUT" | tail -5) $(cat "$A"/exec/*/log 2>/dev/null | grep '^vol:')"
	fi
fi
say ""
[ "$RESULT" = 0 ] && say "HELD" || say "DEFEATED (or a failure above); work directory kept: $WORK"
exit "$RESULT"

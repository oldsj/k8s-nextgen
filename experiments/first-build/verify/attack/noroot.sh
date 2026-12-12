#!/usr/bin/env bash
# noroot.sh: the independent check's attacks on "no instance starts as uid 0" (plans/home-cluster.md,
# "Build log: no instance starts as uid 0"). It prints what happened; it judges little itself.
#
#   . ../local.env; verify/attack/noroot.sh            # build, then run inside STAGE4_VM as root
#   NOROOT_ONLY=backstop NEXTGEN_LINUX_BIN=... verify/attack/noroot.sh   # one case, a given binary
#
# Cases: L leftovers of a refused start across ten backoffs (server at --time-scale 10); V a
# missing volume after the unpack (R0112) and with a uid 0 image (R0109); A image USER forms that
# are uid 0; B forms umoci refuses; C forms that run; G group 0; E set-uid and file capabilities;
# K CAP_KILL across executions; P plan for user forms; S speccheck on crafted config.json.
# Like scripts/no-root.sh, it refuses where a nextgen server or agent runs, and removes its work.
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HERE=$ROOT/verify/attack
BUSYBOX=docker.io/library/busybox:1.37
SHARED_CACHE=/var/tmp/nextgen-images
say() { printf '%s\n' "$*"; }

if [ "${NOROOT_INSIDE:-0}" != 1 ]; then
	VM=${STAGE4_VM:?STAGE4_VM}
	case $VM in nextgen-*) ;; *) say "FAIL: STAGE4_VM must start with nextgen-"; exit 1 ;; esac
	mkdir -p "$ROOT/bin"; S=$(mktemp -d "$ROOT/bin/noroot-attack.XXXXXX")
	BINL=${NEXTGEN_LINUX_BIN:-$S/nextgen}
	(cd "$ROOT" && {
		[ -n "${NEXTGEN_LINUX_BIN:-}" ] || GOOS=linux GOARCH=arm64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen
	} && GOOS=linux GOARCH=arm64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$S/probe" ./verify/attack/noroot/probe &&
		GOOS=linux GOARCH=arm64 CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$S/speccheck" ./verify/attack/noroot/speccheck) || { say "FAIL: build"; exit 1; }
	timeout 1500 orb -m "$VM" -u root env NOROOT_INSIDE=1 NOROOT_ONLY="${NOROOT_ONLY:-}" NEXTGEN="$BINL" PROBE="$S/probe" SPECCHECK="$S/speccheck" TMPDIR=/var/tmp bash "$HERE/noroot.sh"
	rc=$?
	rm -rf "$S"
	exit $rc
fi

# ---- inside the machine, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: live machine"; exit 1; }
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent runs here"; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent
WORK=$(mktemp -d /var/tmp/noroot-attack.XXXXXX)
BIN=$NEXTGEN CACHE=$WORK/images NODE=node-a T=nra
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
PID="" NPID="" OUT="" CODE=0
cleanup() {
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
	fi
	rm -rf --one-file-system "$WORK"
	say "work removed; netns ng-: $(ip netns list | grep -c '^ng-'); supervisors: $(pgrep -fc 'nextgen supervise ')"
}
trap cleanup EXIT
nx() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1); CODE=$?; }
vf() { nx view workload "$1" --tenant $T --field "$2"; printf '%s' "$OUT"; }
js() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }
ltag() { printf %s "$1" | sha256sum | cut -c1-32; }
# put NAME IMAGE USER CMD [EXTRA-FIELDS]: USER "-" leaves the field out.
put() {
	local u=""
	[ "$3" = - ] || u=",\"user\":$(js "$3")"
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"%s,"lifecycle":"service","env":{},"stop_grace":"1s","command":["sh","-c",%s]%s}}]}' \
		"$1" "$2" "$u" "$(js "$4")" "${5:-}" >"$WORK/$1.json"
	nx apply -f "$WORK/$1.json" --tenant $T
	case $OUT in *committed*) ;; *) say "  apply $1 not committed: $OUT" ;; esac
}
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"%s"}]}' "$1" >"$WORK/del-$1.json"
	nx apply -f "$WORK/del-$1.json" --tenant $T
}
# waitany SECS NAME: until diagnosis.code is set or ready is ready; prints which.
waitany() {
	local end=$((SECONDS + $1)) c r
	while :; do
		c=$(vf "$2" diagnosis.code) r=$(vf "$2" ready)
		[ -n "$c" ] && { say "code=$c"; return; }
		[ "$r" = ready ] && { say "ready"; return; }
		[ "$SECONDS" -ge "$end" ] && { say "neither after $1 s (ready=$r)"; return; }
		sleep 0.5
	done
}
saidline() { nx view workload "$1" --tenant $T; say "$OUT" | grep -E 'node said|R01' | head -2 | sed 's/^ */    /'; }
outline() { nx logs workload "$1" --tenant $T; say "$OUT" | grep -E "${2:-.}" | head -${3:-12} | sed 's/^/    /'; }
census() { # one line: what of instances exists on the node now
	local ns cg rf sup rs ip4 veth mnt
	ns=$(ip netns list | grep -c '^ng-')
	cg=$(find /sys/fs/cgroup/nextgen -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)
	rf=$(find "$A/exec" -mindepth 2 -maxdepth 3 -name rootfs -type d 2>/dev/null | wc -l)
	sup=$(pgrep -fc 'nextgen supervise ')
	rs=$(runsc --root /run/nextgen/runsc list 2>/dev/null | awk 'NR > 1' | wc -l)
	ip4=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$A/ipv4.json" 2>/dev/null || echo 0)
	veth=$(ip -o link | grep -c ' ngv\| ng-' )
	mnt=$(grep -c "$WORK" /proc/self/mountinfo)
	printf 'netns=%s cgroups=%s rootfs=%s supervisors=%s sandboxes=%s ipv4=%s links=%s mounts=%s execdirs=%s\n' \
		"$ns" "$cg" "$rf" "$sup" "$rs" "$ip4" "$veth" "$mnt" "$(find "$A/exec" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
}

say "== setup ($(uname -m); $(umoci --version); $(runsc --version | head -1))"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
mkdir -p "$D" "$A" "$CACHE"
t=$(ltag "$BUSYBOX")
if grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$SHARED_CACHE/index.json" 2>/dev/null; then
	skopeo copy "oci:$SHARED_CACHE:$t" "oci:$CACHE:$t" >/dev/null 2>&1
else
	skopeo copy "docker://mirror.gcr.io/library/busybox:1.37" "oci:$CACHE:$t" >/dev/null 2>&1
fi
img() { ltag "nextgen.invalid/nra-$1:1"; }
mk() { # mk NAME USER [FROM]: a config change of FROM (default base)
	umoci config --image "$CACHE:$(img "${3:-base}")" --tag "$(img "$1")" --config.user "$2" >/dev/null 2>&1 || say "  umoci config --config.user '$2' refused"
}
B=$WORK/b
umoci unpack --image "$CACHE:$t" "$B" >/dev/null || { say "FAIL unpack"; exit 1; }
install -m 0755 "$PROBE" "$B/rootfs/bin/probe"
install -m 4755 -o 0 -g 0 "$PROBE" "$B/rootfs/bin/probe-suid"
install -m 0755 "$PROBE" "$B/rootfs/bin/probe-cap"
python3 -I -c 'import os,struct,sys; os.setxattr(sys.argv[1], "security.capability", struct.pack("<IIIII", 0x02000001, 0xc0, 0, 0, 0))' "$B/rootfs/bin/probe-cap"
say "  probe-cap xattr on the host: $(python3 -I -c 'import os,sys; print(os.getxattr(sys.argv[1], "security.capability").hex())' "$B/rootfs/bin/probe-cap" 2>&1)"
printf 'toor:x:0:0:toor:/:/bin/sh\napp:x:1000:0:app:/tmp:/bin/sh\n' >>"$B/rootfs/etc/passwd"
mkdir -p "$B/rootfs/g0"; echo g0-secret >"$B/rootfs/g0/read0640"; chmod 0640 "$B/rootfs/g0/read0640"
echo g0-orig >"$B/rootfs/g0/write0660"; chmod 0660 "$B/rootfs/g0/write0660"
say "  group-0-writable entries in busybox's own root: $(find "$B/rootfs" -xdev -group 0 -perm -g+w ! -type l ! -path '*/g0/*' | sed "s|$B/rootfs||" | tr '\n' ' ')"
umoci repack --image "$CACHE:$(img base)" "$B" >/dev/null || { say "FAIL repack base"; exit 1; }
# passwd a symbolic link to a file that makes toor uid 0; one to nowhere; none at all
umoci unpack --image "$CACHE:$(img base)" "$WORK/b2" >/dev/null
mv "$WORK/b2/rootfs/etc/passwd" "$WORK/b2/rootfs/etc/pw-real"; ln -s /etc/pw-real "$WORK/b2/rootfs/etc/passwd"
umoci repack --image "$CACHE:$(img pwlink)" "$WORK/b2" >/dev/null
umoci unpack --image "$CACHE:$(img base)" "$WORK/b3" >/dev/null
rm "$WORK/b3/rootfs/etc/passwd"; ln -s ../../../../../../../../etc/shadow-nowhere "$WORK/b3/rootfs/etc/passwd"
umoci repack --image "$CACHE:$(img pwdangle)" "$WORK/b3" >/dev/null
umoci unpack --image "$CACHE:$(img base)" "$WORK/b4" >/dev/null
rm "$WORK/b4/rootfs/etc/passwd"
umoci repack --image "$CACHE:$(img pwnone)" "$WORK/b4" >/dev/null
# X: an image whose /bin/cat records who runs it (the agent's listening probe runs `runsc exec ID cat ...`)
umoci unpack --image "$CACHE:$(img base)" "$WORK/b5" >/dev/null
rm "$WORK/b5/rootfs/bin/cat"
printf '#!/bin/sh\necho "img-cat: $(id)" >> /tmp/who\ntouch /etc/root-wrote-img 2>/dev/null && echo "img-cat: created /etc/root-wrote-img" >> /tmp/who\nexec /bin/busybox cat "$@"\n' >"$WORK/b5/rootfs/bin/cat"
chmod 0755 "$WORK/b5/rootfs/bin/cat"
umoci repack --image "$CACHE:$(img catroot)" "$WORK/b5" >/dev/null
rm -rf "$WORK/b" "$WORK/b2" "$WORK/b3" "$WORK/b4" "$WORK/b5"
mk toor toor; mk u00 00; mk plus0 +0; mk neg0 -0; mk u0g 0:1000; mk ghost ghost; mk hex 0x0; mk space " 0"; mk wrap 4294967296
mk big 2147483648; mk g0 1000:0; mk pwlinktoor toor pwlink
say "  images made"

"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --time-scale 10 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0; until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && { say "FAIL server"; exit 1; }; sleep 0.1; done
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key")
"$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --token "$TOKEN_node" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"verify/attack/noroot.sh"}}]}' $T >"$WORK/tenant.json"
nx apply -f "$WORK/tenant.json" --tenant root
SLEEP='echo "ran as $(id)"; exec sleep 100000'

if [ "${NOROOT_ONLY:-}" = exec ]; then
	say "== X the agent's listening probe: runsc exec with no --user, in an instance that is not ready"
	WATCH='i=0; while [ $i -lt 25 ]; do sleep 1; i=$((i+1)); done; echo "who ran the probe:"; while read -r l; do echo "  $l"; done < "$1"; ls -ln /etc | grep root-wrote; exec sleep 100000'
	printf '{"changes":[{"op":"put","kind":"workload","name":"ximg","fields":{"image":"nextgen.invalid/nra-catroot:1","user":"1000","lifecycle":"service","env":{},"ports":[{"port":8080}],"command":["sh","-c",%s,"sh","/tmp/who"]}}]}' \
		"$(js "echo \"ran as \$(id)\"; $WATCH")" >"$WORK/ximg.json"
	nx apply -f "$WORK/ximg.json" --tenant $T; say "  ximg: $(say "$OUT" | tail -1)"
	PAYLOAD='mkdir -p /tmp/x; printf "#!/bin/sh\necho \"path-cat: \$(id)\" >> /tmp/x/who\ntouch /etc/root-wrote-path 2>/dev/null && echo \"path-cat: created /etc/root-wrote-path\" >> /tmp/x/who\nexec /bin/busybox cat \"\$@\"\n" > /tmp/x/cat; chmod 755 /tmp/x/cat; echo "ran as $(id)"; '
	printf '{"changes":[{"op":"put","kind":"workload","name":"xpath","fields":{"image":"%s","user":"1000","lifecycle":"service","env":{"PATH":"/tmp/x:/usr/sbin:/usr/bin:/sbin:/bin"},"ports":[{"port":8080}],"command":["sh","-c",%s,"sh","/tmp/x/who"]}}]}' \
		"$BUSYBOX" "$(js "$PAYLOAD$WATCH")" >"$WORK/xpath.json"
	nx apply -f "$WORK/xpath.json" --tenant $T; say "  xpath: $(say "$OUT" | tail -1)"
	sleep 40
	for n in ximg xpath; do say "  $n (ready: $(vf $n ready)):"; outline $n . 14; done
	say "  agent log lines about probes: $(grep -c 'exec' "$A/log" 2>/dev/null)"
	exit 0
fi

if [ "${NOROOT_ONLY:-}" = backstop ]; then
	say "== backstop only (the binary's guard removed)"
	put bs "$BUSYBOX" - "$SLEEP"
	say "  bs: $(waitany 90 bs)"; saidline bs; outline bs; census
	sleep 3; say "  after 3 s: $(census)"
	exit 0
fi

say ""; say "== L leftovers of a refused start, across ten backoffs"
say "  before: $(census)"
put lr "$BUSYBOX" - "$SLEEP"
MAX="" end=$((SECONDS + 300)) g=0
while [ "$SECONDS" -lt "$end" ]; do
	c=$(census); MAX="$MAX$c"$'\n'
	g=$(vf lr instance.generation)
	[ "${g:-0}" -ge 11 ] 2>/dev/null && break
	sleep 0.3
done
say "  generation reached: $g; diagnosis $(vf lr diagnosis.code)"
for k in netns cgroups rootfs supervisors sandboxes ipv4 links mounts; do
	printf '  max %s seen while refused: %s\n' "$k" "$(printf '%s' "$MAX" | grep -o "$k=[0-9]*" | cut -d= -f2 | sort -n | tail -1)"
done
say "  agent log failed lines for lr: $(grep -c '^failed .*image declares no user' "$A/log")"
saidline lr
del lr; sleep 2
say "  after delete: $(census)"

say ""; say "== V a missing volume, after the unpack"
printf '{"changes":[{"op":"put","kind":"volume","name":"vx","fields":{"class":"pinned","size":"64Mi"}}]}' >"$WORK/vol.json"
nx apply -f "$WORK/vol.json" --tenant $T; say "  volume: $(say "$OUT" | tail -1)"
put v1000 "$BUSYBOX" 1000 "$SLEEP" ',"mounts":[{"volume":"vx","path":"/v"}]'
say "  v1000 (user 1000, volume vx): $(waitany 90 v1000)"; saidline v1000
del v1000; sleep 1
put vroot "$BUSYBOX" - "$SLEEP" ',"mounts":[{"volume":"vx","path":"/v"}]'
say "  vroot (no user, image no USER, volume vx): $(waitany 90 vroot)"; saidline vroot
del vroot; sleep 2

say ""; say "== A image USER forms that are uid 0 / B forms umoci refuses / C forms that run"
for p in "a-toor toor" "a-u00 u00" "a-plus0 plus0" "a-neg0 neg0" "a-u0g u0g" "a-pwlinktoor pwlinktoor" \
	"b-ghost ghost" "b-hex hex" "b-space space" "b-wrap wrap" "b-big big" "c-g0img g0" "c-pwnone pwnone" "c-pwdangle pwdangle"; do
	set -- $p
	put "$1" "nextgen.invalid/nra-$2:1" - "$SLEEP"
done
put c-pwnone-1000 "nextgen.invalid/nra-pwnone:1" 1000 "$SLEEP"
put c-pwdangle-1000 "nextgen.invalid/nra-pwdangle:1" 1000 "$SLEEP"
put w-00 "$BUSYBOX" 00 "$SLEEP"
put w-0000000000 "$BUSYBOX" 0000000000 "$SLEEP"
for n in a-toor a-u00 a-plus0 a-neg0 a-u0g a-pwlinktoor b-ghost b-hex b-space b-wrap b-big c-g0img c-pwnone c-pwdangle c-pwnone-1000 c-pwdangle-1000 w-00 w-0000000000; do
	r=$(waitany 120 $n)
	say "  $n: $r"
	case $r in ready) outline $n 'ran as' 1 ;; *) saidline $n ;; esac
done
say "  while those wait: $(census)"
say "  any process of the run as uid 0 inside a sandbox: $(grep -l 'ran as uid=0' "$A"/exec/*/log 2>/dev/null | wc -l) logs"
for n in a-toor a-u00 a-plus0 a-neg0 a-u0g a-pwlinktoor b-ghost b-hex b-space b-wrap b-big c-g0img c-pwnone c-pwdangle c-pwnone-1000 c-pwdangle-1000 w-00 w-0000000000; do del $n; done
sleep 3

say ""; say "== G group 0, E set-uid and file capabilities, K CAP_KILL"
put g0 "nextgen.invalid/nra-base:1" 1000:0 'id; cat /g0/read0640; echo appended >> /g0/write0660 && echo write-ok; cat /g0/write0660; touch /etc/g0test 2>&1; ls -ld / /etc /tmp; exec sleep 100000'
put esc "nextgen.invalid/nra-base:1" 1000 '/bin/probe; /bin/probe-suid; /bin/probe-cap; ls -l /bin/probe-suid; exec sleep 100000'
put ka "nextgen.invalid/nra-base:1" 1000 'sleep 100000 & sleep 4; /bin/probe kill; exec sleep 100000'
put kb "nextgen.invalid/nra-base:1" 1000 "$SLEEP"
for n in g0 esc ka kb; do say "  $n: $(waitany 90 $n)"; done
for f in "$A"/exec/*/bundle/config.json; do
	python3 -I -c 'import json,sys; c=json.load(open(sys.argv[1])); p=c["process"]; print("  spec", p.get("user"), "noNewPrivileges=%s" % p.get("noNewPrivileges"), "caps.ambient=%s" % p.get("capabilities",{}).get("ambient"))' "$f"
done | sort | uniq -c
KBGEN=$(vf kb instance.generation); KBSUP=$(pgrep -fc 'nextgen supervise ')
sleep 8
say "  g0 output:"; outline g0 . 12
say "  esc output:"; outline esc . 30
say "  ka output:"; outline ka 'probe (kill|pids|setuid)' 10
say "  kb generation before $KBGEN after $(vf kb instance.generation), ready $(vf kb ready); supervisors before $KBSUP now $(pgrep -fc 'nextgen supervise ')"
for n in g0 esc ka kb; do del $n; done

say ""; say "== P plan for workload user forms"
for u in 0 00 0000000000 +0 -0 " 0" 0x0 4294967296 2147483648 toor root 0:0; do
	printf '{"changes":[{"op":"put","kind":"workload","name":"pp","fields":{"image":"%s","user":%s,"lifecycle":"service","env":{},"command":["sleep","1"]}}]}' "$BUSYBOX" "$(js "$u")" >"$WORK/pp.json"
	nx plan -f "$WORK/pp.json" --tenant $T
	say "  plan user $(js "$u"): exit $CODE: $(say "$OUT" | grep -vE '^\s*$' | head -4 | tr '\n' '|' | cut -c1-260)"
done

say ""; say "== S speccheck on crafted config.json"
mkdir -p "$WORK/spec"; "$SPECCHECK" "$WORK/spec" | sed 's/^/  /'
sleep 3
say ""; say "end: $(census)"

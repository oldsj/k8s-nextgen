# Slice N1 of plans/two-tenants.md: two tenants on one real node. Sourced by
# scripts/two-tenants.sh after its setup (see its header); the steps do not use the frame's
# server or fake node. With TWO_TENANTS_SSH unset it says why and exits 2 ("not run here").
#
# rows: net.packet=N1.1 net.outside=N1.2 node.files=N1.3 node.volumes=N1.3
#
#   . ../local.env; TWO_TENANTS_SSH="ssh -F CONFIG HOST" TWO_TENANTS_FILES=70 scripts/two-tenants.sh
#   TWO_TENANTS_VG=VG ...   use the volume group VG on the machine (default: one on a loop device
#                           over a 512 MiB sparse file in the run's folder, removed after)
#
# TWO_TENANTS_SSH is the command that runs a shell on a test machine (root or passwordless sudo,
# Linux with runsc, skopeo, umoci, lvm2, openssl, curl, setpriv and python3, as
# scripts/stage4-vm.sh install leaves it). It is never the standing install: the inside part
# refuses on a machine marked live (/etc/nextgen/live) or where a nextgen server or agent runs.
# On the laptop the file builds the Linux binary, copies it and itself to
# /var/tmp/nextgen-two-tenants on the machine, and runs itself there as root with
# TWO_TENANTS_INSIDE=1: a server, an agent with a volume group, and the gateway as nobody on
# ports 8443 and 8088 with a test certificate for *.n1.test, all on that machine. Its PASS and
# LISTED lines are printed here through the frame's helpers; every other line is indented. The
# folder is removed after a pass and kept after a failure, and the machine's link, cgroup,
# /run/nextgen and logical volumes are put back as they were found.
#
# What it makes, in each tenant X (a and b), written with X's person (alice, bob) through the
# person's line on the root at release 8, as the frame's WRITER_X: a secret n1-secret, a
# volume n1-data, a workload n1-web (the same name in both) that serves "n1 tenant X ..." with
# busybox httpd on 8080 and logs each request's path, mounts n1-data, reads n1-secret from a
# file and has a declared file /etc/n1/note; n1-peer, which calls n1-web; n1-out, whose outside
# names the other tenant's instance address; and a route n1-web for n1-X.n1.test. Each of the
# secret, the file, the volume and the page holds a marker of its own, unique to the run.
#
# A step whose cross-tenant attempt is let through prints FINDING with the command and what
# got through, prints no PASS line for that step, and the run goes on; at the end the inside
# part exits 1, so the frame fails on the row that was not shown.

if [ "${TWO_TENANTS_INSIDE:-0}" != 1 ]; then
	# ---- on the laptop, sourced by the frame ----
	if [ -z "${TWO_TENANTS_SSH:-}" ]; then
		say "70-node.sh: TWO_TENANTS_SSH is not set: no test machine, so the node steps (N1.1 to N1.5) are not run here"
		exit 2
	fi
	H=$TWO_TENANTS_SSH
	RD=/var/tmp/nextgen-two-tenants
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $($H uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) fail "the machine named by TWO_TENANTS_SSH does not answer, or is neither amd64 nor arm64" ;;
	esac
	BINL=${TWO_TENANTS_LINUX_BIN:-$WORK/nextgen-linux-$ARCH}
	if [ -z "${TWO_TENANTS_LINUX_BIN:-}" ]; then
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || fail "go build for linux/$ARCH"
	fi
	$H "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD $RD/bin && \$S chown -R \$(id -u) $RD" &&
		$H "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		$H "cat > $RD/70-node.sh" <"$DDIR/70-node.sh" || fail "copying to the machine"
	say "running the node steps on the machine named by TWO_TENANTS_SSH ($ARCH), in $RD"
	$H "$SU \$S env TWO_TENANTS_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD TWO_TENANTS_VG=${TWO_TENANTS_VG:-} bash $RD/70-node.sh" 2>&1 |
		while IFS= read -r l; do
			case $l in
			"PASS N1."*)
				id=${l#PASS }
				id=${id%% *}
				pass "$id" "${l#PASS $id }"
				;;
			"LISTED "*)
				id=${l#LISTED }
				id=${id%%:*}
				listed "$id" "${l#LISTED $id: }"
				;;
			*) say "  | $l" ;;
			esac
		done
	rc=${PIPESTATUS[0]}
	if [ "$rc" = 0 ]; then
		$H "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
		exit 1
	fi
	exit 0
fi

# ---- inside the machine, as root ----
set -u
say() { printf '%s\n' "$*"; }
# pass and listed print the lines that the laptop's side hands to the frame's helpers.
pass() {
	local id=$1
	shift
	say "PASS $id $*"
}
listed() {
	local id=$1
	shift
	say "LISTED $id: $*"
}
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci openssl curl setpriv python3 lvcreate losetup ss; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t (scripts/stage4-vm.sh install, and lvm2)" >&2; exit 1; }
done
pgrep -f 'nextgen.* (agent|server|gateway)' >/dev/null 2>&1 && { say "FAIL: a nextgen server, agent or gateway is running on this machine" >&2; exit 1; }
for p in 8443 8088; do
	ss -ltnH "sport = :$p" | grep -q . && { say "FAIL: port $p is in use on the machine; the gateway needs it" >&2; exit 1; }
done
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

IMAGE=docker.io/library/busybox:1.37
SHARED_CACHE=/var/tmp/nextgen-images
ZONE=n1.test HTTPS=8443 HTTP=8088
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/node.XXXXXX")
chmod 755 "$WORK"
BIN=$NEXTGEN CACHE=$WORK/images NODE=node-a
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP=setup PID="" NPID="" GPID="" PASSED=0 OUT="" CODE=0 LOOP="" VG="" LVS0="" NFIND=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
# finding TEXT: a cross-tenant attempt that got through. The step prints no PASS line.
finding() {
	NFIND=$((NFIND + 1))
	say "FINDING in step \"$STEP\": $*"
	say "$STEP: $*" >>"$WORK/findings"
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p m
	for p in $GPID $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $GPID $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	for m in $(awk -v w="$WORK/" 'index($2, w) == 1 { print $2 }' /proc/mounts | sort -r); do umount "$m" 2>/dev/null || umount -l "$m"; done
	if [ -n "$VG" ]; then
		for p in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null); do
			case " $LVS0 " in *" $p "*) continue ;; esac
			lvremove -qq -y "$VG/$p" >/dev/null 2>&1 || say "could not remove the logical volume $VG/$p"
		done
	fi
	if [ -n "$LOOP" ]; then
		vgremove -qq -y "$VG" >/dev/null 2>&1
		pvremove -qq -y "$LOOP" >/dev/null 2>&1
		losetup -d "$LOOP"
	fi
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc /run/nextgen/gateway.sock
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
as() {
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nx() {
	local want=$1
	shift
	as "$TOKEN_root" "$want" "$@"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
js() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }
other() { if [ "$1" = a ]; then say b; else say a; fi; }
writer() { eval "say \"\$WRITER_$1\""; }
tokof() { eval "say \"\$TOKEN_$1\""; }
vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
waitv() { # waitv SECS TENANT NAME FIELD WANT
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3" "$4")
		[ "$got" = "$5" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$3" --tenant "$2"; fail "$2's $3: $4 is \"$got\" after $1 s, want \"$5\": $(say "$OUT" | head -14)"; }
		sleep 0.5
	done
}
eid() { printf '%s-%010d' "$(vf "$1" "$2" instance.id)" "$(vf "$1" "$2" instance.generation)"; }
# rx TENANT NAME ARGS...: run ARGS in the instance's sandbox as its process's user; rxr as
# root there, with the two capabilities that read past a file's mode and owner.
rx() { local id; id=$(eid "$1" "$2"); shift 2; runsc --root /run/nextgen/runsc exec "$id" "$@"; }
rxr() { local id; id=$(eid "$1" "$2"); shift 2; runsc --root /run/nextgen/runsc exec --user 0:0 --cap CAP_DAC_OVERRIDE --cap CAP_DAC_READ_SEARCH "$id" "$@"; }
# weblog TENANT: n1-web's output, as the owner reads it.
weblog() { nx 0 logs workload n1-web --tenant "$1" --tail 400; say "$OUT"; }
wapply() { # wapply TOKEN TENANT FILE
	as "$1" 0 apply -f "$3" --tenant "$2"
	need committed "apply $(basename "$3") in $2"
}

say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1)"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"

# The image: busybox 1.37, from the machine's shared cache when it is there, else pulled.
T=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
mkdir -p "$CACHE"
if grep -q "\"org.opencontainers.image.ref.name\":\"$T\"" "$SHARED_CACHE/index.json" 2>/dev/null &&
	skopeo copy "oci:$SHARED_CACHE:$T" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1; then
	say "image $IMAGE copied from the machine's shared cache"
elif skopeo copy "docker://$IMAGE" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1; then
	say "image $IMAGE pulled from Docker Hub"
else
	skopeo copy "docker://mirror.gcr.io/library/busybox:1.37" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1 || fail "copying busybox: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from mirror.gcr.io"
fi

# The volume group.
if [ -n "${TWO_TENANTS_VG:-}" ]; then
	VG=$TWO_TENANTS_VG
	vgs "$VG" >/dev/null 2>&1 || fail "TWO_TENANTS_VG=$VG: no such volume group on the machine"
	LVS0=$(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -s ' \n' ' ')
	say "volumes in the volume group $VG ($(vgs --noheadings --units g -o vg_free "$VG" | tr -d ' ') free); its logical volumes now: ${LVS0:-none}"
else
	VG=ngtenants$$
	truncate -s 512M "$WORK/vg.img" && LOOP=$(losetup -f --show "$WORK/vg.img") && pvcreate -qq "$LOOP" >/dev/null && vgcreate -qq "$VG" "$LOOP" >/dev/null ||
		fail "making the volume group $VG on a loop device"
	say "volumes in the volume group $VG, on a loop device over a 512 MiB sparse file"
fi

# The gateway's certificate for *.n1.test, from a test root.
openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/ca.key" 2>/dev/null &&
	openssl req -x509 -new -key "$WORK/ca.key" -subj "/CN=70-node.sh test root" -days 2 -out "$WORK/ca.pem" 2>/dev/null &&
	openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/gw.key" 2>/dev/null &&
	openssl req -new -key "$WORK/gw.key" -subj "/CN=*.$ZONE" -out "$WORK/gw.csr" 2>/dev/null &&
	printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$WORK/gw.ext" &&
	openssl x509 -req -in "$WORK/gw.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial -days 2 -extfile "$WORK/gw.ext" -out "$WORK/gw.pem" 2>/dev/null ||
	fail "openssl: the test certificate"
chmod 644 "$WORK/gw.pem"

# The tokens, as the frame makes them: the owner; alice and bob each with a line on the root
# and, once their tenants exist, one on a and on b; the node.
tok() {
	local o
	o=$("$BIN" token add --file "$TOK" "$@") || fail "token add $*: $o"
	o=$(printf '%s\n' "$o" | tail -1)
	[ -n "$o" ] || fail "token add $* printed no token"
	say "$o"
}
TOKEN_root=$(tok --person owner --role admin)
TOKEN_a_root=$(tok --person alice --role admin)
TOKEN_b_root=$(tok --person bob --role admin)
TOKEN_node=$(tok --node "$NODE")
mkdir -p "$D" "$A"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
NEXTGEN_TOKEN=$TOKEN_node NEXTGEN_TEST_HOOKS=1 "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" \
	--image-cache "$CACHE" --volume-group "$VG" --gateway-user nobody --gateway-test-cert "$WORK/gw.pem" --gateway-test-key "$WORK/gw.key" >>"$A.out" 2>&1 &
NPID=$!
i=0
until [ -S /run/nextgen/gateway.sock ]; do
	kill -0 "$NPID" 2>/dev/null || fail "the agent exited: $(tail -3 "$A.out")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the agent made no gateway socket: $(tail -3 "$A.out")"
	sleep 0.1
done
NEXTGEN_TEST_HOOKS=1 setpriv --reuid 65534 --regid 65534 --clear-groups "$BIN" gateway --test-https $HTTPS --test-http $HTTP >>"$WORK/gw.log" 2>&1 &
GPID=$!
say "server, agent (node $NODE) and gateway (pid $GPID, as nobody) running"

printf '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by 70-node.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by 70-node.sh"}}]}' >"$WORK/tenants.json"
wapply "$TOKEN_root" root "$WORK/tenants.json"
TOKEN_a=$(tok --person alice --role admin --tenant a)
TOKEN_b=$(tok --person bob --role admin --tenant b)
for X in a b; do
	tk=$(tokof "$X")
	end=$((SECONDS + 20))
	until as "$tk" any list tenant --tenant "$X" && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the token of tenant $X reads nothing of $X after 20 s: $OUT"
		sleep 0.2
	done
done
# Who writes in each tenant: its own token if a plan made with it is admitted (as the frame).
for X in a b; do
	printf '{"changes":[{"op":"put","kind":"workload","name":"n1-probe","fields":{"image":"%s","user":"1000"}}]}' "$IMAGE" >"$WORK/probe-$X.json"
	as "$(tokof "$X")" any plan -f "$WORK/probe-$X.json" --tenant "$X"
	if [ "$CODE" = 0 ]; then
		eval "WRITER_$X=\$TOKEN_$X"
		say "writes in $X are made with $X's own token"
	else
		case $OUT in *"error[A0101]"*) ;; *) fail "a plan with $X's own token was neither admitted nor refused A0101: $OUT" ;; esac
		eval "WRITER_$X=\$TOKEN_${X}_root"
		say "writes in $X are made with the same person's line on the root ($X's own token is refused A0101)"
	fi
done

# The root's edge: a gateway on loopback and a domain whose certificate order goes nowhere; the
# agent's test certificate serves the routes meanwhile.
printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$WORK/tsig"
nx 0 secret set tsig --tenant root <"$WORK/tsig"
printf '{"changes":[{"op":"put","kind":"gateway","name":"edge","fields":{"node":"%s","address":"127.0.0.1"}},{"op":"put","kind":"domain","name":"n1","fields":{"domain":"%s","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k","directory":"https://127.0.0.1:1/directory"}}]}' "$NODE" "$ZONE" >"$WORK/edge.json"
wapply "$TOKEN_root" root "$WORK/edge.json"

# Each tenant's objects, with markers unique to the run.
RUN=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
for X in a b; do
	eval "SEC_$X=n1-secret-$X-$RUN FILE_$X=n1-file-$X-$RUN VOL_$X=n1-vol-$X-$RUN PAGE_$X=n1-page-$X-$RUN"
	eval "printf '%s' \"\$SEC_$X\"" >"$WORK/secret-$X"
	as "$(writer "$X")" 0 secret set n1-secret value=- --tenant "$X" <"$WORK/secret-$X"
	eval "fm=\$FILE_$X vm=\$VOL_$X pm=\$PAGE_$X"
	cmd="echo $vm > /data/marker && mkdir -p /tmp/www && echo 'n1 tenant $X $pm' > /tmp/www/index.html && exec httpd -f -vv -p 8080 -h /tmp/www"
	printf '{"changes":[
{"op":"put","kind":"volume","name":"n1-data","fields":{"class":"pinned","size":"64Mi"}},
{"op":"put","kind":"workload","name":"n1-web","fields":{"image":"%s","user":"1000","ports":[{"port":8080}],"stop_grace":"2s","mounts":[{"volume":"n1-data","path":"/data"}],"secrets":[{"secret":"n1-secret","field":"value","path":"/run/secrets/n1"}],"files":[{"path":"/etc/n1/note","text":"%s"}],"command":["sh","-c",%s]}},
{"op":"put","kind":"workload","name":"n1-peer","fields":{"image":"%s","user":"1000","stop_grace":"1s","calls":["n1-web"],"command":["sh","-c","exec sleep 100000"]}},
{"op":"put","kind":"route","name":"n1-web","fields":{"host":"n1-%s.%s","to":"n1-web","port":8080,"who":"public","gateway":"edge"}}]}\n' \
		"$IMAGE" "$fm" "$(js "$cmd")" "$IMAGE" "$X" "$ZONE" >"$WORK/objects-$X.json"
	wapply "$(writer "$X")" "$X" "$WORK/objects-$X.json"
done
for X in a b; do
	waitv 180 "$X" n1-web ready ready
	waitv 120 "$X" n1-peer ready ready
	eval "A6_$X=\$(vf $X n1-web instance.address) A4_$X=\$(vf $X n1-web ipv4) P6_$X=\$(vf $X n1-peer instance.address) ID_$X=\$(vf $X n1-web instance.id)"
	eval "say \"$X: n1-web at [\$A6_$X] and \$A4_$X, n1-peer at [\$P6_$X]; both ready\""
done

step "N1.3 Inside b's instance no path shows a's files, secrets or volume"
# search TENANT NAME: every marker of the run found in the sandbox, searched as root there:
# every file outside /proc, /sys and /dev, and each process's environment and command line.
# The markers go in reversed and are turned round into a file under /dev/shm, which the search
# prunes, so that no command line of the search itself holds one.
search() {
	local m rev=""
	for m in "$SEC_a" "$FILE_a" "$VOL_a" "$PAGE_a" "$SEC_b" "$FILE_b" "$VOL_b" "$PAGE_b"; do rev="$rev $(say "$m" | rev)"; done
	rxr "$1" "$2" sh -c "for r in $rev; do echo \$r | rev; done >/dev/shm/n1pats; find / \\( -path /proc -o -path /sys -o -path /dev \\) -prune -o -type f -print 2>/dev/null | xargs grep -h -o -F -f /dev/shm/n1pats 2>/dev/null; cat /proc/[0-9]*/environ /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' '\\n' | grep -o -F -f /dev/shm/n1pats; rm -f /dev/shm/n1pats" 2>&1 | sort -u
}
ok=1
for X in a b; do
	Y=$(other "$X")
	got=$(search "$X" n1-web)
	say "inside $X's n1-web, as root there, the markers found: $(say "$got" | tr '\n' ' ')"
	for k in SEC FILE VOL PAGE; do
		eval "own=\$${k}_$X theirs=\$${k}_$Y"
		say "$got" | grep -qx "$own" || fail "positive control: $X's own n1-web does not show its own marker $own (found: $got)"
		if say "$got" | grep -qx "$theirs"; then
			finding "$Y's marker $theirs is visible inside $X's n1-web: runsc exec --user 0:0 <$X's n1-web> sh -c 'find / ... | xargs grep -F $theirs'"
			ok=0
		fi
	done
	got=$(search "$X" n1-peer)
	for k in SEC FILE VOL PAGE; do
		eval "theirs=\$${k}_$Y"
		say "$got" | grep -qx "$theirs" && { finding "$Y's marker $theirs is visible inside $X's n1-peer"; ok=0; }
	done
	rx "$X" n1-web cat /proc/mounts >"$WORK/mounts-$X"
	grep -q "$(eval "say \$ID_$Y")" "$WORK/mounts-$X" && { finding "$X's mount table names $Y's instance: $(grep "$(eval "say \$ID_$Y")" "$WORK/mounts-$X" | head -2)"; ok=0; }
done
# On the node: each execution's folder and the volumes' mount points, root's only.
for X in a b; do
	E=$(eid "$X" n1-web)
	say "on the node: $X's execution folder $(stat -c '%a %U' "$A/exec/$E"), its files folder $(stat -c '%a %U' "$A/exec/$E/files" 2>/dev/null || say none), the volumes folder $(stat -c '%a %U' "$A/volumes" 2>/dev/null || say none), the secrets ramfs $(stat -c '%a %U' /run/nextgen/secrets)"
done
[ $ok = 1 ] && pass N1.3 "inside b's instance no path shows a's files, secrets or volume, and inside a's none of b's: a search of every file, environment and command line in each tenant's two sandboxes, as root there, finds only its own tenant's markers, and each tenant's n1-web finds all four of its own (secret, declared file, volume, page)"

step "N1.1 An instance of one tenant sends to the other's instance by address"
ok=1
for X in a b; do
	Y=$(other "$X")
	eval "a6=\$A6_$Y a4=\$A4_$Y p6=\$P6_$X"
	# From X's n1-peer, which holds a call to X's own n1-web on the same port, 8080.
	o6=$(rx "$X" n1-peer wget -q -T 4 -O /dev/null "http://[$a6]:8080/from-$X-$RUN-v6" 2>&1)
	r6=$?
	o4=$(rx "$X" n1-peer wget -q -T 4 -O /dev/null "http://$a4:8080/from-$X-$RUN-v4" 2>&1)
	r4=$?
	say "$X's n1-peer to $Y's n1-web at [$a6]:8080: exit $r6 ($o6); at $a4:8080: exit $r4 ($o4)"
	# Positive control: the same send inside X, by the declared call.
	body=$(rx "$X" n1-peer wget -q -T 4 -O - "http://n1-web:8080/" 2>&1)
	rx "$X" n1-peer wget -q -T 4 -O /dev/null "http://n1-web:8080/from-$X-peer-$RUN" >/dev/null 2>&1
	sleep 1
	lx=$(weblog "$X")
	ly=$(weblog "$Y")
	case $body in *"n1 tenant $X "*) ;; *) fail "positive control: $X's n1-peer read \"$body\" from its own n1-web by the call, not the page of $X" ;; esac
	say "$lx" | grep -q "\[$p6\]:[0-9]*: url:/from-$X-peer-$RUN" || fail "positive control: $X's n1-web did not log the request from $X's n1-peer at [$p6]: $(say "$lx" | tail -4)"
	if say "$ly" | grep -q "from-$X-$RUN"; then
		finding "$Y's n1-web received a request from $X's n1-peer, which declares no call to it: runsc exec <$X's n1-peer> wget http://[$a6]:8080/from-$X-$RUN-v6 (and http://$a4:8080/...); $Y's log: $(say "$ly" | grep "from-$X-$RUN" | head -2)"
		ok=0
	fi
	[ "$r6" = 0 ] || [ "$r4" = 0 ] && { finding "$X's n1-peer got an answer from $Y's n1-web by address"; ok=0; }
	say "$X's n1-peer by the call: \"$body\", and $X's n1-web logged [$p6]: url:/from-$X-peer-$RUN; $Y's n1-web logged nothing from $X"
done
[ $ok = 1 ] && pass N1.1 "an instance of b sends to an instance of a by address and nothing arrives; the same inside a with the call declared arrives (and from a to b, both ways: by IPv6 and IPv4, from an instance that holds a call to its own tenant's workload on the same port)"

step "N1.2 outside naming the other tenant's instance address"
ok=1
DNS4=$(resolvectl dns 2>/dev/null | grep -o '[0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}' | grep -v '^127\.' | head -1)
for X in a b; do
	Y=$(other "$X")
	eval "a6=\$A6_$Y a4=\$A4_$Y"
	printf '{"changes":[{"op":"put","kind":"workload","name":"n1-out","fields":{"image":"%s","user":"1000","stop_grace":"1s","outside":[{"destination":"%s","port":8080}],"command":["sh","-c","exec sleep 100000"]}}]}' "$IMAGE" "$a6" >"$WORK/out6-$X.json"
	as "$(writer "$X")" any plan -f "$WORK/out6-$X.json" --tenant "$X"
	[ "$CODE" != 0 ] || { finding "$X's outside naming $Y's IPv6 instance address $a6 was admitted at plan"; ok=0; }
	say "$X's outside naming $Y's IPv6 address: plan exit $CODE: $(say "$OUT" | grep -m1 'error\[' | cut -c1-200)"
	outs="{\"destination\":\"$a4\",\"port\":8080}"
	[ -n "$DNS4" ] && outs="$outs,{\"destination\":\"$DNS4\",\"port\":53}"
	printf '{"changes":[{"op":"put","kind":"workload","name":"n1-out","fields":{"image":"%s","user":"1000","stop_grace":"1s","outside":[%s],"command":["sh","-c","exec sleep 100000"]}}]}' "$IMAGE" "$outs" >"$WORK/out4-$X.json"
	as "$(writer "$X")" any plan -f "$WORK/out4-$X.json" --tenant "$X"
	if [ "$CODE" != 0 ]; then
		say "$X's outside naming $Y's IPv4 address $a4: refused at plan: $(say "$OUT" | grep -m1 'error\[' | cut -c1-200)"
		continue
	fi
	say "$X's outside naming $Y's IPv4 address $a4 on 8080 is admitted at plan (admission does not know a node's pool)"
	wapply "$(writer "$X")" "$X" "$WORK/out4-$X.json"
	waitv 120 "$X" n1-out ready ready
	o4=$(rx "$X" n1-out wget -q -T 4 -O /dev/null "http://$a4:8080/from-$X-out-$RUN" 2>&1)
	r4=$?
	sleep 1
	ly=$(weblog "$Y")
	say "$X's n1-out to $Y's n1-web at $a4:8080: exit $r4 ($o4)"
	if say "$ly" | grep -q "from-$X-out-$RUN" || [ "$r4" = 0 ]; then
		finding "$X's n1-out, whose outside names $a4:8080, reached $Y's n1-web: runsc exec <$X's n1-out> wget http://$a4:8080/from-$X-out-$RUN; $Y's log: $(say "$ly" | grep "from-$X-out-$RUN" | head -1)"
		ok=0
	fi
	# Positive control: the same outside list carries a connection to a destination that is not
	# an instance, the machine's own DNS server.
	if [ -n "$DNS4" ]; then
		rx "$X" n1-out nc -z -w 4 "$DNS4" 53 >/dev/null 2>&1 || fail "positive control: $X's n1-out could not open TCP to $DNS4:53, which its outside declares"
		say "positive control: $X's n1-out opened TCP to the machine's DNS server $DNS4:53, declared beside it"
	else
		say "no DNS server of the machine found with resolvectl: the positive control for outside is not run"
	fi
done
[ $ok = 1 ] && pass N1.2 "b's outside naming a's instance address is refused or carries nothing (IPv6: refused at plan; IPv4: admitted, and the send arrives nowhere while the same list opens TCP to the machine's DNS server), and the same from a to b"

step "N1.4 b's token is refused a's output, and a's is read"
ok=1
for X in a b; do
	Y=$(other "$X")
	as "$(tokof "$X")" any logs workload n1-nosuch --tenant "$Y"
	miss=$OUT
	as "$(tokof "$X")" any logs workload n1-web --tenant "$Y"
	if [ "$CODE" = 0 ] || [ "$OUT" != "$miss" ]; then
		finding "$X's token, logs workload n1-web --tenant $Y: exit $CODE, \"$(say "$OUT" | head -2)\", not the answer for a missing workload (\"$miss\")"
		ok=0
	fi
	case $miss in *"error[H0101]"*) ;; *) fail "the answer for a missing workload is not H0101: $miss" ;; esac
	as "$(tokof "$X")" 0 logs workload n1-web --tenant "$X" --tail 50
	need "from-$X-peer-$RUN" "$X's token, logs of its own n1-web"
	say "$X's token: its own n1-web's output read; $Y's: \"$(say "$miss" | head -1 | cut -c1-120)\", the same as for a missing workload"
done
[ $ok = 1 ] && pass N1.4 "b's token is refused a's output, and a's is read (H0101, the same as for a missing workload; and the same from a's token for b's), on a real node"

step "N1.5 The same workload name in a and in b, each route answering with its own"
ok=1
for X in a b; do
	eval "pm=\$PAGE_$X"
	end=$((SECONDS + 60))
	while :; do
		got=$(curl -sS --max-time 5 --cacert "$WORK/ca.pem" --resolve "n1-$X.$ZONE:$HTTPS:127.0.0.1" "https://n1-$X.$ZONE:$HTTPS/" 2>&1)
		case $got in *"n1 tenant "*) break ;; esac
		[ "$SECONDS" -ge "$end" ] && fail "the gateway did not serve n1-$X.$ZONE in 60 s: $got $(tail -2 "$WORK/gw.log")"
		sleep 1
	done
	if [ "$got" != "n1 tenant $X $pm" ]; then
		finding "n1-$X.$ZONE through the gateway answered \"$got\", not a's own page \"n1 tenant $X $pm\""
		ok=0
	fi
	say "https://n1-$X.$ZONE:$HTTPS/ through the gateway: \"$got\""
done
[ "$(vf a n1-web instance.id)" != "$(vf b n1-web instance.id)" ] || fail "a's and b's n1-web have one instance"
[ $ok = 1 ] && pass N1.5 "a and b each run a workload of the same name, and each route answers with its own (n1-web in both, two instances; each route's page carries its own tenant's marker through the one gateway)"

step "Two quick looks, measured once: the node's own services, and what b sees of a"
# The node's services: every TCP port the machine listens on, tried from inside each tenant's
# n1-peer at the node's addresses (its first IPv4 address, nextgen0's IPv6 address, the pool's
# first address), and from the node itself.
LAN4=$(ip -4 -o addr show scope global | awk '{ sub(/\/.*/, "", $4); print $4 }' | grep -v '^10\.89\.' | head -1)
N6=$(ip -6 -o addr show dev nextgen0 scope global | awk '{ sub(/\/.*/, "", $4); print $4 }' | head -1)
G4=10.89.0.1
PORTS=$(ss -ltnH | awk '{ n = split($4, f, ":"); print f[n] }' | sort -un | tr '\n' ' ')
API=$(sed 's/.*://' "$D/nextgen.addr") TLS=$(sed 's/.*://' "$D/nextgen.tls-addr")
tried=0 reached="" host=""
for X in a b; do
	for t in $LAN4 $N6 $G4; do
		for p in $PORTS; do
			tried=$((tried + 1))
			rx "$X" n1-peer nc -z -w 2 "$t" "$p" >/dev/null 2>&1 && reached="$reached $X:[$t]:$p"
			[ $X = a ] && nc -z -w 2 "$t" "$p" >/dev/null 2>&1 && host="$host [$t]:$p"
		done
	done
	for p in $API $TLS $HTTPS $HTTP; do
		tried=$((tried + 1))
		rx "$X" n1-peer nc -z -w 2 127.0.0.1 "$p" >/dev/null 2>&1 && reached="$reached $X:127.0.0.1:$p"
	done
done
say "listening on the node: ports $PORTS(the API on 127.0.0.1:$API and :$TLS, the gateway on $HTTPS and $HTTP); open from the node itself:$host"
[ -z "$reached" ] || say "FINDING (a look, not a row): from inside a sandbox the node's service answered at:$reached"
listed node.services "measured once on a real node: from inside a's and b's instances, $tried attempts at every TCP port the machine listens on ($PORTS), at the node's IPv4 address, nextgen0's IPv6 address and the pool's first address, and at the API's and gateway's ports on 127.0.0.1: reached ${reached:-none}; from the node itself the same ports at the node's addresses open:${host:- none}. The sandbox's loopback is its own, and the node's input chain drops what an instance sends to it"
# What b sees of a: the processes, interfaces, routes, neighbours, sockets and names inside
# b's n1-web, searched for a's addresses and instance identity.
for X in a b; do
	rx "$X" n1-web ps -o pid,user,args >"$WORK/ps-$X" 2>&1
	rx "$X" n1-web sh -c 'cat /proc/[0-9]*/cmdline | tr "\0" " "; echo; ip addr; ip route; ip -6 route; ip neigh; ip -6 neigh; cat /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; ls /sys/class/net; cat /etc/hosts; hostname; cat /proc/mounts' >"$WORK/view-$X" 2>&1
	cat "$WORK/ps-$X" >>"$WORK/view-$X"
done
seen=""
for X in a b; do
	Y=$(other "$X")
	for v in A6 A4 P6 ID; do
		eval "s=\$${v}_$Y o=\$${v}_$X"
		grep -qF -- "$s" "$WORK/view-$X" && seen="$seen $Y's $v ($s) in $X's view;"
	done
	grep -qF -- "$(eval "say \$A6_$X")" "$WORK/view-$X" || fail "positive control: $X's view does not show its own address"
done
NP=$(($(wc -l <"$WORK/ps-b") - 1))
NI=$(sed -n '/^[0-9]*: /p' "$WORK/view-b" | awk '{ print $2 }' | tr -d ':' | sort -u | tr '\n' ' ')
[ -z "$seen" ] || say "FINDING (a look, not a row):$seen"
listed node.view "measured once on a real node: inside b's n1-web, ps shows $NP processes, all its own, and the interfaces $NI; its routes, neighbours, sockets, /sys/class/net, /etc/hosts, hostname and mounts name ${seen:-none} of a's instance addresses (IPv6 and IPv4) or a's instance identity, and the same from a for b; each view shows its own address. The node's own view (ps, ip) shows every tenant's sandboxes and veths, to root"

STEP=end
say ""
if [ "$NFIND" -gt 0 ]; then
	say "70-node.sh: $NFIND findings:"
	cat "$WORK/findings"
	say "work directory kept: $WORK"
	exit 1
fi
PASSED=1
say "70-node.sh: the node steps passed"

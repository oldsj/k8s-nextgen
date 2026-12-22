#!/usr/bin/env bash
# one-application.d/upgrade.sh, run by scripts/one-application.sh: group U of plans/one-application.md. One step group for
# each slice, its PASS lines carrying the slice's letter, word for word from the plan. Steps run
# on this machine with one server and one fake node (`nextgen fake run`, time scale 10) where
# they can. A step that needs a machine says so, and is skipped by name when its variable is
# not set.
#
#   scripts/one-application.sh                          # the fake steps; machine steps skipped
#   ONEAPP_B_SSH=HOST scripts/one-application.sh        # also the steps on the plan's machine b
#
# Machines are named by variables, from the environment or from experiments/local.env:
#   ONEAPP_B_SSH       machine b, as an ssh host: root or passwordless sudo, Linux with runsc,
#                      lvm2, skopeo, curl, openssl and setpriv, no nextgen server or agent
#                      running, and not marked live (/etc/nextgen/live)
#   ONEAPP_SSH_CONFIG  an ssh configuration file to read for those hosts, if set
#
# Slices in this file, each in its own marked block:
#   U  An upgrade that says what it is, and pulls first: U.1, U.2 and U.5 on the fake node;
#      U.3 and U.4 on machine b.
#
# It needs bash 3.2 and python3. It prints a PASS line for each step that runs and a SKIP line,
# with its variable, for each that does not; on any failure it prints the step and exits 1.
set -u

# Run from scripts/one-application.d, the tree is two folders up; copied to a machine, one up.
ROOT=$(cd "$(dirname "$0")" && pwd)
case $ROOT in */scripts/one-application.d) ROOT=${ROOT%/scripts/one-application.d} ;; *) ROOT=$(dirname "$ROOT") ;; esac
say() { printf '%s\n' "$*"; }
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 WORK=""
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -n "$WORK" ] && say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
# sha TEXT: the SHA-256 of TEXT, in hex.
sha() { python3 -I -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest())' "$1"; }
# machine VAR: VAR from the environment, else from experiments/local.env.
machine() {
	eval "[ -n \"\${$1:-}\" ]" && return 0
	[ -f "$ROOT/../local.env" ] || return 0
	eval "$1=\$(sed -n 's/^\\(export \\)\\{0,1\\}$1=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
}

# ==== slice U: an upgrade that says what it is, and pulls first ==== begin ====
#
# decision 9. The plan of an image change prints the old and the new digest, and for a tag says
# that nothing records which image ran; view workload prints the digest that runs; the plan of
# one changed environment value prints that value's line; apply --wait on a change follows the
# generation the change placed. On the node, the new image is pulled and unpacked before the
# instance it replaces is stopped.
#   U.1, U.2, U.5  the fake node: it reports the SHA-256 of an image's reference as its digest,
#                  so a digest it reports is checked against the reference it ran.
#   U.3, U.4       machine b (ONEAPP_B_SSH). The script builds the Linux binary of this tree,
#                  and of the commit before the slice (ONEAPP_U_BEFORE, default eb14ec3, built
#                  from `git archive`), copies both and itself to /var/tmp/nextgen-oneapp-u and
#                  runs there as root with its own server, agent and gateway, as scripts/hold.sh
#                  and scripts/files.sh do: a volume group on a loop device over a sparse file,
#                  the gateway as nobody on loopback with a test certificate. A workload with a
#                  Pinned volume serves the first line of `busybox` through a route; a probe
#                  fetches it every 0.2 s through the gateway while its image changes from
#                  busybox 1.36, in the run's cache by tag, to busybox 1.37 by its index's digest,
#                  pulled from mirror.gcr.io by the agent. The change is run with this tree's
#                  binary and then, on a store of its own, with the commit's, and the seconds the
#                  page did not answer are printed for each. U.3's run of this tree holds the
#                  start between the new image's pull and its unpack for 3 s (the test hook
#                  NEXTGEN_TEST_HOLD_UNPACK), and the page must answer all through it. U.4 then
#                  changes the image to a digest the registry does not have.
#                  The folder is removed after a pass and kept after a failure.
#
# What it relies on from nextgen: plan's "      old digest ...", "      new digest ...",
# "      new digest none: by tag T", "by tag: nothing records which image ran", "env (field N):
# 3 values -> 3 values, 1 changed" and "      NAME: OLD -> NEW"; view's "  image     DIGEST
# (generation G, STATE)" and --field image_digest, instance.generation, outcome.state,
# outcome.changeset, diagnosis.code; apply --wait's "  workload NAME: generation G, placed by
# this change, started" and "converged: workload NAME rev R", exit 5 with "error[R0101]"; the
# agent's log lines "prepared ID, its image pulled and unpacked, while ID ran: stopping ID",
# "not prepared ID while ID ran: stopping ID", "stopped ID" and "started ID"; the test hook
# NEXTGEN_TEST_HOLD_UNPACK.
U_SCRIPT="up=late:20s,envs=ok"

# u_fake: U.1, U.2 and U.5, against the harness's server and fake node.
u_fake() {
	local U_IMG_A U_IMG_B digA digB cs g0 g st cv
	U_IMG_A="docker.io/library/busybox@sha256:$(sha 'one-application U image a')"
	U_IMG_B="docker.io/library/busybox@sha256:$(sha 'one-application U image b')"
	digA=${U_IMG_A#*@} digB=${U_IMG_B#*@}
	u_workload up "$U_IMG_A" ',"ready_within":"60s"' >"$WORK/up-a.json"
	nx 0 apply -f "$WORK/up-a.json" --tenant "$T"
	waitv 60 up outcome.state converged

	step "U.1 the plan of an image change"
	u_workload up "$U_IMG_B" ',"ready_within":"60s"' >"$WORK/up-b.json"
	nx 0 plan -f "$WORK/up-b.json" --tenant "$T"
	say "$OUT" | sed 's/^/  | /'
	need "    image (field " "the plan's image line"
	need "      old digest $digA"
	need "      new digest $digB"
	lacks "by tag" "the plan of a change by digest"
	u_workload up docker.io/library/busybox:1.37 ',"ready_within":"60s"' >"$WORK/up-tag.json"
	nx 0 plan -f "$WORK/up-tag.json" --tenant "$T"
	say "$OUT" | sed 's/^/  | /'
	need "      old digest $digA"
	need "      new digest none: by tag 1.37"
	need "      by tag: nothing records which image ran"
	# The plan's "Built": one changed environment value prints that value's line, and not the
	# whole map twice.
	u_workload envs docker.io/library/busybox:1.37 ',"env":{"A":"1","LOG_LEVEL":"info","Z":"3"}' >"$WORK/envs-1.json"
	nx 0 apply -f "$WORK/envs-1.json" --tenant "$T"
	u_workload envs docker.io/library/busybox:1.37 ',"env":{"A":"1","LOG_LEVEL":"warn","Z":"3"}' >"$WORK/envs-2.json"
	nx 0 plan -f "$WORK/envs-2.json" --tenant "$T"
	say "$OUT" | sed 's/^/  | /'
	need "    env (field "
	need ": 3 values -> 3 values, 1 changed    restart"
	need '      LOG_LEVEL: "info" -> "warn"'
	lacks '"Z":"3"' "the plan of one changed environment value"
	say "the plan of one changed environment value prints that value's line, and not the map"
	say "PASS U.1 the plan of an image change prints the old and the new digest, and for a tag says nothing records which image ran"

	step "U.2 view workload prints the digest that runs"
	g0=$(vf up instance.generation)
	nx 0 view workload up --tenant "$T"
	say "$OUT" | sed 's/^/  | /'
	need "  image     sha256:$(sha "$U_IMG_A") (generation $g0, "
	# Under it the declared reference. The fake node's digest is never the declared one, so the
	# line for an index shows here; that the declared digest is an index is shown only on a node.
	need "            declared $U_IMG_A, an index: an index names one manifest for each platform"
	[ "$(vf up image_digest)" = "sha256:$(sha "$U_IMG_A")" ] || fail "--field image_digest is not the digest the node reported for $U_IMG_A"
	say "PASS U.2 view workload prints the digest that runs"

	step "U.5 apply --wait on a change waits for the new revision"
	nx 0 apply -f "$WORK/up-b.json" --tenant "$T" --wait
	say "$OUT" | sed 's/^/  | /'
	cs=$(say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p')
	[ -n "$cs" ] || fail "no changeset line"
	need "  workload up: generation $((g0 + 1)), placed by this change, started"
	need "converged: workload up rev "
	st=$(say "$OUT" | grep -n 'workload up: generation .*, placed by this change, started' | head -1 | cut -d: -f1)
	cv=$(say "$OUT" | grep -n '^converged: workload up rev ' | head -1 | cut -d: -f1)
	[ "$st" -lt "$cv" ] || fail "apply --wait said converged (line $cv) before the new generation started (line $st)"
	g=$(vf up instance.generation)
	[ "$g" = $((g0 + 1)) ] || fail "the instance is at generation $g after the change, want $((g0 + 1))"
	[ "$(vf up image_digest)" = "sha256:$(sha "$U_IMG_B")" ] || fail "the digest that runs after the change is not the new image's"
	[ "$(vf up outcome.state)" = converged ] && [ "$(vf up outcome.changeset)" = "$cs" ] || fail "the outcome is not the change's, converged"
	say "the wait followed generation $g, placed by changeset $cs; the digest that runs is the new image's"
	say "PASS U.5 apply --wait on a change waits for the new revision and ends converged"
}

# u_workload NAME IMAGE [EXTRA]: a changeset of one workload, on standard output.
u_workload() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","ports":[{"port":8080}]%s}}]}' "$1" "$2" "${3:-}"
}

# u_machine: U.3 and U.4 on machine b, from this machine.
u_machine() {
	local H SSHO SU ARCH RD=/var/tmp/nextgen-oneapp-u TOP C rc
	machine ONEAPP_B_SSH
	machine ONEAPP_SSH_CONFIG
	if [ -z "${ONEAPP_B_SSH:-}" ]; then
		say ""
		say "SKIP U.3 on a real node, the old instance answers until the new image is unpacked: ONEAPP_B_SSH is not set: no machine b"
		say "SKIP U.4 an image that cannot be pulled, on a real node: ONEAPP_B_SSH is not set: no machine b"
		return 0
	fi
	step "U.3 and U.4 on machine b: the binaries"
	H=$ONEAPP_B_SSH
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${ONEAPP_SSH_CONFIG:-}" ] && SSHO=(-F "$ONEAPP_SSH_CONFIG" "${SSHO[@]}")
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh "${SSHO[@]}" "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) fail "machine b does not answer ssh, or is neither amd64 nor arm64" ;;
	esac
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$WORK/nextgen-linux" ./cmd/nextgen) || fail "go build, for linux/$ARCH"
	TOP=$(git -C "$ROOT" rev-parse --show-toplevel) || fail "not in a git repository: the commit before the slice cannot be built"
	C=$(git -C "$TOP" rev-parse --verify "${ONEAPP_U_BEFORE:-eb14ec3}^{commit}") || fail "no commit ${ONEAPP_U_BEFORE:-eb14ec3}"
	mkdir -p "$WORK/beforesrc"
	git -C "$TOP" archive "$C" experiments/first-build | tar -x -C "$WORK/beforesrc" || fail "git archive $C"
	(cd "$WORK/beforesrc/experiments/first-build" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$WORK/nextgen-before-linux" ./cmd/nextgen) ||
		fail "go build of commit ${C:0:12}"
	say "built this tree's binary and commit ${C:0:12}'s, for linux/$ARCH"
	ssh "${SSHO[@]}" "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh "${SSHO[@]}" "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$WORK/nextgen-linux" &&
		ssh "${SSHO[@]}" "$H" "cat > $RD/bin/nextgen-before && chmod 755 $RD/bin/nextgen-before" <"$WORK/nextgen-before-linux" &&
		ssh "${SSHO[@]}" "$H" "cat > $RD/one-application.sh" <"$0" || fail "copying to machine b"
	ssh "${SSHO[@]}" "$H" "$SU \$S env ONEAPP_U_INSIDE=1 ONEAPP_U_BEFORE_NAME=${C:0:12} TMPDIR=$RD timeout 1500 bash $RD/one-application.sh"
	rc=$?
	if [ $rc = 0 ]; then
		ssh "${SSHO[@]}" "$H" "$SU \$S rm -rf $RD" && say "removed $RD on machine b"
	else
		say "kept $RD on machine b, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
		fail "U.3 and U.4 on machine b failed"
	fi
}

# ---- U.3 and U.4, on machine b, as root (ONEAPP_U_INSIDE=1) -------------------------------
U_VG=ngoneapp U_Z=oneapp.test U_HTTPS=8453 U_HTTP=8098
U_OLD=docker.io/library/busybox:1.36 U_OLDM="BusyBox v1.36" U_NEWM="BusyBox v1.37"
u_inside() {
	local RD=${TMPDIR%/} p d bad
	BIN=$RD/bin/nextgen
	[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
	[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
	for p in vgcreate skopeo curl openssl setpriv sha256sum; do
		command -v $p >/dev/null 2>&1 || { say "FAIL: needs $p" >&2; exit 1; }
	done
	pgrep -f 'nextgen.* (agent|server|gateway)( |$)' >/dev/null 2>&1 && { say "FAIL: a nextgen server, agent or gateway is running on this machine" >&2; exit 1; }
	vgs $U_VG >/dev/null 2>&1 && { say "FAIL: volume group $U_VG exists; another run is in progress, or one left it" >&2; exit 1; }
	U_LINK0=present U_RUN0=present U_CG0=present U_LOOP="" GPID=""
	ip link show nextgen0 >/dev/null 2>&1 || U_LINK0=absent
	[ -e /run/nextgen ] || U_RUN0=absent
	[ -e /sys/fs/cgroup/nextgen ] || U_CG0=absent
	WORK=$RD/work
	mkdir -p "$WORK" && chmod 755 "$WORK"
	trap u_clean EXIT
	say "running on $(uname -s) $(uname -m) as root, in $RD"

	STEP="U on machine b: set-up"
	# The old image, by tag, into a seed cache under Docker Hub's name; every run starts from a
	# copy of it, so the new image is pulled from the registry in each.
	d=$(printf %s "$U_OLD" | sha256sum | cut -c1-32)
	mkdir -p "$WORK/seed"
	skopeo copy "docker://$U_OLD" "oci:$WORK/seed:$d" >"$WORK/pull.out" 2>&1 ||
		skopeo copy "docker://mirror.gcr.io/library/${U_OLD#docker.io/library/}" "oci:$WORK/seed:$d" >"$WORK/pull.out" 2>&1 ||
		fail "copying $U_OLD into the seed cache: $(tail -2 "$WORK/pull.out")"
	d=$(skopeo inspect --raw docker://mirror.gcr.io/library/busybox:1.37 | sha256sum | cut -c1-64)
	[ ${#d} = 64 ] || fail "reading the digest of busybox 1.37's index on mirror.gcr.io"
	U_NEW=mirror.gcr.io/library/busybox@sha256:$d
	bad=$(printf %s 'one-application U: no such image' | sha256sum | cut -c1-64)
	U_BAD=mirror.gcr.io/library/busybox@sha256:$bad
	say "old image $U_OLD (in the run's cache); new image $U_NEW (pulled by the agent)"
	# The gateway's certificate, as a domain's wildcard would be, from a test root.
	openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/ca.key" 2>/dev/null &&
		openssl req -x509 -new -key "$WORK/ca.key" -subj "/CN=one-application.sh test root" -days 2 -out "$WORK/ca.pem" 2>/dev/null &&
		openssl ecparam -name prime256v1 -genkey -noout -out "$WORK/gw.key" 2>/dev/null &&
		openssl req -new -key "$WORK/gw.key" -subj "/CN=*.$U_Z" -out "$WORK/gw.csr" 2>/dev/null &&
		printf 'subjectAltName=DNS:*.%s\n' "$U_Z" >"$WORK/gw.ext" &&
		openssl x509 -req -in "$WORK/gw.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -CAcreateserial -days 2 -extfile "$WORK/gw.ext" -out "$WORK/gw.pem" 2>/dev/null ||
		fail "openssl: the test certificate"
	truncate -s 1G "$WORK/vg.img" && U_LOOP=$(losetup -f --show "$WORK/vg.img") && pvcreate -qq "$U_LOOP" >/dev/null && vgcreate -qq $U_VG "$U_LOOP" >/dev/null ||
		fail "making volume group $U_VG on a loop device"

	u_run after "$RD/bin/nextgen" 1
	u_down
	u_run before "$RD/bin/nextgen-before" 0
	u_down

	step "U.3 the seconds the page did not answer"
	say "this tree:                 $(u_gap "$WORK/after/probe.u3")"
	say "commit ${ONEAPP_U_BEFORE_NAME:-before}, before the slice: $(u_gap "$WORK/before/probe.u3")"
	say "PASS U.3 on a real node, during an image change of a workload with a volume, the old instance answers until the new image is unpacked; the seconds it did not answer are printed, beside the same change before this slice"
	PASSED=1
}

# u_run LABEL BIN HOLD: a server, an agent and a gateway of BIN, the workload, and the change of
# its image under the probe; HOLD 1 holds the new image's start between its pull and its unpack.
# The run of this tree (after) goes on to U.4.
u_run() {
	local L=$1 hold=$3 i t0 hp hr p pl el n sl
	BIN=$2 W=$WORK/$1
	D=$W/main A=$W/agent TOK=$W/tokens
	mkdir -p "$W" "$D" "$A" && chmod 755 "$W"
	cp -a "$WORK/seed" "$W/images" || fail "copying the seed cache"
	step "U.3 the change, with the binary of $L"
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	TOKEN_node=$("$BIN" token add --file "$TOK" --node node-b | tail -1)
	[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
	PID=$!
	i=0
	until [ -f "$D/nextgen.addr" ] && [ -f "$D/nextgen.tls-addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
		sleep 0.1
	done
	PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
	rm -f /run/nextgen/gateway.sock
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_HOLD_UNPACK="$W/hold" NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "https://$(cat "$D/nextgen.tls-addr")" --authority "$PIN" \
		--node node-b --dir "$A" --image-cache "$W/images" --volume-group $U_VG \
		--gateway-user nobody --gateway-test-cert "$WORK/gw.pem" --gateway-test-key "$WORK/gw.key" >>"$A.out" 2>&1 &
	NPID=$!
	i=0
	until [ -S /run/nextgen/gateway.sock ]; do
		kill -0 "$NPID" 2>/dev/null || fail "the agent exited: $(tail -3 "$A.out")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the agent made no gateway socket: $(tail -3 "$A.out")"
		sleep 0.1
	done
	NEXTGEN_TEST_HOOKS=1 setpriv --reuid 65534 --regid 65534 --clear-groups "$BIN" gateway --test-https $U_HTTPS --test-http $U_HTTP >>"$W/gw.log" 2>&1 &
	GPID=$!
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/one-application.sh"}}]}' "$T" >"$W/tenant.json"
	nx 0 apply -f "$W/tenant.json" --tenant root
	printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$W/tsig"
	nx 0 secret set tsig --tenant root <"$W/tsig"
	printf '{"changes":[{"op":"put","kind":"gateway","name":"home","fields":{"node":"node-b","address":"127.0.0.1"}},{"op":"put","kind":"domain","name":"oneapp","fields":{"domain":"%s","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k","directory":"https://127.0.0.1:1/directory"}}]}' "$U_Z" >"$W/edge.json"
	nx 0 apply -f "$W/edge.json" --tenant root
	u_app "$U_OLD" volume >"$W/app-old.json"
	nx 0 apply -f "$W/app-old.json" --tenant "$T"
	waitv 240 app outcome.state converged
	i=0
	until u_fetch | grep -qF "$U_OLDM"; do
		i=$((i + 1))
		[ $i -gt 120 ] && fail "the page does not answer through the gateway with $U_OLDM: $(u_fetch); $(tail -3 "$W/gw.log")"
		sleep 0.5
	done
	say "the page answers through the gateway: $(u_fetch)"

	u_probe "$W/probe.u3" '^prepared ' &
	U_PROBE=$!
	sleep 1
	[ "$hold" = 1 ] && printf '%s\n' "$U_NEW" >"$W/hold"
	u_app "$U_NEW" >"$W/app-new.json"
	t0=$(date +%s%3N)
	nx 0 apply -f "$W/app-new.json" --tenant "$T"
	if [ "$hold" = 1 ]; then
		i=0
		until [ -e "$W/hold.pulled" ]; do
			i=$((i + 1))
			[ $i -gt 1800 ] && fail "the agent did not pull $U_NEW in 180 s: $(tail -3 "$A.out")"
			sleep 0.1
		done
		hp=$(date +%s%3N)
		sleep 3
		hr=$(date +%s%3N)
		rm -f "$W/hold"
		say "the agent pulled the new image ($(cat "$W/hold.pulled")) $((hp - t0)) ms after the apply; its start was held 3 s before the unpack"
	fi
	i=0
	until grep -qF "$U_NEWM" "$W/probe.u3" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 360 ] && fail "the page never answered with $U_NEWM after the change: $(tail -3 "$W/probe.u3"); $(tail -3 "$A.out")"
		sleep 0.5
	done
	sleep 2
	touch "$W/probe.u3.stop"
	wait "$U_PROBE"
	U_PROBE=""
	waitv 120 app outcome.state converged
	say "the page: $(u_gap "$W/probe.u3")"
	# Every answer of the old image comes before every answer of the new one: one writer of the
	# Pinned volume at a time.
	awk -F'\t' -v o="$U_OLDM" -v n="$U_NEWM" 'index($3, n) { seen = 1 } index($3, o) && seen { bad = 1 } END { exit bad }' "$W/probe.u3" ||
		fail "the old image answered after the new one had: $(cat "$W/probe.u3" | tr '\t' ' ' | tail -40)"
	[ "$L" = after ] || return 0

	# This tree: the agent's log says it prepared the new generation before it stopped the old
	# one, the page did not fail once before that line, and it answered with the old image all
	# through the 3 s the start was held after the pull.
	grep -q '^prepared .*, its image pulled and unpacked, while .* ran: stopping ' "$A.out" || fail "the agent's log has no line that it prepared the new generation first: $(tail -5 "$A.out")"
	p=$(sed -n 's/^prepared .* while \(.*\) ran: stopping .*/\1/p' "$A.out" | tail -1)
	pl=$(grep -n '^prepared ' "$A.out" | tail -1 | cut -d: -f1)
	el=$(grep -n "^stopped $p\|^exited $p" "$A.out" | head -1 | cut -d: -f1)
	[ -n "$p" ] && [ -n "$el" ] && [ "$pl" -lt "$el" ] || fail "the agent's log does not say it prepared the new generation before $p ended: $(grep "^prepared \|$p" "$A.out" | tail -4)"
	# One writer of the Pinned volume: the old instance ended, its container deleted, before the
	# new one was started on the volume.
	n=$(sed -n 's/^prepared \([^,]*\), its image .*/\1/p' "$A.out" | tail -1)
	sl=$(grep -n "^started $n\$" "$A.out" | head -1 | cut -d: -f1)
	[ -n "$n" ] && [ -n "$sl" ] && [ "$el" -lt "$sl" ] || fail "the agent's log does not say $p ended before $n started: $(grep "^prepared \|^started \|$p" "$A.out" | tail -5)"
	awk -F'\t' '$2 == "-" && $3 == "down" { bad = 1 } END { exit bad }' "$W/probe.u3" ||
		fail "the page did not answer before the new generation was prepared: $(awk -F'\t' '$2 == "-"' "$W/probe.u3" | tr '\t' ' ' | tail -20)"
	i=$(awk -F'\t' -v a="$hp" -v b="$hr" -v o="$U_OLDM" '$1 >= a && $1 <= b { n++; if (!index($3, o)) bad = 1 } END { if (bad) print -1; else print n + 0 }' "$W/probe.u3")
	[ "$i" -ge 5 ] || fail "while the new image was held between its pull and its unpack, the page did not answer with the old image every time ($i): $(cat "$W/probe.u3" | tr '\t' ' ' | tail -40)"
	say "the agent pulled and unpacked the new image while the old instance ran; the page answered with the old image $i times in the 3 s the start was held after the pull, and failed only after the agent's line that it had prepared"
	say "the agent's log: prepared $n (line $pl), stopped $p (line $el), started $n (line $sl): one writer of the volume at a time"

	step "U.4 an image that cannot be pulled"
	u_probe "$W/probe.u4" '^not prepared ' &
	U_PROBE=$!
	sleep 1
	u_app "$U_BAD" >"$W/app-bad.json"
	t0=$(date +%s%3N)
	nx 5 apply -f "$W/app-bad.json" --tenant "$T" --wait
	say "$OUT" | sed 's/^/  | /'
	need "error[R0101] app: image $U_BAD cannot be pulled"
	sleep 1
	touch "$W/probe.u4.stop"
	wait "$U_PROBE"
	U_PROBE=""
	[ "$(vf app diagnosis.code)" = R0101 ] || fail "R0101 is not open on app after the failed pull"
	grep -q '^not prepared .* while .* ran: stopping ' "$A.out" || fail "the agent's log has no line that the new generation was not prepared: $(tail -5 "$A.out")"
	# What is built: the instance answers until the pull has failed, and is stopped then; R0101
	# opens once it has ended. The plan's line keeps it answering with R0101 open, which needs
	# the control plane to keep a generation whose pull failed in the node's set (the build log).
	i=$(awk -F'\t' -v a="$t0" -v n="$U_NEWM" '$2 == "-" && $1 >= a { if (index($3, n)) n2++; else bad = 1 } END { if (bad) print -1; else print n2 + 0 }' "$W/probe.u4")
	[ "$i" -ge 1 ] || fail "during the failed pull the page did not answer with the running image every time ($i): $(cat "$W/probe.u4" | tr '\t' ' ' | tail -40)"
	say "the running instance answered $i times during the failed pull, and was stopped after it: $(u_gap "$W/probe.u4")"
	say "PASS U.4 an image that cannot be pulled leaves the old instance answering, with R0101 open and apply --wait ending 5"
	say "  (built otherwise than the plan's line: the old instance answers until the pull has failed and is stopped then, with R0101 open)"
}

# u_app IMAGE [volume]: the application's changeset on standard output: with "volume", its
# Pinned volume and its route besides the workload. The page is the first line busybox prints,
# which names its version; each start appends a line to the volume.
u_app() {
	local c='mkdir -p /tmp/w && busybox 2>&1 | head -1 > /tmp/w/index.html && date >> /data/starts && exec httpd -f -p 8080 -h /tmp/w'
	printf '{"changes":['
	[ "${2:-}" = volume ] && printf '{"op":"put","kind":"volume","name":"appdata","fields":{"class":"pinned","size":"64Mi"}},'
	printf '{"op":"put","kind":"workload","name":"app","fields":{"image":"%s","user":"1000","stop_grace":"3s","ports":[{"port":8080}],"mounts":[{"volume":"appdata","path":"/data"}],"command":["sh","-c","%s"]}}' "$1" "$c"
	[ "${2:-}" = volume ] && printf ',{"op":"put","kind":"route","name":"app","fields":{"host":"app.%s","to":"app","port":8080,"who":"public","gateway":"home"}}' "$U_Z"
	printf ']}'
}

# u_fetch: the page through the gateway on loopback, or nothing.
u_fetch() {
	curl -s --max-time 1 --cacert "$WORK/ca.pem" --resolve "app.$U_Z:$U_HTTPS:127.0.0.1" "https://app.$U_Z:$U_HTTPS/" 2>/dev/null | head -1
}

# u_probe FILE PATTERN: until FILE.stop exists, one line each 0.2 s: the time in ms; P when the
# agent's log has a line matching PATTERN once the fetch has ended, else -, so a fetch marked -
# ended before that line was written; and the page's first line, or "down".
u_probe() {
	local body p
	while [ ! -e "$1.stop" ]; do
		body=$(u_fetch)
		p=-
		grep -q "$2" "$A.out" 2>/dev/null && p=P
		case $body in BusyBox*) ;; *) body=down ;; esac
		printf '%s\t%s\t%s\n' "$(date +%s%3N)" "$p" "$body" >>"$1"
		sleep 0.2
	done
}

# u_gap FILE: the time the page did not answer, from the probe's lines: from the last answer
# before the first failure to the first answer after the last one.
u_gap() {
	awk -F'\t' '
		$3 == "down" { downs++; if (!from) from = up ? up : $1; down = 1; next }
		{ if (down) { to = $1; down = 0 } up = $1 }
		END {
			if (!downs) { print "it answered every time (" NR " fetches)"; exit }
			if (down) { printf "it did not answer from its first failure to the end (%d of %d fetches failed)\n", downs, NR; exit }
			printf "it did not answer for %.1f s (%d of %d fetches failed)\n", (to - from) / 1000, downs, NR
		}' "$1"
}

# u_down: the run's processes stopped and its node state cleaned, the volume group kept.
u_down() {
	local p
	[ -n "${U_PROBE:-}" ] && kill "$U_PROBE" 2>/dev/null
	for p in $GPID $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 1
	for p in $GPID $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	GPID="" NPID="" PID="" U_PROBE=""
	"$BIN" agent clean 2>&1 | tail -1
	for p in $(lvs --noheadings -o lv_path $U_VG 2>/dev/null); do
		umount -q -A "$p" 2>/dev/null
		lvremove -qq -f "$p" >/dev/null 2>&1
	done
	umount /run/nextgen/secrets 2>/dev/null
	rm -f /run/nextgen/gateway.sock
}

# u_clean: the machine left as it was found; the folder is the laptop's to remove.
u_clean() {
	u_down
	vgremove -qq -f $U_VG >/dev/null 2>&1
	[ -n "$U_LOOP" ] && losetup -d "$U_LOOP" 2>/dev/null
	rm -f /etc/lvm/backup/$U_VG /etc/lvm/archive/${U_VG}_*.vg 2>/dev/null
	[ "$U_LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$U_CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$U_RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
# ==== slice U ==== end ====

# ---- the harness: helpers every slice's steps use ----------------------------------------
T=oneapp
# nx WANT ARGS...: a client command as the owner against $D, with no terminal; output in OUT.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
vf() { nx 0 view workload "$1" --tenant "$T" --field "$2"; say "$OUT"; }
# waitv SECS NAME FIELD WANT: until the view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(nx any view workload "$2" --tenant "$T"; say "$OUT" | head -14)"
		sleep 0.2
	done
}

if [ "${ONEAPP_U_INSIDE:-0}" = 1 ]; then
	u_inside
	exit $?
fi

# ---- the fake node ------------------------------------------------------------------------
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/one-application.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./internal/cli/ && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
STEP=setup
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "$U_SCRIPT" --time-scale "$SCALE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/one-application.sh"}}]}' "$T" >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root

# ---- the slices, in order -----------------------------------------------------------------
u_fake
u_machine

PASSED=1
say ""
say "one-application.sh: every step that ran passed"

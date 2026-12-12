#!/usr/bin/env bash
# The stage 4 demonstration: the real agent on one Linux machine (plans/stage4.md, "The
# demonstration" and "Where it runs"). It needs bash 3.2 and no jq or curl.
#
#   . ../local.env; scripts/stage4.sh       # on the laptop: build, then run inside STAGE4_VM
#   STEPS="0 1 2 3" scripts/stage4.sh       # only these steps (setup always runs)
#   STAGE4_REQUIRE=1 scripts/stage4.sh      # a missing machine is a failure, not a SKIP
#   STAGE4_SSH=HOST scripts/stage4.sh       # any Linux VM over ssh (scripts/stage4-vm.sh install)
#
# On the laptop it builds the Linux binary for the machine's architecture and runs the import
# checks, then runs itself inside the OrbStack machine named by STAGE4_VM, as root, with
# TMPDIR=/var/tmp. On a Linux machine with runsc, run as root, it runs in place. With no
# `orb`, no STAGE4_VM, or a missing or stopped machine, it prints `SKIP stage 4: <reason>` and
# exits 0 (1 with STAGE4_REQUIRE=1). It never creates, starts or stops a machine; that is
# scripts/stage4-vm.sh. With STAGE4_SSH set, it runs on that host instead, over ssh: it builds
# for the host's architecture, copies the script, the examples and the binary to
# /var/tmp/nextgen-stage4 there, and runs as root (directly or with `sudo -n`). It sources
# nothing: export STAGE4_VM or STAGE4_SSH yourself.
#
# What the script assumes, beyond stage 2's contract (scripts/stage2.sh's header). Slice 3 (B)
# and slices 4 and 6 (A) are held to this list; change it and the script together.
# [plan] = fixed by plans/stage4.md; [chosen] = the plan leaves it open, chosen here.
#   Commands and flags
#   - [plan] `NEXTGEN_TOKEN=T nextgen agent --server URL --node NAME --dir DIR --image-cache DIR`
#     (the token in the environment: the agent refuses it on its command line; plans/two-tenants.md, C1),
#     with `NEXTGEN_TEST_HOOKS=1` for `--die-after-ready WORKLOAD` and `--machine-id X`. URL is
#     the server's `--listen-tls` address as https://, with `--authority PIN` from `nextgen
#     authority` (plans/node-link.md, Build log: verification fixes).
#     It exits 3 after S0102 or S0110, and 4 when the machine ID differs.
#   - [plan] `nextgen agent clean` prints `removed N`.
#   - [plan] `token add --file F --node N`, `token remove --file F --node N`, `node remove N`.
#     The server sees a token file change without a restart. `node remove N` prints
#     "retired node object N (...)" among its lines (plans/typed-references.md, slice 4).
#   - [plan] `get node N --tenant root --field actor`: the node object enrolment puts.
#   - [plan] server flags `--time-scale 10 --progress-deadline 20s`.
#   - [chosen] the image cache is /var/tmp/nextgen-images (scripts/stage4-vm.sh's CACHE);
#     STAGE4_IMAGE_CACHE overrides it.
#   - [chosen] `explain workload NAME --tenant T` (the explain usage already has it).
#   Fields
#   - [plan] `node N --field key|run|classes|runtime|session|incarnation`. classes prints
#     `sandbox`; [chosen] runtime contains the release word of `runsc --version`'s first line
#     (`runsc version release-...`); key changes after removal and a new token.
#   - [plan] `view workload --field address|ipv4|oom_kills|memory_peak`. [chosen] address is
#     the bare IPv6 address, ipv4 the bare dotted address, oom_kills and memory_peak plain
#     integers (memory_peak in bytes).
#   - [stage 2] `view --field ready|instance.id|instance.generation|instance.node|
#     outcome.state|diagnosis.code`; the outcome line shows `session S` once converged.
#   On the machine
#   - [plan] runsc state is under `--root /run/nextgen/runsc`. [chosen] an execution's runsc
#     ID is `<instance.id>-<generation as %010d>`, the instance's identity as the view prints it.
#   - [plan] a supervisor's command line is `nextgen supervise DIR/exec/ID`.
#   - [plan] namespaces are `ng-...` in `ip netns`; cgroups under /sys/fs/cgroup/nextgen/.
#   - [chosen] the agent's DIR is $WORK/agent, so the server's directory and the clone in
#     step 3d sit beside it, not inside it.
#   The agent's log, DIR/log, one event a line, at the start of the line
#   - [plan] `welcomed S`, `refused CODE MESSAGE`, `started ID`, `stopped ID`,
#     `took back R running, X exited, D dropped, O orphans removed`, `stopped N instances`.
#   - [chosen] exit 4 prints a line containing `machine` on the agent's stderr.
#   Diagnosis lines, each the first line of its view [chosen where the plan has no text]
#   - R0101 `missing: image nextgen.invalid/missing:1 cannot be pulled`
#   - R0102 `crash exits on start: code 1 after N s, before it was ever ready`; the view also
#     shows the output lines `crash: to stdout` and `crash: to stderr`.
#   - R0105 `listener has run N s (ready_within 4 s); port 8080 does not accept
#     connections`, and `the instance listens on 9090`.
#   - R0106 `hog ran out of memory: killed at its limit of F MiB after N s`, F the floor;
#     the same for `childhog` in step 2.
#   - R0107 `web has run N s and is not ready; it calls api, which is not ready`.
#   - [chosen] R0110 `v4only has run N s (ready_within 4 s); port 8080 accepts connections on
#     IPv4 only`, with help containing `listen on [::]:8080`.
#   - R0109 `nocmd: the sandbox did not start`, then `the node said: running container: ...`.
#   - The view prints the last output lines the node reported, the first after `output`.
#   Decisions and plan
#   - [chosen] an end read from an exit by SIGKILL with no OOM: the decision's reason has
#     `exit 137 (killed)`; with a lost supervisor, `(status lost)` or `exit`.
#   - [plan] `plan` of a workload prints `memory M: about NMi of it is the sandbox's own`.
#   - [stage 1] a quantity out of range is refused `must be between MIN and MAX`; the script
#     reads the memory floor from that refusal.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage4
STEPS=${STEPS:-"0 1 2 3 4 5 6 end"}
SCALE=10
NODE=node-a
CACHE=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
RSROOT=/run/nextgen/runsc
MOD=github.com/oldsj/k8s-nextgen

say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP stage 4: $*"
	[ "${STAGE4_REQUIRE:-0}" = 1 ] && exit 1
	exit 0
}

# importcheck: stage 2's import rules, and the agent's: from internal it imports only
# nodeproto, timing, ident and rev (plans/stage4.md, "Processes"), restic (the wrapper the agent
# runs backups and restores through; it imports only the standard library), and authority/trust: the
# pin check nodeproto's TLS dial makes (plans/node-link.md, Build log: N2). trust holds no key
# and imports only the standard library; internal/authority, which holds and uses the
# authority's key, stays out of the agent, and this check fails if it comes in.
importcheck() {
	local bad
	bad=$(cd "$ROOT" && go list -f '{{.ImportPath}} {{join .Imports " "}}' ./cmd/... ./internal/... |
		awk '{p=$1; for (i = 2; i <= NF; i++) {
			if ($i ~ /internal\/store\/member$/ && p !~ /internal\/store$/ && p !~ /internal\/store\/member$/ && p !~ /cmd\/kvmember$/) print p " imports " $i;
			if ($i == "modernc.org/sqlite" && p !~ /internal\/store\/internal\/sqlite$/) print p " imports " $i }}')
	[ -z "$bad" ] || return 1
	bad=$(cd "$ROOT" && go list -deps ./internal/fakenode | grep -E '/internal/(store|admission|session|evidence|controllers|view)(/|$)')
	[ -z "$bad" ] || { say "the fake node imports the control plane: $bad"; return 1; }
	bad=$(cd "$ROOT" && GOOS=linux go list -deps ./internal/agent/... | grep "^$MOD/internal/" |
		grep -Ev "^$MOD/internal/(agent|nodeproto|timing|ident|rev|authority/trust|restic)(/|$)")
	[ -z "$bad" ] || { say "the agent imports $bad"; return 1; }
}

# Where to run: in place, or inside the machine.
# build ARCH: go vet, the Linux binary for ARCH in $BINL, and the import checks.
build() {
	BINL=$ROOT/bin/nextgen-linux-$1
	say "building $BINL"
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... &&
		GOOS=linux GOARCH=$1 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || {
		say "FAIL: go vet or go build" >&2
		exit 1
	}
	importcheck || {
		say "FAIL: import rule" >&2
		exit 1
	}
}
if [ "${STAGE4_INSIDE:-0}" != 1 ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1; }; then
	if [ -n "${STAGE4_SSH:-}" ]; then
		# Any Linux VM over ssh, as root or with passwordless sudo, set up by
		# `scripts/stage4-vm.sh install`. The script, the examples and the binary are copied to
		# $RD on the host, replacing an earlier copy; the host's name is never printed.
		H=$STAGE4_SSH
		RD=/var/tmp/nextgen-stage4
		case $(ssh -o BatchMode=yes -o ConnectTimeout=10 "$H" uname -m 2>/dev/null) in
		aarch64 | arm64) ARCH=arm64 ;;
		x86_64 | amd64) ARCH=amd64 ;;
		"") skip "the host named by STAGE4_SSH does not answer ssh" ;;
		*) skip "the host named by STAGE4_SSH is neither arm64 nor amd64" ;;
		esac
		build "$ARCH"
		{ tar -C "$ROOT" -cf - scripts/stage4.sh examples/stage4 |
			ssh -o BatchMode=yes "$H" "rm -rf $RD && mkdir -p $RD/bin && tar -C $RD -xf -" &&
			ssh -o BatchMode=yes "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL"; } || {
			say "FAIL: copying to the host named by STAGE4_SSH" >&2
			exit 1
		}
		say "import checks pass; running on the host named by STAGE4_SSH ($ARCH)"
		exec ssh -o BatchMode=yes "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S env STAGE4_INSIDE=1 \
NEXTGEN=$RD/bin/nextgen STEPS='$STEPS' TMPDIR=/var/tmp STAGE4_IMAGE_CACHE=$CACHE bash $RD/scripts/stage4.sh"
	fi
	command -v orb >/dev/null 2>&1 || skip "no orb, and this is not a Linux machine with runsc run as root"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *)
		say "FAIL: STAGE4_VM must start with nextgen-" >&2
		exit 1
		;;
	esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ -n "$st" ] || skip "no machine named $VM (scripts/stage4-vm.sh setup makes it)"
	[ "$st" = running ] || skip "the machine $VM is $st; this script does not start it"
	case $(orb -m "$VM" uname -m) in
	aarch64 | arm64) ARCH=arm64 ;;
	x86_64 | amd64) ARCH=amd64 ;;
	*) skip "the machine $VM is neither arm64 nor amd64" ;;
	esac
	build "$ARCH"
	say "import checks pass; running inside $VM"
	# OrbStack shows the laptop's /Users at the same path inside the machine.
	exec orb -m "$VM" -u root env STAGE4_INSIDE=1 NEXTGEN="$BINL" STEPS="$STEPS" TMPDIR=/var/tmp \
		STAGE4_IMAGE_CACHE="$CACHE" bash "$ROOT/scripts/stage4.sh"
fi

# From here on: Linux, as root, with runsc.
# A machine marked live (scripts/home-trial/install.sh --live) is never used: the script removes
# every instance with this stage's names.
[ -e /etc/nextgen/live ] && {
	say "FAIL: /etc/nextgen/live marks this machine live; stage 4 does not run here" >&2
	exit 1
}
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || {
	say "FAIL: stage 4 runs as root on Linux" >&2
	exit 1
}
command -v runsc >/dev/null 2>&1 || {
	say "FAIL: no runsc (scripts/stage4-vm.sh setup installs it)" >&2
	exit 1
}

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage4.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEP=""
PID=""
APID=""
PIDS=""
D=$WORK/main
A=$WORK/agent
TOK=$WORK/tokens
LISTEN=""
URL=""
PIN=""
PASSED=0

step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM

# Every server these steps start runs with the store's read check on (the test
# hook). A read begun by a goroutine that still holds a view is written here,
# one line for each pair of call sites, and the script fails at the end on it.
export NEXTGEN_READ_CHECK=$WORK/nested-reads
nested_reads() {
	[ -s "$NEXTGEN_READ_CHECK" ] || return 0
	say "FAIL: a nested read of the store, by call site (the view held, then the read begun):" >&2
	sed -E 's/^.*holds a view opened at (.*) opens another read at ([^;]*);.*$/    \1  then  \2/' "$NEXTGEN_READ_CHECK" | sort -u >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	local p
	for p in $APID $PIDS $PID; do
		kill -CONT "$p" 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

now_ms() { date +%s%3N; }
secs() { awk -v n="$1" 'BEGIN { printf "%.1f", n / 1000 }'; }
rs() { runsc --root "$RSROOT" "$@"; }
containers() { rs list 2>/dev/null | awk 'NR > 1 { print $1 }' | sort; }

if [ -z "${NEXTGEN:-}" ]; then
	command -v go >/dev/null 2>&1 || fail "no NEXTGEN and no go"
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go build"
	importcheck || fail "import rule"
fi
say "running on $(uname -s) $(uname -m), $(runsc --version 2>&1 | head -1), time scale $SCALE"

serve() {
	local i=0
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" --progress-deadline 20s $LISTEN >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
start() {
	# The agent dials only https:// with the pin, on loopback too (plans/node-link.md, Build
	# log: verification fixes, M1): the first start takes a TLS port, and every restart keeps
	# both ports.
	[ -n "$LISTEN" ] || LISTEN="--listen-tls 127.0.0.1:0"
	serve
	if [ -z "$URL" ]; then
		LISTEN="--listen $(cat "$D/nextgen.addr") --listen-tls $(cat "$D/nextgen.tls-addr")"
		URL="https://$(cat "$D/nextgen.tls-addr")"
		PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
	fi
}
alive() { kill -0 "$PID" 2>/dev/null; }
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
dead() {
	local i=0
	while alive; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "server still running after its crash point"
		sleep 0.1
	done
	wait "$PID" 2>/dev/null
	PID=""
}

OUT=""
CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
needre() { say "$OUT" | grep -Eq "$1" || fail "${2:-output} does not match /$1/: $OUT"; }
field() { nx 0 status --field "$1"; say "$OUT"; }
getf() { nx 0 get "$2" "$3" --tenant "$1" --field "$4"; say "$OUT"; }
vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
nodef() { nx 0 node "$1" --field "$2"; say "$OUT"; }
dec_count() {
	local from=$1
	shift
	nx 0 decisions --from "$from" --count "$@"
	say "$OUT"
}
no_failed() { [ "$(field failed_entries)" = 0 ] || fail "failed_entries is $(field failed_entries)"; }
uuid() { say "$1" | grep -o '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' | head -1; }
line() { say "$OUT" | grep "^$1" | head -1; }
# ex FILE [NAME]: an example with the memory floor filled in (and NAME, for the tenant).
# Before the floor is known (tenant.json, which has no FLOOR), only NAME is filled in.
ex() {
	local out=$WORK/${2:-x}-$1 e="s/NAME/${2:-NAME}/"
	[ -n "${FLOOR:-}" ] && e="$e; s/FLOOR/$FLOOR/; s/BELOW/$((FLOOR - 1048576))/"
	sed "$e" "$EX/$1" >"$out"
	say "$out"
}
tenant() { nx 0 apply -f "$(ex tenant.json "$1")" --tenant root; }
waitfor() {
	local secs=$1 pat=$2 i=0 n
	shift 2
	n=$(awk -v s="$secs" 'BEGIN { printf "%d", s * 10 }')
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -ge "$n" ] && fail "waited $secs s for /$pat/ from nextgen $*; last: $OUT"
		sleep 0.1
	done
}
retire() {
	local t=$1 n id
	shift
	for n in "$@"; do
		id=$(getf "$t" workload "$n" id)
		nx 0 delete workload "$n" --tenant "$t"
		waitfor 15 '^retired$' get --id "$id" --field state
	done
}
session_gt() {
	awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, ".");
		for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}
outcome_of() { nx 0 view workload "$2" --tenant "$1"; say "$OUT" | grep '^ *outcome' | head -1; }
# eid TENANT NAME: the runsc ID of a workload's current execution.
eid() { printf '%s-%010d' "$(vf "$1" "$2" instance.id)" "$(vf "$1" "$2" instance.generation)"; }
# supervisor ID: the pid of an execution's supervisor.
supervisor() { pgrep -f "supervise $A/exec/$1\$" | head -1; }
supervisors() { pgrep -f "supervise $A/exec/" | sort -n | tr '\n' ' '; }

# The agent. agent DIR [FLAGS...]: start one in the background; its pid is in $APID.
agent() {
	local dir=$1
	shift
	mkdir -p "$dir"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$dir" \
		--image-cache "$CACHE" "$@" >>"$dir.out" 2>&1 &
	APID=$!
}
logcount() { grep -c "^$2" "$1/log" 2>/dev/null || say 0; }
# waitlog SECS DIR N PATTERN: until DIR/log has N lines starting with PATTERN.
waitlog() {
	local i=0 n
	n=$(awk -v s="$1" 'BEGIN { printf "%d", s * 10 }')
	while [ "$(logcount "$2" "$4")" -lt "$3" ]; do
		i=$((i + 1))
		[ $i -ge "$n" ] && fail "waited $1 s for $3 log lines starting \"$4\" in $2/log: $(tail -5 "$2/log" 2>/dev/null)"
		sleep 0.1
	done
}
killagent() {
	kill -9 "$APID" 2>/dev/null
	wait "$APID" 2>/dev/null
	APID=""
}
# reagent [FLAGS...]: start the agent and wait for its next welcome.
reagent() {
	local n
	n=$(($(logcount "$A" welcomed) + 1))
	agent "$A" "$@"
	waitlog 10 "$A" "$n" welcomed
}

# Setup.
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_node" ] || fail "token add --node printed no token"
start
say "server at $URL"
# The memory floor: the minimum in plan's refusal of 1 MiB.
nx 0 apply -f "$(ex tenant.json floor)" --tenant root
sed 's/BELOW/1048576/' "$EX/tiny-below.json" >"$WORK/floor.json"
nx 2 plan -f "$WORK/floor.json" --tenant floor
FLOOR=$(say "$OUT" | sed -n 's/.*must be between \([0-9][0-9]*\) and .*/\1/p' | head -1)
[ -n "$FLOOR" ] || fail "plan printed no memory minimum: $OUT"
FLOOR_MIB=$((FLOOR / 1048576))
say "the memory floor is $FLOOR_MIB MiB"

if wants 0; then
	step "0. Setup"
	agent "$A"
	waitlog 5 "$A" 1 welcomed
	waitfor 5 '.' node "$NODE" --field session
	[ "$(nodef "$NODE" classes)" = sandbox ] || fail "classes is $(nodef "$NODE" classes), want sandbox"
	rel=$(runsc --version 2>&1 | head -1 | awk '{ print $3 }')
	case $(nodef "$NODE" runtime) in *"$rel"*) ;; *) fail "runtime is $(nodef "$NODE" runtime), want $rel" ;; esac
	say "$NODE welcomed in session $(nodef "$NODE" session), classes sandbox, runtime $(nodef "$NODE" runtime)"
	# Enrolment put node object $NODE in the root, holding the node actor's identity.
	nx 0 get node "$NODE" --tenant root --field actor
	[ -n "$OUT" ] || fail "node object $NODE has no actor"
	say "node object $NODE in root, actor $OUT"
	no_failed
else
	agent "$A"
	waitlog 5 "$A" 1 welcomed
fi

if wants 1; then
	step "1. Six diagnoses, and IPv4"
	tenant s1
	nx 0 apply -f "$(ex s1.json)" --tenant s1
	for c in 'missing|^ *error\[R0101\] missing: image nextgen\.invalid/missing:1 cannot be pulled' \
		'crash|^ *error\[R0102\] crash exits on start: code 1 after [0-9.]+ s, before it was ever ready' \
		'listener|^ *error\[R0105\] listener has run [0-9.]+ s \(ready_within 4 s\); port 8080 does not accept connections' \
		"hog|^ *error\\[R0106\\] hog ran out of memory: killed at its limit of $FLOOR_MIB MiB after [0-9.]+ s" \
		'api|^ *error\[R0102\] api exits on start: ' \
		'web|^ *error\[R0107\] web has run [0-9.]+ s and is not ready; it calls api, which is not ready' \
		'v4only|^ *error\[R0110\] v4only has run [0-9.]+ s \(ready_within 4 s\); port 8080 accepts connections on IPv4 only' \
		'nocmd|^ *error\[R0109\] nocmd: the sandbox did not start'; do
		waitfor 30 "${c#*|}" view workload "${c%%|*}" --tenant s1
		say "$OUT" | grep -E "${c#*|}" | head -1
	done
	# The view shows the current execution's output; a new generation has none until it runs.
	waitfor 15 'crash: to stdout' view workload crash --tenant s1
	need "crash: to stdout" "crash's output"
	need "crash: to stderr" "crash's output"
	nx 0 view workload listener --tenant s1
	need "the instance listens on 9090" "listener's view"
	nx 0 view workload v4only --tenant s1
	need "listen on [::]:8080" "v4only's help"
	nx 0 view workload nocmd --tenant s1
	need "the node said: running container: " "nocmd's start error"
	[ "$(vf s1 web instance.generation)" = 1 ] || fail "web is at generation $(vf s1 web instance.generation), want 1"
	from=$(field last)
	# The crash loop's generation before the fix depends on timing (generation 4 in one run of
	# three at scale 10), so what is checked is that the fix's generation is a later one.
	ga=$(vf s1 api instance.generation)
	nx 0 apply -f "$(ex s1-fix.json)" --tenant s1
	waitfor 30 '^ready$' view workload api --tenant s1 --field ready
	waitfor 30 '^ready$' view workload web --tenant s1 --field ready
	gb=$(vf s1 api instance.generation)
	[ "$gb" -gt "$ga" ] || fail "api is ready at generation $gb, not after $ga, its generation before the fix"
	[ "$(vf s1 web instance.generation)" = 1 ] || fail "web left generation 1"
	[ "$(dec_count "$from" --tenant s1 --workload web --kind placement)" = 0 ] || fail "web has a new placement"
	waitfor 15 'ended' decisions --from "$from" --tenant s1 --workload web --kind diagnosis
	ia=$(nx 0 decisions --from "$from" --tenant s1 --workload api --kind diagnosis && say "$OUT" | grep ended | head -1 | awk '{ print $1 }')
	iw=$(nx 0 decisions --from "$from" --tenant s1 --workload web --kind diagnosis && say "$OUT" | grep ended | head -1 | awk '{ print $1 }')
	[ -n "$ia" ] && [ -n "$iw" ] || fail "api's or web's diagnosis did not end"
	first=$(printf '%s api\n%s web\n' "$ia" "$iw" | sort -t. -k1,1n -k2,2n | awk '{ printf "%s%s", sep, $2; sep = " then " }')
	say "after the fix: api ready at generation $gb (it was at $ga), web ready at generation 1 with no new placement; diagnoses ended: $first ($ia, $iw)"
	no_failed
	retire s1 missing crash listener hog web api v4only nocmd
fi

if wants 2; then
	# In the Sandbox class a child that runs out of memory takes the whole instance: every guest
	# process lives in the one gvisor_sentry, so the kernel's OOM killer kills the sentry and
	# runsc run exits 137 with oom_kill 1. The node sees the instance run out of memory, so
	# childhog gives R0106 and a new generation, like hog. R0108 (a child killed while the main
	# process runs on) needs a class whose guest kernel reports it; the fake node checks it in
	# stage 2. See plans/stage4.md, "Build log: slice 4".
	step "2. A child killed for memory takes the sandbox"
	tenant s2
	from=$(field last)
	nx 0 apply -f "$(ex childhog.json)" --tenant s2
	waitfor 30 "^ *error\\[R0106\\] childhog ran out of memory: killed at its limit of $FLOOR_MIB MiB after [0-9.]+ s" view workload childhog --tenant s2
	say "$OUT" | grep -E 'error\[R0106\]' | head -1
	waitfor 30 '^([2-9]|[1-9][0-9]+)$' view workload childhog --tenant s2 --field instance.generation
	nx 0 decisions --from "$from" --tenant s2 --workload childhog
	say "$OUT" | grep -q R0108 && fail "childhog gave R0108, which this class cannot see: $OUT"
	say "childhog: R0106 at its limit of $FLOOR_MIB MiB and generation $(vf s2 childhog instance.generation); no R0108, since the sentry holds every guest process and the kernel kills it whole"
	no_failed
	retire s2 childhog
fi

if wants 3; then
	step "3. Adoption"
	tenant s3
	nx 0 apply -f "$(ex s3.json)" --tenant s3
	for w in probe w3a; do
		waitfor 30 '^converged$' view workload $w --tenant s3 --field outcome.state
	done
	c0=$(containers | tr '\n' ' ')
	p0=$(supervisors)
	inc0=$(nodef "$NODE" incarnation)
	n0=$(containers | wc -l | tr -d ' ')
	from=$(field last)
	nad=$(logcount "$A" "took back")
	killagent
	agent "$A"
	# Read every 200 ms through the restart, until 2 s after the adoption.
	t_end=""
	t0=$(now_ms)
	while :; do
		for w in probe w3a; do
			[ "$(vf s3 $w ready)" = "not ready" ] && fail "$w read not ready during the restart"
		done
		if [ -z "$t_end" ] && [ "$(logcount "$A" "took back")" -gt "$nad" ]; then t_end=$(($(now_ms) + 2000)); fi
		[ -z "$t_end" ] && [ $(($(now_ms) - t0)) -gt 15000 ] && fail "no took back line 15 s after the restart: $(tail -5 "$A/log")"
		[ -n "$t_end" ] && [ "$(now_ms)" -ge "$t_end" ] && break
		sleep 0.2
	done
	grep '^took back' "$A/log" | tail -1 | grep -q "^took back $n0 running" || fail "the log does not say took back $n0 running: $(grep 'took back' "$A/log" | tail -1)"
	[ "$(containers | tr '\n' ' ')" = "$c0" ] || fail "containers changed: $c0 -> $(containers | tr '\n' ' ')"
	[ "$(supervisors)" = "$p0" ] || fail "supervisors changed: $p0 -> $(supervisors)"
	[ "$(nodef "$NODE" incarnation)" = "$inc0" ] || fail "the incarnation changed"
	[ "$(dec_count "$from")" = 0 ] || fail "decisions written across the restart: $(dec_count "$from")"
	say "(a) restart: $(grep '^took back' "$A/log" | tail -1); containers, supervisors and incarnation the same, no decisions, never not ready"

	s0=$(nodef "$NODE" session)
	killagent
	reagent --die-after-ready w3b
	nx 0 apply -f "$(ex w3b.json)" --tenant s3
	wait "$APID"
	APID=""
	id1=$(eid s3 w3b)
	rs kill "$id1" KILL || fail "runsc kill $id1"
	from=$(field last)
	sleep 2
	[ "$(vf s3 w3b outcome.state)" = progressing ] || fail "w3b's outcome is $(vf s3 w3b outcome.state), want progressing"
	[ "$(vf s3 w3b ready)" = unknown ] || fail "w3b reads $(vf s3 w3b ready), want unknown"
	[ "$(dec_count "$from")" = 0 ] || fail "decisions written while the agent was away"
	reagent
	waitfor 20 'exit 137 \(killed\)' decisions --from "$from" --tenant s3 --workload w3b
	has R0106 && fail "w3b's end read as out of memory: $OUT"
	waitfor 20 '^converged$' view workload w3b --tenant s3 --field outcome.state
	[ "$(vf s3 w3b instance.generation)" = 2 ] || fail "w3b converged at generation $(vf s3 w3b instance.generation), want 2"
	nx 0 history --id "$(vf s3 w3b instance.id)"
	needre 'backoff_ms[=: ]*500([^0-9]|$)' "w3b's history"
	o=$(outcome_of s3 w3b)
	s1=$(say "$o" | sed -n 's/.*session \([0-9.]*\).*/\1/p')
	session_gt "$s1" "$s0" || fail "w3b converged in session $s1, not newer than $s0"
	say "(b) generation 1's end read as exit 137 (killed); generation 2 after 500 ms backoff, converged in session $s1 (was $s0)"

	id2=$(eid s3 w3b)
	sp=$(supervisor "$id2")
	[ -n "$sp" ] || fail "no supervisor for $id2"
	from=$(field last)
	kill -9 "$sp"
	rs kill "$id2" KILL || fail "runsc kill $id2"
	waitfor 20 'generation 2.*(lost_status|exit)|(lost_status|exit).*generation 2' decisions --from "$from" --tenant s3 --workload w3b
	waitfor 30 '^3$' view workload w3b --tenant s3 --field instance.generation
	waitfor 30 '^converged$' view workload w3b --tenant s3 --field outcome.state
	# The outcome still says converged from generation 2. ready reads a report about the
	# current generation only, so it waits for generation 3's container; 3d takes c0 after.
	waitfor 30 '^ready$' view workload w3b --tenant s3 --field ready
	id3=$(eid s3 w3b)
	containers | grep -qx "$id3" || fail "w3b reads ready but $id3 is not in runsc list"
	say "(c) a lost supervisor: generation 2's end recorded, generation 3 ready"

	c0=$(containers | tr '\n' ' ')
	s0=$(nodef "$NODE" session)
	from=$(field last)
	A2=$WORK/clone
	cp -a "$A" "$A2"
	rm -f "$A2/log"
	MAIN=$APID
	agent "$A2"
	CLONE=$APID
	APID=$MAIN
	PIDS="$PIDS $CLONE"
	sleep 10
	[ "$(logcount "$A2" 'refused S0108')" -ge 2 ] || fail "the clone was not refused S0108 twice: $(cat "$A2/log")"
	grep -q '^welcomed' "$A2/log" && fail "the clone was welcomed"
	[ "$(nodef "$NODE" session)" = "$s0" ] || fail "the session changed from $s0 to $(nodef "$NODE" session)"
	[ "$(dec_count "$from" --kind node_session)" = 0 ] || fail "node_session decisions written while the clone ran"
	[ "$(containers | tr '\n' ' ')" = "$c0" ] || fail "containers changed while the clone ran"
	kill -9 "$CLONE"
	wait "$CLONE" 2>/dev/null
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A2" \
		--image-cache "$CACHE" --machine-id other >"$A2.out4" 2>&1
	code=$?
	[ "$code" = 4 ] || fail "the clone with another machine ID exited $code, want 4: $(cat "$A2.out4")"
	grep -q machine "$A2.out4" || fail "exit 4 does not name the machine: $(cat "$A2.out4")"
	say "(d) the clone: refused S0108 $(logcount "$A2" 'refused S0108') times, no session change; with another machine ID it exited 4"
	no_failed
	retire s3 probe w3a w3b
fi

if wants 4; then
	step "4. Calls"
	tenant s4
	nx 0 apply -f "$(ex s4.json)" --tenant s4
	for w in srv good bad; do
		waitfor 30 '^ready$' view workload $w --tenant s4 --field ready
	done
	addr=$(vf s4 srv address)
	[ -n "$addr" ] || fail "srv has no address"
	rs exec "$(eid s4 good)" wget -q -T 2 -O /dev/null http://srv:8080/ || fail "good cannot reach srv"
	rs exec "$(eid s4 bad)" wget -q -T 2 -O /dev/null "http://[$addr]:8080/" && fail "bad reached srv at $addr"
	g=$(vf s4 bad instance.generation)
	nx 0 apply -f "$(ex bad-calls.json)" --tenant s4
	t0=$(now_ms)
	ebad=$(eid s4 bad)
	until rs exec "$ebad" wget -q -T 1 -O /dev/null "http://[$addr]:8080/"; do
		[ $(($(now_ms) - t0)) -gt 2000 ] && fail "bad could not reach srv 2 s after calls changed"
		sleep 0.2
	done
	took=$(($(now_ms) - t0))
	[ "$(vf s4 bad instance.generation)" = "$g" ] || fail "bad left generation $g"
	say "good reaches srv by name; bad does not by address, then does $(secs "$took") s after calls: [srv], at generation $g"
	no_failed
	retire s4 good bad srv
fi

if wants 5; then
	step "5. The memory floor"
	tenant s5
	nx 0 plan -f "$(ex tiny.json)" --tenant s5
	needre "about [0-9]+Mi of it is the sandbox's own" "plan of tiny"
	say "$OUT" | grep "the sandbox's own" | head -1
	nx 0 apply -f "$(ex tiny.json)" --tenant s5
	waitfor 30 '^converged$' view workload tiny --tenant s5 --field outcome.state
	t0=$(now_ms)
	while [ $(($(now_ms) - t0)) -lt 30000 ]; do
		[ "$(vf s5 tiny ready)" = ready ] || fail "tiny went $(vf s5 tiny ready) after $(secs $(($(now_ms) - t0))) s"
		sleep 2
	done
	[ "$(vf s5 tiny oom_kills)" = 0 ] || fail "tiny has $(vf s5 tiny oom_kills) memory kills"
	peak=$(vf s5 tiny memory_peak)
	[ -n "$peak" ] && [ "$peak" -lt "$FLOOR" ] || fail "tiny's memory peak $peak is not below the floor $FLOOR"
	nx 2 plan -f "$(ex tiny-below.json)" --tenant s5
	need "must be between $FLOOR and" "plan one MiB below the floor"
	say "tiny at $FLOOR_MIB MiB: ready for 30 s, no kills, peak $((peak / 1048576)) MiB; one MiB less is refused"
	no_failed
	# tiny stays for the end.
fi

if wants 6; then
	step "6. Stage 2's step 7, with the real node"
	tenant s7
	nx 0 approve -f "$(ex web7.json)" --tenant s7
	A1=$(uuid "$(line 'approval ')")
	[ -n "$A1" ] || fail "approve printed no approval: $OUT"
	nx 0 test crash reply-before
	R=$("$BIN" id)
	nx 4 apply --approval "$A1" --request-id "$R" --tenant s7
	dead
	start
	waitfor 30 '^1$' view workload web --tenant s7 --field instance.generation
	[ "$(vf s7 web instance.node)" = "$NODE" ] || fail "web/0 is not on $NODE"
	W1=$(getf s7 workload web id)
	kill9
	kill -STOP "$APID"
	start
	nx 0 apply --approval "$A1" --request-id "$R" --tenant s7
	need replayed "the retry"
	C1=$(uuid "$(line 'changeset ')")
	nx 0 delete workload web --tenant s7
	C2=$(uuid "$(line 'changeset ')")
	nx 0 apply -f "$(ex web7b.json)" --tenant s7
	C3=$(uuid "$(line 'changeset ')")
	W2=$(getf s7 workload web id)
	[ "$W1" != "$W2" ] || fail "the new web has the old identity"
	cont=$(field last)
	kill -CONT "$APID"
	waitfor 40 '^converged$' view workload web --tenant s7 --field outcome.state
	[ "$(vf s7 web instance.node)" = "$NODE" ] || fail "the new web is not on $NODE"
	# W1 retires once its execution has stopped: httpd as PID 1 ignores TERM, so that can take
	# the whole 10 s stop_grace, after W2 has converged.
	waitfor 20 '^retired$' get --id "$W1" --field state
	nx 0 explain --changeset "$C1"
	say "$OUT"
	needre "^ *workload web $W1: retired" "explain"
	need "the name is now $W2" "explain"
	needre '^ *applied: rev 1\.1' "explain"
	needre "^ *outcome: superseded by $C2" "explain"
	needre "^ *decision.*controller:instances.*generation 1.*$NODE" "explain"
	needre "^ *ran: generation 1 on $NODE: late report .*counted for nothing \(E0105" "explain"
	needre "^ *missing: reports from before this control plane started at [0-9:.]+ \(index [0-9.]+\) are not kept: generation 1 on $NODE\$" "explain"
	say "$OUT" | grep '^ *outcome:' | grep -q converged && fail "W1's outcome converged"
	nx 0 decisions --from "$cont" --target "$W1"
	say "$OUT" | grep -v 'controller:instances .*\[update instance [^ ]* stopped' |
		grep -v 'controller:retirement .*\[tombstone workload web retired\]' |
		grep -v 'controller:outcomes .*\[update outcome [^ ]* converged\]' | grep -q . &&
		fail "decisions for W1 after the reconnect: $OUT"
	kill -STOP "$APID"
	kill9
	start
	nx 0 explain --changeset "$C3"
	needre "^ *outcome: converged at .*: generation 1 on $NODE, session [0-9.]+, report [0-9]+" "explain after a restart"
	needre "^ *ran: generation 1 on $NODE: ready for [0-9]+ ms \\(session [0-9.]+, report [0-9]+\\), as the outcome's decision records it" "explain after a restart"
	say "$OUT" | grep -q 'no counted report' && fail "explain calls W2's converging report missing: $OUT"
	nw=$(($(logcount "$A" welcomed) + 1))
	kill -CONT "$APID"
	waitlog 20 "$A" "$nw" welcomed
	say "explain names W1 retired, superseded by $C2, the agent's late report counted for nothing; W2 converged on $NODE, told from its decision after a restart"
	no_failed
	retire s7 web
fi

if wants end; then
	step "End. Removal"
	nx any view workload tiny --tenant s5 --field outcome.state
	if [ "$CODE" != 0 ] || [ "$OUT" != converged ]; then
		tenant s5
		nx 0 apply -f "$(ex tiny.json)" --tenant s5
		waitfor 30 '^converged$' view workload tiny --tenant s5 --field outcome.state
	fi
	key0=$(nodef "$NODE" key)
	"$BIN" token remove --file "$TOK" --node "$NODE" || fail "token remove --node $NODE"
	nx 0 node remove "$NODE"
	has "retired node object $NODE" || fail "node remove did not retire node object $NODE: $OUT"
	wait "$APID"
	code=$?
	APID=""
	[ "$code" = 3 ] || fail "the agent exited $code, want 3"
	grep -q '^refused S0110' "$A/log" || fail "no refused S0110: $(tail -5 "$A/log")"
	grep -q 'stopped 1 instances' "$A/log" || fail "the agent did not stop 1 instance: $(tail -5 "$A/log")"
	[ -z "$(containers)" ] || fail "runsc list is not empty: $(containers | tr '\n' ' ')"
	ip netns list 2>/dev/null | grep -q '^ng-' && fail "ng- namespaces remain: $(ip netns list | grep '^ng-')"
	[ -z "$(find /sys/fs/cgroup/nextgen -mindepth 1 -type d 2>/dev/null)" ] ||
		fail "cgroups remain under /sys/fs/cgroup/nextgen: $(find /sys/fs/cgroup/nextgen -mindepth 1 -type d)"
	# The removal shows on the instance, which waits for a node, and on readiness, which goes
	# unknown once the last report is stale. tiny's outcome stays converged: an outcome is
	# decided once for its changeset and never changes. Each is waited for, not read once.
	waitfor 10 '^waiting$' view workload tiny --tenant s5 --field instance.state
	[ -z "$(vf s5 tiny instance.node)" ] || fail "tiny is still on $(vf s5 tiny instance.node)"
	waitfor 10 '^unknown$' view workload tiny --tenant s5 --field ready
	[ "$(vf s5 tiny outcome.state)" = converged ] || fail "tiny's outcome is $(vf s5 tiny outcome.state), want converged: a decided outcome does not change"
	say "removed: the agent logged refused S0110 and stopped 1 instances, exited 3; nothing left on the machine; tiny waits with no node, reads unknown, and its outcome stays converged"
	TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
	[ -n "$TOKEN_node" ] || fail "token add --node printed no token"
	nw=$(($(logcount "$A" welcomed) + 1))
	agent "$A"
	waitlog 2 "$A" "$nw" welcomed
	[ "$(nodef "$NODE" key)" != "$key0" ] || fail "the node's key did not change"
	waitfor 30 '^converged$' view workload tiny --tenant s5 --field outcome.state
	[ "$(vf s5 tiny instance.node)" = "$NODE" ] || fail "tiny is not on $NODE"
	say "a new token: welcomed with a new key, and tiny converged on $NODE"
	no_failed
	retire s5 tiny
fi

nx 0 audit # the audit scan before the server ends (plans/controllers.md, slice 2): a decision it makes is a missed trigger
nested_reads
PASSED=1
say ""
say "PASS"

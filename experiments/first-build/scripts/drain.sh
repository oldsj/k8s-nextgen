#!/usr/bin/env bash
# A clean stop at machine shutdown (plans/home-cluster.md, 2.1): `nextgen agent drain`, run by
# nextgen-drain.service once the agent has stopped and before the volumes, LVM and the network
# go down.
#
#   scripts/drain.sh                                         # the laptop's checks only
#   DRAIN_SSH=<ssh alias> DRAIN_DEV=<empty disk> scripts/drain.sh   # and a machine, rebooted once
#
# On the laptop, with no machine, it shows what holds without one:
#   L1  the drain's order on each execution against a fake runsc: TERM; KILL only once that
#       execution's own stop grace has passed; every execution at once; nothing sent to one
#       that is not running; and beside a live agent's lock, a refusal that sends nothing.
#   L2  the unit: ordered Before= the agent and After= blk-availability, local-fs.target,
#       lvm2-monitor and network.target, tied to nothing by Requires=, Wants=, BindsTo= or
#       PartOf=, draining at ExecStop, with a stop timeout above the seed's largest stop grace.
#   L3  install.sh installs, enables and starts the unit, never restarts it, and on remove
#       stops it after the agent.
#
# With DRAIN_SSH, a Linux machine reached by ssh with passwordless sudo, with runsc, systemd and
# no installation, that may be rebooted, and DRAIN_DEV, an empty disk on it for the volume
# group (a loop device would not come back by itself after the reboot). The binary, this
# script, the home trial's install files and examples/postgres go to /var/tmp/drain-src there,
# and the script runs itself as root in three phases: before the reboot, after it, and the
# clean-up, which runs pass or fail. It installs with scripts/home-trial/install.sh: a control
# plane and a node on the one machine, Postgres on a Pinned volume with 1000 rows, and a stub
# that ignores TERM, with a stop grace of 5 s.
#   2.1.2  an agent restart and an install of the binary again stop no instance: each
#          execution's identity and its sandbox's process are the same after as before, and
#          the drain unit was not restarted.
#   2.1.4  drain run beside the live agent refuses and stops nothing.
#   D1     with the agent stopped, `systemctl stop nextgen-drain` stops Postgres (its log: "database
#          system is shut down") and kills the stub at its grace; and the next start of Postgres
#          replays nothing ("database system was shut down at").
#   2.1.1  a real reboot: the journal of the boot before shows the drain stopped after the
#          agent and before the volumes were unmounted, blk-availability, lvm2-monitor and
#          network.target; Postgres's log before the reboot ends with its shutdown line, the
#          next start's says "was shut down at", not "was not properly shut down", and the
#          rows are there.
#   2.1.3  at that reboot the stub was killed at its grace, and the drain held the shutdown
#          no longer than that grace and the drain's 3 s after KILL.
# Postgres's image is taken from mirror.gcr.io, a mirror of Docker Hub's library images, since
# Docker Hub refuses anonymous pulls at times.
# Clean-up: install.sh remove --purge, the logical volumes, the volume group, the physical
# volume's label and every signature this run wrote on DRAIN_DEV (wipefs -a, on it only, and
# only when this run made the volume group there), and /var/tmp/drain-src.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
say() { printf '%s\n' "$*"; }
SRC=/var/tmp/drain-src
VG=ngdrain
PG_IMAGE=mirror.gcr.io/library/postgres:17.12-alpine3.25
STUB_GRACE=5

if [ "${DRAIN_INSIDE:-0}" != 1 ]; then
	fail() {
		say "FAIL $1: $2"
		exit 1
	}
	UNIT=scripts/home-trial/nextgen-drain.service
	INSTALL=scripts/home-trial/install.sh

	# L1: the unit-level test of the drain's order.
	out=$(nice -n 19 go test -p 2 -count=1 ./internal/agent/drain 2>&1) || fail L1 "go test ./internal/agent/drain:
$out"
	say "PASS L1 the drain sends TERM, then KILL at each execution's own grace, to all at once, to none that is not running, and nothing beside a live agent"

	# L2: the unit's order and timeout.
	key() { sed -n "s/^$1=//p" "$UNIT"; }
	[ "$(key Before)" = nextgen-agent.service ] || fail L2 "Before= is '$(key Before)', not nextgen-agent.service: at shutdown it must stop after the agent"
	for u in blk-availability.service local-fs.target lvm2-monitor.service network.target; do
		case " $(key After) " in *" $u "*) ;; *) fail L2 "After= lacks $u: at shutdown it must stop before $u" ;; esac
	done
	for k in Requires Wants BindsTo PartOf Requisite; do
		[ -z "$(key "$k")" ] || fail L2 "$k= ties the drain to $(key "$k"): restarting the agent must drain nothing"
	done
	[ "$(key Type)" = oneshot ] && [ "$(key RemainAfterExit)" = yes ] || fail L2 "not a oneshot that remains active after start"
	case $(key ExecStop) in "/usr/local/bin/nextgen agent drain "*) ;; *) fail L2 "ExecStop= is '$(key ExecStop)'" ;; esac
	maxms=$(sed -n 's/.*"name":"stop_grace".*"max":\([0-9]*\).*/\1/p' internal/kinds/seed.go)
	[ -n "$maxms" ] || fail L2 "the seed's largest stop_grace was not found"
	t=$(key TimeoutStopSec)
	case $t in '' | *[!0-9]*) fail L2 "TimeoutStopSec= is '$t', not a number of seconds" ;; esac
	# Above the largest grace with the drain's 3 s after KILL.
	[ $((t * 1000)) -gt $((maxms + 3000)) ] || fail L2 "TimeoutStopSec=$t is not above the largest stop grace (${maxms} ms) and 3 s"
	AGENT=scripts/home-trial/nextgen-agent.service
	grep -qx 'Wants=nextgen-drain.service' "$AGENT" || fail L2 "the agent's unit has no Wants=nextgen-drain.service: nothing arms the drain again after a drain by hand"
	grep -E '^(Requires|BindsTo|PartOf|Requisite)=.*nextgen-drain' "$AGENT" >/dev/null && fail L2 "the agent's unit ties itself to the drain beyond Wants=: its restart or stop would reach the drain"
	say "PASS L2 the unit stops after the agent and before blk-availability, local-fs.target, lvm2-monitor and network.target, is tied to nothing, and waits ${t} s, above the largest grace of $((maxms / 1000)) s; the agent's unit wants it, a start only"

	# L3: install.sh's lines for the unit.
	units=$(sed -n 's/^UNITS="\(.*\)"$/\1/p' "$INSTALL")
	case " $units " in *" nextgen-drain.service "*) fail L3 "UNITS, which install restarts, names nextgen-drain.service" ;; esac
	grep -n 'systemctl restart' "$INSTALL" | grep -E 'DRAIN|nextgen-drain' >/dev/null && fail L3 "install.sh restarts the drain: every upgrade would drain every instance"
	grep -q 'for u in \$UNITS \$DRAIN; do install -m 644' "$INSTALL" || fail L3 "install.sh does not install the unit file"
	grep -q 'systemctl enable \$UNITS \$DRAIN' "$INSTALL" || fail L3 "install.sh does not enable the unit"
	grep -q 'systemctl start \$DRAIN' "$INSTALL" || fail L3 "install.sh does not start the unit"
	grep -q 'for u in nextgen-backup.timer nextgen-backup.service \$UNITS \$DRAIN; do' "$INSTALL" || fail L3 "remove does not stop the drain after the agent"
	say "PASS L3 install.sh installs, enables and starts the drain, never restarts it, and stops it on remove after the agent"

	if [ -z "${DRAIN_SSH:-}" ]; then
		say "SKIP 2.1.1 to 2.1.4: DRAIN_SSH is not set (a Linux machine that may be rebooted)"
		say "PASS"
		exit 0
	fi
	[ -n "${DRAIN_DEV:-}" ] || fail setup "DRAIN_DEV must name an empty disk on the machine, for the volume group"
	H=$DRAIN_SSH
	case $(ssh "$H" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-drain-linux-$ARCH
	GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen || fail setup "go build"
	ssh "$H" "test ! -e $SRC" || fail setup "$SRC is on the machine already: another run, or one that did not clean up"
	COPYFILE_DISABLE=1 tar --no-xattrs -czf - scripts/drain.sh scripts/home-trial examples/postgres -C bin "$(basename "$BINL")" |
		ssh "$H" "sudo mkdir -p $SRC/bin && sudo tar -xzf - -C $SRC && sudo mv $SRC/nextgen-drain-linux-* $SRC/bin/nextgen" || fail setup "copy to the machine"
	rm -f "$BINL"
	phase() { ssh "$H" sudo env DRAIN_INSIDE=1 DRAIN_PHASE="$1" DRAIN_DEV="$DRAIN_DEV" TMPDIR=/var/tmp bash "$SRC/scripts/drain.sh"; }
	trap 'say ""; say "== clean-up"; phase clean' EXIT
	phase before || exit 1
	say ""
	say "== the reboot"
	ssh "$H" sudo systemctl reboot >/dev/null 2>&1
	t0=$(date +%s)
	up=0
	for _ in $(seq 60); do
		sleep 5
		ssh -o ConnectTimeout=5 -o BatchMode=yes "$H" "cmp -s /proc/sys/kernel/random/boot_id $SRC/state/boot_id || echo new" 2>/dev/null | grep -q new && { up=1; break; }
	done
	[ "$up" = 1 ] || fail reboot "the machine did not come back with a new boot in 300 s"
	say "  back with a new boot ID $(($(date +%s) - t0)) s after the reboot was asked for"
	phase after || exit 1
	say ""
	say "PASS"
	exit 0
fi

# ---- on the machine, as root ----
ST=$SRC/state
INSTALL=$SRC/scripts/home-trial/install.sh
BIN=$SRC/bin/nextgen
A=/var/lib/nextgen/agent
T=home
NODE=node-1
OUT="" STEP=""
mkdir -p "$ST"
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	exit 1
}
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1); }
vf() { nx view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
ready() { # ready NAME SECS
	local i=0
	until [ "$(vf "$1" ready)" = ready ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && { nx view workload "$1" --tenant $T; fail "$1 not ready in $2 s: $(say "$OUT" | tail -6)"; }
		sleep 1
	done
}
# newgen NAME OLD_EID SECS: until NAME runs an execution other than OLD_EID, ready.
newgen() {
	local i=0
	until [ "$(eid "$1")" != "$2" ] && [ "$(vf "$1" ready)" = ready ]; do
		i=$((i + 1))
		[ $i -ge "$3" ] && fail "$1 has no new ready execution in $3 s (it was $2): $(nx view workload "$1" --tenant $T; say "$OUT" | tail -6)"
		sleep 1
	done
}
sql() { runsc --root /run/nextgen/runsc exec "$(eid pg)" psql -U postgres -d app -Atc "$1" 2>&1; }
spid() { runsc --root /run/nextgen/runsc state "$1" 2>/dev/null | python3 -I -c 'import json, sys; print(json.load(sys.stdin).get("pid", ""))'; }
# took N SECS: until the agent's log has more than N "took back" lines.
took() {
	local i=0
	until [ "$(grep -c 'took back' "$A/log" 2>/dev/null)" -gt "$1" ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && fail "the agent did not take its executions back in $2 s: $(tail -3 "$A/log")"
		sleep 1
	done
}
# same: each execution's identity and its sandbox's process are what was saved.
same() {
	local w e p
	for w in pg stub; do
		e=$(eid $w) p=$(spid "$e")
		[ "$e" = "$(cat "$ST/$w.eid")" ] || fail "$1: $w runs $e, not $(cat "$ST/$w.eid")"
		[ -n "$p" ] && [ "$p" = "$(cat "$ST/$w.pid")" ] || fail "$1: $w's sandbox process is ${p:-gone}, not $(cat "$ST/$w.pid")"
	done
	say "  $1: pg $(cat "$ST/pg.eid") (sandbox process $(cat "$ST/pg.pid")) and stub $(cat "$ST/stub.eid") (process $(cat "$ST/stub.pid")), the same"
}
# pglines FILE: Postgres's own lines in an execution's log.
pglines() { grep -E 'LOG: |FATAL: |PANIC: ' "$1" 2>/dev/null; }

case ${DRAIN_PHASE:-} in
before)
	step "setup"
	[ -e /etc/nextgen/live ] && fail "/etc/nextgen/live marks this machine live"
	command -v runsc >/dev/null && command -v systemctl >/dev/null || fail "needs runsc and systemd"
	for f in /etc/systemd/system/nextgen-server.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
		[ -e "$f" ] && fail "$f exists: this machine has an installation"
	done
	DEV=${DRAIN_DEV:-}
	[ -b "$DEV" ] || fail "DRAIN_DEV ($DEV) is not a block device"
	[ -z "$(blkid -p "$DEV" 2>/dev/null)" ] && [ -z "$(lsblk -nro NAME "$DEV" | tail -n +2)" ] || fail "$DEV is not empty: $(blkid -p "$DEV")"
	vgs $VG >/dev/null 2>&1 && fail "a volume group $VG exists"
	date '+%Y-%m-%d %H:%M:%S' >"$ST/since"
	pvcreate -qq "$DEV" && vgcreate -qq $VG "$DEV" || fail "making the volume group on $DEV"
	echo "$DEV" >"$ST/dev"
	say "volume group $VG on $DRAIN_DEV; $(runsc --version 2>&1 | head -1); $(systemctl --version | head -1)"
	bash "$INSTALL" install --bin "$BIN" --node $NODE --volume-group $VG >"$ST/install.out" 2>&1 || fail "install.sh install: $(tail -5 "$ST/install.out")"
	[ "$(systemctl is-active nextgen-drain)" = active ] && [ "$(systemctl is-enabled nextgen-drain)" = enabled ] || fail "nextgen-drain is $(systemctl is-active nextgen-drain), $(systemctl is-enabled nextgen-drain)"
	say "  installed: $(tail -1 "$ST/install.out"); nextgen-drain active and enabled"
	say "  the units' order: nextgen-drain $(systemctl show -p Before --value nextgen-drain | tr ' ' '\n' | grep -c nextgen-agent) Before= the agent; After= $(systemctl show -p After --value nextgen-drain | tr ' ' '\n' | grep -E 'blk-availability|local-fs.target|lvm2-monitor|^network.target' | sort | tr '\n' ' ')"
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/drain.sh"}}]}' $T >"$ST/tenant.json"
	nx apply -f "$ST/tenant.json" --tenant root || fail "tenant: $OUT"
	nx secret generate pg password --tenant $T || fail "secret generate: $OUT"
	# Postgres and its data volume from examples/postgres, the image from the mirror, and the
	# stub: a shell that ignores TERM, with a stop grace of STUB_GRACE.
	python3 -I - "$SRC/examples/postgres/postgres.json" "$PG_IMAGE" "$STUB_GRACE" >"$ST/decl.json" <<'PY' || fail "the declarations"
import json, sys
d = json.load(open(sys.argv[1]))
keep = [c for c in d["changes"] if c["name"] in ("pg-data", "pg")]
for c in keep:
    if c["kind"] == "workload":
        c["fields"]["image"] = sys.argv[2]
keep.append({"op": "put", "kind": "workload", "name": "stub", "fields": {"image": sys.argv[2], "user": "70:70",
    "command": ["sh", "-c", "trap '' TERM; echo 'stub: ignoring TERM'; while :; do sleep 1; done"],
    "memory": "64Mi", "stop_grace": sys.argv[3] + "s"}})
print(json.dumps({"changes": keep}))
PY
	nx apply -f "$ST/decl.json" --tenant $T || fail "apply: $OUT"
	ready pg 400
	ready stub 120
	sql "create table rows (n int primary key); insert into rows select generate_series(1, 1000)" >/dev/null
	[ "$(sql 'select count(*) from rows')" = 1000 ] || fail "rows: $(sql 'select count(*) from rows')"
	say "  pg and stub ready; 1000 rows in pg"
	for w in pg stub; do
		eid $w >"$ST/$w.eid"
		spid "$(cat "$ST/$w.eid")" >"$ST/$w.pid"
	done
	say "PASS setup: the install with nextgen-drain active, Postgres on a Pinned volume with 1000 rows, and the stub"

	step "2.1.2 an agent restart and an install of the binary again"
	act0=$(systemctl show -p ActiveEnterTimestampMonotonic --value nextgen-drain)
	n=$(grep -c 'took back' "$A/log")
	systemctl restart nextgen-agent
	took "$n" 60
	say "  the agent: $(grep 'took back' "$A/log" | tail -1)"
	ready pg 30
	same "after an agent restart"
	cp "$BIN" "$ST/nextgen-again"
	n=$(grep -c 'took back' "$A/log")
	bash "$INSTALL" install --bin "$ST/nextgen-again" --node $NODE --volume-group $VG >"$ST/install2.out" 2>&1 || fail "install.sh install again: $(tail -5 "$ST/install2.out")"
	took "$n" 60
	ready pg 30
	same "after install.sh install again"
	act1=$(systemctl show -p ActiveEnterTimestampMonotonic --value nextgen-drain)
	[ "$act0" = "$act1" ] || fail "nextgen-drain was started again: active since $act0, now $act1"
	# This run's lines only: the journal keeps earlier boots.
	journalctl -u nextgen-drain --since "$(cat "$ST/since")" --no-pager -o cat | grep -q 'nextgen agent drain:' && fail "the drain ran: $(journalctl -u nextgen-drain --since "$(cat "$ST/since")" --no-pager -o cat | tail -3)"
	say "  nextgen-drain active since the same moment ($act1 us after boot), and it has drained nothing"
	say "PASS 2.1.2 an agent restart and an install of a new binary stop no instance: each execution's identity is the same after as before"

	step "2.1.4 drain beside the live agent"
	out=$("$BIN" agent drain 2>&1)
	rc=$?
	say "  $out"
	[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'refusing: another process holds the lock' || fail "drain beside the agent: exit $rc: $out"
	sleep 2
	same "after drain beside the agent"
	ready pg 10
	say "PASS 2.1.4 drain run beside a live agent refuses and stops nothing"

	step "D1 the agent stopped, then the drain unit stopped by hand"
	PG=$(cat "$ST/pg.eid") STUB=$(cat "$ST/stub.eid")
	systemctl stop nextgen-agent
	since=$(date '+%Y-%m-%d %H:%M:%S')
	t0=$(date +%s.%N)
	systemctl stop nextgen-drain
	t1=$(date +%s.%N)
	sleep 1 # the drain's last lines reach the journal
	took_s=$(python3 -I -c "print(round($t1 - $t0, 1))")
	journalctl -u nextgen-drain --since "$since" --no-pager -o cat | grep 'nextgen agent drain\|: stopped in\|: killed\|not running' | sed 's/^/  journal: /'
	j=$(journalctl -u nextgen-drain --since "$since" --no-pager -o cat)
	printf '%s' "$j" | grep -q "^$PG (workload pg): stopped in" || fail "the journal has no clean stop of pg"
	printf '%s' "$j" | grep -q "^$STUB (workload stub): killed after its grace of ${STUB_GRACE}s" || fail "the journal has no kill of stub at its grace"
	last=$(pglines "$A/exec/$PG/log" | tail -1)
	say "  pg's log ends: $last"
	printf '%s' "$last" | grep -q 'database system is shut down' || fail "pg's log does not end with its shutdown line"
	python3 -I -c "import sys; sys.exit(0 if $took_s < $STUB_GRACE + 3 + 2 else 1)" || fail "systemctl stop nextgen-drain took $took_s s"
	say "  systemctl stop nextgen-drain took $took_s s; the stub's grace is ${STUB_GRACE} s"
	say "  after the drain by hand: nextgen-drain is $(systemctl is-active nextgen-drain); starting the agent only"
	systemctl start nextgen-agent
	[ "$(systemctl is-active nextgen-drain)" = active ] || fail "after starting the agent, nextgen-drain is $(systemctl is-active nextgen-drain): nothing armed it again"
	say "  nextgen-drain is active again: the agent's start started it"
	newgen pg "$PG" 180
	ready stub 120
	NPG=$(eid pg)
	first=$(pglines "$A/exec/$NPG/log" | grep -E 'database system was' | head -1)
	say "  pg's next start, $NPG: $first"
	printf '%s' "$first" | grep -q 'database system was shut down at' || fail "pg's next start: $first"
	[ "$(sql 'select count(*) from rows')" = 1000 ] || fail "rows after the drain: $(sql 'select count(*) from rows')"
	say "PASS D1 with the agent stopped, systemctl stop nextgen-drain stops Postgres (database system is shut down) and kills the stub at its grace, in $took_s s; Postgres's next start replays nothing, and the 1000 rows are there"
	say "PASS D1b after stop the agent, stop the drain, start the agent, nextgen-drain is active again"

	step "F1 a stop of nextgen-drain by hand beside the live agent, then an agent restart"
	eid pg >"$ST/pg.eid"
	eid stub >"$ST/stub.eid"
	for w in pg stub; do spid "$(cat "$ST/$w.eid")" >"$ST/$w.pid"; done
	# Armed whatever D1 left (a no-op when D1b passed), so this step tests the stop and the restart only.
	systemctl start nextgen-drain
	since=$(date '+%Y-%m-%d %H:%M:%S')
	systemctl stop nextgen-drain
	sleep 1
	journalctl -u nextgen-drain --since "$since" --no-pager -o cat | grep -q 'refusing: another process holds the lock' || fail "the drain did not refuse beside the agent"
	st=$(systemctl show -p ActiveState --value nextgen-drain) res=$(systemctl show -p Result --value nextgen-drain)
	st0="$st ($res)"
	say "  the drain refused; systemd holds nextgen-drain $st0"
	[ "$st" = active ] && fail "nextgen-drain is still active after a stop: this step tests nothing"
	same "after a refused stop of nextgen-drain"
	n=$(grep -c 'took back' "$A/log")
	systemctl restart nextgen-agent
	took "$n" 60
	ready pg 30
	same "after the agent restart that follows a refused stop"
	st=$(systemctl show -p ActiveState --value nextgen-drain)
	[ "$st" = active ] || fail "after the agent restart, nextgen-drain is $st: the next shutdown would not drain"
	journalctl -u nextgen-drain --since "$since" --no-pager -o cat | grep -E ': stopped in|: killed' && fail "the drain stopped an instance in this step"
	say "  after the agent restart nextgen-drain is active again, and every execution is the same"
	say "PASS F1 a stop of nextgen-drain by hand beside the live agent is refused and leaves the unit $st0; the agent's restart starts it again and stops no instance"

	step "before the reboot"
	eid pg >"$ST/pg.eid"
	eid stub >"$ST/stub.eid"
	cat /proc/sys/kernel/random/boot_id >"$ST/boot_id"
	sync
	say "  pg runs $(cat "$ST/pg.eid"), stub $(cat "$ST/stub.eid"); rebooting"
	;;

after)
	step "2.1.1 after a real reboot"
	cmp -s /proc/sys/kernel/random/boot_id "$ST/boot_id" && fail "the boot ID is the same: no reboot"
	PG=$(cat "$ST/pg.eid") STUB=$(cat "$ST/stub.eid")
	# The order of stops at the shutdown, from the journal of the boot before.
	journalctl -b -1 -o short-monotonic --no-pager >"$ST/journal-1"
	# The last of each: the agent and the drain were also stopped earlier in that boot (2.1.2, D1).
	# A mount systemd learned of from the kernel is logged "Unmounted" only.
	at() { grep -E -- "$1" "$ST/journal-1" | tail -1 | sed -n 's/^\[ *\([0-9.]*\)\].*/\1/p'; }
	ag=$(at 'Stopped nextgen-agent.service') ds=$(at 'Stopping nextgen-drain.service') dd=$(at 'Stopped nextgen-drain.service')
	um=$(at 'Unmount(ing|ed) var-lib-nextgen') blk=$(at 'Stopping blk-availability.service') lvm=$(at 'Stopping lvm2-monitor.service') net=$(at 'Stopped target network.target')
	say "  the journal of the boot before, seconds after that boot:"
	for p in "agent stopped:$ag" "drain stopping:$ds" "drain stopped:$dd" "first volume unmounting:$um" "blk-availability stopping:$blk" "lvm2-monitor stopping:$lvm" "network.target stopped:$net"; do say "    ${p%%:*}: ${p#*:}"; done
	# The shutdown's lines, from the agent's last stop on.
	awk -v t="$ag" '{ s = $0; sub(/^\[ */, "", s); sub(/\].*/, "", s) } s + 0 >= t + 0' "$ST/journal-1" |
		grep -E 'Stopped nextgen-agent|nextgen-drain|nextgen agent drain|: stopped in|: killed after|Unmount(ing|ed) var-lib-nextgen|blk-availability|lvm2-monitor|target network.target' | sed 's/^/    | /' | head -20
	for v in ag ds dd um blk lvm net; do [ -n "${!v}" ] || fail "the journal of the boot before has no line for $v"; done
	lt() { python3 -I -c "import sys; sys.exit(0 if $1 < $2 else 1)"; }
	lt "$ag" "$ds" || fail "the drain started stopping ($ds) before the agent had stopped ($ag)"
	for v in um blk lvm net; do lt "$dd" "${!v}" || fail "the drain stopped ($dd) after $v (${!v})"; done
	say "  the order: the agent stopped, then the drain ran, then the volumes were unmounted, blk-availability and lvm2-monitor stopped and network.target went"
	j=$(sed -n '/nextgen-drain\|nextgen\[/p' "$ST/journal-1")
	printf '%s' "$j" | grep -q "$PG (workload pg): stopped in" || fail "the journal has no clean stop of pg at the shutdown"
	# The agent at this boot, and Postgres's next start.
	i=0
	until grep -q 'new boot: dropped' "$A/log" 2>/dev/null; do i=$((i + 1)); [ $i -ge 120 ] && fail "no new boot line from the agent: $(tail -3 "$A/log")"; sleep 1; done
	say "  the agent: $(grep 'new boot: dropped' "$A/log" | tail -1)"
	newgen pg "$PG" 300
	last=$(pglines "$A/exec/$PG/log" | tail -1)
	say "  pg's log before the reboot ($PG) ends: $last"
	printf '%s' "$last" | grep -q 'database system is shut down' || fail "pg's log before the reboot does not end with its shutdown line"
	NPG=$(eid pg)
	first=$(pglines "$A/exec/$NPG/log" | grep -E 'database system was' | head -1)
	say "  pg's next start ($NPG): $first"
	printf '%s' "$first" | grep -q 'database system was shut down at' || fail "pg's next start: $first"
	pglines "$A/exec/$NPG/log" | grep -q 'not properly shut down\|redo starts\|automatic recovery' && fail "pg's next start replayed: $(pglines "$A/exec/$NPG/log" | grep 'not properly\|redo\|recovery' | head -2)"
	[ "$(sql 'select count(*) from rows')" = 1000 ] || fail "rows after the reboot: $(sql 'select count(*) from rows')"
	say "PASS 2.1.1 a reboot: Postgres's log ends with its shutdown line, the next start replays nothing, and the rows are there"
	say "PASS F1r the reboot came after a refused stop of nextgen-drain and an agent restart (step F1): the drain was armed again and Postgres ended cleanly"

	step "2.1.3 the stub at the reboot"
	k=$(grep -m1 "$STUB (workload stub): killed after its grace of ${STUB_GRACE}s" "$ST/journal-1")
	[ -n "$k" ] || fail "the journal has no kill of the stub at its grace"
	say "  $k"
	held=$(python3 -I -c "print(round($dd - $ds, 1))")
	python3 -I -c "import sys; sys.exit(0 if $held < $STUB_GRACE + 3 + 1 else 1)" || fail "the drain held the shutdown $held s"
	say "  the drain held the shutdown $held s (from Stopping to Stopped); the stub's grace is ${STUB_GRACE} s, pg's 30 s"
	say "PASS 2.1.3 a workload that ignores the stop is killed at its stop grace, and the shutdown is not held longer than the largest grace"
	;;

clean)
	STEP=clean
	if [ -e /etc/systemd/system/nextgen-server.service ] || [ -e /usr/local/bin/nextgen ]; then
		say "  $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
	fi
	if vgs $VG >/dev/null 2>&1; then
		for lv in $(lvs --noheadings -o lv_name $VG | tr -d ' '); do lvremove -qq -y "$VG/$lv" >/dev/null 2>&1 || say "  could not remove $VG/$lv"; done
		vgremove -qq -y $VG >/dev/null 2>&1 || say "  could not remove the volume group $VG"
	fi
	if [ -s "$ST/dev" ]; then
		DEV=$(cat "$ST/dev")
		pvremove -qq -y "$DEV" >/dev/null 2>&1
		wipefs -a -q "$DEV" && say "  $DEV: the physical volume removed and its signatures wiped"
	fi
	rm -rf --one-file-system "$SRC"
	left=$({ ls -d /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /etc/systemd/system/nextgen-* 2>/dev/null; vgs --noheadings 2>/dev/null; ip netns 2>/dev/null; ip link show nextgen0 2>/dev/null | head -1; } | tr '\n' ' ')
	[ -n "$left" ] || left="nothing of this run"
	say "  left on the machine: $left"
	;;
*)
	fail "DRAIN_PHASE must be before, after or clean"
	;;
esac

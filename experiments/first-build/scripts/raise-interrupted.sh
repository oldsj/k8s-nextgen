#!/usr/bin/env bash
# A release raise killed at each point it can be killed, and finished by running the same
# command again (plans/recoverable.md, C1a, the fix round). The old build is a release this tree
# refuses (RAISE_OLD_REV, 638a6f5 by default: release 6, which the standing install ran); the
# new build is this tree.
#
#   . ../local.env; export STAGE4_VM; scripts/raise-interrupted.sh   # on the laptop
#   RAISE_POINTS="moved2 installed" scripts/raise-interrupted.sh       # some points only
#
# With no STAGE4_VM it skips. Inside, as root, on a Linux machine with runsc and systemd that is
# not marked live and has no installation. For each point it makes a stand-like install with
# the old build and the old tree's install.sh, as scripts/home-stand.sh would have left it:
# the stand's notes, the live marker with the stand's note beside it, a line in
# state/adopt-volumes, tenant home with two secrets (pg, generated, run by Postgres and the
# writer, then a second version staged that nothing runs; api, set and run by nothing), and pg,
# pg-backup and the writer from examples/postgres. Then `home-stand.sh node raise` (the raise
# and the install after it, as up runs them) with this tree's build, killed with -9 at the
# point (install.sh fresh's test hook NEXTGEN_TEST_FRESH_KILL_AT), and then the same command
# again until it ends, at most three times. Then what up does after: its pg line
# (`secret show || secret generate`), the declarations, the writer.
#
# The points: none (no kill), stopped (after the units stop), clean (during agent clean),
# moved1 (after /var/lib/nextgen is moved aside), moved2 (right after /etc/nextgen is), installed
# (right after "a new store is installed", before any adoption), adopt1 (between the two
# adoptions) and declarations (the raise done, then up run again before the declarations).
# Two more: twice (a second run, as the laptop starts it with node detach, while the first runs:
# it is refused, exits 75 and leaves up.log as the first run writes it), and short (killed at
# stopped, then the record's list of secrets emptied, as two runs sharing it could leave it: the
# next run refuses to call the raise done while the old file offers a secret not adopted, and
# once the list is back the run after finishes).
# After each: pg holds the version that ran (1, not the staged 2) with its value, api its own,
# both volumes adopted, the writer signs in and goes on from its last row with no gap, the live
# marker is there, state/raised has one line, the drain unit is active.
#
# It removes everything it made at the end, pass or fail, and the test bed if it brought it up.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP raise-interrupted: $*"
	exit 0
}
POINTS=${RAISE_POINTS:-none stopped clean moved1 moved2 installed adopt1 declarations twice short}

if [ "${RAISE_INSIDE:-0}" != 1 ] && ! { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ]; }; then
	command -v orb >/dev/null 2>&1 || skip "no orb, and this is not a Linux machine run as root"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *) say "FAIL: STAGE4_VM must start with nextgen-" >&2; exit 1 ;; esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ "$st" = running ] || skip "the machine named by STAGE4_VM is ${st:-not there}; this script does not start it"
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; x86_64 | amd64) ARCH=amd64 ;; *) skip "neither arm64 nor amd64" ;; esac
	REV=${RAISE_OLD_REV:-638a6f5}
	OLDT=$ROOT/bin/raise-old-$$
	NEWB=$ROOT/bin/nextgen-raise-new-$ARCH-$$
	rm -rf "$OLDT" && mkdir -p "$OLDT"
	(cd "$ROOT" && git archive --format=tar "$REV" . | tar -C "$OLDT" -xf -) || { say "FAIL: git archive $REV" >&2; rm -rf "$OLDT"; exit 1; }
	(cd "$OLDT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$OLDT/nextgen-old" ./cmd/nextgen) || { say "FAIL: go build of $REV" >&2; rm -rf "$OLDT"; exit 1; }
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$NEWB" ./cmd/nextgen) || { say "FAIL: go build" >&2; rm -rf "$OLDT" "$NEWB"; exit 1; }
	say "running inside the machine named by STAGE4_VM: old $REV, new this tree; points: $POINTS"
	orb -m "$VM" -u root env RAISE_INSIDE=1 NEXTGEN_OLD="$OLDT/nextgen-old" NEXTGEN_NEW="$NEWB" RAISE_OLD_TREE="$OLDT" RAISE_POINTS="$POINTS" RAISE_BREAK="${RAISE_BREAK:-}" TMPDIR=/var/tmp bash "$ROOT/scripts/raise-interrupted.sh"
	rc=$?
	rm -rf "$OLDT" "$NEWB"
	exit $rc
fi

# ---- Linux, as root ----
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live; raise-interrupted does not run here" >&2; exit 1; }
for f in /etc/systemd/system/nextgen-server.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /var/lib/nextgen-stand /var/lib/nextgen-raise; do
	[ -e "$f" ] && { say "FAIL: $f exists: this machine has an installation, and raise-interrupted does not run over one" >&2; exit 1; }
done
WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/raise-interrupted.XXXXXX")
SD=/var/lib/nextgen-stand ST=$SD/state VG=ngtestbed T=home A=/var/lib/nextgen/agent
TB=$ROOT/scripts/home-trial/testbed.sh EX=$ROOT/examples/postgres
OLDINSTALL=$RAISE_OLD_TREE/scripts/home-trial/install.sh INSTALL=$ROOT/scripts/home-trial/install.sh
PASSED=0 TBOURS=0 LVS0="" OUT="" CASE=""
olds() { ls -d /var/lib/nextgen.old-* /etc/nextgen.old-* /var/lib/nextgen-raise* 2>/dev/null; }
OLD0=$(olds)
fail() {
	say "FAIL at point $CASE: $*" >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
# reset: everything a case made, gone; the test bed stays.
reset() {
	pkill -9 -f "$SD/scripts/home-stand.sh node" 2>/dev/null
	pkill -9 -f "$SD/scripts/home-trial/install.sh fresh" 2>/dev/null
	rm -f /etc/nextgen/live
	NEXTGEN_STAND_DOWN=1 bash "$INSTALL" remove --purge >/dev/null 2>&1
	for m in $(findmnt -rn -o TARGET | grep '^/var/lib/nextgen' | sort -r); do umount "$m" 2>/dev/null; done
	for d in $(olds | grep -vxF -e "${OLD0:-none}"); do rm -rf --one-file-system "$d"; done
	for lv in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep '^ngv-' | grep -vxF -e "${LVS0:-none}"); do lvremove -qq -y "$VG/$lv" >/dev/null 2>&1; done
	rm -rf "$SD" /var/tmp/stand-raise-try.* /run/nextgen-fresh.* /run/nextgen-stand.lock
	systemctl reset-failed 'nextgen-*' 2>/dev/null
}
cleanup() {
	say ""
	reset
	say "cleaning up: everything a case made is removed"
	if [ "$TBOURS" = 1 ]; then bash "$TB" down >/dev/null 2>&1 && say "the test bed is down" || say "testbed.sh down failed"; fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
for b in old new; do
	src=$NEXTGEN_OLD
	[ $b = new ] && src=$NEXTGEN_NEW
	for _ in 1 2 3 4 5 6 7 8 9 10; do cp "$src" "$WORK/$b" 2>/dev/null && break; sleep 1; done
	chmod 755 "$WORK/$b" || fail "cannot copy the $b build"
done
if ! vgs "$VG" >/dev/null 2>&1; then
	TBOURS=1
	bash "$TB" up >"$WORK/tb.env" 2>"$WORK/tb.err" || fail "testbed.sh up: $(tail -3 "$WORK/tb.err")"
fi
LVS0=$(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ')
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null) "$WORK/$1" "${@:2}" --server http://127.0.0.1:7600 2>&1); }
ready() { # ready BUILD NAME SECS
	local i=0
	until nx "$1" view workload "$2" --tenant $T --field ready && [ "$OUT" = ready ]; do
		i=$((i + 1))
		[ $i -ge "$3" ] && { nx "$1" view workload "$2" --tenant $T; fail "$2 not ready in $3 s: $(say "$OUT" | tail -4 | tr '\n' ' ')"; }
		sleep 1
	done
}
eid() { nx "$1" view workload "$2" --tenant $T --field instance.id; local id=$OUT; nx "$1" view workload "$2" --tenant $T --field instance.generation; printf '%s-%010d' "$id" "$OUT"; }
acked() { sed -n 's/^ack //p' "$1" 2>/dev/null | tail -1; }
sha() { nx "$1" secret reveal "$2" "$3" --tenant $T --version "$4" && printf '%s' "$OUT" | sha256sum | cut -c1-64; }
say "old build: seed $("$WORK/old" debug seed --hash); new build: seed $("$WORK/new" debug seed --hash)"

for CASE in $POINTS; do
	say ""
	say "== point: $CASE"
	reset
	# The stand, as the old build and the old tree's install.sh made it.
	bash "$OLDINSTALL" install --bin "$WORK/old" --node node-1 --volume-group $VG >"$WORK/install-old.out" 2>&1 || fail "install, old: $(tail -3 "$WORK/install-old.out")"
	mkdir -p "$ST" "$SD/bin" && chmod 700 "$SD" "$ST" && : >"$ST/installed" && : >"$ST/live-ours" && : >/etc/nextgen/live
	printf '# by hand\nhome/extra\n' >"$ST/adopt-volumes"
	tar -C "$ROOT" -cf - scripts/home-stand.sh scripts/home-trial examples/postgres | tar -C "$SD" -xf -
	cp "$WORK/new" "$SD/bin/nextgen"
	for _ in $(seq 60); do nx old status && break; sleep 0.5; done
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"the stand-like tenant"}}]}' $T >"$WORK/tenant.json"
	nx old apply -f "$WORK/tenant.json" --tenant root || fail "tenant: $OUT"
	nx old secret generate pg password --tenant $T || fail "$OUT"
	printf 'not-a-real-key-%s' "$CASE" | nx old secret set api token=- --tenant $T || fail "api: $OUT"
	nx old apply -f "$EX/postgres.json" --tenant $T || fail "$OUT"
	ready old pg 300
	ready old pg-backup 120
	nx old apply -f "$EX/writer.json" --tenant $T || fail "$OUT"
	ready old pg-writer 120
	WID=$(eid old pg-writer)
	i=0
	until [ "$(acked "$A/exec/$WID/log")" -ge 30 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && fail "the writer: $(tail -3 "$A/exec/$WID/log")"; sleep 1; done
	nx old secret generate pg password --tenant $T --stage || fail "stage: $OUT"
	PG1=$(sha old pg password 1) PG2=$(sha old pg password 2) API1=$(sha old api token 1)
	say "  the old stand: pg v1 runs, v2 staged; api v1; the writer at row $(acked "$A/exec/$WID/log")"
	# The raise, killed at the point, then the same command again until it ends.
	n=0 rc=1
	if [ "$CASE" = twice ]; then
		printf 'an earlier up.log\n' >"$SD/up.log"
		VG=$VG bash "$SD/scripts/home-stand.sh" node detach raise >"$WORK/raise1.out" 2>&1 &
		p1=$!
		until [ -d /var/lib/nextgen-raise ] || ! kill -0 $p1 2>/dev/null; do sleep 0.1; done
		[ -d /var/lib/nextgen-raise ] || fail "the first run ended before its record was written: $(tail -3 "$WORK/raise1.out")"
		VG=$VG bash "$SD/scripts/home-stand.sh" node detach raise >"$WORK/raise2.out" 2>&1
		rc2=$?
		[ "$rc2" = 75 ] && grep -q '^refusing: a raise or an up is running on this machine (home-stand.sh node raise, pid' "$WORK/raise2.out" ||
			fail "the second run was not refused (exit $rc2): $(tail -3 "$WORK/raise2.out")"
		say "  a second run while the first ran: exit 75, $(cut -c1-150 "$WORK/raise2.out")"
		wait $p1
		rc=$? n=1
		[ "$rc" = 0 ] || fail "the first run exited $rc: $(tail -3 "$WORK/raise1.out")"
		[ "$(tr -d '\000' <"$SD/up.log" | wc -c)" = "$(wc -c <"$SD/up.log")" ] || fail "up.log holds NUL bytes: a second run wrote over it"
		cmp -s "$SD/up.log" "$WORK/raise1.out" || fail "up.log is not the first run's output from its start"
		say "  up.log is the first run's output, whole, with no NUL byte"
	fi
	if [ "$CASE" = short ]; then
		NEXTGEN_TEST_FRESH_KILL_AT=stopped VG=$VG bash "$SD/scripts/home-stand.sh" node raise >"$WORK/raise0.out" 2>&1
		grep -q "fresh: killed at stopped" "$WORK/raise0.out" || fail "the kill at stopped did not happen: $(tail -3 "$WORK/raise0.out")"
		cp /var/lib/nextgen-raise/secrets "$WORK/secrets.kept"
		: >/var/lib/nextgen-raise/secrets
		VG=$VG bash "$SD/scripts/home-stand.sh" node raise >"$WORK/raise-short.out" 2>&1 && fail "the raise ended with its record's list of secrets emptied"
		grep -Eq "the raise is not done: the old store's secrets.adopt still offers (root/$T/api root/$T/pg|root/$T/pg root/$T/api), not adopted" "$WORK/raise-short.out" ||
			fail "the run with a short list did not refuse with words: $(grep -E 'FAIL|not done' "$WORK/raise-short.out" | head -2)"
		[ "$(cat /var/lib/nextgen-raise/stage)" = installed ] || fail "the stage after the refusal is $(cat /var/lib/nextgen-raise/stage)"
		nx new secret show pg --tenant $T >/dev/null && fail "pg is in the new store, though the list was empty"
		say "  with the record's list emptied: $(grep -o 'the raise is not done: [^;]*' "$WORK/raise-short.out"); the stage stays installed"
		cp "$WORK/secrets.kept" /var/lib/nextgen-raise/secrets
	fi
	if [ "$CASE" != none ] && [ "$CASE" != declarations ] && [ "$CASE" != twice ] && [ "$CASE" != short ]; then
		NEXTGEN_TEST_FRESH_KILL_AT=$CASE VG=$VG bash "$SD/scripts/home-stand.sh" node raise >"$WORK/raise0.out" 2>&1
		rc=$?
		grep -q "fresh: killed at $CASE" "$WORK/raise0.out" || fail "the kill at $CASE did not happen (exit $rc): $(tail -3 "$WORK/raise0.out")"
		[ "$rc" != 0 ] || fail "node raise exited 0 after its fresh was killed"
		say "  killed at $CASE: $(grep -E 'fresh: (moved aside|a new store|adopted|units stopped)' "$WORK/raise0.out" | tail -1 | sed 's/^ *//')"
		say "  then: live marker $([ -e /etc/nextgen/live ] && echo present || echo absent); /etc/nextgen $([ -e /etc/nextgen/server.env ] && echo 'with server.env' || echo 'without server.env'); record stage $(cat /var/lib/nextgen-raise/stage 2>/dev/null || echo none)"
		rc=1
	fi
	while [ "$rc" != 0 ] && [ "$rc" != 3 ] || [ "$n" = 0 ]; do
		n=$((n + 1))
		[ "$n" -gt 3 ] && fail "the raise did not end in three runs: $(tail -5 "$WORK/raise$((n - 1)).out")"
		VG=$VG bash "$SD/scripts/home-stand.sh" node raise >"$WORK/raise$n.out" 2>&1
		rc=$?
		[ "$rc" = 0 ] || [ "$rc" = 3 ] || say "  run $n of the same command exited $rc: $(tail -1 "$WORK/raise$n.out")"
	done
	grep -E "carrying it on|refuses the stand's store|raised:|fresh: (adopted|.* was adopted already|a raise is in progress|the live marker)|installed, with leave" "$WORK/raise$n.out" | sed 's/^ */  /' | cut -c1-260
	if [ "$CASE" = declarations ]; then
		VG=$VG bash "$SD/scripts/home-stand.sh" node raise >"$WORK/raise-again.out" 2>&1
		rc=$?
		[ "$rc" = 3 ] || fail "up again after the raise: node raise exited $rc: $(tail -3 "$WORK/raise-again.out")"
		say "  up again before the declarations: $(grep -E 'no raise|installed' "$WORK/raise-again.out" | sed 's/^ *//' | tr '\n' ' ')"
	fi
	[ "$(wc -l <"$ST/raised" 2>/dev/null | tr -d ' ')" = 1 ] || fail "state/raised has $(wc -l <"$ST/raised" 2>/dev/null) lines: $(cat "$ST/raised" 2>/dev/null)"
	[ -e /etc/nextgen/live ] || fail "the live marker is gone"
	[ ! -e /var/lib/nextgen-raise ] || fail "the raise's record is still in progress: stage $(cat /var/lib/nextgen-raise/stage)"
	OLDA=$(sed -n 's/^.*, the old store at //p' "$ST/raised")
	LAST=$(acked "$OLDA/agent/exec/$WID/log")
	[ -n "$LAST" ] || fail "no writer's log in the old store at $OLDA"
	# What up does next: its pg line, then the declarations.
	for _ in $(seq 60); do nx new status && break; sleep 0.5; done
	nx new secret show pg --tenant $T >/dev/null || fail "up would generate pg: the raise did not adopt it: $OUT"
	nx new secret show pg --tenant $T
	say "$OUT" | grep -q '^  v2' && fail "pg has a version 2 after the raise: $OUT"
	say "$OUT" | grep -q '^  v1 .* imported' || fail "pg's version 1 is not imported: $OUT"
	[ "$(sha new pg password 1)" = "$PG1" ] || fail "pg's version 1 is not the version that ran$([ "$(sha new pg password 1)" = "$PG2" ] && echo ': it is the staged one')"
	[ "$(sha new api token 1)" = "$API1" ] || fail "api's value differs"
	nx new apply -f "$WORK/tenant.json" --tenant root || fail "tenant: $OUT"
	nx new apply -f "$EX/postgres.json" --tenant $T || fail "$OUT"
	ready new pg 300
	ready new pg-backup 120
	nx new apply -f "$EX/writer.json" --tenant $T || fail "$OUT"
	ready new pg-writer 120
	WID2=$(eid new pg-writer)
	i=0
	until [ "$(acked "$A/exec/$WID2/log")" -ge $((LAST + 10)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && fail "the writer after the raise: $(tail -3 "$A/exec/$WID2/log")"; sleep 1; done
	FROM=$(sed -n 's/^writer: from //p' "$A/exec/$WID2/log" | head -1)
	FIRST=$(sed -n 's/^ack //p' "$A/exec/$WID2/log" | head -1)
	[ "${FROM:-0}" -ge "$LAST" ] 2>/dev/null && [ "$FIRST" = $((FROM + 1)) ] || fail "the writer read $FROM and went on from $FIRST; its last row before the raise was $LAST"
	for v in pg-data pg-dumps; do
		grep -q "volume $T/$v (.*): adopted $VG/ngv-.* by leave of --adopt-volume" "$A/log" 2>/dev/null || fail "the agent did not adopt $T/$v: $(grep 'by leave' "$A/log" | cut -c1-200)"
	done
	[ "$(systemctl is-active nextgen-drain.service)" = active ] || fail "the drain unit is $(systemctl is-active nextgen-drain.service)"
	say "PASS $CASE: after $n run(s) of the same command the raise ended; pg at version 1 (the one that ran, v2 staged and not taken), api its value, up's pg line generated nothing; both volumes adopted; the writer \"from $FROM\", then rows $FIRST to $(acked "$A/exec/$WID2/log") (its last before the raise: $LAST); the live marker there; raised written once; the drain unit active"
done
PASSED=1
say ""
say "PASS"

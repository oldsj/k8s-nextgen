#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2029,SC2034,SC2154 # quoted for the machine; the pins read by eval
# release-13.d/node.sh: group Tn of plans/release-13.md, slice T2: a backup set, the node's half.
# The snapshots of a set's volumes are of one instant, and a freeze is always undone. On one real
# node. Runnable alone:
#
#   bash scripts/release-13.d/node.sh            Tn.1 to Tn.5
#   bash scripts/release-13.d/node.sh 2 3        some of them (Tn.2 runs Tn.1's run first)
#
# It needs, from the environment or experiments/local.env, none of them printed:
#   T2_SSH         the machine, as an ssh host (root or passwordless sudo)
#   T2_SSH_CONFIG  if set, the ssh configuration file to read for it
#   T2_DISK        its empty data disk for install --data (default /dev/sdb), on the first run only
# Without T2_SSH it prints SKIP for each line, naming the variable, and exits 0. The machine: a
# fresh Ubuntu 24.04, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty second disk of 8 GiB, and
# the network for Ubuntu's archive, the gVisor release and restic's REST server. It refuses a
# machine marked live (/etc/nextgen/live). It never creates, starts, stops or deletes a machine:
# give the machine back by deleting it.
#
# On the laptop it builds the bundle from this tree (scripts/first/bundle.sh), copies it and itself
# to /var/tmp/nextgen-t2 on the machine and runs itself there as root (T2_INSIDE=1). The first run
# installs the bundle with `install --data DISK`; a later run on the same machine puts the new
# bundle's binary and agent unit in place of the installed ones and restarts the agent, so a
# changed tree is tried without a new machine (this is not install's path, and says so).
#
# The control plane's half of a set (slice T1) is not in this tree. In its place a stand-in,
# `nextgen debug backup-set serve`, takes the real agent's session at node protocol 17 on a
# loopback port: it assigns three pinned volumes, a (256 MiB), b (256 MiB) and c (1 GiB), whose
# identities are made once and kept in /var/tmp/nextgen-t2/ids, and sends the backup orders the
# script writes, each order of a set carrying the set's run as the set (decision 6). A withdrawal,
# a hold's included, is the orders' absence from the next Assign, as the control plane's is. The
# agent is pointed at it by a systemd drop-in that this script adds and takes away, with the test
# hooks on. The target is restic's REST server on loopback, append-only, private repositories,
# checked against the pinned hash below. What the stand-in does not show: which volumes form a
# set, the lead's choice, a member taking its result into its record, a set on two nodes, and
# anything the store records.
#
# A writer, python3, writes a counter to a's data and then to b's, each write synced, with no
# pause, and logs each stall of over 0.3 s.
#
#   Tn.1  a set's run of a and b: both done, one stated time in the node's reports and at the
#         target, each backup tagged set=RUN, and the agent's line with the milliseconds frozen;
#         then an order of a alone, with no set, runs as release 12's: no set in its report or its
#         tags, and its record is RUN.json
#   Tn.2  the two backups of Tn.1 fetched: a's counter equals b's or is one ahead, and both lie
#         between the writer's count when the run was ordered and when it ended
#   Tn.3  the test hook holds the freeze, and the agent is killed then: with the unit as
#         installed, the writer goes on before the agent starts again (the unit's ExecStopPost);
#         with the unit's ExecStopPost taken away by a drop-in, it goes on once the agent has
#         started again (the thaw at the start); each run is reported failed and no snapshot is
#         left; then the hook holds the freeze past 10 s and the watchdog thaws it; then a run is
#         good
#   Tn.4  the group's free room cut to 80 MiB by a filler volume this script makes and removes;
#         a set of a and c, whose snapshot needs 104 MiB: c fails with the room's words, a is
#         backed up, and the agent's line says nothing was frozen; the writer never stalls
#   Tn.5  a set's run withdrawn while it is frozen (the hook holding it), and one withdrawn while
#         restic waits on a stopped target: both volumes fail with release 11's words, the writer
#         goes on, no snapshot is left, and the target gains no backup
#
# What it relies on from nextgen: `debug backup-set serve|list|fetch` (cmd/nextgen/
# debug_backupset.go), `id`, the agent's dir /var/lib/nextgen/agent with volumes/ID and
# backup-runs/, the env file /etc/nextgen/agent.env and its NEXTGEN_VOLUME_GROUP, the hooks
# NEXTGEN_TEST_HOOKS and NEXTGEN_TEST_FREEZE_HOLD, the snapshot's name ngsnap-ID, and the agent's
# lines "backup run R of set S: N volumes frozen for M ms", "nothing was frozen", "test hook: the
# freeze is held", "the watchdog thawed", "was frozen at the agent's start", "welcomed" and the
# unit's "as the agent stopped".
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-t2
RS_VER=0.15.0
RS_SHA_amd64=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007
RS_SHA_arm64=1ed250ee1cc6229ca0d22085616292233d9714d4820bf5e4c37e1b29fc4de8ea
LINES="Tn.1 Tn.2 Tn.3 Tn.4 Tn.5"

# ---- the laptop's half ----
if [ "${T2_INSIDE:-0}" != 1 ]; then
	ONLY="${*:-1 2 3 4 5}"
	for g in $ONLY; do case $g in 1 | 2 | 3 | 4 | 5) ;; *) say "usage: bash scripts/release-13.d/node.sh [1|2|3|4|5]..." >&2; exit 1 ;; esac; done
	if [ -f "$ROOT/../local.env" ]; then
		for v in T2_SSH T2_SSH_CONFIG T2_DISK; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${T2_SSH:-}" ]; then
		for l in $LINES; do say "SKIP $l: T2_SSH is not set: no machine"; done
		exit 0
	fi
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${T2_SSH_CONFIG:-}" ] && SSHO=(-F "$T2_SSH_CONFIG" "${SSHO[@]}")
	si() { ssh "${SSHO[@]}" "$T2_SSH" "$@"; }
	case $(si uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine named by T2_SSH does not answer, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/t2-node.XXXXXX")
	BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
	[ -f "$BUNDLE" ] || { say "FAIL: scripts/first/bundle.sh: $(tail -3 "$W/bundle.err")" >&2; rm -rf "$W"; exit 1; }
	si "sudo -n mkdir -p $RD && sudo -n chown \$(id -u) $RD && rm -rf $RD/nextgen $RD/b.tar.gz" &&
		si "cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" &&
		si "cat >$RD/node.sh" <"$0" || { say "FAIL: copying to the machine" >&2; rm -rf "$W"; exit 1; }
	say "bundle $(basename "$BUNDLE") copied to the machine named by T2_SSH ($ARCH)"
	rm -rf "$W"
	si "sudo -n env T2_INSIDE=1 T2_DISK=${T2_DISK:-/dev/sdb} T2_ONLY='$ONLY' bash $RD/node.sh"
	exit $?
fi

# ---- on the machine, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
ONLY=" ${T2_ONLY:-1 2 3 4 5} "
want() { case $ONLY in *" $1 "*) return 0 ;; esac; return 1; }
B=$RD/nextgen ADIR=/var/lib/nextgen/agent BIN=/usr/local/bin/nextgen
STEP=setup PASSED=0 WORK=""
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; PASSED=$((PASSED + 1)); }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -n "$WORK" ] && say "work folder kept on the machine: $WORK" >&2
	exit 1
}
cleanup() {
	# After the verdict, a volume a failed step left frozen is thawed first, so the writer can stop.
	for m in "$ADIR"/volumes/*; do mountpoint -q "$m" && fsfreeze -u "$m" 2>/dev/null && say "the script thawed $m at its end"; done
	systemctl stop nextgen-t2-writer nextgen-t2-standin nextgen-t2-rs >/dev/null 2>&1
	systemctl kill -s CONT nextgen-t2-rs >/dev/null 2>&1
	if [ -e /etc/systemd/system/nextgen-agent.service.d/t2-standin.conf ] || [ -e /etc/systemd/system/nextgen-agent.service.d/t2-nostop.conf ]; then
		rm -f /etc/systemd/system/nextgen-agent.service.d/t2-standin.conf /etc/systemd/system/nextgen-agent.service.d/t2-nostop.conf
		rmdir /etc/systemd/system/nextgen-agent.service.d 2>/dev/null
		systemctl daemon-reload
		systemctl restart nextgen-agent.service
		say "the agent's drop-ins taken away, and the agent restarted on the cluster's own server"
	fi
	[ -n "$(lvs --noheadings -o lv_name "${VG:-nextgen}" 2>/dev/null | grep -w t2filler)" ] && lvremove -q -y "${VG:-nextgen}/t2filler" >/dev/null 2>&1
}
trap cleanup EXIT

# ---- the install, or the new binary and unit in place of the installed ones ----
[ -x "$B/install" ] || fail "no unpacked bundle in $RD/nextgen"
if [ ! -f /etc/nextgen/agent.env ]; then
	step "install --data"
	"$B/install" --data "$T2_DISK" >"$RD/install.out" 2>&1 || fail "install --data: $(tail -5 "$RD/install.out")"
	touch "$RD/installed-by-node.sh"
	note "installed the bundle with install --data on the data disk"
elif [ -f "$RD/installed-by-node.sh" ]; then
	step "the new bundle's binary and agent unit in place"
	install -m 755 "$B/bin/nextgen" "$BIN.new" && mv -f "$BIN.new" "$BIN" || fail "putting the binary in place"
	install -m 644 "$B/lib/nextgen-agent.service" /etc/systemd/system/nextgen-agent.service || fail "putting the unit in place"
	systemctl daemon-reload
	note "the binary and nextgen-agent.service are the new bundle's (not install's path); the server runs on as it was"
else
	fail "this machine holds an installation this script did not make"
fi
VG=$(sed -n 's/^NEXTGEN_VOLUME_GROUP=//p' /etc/nextgen/agent.env | tail -1)
[ -n "$VG" ] || fail "the agent has no volume group: install --data did not give it one"
for t in restic fsfreeze mountpoint lvs python3 curl openssl; do command -v $t >/dev/null 2>&1 || fail "needs $t"; done
note "volume group $VG; $(restic version | cut -d' ' -f1-2); kernel $(uname -r)"

# ---- the target, the stand-in and the agent pointed at it ----
step "setup: the target, the stand-in, and the agent's session with it"
mkdir -p "$RD/cache"
RS=$RD/cache/rest-server-$RS_VER
if [ ! -x "$RS" ]; then
	case $(uname -m) in x86_64) A_=amd64 ;; aarch64) A_=arm64 ;; *) fail "no rest-server for $(uname -m)" ;; esac
	eval "want_=\$RS_SHA_$A_"
	curl -fsSL -o "$RD/cache/rs.tgz" "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_$A_.tar.gz" || fail "downloading rest-server $RS_VER"
	[ "$(sha256sum "$RD/cache/rs.tgz" | cut -d' ' -f1)" = "$want_" ] || fail "rest-server $RS_VER's tarball does not have the pinned SHA-256"
	tar -xzf "$RD/cache/rs.tgz" -C "$RD/cache" && install -m 755 "$RD/cache/rest-server_${RS_VER}_linux_$A_/rest-server" "$RS" || fail "unpacking rest-server"
	note "rest-server $RS_VER downloaded, its SHA-256 the pinned one"
fi
WORK=$(mktemp -d "$RD/run.XXXXXX")
SI=$WORK/standin
mkdir -p "$SI" "$WORK/target"
RUSER=t2
RPASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
umask 077
printf '%s:{SHA}%s\n' "$RUSER" "$(printf %s "$RPASS" | openssl dgst -binary -sha1 | base64)" >"$WORK/htpasswd"
printf '%s:%s\n' "$RUSER" "$RPASS" >"$WORK/cred"
umask 022
port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
RPORT=$(port) SPORT=$(port)
TARGET=http://127.0.0.1:$RPORT/$RUSER
systemctl stop nextgen-t2-writer nextgen-t2-standin nextgen-t2-rs >/dev/null 2>&1
systemctl reset-failed nextgen-t2-writer nextgen-t2-standin nextgen-t2-rs >/dev/null 2>&1
systemd-run -q --unit nextgen-t2-rs "$RS" --listen "127.0.0.1:$RPORT" --path "$WORK/target" --append-only --private-repos --htpasswd-file "$WORK/htpasswd" ||
	fail "starting rest-server"
systemd-run -q --unit nextgen-t2-standin "$BIN" debug backup-set serve --listen "127.0.0.1:$SPORT" --dir "$SI" --target "$TARGET" --credential "$WORK/cred" ||
	fail "starting the stand-in"
printf 'NEXTGEN_SERVER=http://127.0.0.1:%s\nNEXTGEN_TEST_HOOKS=1\nNEXTGEN_TEST_FREEZE_HOLD=%s\n' "$SPORT" "$WORK/hold" >"$WORK/agent-t2.env"
mkdir -p /etc/systemd/system/nextgen-agent.service.d
printf '[Service]\nEnvironmentFile=%s\n' "$WORK/agent-t2.env" >/etc/systemd/system/nextgen-agent.service.d/t2-standin.conf
systemctl daemon-reload
T0=$(date +%s)
systemctl restart nextgen-agent.service
end=$((SECONDS + 45))
until journalctl -u nextgen-t2-standin -o cat --since "@$T0" 2>/dev/null | grep -q 'session [0-9]*: node .*protocol 17'; do
	[ $SECONDS -lt $end ] || fail "the agent opened no session at protocol 17 with the stand-in in 45 s: $(journalctl -u nextgen-agent -o cat --since "@$T0" | tail -3)"
	sleep 1
done
note "the agent's session with the stand-in is at protocol 17"

# Helpers. q: the stand-in's latest report; jl: the agent's journal since a time.
cat >"$WORK/q.py" <<'EOF'
import json, re, sys, datetime
def ns(s):
    m = re.match(r'(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)$', s)
    if not m:
        return None
    z = "+00:00" if m.group(3) == "Z" else m.group(3)
    base = datetime.datetime.fromisoformat(m.group(1) + z)
    return int(base.timestamp()) * 10**9 + int((m.group(2) or ".0")[1:].ljust(9, "0")[:9])
cmd = sys.argv[1]
if cmd == "run":  # run REPORT RUN VOL: state, taken_at, set, backup, error
    try:
        r = json.load(open(sys.argv[2]))
    except Exception:
        print("absent"); sys.exit()
    for x in r.get("backups") or []:
        if x["run"] == sys.argv[3] and x["volume"] == sys.argv[4]:
            print("\t".join([x["state"], x.get("taken_at") or "-", x.get("set") or "-", x.get("backup") or "-", x.get("error") or "-"]))
            break
    else:
        print("absent")
elif cmd == "made":  # made REPORT ID...: how many are made or attached
    try:
        r = json.load(open(sys.argv[2]))
    except Exception:
        print(0); sys.exit()
    st = {v["volume"]: v["state"] for v in r.get("volumes") or []}
    print(sum(1 for i in sys.argv[3:] if st.get(i) in ("made", "attached")))
elif cmd == "snap":  # snap LIST BACKUP: the backup's time in ns and its tags, or absent
    for s in json.load(open(sys.argv[2])) or []:
        if s["id"] == sys.argv[3]:
            print(ns(s["time"]), " ".join(s.get("tags") or []))
            break
    else:
        print("absent")
elif cmd == "count":  # count LIST
    print(len(json.load(open(sys.argv[2])) or []))
elif cmd == "ns":  # ns TIME
    print(ns(sys.argv[2]))
EOF
q() { python3 -I "$WORK/q.py" "$@"; }
jl() { journalctl -u nextgen-agent.service -o cat --since "@$1" 2>/dev/null; }
field() { printf '%s' "$1" | cut -f"$2"; }

# The volumes' identities, made once, sorted so that a < b < c.
if [ ! -s "$RD/ids" ]; then
	for _ in 1 2 3; do "$BIN" id; done | sort >"$RD/ids" || fail "making identities"
fi
VA=$(sed -n 1p "$RD/ids") VB=$(sed -n 2p "$RD/ids") VC=$(sed -n 3p "$RD/ids")
[ -n "$VC" ] || fail "no identities in $RD/ids"
MiB=$((1024 * 1024))
# assign RUNA SETA RUNB SETB RUNC SETC: the three volumes, each with its order, "-" for none.
assign() {
	python3 -I - "$SI/assign.json" "$VA" "$VB" "$VC" "$@" "$MiB" <<'EOF'
import json, os, sys
out, va, vb, vc, ra, sa, rb, sb, rc, sc, mib = sys.argv[1:]
mib = int(mib)
def v(i, name, size, run, s):
    x = {"id": i, "name": name, "size_bytes": size * mib}
    if run != "-":
        x["run"] = run
        if s != "-":
            x["set"] = s
    return x
a = {"volumes": [v(va, "t2/a", 256, ra, sa), v(vb, "t2/b", 256, rb, sb), v(vc, "t2/c", 1024, rc, sc)]}
tmp = out + ".tmp"
json.dump(a, open(tmp, "w"), indent=1)
os.rename(tmp, out)
EOF
}
noorders() { assign - - - - - -; }
# ended RUN SECS VOL...: waits until each volume's run is reported and not running.
ended() {
	local run=$1 secs=$2 v s end
	shift 2
	end=$((SECONDS + secs))
	for v in "$@"; do
		while :; do
			s=$(q run "$SI/report.json" "$run" "$v")
			case $s in absent | running*) ;; *) break ;; esac
			[ $SECONDS -lt $end ] || fail "run $run of volume $v is not over in $secs s: ${s%%	*}; agent: $(jl "$T0" | tail -3)"
			sleep 0.5
		done
	done
}
snaps() { lvs --noheadings -o lv_name "$VG" 2>/dev/null | grep -c 'ngsnap-'; }
counter() { tr -d ' \n' <"$ADIR/volumes/$1/data/counter" 2>/dev/null; }
tlist() { "$BIN" debug backup-set list --dir "$SI" --target "$TARGET" --credential "$WORK/cred" --name "$1" >"$2" 2>"$2.err"; }
# tcount NAME FILE: the number of backups the target lists for NAME, 0 when it holds no repository
# for it yet (Tn.5 run alone, on a fresh target).
tcount() {
	if tlist "$1" "$2"; then q count "$2"; elif grep -q 'holds no repository' "$2.err"; then echo 0; else return 1; fi
}
stalls() { grep -c '^stall' "$WORK/writer.log" 2>/dev/null; }
# resumed AFTER: the end of the writer's first stall that spans the time AFTER (epoch seconds,
# fractional), or nothing.
resumed() { awk -v t="$1" '$1 == "stall" && $2 <= t && $3 > t { print $3; exit }' "$WORK/writer.log"; }

noorders
end=$((SECONDS + 120))
until [ "$(q made "$SI/report.json" "$VA" "$VB" "$VC")" = 3 ]; do
	[ $SECONDS -lt $end ] || fail "the three volumes are not made in 120 s: $(jl "$T0" | tail -3)"
	sleep 1
done
for v in "$VA" "$VB" "$VC"; do mountpoint -q "$ADIR/volumes/$v" || fail "volume $v is not mounted at the agent's folder"; done
note "volumes a, b (256 MiB) and c (1 GiB) made and mounted; a < b < c by identity"
cat >"$WORK/writer.py" <<'EOF'
import os, sys, time
a, b, log = sys.argv[1:4]
fa = os.open(a, os.O_WRONLY | os.O_CREAT, 0o644)
fb = os.open(b, os.O_WRONLY | os.O_CREAT, 0o644)
out = open(log, "a", buffering=1)
n, last = 0, time.time()
out.write("start %.3f\n" % last)
while True:
    n += 1
    s = ("%d" % n).encode().ljust(24) + b"\n"
    os.pwrite(fa, s, 0)
    os.fsync(fa)
    os.pwrite(fb, s, 0)
    os.fsync(fb)
    now = time.time()
    if now - last > 0.3:
        out.write("stall %.3f %.3f %.3f %d\n" % (last, now, now - last, n))
    last = now
EOF
systemd-run -q --unit nextgen-t2-writer python3 -I "$WORK/writer.py" "$ADIR/volumes/$VA/data/counter" "$ADIR/volumes/$VB/data/counter" "$WORK/writer.log" ||
	fail "starting the writer"
sleep 2
c0=$(counter "$VA")
[ -n "$c0" ] && [ "$c0" -gt 0 ] || fail "the writer writes nothing"
note "the writer runs: counter $c0 after 2 s"

# ---- Tn.1 and Tn.2 ----
if want 1 || want 2; then
	step "Tn.1 a set of two volumes"
	R1=$("$BIN" id)
	T0=$(date +%s)
	n0=$(counter "$VA")
	assign "$R1" "$R1" "$R1" "$R1" - -
	ended "$R1" 180 "$VA" "$VB"
	n1=$(counter "$VA")
	[ -f "$ADIR/backup-runs/$R1-$VA.json" ] && [ -f "$ADIR/backup-runs/$R1-$VB.json" ] && [ ! -e "$ADIR/backup-runs/$R1.json" ] ||
		fail "the set's records are not RUN-VOLUME.json: $(ls "$ADIR/backup-runs" | tr '\n' ' ')"
	ra=$(q run "$SI/report.json" "$R1" "$VA") rb=$(q run "$SI/report.json" "$R1" "$VB")
	[ "$(field "$ra" 1)" = "done" ] && [ "$(field "$rb" 1)" = "done" ] || fail "the set's run did not end done: a: $ra; b: $rb"
	ta=$(field "$ra" 2) tb=$(field "$rb" 2)
	[ "$ta" != - ] && [ "$ta" = "$tb" ] || fail "the two reports state two times: $ta and $tb"
	[ "$(field "$ra" 3)" = "$R1" ] && [ "$(field "$rb" 3)" = "$R1" ] || fail "the reports do not carry the set $R1: $(field "$ra" 3), $(field "$rb" 3)"
	tlist t2/a "$WORK/la.json" && tlist t2/b "$WORK/lb.json" || fail "listing the target: $(cat "$WORK/la.json.err" "$WORK/lb.json.err")"
	sa=$(q snap "$WORK/la.json" "$(field "$ra" 4)") sb=$(q snap "$WORK/lb.json" "$(field "$rb" 4)")
	[ "$sa" != absent ] && [ "$sb" != absent ] || fail "the target does not list the two backups"
	want_ns=$(q ns "$ta")
	[ "${sa%% *}" = "$want_ns" ] && [ "${sb%% *}" = "$want_ns" ] || fail "the target lists the two backups at $(say "$sa" | cut -d' ' -f1) and $(say "$sb" | cut -d' ' -f1) ns, the reports at $want_ns"
	case " $sa " in *" set=$R1 "*) ;; *) fail "a's backup carries no tag set=$R1: $sa" ;; esac
	case " $sb " in *" set=$R1 "*) ;; *) fail "b's backup carries no tag set=$R1: $sb" ;; esac
	line=$(jl "$T0" | grep -m1 "backup run $R1 of set $R1: 2 volumes frozen for [0-9]* ms")
	[ -n "$line" ] || fail "no agent line says how long the two volumes were frozen: $(jl "$T0" | grep "$R1" | tail -3)"
	MS=$(say "$line" | sed -n 's/.* frozen for \([0-9]*\) ms.*/\1/p')
	jl "$T0" | grep -q "the target lists backup .* not at" && fail "the agent says the target lists another time"
	note "agent: ${line#backup run $R1 of set $R1: }"
	note "both backups at $ta, tagged set=$R1"
	# An order with no set runs as release 12's.
	R1b=$("$BIN" id)
	assign "$R1b" - - - - -
	ended "$R1b" 120 "$VA"
	r=$(q run "$SI/report.json" "$R1b" "$VA")
	[ "$(field "$r" 1)" = "done" ] && [ "$(field "$r" 3)" = - ] || fail "a's run alone: $r"
	tlist t2/a "$WORK/la2.json" || fail "listing the target"
	s=$(q snap "$WORK/la2.json" "$(field "$r" 4)")
	case " $s " in *" set="*) fail "a's backup alone carries a set tag: $s" ;; esac
	[ -f "$ADIR/backup-runs/$R1b.json" ] || fail "the record of a's run alone is not RUN.json: $(ls "$ADIR/backup-runs" | tr '\n' ' ')"
	jl "$T0" | grep -q "backup run $R1b of t2/a: done" || fail "no line of a's run alone"
	note "an order of a alone, with no set: done, no set in its report or its tags, its record $R1b.json; the set's were RUN-VOLUME.json"
	noorders
	pass "Tn.1 a set of two volumes: both backups at the target carry one time and one set tag, and the agent's line prints the milliseconds the volumes were frozen"
	note "frozen for $MS ms"

	if want 2; then
		step "Tn.2 the two backups fetched: the first counter equals the second or is one ahead"
		"$BIN" debug backup-set fetch --dir "$SI" --target "$TARGET" --credential "$WORK/cred" --name t2/a --id "$(field "$ra" 4)" --to "$WORK/fetch/a" >/dev/null 2>"$WORK/fetch.err" &&
			"$BIN" debug backup-set fetch --dir "$SI" --target "$TARGET" --credential "$WORK/cred" --name t2/b --id "$(field "$rb" 4)" --to "$WORK/fetch/b" >/dev/null 2>>"$WORK/fetch.err" ||
			fail "fetching the backups: $(tail -2 "$WORK/fetch.err")"
		ca=$(tr -d ' \n' <"$WORK/fetch/a/counter") cb=$(tr -d ' \n' <"$WORK/fetch/b/counter")
		[ -n "$ca" ] && [ -n "$cb" ] || fail "the fetched backups hold no counter"
		note "the writer was at $n0 when the run was ordered and at $n1 when it ended; the backups hold $ca (first) and $cb (second)"
		[ "$cb" -gt "$n0" ] && [ "$ca" -lt "$n1" ] || fail "the backups' counters $ca and $cb are not from during the run ($n0 to $n1)"
		if [ "$cb" -gt "$ca" ]; then
			fail "the second counter $cb is ahead of the first $ca by $((cb - ca)): the snapshots are not of one instant"
		fi
		[ "$ca" = "$cb" ] || [ "$ca" = "$((cb + 1))" ] || fail "the first counter $ca is ahead of the second $cb by $((ca - cb)), more than the writer's one step"
		pass "Tn.2 a writer that writes a counter to the first volume and then to the second, without pause, during the run: in the two backups, fetched into a scratch folder, the first counter equals the second or is one ahead"
	fi
fi

# ---- Tn.3 ----
# kill_in_freeze LABEL: a set's run whose freeze the hook holds 6 s; the agent killed in it. Sets
# KT (the kill), RT (the agent's start after it), RES (the writer going on) and R3.
kill_in_freeze() {
	R3=$("$BIN" id)
	T0=$(date +%s)
	echo 6000 >"$WORK/hold"
	assign "$R3" "$R3" "$R3" "$R3" - -
	local end=$((SECONDS + 60)) pid
	until jl "$T0" | grep -q "backup run $R3 of set $R3: test hook: the freeze is held"; do
		[ $SECONDS -lt $end ] || fail "$1: the hook did not hold the freeze in 60 s: $(jl "$T0" | tail -3)"
		sleep 0.2
	done
	sleep 1
	pid=$(systemctl show -p MainPID --value nextgen-agent.service)
	[ -n "$pid" ] && [ "$pid" != 0 ] || fail "$1: no agent process"
	KT=$(date +%s.%N)
	kill -KILL "$pid"
	end=$((SECONDS + 30))
	until RES=$(resumed "$KT") && [ -n "$RES" ]; do
		[ $SECONDS -lt $end ] || fail "$1: the writer has not gone on 30 s after the kill"
		sleep 0.2
	done
	end=$((SECONDS + 30))
	until [ "$(systemctl show -p MainPID --value nextgen-agent.service)" != "$pid" ] && [ "$(systemctl show -p MainPID --value nextgen-agent.service)" != 0 ]; do
		[ $SECONDS -lt $end ] || fail "$1: the agent is not started again 30 s after the kill"
		sleep 0.1
	done
	RT=$(systemctl show -p ExecMainStartTimestampMonotonic --value nextgen-agent.service)
	RT=$(awk -v m="$RT" -v up="$(cut -d' ' -f1 /proc/uptime)" -v now="$(date +%s.%N)" 'BEGIN { printf "%.3f", now - up + m / 1e6 }')
	ended "$R3" 90 "$VA" "$VB"
	for v in "$VA" "$VB"; do
		r=$(q run "$SI/report.json" "$R3" "$v")
		[ "$(field "$r" 1)" = failed ] || fail "$1: run $R3 of $v is not reported failed: $r"
		case $(field "$r" 5) in *"was cut"*) ;; *) fail "$1: run $R3 of $v fails with other words: $(field "$r" 5)" ;; esac
	done
	[ "$(snaps)" = 0 ] || fail "$1: a snapshot is left: $(lvs --noheadings -o lv_name "$VG" | grep ngsnap)"
	noorders
	sleep 1
}
if want 3; then
	step "Tn.3 the agent killed between the freeze and the thaw"
	kill_in_freeze "with the unit as installed"
	ga=$(awk -v a="$RES" -v b="$KT" 'BEGIN { printf "%.1f", a - b }')
	jl "$T0" | grep -q "as the agent stopped" || fail "with the unit as installed: no line of the unit's thaw at the agent's stop"
	awk -v a="$RES" -v b="$RT" 'BEGIN { exit !(a < b) }' || fail "with the unit as installed: the writer went on only once the agent had started again: the unit's stop did not thaw"
	note "with the unit as installed: the writer went on $ga s after the kill, before the agent started again, by the unit's thaw at its stop; run reported failed (cut), no snapshot left"
	printf '[Service]\nExecStopPost=\n' >/etc/systemd/system/nextgen-agent.service.d/t2-nostop.conf
	systemctl daemon-reload
	kill_in_freeze "with no thaw at the unit's stop"
	rm -f /etc/systemd/system/nextgen-agent.service.d/t2-nostop.conf
	systemctl daemon-reload
	gb=$(awk -v a="$RES" -v b="$KT" 'BEGIN { printf "%.1f", a - b }')
	gr=$(awk -v a="$RES" -v b="$RT" 'BEGIN { printf "%.1f", a - b }')
	jl "$T0" | grep -q "as the agent stopped" && fail "with the unit's ExecStopPost taken away, a thaw at the stop still ran"
	jl "$T0" | grep -q "was frozen at the agent's start" || fail "with no thaw at the stop: no line of the thaw at the agent's start"
	awk -v a="$RES" -v b="$RT" 'BEGIN { exit !(a >= b) }' || fail "with no thaw at the stop: the writer went on before the agent started"
	awk -v g="$gr" 'BEGIN { exit !(g < 10) }' || fail "with no thaw at the stop: the writer went on $gr s after the agent's start"
	note "with no thaw at the unit's stop: the writer went on $gb s after the kill, $gr s after the agent started again, by its thaw at the start; run reported failed (cut), no snapshot left"
	# The watchdog: the freeze held past 10 s.
	R3w=$("$BIN" id)
	T0=$(date +%s)
	echo 12000 >"$WORK/hold"
	nst=$(stalls)
	assign "$R3w" "$R3w" "$R3w" "$R3w" - -
	ended "$R3w" 120 "$VA" "$VB"
	for v in "$VA" "$VB"; do
		r=$(q run "$SI/report.json" "$R3w" "$v")
		[ "$(field "$r" 1)" = failed ] || fail "the watchdog: run $R3w of $v is not failed: $r"
		case $(field "$r" 5) in *"outlasted its bound"*) ;; *) fail "the watchdog: run $R3w of $v fails with other words: $(field "$r" 5)" ;; esac
	done
	jl "$T0" | grep -q "backup run $R3w of set $R3w: the watchdog thawed every volume" || fail "no line of the watchdog's thaw"
	ws=$(awk -v n="$nst" '$1 == "stall" { i++; if (i > n && $4 > m) m = $4 } END { printf "%.1f", m }' "$WORK/writer.log")
	awk -v s="$ws" 'BEGIN { exit !(s >= 9 && s < 11.5) }' || fail "the watchdog: the writer's longest stall was $ws s, not about 10 s"
	[ "$(snaps)" = 0 ] || fail "the watchdog: a snapshot is left"
	note "the hook held the freeze 12 s: the watchdog thawed both volumes, the writer's longest stall $ws s; both failed, no snapshot left"
	noorders
	sleep 1
	R4=$("$BIN" id)
	T0=$(date +%s)
	assign "$R4" "$R4" "$R4" "$R4" - -
	ended "$R4" 180 "$VA" "$VB"
	[ "$(field "$(q run "$SI/report.json" "$R4" "$VA")" 1)" = "done" ] && [ "$(field "$(q run "$SI/report.json" "$R4" "$VB")" 1)" = "done" ] ||
		fail "the next run is not good: $(q run "$SI/report.json" "$R4" "$VA"); $(q run "$SI/report.json" "$R4" "$VB")"
	noorders
	pass "Tn.3 the agent killed between the freeze and the thaw: the writer goes on within the seconds printed, once the agent is started again; the run is reported failed; no snapshot is left; the next run is good"
	note "the writer went on $ga s after the kill with the unit's thaw at its stop, and $gr s after the agent's start without it; the next run $R4 done"
fi

# ---- Tn.4 ----
if want 4; then
	step "Tn.4 a group with no room for one member's snapshot"
	ext=$(vgs --noheadings --units b --nosuffix -o vg_extent_size "$VG" | tr -d ' ')
	freec=$(vgs --noheadings -o vg_free_count "$VG" | tr -d ' ')
	keep=$((80 * MiB / ext))
	[ "$freec" -gt "$keep" ] || fail "the group has too little free room to cut"
	lvcreate -q -y -n t2filler -l $((freec - keep)) "$VG" >/dev/null || fail "making the filler volume"
	note "the group's free room cut to $((keep * ext / MiB)) MiB by a filler volume; c's snapshot needs 104 MiB, a's 64"
	R5=$("$BIN" id)
	T0=$(date +%s)
	nst=$(stalls)
	assign "$R5" "$R5" - - "$R5" "$R5"
	ended "$R5" 180 "$VA" "$VC"
	lvremove -q -y "$VG/t2filler" >/dev/null || fail "removing the filler volume"
	rc=$(q run "$SI/report.json" "$R5" "$VC") ra=$(q run "$SI/report.json" "$R5" "$VA")
	[ "$(field "$rc" 1)" = failed ] || fail "c is not failed: $rc"
	case $(field "$rc" 5) in "no room for a snapshot: the volume group $VG has "*) ;; *) fail "c fails with other words: $(field "$rc" 5)" ;; esac
	[ "$(field "$ra" 1)" = "done" ] || fail "a is not backed up: $ra"
	jl "$T0" | grep -q "backup run $R5 of set $R5: nothing was frozen" || fail "no line says nothing was frozen: $(jl "$T0" | grep "$R5" | tail -3)"
	jl "$T0" | grep -q "backup run $R5 of set $R5: .* frozen for" && fail "a volume was frozen"
	[ "$(stalls)" = "$nst" ] || fail "the writer stalled during the run: $(tail -1 "$WORK/writer.log")"
	[ "$(snaps)" = 0 ] || fail "a snapshot is left"
	note "c: $(field "$rc" 5)"
	noorders
	pass "Tn.4 a group with no room for one member's snapshot: nothing is frozen, that member fails with the room's words, and the others are backed up"
fi

# ---- Tn.5 ----
if want 5; then
	step "Tn.5 a set's run withdrawn by a hold"
	na=$(tcount t2/a "$WORK/l5a.json") && nb=$(tcount t2/b "$WORK/l5b.json") || fail "listing the target: $(cat "$WORK/l5a.json.err" "$WORK/l5b.json.err" 2>/dev/null)"
	# Withdrawn while frozen: the hook holds the freeze 3 s, and the orders leave the Assign in it.
	R6=$("$BIN" id)
	T0=$(date +%s)
	echo 3000 >"$WORK/hold"
	assign "$R6" "$R6" "$R6" "$R6" - -
	end=$((SECONDS + 60))
	until jl "$T0" | grep -q "backup run $R6 of set $R6: test hook: the freeze is held"; do
		[ $SECONDS -lt $end ] || fail "the hook did not hold the freeze in 60 s"
		sleep 0.2
	done
	HT=$(date +%s.%N)
	noorders
	ended "$R6" 90 "$VA" "$VB"
	for v in "$VA" "$VB"; do
		r=$(q run "$SI/report.json" "$R6" "$v")
		[ "$(field "$r" 1)" = failed ] || fail "withdrawn while frozen: $v is not failed: $r"
		case $(field "$r" 5) in "withdrawn: the run's order left this node's set"*) ;; *) fail "withdrawn while frozen: $v fails with other words: $(field "$r" 5)" ;; esac
	done
	g6=$(awk -v r="$(resumed "$HT")" -v h="$HT" 'BEGIN { if (r == "") print "none"; else printf "%.1f", r - h }')
	[ "$g6" != none ] && awk -v g="$g6" 'BEGIN { exit !(g < 5) }' || fail "withdrawn while frozen: the writer did not go on within 5 s of the withdrawal ($g6)"
	[ "$(snaps)" = 0 ] || fail "withdrawn while frozen: a snapshot is left"
	note "withdrawn while frozen: the writer went on $g6 s after the withdrawal, when the hook's hold ended; both failed: $(field "$(q run "$SI/report.json" "$R6" "$VA")" 5)"
	sleep 1
	# Withdrawn while restic waits on a stopped target.
	R7=$("$BIN" id)
	T0=$(date +%s)
	systemctl kill -s STOP nextgen-t2-rs || fail "stopping the target"
	assign "$R7" "$R7" "$R7" "$R7" - -
	end=$((SECONDS + 60))
	until jl "$T0" | grep -q "backup run $R7 of set $R7: 2 volumes frozen for"; do
		[ $SECONDS -lt $end ] || { systemctl kill -s CONT nextgen-t2-rs; fail "the set's run did not freeze and thaw in 60 s"; }
		sleep 0.2
	done
	sleep 4
	noorders
	ended "$R7" 90 "$VA" "$VB"
	systemctl kill -s CONT nextgen-t2-rs
	for v in "$VA" "$VB"; do
		r=$(q run "$SI/report.json" "$R7" "$v")
		[ "$(field "$r" 1)" = failed ] || fail "withdrawn at the target: $v is not failed: $r"
		case $(field "$r" 5) in "withdrawn: the run's order left this node's set"*) ;; *) fail "withdrawn at the target: $v fails with other words: $(field "$r" 5)" ;; esac
	done
	x0a=$(counter "$VA") x0b=$(tr -d ' \n' <"$ADIR/volumes/$VB/data/counter")
	sleep 1
	x1a=$(counter "$VA") x1b=$(tr -d ' \n' <"$ADIR/volumes/$VB/data/counter")
	[ "$x1a" -gt "$x0a" ] && [ "$x1b" -gt "$x0b" ] || fail "the writer does not go on on both volumes: a $x0a to $x1a, b $x0b to $x1b"
	[ "$(snaps)" = 0 ] || fail "withdrawn at the target: a snapshot is left"
	ma=$(tcount t2/a "$WORK/l5a2.json") && mb=$(tcount t2/b "$WORK/l5b2.json") || fail "listing the target"
	[ "$ma" = "$na" ] && [ "$mb" = "$nb" ] || fail "the target gained a backup: a $na to $ma, b $nb to $mb"
	note "withdrawn while restic waited on the stopped target: a: $(field "$(q run "$SI/report.json" "$R7" "$VA")" 5)"
	note "b: $(field "$(q run "$SI/report.json" "$R7" "$VB")" 5)"
	note "the writer goes on on both volumes; no snapshot left; the target lists $na and $nb backups, as before"
	pass "Tn.5 a set's run withdrawn by a hold: it stops as release 11's does, and every volume is thawed"
fi

systemctl stop nextgen-t2-writer >/dev/null 2>&1
say ""
say "$PASSED passed; the stand-in's folder, the writer's log and the target are in $WORK on the machine"

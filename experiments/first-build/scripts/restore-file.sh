#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029 # A && B || fail on purpose; quoted for the machine
# restore-file.sh: a volume whose workload declares a file can be restored
# (plans/home-in-shadow.d/rfile1.md), on one real node.
#
#   bash scripts/restore-file.sh            every step, in order: 1 2 3 4
#   bash scripts/restore-file.sh 3 4        some of them (2 needs 1 before it, in this run or one before)
#
# It needs, from the environment or experiments/local.env, none of them printed:
#   RFILE_SSH         the node: installed by the pages with a place for volumes and a backup target
#                     declared, as `scripts/shadow.sh setup` leaves it; root through sudo -n
#   RFILE_SSH_CONFIG  optional: the ssh configuration file it is read from
#   RFILE_NEXTGEN     optional: a Linux amd64 nextgen binary used for every command the steps run
#                     in place of the installed one (the server and the agent are not touched); the
#                     break is shown with it
# Without RFILE_SSH it prints SKIP for each line, naming the variable, and exits 0. It refuses a
# node marked live (/etc/nextgen/live), a node with no install, and one with no backup target. It
# installs nothing and never creates, starts, stops or deletes a machine. Everything it declares is
# in the tenant root/rfile, which it empties of workloads and volumes before it declares anything;
# each delete and each restore leaves a 64 MiB copy set aside in the node's volume group.
#
# Each workload runs busybox, prints its declared files' text when it starts and then sleeps. A
# marker is a file .rfile-marker the script writes into a volume's data folder on the node.
#   1  the smallest case: workload rf-one with one declared file (text, mode 0444) and one volume,
#      rf-one; apply --wait; marker M1; `backup now`; marker M2; `volume restore rf-one --from` that
#      backup: exit 0, "restored in", and M1 read back
#   2  rf-one's declared files after step 1's restore, read with `get workload --field files` at the
#      index the hold was written at, the delete's, the declare's and now (after the lift): the same
#      as before the restore, path, mode, user, content (named by its SHA-256) and size, each file's
#      SHA-256 in hex printed; `nextgen files` the same before and after; the workload's instance runs
#      a new generation, and its output holds the file's text
#   3  a backup set of two volumes: rf-app (mounts rf-a, declares a file as base64, mode 0440, user
#      1000) calls rf-db (mounts rf-b, declares no file); `backup now rf-a` takes the set; markers;
#      `volume restore rf-a rf-b --from` that backup: exit 0, one instant, both first markers back,
#      rf-app's files as before at each of the four indexes, and its new generation prints its text
#   4  workload rf-plain with no file and one volume, rf-p: the same cycle as step 1, exit 0, M1 back
#
# What it relies on from nextgen: `apply -f FILE --tenant T --wait`, `get KIND NAME --tenant T
# [--at INDEX] --field F`, `view workload NAME --tenant T --field ready|instance.generation`, `logs
# workload NAME --tenant T --tail N`, `files --tenant T` and its lines "  sha256 HEX N bytes: ...",
# `backup now VOLUME --tenant T --timeout D` and its line "rfile/V: backup ID taken T", `volume
# restore NAME... --from ID --tenant T --timeout D` and its lines "held at index I:", "deleted at
# index I,", "declared again at index I," and "lifted at index I:" and "restored in"; `delete KIND
# NAME --tenant T`; `list KIND --tenant T`; the agent's folder /var/lib/nextgen/agent/volumes/ID/data.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-rfile
STEPS_ALL="1 2 3 4"

# ---- the laptop's half ----
if [ "${RFILE_INSIDE:-0}" != 1 ]; then
	WANT=""
	for a in "$@"; do
		case $a in
		1 | 2 | 3 | 4) WANT="$WANT $a" ;;
		*) say "usage: bash scripts/restore-file.sh [1|2|3|4]..." >&2; exit 2 ;;
		esac
	done
	WANT=${WANT:-$STEPS_ALL}
	if [ -f "$ROOT/../local.env" ]; then
		for v in RFILE_SSH RFILE_SSH_CONFIG RFILE_NEXTGEN; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${RFILE_SSH:-}" ]; then
		for l in $STEPS_ALL; do say "SKIP rfile $l: RFILE_SSH is not set: no node (one installed by the pages with a place for volumes and a backup target)"; done
		exit 0
	fi
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${RFILE_SSH_CONFIG:-}" ] && SSHO=(-F "$RFILE_SSH_CONFIG" "${SSHO[@]}")
	sn() { ssh "${SSHO[@]}" "$RFILE_SSH" "$@"; }
	lfail() { say "FAIL in step \"$1\": $2" >&2; exit 1; }
	case $(sn uname -m 2>/dev/null) in
	x86_64 | amd64) ;;
	*) lfail setup "the node named by RFILE_SSH does not answer, or is not amd64" ;;
	esac
	sn "sudo -n mkdir -p $RD && sudo -n chown \$(id -u) $RD && rm -f $RD/nextgen-given" &&
		sn "cat >$RD/restore-file.sh" <"$0" || lfail setup "copying the script to the node"
	GIVEN=0
	if [ -n "${RFILE_NEXTGEN:-}" ]; then
		[ -f "$RFILE_NEXTGEN" ] || lfail setup "RFILE_NEXTGEN names no file"
		sn "cat >$RD/nextgen-given && chmod 755 $RD/nextgen-given" <"$RFILE_NEXTGEN" || lfail setup "copying RFILE_NEXTGEN to the node"
		GIVEN=1
		say "the nextgen binary RFILE_NEXTGEN names (SHA-256 $(shasum -a 256 "$RFILE_NEXTGEN" | cut -c1-16)) runs every command of the steps; the installed server and agent are not touched"
	fi
	inside() { sn "sudo -n env RFILE_INSIDE=1 RFILE_PHASE=$1 RFILE_GIVEN=$GIVEN bash $RD/restore-file.sh"; }
	inside setup || lfail setup "the node's setup failed, above"
	for s in $WANT; do
		inside "$s" || lfail "$s" "above"
	done
	say ""
	say "rfile: the steps ran: $WANT"
	exit 0
fi

# ---- on the node, as root, one phase ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
cd "$RD" || exit 1
ADIR=/var/lib/nextgen/agent TN=rfile T=root/rfile IMAGE=docker.io/library/busybox:1.37
BIN=/usr/local/bin/nextgen
[ "${RFILE_GIVEN:-0}" = 1 ] && BIN=$RD/nextgen-given
STEP=${RFILE_PHASE:-setup}
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; }
fail() { say "FAIL in step \"$STEP\": $*" >&2; exit 1; }
nx() { OUT=$("$BIN" "$@" 2>&1 </dev/null); CODE=$?; }
unq() { sed 's/^"\(.*\)"$/\1/'; }
vid() { "$BIN" get volume "$1" --tenant $T --field id 2>/dev/null </dev/null | unq; }
vf() { "$BIN" view workload "$1" --tenant $T --field "$2" 2>/dev/null </dev/null; }
live() { "$BIN" list "$1" --tenant $T 2>/dev/null </dev/null | awk '$NF == "live" { print $1 }'; }
# files W [INDEX]: workload W's files as stored, now or at INDEX.
files() { "$BIN" get workload "$1" --tenant $T ${2:+--at "$2"} --field files 2>&1 </dev/null; }
# digests: each file of a files value as "path mode user sha256 size", the SHA-256 in hex read
# from the content's name (lower-case base32 of the digest, no padding).
digests() {
	python3 -I -c '
import base64, json, sys
for f in json.load(sys.stdin) or []:
    c = f.get("content")
    c = c.get("name") if isinstance(c, dict) else c
    h = base64.b32decode(c.upper() + "=" * (-len(c) % 8)).hex() if c else "inline"
    print(f.get("path"), f.get("mode"), f.get("user", "-") if f.get("user") is not None else "-", h, f.get("size"))'
}
mark() { # mark VOLUME VALUE
	local id
	id=$(vid "$1")
	[ -n "$id" ] && [ -d "$ADIR/volumes/$id/data" ] || fail "no data folder for volume $1 (identity ${id:-none})"
	say "$2" >"$ADIR/volumes/$id/data/.rfile-marker" && sync
}
markof() { cat "$ADIR/volumes/$(vid "$1")/data/.rfile-marker" 2>/dev/null; }
apply() { # apply FILE
	nx apply -f "$1" --tenant $T --wait
	[ "$CODE" = 0 ] || fail "apply -f $(basename "$1") exited $CODE: $(say "$OUT" | tail -6)"
}
ready() { # ready WORKLOAD...
	local w end=$((SECONDS + 240))
	for w in "$@"; do
		until [ "$(vf "$w" ready)" = ready ]; do
			[ $SECONDS -lt $end ] || fail "workload $w is not ready: $(vf "$w" ready)"
			sleep 2
		done
	done
}
backup() { # backup VOLUME: backup now, the backup's identifier into BID
	nx backup now "$1" --tenant $T --timeout 10m
	[ "$CODE" = 0 ] || fail "backup now $1 exited $CODE: $(say "$OUT" | tail -5)"
	say "$OUT" >"$RD/now-$1.out"
	BID=$(say "$OUT" | sed -n "s/^\($TN\/\)\{0,1\}$1: backup \([0-9a-f]*\) taken .*/\2/p" | head -1)
	[ -n "$BID" ] || fail "backup now printed no backup of $1: $OUT"
}
restore() { # restore OUTFILE VOLUME...: volume restore to BID, in the foreground; its exit in RC
	local out=$1
	shift
	"$BIN" volume restore "$@" --from "$BID" --tenant $T --timeout 10m >"$out" 2>&1 </dev/null
	RC=$?
}
# indexes OUTFILE: the four indexes a restore printed, as "held deleted declared lifted".
indexes() {
	local h d c l
	h=$(sed -n 's/^held at index \([^ :,]*\): .*/\1/p' "$1" | head -1)
	d=$(sed -n 's/^deleted at index \([^ :,]*\), .*/\1/p' "$1" | head -1)
	c=$(sed -n 's/^declared again at index \([^ :,]*\), .*/\1/p' "$1" | head -1)
	l=$(sed -n 's/^lifted at index \([^ :,]*\): .*/\1/p' "$1" | head -1)
	[ -n "$h" ] && [ -n "$d" ] && [ -n "$c" ] && [ -n "$l" ] || fail "the restore did not print the four indexes (held $h, deleted $d, declared $c, lifted $l): $(tail -5 "$1")"
	say "$h $d $c $l"
}
# samefiles W BEFOREFILE OUTFILE: W's files at the restore's hold, delete and declare, and now,
# each the same as BEFOREFILE.
samefiles() {
	local w=$1 before=$2 i what=(held deleted declared lifted) n=0 got idx
	idx=$(indexes "$3") || exit 1
	for i in $idx now; do
		if [ "$i" = now ]; then got=$(files "$w"); else got=$(files "$w" "$i"); fi
		[ "$got" = "$(cat "$before")" ] || fail "workload $w's files at ${what[$n]:-now} (index $i) are not those before the restore: before $(tr -d '\n' <"$before"), then $(say "$got" | tr -d '\n')"
		n=$((n + 1))
	done
}

case $STEP in
setup)
	[ -f /etc/nextgen/agent.env ] && [ -x /usr/local/bin/nextgen ] || fail "no install on this node: install it by the pages, with a place for volumes (scripts/shadow.sh setup does)"
	"$BIN" get backup_target default --tenant root >/dev/null 2>&1 </dev/null || fail "no backup target is declared on this node (scripts/shadow.sh setup declares one)"
	command -v python3 >/dev/null || fail "no python3 on the node"
	printf 'export const t = tenant("%s", { description: "restore-file.sh: a volume whose workload declares a file is restored" });\n' $TN >"$RD/tenant.ts"
	nx apply -f "$RD/tenant.ts" --tenant root --no-wait
	[ "$CODE" = 0 ] || fail "the tenant $T: $OUT"
	# Empty the tenant of what an earlier run left, workloads first (a mount refuses a volume's delete).
	end=$((SECONDS + 180))
	while [ -n "$(live workload)$(live volume)" ]; do
		for o in $(live workload); do "$BIN" delete workload "$o" --tenant $T >/dev/null 2>&1 </dev/null; done
		[ -z "$(live workload)" ] && for o in $(live volume); do "$BIN" delete volume "$o" --tenant $T >/dev/null 2>&1 </dev/null; done
		[ $SECONDS -lt $end ] || fail "the tenant $T still holds $(live workload) $(live volume) 180 s after the deletes"
		sleep 3
	done
	B=/usr/local/bin/nextgen
	note "the installed binary's SHA-256 $(sha256sum "$B" | cut -c1-16); the binary the steps run $(sha256sum "$BIN" | cut -c1-16); tenant $T empty"
	;;

1)
	step "1 the smallest case: one declared file and one volume, restored"
	cat >"$RD/one.json" <<-EOF
		{"changes":[
		 {"op":"put","kind":"volume","name":"rf-one","fields":{"class":"pinned","size":"64Mi"}},
		 {"op":"put","kind":"workload","name":"rf-one","fields":{"image":"$IMAGE","user":"1000:1000","memory":"64Mi",
		  "command":["sh","-c","cat /etc/rfile/one.txt; exec sleep 2147483647"],
		  "files":[{"path":"/etc/rfile/one.txt","text":"restore-file one: the declared text\\n"}],
		  "mounts":[{"volume":"rf-one","path":"/v"}]}}]}
	EOF
	apply "$RD/one.json"
	ready rf-one
	files rf-one >"$RD/one-files-before"
	"$BIN" files --tenant $T 2>&1 </dev/null | grep '^  sha256 ' >"$RD/one-contents-before"
	vf rf-one instance.generation >"$RD/one-generation-before"
	note "rf-one's files before: $(digests <"$RD/one-files-before" | paste -sd ';' -)"
	M1=rfile-one-$(date +%s)-first
	mark rf-one "$M1"
	backup rf-one
	mark rf-one "rfile-one-$(date +%s)-second"
	t0=$SECONDS
	restore "$RD/one-restore.out" rf-one
	[ "$RC" = 0 ] || fail "volume restore rf-one exited $RC: $(tail -6 "$RD/one-restore.out")"
	grep -q '^restored in ' "$RD/one-restore.out" || fail "the restore printed no \"restored in\": $(tail -5 "$RD/one-restore.out")"
	ready rf-one
	[ "$(markof rf-one)" = "$M1" ] || fail "rf-one holds the marker \"$(markof rf-one)\" after the restore, not the first, $M1"
	note "restore: exit 0 in $((SECONDS - t0)) s; $(grep -m1 '^held at index' "$RD/one-restore.out" | cut -c1-80); $(grep -m1 '^lifted at index' "$RD/one-restore.out" | cut -c1-80)"
	pass "rfile 1 the smallest case: a workload with one declared file and one volume; backup now ${BID:0:8}, the marker changed, volume restore exit 0 and \"restored in\", the first marker back"
	;;

2)
	step "2 the declared files after the restore are those before, by digest, and the instance reads the text"
	[ -s "$RD/one-restore.out" ] && grep -q '^restored in ' "$RD/one-restore.out" || fail "step 1 has not run"
	samefiles rf-one "$RD/one-files-before" "$RD/one-restore.out"
	"$BIN" files --tenant $T 2>&1 </dev/null | grep '^  sha256 ' >"$RD/one-contents-after"
	cmp -s "$RD/one-contents-before" "$RD/one-contents-after" || fail "nextgen files is not the same after the restore: before $(cat "$RD/one-contents-before"), after $(cat "$RD/one-contents-after")"
	G1=$(cat "$RD/one-generation-before") G2=$(vf rf-one instance.generation)
	[ -n "$G2" ] && [ "$G2" != "$G1" ] || fail "rf-one's instance runs generation ${G2:-none}, the one from before the restore ($G1)"
	end=$((SECONDS + 60))
	until "$BIN" logs workload rf-one --tenant $T --tail 5 2>&1 </dev/null | grep -q 'restore-file one: the declared text'; do
		[ $SECONDS -lt $end ] || fail "rf-one's new generation has not printed its file's text: $("$BIN" logs workload rf-one --tenant $T --tail 5 2>&1 </dev/null | tr '\n' ' ')"
		sleep 2
	done
	note "files at held, deleted, declared, now (indexes $(indexes "$RD/one-restore.out")): $(digests <"$RD/one-files-before" | paste -sd ';' -)"
	note "nextgen files, before and after: $(sed 's/^ *//' "$RD/one-contents-after" | cut -c1-140)"
	pass "rfile 2 rf-one's declared files at the hold, the delete, the declare and after the lift are those before the restore: path, mode, user, content by SHA-256 ($(digests <"$RD/one-files-before" | awk '{ print substr($4, 1, 12) }' | paste -sd ' ' -)) and size; nextgen files the same; its instance's new generation ($G1 to $G2) printed the file's text"
	;;

3)
	step "3 a backup set of two volumes, one workload of the set declaring a file"
	B64=$(printf 'restore-file set: the declared bytes\nsecond line\n' | base64 -w0)
	cat >"$RD/set.json" <<-EOF
		{"changes":[
		 {"op":"put","kind":"volume","name":"rf-a","fields":{"class":"pinned","size":"64Mi"}},
		 {"op":"put","kind":"volume","name":"rf-b","fields":{"class":"pinned","size":"64Mi"}},
		 {"op":"put","kind":"workload","name":"rf-db","fields":{"image":"$IMAGE","user":"1000:1000","memory":"64Mi",
		  "command":["sh","-c","exec sleep 2147483647"],
		  "mounts":[{"volume":"rf-b","path":"/v"}]}},
		 {"op":"put","kind":"workload","name":"rf-app","fields":{"image":"$IMAGE","user":"1000:1000","memory":"64Mi",
		  "command":["sh","-c","cat /etc/rfile/set.txt; exec sleep 2147483647"],
		  "files":[{"path":"/etc/rfile/set.txt","base64":"$B64","mode":"0440","user":1000}],
		  "calls":["rf-db"],
		  "mounts":[{"volume":"rf-a","path":"/v"}]}}]}
	EOF
	apply "$RD/set.json"
	ready rf-app rf-db
	files rf-app >"$RD/set-files-before"
	files rf-db >"$RD/set-dbfiles-before"
	vf rf-app instance.generation >"$RD/set-generation-before"
	note "rf-app's files before: $(digests <"$RD/set-files-before" | paste -sd ';' -); rf-db's: $(tr -d '\n' <"$RD/set-dbfiles-before")"
	MA=rfile-a-$(date +%s)-first MB=rfile-b-$(date +%s)-first
	mark rf-a "$MA"
	mark rf-b "$MB"
	backup rf-a
	SETL=$(sed -n 's/^its backup set: \(.*\), on node .*/\1/p' "$RD/now-rf-a.out" | head -1)
	case "$SETL" in *rf-a* | *rf-b*) ;; *) fail "backup now rf-a names no backup set of rf-a and rf-b: $(cat "$RD/now-rf-a.out")" ;; esac
	case "$SETL" in *rf-b*) ;; *) fail "rf-a's backup set does not hold rf-b: $SETL" ;; esac
	mark rf-a "rfile-a-$(date +%s)-second"
	mark rf-b "rfile-b-$(date +%s)-second"
	t0=$SECONDS
	restore "$RD/set-restore.out" rf-a rf-b
	[ "$RC" = 0 ] || fail "volume restore rf-a rf-b exited $RC: $(tail -6 "$RD/set-restore.out")"
	grep -q '^restored in ' "$RD/set-restore.out" || fail "the restore printed no \"restored in\": $(tail -5 "$RD/set-restore.out")"
	ready rf-app rf-db
	[ "$(markof rf-a)" = "$MA" ] && [ "$(markof rf-b)" = "$MB" ] || fail "after the restore rf-a holds \"$(markof rf-a)\" and rf-b \"$(markof rf-b)\", not the first markers $MA and $MB"
	samefiles rf-app "$RD/set-files-before" "$RD/set-restore.out"
	[ "$(files rf-db)" = "$(cat "$RD/set-dbfiles-before")" ] || fail "rf-db's files changed: $(files rf-db)"
	G1=$(cat "$RD/set-generation-before") G2=$(vf rf-app instance.generation)
	[ -n "$G2" ] && [ "$G2" != "$G1" ] || fail "rf-app's instance runs generation ${G2:-none}, the one from before the restore ($G1)"
	end=$((SECONDS + 60))
	until "$BIN" logs workload rf-app --tenant $T --tail 5 2>&1 </dev/null | grep -q 'restore-file set: the declared bytes'; do
		[ $SECONDS -lt $end ] || fail "rf-app's new generation has not printed its file's text: $("$BIN" logs workload rf-app --tenant $T --tail 5 2>&1 </dev/null | tr '\n' ' ')"
		sleep 2
	done
	inst=$(grep -c 'one instant' "$RD/set-restore.out")
	note "restore: exit 0 in $((SECONDS - t0)) s; the set: $SETL; lines that say one instant: $inst; files at held, deleted, declared, now (indexes $(indexes "$RD/set-restore.out")): $(digests <"$RD/set-files-before" | paste -sd ';' -)"
	pass "rfile 3 a backup set of two volumes ($SETL), rf-app declaring a file: backup now ${BID:0:8} took the set, volume restore of both exit 0, both first markers back, rf-app's files at the hold, the delete, the declare and after the lift those before, rf-db's unchanged, and rf-app's new generation ($G1 to $G2) printed the file's text"
	;;

4)
	step "4 a workload with no file restores as before"
	cat >"$RD/plain.json" <<-EOF
		{"changes":[
		 {"op":"put","kind":"volume","name":"rf-p","fields":{"class":"pinned","size":"64Mi"}},
		 {"op":"put","kind":"workload","name":"rf-plain","fields":{"image":"$IMAGE","user":"1000:1000","memory":"64Mi",
		  "command":["sh","-c","exec sleep 2147483647"],
		  "mounts":[{"volume":"rf-p","path":"/v"}]}}]}
	EOF
	apply "$RD/plain.json"
	ready rf-plain
	files rf-plain >"$RD/plain-files-before"
	M1=rfile-p-$(date +%s)-first
	mark rf-p "$M1"
	backup rf-p
	mark rf-p "rfile-p-$(date +%s)-second"
	t0=$SECONDS
	restore "$RD/plain-restore.out" rf-p
	[ "$RC" = 0 ] || fail "volume restore rf-p exited $RC: $(tail -6 "$RD/plain-restore.out")"
	grep -q '^restored in ' "$RD/plain-restore.out" || fail "the restore printed no \"restored in\""
	ready rf-plain
	[ "$(markof rf-p)" = "$M1" ] || fail "rf-p holds \"$(markof rf-p)\" after the restore, not the first marker $M1"
	[ "$(files rf-plain)" = "$(cat "$RD/plain-files-before")" ] || fail "rf-plain's files changed: $(files rf-plain)"
	note "restore: exit 0 in $((SECONDS - t0)) s; rf-plain's files before and after: $(tr -d '\n' <"$RD/plain-files-before")"
	pass "rfile 4 a workload with no file: backup now ${BID:0:8}, the marker changed, volume restore exit 0, the first marker back, its files (none) the same"
	;;

*) fail "no phase $STEP" ;;
esac

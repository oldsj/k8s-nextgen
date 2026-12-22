#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2029 # A && B || fail on purpose; quoted for the machine
# restore-room.sh: a restore with no room says so, and the copies set aside are listed and
# removed by one command (plans/home-in-shadow.d/room1.md), on one real node.
#
#   bash scripts/restore-room.sh            every step, in order: 1 23 4 5
#   bash scripts/restore-room.sh 4          some of them (1 and 23 need the steps before them)
#
# It needs, from the environment or experiments/local.env, none of them printed:
#   ROOM_SSH         the node: a fresh Ubuntu 24.04 amd64 machine, 2 CPUs, 2 GiB, a 20 GiB system
#                    disk and an empty second disk of 8 GiB; root through sudo -n
#   ROOM_SSH_CONFIG  optional: the ssh configuration file it is read from
#   ROOM_DISK        optional: the node's empty data disk for install --data (default /dev/sdb)
#   ROOM_BUNDLE      optional: a bundle built already (scripts/first/bundle.sh); without it the
#                    script builds one from this tree
# Without ROOM_SSH it prints SKIP for each line, naming the variable, and exits 0. It refuses a
# node marked live (/etc/nextgen/live) and an install it did not make. It never creates, starts,
# stops or deletes a machine: give the node back by deleting it.
#
# The backup target is the smallest thing that gives real backups: restic's rest-server, pinned
# by SHA-256, on the node's loopback with TLS and a generated password, declared by a changeset
# as scripts/raise-rehearsal.sh declares it (`backup target set` refuses a target on the node
# itself, rightly for a real install). Its data lies on the system disk, outside the volume group.
#
# The volume room-data is sized so the group holds three copies of it and not four: with the
# live volume and two copies set aside, a third restore finds no room.
#
#   setup  install by the pages: `install`, then `install --data DISK`; the target on loopback;
#          room-data (pinned, a quarter of the group and 64 MiB, in 4 MiB) and a workload that
#          mounts it; a file of random bytes written into it (B1) and `backup now`; the file then
#          overwritten (B2). A later run on the same node puts the bundle's binary in place of the
#          installed one and restarts the server and the agent (not install's path)
#   1      two restores of room-data to that backup each leave a copy set aside: `volume aside
#          list` names both, each with its size, the volume and tenant it was and when it was set
#          aside, and the group's free room as vgs reads it
#   2      the file overwritten again (B2); a third restore, in the background, finds no room:
#          within 30 s of "declared again" it prints the node's words, with both figures, and the
#          commands that free room, once
#   3      `volume aside remove --plan` of the oldest copy, and `--older-than 1s --plan`, remove
#          nothing (lvs the same); `volume aside remove` of the oldest prints it and the room now
#          free, and removes it alone; the waiting restore then finishes with no other command
#   4      on scratch made for the test only (volume room-scratch, 64 MiB, and its workload):
#          `volume aside remove` of the live volume's logical volume ngv-ID (open), of a logical
#          volume the script makes by hand as ngv-aside-ID with that live volume's identity, and
#          of an ngv-aside- name not on the node: each exits 2 with its reason and lvs is the same
#          after each. The script then removes its own hand-made logical volume, if it is there
#   5      the restored file's SHA-256 is B1's, the backup's, and not B2's, which it held before
#          the third restore; the two later copies are still set aside
#
# What it relies on from nextgen: `install`, `install --data`, `secret set`, `apply -f FILE`,
# `get volume NAME --field id`, `view workload NAME --field ready`, `backup now VOLUME --tenant T
# --timeout D` and its line "home/V: backup ID taken T", `volume restore NAME --from ID --tenant
# T --timeout D` and its lines "set aside, never deleted: ... as logical volume ngv-aside-ID",
# "declared again at index", "  waiting for each volume to be made from its backup: node N has no
# room to make volume ..." and "restored in"; `volume aside list` and `volume aside remove NAME...
# [--plan] | --older-than D [--plan]` and their lines; the agent's words "no room to make it: the
# volume group G has F MiB free, and the volume needs N MiB"; the agent's dir
# /var/lib/nextgen/agent/volumes/ID/data; agent.env's NEXTGEN_VOLUME_GROUP.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
RD=/var/tmp/nextgen-room
STEPS_ALL="1 23 4 5"
LINES="1 2 3 4 5"

# ---- the laptop's half ----
if [ "${ROOM_INSIDE:-0}" != 1 ]; then
	WANT=""
	for a in "$@"; do
		case $a in
		1 | 23 | 4 | 5) WANT="$WANT $a" ;;
		*) say "usage: bash scripts/restore-room.sh [1|23|4|5]..." >&2; exit 2 ;;
		esac
	done
	WANT=${WANT:-$STEPS_ALL}
	if [ -f "$ROOT/../local.env" ]; then
		for v in ROOM_SSH ROOM_SSH_CONFIG ROOM_DISK ROOM_BUNDLE; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${ROOM_SSH:-}" ]; then
		for l in $LINES; do say "SKIP room $l: ROOM_SSH is not set: no node (a fresh machine with an empty data disk)"; done
		exit 0
	fi
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${ROOM_SSH_CONFIG:-}" ] && SSHO=(-F "$ROOM_SSH_CONFIG" "${SSHO[@]}")
	sn() { ssh "${SSHO[@]}" "$ROOM_SSH" "$@"; }
	lfail() { say "FAIL in step \"$1\": $2" >&2; [ -n "${W:-}" ] && rm -rf "$W"; exit 1; }
	case $(sn uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	*) lfail setup "the node named by ROOM_SSH does not answer, or is not amd64" ;;
	esac
	W=$(mktemp -d "${TMPDIR:-/tmp}/restore-room.XXXXXX")
	if [ -n "${ROOM_BUNDLE:-}" ]; then
		BUNDLE=$ROOM_BUNDLE
		[ -f "$BUNDLE" ] || lfail setup "ROOM_BUNDLE names no file"
	else
		BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --arch "$ARCH" --out "$W" 2>"$W/bundle.err" | tail -1)
		[ -f "$BUNDLE" ] || lfail setup "scripts/first/bundle.sh: $(tail -3 "$W/bundle.err")"
	fi
	sn "sudo -n mkdir -p $RD && sudo -n chown \$(id -u) $RD && rm -rf $RD/nextgen $RD/b.tar.gz" &&
		sn "cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" &&
		sn "cat >$RD/restore-room.sh" <"$0" || lfail setup "copying to the node"
	say "bundle $(basename "$BUNDLE") copied to the node named by ROOM_SSH"
	inside() { sn "sudo -n env ROOM_INSIDE=1 ROOM_PHASE=$1 ROOM_DISK=${ROOM_DISK:-/dev/sdb} bash $RD/restore-room.sh"; }
	inside setup || lfail setup "the node's setup failed, above"
	for s in $WANT; do
		inside "$s" || lfail "$s" "above"
	done
	rm -rf "$W"
	say ""
	say "room: the steps ran: $WANT"
	exit 0
fi

# ---- on the node, as root, one phase ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
cd "$RD" || exit 1
B=$RD/nextgen ADIR=/var/lib/nextgen/agent BIN=/usr/local/bin/nextgen T=root/home
STEP=${ROOM_PHASE:-setup}
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; }
fail() { say "FAIL in step \"$STEP\": $*" >&2; exit 1; }
nx() { OUT=$("$BIN" "$@" 2>&1 </dev/null); CODE=$?; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
unq() { sed 's/^"\(.*\)"$/\1/'; }
vid() { "$BIN" get volume "$1" --tenant home --field id 2>/dev/null </dev/null | unq; }
vf() { "$BIN" view workload "$1" --tenant $T --field "$2" 2>/dev/null </dev/null; }
VG=$(sed -n 's/^NEXTGEN_VOLUME_GROUP=//p' /etc/nextgen/agent.env 2>/dev/null | tail -1 | tr -d '"')
# lvsnow: every logical volume of the group, with its size in MiB, one a line, sorted.
lvsnow() { lvs --noheadings --units m --nosuffix -o lv_name,lv_size "$VG" 2>/dev/null | awk '{ print $1, int($2) }' | sort; }
vgmib() { vgs --noheadings --units m --nosuffix -o "$1" "$VG" | awk '{ print int($1) }'; } # vgmib vg_free|vg_size
datadir() { say "$ADIR/volumes/$(vid room-data)/data"; }
waitready() { # waitready WORKLOAD SECS
	local end=$((SECONDS + $2))
	until [ "$(vf "$1" ready)" = ready ]; do
		[ $SECONDS -lt $end ] || fail "workload $1 is not ready $2 s after the apply: $(vf "$1" ready)"
		sleep 3
	done
}
# restore OUTFILE: volume restore of room-data to the backup with B1, in the foreground.
restore() {
	"$BIN" volume restore room-data --from "$(cat "$RD/backup-id")" --tenant $T --timeout 10m >"$1" 2>&1 </dev/null
}

case $STEP in
setup)
	step "setup: the install by the pages, a target on loopback, room-data and its backup"
	[ -x "$B/install" ] || fail "no unpacked bundle in $B"
	if [ ! -f /etc/nextgen/agent.env ]; then
		"$B/install" >"$RD/install.out" 2>&1 || fail "install: $(tail -5 "$RD/install.out")"
		note "$(grep -m1 '^install: done' "$RD/install.out" | cut -c1-120)"
		"$B/install" --data "${ROOM_DISK:-/dev/sdb}" >"$RD/install-data.out" 2>&1 || fail "install --data: $(tail -5 "$RD/install-data.out")"
		touch "$RD/installed-by-room"
		note "$(grep -m1 'data:' "$RD/install-data.out" | sed 's/^ *//' | cut -c1-140)"
	elif [ -f "$RD/installed-by-room" ]; then
		install -m 755 "$B/bin/nextgen" "$BIN.new" && mv -f "$BIN.new" "$BIN" || fail "putting the binary in place"
		systemctl restart nextgen-server.service nextgen-agent.service || fail "restarting the server and the agent"
		end=$((SECONDS + 60))
		until "$BIN" status >/dev/null 2>&1; do [ $SECONDS -lt $end ] || fail "the server does not answer 60 s after its restart"; sleep 1; done
		note "the bundle's binary put in place of the installed one, and the server and the agent restarted (not install's path)"
	else
		fail "this machine holds an installation this script did not make"
	fi
	VG=$(sed -n 's/^NEXTGEN_VOLUME_GROUP=//p' /etc/nextgen/agent.env | tail -1 | tr -d '"')
	[ -n "$VG" ] && vgs "$VG" >/dev/null 2>&1 || fail "agent.env names no volume group that vgs reads"
	note "release $(sed -n 's/^release //p' "$B/RELEASE"), commit $(sed -n 's/^commit //p' "$B/RELEASE" | cut -c1-12); the binary's SHA-256 $(sha256sum "$BIN" | cut -c1-16); kernel $(uname -r); volume group $VG, $(vgmib vg_size) MiB"
	if ! "$BIN" get backup_target default --tenant root >/dev/null 2>&1 </dev/null; then
		RS_VER=0.15.0 RS_SHA=822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007 RS_PORT=18443
		TD=/var/tmp/room-target
		mkdir -m 700 $TD && mkdir -m 700 $TD/data || fail "making $TD"
		curl -fsSL -o $TD/rs.tgz "https://github.com/restic/rest-server/releases/download/v$RS_VER/rest-server_${RS_VER}_linux_amd64.tar.gz" || fail "downloading rest-server"
		[ "$(sha256sum $TD/rs.tgz | cut -d' ' -f1)" = "$RS_SHA" ] || fail "rest-server's tarball does not have the pinned SHA-256"
		tar -xzf $TD/rs.tgz -C $TD && install -m 755 "$TD/rest-server_${RS_VER}_linux_amd64/rest-server" $TD/rest-server && rm -rf $TD/rs.tgz $TD/rest-server_* || fail "unpacking rest-server"
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=room-target -addext subjectAltName=IP:127.0.0.1 -keyout $TD/rs.key -out $TD/rs.crt >/dev/null 2>&1 || fail "the target's certificate"
		U=room P=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
		printf '%s:{SHA}%s\n' $U "$(printf %s "$P" | openssl dgst -binary -sha1 | base64)" >$TD/htpasswd
		printf '[Unit]\nDescription=the restore-room script'"'"'s backup target\n[Service]\nExecStart=%s/rest-server --listen 127.0.0.1:%s --path %s/data --append-only --private-repos --htpasswd-file %s/htpasswd --tls --tls-cert %s/rs.crt --tls-key %s/rs.key\n' \
			$TD $RS_PORT $TD $TD $TD $TD >/etc/systemd/system/room-target.service
		systemctl daemon-reload && systemctl start room-target || fail "starting the target"
		(umask 077; printf %s $U >$TD/u; printf %s "$P" >$TD/p)
		nx secret set backup-target "username=@$TD/u" "password=@$TD/p" --tenant root
		rm -f $TD/u $TD/p
		[ "$CODE" = 0 ] || fail "secret set backup-target: $OUT"
		python3 -I -c 'import json, sys; print(json.dumps({"changes": [{"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": sys.argv[1], "credential": "backup-target", "ca": open(sys.argv[2]).read()}}]}))' \
			"https://127.0.0.1:$RS_PORT/$U" $TD/rs.crt >$TD/target.json
		nx apply -f $TD/target.json --tenant root
		[ "$CODE" = 0 ] || fail "applying the backup target: $OUT"
		note "a backup target on the node's loopback: rest-server $RS_VER, append-only, TLS, a generated password; $(say "$OUT" | grep -m1 'committed at index')"
	fi
	if [ ! -s "$RD/backup-id" ]; then
		# room-data holds a quarter of the group and 64 MiB, in whole 4 MiB extents: three copies
		# fit and the fourth does not.
		G=$(vgmib vg_size)
		S=$(((G / 4 + 64 + 3) / 4 * 4))
		[ $((3 * S)) -le "$(vgmib vg_free)" ] && [ $((4 * S)) -gt "$G" ] || fail "a volume of $S MiB does not give three copies and not four in $G MiB with $(vgmib vg_free) MiB free"
		printf '{"changes":[{"op":"put","kind":"volume","name":"room-data","fields":{"class":"pinned","size":"%sMi"}},{"op":"put","kind":"workload","name":"room","fields":{"image":"docker.io/library/busybox:1.37","user":"1000:1000","command":["sleep","1000000"],"memory":"64Mi","mounts":[{"volume":"room-data","path":"/data"}]}}]}\n' "$S" >"$RD/room.json"
		nx apply -f "$RD/room.json" --tenant $T
		[ "$CODE" = 0 ] || fail "applying room-data and its workload: $OUT"
		waitready room 300
		D=$(datadir)
		[ -d "$D" ] || fail "no data folder for room-data at $D"
		head -c 65536 /dev/urandom >"$D/room-stamp" && sync
		sha256sum <"$D/room-stamp" | cut -d' ' -f1 >"$RD/b1.sha"
		nx backup now room-data --tenant $T --timeout 10m
		[ "$CODE" = 0 ] || fail "backup now room-data exited $CODE: $(say "$OUT" | tail -5)"
		say "$OUT" | sed -n 's/^home\/room-data: backup \([0-9a-f]*\) taken .*/\1/p' | head -1 >"$RD/backup-id"
		[ -s "$RD/backup-id" ] || fail "backup now printed no backup of room-data: $OUT"
		head -c 65536 /dev/urandom >"$D/room-stamp" && sync
		sha256sum <"$D/room-stamp" | cut -d' ' -f1 >"$RD/b2.sha"
		lvsnow >"$RD/lvs-0"
		note "room-data, $S MiB, volume $(vid room-data); a file of 64 KiB written (B1, $(cut -c1-12 "$RD/b1.sha")), backed up as $(cut -c1-12 "$RD/backup-id"), then overwritten (B2, $(cut -c1-12 "$RD/b2.sha"))"
	fi
	;;

1)
	step "1 two restores leave two copies set aside, and volume aside list names them"
	[ -s "$RD/backup-id" ] || fail "no backup recorded by the setup"
	S=$(sed -n 's/.*"size":"\([0-9]*\)Mi".*/\1/p' "$RD/room.json")
	for n in 1 2; do
		t0=$SECONDS old=$(vid room-data)
		[ -n "$old" ] || fail "no identity for room-data before restore $n"
		restore "$RD/r$n.out" || fail "restore $n exited $?: $(tail -8 "$RD/r$n.out")"
		grep -q '^restored in ' "$RD/r$n.out" || fail "restore $n printed no \"restored in\": $(tail -5 "$RD/r$n.out")"
		grep -q "as logical volume ngv-aside-$old" "$RD/r$n.out" || fail "restore $n does not say it set aside ngv-aside-$old: $(tail -5 "$RD/r$n.out")"
		say "ngv-aside-$old" >"$RD/aside$n"
		note "restore $n: $((SECONDS - t0)) s; set aside $(cat "$RD/aside$n")"
	done
	tail -3 "$RD/r2.out" | sed 's/^/   restore 2: /' | cut -c1-260
	grep -q 'nextgen volume aside list' "$RD/r2.out" && grep -q 'nextgen volume aside remove' "$RD/r2.out" || fail "the restore's last lines do not name volume aside list and remove"
	grep -q 'lvremove' "$RD/r2.out" && fail "the restore's lines still name lvremove"
	nx volume aside list
	say "$OUT" >"$RD/list-1.out"
	[ "$CODE" = 0 ] || fail "volume aside list exited $CODE: $OUT"
	say "$OUT" | sed 's/^/   | /' | cut -c1-260
	for n in 1 2; do
		a=$(cat "$RD/aside$n")
		l=$(say "$OUT" | grep -F "  $VG/$a: ")
		[ -n "$l" ] || fail "volume aside list does not name $a"
		case $l in *": $S MiB; volume room-data of tenant "*"; set aside 20"*" ago)") ;; *) fail "volume aside list's line for $a lacks its size $S MiB, the volume room-data and its tenant, or when it was set aside: $l" ;; esac
		lvs "$VG/$a" >/dev/null 2>&1 || fail "lvs does not list $a"
	done
	[ "$(say "$OUT" | grep -c "^  $VG/ngv-aside-")" = 2 ] || fail "volume aside list names $(say "$OUT" | grep -c "^  $VG/ngv-aside-") copies, want 2"
	need "free room in volume group $VG: $(vgmib vg_free) MiB of $(vgmib vg_size) MiB" "volume aside list's room"
	# oldest first: the first restore's copy is listed first
	first=$(say "$OUT" | grep -m1 "^  $VG/ngv-aside-" | sed 's/^  [^/]*\/\([^:]*\):.*/\1/')
	[ "$first" = "$(cat "$RD/aside1")" ] || fail "the oldest copy is listed second: first $first, want $(cat "$RD/aside1")"
	pass "room 1 two restores left two copies set aside, and volume aside list names both, oldest first, each with its size ($S MiB), the volume and tenant it was and when it was set aside, and the group's free room as vgs reads it ($(vgmib vg_free) MiB)"
	;;

23)
	step "2 a restore with no room says so"
	[ -s "$RD/aside2" ] || fail "step 1 has not run"
	D=$(datadir)
	head -c 65536 /dev/urandom >"$D/room-stamp" && sync
	sha256sum <"$D/room-stamp" | cut -d' ' -f1 >"$RD/b2.sha"
	note "the file in room-data overwritten (B2, $(cut -c1-12 "$RD/b2.sha")); free $(vgmib vg_free) MiB, the volume needs $(sed -n 's/.*"size":"\([0-9]*\)Mi".*/\1/p' "$RD/room.json") MiB"
	OLDID=$(vid room-data)
	: >"$RD/r3.out"
	"$BIN" volume restore room-data --from "$(cat "$RD/backup-id")" --tenant $T --timeout 15m >"$RD/r3.out" 2>&1 </dev/null &
	R3=$!
	t0=$SECONDS tdecl="" troom=""
	while [ $((SECONDS - t0)) -lt 300 ]; do
		[ -z "$tdecl" ] && grep -q '^declared again at index ' "$RD/r3.out" && tdecl=$SECONDS
		[ -n "$tdecl" ] && grep -q 'has no room to make volume room-data' "$RD/r3.out" && { troom=$SECONDS; break; }
		kill -0 $R3 2>/dev/null || fail "the third restore ended before it said there is no room: $(tail -8 "$RD/r3.out")"
		[ -n "$tdecl" ] && [ $((SECONDS - tdecl)) -gt 60 ] && break
		sleep 1
	done
	[ -n "$tdecl" ] || fail "the third restore did not declare room-data again in 300 s: $(tail -5 "$RD/r3.out")"
	[ -n "$troom" ] || fail "the third restore did not say the node has no room within 60 s of declaring again: $(tail -5 "$RD/r3.out")"
	l=$(grep -m1 'has no room to make volume room-data' "$RD/r3.out")
	say "   restore 3: ${l#  }" | cut -c1-600
	[ $((troom - tdecl)) -le 30 ] || fail "the restore said there is no room $((troom - tdecl)) s after declaring again, more than 30 s"
	case $l in *"The node said: no room to make it: the volume group $VG has "*" MiB free, and the volume needs "*" MiB"*) ;; *) fail "the line lacks the node's words with the two figures: $l" ;; esac
	case $l in *'`nextgen volume aside list`'*'`nextgen volume aside remove NAME`'*) ;; *) fail "the line lacks the commands that free room: $l" ;; esac
	kill -0 $R3 2>/dev/null || fail "the third restore is not waiting"
	pass "room 2 a restore with no room printed the node's words, $((troom - tdecl)) s after declaring again (within 30 s), with the group's free room and the volume's size, and the commands that free room"

	step "3 volume aside remove --plan removes nothing; remove of the oldest frees room, and the restore finishes"
	A1=$(cat "$RD/aside1")
	lvsnow >"$RD/lvs-a"
	nx volume aside list
	[ "$(say "$OUT" | grep -c "^  $VG/ngv-aside-")" = 3 ] || fail "volume aside list names $(say "$OUT" | grep -c "^  $VG/ngv-aside-") copies while the third restore waits, want 3: $OUT"
	grep -qx "ngv-aside-$OLDID [0-9]*" "$RD/lvs-a" || fail "the volume the third restore replaced ($OLDID) is not set aside"
	nx volume aside remove "$A1" --plan
	[ "$CODE" = 0 ] || fail "remove --plan exited $CODE: $OUT"
	need "would remove $VG/$A1: " "remove --plan"
	need "nothing was removed: this is the plan (--plan)" "remove --plan"
	lvsnow | cmp -s - "$RD/lvs-a" || fail "remove --plan changed the logical volumes: $(lvsnow | diff "$RD/lvs-a" - | tail -4)"
	note "remove $A1 --plan: $(say "$OUT" | tail -2 | head -1)"
	nx volume aside remove --older-than 1s --plan
	[ "$CODE" = 0 ] || fail "remove --older-than 1s --plan exited $CODE: $OUT"
	[ "$(say "$OUT" | grep -c '^would remove ')" = 3 ] || fail "remove --older-than 1s --plan would remove $(say "$OUT" | grep -c '^would remove ') copies, want 3: $OUT"
	lvsnow | cmp -s - "$RD/lvs-a" || fail "remove --older-than --plan changed the logical volumes"
	note "remove --older-than 1s --plan: would remove 3 copies, and removed nothing (lvs the same)"
	r0=$(sed -n 's/.*the volume group [^ ]* has \([0-9]*\) MiB free.*/\1/p' "$RD/r3.out" | head -1)
	nx volume aside remove "$A1"
	[ "$CODE" = 0 ] || fail "remove $A1 exited $CODE: $OUT"
	tremove=$SECONDS
	say "$OUT" | sed 's/^/   | /' | cut -c1-240
	need "removed $VG/$A1: " "remove"
	need "free room in volume group $VG now: " "remove"
	lvsnow >"$RD/lvs-b"
	gone=$(comm -23 <(cut -d' ' -f1 "$RD/lvs-a") <(cut -d' ' -f1 "$RD/lvs-b") | tr '\n' ' ')
	[ "$gone" = "$A1 " ] || fail "the removal took \"$gone\", want $A1 alone"
	end=$((SECONDS + 300))
	while kill -0 $R3 2>/dev/null; do
		[ $SECONDS -lt $end ] || fail "the third restore did not finish 300 s after the copy was removed: $(tail -5 "$RD/r3.out")"
		sleep 1
	done
	wait $R3
	rc=$?
	[ "$rc" = 0 ] || fail "the third restore exited $rc: $(tail -8 "$RD/r3.out")"
	grep -q '^restored in ' "$RD/r3.out" || fail "the third restore printed no \"restored in\""
	nroom=$(grep -c 'has no room to make volume room-data' "$RD/r3.out")
	note "the third restore: $(grep -m1 '^restored in ' "$RD/r3.out"), $((SECONDS - tremove)) s after the removal; it printed the room line $nroom time(s); the node said $r0 MiB free"
	pass "room 3 remove --plan, and --older-than 1s --plan, removed nothing; remove of the oldest copy removed it alone and printed the room now free; the waiting restore finished $((SECONDS - tremove)) s later with no other command"
	;;

4)
	step "4 volume aside remove refuses what is not a copy set aside, on scratch made for the test"
	printf '{"changes":[{"op":"put","kind":"volume","name":"room-scratch","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"room-scratch","fields":{"image":"docker.io/library/busybox:1.37","user":"1000:1000","command":["sleep","1000000"],"memory":"64Mi","mounts":[{"volume":"room-scratch","path":"/data"}]}}]}\n' >"$RD/scratch.json"
	nx apply -f "$RD/scratch.json" --tenant $T
	[ "$CODE" = 0 ] || fail "applying the scratch volume: $OUT"
	waitready room-scratch 300
	SID=$(vid room-scratch)
	[ -n "$SID" ] || fail "no identity for room-scratch"
	[ "$(lvs --noheadings -o lv_attr "$VG/ngv-$SID" 2>/dev/null | tr -d ' ' | cut -c6)" = o ] || fail "the scratch volume's logical volume ngv-$SID is not open"
	bad=""
	# tryremove WHAT NAME WORDS: remove NAME must exit 2, print WORDS and "nothing was removed",
	# and leave lvs as it was.
	tryremove() {
		local before
		before=$(lvsnow)
		nx volume aside remove "$2"
		if [ "$CODE" != 2 ] || ! has "refused: $2: " || ! has "$3" || ! has "nothing was removed"; then
			bad="$bad; $1: exit $CODE: $(say "$OUT" | tr '\n' ' ' | cut -c1-300)"
		fi
		[ "$(lvsnow)" = "$before" ] || bad="$bad; $1: lvs changed: $(diff <(say "$before") <(lvsnow) | grep '^[<>]' | tr '\n' ' ')"
		note "$1: exit $CODE: $(say "$OUT" | head -1 | cut -c1-220)"
	}
	tryremove "the live volume's logical volume" "ngv-$SID" "it is not a copy set aside: its name does not begin with ngv-aside-"
	lvcreate -qq -y -L 8M -n "ngv-aside-$SID" "$VG" >/dev/null || fail "making the scratch logical volume ngv-aside-$SID"
	tryremove "a hand-made ngv-aside- logical volume of the live scratch volume's identity" "ngv-aside-$SID" "($SID), which is live"
	lvs "$VG/ngv-aside-$SID" >/dev/null 2>&1 && { lvremove -qq -y "$VG/ngv-aside-$SID" >/dev/null || fail "removing the script's own logical volume ngv-aside-$SID"; }
	NOID=$(cat /proc/sys/kernel/random/uuid)
	tryremove "a name not on the node" "ngv-aside-$NOID" "there is no logical volume ngv-aside-$NOID in volume group $VG on this node"
	[ -z "$bad" ] || fail "${bad#; }"
	pass "room 4 volume aside remove refused the live volume's logical volume, a hand-made ngv-aside- logical volume of a live volume's identity, and a name not on the node: each exit 2, its reason and \"nothing was removed\", and lvs the same after each"
	;;

5)
	step "5 the restored data is the backup's"
	D=$(datadir)
	[ -f "$D/room-stamp" ] || fail "no file room-stamp in the restored volume"
	got=$(sha256sum <"$D/room-stamp" | cut -d' ' -f1)
	[ "$got" = "$(cat "$RD/b1.sha")" ] || fail "the restored file's SHA-256 is $got, not the backup's $(cat "$RD/b1.sha")"
	[ "$got" != "$(cat "$RD/b2.sha")" ] || fail "the restored file is the one written before the third restore"
	nx volume aside list
	[ "$(say "$OUT" | grep -c "^  $VG/ngv-aside-")" -ge 2 ] || fail "fewer than two copies are still set aside: $OUT"
	pass "room 5 the restored file's SHA-256 is the backup's ($(cut -c1-16 "$RD/b1.sha")), not that of the file it held before the third restore ($(cut -c1-16 "$RD/b2.sha")); $(say "$OUT" | grep -c "^  $VG/ngv-aside-") copies are still set aside"
	;;

*) fail "no phase $STEP" ;;
esac

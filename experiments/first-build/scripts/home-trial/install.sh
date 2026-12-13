#!/usr/bin/env bash
# Install the server, the agent and the gateway on one Linux machine, as systemd units (plans/home-trial.md,
# slice 8). Run as root on the machine.
#
#   install.sh install --bin PATH [--node NAME] [--listen ADDR] [--listen-tls ADDR] [--volume-group VG]
#                      [--secret-key FILE] [--server-flags "FLAGS"] [--live] [--adopt-volume NAME]... [--backup]
#   install.sh fresh --bin PATH [--adopt-volume NAME]... [--allow-live] [--no-old-server [--allow-unlabelled]] [install's flags]
#   install.sh join --bin PATH --credential FILE
#   install.sh remove [--purge]
#
# join (plans/second-node.md, slice J) installs a second node: the binary, the agent and the
# drain unit, and nothing else: no server, no gateway, no store, no token file, no owner's token,
# no backup units, no user for the gateway. FILE is a node's credential file, as `install node`
# on the first machine writes it (`nextgen token add --node NAME --out FILE`). It is copied to
# /etc/nextgen/node.cred, mode 0600, and the agent takes the server, the authority's pin, the
# node's name and the token from it (`--token-file`); /etc/nextgen/agent.env names no server and
# no node, and gives the agent `--gateway-user=` after the unit's own, so it runs no gateway.
# The unit files are the same as on the first machine. remove takes it away as it takes an
# install; remove --purge also takes /etc/nextgen (the file) and /var/lib/nextgen (the agent's
# key and the image cache).
#
# --adopt-volume gives the agent leave to adopt the labelled logical volume of the volume NAME
# ("home/db") from an earlier store (plans/recoverable.md, A1). install writes the leave into
# /etc/nextgen/agent.env as NEXTGEN_AGENT_FLAGS at every install, so a leave lasts until the
# next install that does not give it.
#
# fresh sets the store aside and installs a new one on the same machine, keeping the volumes'
# data, the image cache and people's secrets (plans/recoverable.md, A1, A2 and C1a). In order:
# while the old server answers, it walks every tenant and asks for every volume's tenant, name
# and identity, which it compares with the node's labels (`nextgen agent volumes`), and for each
# secret the version that runs. A volume of the running store whose logical volume is
# unlabelled, or labelled otherwise, stops it before anything changes, since a fresh store could
# not adopt it and would make an empty volume beside it. When the old server does not answer,
# the labels alone are the evidence, it says so, and an unlabelled volume stops it unless
# --allow-unlabelled. Then it stops the units, stops every execution (`nextgen agent clean`) and
# checks that none is left, unmounts the volumes, checks that no logical volume of the node's is
# still open, and moves /var/lib/nextgen and /etc/nextgen aside under a dated name. The image
# cache is renamed into the new store; the secrets root key stays in place and the old sealed
# file goes beside the new store as secrets.adopt. It installs, with --adopt-volume for each name
# it is given, and puts back the other lines of server.env and agent.env and the agent's flags
# but a leave. Then it declares the old store's tenants (each with its description only) and
# adopts each secret with `nextgen secret adopt`, at the version that ran, or with no old server
# at the highest version held, naming each. The node's name, the volume group, the listen
# address, the key and the server's flags are the old settings' unless given. It deletes
# nothing. On a machine marked live it refuses unless --allow-live, and keeps the marker. When
# the old server does not answer it refuses unless --no-old-server.
#
# A raise is recorded in /var/lib/nextgen-raise before anything is stopped or moved: the
# settings, the leave, the tenants, each secret's version that runs, the old settings' other
# lines, whether the machine is marked live, the date the old store goes aside under, and a copy
# of the new binary. Each stage (stopped and moved aside, installed, adopted) is written there
# as it is reached. Killed at any point, the same command run again (with or without --bin, which
# must then be the same build) reads the record, puts the live marker back first, and carries on
# from the stage reached; each step is skipped when done or is safe to run twice. At the end the
# record is kept as /var/lib/nextgen-raise.done-<date>, without the binary.
#
# install copies PATH to /usr/local/bin/nextgen and the units to /etc/systemd/system, makes
# /var/lib/nextgen/{server,agent,images} and /etc/nextgen, enables the units and starts them.
# On the first install it makes the token file with one owner token (saved, readable by root
# only, in /etc/nextgen/owner.token) and the node's token (in /etc/nextgen/agent.env). Run
# again, it replaces the binary and the units and restarts them; the agent takes its running
# instances back. --listen is the server's plain address, 127.0.0.1:7600 by default, for the
# command-line tool on this machine. The server also listens with TLS on 127.0.0.1:7643 (another
# address with --listen-tls, which the bundle's `install node` gives once a second node is asked
# for: plans/second-node.md, slice J), and
# the agent dials only that, with the cluster's authority pin, which install reads with
# `nextgen authority` once the server has started and writes into /etc/nextgen/agent.env as
# NEXTGEN_AUTHORITY, with NEXTGEN_SERVER, at every install (plans/node-link.md, "Build log:
# verification fixes"): on the plain port a local user who took it while the server was down
# could tell the agent its node was removed. --secret-key is
# the secrets root key, /etc/nextgen/secrets.key by default; the server makes it on its first
# start. Keep one copy of it in a password manager: a backup of the store is unreadable
# without it. --server-flags adds flags to the server, such as a test hook. --live writes
# /etc/nextgen/live; nothing writes it otherwise. install also makes the system user nextgen-gw,
# with no home and no shell, for the gateway (slice 7).
#
# install also installs, enables and starts nextgen-drain.service, which stops every instance
# cleanly at machine shutdown, after the agent (plans/home-cluster.md, 2.1). It is never
# restarted: a restart of it would drain every instance, so an upgrade leaves it running.
#
# restic, for volumes' backups (plans/lose-the-machine.md, L3). install --backup, for a cluster
# that declares a backup target, installs restic from the distribution when it is missing and
# refuses, before anything else changes, when it cannot or when restic is older than 0.16.4.
# Without --backup install installs nothing for it: it prints restic's version, or one line
# saying no volume can be backed up from this node without it. fresh passes --backup on.
#
# remove stops and disables the units and removes them and the binary, so nothing of
# nextgen starts by itself. Stopping the agent leaves its instances running (KillMode=process);
# stopping nextgen-drain.service after it stops each one cleanly, within its stop grace; remove
# then ends what is left with `nextgen agent clean` before it removes the binary, the path
# between nodes included (its device nextgen-wg and its table inet nextgen-path; plans/release-12.md,
# slice N). It keeps /var/lib/nextgen and /etc/nextgen unless --purge, which also removes the user
# nextgen-gw; the path's key, path.key, goes with the agent's directory, as the node's key does. remove refuses
# on a machine that holds the standing install (scripts/home-stand.sh), unless NEXTGEN_STAND_DOWN=1,
# and on a machine marked live:
# take the marker away by hand first.
set -euo pipefail

UNITS="nextgen-server.service nextgen-agent.service nextgen-gateway.service"
BACKUP_UNITS="nextgen-backup.service nextgen-backup.timer nextgen-backup-request.path"
# Kept out of UNITS, which install restarts: it is started, never restarted.
DRAIN=nextgen-drain.service
GWUSER=nextgen-gw
LIVE=/etc/nextgen/live
# The standing install's marker (scripts/home-stand.sh): remove refuses while it is there, so the
# clean step of another script cannot take the stand away.
STAND=/var/lib/nextgen-stand/state/installed
BIN=/usr/local/bin/nextgen
here=$(cd "$(dirname "$0")" && pwd)
say() { printf '%s\n' "$*"; }
die() {
	say "install.sh: $*" >&2
	exit 1
}

[ "$(id -u)" = 0 ] || die "run as root"
command -v systemctl >/dev/null || die "needs systemd"
cmd=${1:-}
[ $# -gt 0 ] && shift

case $cmd in
fresh)
	src="" allow_live=0 allow_unlabelled=0 no_old=0
	# The raise's record (F1 of the C1a check): written before anything is stopped or moved, it
	# holds what the finish needs, and a run that finds it carries on from the stage it reached.
	R=/var/lib/nextgen-raise
	oldv() { { sed -n "s/^$2=//p" "$1" 2>/dev/null || true; } | tail -1; }
	node=$(oldv /etc/nextgen/agent.env NEXTGEN_NODE) vg=$(oldv /etc/nextgen/agent.env NEXTGEN_VOLUME_GROUP) backup=()
	listen=$(oldv /etc/nextgen/server.env NEXTGEN_LISTEN) sflags=$(oldv /etc/nextgen/server.env NEXTGEN_SERVER_FLAGS)
	key=$(oldv /etc/nextgen/server.env NEXTGEN_SECRET_KEY)
	leave=()
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--server-flags) sflags=$2; shift 2 ;;
		--adopt-volume)
			case $2 in "" | *[!a-z0-9/-]*) die "--adopt-volume $2: a volume's name such as home/db" ;; esac
			leave+=(--adopt-volume "$2")
			shift 2
			;;
		--secret-key) key=$2; shift 2 ;;
		--allow-live) allow_live=1; shift ;;
		--allow-unlabelled) allow_unlabelled=1; shift ;;
		--no-old-server) no_old=1; shift ;;
		--backup) backup=(--backup); shift ;;
		*) die "unknown flag $1 (fresh takes --bin, --node, --listen, --volume-group, --server-flags, --secret-key, --adopt-volume, --allow-live, --allow-unlabelled, --no-old-server, --backup)" ;;
		esac
	done
	rv() { oldv "$R/settings" "$1"; }
	stage() { cat "$R/stage" 2>/dev/null || true; }
	setstage() { printf '%s\n' "$1" >"$R/stage.new" && sync && mv -f "$R/stage.new" "$R/stage" && sync; }
	# The live marker, when the record says it is owed: put back first thing on every run, after
	# agent clean, after the moves and at the end. It is taken away only while agent clean runs.
	putlive() { if [ -e "$R/live" ] && [ ! -e "$LIVE" ]; then install -d -m 700 /etc/nextgen && : >"$LIVE" && sync && say "fresh: the live marker is in place at $LIVE"; fi; }
	# A test hook: kill this run with -9 at a named point, as a dropped link or a crash would.
	killpoint() { if [ "${NEXTGEN_TEST_FRESH_KILL_AT:-}" = "$1" ]; then say "fresh: killed at $1 (NEXTGEN_TEST_FRESH_KILL_AT)"; kill -9 $$; fi; }
	ask() { NEXTGEN_TOKEN=$tok "$src" "$@" --server "http://$listen" 2>/dev/null; }
	if [ -d "$R" ]; then
		# A raise in progress: its record decides; the flags of this run are not read, but a
		# binary given must be the one the raise began with.
		# At stage done the binary may be gone already: only the rename to .done is left.
		[ -f "$R/stage" ] && { [ -x "$R/nextgen" ] || [ "$(stage)" = done ]; } || die "$R is there but incomplete; nothing was changed. Look at it, and move it aside by hand to begin again"
		if [ "$(stage)" != done ] && [ -n "$src" ] && ! cmp -s "$src" "$R/nextgen"; then die "a raise to another build is in progress ($R, stage $(stage)): run fresh again with that build, or with no --bin"; fi
		src=$R/nextgen
		node=$(rv node) vg=$(rv vg) listen=$(rv listen) sflags=$(rv sflags) key=$(rv key) stamp=$(rv stamp) answers=$(rv answers) aflags=$(rv aflags)
		leave=()
		while read -r n; do [ -n "$n" ] && leave+=(--adopt-volume "$n"); done <"$R/leave"
		say "fresh: a raise is in progress (its record $R, stage $(stage)); carrying on from it with its settings"
		putlive
	else
		{ [ -e /etc/nextgen ] || [ -e /var/lib/nextgen ]; } || die "no installation to set aside: use install"
		if [ -e "$LIVE" ] && [ "$allow_live" != 1 ]; then
			die "refusing: $LIVE marks this machine live; fresh stops every execution on it. Give --allow-live to raise a live machine (the marker is kept)"
		fi
		[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
		node=${node:-node-1} listen=${listen:-127.0.0.1:7600} key=${key:-/etc/nextgen/secrets.key}
		stamp=$(date +%Y%m%d-%H%M%S)
		N=$R.new
		rm -rf "$N"
		mkdir -p -m 700 "$N"
		say "fresh: the old store goes aside as /var/lib/nextgen.old-$stamp and /etc/nextgen.old-$stamp once every check passes; nothing is deleted"
		[ -e "$LIVE" ] && say "fresh: $LIVE marks this machine live; --allow-live was given, and the marker is kept"
		# 1. While the old server answers: every tenant, each tenant's volumes ("label identity"),
		#    each tenant's description, and each of its secrets with the version that runs.
		tok=$(cat /etc/nextgen/owner.token 2>/dev/null || true)
		answers=0
		: >"$N/store" && : >"$N/tenants" && : >"$N/secrets"
		if [ -n "$tok" ] && ask status >/dev/null; then
			answers=1
			q=(root)
			while [ ${#q[@]} -gt 0 ]; do
				p=${q[0]}
				q=("${q[@]:1}")
				ts=$(ask list tenant --tenant "$p") || die "listing the tenants of $p on the old server; nothing was changed"
				# The root tenant is listed in itself.
				for t in $(printf '%s\n' "$ts" | awk 'NF { print $1 }'); do
					[ "$p/$t" = root/root ] && continue
					q+=("$p/$t")
					printf '%s\t%s\n' "$p/$t" "$(ask get tenant "$t" --tenant "$p" --field description)" >>"$N/tenants"
				done
				vs=$(ask list volume --tenant "$p") || die "listing the volumes of $p on the old server; nothing was changed"
				l=${p#root}
				l=${l#/}
				printf '%s\n' "$vs" | awk -v l="$l" 'NF { print (l == "" ? $1 : l "/" $1), $2 }' >>"$N/store"
				# The version each secret runs: the highest version a workload runs, else the latest
				# (nothing runs it). The control plane's own are its controllers' to make again.
				ask secret list --tenant "$p" --json >"$N/list.json" || die "listing the secrets of $p on the old server; nothing was changed"
				python3 -I - "$p" "$N/list.json" >>"$N/secrets" <<'PY' || die "reading the secrets of $p; nothing was changed"
import json, sys
for i in json.load(open(sys.argv[2])) or []:
    if i.get("own") or i.get("reserved"):
        continue
    used = [v["n"] for v in i["versions"] if v.get("used_by")]
    if used:
        print("%s\t%s\t%d\tthe version that runs" % (sys.argv[1], i["name"], max(used)))
    else:
        print("%s\t%s\t%d\tthe latest: nothing runs it" % (sys.argv[1], i["name"], i["latest"]))
PY
			done
			rm -f "$N/list.json"
			say "fresh: the old server answers: $(wc -l <"$N/tenants" | tr -d ' ') tenants below the root, $(wc -l <"$N/secrets" | tr -d ' ') secrets to adopt at the version each runs"
		elif [ "$no_old" != 1 ]; then
			die "the old server does not answer at $listen, so nothing says which version of each secret runs or which volume is whose; nothing was changed. Start it and run fresh again, or give --no-old-server to go on from the node's labels and the highest version of each secret the earlier file holds"
		fi
		if [ -n "$vg" ]; then
			"$src" agent volumes --volume-group "$vg" --json >"$N/node.json" || die "nextgen agent volumes: the node's volumes could not be read"
			if [ "$answers" = 1 ]; then
				say "fresh: the old server's volumes against the node's labels:"
				python3 -I - "$N/node.json" "$N/store" <<'PY' || die "the node's labels do not agree with the running store: nothing was changed"
import json, sys
node = {l["id"]: l for l in json.load(open(sys.argv[1])) if not l["aside"]}
store = dict(reversed(ln.split()) for ln in open(sys.argv[2]) if ln.strip())
bad = 0
for vid, label in sorted(store.items(), key=lambda x: x[1]):
    l = node.get(vid)
    if l is None:
        print(f"  {label} ({vid}): not on this node")
    elif l["name"] == label and l["fs_label"] and l["fs_uuid"] == l["fs_label"]:
        print(f"  {label} ({vid}): {l['volume_group']}/{l['lv']} is labelled {label}, filesystem {l['fs_uuid']}: agrees")
    elif not l["name"]:
        bad += 1
        print(f"  {label} ({vid}): REFUSED: {l['volume_group']}/{l['lv']} is not labelled; a fresh store could not adopt it and would make an empty volume beside it. Label it with the build that made the running store (A1 or later: install.sh install --bin OLD, then let its agent make the volume ready once), or by hand: lvchange --addtag nextgen.name={label} --addtag nextgen.fs=<its filesystem UUID> {l['volume_group']}/{l['lv']}")
    else:
        bad += 1
        print(f"  {label} ({vid}): REFUSED: {l['volume_group']}/{l['lv']} is labelled {l['name'] or 'nothing'} with filesystem {l['fs_label'] or 'none'}, and holds {l['fs_uuid'] or 'none'}")
for vid, l in sorted(node.items(), key=lambda x: x[1]["lv"]):
    if vid not in store:
        what = f"labelled {l['name']}, of no volume of the running store: an earlier store's, and a candidate for a volume of that name" if l["name"] else "unlabelled and of no volume of the running store: never adopted"
        print(f"  {l['volume_group']}/{l['lv']}: {what}")
sys.exit(1 if bad else 0)
PY
			else
				# The labels alone. An unlabelled volume would get an empty volume made beside it if
				# one of its name is declared, so it stops fresh unless --allow-unlabelled.
				say "fresh: the old server does not answer, and --no-old-server was given: the labels alone are the evidence of what each volume was:"
				python3 -I - "$N/node.json" "$allow_unlabelled" <<'PY' || die "a volume on this node is not labelled, and nothing says what it was: nothing was changed. Label it with the build that made the old store (A1 or later) or by hand (lvchange --addtag nextgen.name=NAME --addtag nextgen.fs=UUID VG/LV), set it aside by hand (lvrename VG ngv-ID ngv-aside-ID), or give --allow-unlabelled to carry on"
import json, sys
bad = 0
for l in json.load(open(sys.argv[1])):
    if l["aside"]:
        continue
    if l["name"]:
        print("  %s/%s: labelled %s, filesystem %s%s" % (l["volume_group"], l["lv"], l["name"], l["fs_uuid"] or "none", "" if l["fs_uuid"] == l["fs_label"] else ", NOT the labelled " + l["fs_label"]))
    elif sys.argv[2] == "1":
        print("  %s/%s: unlabelled: never adopted, and a fresh store makes an empty volume beside it if one of its name is declared; carried on, as --allow-unlabelled was given" % (l["volume_group"], l["lv"]))
    else:
        bad += 1
        print("  %s/%s: REFUSED: unlabelled: never adopted, and a fresh store makes an empty volume beside it if one of its name is declared" % (l["volume_group"], l["lv"]))
sys.exit(1 if bad else 0)
PY
			fi
		fi
		[ "$answers" = 1 ] || say "fresh: the old server does not answer, so nothing says which version of each secret runs: the highest version the earlier file holds is taken, and each is named below"
		# What install writes afresh, and the old settings held beside it, are carried: the other
		# lines of server.env and agent.env (such as NEXTGEN_TEST_HOOKS) and the agent's flags but a
		# leave, which belongs to the store it was given for.
		grep -Ev '^(NEXTGEN_LISTEN|NEXTGEN_LISTEN_TLS|NEXTGEN_SECRET_KEY|NEXTGEN_SERVER_FLAGS)=' /etc/nextgen/server.env 2>/dev/null | grep . >"$N/server.extra" || true
		grep -Ev '^(NEXTGEN_TOKEN|NEXTGEN_NODE|NEXTGEN_VOLUME_GROUP|NEXTGEN_AGENT_FLAGS|NEXTGEN_SERVER|NEXTGEN_AUTHORITY)=' /etc/nextgen/agent.env 2>/dev/null | grep . >"$N/agent.extra" || true
		aflags=$(oldv /etc/nextgen/agent.env NEXTGEN_AGENT_FLAGS | awk '{ for (i = 1; i <= NF; i++) if ($i == "--adopt-volume") i++; else printf "%s%s", (n++ ? " " : ""), $i }')
		# The record: written whole beside, then renamed into place, so it is all there or absent.
		printf 'node=%s\nvg=%s\nlisten=%s\nsflags=%s\nkey=%s\nstamp=%s\nanswers=%s\naflags=%s\n' "$node" "$vg" "$listen" "$sflags" "$key" "$stamp" "$answers" "$aflags" >"$N/settings"
		for ((i = 1; i < ${#leave[@]}; i += 2)); do printf '%s\n' "${leave[$i]}"; done >"$N/leave"
		[ -e "$LIVE" ] && : >"$N/live"
		cp "$src" "$N/nextgen" && chmod 700 "$N/nextgen"
		printf 'recorded\n' >"$N/stage"
		sync
		mv "$N" "$R" && sync
		src=$R/nextgen
		say "fresh: the raise is recorded in $R: run the same command again to finish it if it is stopped"
	fi
	OLDV=/var/lib/nextgen.old-$stamp OLDE=/etc/nextgen.old-$stamp
	if [ "$(stage)" = recorded ]; then
		# 2. Stop the units, then every execution, and check that none is left. Done again in
		#    full by a run that carries on, since a boot in between starts the old units again.
		for u in nextgen-backup-request.path nextgen-backup.timer nextgen-backup.service nextgen-gateway.service nextgen-agent.service nextgen-server.service; do systemctl stop "$u" 2>/dev/null || true; done
		# A shutdown drain unit, where a build installs one, is stopped too before agent clean.
		systemctl stop nextgen-drain.service 2>/dev/null || true
		killpoint stopped
		# agent clean refuses under the live marker: the marker is away while it runs, and the
		# record says it is owed, so any later run puts it back first.
		rm -f "$LIVE"
		# Not given the stand's lock (descriptor 9): a clean left running by a killed run must not
		# hold off the run that carries the raise on.
		"$src" agent clean >"$R/clean.out" 2>&1 9>&- &
		cpid=$!
		killpoint clean
		wait "$cpid" || true
		putlive
		say "fresh: units stopped; agent clean: $(tail -1 "$R/clean.out")"
		left=""
		for _ in $(seq 50); do
			left=$({ pgrep -fa '[n]extgen supervise ' || true; runsc --root /run/nextgen/runsc list -quiet 2>/dev/null || true; })
			[ -z "$left" ] && break
			sleep 0.2
		done
		[ -z "$left" ] || die "an execution still runs after agent clean; nothing was moved: $(printf '%s' "$left" | head -3 | tr '\n' ' ')"
		say "fresh: no execution left (no supervisor, no container under the agent's runsc root)"
		# 3. Unmount the volumes, and check that nothing holds a logical volume of the node's open:
		#    a sandbox's bind of a volume keeps it open after the node's own mount is gone.
		for m in $(findmnt -rn -o TARGET | grep '^/var/lib/nextgen/' | sort -r); do umount "$m" || die "cannot unmount $m; nothing was moved"; done
		if [ -n "$vg" ]; then
			open=$("$src" agent volumes --volume-group "$vg" --json | python3 -I -c 'import json, sys; print(" ".join(l["lv"] for l in json.load(sys.stdin) if l["open"]))') ||
				die "nextgen agent volumes: the node's volumes could not be read; nothing was moved"
			[ -z "$open" ] || die "still open after the unmount, so something may still write to them: $open; nothing was moved"
			say "fresh: the volumes are unmounted, and none is open"
		fi
		# 4. Set the old store aside, as scripts/home-stand.sh up does; delete nothing. A folder
		#    already moved by an earlier run is not moved again.
		first=1
		for d in /var/lib/nextgen /etc/nextgen; do
			if [ -e "$d.old-$stamp" ]; then
				say "fresh: already aside: $d.old-$stamp"
			elif [ -e "$d" ]; then
				mv "$d" "$d.old-$stamp" || die "moving $d aside"
				sync
				say "fresh: moved aside: $d -> $d.old-$stamp"
			fi
			# The marker went aside with /etc/nextgen: back at once in a new one.
			[ "$d" = /etc/nextgen ] && putlive
			[ "$first" = 1 ] && killpoint moved1
			first=0
		done
		killpoint moved2
		setstage moved
	fi
	if [ "$(stage)" = moved ]; then
		install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/server
		putlive
		# The image cache goes over by a rename: the same filesystem, no copy, and no image pulled
		# again (the cache checks every blob it serves). The old store keeps everything else.
		if [ -d "$OLDV/images" ]; then
			rmdir /var/lib/nextgen/images 2>/dev/null || true
			[ -e /var/lib/nextgen/images ] && die "the old image cache is in $OLDV/images and the new store has one already; move one by hand"
			mv "$OLDV/images" /var/lib/nextgen/images || die "moving the image cache to the new store"
			say "fresh: the image cache moved to the new store by a rename: $(du -sh /var/lib/nextgen/images 2>/dev/null | cut -f1), $(find /var/lib/nextgen/images -type f | wc -l | tr -d ' ') files"
		fi
		# The secrets root key stays where it was; one under /etc/nextgen is copied back into place.
		# The old sealed file goes beside the new store as secrets.adopt (plans/recoverable.md, A2).
		case $key in /etc/nextgen/*) [ -f "$key" ] || { [ -f "$OLDE/${key#/etc/nextgen/}" ] && cp -p "$OLDE/${key#/etc/nextgen/}" "$key"; } ;; esac
		if [ -f "$key" ] && [ -f "$OLDV/server/secrets.sealed" ]; then
			[ -f /var/lib/nextgen/server/secrets.adopt ] || cp -p "$OLDV/server/secrets.sealed" /var/lib/nextgen/server/secrets.adopt || die "putting the old sealed file at secrets.adopt"
			say "fresh: the secrets root key is kept at $key; the old sealed file is beside the new store as secrets.adopt"
		fi
		sync
		# 5. Install a new store, then give it back what install writes afresh. The old units may
		#    have failed to start since the moves; the start limit is cleared first (F6).
		systemctl reset-failed nextgen-server.service nextgen-agent.service nextgen-gateway.service 2>/dev/null || true
		bash "$0" install --bin "$src" --node "$node" --listen "$listen" --volume-group "$vg" --server-flags "$sflags" --secret-key "$key" "${leave[@]}" ${backup[@]+"${backup[@]}"} ||
			die "install after the old store was set aside; it is in $OLDV and $OLDE. Run the same command again to carry on"
		putlive
		# The old settings' other lines, each once, however many runs.
		added=""
		while IFS= read -r ln; do [ -n "$ln" ] && ! grep -qxF -- "$ln" /etc/nextgen/server.env && printf '%s\n' "$ln" >>/etc/nextgen/server.env && added="$added ${ln%%=*}"; done <"$R/server.extra"
		while IFS= read -r ln; do [ -n "$ln" ] && ! grep -qxF -- "$ln" /etc/nextgen/agent.env && printf '%s\n' "$ln" >>/etc/nextgen/agent.env && added="$added ${ln%%=*}"; done <"$R/agent.extra"
		if [ -n "$aflags" ] && ! grep -q -- " $aflags\$\|=$aflags\$" /etc/nextgen/agent.env; then
			sed -i "s|^NEXTGEN_AGENT_FLAGS=\(.*\)\$|NEXTGEN_AGENT_FLAGS=\1 $aflags|; s|^NEXTGEN_AGENT_FLAGS= |NEXTGEN_AGENT_FLAGS=|" /etc/nextgen/agent.env
			added="$added (agent flags $aflags)"
		fi
		if [ -n "$added" ]; then
			sync
			# The server install just started answers first, so it is not restarted mid-start.
			for _ in $(seq 60); do NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null) "$src" status --server "http://$listen" >/dev/null 2>&1 && break; sleep 0.5; done
			systemctl reset-failed nextgen-server.service nextgen-agent.service 2>/dev/null || true
			systemctl restart nextgen-server.service && systemctl restart nextgen-agent.service nextgen-gateway.service
			say "fresh: carried from the old settings:$added"
		fi
		# fresh starts the server several times in a few seconds: the next start, such as an
		# install right after, is not to meet systemd's start limit.
		systemctl reset-failed nextgen-server.service nextgen-agent.service 2>/dev/null || true
		setstage installed
		say "fresh: a new store is installed${leave[*]:+, with leave: ${leave[*]}}"
		killpoint installed
	fi
	if [ "$(stage)" = installed ]; then
		# 6. The secrets, by tenant path and name: the tenants first, parents before children. A
		#    secret an earlier run adopted is not adopted again.
		if [ ! -f /var/lib/nextgen/server/secrets.adopt ] && [ -s "$R/secrets" ]; then
			die "the raise is not done: its record lists $(wc -l <"$R/secrets" | tr -d ' ') secrets to adopt, and the old sealed file is not beside the new store as /var/lib/nextgen/server/secrets.adopt; the record stays at stage installed. Copy it there from /var/lib/nextgen.old-$stamp/server/secrets.sealed (cp -p), then run the same command again"
		fi
		if [ -f /var/lib/nextgen/server/secrets.adopt ]; then
			tok=$(cat /etc/nextgen/owner.token)
			up=0
			for _ in $(seq 60); do ask status >/dev/null && up=1 && break; sleep 0.5; done
			[ "$up" = 1 ] || die "the new server does not answer at $listen; run the same command again to carry on"
			W=$(mktemp -d /run/nextgen-fresh.XXXXXX)
			trap 'rm -rf "$W"' EXIT
			cp "$R/tenants" "$W/tenants"
			if [ "$answers" = 0 ]; then
				# The earlier file says which tenant paths it holds values for.
				ask secret adopt --tenant root --plan --json >"$W/plan.json" ||
					say "fresh: secret adopt --plan: $(NEXTGEN_TOKEN=$tok "$src" secret adopt --tenant root --plan --server "http://$listen" 2>&1 | tail -1)"
				python3 -I -c 'import json, sys
for t in json.load(open(sys.argv[1])).get("tenants") or []:
    if t != "root": print("%s\tmade by install.sh fresh: the earlier store held secrets here" % t)' "$W/plan.json" >"$W/tenants" 2>/dev/null || : >"$W/tenants"
			fi
			{ printf 'root\n'; awk -F'\t' '{ print $1 }' "$W/tenants"; } >"$W/paths"
			# Parents before children: by the number of names in the path.
			awk -F'\t' '{ n = split($1, a, "/"); print n "\t" $0 }' "$W/tenants" | sort -n -s -k1,1 | cut -f2- >"$W/tenants.sorted"
			while IFS=$'\t' read -r path desc; do
				[ -n "$path" ] || continue
				# A tenant there already (an earlier run's, or declared since) is left as it is.
				ask get tenant "${path##*/}" --tenant "${path%/*}" --field description >/dev/null && continue
				python3 -I -c 'import json, sys; print(json.dumps({"changes": [{"op": "put", "kind": "tenant", "name": sys.argv[1], "fields": {"description": sys.argv[2]}}]}))' "${path##*/}" "$desc" >"$W/tenant.json"
				ask apply -f "$W/tenant.json" --tenant "${path%/*}" >/dev/null ||
					die "declaring tenant $path in the new store, to adopt its secrets: $(NEXTGEN_TOKEN=$tok "$src" apply -f "$W/tenant.json" --tenant "${path%/*}" --server "http://$listen" 2>&1 | tail -2)"
			done <"$W/tenants.sorted"
			say "fresh: $(wc -l <"$W/tenants.sorted" | tr -d ' ') tenants in the new store, each declared with its description only where it was not there, so that their secrets can be adopted; the declarations set the rest"
			failed=0 n=0
			if [ "$answers" = 1 ]; then
				while IFS=$'\t' read -r path name ver why; do
					if out=$(NEXTGEN_TOKEN=$tok "$src" secret adopt "$name" --tenant "$path" --version "$ver" --server "http://$listen" 2>&1); then
						say "fresh: adopted $path/$name, version $ver of the old store ($why)"
					elif printf '%s\n' "$out" | grep -q "secret $name already (.*), adopted"; then
						say "fresh: $path/$name was adopted already, by an earlier run"
					else
						failed=1
						say "fresh: NOT adopted $path/$name: $(printf '%s\n' "$out" | grep -E 'error|stopped' | head -2 | tr '\n' ' ')"
					fi
					n=$((n + 1))
					[ "$n" = 1 ] && killpoint adopt1
				done <"$R/secrets"
			else
				while read -r path; do
					out=$(NEXTGEN_TOKEN=$tok "$src" secret adopt --tenant "$path" --server "http://$listen" 2>&1) || failed=1
					printf '%s\n' "$out" | sed -n "s/^secret \(.*\): adopted as version 1, imported, from the earlier store's version \([0-9]*\)\$/fresh: adopted \1, version \2 of the old store (the highest held: it may be one that was staged)/p"
					printf '%s\n' "$out" | grep -E '^error|^stopped' | sed "s|^|fresh: NOT adopted in $path: |" || true
				done <"$W/paths"
			fi
			[ "$failed" = 0 ] || die "a secret was not adopted (above); secrets.adopt stays beside the store. Run the same command again to carry on, or secret adopt --tenant T by hand"
			# Done only when the old file offers nothing left to adopt in any tenant: a record whose
			# list is short (two runs at once could leave one) must not end the raise with a secret
			# missing, which up would then make anew.
			left=""
			while read -r path; do
				if ! ask secret adopt --tenant "$path" --plan --json >"$W/left.json"; then
					left="$left $path (the plan did not answer)"
					continue
				fi
				left="$left$(python3 -I -c 'import json, sys
for o in json.load(open(sys.argv[1])).get("offers") or []:
    r = o.get("refused") or ""
    if o.get("here") or r.startswith("reserved for") or r.startswith("held under two tenants"):
        continue
    print(" %s/%s" % (sys.argv[2], o["name"]), end="")' "$W/left.json" "$path")"
			done <"$W/paths"
			[ -z "$left" ] || die "the raise is not done: the old store's secrets.adopt still offers$left, not adopted in the new store; the record stays at stage installed. Run the same command again, or adopt each by hand (secret adopt NAME --tenant T --version N; the version that ran is in $R/secrets when the old server answered)"
		fi
		setstage done
	fi
	[ "$(stage)" = done ] || die "the record $R is at stage $(stage), which this build does not know"
	putlive
	# Done: the record is kept beside, under the old store's date, without the binary; the raise
	# is over, and a later fresh begins a new one.
	rm -f "$R/nextgen"
	mv "$R" "$R.done-$stamp" && sync
	say "fresh: the raise is done; its record is kept at $R.done-$stamp"
	;;
install)
	src="" node=node-1 listen=127.0.0.1:7600 listen_tls=127.0.0.1:7643 live=0 vg="" key=/etc/nextgen/secrets.key sflags="" aflags="" backup=0
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--listen-tls) listen_tls=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--secret-key) key=$2; shift 2 ;;
		--server-flags) sflags=$2; shift 2 ;;
		--adopt-volume)
			case $2 in "" | *[!a-z0-9/-]*) die "--adopt-volume $2: a volume's name such as home/db" ;; esac
			aflags="$aflags --adopt-volume $2"
			shift 2
			;;
		--live) live=1; shift ;;
		--backup) backup=1; shift ;;
		*) die "unknown flag $1" ;;
		esac
	done
	[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
	# restic (plans/lose-the-machine.md, L3): with --backup, installed when missing and checked
	# before anything else changes; without it, only said.
	if [ "$backup" = 1 ] && ! command -v restic >/dev/null 2>&1; then
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q restic >/dev/null 2>&1 || die "--backup: restic could not be installed from the distribution (apt-get install restic); nothing was changed"
	fi
	rmin=0.16.4 rver=$({ restic version 2>/dev/null || true; } | awk '$1 == "restic" { sub(/^v/, "", $2); print $2 }')
	if [ -n "$rver" ] && [ "$(printf '%s\n%s\n' "$rmin" "$rver" | sort -V | head -1)" = "$rmin" ]; then
		say "restic $rver, for volumes' backups"
	elif [ "$backup" = 1 ]; then
		die "--backup: restic ${rver:-is not there or does not run}${rver:+ is older than $rmin, the lowest this build runs}; nothing was changed"
	else
		say "restic ${rver:-is not installed}${rver:+ is older than $rmin}: no volume can be backed up from this node (the bundle's install --data installs it, as install.sh install --backup does)"
	fi
	install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/server /var/lib/nextgen/agent
	install -d -m 755 /var/lib/nextgen/images
	install -m 755 "$src" "$BIN.new" && mv -f "$BIN.new" "$BIN"
	id -u "$GWUSER" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$GWUSER"
	if [ ! -f /etc/nextgen/tokens ]; then
		(umask 077 && "$BIN" token add --file /etc/nextgen/tokens --person owner --role admin --expires never | tail -1 >/etc/nextgen/owner.token)
		tok=$("$BIN" token add --file /etc/nextgen/tokens --node "$node" | tail -1)
		(umask 077 && printf 'NEXTGEN_TOKEN=%s\nNEXTGEN_NODE=%s\n' "$tok" "$node" >/etc/nextgen/agent.env)
		say "made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token"
	fi
	# The volume group is set at every install; empty means the node takes no volumes. The
	# bundle's install gives the group it recorded for --data, else the one the agent has, so a
	# later bundle install keeps it (plans/one-application.md, slice I).
	sed -i '/^NEXTGEN_VOLUME_GROUP=/d' /etc/nextgen/agent.env
	printf 'NEXTGEN_VOLUME_GROUP=%s\n' "$vg" >>/etc/nextgen/agent.env
	# The leave to adopt is set at every install too: empty unless --adopt-volume was given.
	sed -i '/^NEXTGEN_AGENT_FLAGS=/d' /etc/nextgen/agent.env
	printf 'NEXTGEN_AGENT_FLAGS=%s\n' "${aflags# }" >>/etc/nextgen/agent.env
	(umask 077 && printf 'NEXTGEN_LISTEN=%s\nNEXTGEN_LISTEN_TLS=%s\nNEXTGEN_SECRET_KEY=%s\nNEXTGEN_SERVER_FLAGS=%s\n' "$listen" "$listen_tls" "$key" "$sflags" >/etc/nextgen/server.env)
	for u in $UNITS $DRAIN; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	# The control plane's backup: hourly, to NEXTGEN_BACKUP_TARGET in backup.env. It stays
	# empty until the owner sets it; until then each run is refused and copies nothing.
	install -d -m 755 /usr/local/lib/nextgen
	install -m 755 "$here/backup.sh" /usr/local/lib/nextgen/backup.sh
	for u in $BACKUP_UNITS; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	[ -f /etc/nextgen/backup.env ] || (umask 077 && printf 'NEXTGEN_BACKUP_TARGET=\n' >/etc/nextgen/backup.env)
	systemctl daemon-reload
	systemctl enable $UNITS $DRAIN >/dev/null 2>&1
	systemctl enable nextgen-backup.timer nextgen-backup-request.path >/dev/null 2>&1
	if [ "$live" = 1 ]; then
		: >"$LIVE"
		say "marked live: $LIVE"
	fi
	# Put the binary, the unit files, the tokens and the settings on disk before anything
	# starts. Without this a power cut in the next 30 s or so left each of them empty: the
	# units then read as masked and nothing started at boot (C2, cut 1).
	sync
	# The server first: on the first install it makes the root key, and the pin comes from it.
	# The agent then dials the TLS address with that pin, set at every install.
	systemctl restart nextgen-server.service
	pin=$("$BIN" authority --dir /var/lib/nextgen/server --secret-key "$key") || die "nextgen authority: no pin for the agent"
	sed -i '/^NEXTGEN_SERVER=/d; /^NEXTGEN_AUTHORITY=/d' /etc/nextgen/agent.env
	printf 'NEXTGEN_SERVER=https://%s\nNEXTGEN_AUTHORITY=%s\n' "$listen_tls" "$pin" >>/etc/nextgen/agent.env
	sync
	# The agent and the gateway only: the server was started just above, with this binary and
	# these settings. Restarted with them, it was stopped tens of milliseconds after a new
	# release's first start (plans/release-12.md, "Build log: the standing install's raise").
	systemctl restart nextgen-agent.service nextgen-gateway.service
	# start, not restart: on an upgrade it is already active, and this does nothing.
	systemctl start $DRAIN
	systemctl start nextgen-backup.timer nextgen-backup-request.path
	say "installed and started: $UNITS $DRAIN"
	;;
join)
	src="" cred=""
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--credential) cred=$2; shift 2 ;;
		*) die "unknown flag $1 (join takes --bin and --credential)" ;;
		esac
	done
	[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
	[ -n "$cred" ] && [ -f "$cred" ] || die "--credential FILE: the node's credential file, as install node on the first machine writes it"
	# A machine that holds a cluster is not made a second node of another one.
	{ [ -e /etc/nextgen/tokens ] || [ -e /var/lib/nextgen/server ] || [ -e /etc/systemd/system/nextgen-server.service ]; } &&
		die "this machine holds a cluster's control plane (/etc/nextgen/tokens, /var/lib/nextgen/server or nextgen-server.service): a second node is another machine; nothing was changed"
	install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/agent
	install -d -m 755 /var/lib/nextgen/images
	install -m 755 "$src" "$BIN.new" && mv -f "$BIN.new" "$BIN"
	install -m 600 -o root -g root "$cred" /etc/nextgen/node.cred.new && mv -f /etc/nextgen/node.cred.new /etc/nextgen/node.cred
	# The unit's --server and --node are empty, so the agent takes both from the file; the
	# flags after them add the file and take the unit's gateway user away.
	(umask 077 && printf 'NEXTGEN_SERVER=\nNEXTGEN_NODE=\nNEXTGEN_VOLUME_GROUP=\nNEXTGEN_AGENT_FLAGS=--token-file /etc/nextgen/node.cred --gateway-user=\n' >/etc/nextgen/agent.env)
	for u in nextgen-agent.service $DRAIN; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	sync
	systemctl daemon-reload
	systemctl enable nextgen-agent.service $DRAIN >/dev/null 2>&1
	systemctl restart nextgen-agent.service
	systemctl start $DRAIN
	say "installed and started: nextgen-agent.service $DRAIN (a second node; its server, pin and name are in /etc/nextgen/node.cred)"
	;;
remove)
	purge=0
	[ "${1:-}" = --purge ] && purge=1
	[ -e "$LIVE" ] && die "refusing: $LIVE marks this machine live"
	[ -e "$STAND" ] && [ "${NEXTGEN_STAND_DOWN:-0}" != 1 ] && die "refusing: the standing install is on this machine ($STAND); scripts/home-stand.sh down --yes removes it"
	# The request's path unit first, so that nothing starts the store's backup during the removal.
	systemctl disable --now nextgen-backup-request.path >/dev/null 2>&1 || true; rm -f /etc/systemd/system/nextgen-backup-request.path
	# The drain after the agent: stopped then, it stops each instance within its grace.
	for u in nextgen-backup.timer nextgen-backup.service $UNITS $DRAIN; do
		systemctl disable --now "$u" >/dev/null 2>&1 || true
		rm -f "/etc/systemd/system/$u"
	done
	rm -rf /usr/local/lib/nextgen
	systemctl daemon-reload
	systemctl reset-failed $UNITS $DRAIN $BACKUP_UNITS >/dev/null 2>&1 || true
	# A binary that does not run (a broken build) must not stop the removal half way, with
	# itself left behind for the next install to refuse (the restore drill, run 5).
	if [ -x "$BIN" ]; then "$BIN" agent clean 2>&1 | tail -1 || say "agent clean failed (above); removing the rest"; fi
	rm -f "$BIN" /run/nextgen/gateway.sock
	# The node's address device, runsc's state directory, where runsc leaves a bind-mounted
	# null-netns, and the secrets' ramfs. All come back at the agent's next start.
	ip link del nextgen0 2>/dev/null || true
	# The path between nodes, should agent clean not have run: the device, then its table.
	ip link del nextgen-wg 2>/dev/null || true
	nft delete table inet nextgen-path 2>/dev/null || true
	umount /run/nextgen/runsc/null-netns 2>/dev/null || true
	# The secrets' ramfs: unmounting it drops every delivered value with it.
	umount /run/nextgen/secrets 2>/dev/null && rmdir /run/nextgen/secrets
	rm -rf --one-file-system /run/nextgen/runsc
	rmdir /run/nextgen 2>/dev/null || true
	if [ "$purge" = 1 ]; then
		# Volumes stay mounted under the agent's directory after it stops: unmount them first,
		# so the removal never reaches into a volume. The logical volumes themselves are kept.
		for m in $(findmnt -rn -o TARGET | grep '^/var/lib/nextgen/' | sort -r); do umount "$m" || die "cannot unmount $m"; done
		rm -rf --one-file-system /var/lib/nextgen /etc/nextgen
		if id -u "$GWUSER" >/dev/null 2>&1; then userdel "$GWUSER"; fi
		say "removed /var/lib/nextgen, /etc/nextgen and the user $GWUSER"
	fi
	sync
	say "removed: $UNITS, $DRAIN, $BACKUP_UNITS, /usr/local/lib/nextgen and $BIN"
	;;
*)
	die "usage: install.sh install --bin PATH [--node NAME] [--listen ADDR] [--listen-tls ADDR] [--volume-group VG] [--secret-key FILE] [--server-flags FLAGS] [--live] [--adopt-volume NAME]... | fresh --bin PATH [--adopt-volume NAME]... [--allow-live] [--no-old-server [--allow-unlabelled]] | join --bin PATH --credential FILE | remove [--purge]"
	;;
esac

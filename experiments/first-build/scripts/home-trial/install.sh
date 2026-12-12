#!/usr/bin/env bash
# Install the server, the agent and the gateway on one Linux machine, as systemd units (plans/home-trial.md,
# slice 8). Run as root on the machine.
#
#   install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG]
#                      [--secret-key FILE] [--server-flags "FLAGS"] [--live] [--adopt-volume NAME]...
#   install.sh fresh --bin PATH [--adopt-volume NAME]... [install's flags]
#   install.sh remove [--purge]
#
# --adopt-volume gives the agent leave to adopt the labelled logical volume of the volume NAME
# ("home/db") from an earlier store (plans/recoverable.md, A1). install writes the leave into
# /etc/nextgen/agent.env as NEXTGEN_AGENT_FLAGS at every install, so a leave lasts until the
# next install that does not give it.
#
# fresh sets the store aside and installs a new one on the same machine, keeping the volumes'
# data (plans/recoverable.md, A1). In order: while the old server answers, it asks it for every
# volume's tenant, name and identity and compares each with the node's labels (`nextgen agent
# volumes`): a volume of the running store whose logical volume is unlabelled, or labelled
# otherwise, stops it before anything changes, since a fresh store could not adopt it and would
# make an empty volume beside it. When the old server does not answer, the labels alone are the
# evidence, and it says so. Then it stops the units, stops every execution (`nextgen agent
# clean`) and checks that none is left, unmounts the volumes, checks that no logical volume of
# the node's is still open, moves /var/lib/nextgen and /etc/nextgen aside under a dated name, and
# installs, with --adopt-volume for each name it is given. The node's name, the volume group,
# the listen address and the server's flags are the old settings' unless given. It deletes
# nothing, and refuses on a machine marked live.
#
# install copies PATH to /usr/local/bin/nextgen and the units to /etc/systemd/system, makes
# /var/lib/nextgen/{server,agent,images} and /etc/nextgen, enables the units and starts them.
# On the first install it makes the token file with one owner token (saved, readable by root
# only, in /etc/nextgen/owner.token) and the node's token (in /etc/nextgen/agent.env). Run
# again, it replaces the binary and the units and restarts them; the agent takes its running
# instances back. --listen is the server's plain address, 127.0.0.1:7600 by default, for the
# command-line tool on this machine. The server also listens with TLS on 127.0.0.1:7643, and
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
# remove stops and disables the units and removes them and the binary, so nothing of
# nextgen starts by itself. Stopping the agent leaves its instances running (KillMode=process);
# stopping nextgen-drain.service after it stops each one cleanly, within its stop grace; remove
# then ends what is left with `nextgen agent clean` before it removes the binary. It keeps
# /var/lib/nextgen and /etc/nextgen unless --purge, which also removes the user nextgen-gw. remove refuses
# on a machine that holds the standing install (scripts/home-stand.sh), unless NEXTGEN_STAND_DOWN=1,
# and on a machine marked live:
# take the marker away by hand first.
set -euo pipefail

UNITS="nextgen-server.service nextgen-agent.service nextgen-gateway.service"
BACKUP_UNITS="nextgen-backup.service nextgen-backup.timer"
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
	[ -e "$LIVE" ] && die "refusing: $LIVE marks this machine live; fresh stops every execution on it. Take the marker away by hand first"
	{ [ -e /etc/nextgen ] || [ -e /var/lib/nextgen ]; } || die "no installation to set aside: use install"
	oldv() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -1; }
	src="" node=$(oldv /etc/nextgen/agent.env NEXTGEN_NODE) vg=$(oldv /etc/nextgen/agent.env NEXTGEN_VOLUME_GROUP)
	listen=$(oldv /etc/nextgen/server.env NEXTGEN_LISTEN) sflags=$(oldv /etc/nextgen/server.env NEXTGEN_SERVER_FLAGS)
	pass=() leave=()
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--server-flags) sflags=$2; shift 2 ;;
		--adopt-volume) leave+=(--adopt-volume "$2"); shift 2 ;;
		--secret-key) pass+=("$1" "$2"); shift 2 ;;
		*) die "unknown flag $1 (fresh takes --bin, --node, --listen, --volume-group, --server-flags, --secret-key, --adopt-volume)" ;;
		esac
	done
	[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
	node=${node:-node-1} listen=${listen:-127.0.0.1:7600}
	stamp=$(date +%Y%m%d-%H%M%S)
	say "fresh: the old store goes aside as /var/lib/nextgen.old-$stamp and /etc/nextgen.old-$stamp once every check passes; nothing is deleted"
	# 1. The check against the store that made the volumes, while its server answers.
	if [ -n "$vg" ]; then
		"$src" agent volumes --volume-group "$vg" --json >/run/nextgen-fresh.node.json || die "nextgen agent volumes: the node's volumes could not be read"
		: >/run/nextgen-fresh.store
		tok=$(cat /etc/nextgen/owner.token 2>/dev/null || true)
		ask() { NEXTGEN_TOKEN=$tok "$src" "$@" --server "http://$listen" 2>/dev/null; }
		if [ -n "$tok" ] && ask status >/dev/null; then
			# Every tenant, from the root down, and each tenant's volumes: "label identity".
			q=(root)
			while [ ${#q[@]} -gt 0 ]; do
				p=${q[0]}
				q=("${q[@]:1}")
				ts=$(ask list tenant --tenant "$p") || die "listing the tenants of $p on the old server; nothing was changed"
				# The root tenant is listed in itself.
				for t in $(printf '%s\n' "$ts" | awk 'NF { print $1 }'); do [ "$p/$t" = root/root ] || q+=("$p/$t"); done
				vs=$(ask list volume --tenant "$p") || die "listing the volumes of $p on the old server; nothing was changed"
				l=${p#root}
				l=${l#/}
				printf '%s\n' "$vs" | awk -v l="$l" 'NF { print (l == "" ? $1 : l "/" $1), $2 }' >>/run/nextgen-fresh.store
			done
			say "fresh: the old server answers; its volumes against the node's labels:"
			python3 -I - /run/nextgen-fresh.node.json /run/nextgen-fresh.store <<'PY' || { rm -f /run/nextgen-fresh.*; die "the node's labels do not agree with the running store: nothing was changed"; }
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
        print(f"  {label} ({vid}): REFUSED: {l['volume_group']}/{l['lv']} is not labelled; a fresh store could not adopt it and would make an empty volume beside it. Run this build's agent once (install.sh install) so the node labels it")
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
			say "fresh: the old server does not answer: the labels alone are the evidence of what each volume was:"
			python3 -I -c '
import json, sys
for l in json.load(open(sys.argv[1])):
    if l["aside"]: continue
    print("  %s/%s: %s" % (l["volume_group"], l["lv"], ("labelled %s, filesystem %s%s" % (l["name"], l["fs_uuid"] or "none", "" if l["fs_uuid"] == l["fs_label"] else ", NOT the labelled " + l["fs_label"])) if l["name"] else "unlabelled: never adopted, and a fresh store makes an empty volume beside it if one of its name is declared"))
' /run/nextgen-fresh.node.json
		fi
		rm -f /run/nextgen-fresh.*
	fi
	# 2. Stop the units, then every execution, and check that none is left.
	for u in nextgen-backup.timer nextgen-backup.service nextgen-gateway.service nextgen-agent.service nextgen-server.service; do systemctl stop "$u" 2>/dev/null || true; done
	say "fresh: units stopped; agent clean: $("$src" agent clean 2>&1 | tail -1)"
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
	# 4. Set the old store aside, as scripts/home-stand.sh up does; delete nothing.
	for d in /var/lib/nextgen /etc/nextgen; do
		[ -e "$d" ] || continue
		mv "$d" "$d.old-$stamp" || die "moving $d aside"
		say "fresh: moved aside: $d -> $d.old-$stamp"
	done
	sync
	# 5. Install a new store.
	bash "$0" install --bin "$src" --node "$node" --listen "$listen" --volume-group "$vg" --server-flags "$sflags" "${pass[@]}" "${leave[@]}" ||
		die "install after the old store was set aside; it is in /var/lib/nextgen.old-$stamp and /etc/nextgen.old-$stamp"
	say "fresh: a new store is installed${leave[*]:+, with leave: ${leave[*]}}"
	;;
install)
	src="" node=node-1 listen=127.0.0.1:7600 listen_tls=127.0.0.1:7643 live=0 vg="" key=/etc/nextgen/secrets.key sflags="" aflags=""
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--secret-key) key=$2; shift 2 ;;
		--server-flags) sflags=$2; shift 2 ;;
		--adopt-volume)
			case $2 in "" | *[!a-z0-9/-]*) die "--adopt-volume $2: a volume's name such as home/db" ;; esac
			aflags="$aflags --adopt-volume $2"
			shift 2
			;;
		--live) live=1; shift ;;
		*) die "unknown flag $1" ;;
		esac
	done
	[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
	install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/server /var/lib/nextgen/agent
	install -d -m 755 /var/lib/nextgen/images
	install -m 755 "$src" "$BIN.new" && mv -f "$BIN.new" "$BIN"
	id -u "$GWUSER" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$GWUSER"
	if [ ! -f /etc/nextgen/tokens ]; then
		(umask 077 && "$BIN" token add --file /etc/nextgen/tokens --person owner --role admin | tail -1 >/etc/nextgen/owner.token)
		tok=$("$BIN" token add --file /etc/nextgen/tokens --node "$node" | tail -1)
		(umask 077 && printf 'NEXTGEN_TOKEN=%s\nNEXTGEN_NODE=%s\n' "$tok" "$node" >/etc/nextgen/agent.env)
		say "made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token"
	fi
	# The volume group is set at every install; empty means the node takes no volumes.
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
	systemctl enable nextgen-backup.timer >/dev/null 2>&1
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
	systemctl restart $UNITS
	# start, not restart: on an upgrade it is already active, and this does nothing.
	systemctl start $DRAIN
	systemctl start nextgen-backup.timer
	say "installed and started: $UNITS $DRAIN"
	;;
remove)
	purge=0
	[ "${1:-}" = --purge ] && purge=1
	[ -e "$LIVE" ] && die "refusing: $LIVE marks this machine live"
	[ -e "$STAND" ] && [ "${NEXTGEN_STAND_DOWN:-0}" != 1 ] && die "refusing: the standing install is on this machine ($STAND); scripts/home-stand.sh down --yes removes it"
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
	die "usage: install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG] [--secret-key FILE] [--server-flags FLAGS] [--live] [--adopt-volume NAME]... | fresh --bin PATH [--adopt-volume NAME]... | remove [--purge]"
	;;
esac

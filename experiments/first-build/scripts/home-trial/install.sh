#!/usr/bin/env bash
# Install the server, the agent and the gateway on one Linux machine, as systemd units (plans/home-trial.md,
# slice 8). Run as root on the machine.
#
#   install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG]
#                      [--secret-key FILE] [--server-flags "FLAGS"] [--live]
#   install.sh remove [--purge]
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
# remove stops and disables the units and removes them and the binary, so nothing of
# nextgen starts by itself. Stopping the agent leaves its instances running (KillMode=process);
# remove then ends them with `nextgen agent clean` before it removes the binary. It keeps
# /var/lib/nextgen and /etc/nextgen unless --purge, which also removes the user nextgen-gw. remove refuses
# on a machine that holds the standing install (scripts/home-stand.sh), unless NEXTGEN_STAND_DOWN=1,
# and on a machine marked live:
# take the marker away by hand first.
set -euo pipefail

UNITS="nextgen-server.service nextgen-agent.service nextgen-gateway.service"
BACKUP_UNITS="nextgen-backup.service nextgen-backup.timer"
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
install)
	src="" node=node-1 listen=127.0.0.1:7600 listen_tls=127.0.0.1:7643 live=0 vg="" key=/etc/nextgen/secrets.key sflags=""
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--secret-key) key=$2; shift 2 ;;
		--server-flags) sflags=$2; shift 2 ;;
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
	(umask 077 && printf 'NEXTGEN_LISTEN=%s\nNEXTGEN_LISTEN_TLS=%s\nNEXTGEN_SECRET_KEY=%s\nNEXTGEN_SERVER_FLAGS=%s\n' "$listen" "$listen_tls" "$key" "$sflags" >/etc/nextgen/server.env)
	for u in $UNITS; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	# The control plane's backup: hourly, to NEXTGEN_BACKUP_TARGET in backup.env. It stays
	# empty until the owner sets it; until then each run is refused and copies nothing.
	install -d -m 755 /usr/local/lib/nextgen
	install -m 755 "$here/backup.sh" /usr/local/lib/nextgen/backup.sh
	for u in $BACKUP_UNITS; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	[ -f /etc/nextgen/backup.env ] || (umask 077 && printf 'NEXTGEN_BACKUP_TARGET=\n' >/etc/nextgen/backup.env)
	systemctl daemon-reload
	systemctl enable $UNITS >/dev/null 2>&1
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
	systemctl start nextgen-backup.timer
	say "installed and started: $UNITS"
	;;
remove)
	purge=0
	[ "${1:-}" = --purge ] && purge=1
	[ -e "$LIVE" ] && die "refusing: $LIVE marks this machine live"
	[ -e "$STAND" ] && [ "${NEXTGEN_STAND_DOWN:-0}" != 1 ] && die "refusing: the standing install is on this machine ($STAND); scripts/home-stand.sh down --yes removes it"
	for u in nextgen-backup.timer nextgen-backup.service $UNITS; do
		systemctl disable --now "$u" >/dev/null 2>&1 || true
		rm -f "/etc/systemd/system/$u"
	done
	rm -rf /usr/local/lib/nextgen
	systemctl daemon-reload
	systemctl reset-failed $UNITS $BACKUP_UNITS >/dev/null 2>&1 || true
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
	say "removed: $UNITS, $BACKUP_UNITS, /usr/local/lib/nextgen and $BIN"
	;;
*)
	die "usage: install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG] [--secret-key FILE] [--server-flags FLAGS] [--live] | remove [--purge]"
	;;
esac

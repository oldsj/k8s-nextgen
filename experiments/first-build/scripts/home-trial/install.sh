#!/usr/bin/env bash
# Install the server and the agent on one Linux machine, as systemd units (plans/home-trial.md,
# slice 8). Run as root on the machine.
#
#   install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG] [--live]
#   install.sh remove [--purge]
#
# install copies PATH to /usr/local/bin/nextgen and the units to /etc/systemd/system, makes
# /var/lib/nextgen/{server,agent,images} and /etc/nextgen, enables both units and starts them.
# On the first install it makes the token file with one owner token (saved, readable by root
# only, in /etc/nextgen/owner.token) and the node's token (in /etc/nextgen/agent.env). Run
# again, it replaces the binary and the units and restarts both; the agent takes its running
# instances back. --listen is the server's address, 127.0.0.1:7600 by default. --live writes
# /etc/nextgen/live; nothing writes it otherwise. The gateway's unit comes with slice 7: it
# goes in UNITS below.
#
# remove stops and disables both units and removes them and the binary, so nothing of
# nextgen starts by itself. Stopping the agent leaves its instances running (KillMode=process);
# remove then ends them with `nextgen agent clean` before it removes the binary. It keeps
# /var/lib/nextgen and /etc/nextgen unless --purge. remove refuses on a machine marked live:
# take the marker away by hand first.
set -euo pipefail

UNITS="nextgen-server.service nextgen-agent.service" # slice 7 adds nextgen-gateway.service
LIVE=/etc/nextgen/live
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
	src="" node=node-1 listen=127.0.0.1:7600 live=0 vg=""
	while [ $# -gt 0 ]; do
		case $1 in
		--bin) src=$2; shift 2 ;;
		--node) node=$2; shift 2 ;;
		--listen) listen=$2; shift 2 ;;
		--volume-group) vg=$2; shift 2 ;;
		--live) live=1; shift ;;
		*) die "unknown flag $1" ;;
		esac
	done
	[ -n "$src" ] && [ -x "$src" ] || die "--bin PATH: the Linux binary for this machine"
	install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/server /var/lib/nextgen/agent
	install -d -m 755 /var/lib/nextgen/images
	install -m 755 "$src" "$BIN.new" && mv -f "$BIN.new" "$BIN"
	if [ ! -f /etc/nextgen/tokens ]; then
		(umask 077 && "$BIN" token add --file /etc/nextgen/tokens --person owner --role admin | tail -1 >/etc/nextgen/owner.token)
		tok=$("$BIN" token add --file /etc/nextgen/tokens --node "$node" | tail -1)
		(umask 077 && printf 'NEXTGEN_TOKEN=%s\nNEXTGEN_SERVER=http://%s\nNEXTGEN_NODE=%s\n' "$tok" "$listen" "$node" >/etc/nextgen/agent.env)
		say "made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token"
	fi
	# The volume group is set at every install; empty means the node takes no volumes.
	sed -i '/^NEXTGEN_VOLUME_GROUP=/d' /etc/nextgen/agent.env
	printf 'NEXTGEN_VOLUME_GROUP=%s\n' "$vg" >>/etc/nextgen/agent.env
	(umask 077 && printf 'NEXTGEN_LISTEN=%s\n' "$listen" >/etc/nextgen/server.env)
	for u in $UNITS; do install -m 644 "$here/$u" "/etc/systemd/system/$u"; done
	systemctl daemon-reload
	systemctl enable $UNITS >/dev/null 2>&1
	systemctl restart $UNITS
	if [ "$live" = 1 ]; then
		: >"$LIVE"
		say "marked live: $LIVE"
	fi
	say "installed and started: $UNITS"
	;;
remove)
	purge=0
	[ "${1:-}" = --purge ] && purge=1
	[ -e "$LIVE" ] && die "refusing: $LIVE marks this machine live"
	for u in $UNITS; do
		systemctl disable --now "$u" >/dev/null 2>&1 || true
		rm -f "/etc/systemd/system/$u"
	done
	systemctl daemon-reload
	systemctl reset-failed $UNITS >/dev/null 2>&1 || true
	if [ -x "$BIN" ]; then "$BIN" agent clean | tail -1; fi
	rm -f "$BIN"
	if [ "$purge" = 1 ]; then
		rm -rf /var/lib/nextgen /etc/nextgen
		say "removed /var/lib/nextgen and /etc/nextgen"
	fi
	say "removed: $UNITS and $BIN"
	;;
*)
	die "usage: install.sh install --bin PATH [--node NAME] [--listen ADDR] [--volume-group VG] [--live] | remove [--purge]"
	;;
esac

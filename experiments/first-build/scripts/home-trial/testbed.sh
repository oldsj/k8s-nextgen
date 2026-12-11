#!/usr/bin/env bash
# A test bed for the pieces that would otherwise need the owner's domain and a real disk
# (plans/home-trial.md, "Build log: the test bed"). Run as root on a Linux VM, never on a
# machine marked live, except by the standing install on its own machine (NEXTGEN_STAND=1 with
# the stand's note, /var/lib/nextgen-stand/state/live-ours, beside the marker).
#
#   testbed.sh up       start it, or check it is up; print the shell assignments below on
#                       stdout, and nothing else there (eval "$(testbed.sh up)")
#   testbed.sh status   print what runs and what exists; exit 1 if anything is missing
#   testbed.sh down     stop and remove all of it
#   testbed.sh units    after up: run named and Pebble as systemd units of their own, enabled,
#                       so the test bed comes back at boot (ng-testbed-named, ng-testbed-pebble)
#   testbed.sh provider-unit POST -- CMD...
#                       a unit for the test identity provider, ng-testbed-oidc: CMD at boot,
#                       after the server, then the script POST (as ExecStartPost)
#
# What it runs, all on loopback, all under $TESTBED_DIR (default /var/tmp/ng-testbed):
# - Pebble, Let's Encrypt's ACME test authority, pinned below and checked against its
#   sha256. Its API serves a certificate from a root made here (TESTBED_API_ROOT). It queries
#   only the DNS server below (-dnsserver) and issues from a root it makes at each start
#   (TESTBED_ISSUING_ROOT, fetched from its management API). PEBBLE_VA_NOSLEEP=1, -strict false.
#   Its certificates last TESTBED_CERT_VALIDITY seconds, default 7776000 (90 days); a short one,
#   such as 150, lets a renewal be watched.
# - BIND's named as the authoritative server for TESTBED_ZONE, taking dynamic updates
#   (RFC 2136) signed with a TSIG key (hmac-sha256) that this script makes, and zone transfers
#   signed with the same key, by which the records half lists the zone. The secret is never
#   printed: TESTBED_TSIG_FILE is the key in BIND's format (for nsupdate -k), and
#   TESTBED_TSIG_SECRET_FILE holds the base64 secret alone.
# - A volume group, TESTBED_VG, on a loop device over a sparse file of TESTBED_VG_SIZE.
#
# Packages: bind9, bind9-utils, bind9-dnsutils and lvm2, from the distribution's signed archive
# with apt (Debian or Ubuntu). up installs only those missing, and records every package the
# install added, dependencies included; down purges exactly those, and leaves any that were
# there before. bind9's own service is disabled at
# install and never started: only the test bed's named runs. Installing lvm2 enables its stock
# services (lvm2-monitor, dm-event), and on a machine with initramfs-tools it rebuilds the
# initramfs; purging lvm2 at down undoes both.
#
# down refuses while a logical volume in the group is mounted, and on a machine that holds the
# standing install (scripts/home-stand.sh), unless NEXTGEN_STAND_DOWN=1: its units and its zone's
# directory are the stand's too.
#
# TESTBED_NO_VG=1 brings up the authority and the DNS server only: no lvm2, no loop device
# and no volume group, for a machine without loop devices such as a container.
set -euo pipefail

PEBBLE_VER=v2.10.3
PEBBLE_SHA_arm64=1dc8fa9b1dd68529eb62fe685d3a40d5929cea8a17fefbff0940aed0901a1a47
PEBBLE_SHA_amd64=7e33cf3e426b67e9e647c44e8cc91683caa8ab331f7a99e5e27fcee291c4c7e2
PKGS="bind9 bind9-utils bind9-dnsutils lvm2"
NO_VG=${TESTBED_NO_VG:-0}
[ "$NO_VG" = 1 ] && PKGS="bind9 bind9-utils bind9-dnsutils"

TB=${TESTBED_DIR:-/var/tmp/ng-testbed}
ZONE=trial.example.test
# A second zone, for a domain declared below its zone's apex (sub.example.test in example.test).
PARENT_ZONE=example.test
DNS_ADDR=127.0.0.1 DNS_PORT=5353
# TESTBED_DNS_LOCAL=127.0.0.1 makes named answer on that address's port 53 as well (named binds
# only addresses an interface has, so not 127.0.0.2),
# so a process given a resolv.conf naming it resolves the test zone's names with the
# system's own resolver (scripts/home3.sh). Unset, nothing changes.
DNS_LOCAL=${TESTBED_DNS_LOCAL:-}
ACME_PORT=14000 MGMT_PORT=15000
KEY_NAME=ng-testbed-update
VG=ngtestbed VG_SIZE=4G
BIND_DIR=/var/lib/bind/ng-testbed
LIVE=/etc/nextgen/live

say() { printf '%s\n' "$*"; }
die() {
	say "testbed.sh: $*" >&2
	exit 1
}
[ "$(uname -s)" = Linux ] || die "runs on Linux"
[ "$(id -u)" = 0 ] || die "run as root"
# The standing install marks its machine live and runs this script under it (scripts/home-stand.sh).
[ -e "$LIVE" ] && ! { [ "${NEXTGEN_STAND:-0}" = 1 ] && [ -e /var/lib/nextgen-stand/state/live-ours ]; } &&
	die "refusing: $LIVE marks this machine live"
cmd=${1:-status}

alive() { [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }
loopdev() { losetup -j "$TB/vg.img" 2>/dev/null | cut -d: -f1 | head -1; }

assignments() {
	cat <<EOF
TESTBED_ACME_DIRECTORY=https://127.0.0.1:$ACME_PORT/dir
TESTBED_API_ROOT=$TB/ca/root.pem
TESTBED_ISSUING_ROOT=$TB/pebble/issuing-root.pem
TESTBED_MGMT=https://127.0.0.1:$MGMT_PORT
TESTBED_ZONE=$ZONE
TESTBED_PARENT_ZONE=$PARENT_ZONE
TESTBED_DNS=$DNS_ADDR
TESTBED_DNS_PORT=$DNS_PORT
TESTBED_TSIG_NAME=$KEY_NAME
TESTBED_TSIG_ALGORITHM=hmac-sha256
TESTBED_TSIG_FILE=$TB/dns/tsig.key
TESTBED_TSIG_SECRET_FILE=$TB/dns/tsig.secret
TESTBED_VG=$VG
EOF
}

packages() {
	command -v apt-get >/dev/null || die "installs with apt (Debian or Ubuntu)"
	local need="" p
	for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || need="$need $p"; done
	[ -z "$need" ] && return 0
	# The stock named must not start during the install: a policy-rc.d refuses every start
	# for the length of the install only.
	local had_policy=0
	[ -e /usr/sbin/policy-rc.d ] && had_policy=1
	[ $had_policy = 1 ] || { printf '#!/bin/sh\nexit 101\n' >/usr/sbin/policy-rc.d && chmod 755 /usr/sbin/policy-rc.d; }
	local rc=0
	dpkg-query -W -f '${Package}\n' | sort >"$TB/packages-before"
	DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends $need >/dev/null || rc=$?
	[ $had_policy = 1 ] || rm -f /usr/sbin/policy-rc.d
	[ $rc = 0 ] || die "apt-get install$need failed"
	# Every package the install added, dependencies included: down purges exactly these.
	dpkg-query -W -f '${Package}\n' | sort | comm -13 "$TB/packages-before" - >>"$TB/installed-packages"
	rm -f "$TB/packages-before"
	if echo " $need " | grep -q ' bind9 '; then systemctl disable --now named.service >/dev/null 2>&1 || true; fi
	# udev reads lvm2's new rules only when told; without them no /dev node appears for a new
	# logical volume.
	if echo " $need " | grep -q ' lvm2 '; then udevadm control --reload && udevadm settle; fi
	say "installed:$need ($(wc -l <"$TB/installed-packages") packages with dependencies)" >&2
}

pebble_bin() {
	local arch sha
	case $(uname -m) in aarch64) arch=arm64 sha=$PEBBLE_SHA_arm64 ;; x86_64) arch=amd64 sha=$PEBBLE_SHA_amd64 ;; *) die "neither arm64 nor amd64" ;; esac
	[ -x "$TB/bin/pebble" ] && return 0
	mkdir -p "$TB/bin" "$TB/dl"
	curl -fsSL -o "$TB/dl/pebble.tgz" "https://github.com/letsencrypt/pebble/releases/download/$PEBBLE_VER/pebble-linux-$arch.tar.gz"
	echo "$sha  $TB/dl/pebble.tgz" | sha256sum -c --quiet - || die "pebble $PEBBLE_VER: sha256 mismatch"
	tar -C "$TB/dl" -xzf "$TB/dl/pebble.tgz"
	install -m 755 "$TB/dl/pebble-linux-$arch/linux/$arch/pebble" "$TB/bin/pebble"
	rm -rf "$TB/dl"
}

# The API's certificate: a root made here, and a leaf for 127.0.0.1 and localhost.
api_cert() {
	[ -f "$TB/ca/leaf.pem" ] && return 0
	mkdir -p "$TB/ca" && chmod 700 "$TB/ca"
	(
		cd "$TB/ca"
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj "/CN=nextgen test bed API root" \
			-keyout root.key -out root.pem 2>/dev/null
		openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=localhost" -keyout leaf.key -out leaf.csr 2>/dev/null
		printf 'subjectAltName=IP:127.0.0.1,DNS:localhost\nextendedKeyUsage=serverAuth\n' >leaf.ext
		openssl x509 -req -in leaf.csr -CA root.pem -CAkey root.key -CAcreateserial -days 30 -extfile leaf.ext -out leaf.pem 2>/dev/null
		rm -f leaf.csr leaf.ext root.srl
	)
}

dns_up() {
	# Ubuntu's AppArmor profile for named lets it read and write only under its own
	# directories, such as /var/lib/bind, so there the DNS files live in one of them.
	if [ -d /var/lib/bind ] && [ ! -e "$TB/dns" ]; then
		mkdir -p "$TB" "$BIND_DIR"
		ln -s "$BIND_DIR" "$TB/dns"
	fi
	mkdir -p "$TB/dns"
	chmod 755 "$TB" "$TB/dns"
	if [ ! -f "$TB/dns/tsig.key" ]; then
		(umask 077 && tsig-keygen -a hmac-sha256 "$KEY_NAME" >"$TB/dns/tsig.key")
		(umask 077 && sed -n 's/.*secret "\(.*\)";.*/\1/p' "$TB/dns/tsig.key" >"$TB/dns/tsig.secret")
	fi
	if [ ! -f "$TB/dns/zone.db" ]; then
		cat >"$TB/dns/zone.db" <<EOF
\$TTL 60
@   IN SOA ns.$ZONE. hostmaster.$ZONE. 1 60 60 600 60
@   IN NS  ns.$ZONE.
ns  IN A   127.0.0.1
EOF
	fi
	if [ ! -f "$TB/dns/parent.db" ]; then
		cat >"$TB/dns/parent.db" <<EOF
\$TTL 60
@   IN SOA ns.$PARENT_ZONE. hostmaster.$PARENT_ZONE. 1 60 60 600 60
@   IN NS  ns.$PARENT_ZONE.
ns  IN A   127.0.0.1
EOF
	fi
	cat >"$TB/dns/named.conf" <<EOF
include "$TB/dns/tsig.key";
options {
	directory "$TB/dns";
	pid-file "$TB/dns/named.pid";
	session-keyfile "$TB/dns/session.key";
	managed-keys-directory "$TB/dns";
	listen-on port $DNS_PORT { $DNS_ADDR; };
$( [ -n "$DNS_LOCAL" ] && printf '\tlisten-on port 53 { %s; };' "$DNS_LOCAL" )
	listen-on-v6 { none; };
	recursion no;
	allow-query { 127.0.0.1;$( [ -n "$DNS_LOCAL" ] && [ "$DNS_LOCAL" != 127.0.0.1 ] && printf ' %s;' "$DNS_LOCAL" ) };
	allow-transfer { none; };
	dnssec-validation no;
};
controls { };
zone "$ZONE" {
	type primary;
	file "$TB/dns/zone.db";
	journal "$TB/dns/zone.db.jnl";
	update-policy { grant $KEY_NAME zonesub TXT A AAAA MX; };
	allow-transfer { key $KEY_NAME; };
};
zone "$PARENT_ZONE" {
	type primary;
	file "$TB/dns/parent.db";
	journal "$TB/dns/parent.db.jnl";
	update-policy { grant $KEY_NAME zonesub TXT A AAAA MX; };
	allow-transfer { key $KEY_NAME; };
};
EOF
	alive "$TB/dns/named.pid" && return 0
	named-checkconf "$TB/dns/named.conf" || die "named.conf does not check"
	# Run as root, in the foreground under setsid, so no file outside $TB is needed.
	setsid named -g -c "$TB/dns/named.conf" >"$TB/dns/named.log" 2>&1 </dev/null &
	for _ in $(seq 50); do dig +short +time=1 +tries=1 -p "$DNS_PORT" @"$DNS_ADDR" "$ZONE" SOA >/dev/null 2>&1 && return 0; sleep 0.2; done
	die "named did not answer: $(tail -3 "$TB/dns/named.log")"
}

pebble_up() {
	mkdir -p "$TB/pebble"
	cat >"$TB/pebble/config.json" <<EOF
{"pebble": {
  "listenAddress": "127.0.0.1:$ACME_PORT",
  "managementListenAddress": "127.0.0.1:$MGMT_PORT",
  "certificate": "$TB/ca/leaf.pem",
  "privateKey": "$TB/ca/leaf.key",
  "httpPort": 5002, "tlsPort": 5001,
  "ocspResponderURL": "",
  "externalAccountBindingRequired": false,
  "retryAfter": {"authz": 3, "order": 5},
  "keyAlgorithm": "ecdsa",
  "profiles": {"default": {"description": "test bed", "validityPeriod": ${TESTBED_CERT_VALIDITY:-7776000}}}
}}
EOF
	if ! alive "$TB/pebble/pebble.pid"; then
		PEBBLE_VA_NOSLEEP=1 setsid "$TB/bin/pebble" -config "$TB/pebble/config.json" -dnsserver "$DNS_ADDR:$DNS_PORT" -strict=false \
			>"$TB/pebble/pebble.log" 2>&1 </dev/null &
		echo $! >"$TB/pebble/pebble.pid"
	fi
	for _ in $(seq 50); do
		curl -fsS --cacert "$TB/ca/root.pem" -o "$TB/pebble/issuing-root.pem" "https://127.0.0.1:$MGMT_PORT/roots/0" 2>/dev/null && return 0
		sleep 0.2
	done
	die "pebble did not answer: $(tail -3 "$TB/pebble/pebble.log")"
}

vg_up() {
	vgs "$VG" >/dev/null 2>&1 && return 0
	[ -f "$TB/vg.img" ] || truncate -s "$VG_SIZE" "$TB/vg.img"
	local dev
	dev=$(loopdev)
	[ -n "$dev" ] || dev=$(losetup -f --show "$TB/vg.img")
	pvcreate -qq "$dev" >/dev/null
	vgcreate -qq "$VG" "$dev" >/dev/null
}

UNITDIR=/etc/systemd/system
UNITS="ng-testbed-named.service ng-testbed-pebble.service ng-testbed-oidc.service"
# unit NAME DESCRIPTION AFTER PIDFILE EXEC [ENV]: one long-running test bed process as a unit.
# Its pid file is the one up and status already read, so both work the same with units.
unit() {
	cat >"$UNITDIR/$1" <<UNIT
# The test bed (scripts/home-trial/testbed.sh units): for trial runs only, never on a live machine.
[Unit]
Description=$2
After=network.target $3
Wants=$3

[Service]
${6:+Environment=$6}
ExecStart=$5
ExecStartPost=/bin/sh -c 'echo \$MAINPID >$4'
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
}

case $cmd in
units)
	[ -f "$TB/dns/named.conf" ] && [ -f "$TB/pebble/config.json" ] || die "run up first"
	for p in "$TB/pebble/pebble.pid" "$TB/dns/named.pid"; do
		if alive "$p" && ! systemctl is-active -q ng-testbed-named ng-testbed-pebble; then
			kill "$(cat "$p")"
			for _ in $(seq 25); do alive "$p" || break; sleep 0.2; done
		fi
	done
	unit ng-testbed-named.service "test bed: named for $ZONE" "" "$TB/dns/named.pid" "$(command -v named) -g -c $TB/dns/named.conf"
	# Pebble makes a new issuing root at each start. issuing-root.pem keeps the first one: the
	# certificates in a store were issued under it. A renewal after a restart is under the new
	# root, which a client must fetch from the management API itself.
	unit ng-testbed-pebble.service "test bed: Pebble" ng-testbed-named.service "$TB/pebble/pebble.pid" \
		"$TB/bin/pebble -config $TB/pebble/config.json -dnsserver $DNS_ADDR:$DNS_PORT -strict=false" PEBBLE_VA_NOSLEEP=1
	systemctl daemon-reload
	systemctl enable --now ng-testbed-named.service ng-testbed-pebble.service >/dev/null 2>&1
	for _ in $(seq 50); do dig +short +time=1 +tries=1 -p "$DNS_PORT" @"$DNS_ADDR" "$ZONE" SOA >/dev/null 2>&1 && break; sleep 0.2; done
	for _ in $(seq 50); do curl -fsS --cacert "$TB/ca/root.pem" -o /dev/null "https://127.0.0.1:$MGMT_PORT/roots/0" 2>/dev/null && break; sleep 0.2; done
	sync
	say "units: $(systemctl is-active ng-testbed-named ng-testbed-pebble | tr '\n' ' ')"
	;;
provider-unit)
	post=${2:-}
	[ "${3:-}" = -- ] && [ $# -gt 3 ] && [ -f "$post" ] || die "usage: testbed.sh provider-unit POST -- CMD..."
	shift 3
	unit ng-testbed-oidc.service "test bed: the test identity provider" "nextgen-server.service ng-testbed-named.service" "$TB/oidc.pid" "$*"
	# The post script runs after each start; the unit is up only once it succeeds.
	sed -i "s|^ExecStartPost=.*|&\nExecStartPost=/bin/bash $post\nTimeoutStartSec=180|" "$UNITDIR/ng-testbed-oidc.service"
	systemctl daemon-reload
	systemctl enable --now ng-testbed-oidc.service >/dev/null 2>&1 || die "ng-testbed-oidc did not start: $(journalctl -u ng-testbed-oidc -n 5 --no-pager -o cat)"
	sync
	say "provider unit: $(systemctl is-active ng-testbed-oidc)"
	;;
up)
	mkdir -p "$TB"
	chmod 755 "$TB"
	packages
	pebble_bin
	api_cert
	dns_up
	pebble_up
	[ "$NO_VG" = 1 ] || vg_up
	assignments
	;;
status)
	bad=0
	check() { if "$@" >/dev/null 2>&1; then say "up       ${msg}"; else say "missing  ${msg}"; bad=1; fi; }
	msg="named on $DNS_ADDR:$DNS_PORT for $ZONE"
	check alive "$TB/dns/named.pid"
	msg="pebble on 127.0.0.1:$ACME_PORT"
	check alive "$TB/pebble/pebble.pid"
	if [ "$NO_VG" != 1 ]; then
		msg="volume group $VG on $(loopdev || true)"
		check vgs "$VG"
	fi
	say "packages installed by up: $(tr '\n' ' ' <"$TB/installed-packages" 2>/dev/null || say none)"
	exit $bad
	;;
down)
	[ -e /var/lib/nextgen-stand/state/installed ] && [ "${NEXTGEN_STAND_DOWN:-0}" != 1 ] && die "refusing: the standing install is on this machine; scripts/home-stand.sh down --yes removes it"
	if command -v vgs >/dev/null && vgs "$VG" >/dev/null 2>&1; then
		for lv in $(lvs --noheadings -o lv_path "$VG" 2>/dev/null); do
			findmnt -rn -S "$lv" >/dev/null && die "refusing: $lv is mounted"
			findmnt -rn -S "$(readlink -f "$lv")" >/dev/null && die "refusing: $lv is mounted"
		done
		vgremove -qq -f "$VG" >/dev/null
	fi
	dev=""
	command -v losetup >/dev/null && dev=$(loopdev || true)
	if [ -n "$dev" ]; then
		pvremove -qq -f "$dev" >/dev/null 2>&1 || true
		losetup -d "$dev"
	fi
	for u in $UNITS; do
		[ -f "$UNITDIR/$u" ] || continue
		systemctl disable --now "$u" >/dev/null 2>&1 || true
		rm -f "$UNITDIR/$u"
	done
	systemctl daemon-reload
	for p in "$TB/pebble/pebble.pid" "$TB/dns/named.pid"; do
		if alive "$p"; then
			kill "$(cat "$p")"
			for _ in $(seq 25); do alive "$p" || break; sleep 0.2; done
		fi
	done
	rm -rf "$BIND_DIR"
	# LVM keeps copies of each group's metadata in /etc/lvm; they are ours only for our group.
	rm -f /etc/lvm/backup/"$VG" /etc/lvm/archive/"$VG"_*.vg
	if [ -s "$TB/installed-packages" ]; then
		# shellcheck disable=SC2046
		DEBIAN_FRONTEND=noninteractive apt-get purge -yq $(cat "$TB/installed-packages") >/dev/null
		say "purged: $(tr '\n' ' ' <"$TB/installed-packages")"
		# With lvm2 purged, what is left in /etc/lvm is empty directories it made.
		if grep -qx lvm2 "$TB/installed-packages"; then
			rmdir /etc/lvm/archive /etc/lvm/backup /etc/lvm 2>/dev/null || true
		fi
	fi
	rm -rf "$TB"
	say "test bed removed"
	;;
*) die "usage: testbed.sh up|status|down|units|provider-unit POST -- CMD..." ;;
esac

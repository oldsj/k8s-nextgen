#!/usr/bin/env bash
# A route from a real ngd to a client that checks everything (PLAN.md, B10): under the cluster's own
# domain, and under one whose certificate and DNS records come from outside.
#
# Usage, as root: names.sh BIN
#
#   PARTS   "own", "outside" or both (default "own outside"), each of which runs alone
#   BIN     holds ngd, ng-agent, ng-super, ng-edge, ng-fakenode and the bundle's mkfs.erofs
#           (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs what secrets.sh needs, openssl and curl. It gives the machine 192.0.2.7 for as long as it runs,
# on a link of its own, and makes a second machine, which is a network namespace. The part "outside" needs
# dig, nsupdate and what BIND's libraries need (bind9-dnsutils), and fetches two programs, which it
# runs from a folder: named from the distribution's signed archive, or NAMED, and Pebble, an ACME authority
# for tests, by its hash. It asks no other authority and no other name server.
#
# own:
#
#   1. a gateway whose address the machine does not have, and then one whose port another program has:
#      each is told, with what it takes, and ends when the page is served;
#   2. the root comes from the gateway over plain HTTP and from the API, and a route's plan has its
#      fingerprint. It vouches for the cluster's domain and nothing else. A client that has it and checks
#      everything gets the page, and one that is not signed in is sent to the sign-in host;
#   3. a second machine with the line for its hosts file and the root, compared by its fingerprint, gets the
#      page by name, and without the root nothing. Two people sign a browser in, each by the code that it
#      shows; a third one's shows its code for as long as nobody admits it. Who has no role on a route's
#      tenant any more is let in no more, though signed in. A sign-in ends by command, by a sign-out
#      at one of two gateways, and with its person's token while nobody calls the API;
#   4. the key's file is removed and ngd killed, also between the key's sealing and the entry that names
#      it: each time there is one certificate again, under the same root, with nobody asked. Until then
#      the one before is served, also while no other can be made yet: no request fails. Who is signed in
#      stays so;
#   5. certificates are renewed, by times made shorter, while a client asks without a pause: no request
#      fails, and the keys that nothing uses are gone;
#   6. another node, whose agent cannot sign people in, is sent its gateway alone: no route that needs a
#      sign-in, and no key of a name that it does not serve;
#   7. the route and the domain are deleted, and nothing is served.
#
# Ends NAMES PASS or NAMES FAIL. The break: `Who::lets_in` lets in anyone who is signed in to a route of
# members.
#
# outside, with every length of time shorter by ten:
#
#   1. a zone and a key that are wrong are told before any order is made;
#   2. a domain, a gateway and a route are declared at once: the page is served under the authority's
#      certificate, and the names lead to the gateway, though the zone has a wildcard for them;
#   3. a record that somebody else wrote is told and left, also when it comes beside ours;
#   4. the gateway moves, and its records with it;
#   5. the certificate is renewed by the authority's advice, and no request fails;
#   6. the key is lost, and ngd is killed once the order for another is known and again once its values are
#      in the zone: it was one order, and no value is left;
#   7. the domain is given to another authority, which refuses: it is told in its words, orders wait a pause
#      that grows, and the old certificate is served;
#   8. the authority and the name server are stopped: what is served is served, and once they are back the
#      certificate is renewed;
#   9. the domain is deleted once its records are gone, and the zone holds what it held before.
#
# Ends OUTSIDE PASS or OUTSIDE FAIL. The break: `judged` in ng-outside/src/dns.rs finds nothing foreign.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
PEBBLE_VERSION=v2.10.3
PEBBLE_arm64=1dc8fa9b1dd68529eb62fe685d3a40d5929cea8a17fefbff0940aed0901a1a47
PEBBLE_amd64=7e33cf3e426b67e9e647c44e8cc91683caa8ab331f7a99e5e27fcee291c4c7e2

outside() {
	local arch hash
	arch=$(dpkg --print-architecture)
	hash=PEBBLE_$arch
	FETCHED=$(mktemp -d /var/tmp/ngoutside.XXXXXX)
	trap 'rm -rf "$FETCHED"' EXIT
	cd "$FETCHED"
	curl -sSfL -o pebble.tgz "https://github.com/letsencrypt/pebble/releases/download/$PEBBLE_VERSION/pebble-linux-$arch.tar.gz"
	echo "${!hash}  pebble.tgz" | sha256sum -c --quiet
	tar -xzf pebble.tgz
	export PEBBLE="$FETCHED/pebble-linux-$arch/linux/$arch/pebble"
	chmod 755 "$PEBBLE"
	if [ -z "${NAMED:-}" ]; then
		apt-get download -qq bind9 bind9-libs 2>/dev/null
		for package in ./*.deb; do dpkg -x "$package" bind; done
		export NAMED="$FETCHED/bind/usr/sbin/named" LIBS
		LIBS=$(dirname "$(find "$FETCHED/bind/usr/lib" -name 'libisc-*.so' | head -1)")
	fi
	echo "nameserver 192.0.2.53" >resolv.conf
	# The name server is the machine's own for this script alone: its mounts are seen by nobody else.
	unshare -m bash -c 'mount --bind resolv.conf /etc/resolv.conf && exec python3 -I "$@"' - "$HERE/agent/outside_run.py" "$1"
}

BIN=$(cd "$1" && pwd)
for part in ${PARTS:-own outside}; do
	case $part in
	own) python3 -I "$HERE/agent/names_run.py" "$BIN" ;;
	outside) outside "$BIN" ;;
	*) echo "names.sh: no part $part" >&2 && exit 2 ;;
	esac
done

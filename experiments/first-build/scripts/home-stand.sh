#!/usr/bin/env bash
# The standing install on the trial machine (plans/home-trial.md, "Build log: the standing
# install"): the server, the agent and the gateway as systemd units, with the test bed and the
# test identity provider as units beside them, serving through the built-in gateway a static
# page and the example Postgres app behind a signed-in route. Unlike the other home scripts it
# leaves the install running, and everything comes back after a reboot with no hand.
#
#   . ../local.env; scripts/home-stand.sh up        build, copy, install or update, declare
#   . ../local.env; scripts/home-stand.sh check [--wait SECS]
#                                                   from the laptop: one PASS or FAIL line each
#   . ../local.env; scripts/home-stand.sh down --yes [--volumes]
#                                                   remove all of it with the store; the volumes
#                                                   stay unless --volumes (plans/recoverable.md,
#                                                   decision 10)
#
# down keeps the stand's logical volumes, labelled by the agent with each volume's name, so
# Postgres's data outlives the store. A later up then makes a new store whose agent finds each
# labelled volume and makes no empty one beside it: pg is reported missing (R0112) until the
# volume is adopted (install.sh install --adopt-volume home/pg-data) or set aside by hand. Every
# check that starts from clean passes --volumes, which removes them as before.
#
# From local.env: TRIAL_SSH (the machine, root or passwordless sudo). HOME_STAND_VG is the
# machine's volume group (default nextgen). On the laptop, up writes HOME_STAND_DIR (default
# ~/.nextgen-stand): the test root (test-root.pem), the owner's token (owner.token), the stand's
# names (stand.env), a nextgen binary for the laptop, and the count the last passing check
# ended at (last-count). check reads only those, and ssh for the provider's hop. Addresses are
# never printed.
#
# On the machine everything of the stand's own is under /var/lib/nextgen-stand (scripts, the
# binary, state, the test bed). install.sh still owns /etc/nextgen, /var/lib/nextgen,
# /usr/local/bin/nextgen and the nextgen-* units, and testbed.sh the ng-testbed-* units and
# /var/lib/bind/ng-testbed. up marks the machine live (/etc/nextgen/live) before it changes
# anything, and notes that the marker is the stand's own (state/live-ours). The other home
# scripts refuse a machine marked live at the top of their machine half, before any clean step,
# and so do install.sh remove, testbed.sh and nextgen agent clean, in every copy of them
# (plans/home-trial.md, "Fix round"). This script, and testbed.sh with NEXTGEN_STAND=1, accept
# the marker when the stand's note is beside it. down takes the marker away first. While the
# stand's marker (state/installed) is there, this tree's install.sh remove and testbed.sh down
# refuse as well; down sets NEXTGEN_STAND_DOWN=1 to pass them.
#
# Test names and the test authority: the domain's declaration is scripts/home-trial/stand/
# domain.json and the identity provider's is stand/idp.json, one file each. While domain.json
# holds the placeholder DNS_SERVER, up runs the test bed (BIND and Pebble); while idp.json holds
# PROVIDER_ROOT, up runs the test identity provider on the machine's loopback, with the test
# hooks that let the control plane and the gateway reach it. A real domain and a real provider
# are those two files changed, with their secrets set (plans/home-trial.md, "For the owner").
#
# A raise (plans/recoverable.md, C1). When up finds that the new build refuses the stand's store
# (a release or a seed that does not bring it forward), it does not fail and does not run down:
# it raises the stand with install.sh fresh, which keeps the volumes, the image cache and the
# secrets on the machine, with leave to adopt the stand's volumes (home/pg-data, home/pg-dumps),
# and then declares everything as usual. To know, it stops the server for a copy of its store,
# starts it again, and starts the new build on the copy for at most 60 s (the copy is removed
# after): a store it refuses is raised; a store it opens is brought forward by the install, as
# before; one that does neither in the time stops up with nothing installed. A raise in
# progress (fresh's record, /var/lib/nextgen-raise) is carried on by the next up from the stage
# it reached, whatever stopped it (a kill, a dropped link, a reboot); the live marker it owes is
# put back first, the secrets are adopted before up's own `secret show || secret generate`, and
# state/raised is written once, when it is done. The machine's half of up runs in a session of
# its own, so a dropped link does not stop it. One run at a time: up, raise and down take a lock
# on the machine (/run/nextgen-stand.lock), and a second run says which one runs and since when,
# and touches nothing, not even up.log. Each up prints the last raise the machine holds, so the
# laptop learns of a raise whose up it did not see to the end.
# check then gains a line: the count goes on from the last passing check before the raise, so
# the stand's data are from before it. `node raise` is the same step alone.
#
# The machine's half is this file run as root: home-stand.sh node CMD, with CMD up, raise, down,
# provider-post (the provider unit's step after each start) or authorize (check's provider hop).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SD=/var/lib/nextgen-stand
say() { printf '%s\n' "$*"; }

if [ "${1:-}" != node ]; then
	# ---- the laptop ---------------------------------------------------------------------
	CMD=${1:-}
	H=${TRIAL_SSH:-}
	VG=${HOME_STAND_VG:-nextgen}
	LD=${HOME_STAND_DIR:-$HOME/.nextgen-stand}
	die() { say "FAIL: $*" >&2; exit 1; }
	[ -n "$H" ] || die "TRIAL_SSH must be set (source experiments/local.env)"
	case $H in *orb* | *"${STAGE4_VM:-no-stage4-vm}"*) die "refusing: TRIAL_SSH names the stage 4 machine" ;; esac
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=3"
	r() { ssh $SSHO "$H" "sudo -n env VG=$VG bash $SD/scripts/home-stand.sh node $*"; }
	case $CMD in
	up)
		case $(ssh $SSHO "$H" uname -m) in
		x86_64 | amd64) ARCH=amd64 ;;
		aarch64 | arm64) ARCH=arm64 ;;
		*) die "the machine does not answer ssh, or is neither amd64 nor arm64" ;;
		esac
		COMMIT="$(cd "$ROOT" && git rev-parse --short HEAD) with $(cd "$ROOT" && git status --short . | wc -l | tr -d ' ') files changed in the tree"
		BINL=$ROOT/bin/nextgen-linux-$ARCH
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || die "go build"
		mkdir -p "$LD" && chmod 700 "$LD"
		(cd "$ROOT" && nice -n 19 go build -p 2 -o "$LD/nextgen" ./cmd/nextgen) || die "go build for the laptop"
		(cd "$ROOT" && python3 -I examples/home3/make.py) || die "examples/home3/make.py"
		busy=$(ssh $SSHO "$H" "sudo -n sh -c 'if [ -e /run/nextgen-stand.lock ] && ! flock -n /run/nextgen-stand.lock true; then cat /run/nextgen-stand.lock; fi'") || die "the machine does not answer ssh"
		[ -z "$busy" ] || die "a raise or an up is running on the machine ($busy); nothing was copied. Wait for it to end (its log is $SD/up.log there), then run up again"
		{ COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT" -cf - scripts/home-stand.sh scripts/home-trial examples/postgres examples/home3 2>/dev/null |
			ssh $SSHO "$H" "sudo -n mkdir -p -m 700 $SD && sudo -n rm -rf $SD/scripts $SD/examples && sudo -n mkdir -p $SD/bin && sudo -n tar -C $SD -xf - 2>/dev/null" &&
			ssh $SSHO "$H" "sudo -n tee $SD/bin/nextgen.new >/dev/null && sudo -n chmod 755 $SD/bin/nextgen.new && sudo -n mv -f $SD/bin/nextgen.new $SD/bin/nextgen" <"$BINL"; } ||
			die "copying to the machine"
		say "== up, built from $COMMIT"
		# The machine's half runs in a session of its own, writing to a file on the machine, so a
		# dropped link ends only the tail that shows it here; up run again carries a raise on.
		ssh $SSHO "$H" "sudo -n env VG=$VG bash $SD/scripts/home-stand.sh node detach up" | tee "$LD/up.out"
		rc=${PIPESTATUS[0]}
		# A raise this laptop has not recorded (this up's, or one whose up it did not see end): the
		# count of the last passing check before it is what check holds the data to.
		last=$(grep -a '^   last raise: ' "$LD/up.out" | tail -1 | sed 's/^   last raise: //')
		if [ -n "$last" ] && [ "$last" != "$(cat "$LD/raised" 2>/dev/null)" ]; then
			printf '%s\n' "$last" >"$LD/raised"
			cp "$LD/last-count" "$LD/count-before-raise" 2>/dev/null || : >"$LD/count-before-raise"
		fi
		[ "$rc" = 0 ] || die "up on the machine (its log is $SD/up.log there; if the link dropped, the machine's half goes on: run up again once it ends, and it carries a raise on)"
		ssh $SSHO "$H" "sudo -n cat $SD/state/test-root.pem" >"$LD/test-root.pem" || die "reading the test root"
		(umask 077 && ssh $SSHO "$H" "sudo -n cat /etc/nextgen/owner.token" >"$LD/owner.token") || die "reading the owner's token"
		ssh $SSHO "$H" "sudo -n sh -c 'printf \"ADDR=%s\nZONE=%s\n\" \"\$(cat $SD/state/addr)\" \"\$(cat $SD/state/zone)\"'" >"$LD/stand.env" || die "reading the names"
		. "$LD/stand.env"
		say "on the laptop, in $LD: test-root.pem, owner.token, stand.env, nextgen"
		say "names: page.$ZONE (public), app.$ZONE (signed in), sign-in.$ZONE"
		;;
	check)
		WAIT=0
		[ "${2:-}" = --wait ] && WAIT=${3:-600}
		[ -f "$LD/stand.env" ] && [ -f "$LD/test-root.pem" ] || die "no $LD/stand.env or test-root.pem: run up first"
		. "$LD/stand.env"
		RF=$LD/test-root.pem
		PAGE=page.$ZONE APP=app.$ZONE SIGN=sign-in.$ZONE
		W=$(mktemp -d "${TMPDIR:-/tmp}/home-stand.XXXXXX")
		trap 'rm -rf "$W"' EXIT
		N=0 HD=/dev/null B=/dev/null CODE=""
		req() {
			N=$((N + 1))
			HD=$W/$N.h B=$W/$N.b
			CODE=$(curl -sS -m 10 --cacert "$RF" --resolve "$PAGE:443:$ADDR" --resolve "$APP:443:$ADDR" --resolve "$SIGN:443:$ADDR" \
				-o "$B" -D "$HD" -w '%{http_code}' "$@" 2>>"$W/curl.err") || true
		}
		loc() { tr -d '\r' <"$HD" | awk 'tolower($1)=="location:"{print $2}' | tail -1; }
		# visit: the visit number, or nothing. It runs in $( ), so its page and status are kept in
		# $W/last.b and $W/last.code for the caller.
		visit() {
			req -b "$W/jar" "https://$APP/"
			cp "$B" "$W/last.b" && printf '%s' "$CODE" >"$W/last.code"
			[ "$CODE" = 200 ] && sed -n 's/.*Visit number \([0-9]*\)\..*/\1/p' "$B"
		}
		# one: the three checks, each line into $W/out; the number failed is its exit status.
		one() {
			local f=0 hop="" n1="" n2="" prev
			: >"$W/out" && : >"$W/jar" && : >"$W/curl.err"
			req "https://$PAGE/"
			if [ "$CODE" = 200 ] && grep -q hello "$B"; then
				say "PASS the static page https://$PAGE/ answers 200, its certificate verified against the test root: \"$(head -c 80 "$B" | tr -d '\n')\"" >>"$W/out"
			else
				f=$((f + 1))
				say "FAIL the static page https://$PAGE/: HTTP ${CODE:-none} $(grep "^curl:" "$W/curl.err" | tail -1 | cut -c1-120)" >>"$W/out"
			fi
			# The sign-in's four hops, as scripts/home-sign-in.sh has them, with no person and no
			# browser: the app, the provider (on the machine's loopback, so over ssh), the callback
			# on the sign-in host, the hand-over.
			req -b "$W/jar" -c "$W/jar" -H 'Accept: text/html' "https://$APP/"
			AUTH=$(loc)
			if [ "$CODE" != 302 ] || [ -z "$AUTH" ]; then
				hop="the app answered ${CODE:-nothing}, not 302 to the provider"
			else
				read -r pc CB < <(printf '%s\n' "$AUTH" | r authorize 2>/dev/null)
				if [ "${pc:-}" != 302 ] || [ -z "${CB:-}" ]; then
					hop="the provider answered ${pc:-nothing}, not 302 to the callback"
				else
					req "$CB"
					DONE=$(loc)
					if [ "$CODE" != 303 ] || [ -z "$DONE" ]; then
						hop="the callback on $SIGN answered ${CODE:-nothing}, not 303"
					else
						req -b "$W/jar" -c "$W/jar" "$DONE"
						[ "$CODE" = 303 ] || hop="the hand-over answered ${CODE:-nothing}, not 303"
					fi
				fi
			fi
			: >"$W/last.b" && : >"$W/last.code"
			[ -z "$hop" ] && n1=$(visit)
			if [ -z "$hop" ] && [ -n "$n1" ] && grep -q 'Hello, test-person-1\.' "$W/last.b"; then
				say "PASS the signed-in page https://$APP/ answers after the sign-in hops (app 302, provider 302, callback 303, hand-over 303): \"$(sed 's/<[^>]*>/ /g' "$W/last.b" | tr -s ' ' | sed 's/^ //' | tr -d '\n')\"" >>"$W/out"
			else
				f=$((f + 1))
				say "FAIL the signed-in page https://$APP/: ${hop:-after the hops, HTTP $(cat "$W/last.code"): $(sed 's/<[^>]*>/ /g' "$W/last.b" | tr -s ' ' | head -c 100)}" >>"$W/out"
			fi
			[ -n "$n1" ] && n2=$(visit)
			# The count must go on from the last passing check: a count that starts again means
			# Postgres's data were lost. A visit in between only raises it.
			prev=$(cat "$LD/last-count" 2>/dev/null)
			if [ -n "$n1" ] && [ "$n2" = $((n1 + 1)) ] && { [ -z "$prev" ] || [ "$n1" -gt "$prev" ]; }; then
				say "PASS a second visit counts one more, and the count goes on from the last passing check: $n1, then $n2 (the last passing check ended at ${prev:-none: this is the first})" >>"$W/out"
				printf '%s\n' "$n2" >"$LD/last-count"
			elif [ -n "$n1" ] && [ -n "$prev" ] && [ "$n1" -le "$prev" ]; then
				f=$((f + 1))
				say "FAIL the count did not go on: $n1, then ${n2:-nothing}, but the last passing check ended at $prev (Postgres's data lost or replaced?)" >>"$W/out"
			else
				f=$((f + 1))
				say "FAIL a second visit: ${n1:-no first visit}, then ${n2:-nothing}" >>"$W/out"
			fi
			# After a raise (plans/recoverable.md, C1): the data are from before it when the count
			# goes on from the last passing check before the raise.
			if [ -f "$LD/raised" ]; then
				before=$(cat "$LD/count-before-raise" 2>/dev/null)
				if [ -n "$n1" ] && [ -n "$before" ] && [ "$n1" -gt "$before" ]; then
					say "PASS the stand's data are from before the raise ($(cat "$LD/raised")): down was not run, and the count goes on from $before, the last passing check before it, at $n1" >>"$W/out"
				else
					f=$((f + 1))
					say "FAIL the stand was raised ($(cat "$LD/raised")), and the count ${n1:-(none)} does not go on from ${before:-(no count before the raise)}" >>"$W/out"
				fi
			fi
			return $f
		}
		t0=$(date +%s)
		until one; do
			[ $(($(date +%s) - t0)) -ge "$WAIT" ] && break
			sleep 5
		done
		cat "$W/out"
		fails=$(grep -c '^FAIL' "$W/out")
		[ "$WAIT" != 0 ] && say "(the last try, $(($(date +%s) - t0)) s after the first)"
		say "check: $(grep -c '^PASS' "$W/out") passed, $fails failed"
		[ "$fails" = 0 ]
		exit $?
		;;
	down)
		[ "${2:-}" = --yes ] || die "down removes the stand with its store (and with --volumes, its volumes and Postgres's data): run it as down --yes [--volumes]"
		case ${3:-} in "" | --volumes) ;; *) die "usage: home-stand.sh down --yes [--volumes]" ;; esac
		r down ${3:-} || die "down on the machine"
		rm -rf "$LD"
		say "removed $LD"
		;;
	*) die "usage: home-stand.sh up | check [--wait SECS] | down --yes [--volumes]" ;;
	esac
	exit 0
fi

# ---- the machine, as root ---------------------------------------------------------------
set -o pipefail
BIN=$SD/bin/nextgen
NX=/usr/local/bin/nextgen
ST=$SD/state
DECL=$SD/scripts/home-trial/stand
TB=$SD/scripts/home-trial/testbed.sh
INSTALL=$SD/scripts/home-trial/install.sh
export TESTBED_DIR=$SD/testbed TESTBED_NO_VG=1
VG=${VG:-nextgen}
NODE=node-1
T=home
LIVE=/etc/nextgen/live
# The test provider's settings for the server and the agent: a systemd drop-in of the stand's own.
DROPIN=stand-test-hooks.conf
DROPIN_SERVER=/etc/systemd/system/nextgen-server.service.d
DROPIN_AGENT=/etc/systemd/system/nextgen-agent.service.d
die() { say "FAIL $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
# One run at a time (up, raise, down): a lock outside the folders a raise moves. A run handed
# the lock by node detach holds it already on descriptor 9. A second run touches nothing.
LOCK=/run/nextgen-stand.lock
case ${2:-} in
up | raise | down | detach)
	{ true >&9; } 2>/dev/null || exec 9>>"$LOCK"
	if ! flock -n 9; then
		say "refusing: a raise or an up is running on this machine ($(cat "$LOCK" 2>/dev/null)); nothing was touched. Wait for it to end (pgrep -f 'home-stand.sh node'; its log is $SD/up.log), then run up again" >&2
		exit 75
	fi
	printf 'home-stand.sh node %s, pid %s, since %s\n' "$2" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$LOCK"
	;;
esac
# The live marker is the stand's own only with the stand's note beside it; any other is refused.
[ -e "$LIVE" ] && [ ! -e "$ST/live-ours" ] && die "refusing: $LIVE marks this machine live, and the stand did not put it there"
export NEXTGEN_STAND=1
OUT=""
nx() {
	local rc
	OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$NX" "$@" --server http://127.0.0.1:7600 2>&1)
	rc=$?
	printf '$ nextgen %s\n%s\n' "$*" "$OUT" >>"$ST/outputs"
	return $rc
}
waitfor() {
	local secs=$1 pat=$2 i=0
	shift 2
	until nx "$@" && printf '%s\n' "$OUT" | grep -Eq -- "$pat"; do
		i=$((i + 1))
		[ $i -gt $((secs * 2)) ] && return 1
		sleep 0.5
	done
}
# fill FILE KEY=VALUE...: the declaration with each field that is exactly KEY replaced by VALUE
# (@PATH: the file's content), and ".ZONE" in any other field by ".$ZONE".
fill() {
	python3 -I - "$@" <<'PY'
import json, sys
values = {}
for a in sys.argv[2:]:
    k, v = a.split("=", 1)
    values[k] = open(v[1:]).read() if v.startswith("@") else v
doc = json.load(open(sys.argv[1]))
zone = values.get("ZONE", "")
for c in doc["changes"]:
    for k, v in c["fields"].items():
        if isinstance(v, str):
            c["fields"][k] = values[v] if v in values else (v.replace(".ZONE", "." + zone) if zone else v)
print(json.dumps(doc))
PY
}
# field FILE NAME: a field of the first change of a declaration.
field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["changes"][0]["fields"][sys.argv[2]])' "$1" "$2"; }
ZONE=$(field "$DECL/domain.json" domain)
ISSUER=$(field "$DECL/idp.json" issuer)
TEST_BED=0 TEST_IDP=0
grep -q '"DNS_SERVER"' "$DECL/domain.json" && TEST_BED=1
grep -q '"PROVIDER_ROOT"' "$DECL/idp.json" && TEST_IDP=1

# The stand's volumes, and any other volume named one a line in $ST/adopt-volumes (a workload
# declared on the stand by hand, such as an app's). Each install of up gives the agent leave to
# adopt one of them while the node holds a logical volume labelled with its name that is none
# of the running store's volumes: after a raise, until the declarations have it adopted, and for
# a name added to the file later, at the next up. Once adopted the leave is not given again.
STAND_VOLUMES="$T/pg-data $T/pg-dumps"
[ -f "$ST/adopt-volumes" ] && STAND_VOLUMES="$STAND_VOLUMES $(grep -v '^#' "$ST/adopt-volumes" | tr '\n' ' ')"
LEAVE=()
leaveflags() {
	LEAVE=()
	local v t
	if ! "$BIN" agent volumes --volume-group "$VG" --json >"$ST/node-volumes.json" 2>/dev/null; then
		for v in $STAND_VOLUMES; do LEAVE+=(--adopt-volume "$v"); done
		return 0
	fi
	: >"$ST/store-volumes"
	for t in $(for v in $STAND_VOLUMES; do printf '%s\n' "${v%/*}"; done | sort -u); do
		nx list volume --tenant "root/$t" && printf '%s\n' "$OUT" | awk 'NF { print $2 }' >>"$ST/store-volumes"
	done
	for v in $(python3 -I - "$ST/node-volumes.json" "$ST/store-volumes" $STAND_VOLUMES <<'PY'
import json, sys
node = json.load(open(sys.argv[1]))
store = set(open(sys.argv[2]).read().split())
for name in sys.argv[3:]:
    if any(l["name"] == name and not l["aside"] and l["id"] not in store for l in node):
        print(name)
PY
	); do LEAVE+=(--adopt-volume "$v"); done
	return 0
}
# The record install.sh fresh keeps while a raise is in progress, and keeps beside when done.
RAISE=/var/lib/nextgen-raise
# runfresh ARGS: install.sh fresh, its lines shown; a failure stops up, and the next up carries
# the raise on from its record.
runfresh() {
	local rc
	bash "$INSTALL" fresh "$@" >"$ST/fresh.out" 2>&1
	rc=$?
	sed 's/^/   /' "$ST/fresh.out"
	[ "$rc" = 0 ] || die "install.sh fresh stopped (exit $rc): $(tail -1 "$ST/fresh.out"). Run up again: it carries the raise on from $RAISE"
}
# recordraised: each raise done (fresh's record kept beside) is written in state/raised once.
recordraised() {
	local d stamp n=0
	for d in "$RAISE".done-*; do
		# A record marked raised was reported already, or was left by a down.
		[ -d "$d" ] && [ ! -e "$d/raised" ] || continue
		stamp=${d##*.done-}
		if ! grep -qF "nextgen.old-$stamp" "$ST/raised" 2>/dev/null; then
			printf '%s, the old store at /var/lib/nextgen.old-%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$stamp" >>"$ST/raised"
			sync
			say "   raised: $(tail -1 "$ST/raised")"
			n=$((n + 1))
		fi
		: >"$d/raised"
	done
	[ "$n" -gt 0 ]
}
# raise: when the stand's store is one the new build $BIN refuses, set it aside with install.sh
# fresh, keeping the volumes, the image cache and the secrets, with leave to adopt the stand's
# volumes; or carry on a raise in progress from fresh's record. Returns 0 when a raise was
# finished in this run, 3 when there was none to make.
raise() {
	local key try=$ST/raise-try rc i=0 copy L=() v
	if [ -d "$RAISE" ]; then
		# A raise in progress: never asked again whether the new build opens the store (it may be
		# half set aside); fresh carries it on from its record, with the record's binary and leave.
		say "   a raise is in progress ($RAISE, stage $(cat "$RAISE/stage" 2>/dev/null)): carrying it on"
		runfresh
		recordraised
		return 0
	fi
	if ! { [ -e "$ST/installed" ] && [ -e /etc/systemd/system/nextgen-server.service ] && [ -d /var/lib/nextgen/server ]; }; then
		recordraised && return 0
		return 3
	fi
	key=$(sed -n 's/^NEXTGEN_SECRET_KEY=//p' /etc/nextgen/server.env | tail -1)
	# The trial is on a copy of the store, taken with the server stopped: even a refused start
	# writes (a new election term), and the store itself is the old build's until fresh.
	copy=$(mktemp -d /var/tmp/stand-raise-try.XXXXXX) || return 1
	systemctl stop nextgen-server || return 1
	cp -a /var/lib/nextgen/server/. "$copy/" || { rm -rf "$copy"; systemctl start nextgen-server; return 1; }
	systemctl reset-failed nextgen-server 2>/dev/null
	systemctl start nextgen-server || { rm -rf "$copy"; return 1; }
	rm -f "$copy/nextgen.addr"
	"$BIN" server --dir "$copy" --tokens /etc/nextgen/tokens --listen 127.0.0.1:0 --listen-tls 127.0.0.1:0 --secret-key "${key:-/etc/nextgen/secrets.key}" >"$try.out" 2>"$try.err" 9>&- &
	local pid=$!
	while kill -0 "$pid" 2>/dev/null && [ ! -s "$copy/nextgen.addr" ]; do
		i=$((i + 1))
		[ $i -gt "${HOME_STAND_TRIAL_TENTHS:-600}" ] && break
		sleep 0.1
	done
	if kill -0 "$pid" 2>/dev/null; then
		kill -KILL "$pid" 2>/dev/null
		wait "$pid" 2>/dev/null
		if [ -s "$copy/nextgen.addr" ]; then
			rm -rf "$copy" "$copy.lock"
			say "   the new build opens the stand's store: no raise"
			recordraised && return 0
			return 3
		fi
		rm -rf "$copy" "$copy.lock"
		# Neither opened nor refused in the time (F4): nothing is installed; the old server runs.
		die "the new build neither opened nor refused a copy of the stand's store in $((${HOME_STAND_TRIAL_TENTHS:-600} / 10)) s; nothing was installed, and the old server runs again: $(tail -2 "$try.err" | tr '\n' ' ')"
	fi
	wait "$pid"
	rc=$?
	rm -rf "$copy" "$copy.lock"
	if [ "$rc" = 0 ] || ! grep -q "on a new directory" "$try.err"; then
		die "the new build could not open the stand's store, and not for a release (exit $rc): $(tail -2 "$try.err")"
	fi
	say "   the new build refuses the stand's store: $(grep -o 'nextgen server: .*' "$try.err" | tail -1 | cut -c17-300)"
	# The old server, for fresh's record: what runs, and whose each volume is (F5). If it does not
	# answer, nothing is raised: fresh would have only the labels and the highest versions.
	i=0
	until nx status >/dev/null; do
		i=$((i + 1))
		[ $i -gt 60 ] && die "the old server does not answer after the trial; nothing was raised. Look at it (journalctl -u nextgen-server), then run up again"
		sleep 0.5
	done
	for v in $STAND_VOLUMES; do L+=(--adopt-volume "$v"); done
	runfresh --bin "$BIN" --allow-live "${L[@]}"
	recordraised
	return 0
}
# install_new FLAGS: up's install, with the leave of leaveflags and systemd's start limit
# cleared first (a refused or repeated start just before must not stop it).
install_new() {
	leaveflags
	systemctl reset-failed nextgen-server.service nextgen-agent.service nextgen-gateway.service 2>/dev/null
	bash "$INSTALL" install --bin "$BIN" --node "$NODE" --volume-group "$VG" --server-flags "$1" "${LEAVE[@]}" >"$ST/install.out" 2>&1 ||
		die "install.sh: $(tail -5 "$ST/install.out")"
	say "   installed${LEAVE[*]:+, with leave: ${LEAVE[*]}}"
}
# A raise in progress owes the live marker: it is put back first, and not taken as the stand's.
putlive() {
	if [ -e "$RAISE/live" ] && [ ! -e "$LIVE" ]; then
		install -d -m 700 /etc/nextgen && : >"$LIVE" && sync
		say "   the live marker put back at $LIVE: the raise in progress owes it"
	fi
}

case ${2:-} in
detach)
	# The laptop's way in: the lock is taken above before up.log is touched, and handed to the
	# run in a session of its own; this shows its log until it ends. A dropped link ends only this.
	case ${3:-} in up | raise) ;; *) die "usage: home-stand.sh node detach up | raise" ;; esac
	: >"$SD/up.log"
	setsid bash "$0" node "$3" >>"$SD/up.log" 2>&1 </dev/null &
	p=$!
	exec 9>&-
	tail --pid=$p -n +1 -f "$SD/up.log"
	wait $p
	exit $?
	;;
raise)
	# The raise and up's install after it, as up runs them, without the test bed's settings.
	mkdir -p "$ST" && chmod 700 "$SD" "$ST"
	putlive
	raise
	rc=$?
	case $rc in 0 | 3) ;; *) die "the raise" ;; esac
	install_new "$(sed -n 's/^NEXTGEN_SERVER_FLAGS=//p' /etc/nextgen/server.env 2>/dev/null | tail -1)"
	: >"$ST/installed"
	exit $rc
	;;
up)
	vgs "$VG" >/dev/null 2>&1 || die "no volume group $VG"
	mkdir -p "$ST" && chmod 700 "$SD" "$ST"
	# An installation the stand did not make: stopped, and moved aside under a dated name with
	# nothing of it deleted (the owner: rebuild "keeping the old store directory beside the new
	# one"). Its logical volumes stay in the volume group.
	if [ ! -e "$ST/installed" ] && { [ -e /etc/nextgen ] || [ -e /var/lib/nextgen ]; }; then
		stamp=$(date +%Y%m%d-%H%M%S)
		if [ -e /etc/systemd/system/nextgen-server.service ]; then bash "$INSTALL" remove >>"$ST/moved-aside" 2>&1 || die "stopping the old installation: $(tail -3 "$ST/moved-aside")"; fi
		for m in $(findmnt -rn -o TARGET | grep '^/var/lib/nextgen/' | sort -r); do umount "$m" || die "cannot unmount $m"; done
		for d in /var/lib/nextgen /etc/nextgen; do
			[ -e "$d" ] || continue
			mv "$d" "$d.old-$stamp" || die "moving $d aside"
			say "   moved aside: $d -> $d.old-$stamp" | tee -a "$ST/moved-aside"
		done
	fi
	# The logical volumes that are not the stand's, which down leaves: those in the group before
	# its first install. A stand from before this record counts as its own only the volumes its
	# agent has mounted now.
	if [ ! -e "$ST/lvs-before" ]; then
		for lv in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep '^ngv-'); do
			[ -e "$ST/installed" ] && findmnt -rn -S "$(readlink -f "/dev/$VG/$lv")" >/dev/null && continue
			say "$lv"
		done >"$ST/lvs-before.new" && mv "$ST/lvs-before.new" "$ST/lvs-before"
	fi
	say "   logical volumes that are not the stand's, which down leaves: $(wc -l <"$ST/lvs-before" | tr -d ' ')"
	# The machine is marked live before anything else of the stand's is made, so that no other
	# script's clean step takes it away. A marker a raise in progress owes is put back as it was.
	putlive
	if [ ! -e "$LIVE" ]; then
		install -d -m 700 /etc/nextgen
		: >"$ST/live-ours" && : >"$LIVE" && sync
	fi
	say "   marked live: $LIVE (the stand's own)"
	# The gateway's address: the machine's IPv4 address on its default route, at each up.
	dev=$(ip -4 route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
	ADDR=$(ip -4 -o addr show dev "$dev" scope global | awk '{ split($4, a, "/"); print a[1]; exit }')
	[ -n "$ADDR" ] || die "no IPv4 address on the default route"
	printf '%s' "$ZONE" >"$ST/zone"
	printf '%s' "$ADDR" >"$ST/addr"
	say "   on $(uname -m), $(runsc --version 2>&1 | head -1); volume group $VG; test bed $TEST_BED, test provider $TEST_IDP"
	sflags=""
	if [ "$TEST_BED" = 1 ]; then
		TESTBED_DNS_LOCAL=127.0.0.1 bash "$TB" up >"$ST/tb.env" 2>"$ST/tb.err" || die "testbed.sh up: $(tail -3 "$ST/tb.err")"
		bash "$TB" units >>"$ST/tb.err" 2>&1 || die "testbed.sh units: $(tail -3 "$ST/tb.err")"
		set -a
		. "$ST/tb.env"
		set +a
		# The test root: every issuing root Pebble has had. Pebble makes a new one at each start,
		# and a certificate stays under the root it was issued from.
		# On a clean machine testbed.sh up starts Pebble by hand and units starts it again under
		# systemd, so the root in TESTBED_ISSUING_ROOT is the first start's and the certificate is
		# issued under the second's: the running authority's root is fetched as well.
		curl -fsS --cacert "$TESTBED_API_ROOT" -o "$ST/root-now.pem" "$TESTBED_MGMT/roots/0" || die "reading the test authority's issuing root"
		for r in "$TESTBED_ISSUING_ROOT" "$ST/root-now.pem"; do
			grep -qF "$(sed -n 2p "$r")" "$ST/test-root.pem" 2>/dev/null || cat "$r" >>"$ST/test-root.pem"
		done
		sflags="--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT"
		say "   the test bed's units: $(systemctl is-active ng-testbed-named ng-testbed-pebble | tr '\n' ' ')"
	fi
	# The test provider listens on loopback, which the control plane reads, and the gateway's
	# user reaches, only under these test hooks (as scripts/home3.sh sets them). They are set in
	# drop-ins of the stand's own, before the raise and the install, so that every start of the
	# server and the agent has them, the first under a new build included. install.sh writes
	# server.env afresh at each install and starts the server at once: lines added to it after
	# the install came a start too late, and on a store that declares the provider the sign-in
	# controller read it refused, opened R0601 and waited an hour before it read it again
	# (plans/release-13.md, "Build log: X, the raise rehearsed"). install.sh's daemon-reload reads
	# the drop-ins; down removes them.
	if [ "$TEST_IDP" = 1 ]; then
		install -d -m 755 "$DROPIN_SERVER" "$DROPIN_AGENT"
		printf '[Service]\nEnvironment=NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1\n' >"$DROPIN_SERVER/$DROPIN"
		printf '[Service]\nEnvironment=NEXTGEN_TEST_HOOKS=1\n' >"$DROPIN_AGENT/$DROPIN"
		sync
	else
		rm -f "$DROPIN_SERVER/$DROPIN" "$DROPIN_AGENT/$DROPIN"
	fi
	raise
	case $? in 0 | 3) ;; *) die "the raise" ;; esac
	[ -s "$ST/raised" ] && say "   last raise: $(tail -1 "$ST/raised")"
	install_new "$sflags"
	: >"$ST/installed"
	for _ in $(seq 60); do nx status >/dev/null && break; sleep 0.5; done
	say "   installed: $(systemctl is-active nextgen-server nextgen-agent nextgen-gateway | tr '\n' ' ')"
	if [ "$TEST_BED" = 1 ]; then
		nx secret show tsig --tenant root >/dev/null || nx secret set tsig --tenant root <"$TESTBED_TSIG_SECRET_FILE" || die "$OUT"
		fill "$DECL/domain.json" ZONE="$ZONE" DNS_SERVER="$TESTBED_DNS:$TESTBED_DNS_PORT" KEY_NAME="$TESTBED_TSIG_NAME" \
			DIRECTORY="$TESTBED_ACME_DIRECTORY" ROOT_PEM="@$TESTBED_API_ROOT" >"$ST/domain.json"
	else
		fill "$DECL/domain.json" ZONE="$ZONE" >"$ST/domain.json"
	fi
	fill "$DECL/edge.json" ZONE="$ZONE" NODE="$NODE" ADDRESS="$ADDR" >"$ST/edge.json"
	# The domain first: a gateway's sign_in_host must be one label below it (R0701).
	nx apply -f "$ST/domain.json" --tenant root || die "domain: $OUT"
	nx apply -f "$ST/edge.json" --tenant root || die "edge: $OUT"
	waitfor 180 'certificate \*\.' decisions --from 1.0 --kind certificate || die "no certificate within 180 s: $OUT"
	say "   the domain $ZONE is declared once; its wildcard is issued"
	if [ "$TEST_IDP" = 1 ]; then
		[ -s "$ST/client-secret" ] || (umask 077 && head -c 24 /dev/urandom | base64 | tr -d '/+=\n' >"$ST/client-secret")
		nx secret show oidc --tenant root >/dev/null || nx secret set oidc --tenant root <"$ST/client-secret" || die "$OUT"
		printf '#!/bin/bash\nexec bash %s/scripts/home-stand.sh node provider-post\n' "$SD" >"$ST/provider-post.sh"
		pp=${ISSUER##*:}
		pcmd=("$NX" debug oidc-provider --listen "127.0.0.1:$pp" --issuer "$ISSUER" --client-id "$(field "$DECL/idp.json" client_id)"
			--client-secret-file "$ST/client-secret" --redirect-uri "https://sign-in.$ZONE/.nextgen/sign-in/callback" --ca-out "$ST/provider-root.pem")
		# The unit is made again, and so restarted, only when its command changed.
		if systemctl is-active -q ng-testbed-oidc && [ "$(cat "$ST/provider-cmd" 2>/dev/null)" = "${pcmd[*]}" ]; then
			bash "$0" node provider-post || die "provider-post"
		else
			systemctl stop ng-testbed-oidc 2>/dev/null
			bash "$TB" provider-unit "$ST/provider-post.sh" -- "${pcmd[@]}" | sed 's/^/   /' || die "the provider unit"
			printf '%s' "${pcmd[*]}" >"$ST/provider-cmd"
		fi
	else
		# A real provider: the test provider's unit would declare the test one again at its
		# next start, so it goes.
		if [ -f /etc/systemd/system/ng-testbed-oidc.service ]; then
			systemctl disable --now ng-testbed-oidc >/dev/null 2>&1
			rm -f /etc/systemd/system/ng-testbed-oidc.service && systemctl daemon-reload
		fi
		fill "$DECL/idp.json" ZONE="$ZONE" >"$ST/idp.json"
		nx apply -f "$ST/idp.json" --tenant root || die "idp: $OUT"
	fi
	nx get identity_provider home --tenant root --field id || die "$OUT"
	waitfor 60 provider_metadata decisions --from 1.0 --target "$OUT" --kind provider_metadata || die "the provider was not read: $OUT"
	say "   the identity provider is declared once; the control plane read it"
	nx secret show pg --tenant $T >/dev/null || nx secret generate pg password --tenant $T || die "$OUT"
	nx apply -f "$SD/examples/postgres/postgres.json" --tenant $T || die "postgres: $OUT"
	fill "$DECL/page.json" ZONE="$ZONE" >"$ST/page.json"
	nx apply -f "$ST/page.json" --tenant $T || die "page: $OUT"
	fill "$SD/examples/home3/app.json" ZONE="$ZONE" >"$ST/app.json"
	nx apply -f "$ST/app.json" --tenant $T || die "app: $OUT"
	for w in page pg pg-backup app; do
		waitfor 300 '^ready$' view workload $w --tenant $T --field ready || die "workload $w is not ready: $OUT"
	done
	sync
	say "   page, pg, pg-backup and app are ready; units enabled: $(systemctl is-enabled nextgen-server nextgen-agent nextgen-gateway ng-testbed-named ng-testbed-pebble ng-testbed-oidc 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ' ')"
	;;
provider-post)
	# After each start of the test provider, which makes a new TLS root and new signing keys:
	# wait until it answers under its new root, then declare the identity provider again with
	# that root, so the control plane reads it again (as scripts/home-shown.sh units).
	for _ in $(seq 100); do
		curl -fsS -m 2 --cacert "$ST/provider-root.pem" -o /dev/null "$ISSUER/.well-known/openid-configuration" 2>/dev/null && break
		sleep 0.3
	done
	fill "$DECL/idp.json" ZONE="$ZONE" PROVIDER_ROOT="@$ST/provider-root.pem" >"$ST/idp.json"
	for _ in $(seq 120); do
		nx apply -f "$ST/idp.json" --tenant root && exit 0
		sleep 1
	done
	exit 1
	;;
authorize)
	# check's provider hop: the authorization URL on stdin; prints the status and the Location.
	read -r u
	case $u in "$ISSUER/authorize?"*) ;; *) die "not an authorization URL of $ISSUER" ;; esac
	curl -sS -m 10 -o /dev/null -D - --cacert "$ST/provider-root.pem" "$u" | tr -d '\r' |
		awk '/^HTTP/ { c = $2 } tolower($1) == "location:" { l = $2 } END { print c, l }'
	;;
down)
	# The live marker first, so that install.sh remove and testbed.sh down run.
	rm -f "$LIVE" "$ST/live-ours"
	# The stand's drop-ins, before install.sh remove's daemon-reload; their folders when empty.
	rm -f "$DROPIN_SERVER/$DROPIN" "$DROPIN_AGENT/$DROPIN"
	rmdir "$DROPIN_SERVER" "$DROPIN_AGENT" 2>/dev/null
	export NEXTGEN_STAND_DOWN=1
	say "down: $(bash "$INSTALL" remove --purge 2>&1 | tail -1)"
	# Only the stand's volumes, and only with --volumes: never one that was in the group before
	# its first install.
	# Without it the record of the volumes that were there before stays, so that the volumes kept
	# now are still the stand's to a later down --volumes, and are not counted as there before by
	# the next up.
	keep=""
	if [ "${3:-}" != --volumes ]; then
		say "down: kept the logical volumes, as --volumes was not given: $(lvs --noheadings -o lv_name,lv_tags "$VG" 2>/dev/null | grep 'ngv-' | awk '{ print $1 (NF > 1 ? " (" $2 ")" : "") }' | tr '\n' ' ')"
		[ -f "$ST/lvs-before" ] && keep=$(cat "$ST/lvs-before") && keep=${keep:-none}
	elif [ -f "$ST/lvs-before" ]; then
		for lv in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | tr -d ' ' | grep '^ngv-' | grep -vxF -f "$ST/lvs-before"); do
			lvremove -q -y "$VG/$lv" >/dev/null && say "down: removed logical volume $lv"
		done
		[ -s "$ST/lvs-before" ] && say "down: left the logical volumes that were there before the stand: $(tr '\n' ' ' <"$ST/lvs-before")"
	else
		say "down: no record of the volumes that were there before the stand; removed none"
	fi
	bash "$TB" down >/dev/null 2>&1 && say "down: the test bed is down" || say "down: testbed.sh down failed"
	# A raise's record kept beside stays, marked, so that no later up reports it as its own raise.
	for d in "$RAISE".done-*; do [ -d "$d" ] && : >"$d/raised"; done
	rm -rf "$SD"
	if [ -n "$keep" ]; then
		mkdir -p -m 700 "$SD" "$ST" && { [ "$keep" = none ] || say "$keep"; } >"$ST/lvs-before"
		say "down: removed $SD but its record of the logical volumes that were there before the stand"
	else
		say "down: removed $SD"
	fi
	;;
*)
	say "usage: home-stand.sh node up | raise | detach up|raise | down [--volumes] | provider-post | authorize" >&2
	exit 2
	;;
esac

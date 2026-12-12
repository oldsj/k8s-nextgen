#!/usr/bin/env bash
# The restore drill (plans/home-trial.md, "Before a household app moves"): lose the whole
# machine and come back from what the owner holds.
#
#   BUILD_SSH=<ssh alias> scripts/home-restore-drill.sh     # on the laptop
#
# The machine is reached by ssh with sudo. It must have no installation, a volume group
# "nextgen" on one disk, runsc, and no mark of being live. The drill destroys and remakes that
# volume group. It never creates, starts or stops a machine.
#
# First life, on the machine:
#   - a fresh install with scripts/home-trial/install.sh, the test bed's DNS and ACME
#     authority, a domain and a served page (scripts/home2-node.sh setup does these);
#   - Postgres from examples/postgres with its generated password, its dump workload, and the
#     writer, which prints "ack N" only after row N commits;
#   - the control-plane backup, run by its own unit, to a target directory;
#   - before the backup, two more routes the backup knows: old, and moved, which is served
#     by a second gateway at a documentation address (192.0.2.10) that the node does not hold,
#     so its record can be changed without touching what the node serves;
#   - after that backup, a second route (late), so the zone holds a record and an ownership
#     record that the backup does not know;
#   - one dump, taken on demand.
# What the owner holds is copied to a scratch directory on the laptop: the backup target's
# contents, the newest dump, and the secrets root key (the hand copy). Nothing else leaves.
# The dump's upload off the machine is not built into this drill: the laptop copies it.
#
# The loss: install.sh remove --purge; every logical volume, and the volume group, removed and
# made again; /etc/nextgen, /var/lib/nextgen and /run/nextgen gone. The drill checks that nothing
# of the first life is left. The test bed stays up: it plays the outside world (the DNS
# provider and the certificate authority), which the loss of one machine does not touch.
#
# Second life, from the three things held and nothing else: install; `nextgen restore` puts
# back the store, the token file and the root key, with the node given as lost; the server starts, and the drill shows
# what it says; the writer is held, before the node enrols; the node enrols with a new
# identity; each lost volume is replaced empty; the dump is restored; then the checks: the
# rows, the password, the page and its certificate, and the time from install to a served page
# and an answering database.
#
# The writer's hold (plans/recoverable.md, C1): the writer is held by a changeset that names it
# ("hold": "recovering") before the node enrols, so it never writes into the empty database.
# A restore that fails (the dump without its last 64 bytes) leaves it held and says so. The
# dump is restored through pg: pg_restore runs in pg's own instance and reads the dump on
# standard input, as one transaction. While held the writer writes nothing, and writer.json
# applied again is refused (P0523). The hold is lifted by a changeset that names "hold":
# "none", and the writer goes on from the dump's last row. scripts/restore-hold.sh runs these
# steps alone, without the loss.
#
# The hold (step 7): the restored control plane is held until the owner says it is the live
# one. The zone is listed by a signed transfer when the machine is lost and again after the
# restored server has run held, with a new route and a new domain declared meanwhile: the two
# lists must be the same record for record, and the test authority's log must show no new
# order. While held the owner also deletes route old and moves the second gateway to another
# address, which wants old's record removed and moved's rewritten. After the lift the new
# route's record is written, the new domain's certificate is ordered, old's record goes,
# moved's is written at the new address before the old one is removed, and late's record,
# which no route in the restored store wants, is reported under R0411 and left in the zone.
#
# Every command the owner runs in the second life is printed as "owner$ ..." and every
# diagnosis they see after it. The output names no machine, address or user.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=/var/tmp/restore-drill-src
say() { printf '%s\n' "$*"; }

# ---- the laptop's half ----
if [ "${1:-}" != node ]; then
	[ -n "${BUILD_SSH:-}" ] || { say "usage: BUILD_SSH=<ssh alias> scripts/home-restore-drill.sh"; exit 2; }
	OWNER=${DRILL_OWNER_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/restore-drill-owner.XXXXXX")}
	mkdir -p "$OWNER"
	[ -z "$(ls -A "$OWNER")" ] || { say "FAIL: $OWNER is not empty"; exit 1; }
	case $(ssh "$BUILD_SSH" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-drill-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build"; exit 1; }
	(cd "$ROOT" && COPYFILE_DISABLE=1 tar --no-xattrs -czf - scripts examples -C bin "$(basename "$BINL")") |
		ssh "$BUILD_SSH" "sudo rm -rf $SRC && sudo mkdir -p $SRC/bin && sudo tar -xzf - -C $SRC 2>/dev/null && sudo mv $SRC/nextgen-drill-linux-* $SRC/bin/nextgen" ||
		{ say "FAIL: copy to the machine"; exit 1; }
	node() { ssh "$BUILD_SSH" sudo bash "$SRC/scripts/home-restore-drill.sh" node "$@"; }
	node life1 || { say "FAIL: the first life"; node clean; exit 1; }

	say ""
	say "== What the owner holds, copied off the machine to $OWNER"
	mkdir -p "$OWNER/backup"
	ssh "$BUILD_SSH" "sudo tar -C /var/tmp/drill-backup-target -cf - ." | tar -C "$OWNER/backup" -xf - || { say "FAIL: copying the backup"; exit 1; }
	dump=$(ssh "$BUILD_SSH" "sudo sh -c 'ls -1 \$(cat /var/tmp/drill-dumps-dir)/app-*.dump | sort | tail -1'")
	ssh "$BUILD_SSH" "sudo cat '$dump'" >"$OWNER/$(basename "$dump")" || { say "FAIL: copying the dump"; exit 1; }
	(umask 077 && ssh "$BUILD_SSH" "sudo cat /etc/nextgen/secrets.key" >"$OWNER/secrets.key") || { say "FAIL: copying the key"; exit 1; }
	sz() { du -sk "$1" | awk '{ print $1 " KiB" }'; }
	say "  backup/: the backup target's contents, $(sz "$OWNER/backup"): $(cd "$OWNER/backup" && ls -d nextgen-* | wc -l | tr -d ' ') runs of the control-plane backup (store snapshot, log segments, sealed secrets, token hashes, the node's key)"
	say "  $(basename "$dump"): the newest Postgres dump, $(sz "$OWNER/$(basename "$dump")"); custom format from pg_dump"
	say "  secrets.key: the secrets root key, $(wc -c <"$OWNER/secrets.key" | tr -d ' ') bytes; the hand copy kept in a password manager"
	say "  the dump left the machine because this drill copied it: the dump's upload (UPLOAD_URL in examples/postgres/backup.sh) is not built into this drill"
	say "  not in the backup, so not held: the owner's token and the node's token (only their hashes are), server.env (the server's flags, here --dns-authority), backup.env, the volumes' data (the dump stands for it), the node's journal"

	node lose || { say "FAIL: the loss"; node clean; exit 1; }

	ssh "$BUILD_SSH" "sudo rm -rf /var/tmp/drill-held && sudo mkdir -p /var/tmp/drill-held"
	(cd "$OWNER" && COPYFILE_DISABLE=1 tar --no-xattrs -cf - .) | ssh "$BUILD_SSH" "sudo tar -xf - -C /var/tmp/drill-held" || { say "FAIL: copying back"; exit 1; }
	node life2
	rc=$?
	node clean
	say "the owner's copies are kept in $OWNER"
	exit $rc
fi

# ---- the machine's half: node PHASE, as root ----
shift
PHASE=${1:-}
BIN=$SRC/bin/nextgen
ST=/var/tmp/nextgen-home2 # home2-node.sh's state: the test bed's variables
FACTS=/var/tmp/drill-facts # what the drill observed in the first life, to check the second against; never read by the owner's steps
A=/var/lib/nextgen/agent
T=home
EX=$SRC/examples/postgres
RS="runsc --root /run/nextgen/runsc"
OUT=""
die() { say "FAIL: $*"; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ -e /etc/nextgen/live ] && die "/etc/nextgen/live marks this machine live"
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token 2>/dev/null) /usr/local/bin/nextgen "$@" --server http://127.0.0.1:7600 2>&1); }
# owner CMD...: a command the owner runs, printed, with its output indented.
owner() { say "owner\$ $*"; "$@" 2>&1 | sed 's/^/    /'; }
onx() { say "owner\$ nextgen $*"; nx "$@"; say "$OUT" | sed 's/^/    /'; }
vf() { nx view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" instance.id)" "$(vf "$1" instance.generation)"; }
ready() { # ready NAME SECS
	local i=0
	until [ "$(vf "$1" ready)" = ready ]; do
		i=$((i + 1))
		[ $i -ge "$2" ] && { nx view workload "$1" --tenant $T; die "$1 not ready in $2 s: $(say "$OUT" | tail -8)"; }
		sleep 1
	done
}
sql() { $RS exec "$(eid pg)" psql -U postgres -d app -Atc "$1" 2>&1; }
acked() { sed -n 's/^ack //p' "$A/exec/$(eid pg-writer)/log" 2>/dev/null | tail -1; }
# The agent's log is in the journal, which the loss does not clear: the newest line wins.
volid() { journalctl -u nextgen-agent --no-pager -o cat | sed -n "s/.*volume \([^ ]*\/\)\{0,1\}$1 (\([^)]*\)): mounted.*/\2/p" | tail -1; }
pwsum() { $RS exec "$(eid pg)" sha256sum /run/secrets/pg-password 2>/dev/null | cut -c1-12; }
fact() { printf '%s=%s\n' "$1" "$2" >>"$FACTS"; }
certsum() { # the sha256 of the page's served certificate, verified against the test bed's issuing root
	. "$ST/tb.env"
	local addr
	addr=$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')
	echo | openssl s_client -connect "$addr:443" -servername "page.$TESTBED_ZONE" -verify_return_error -CAfile "$TESTBED_ISSUING_ROOT" 2>/dev/null |
		openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//; s/://g' | cut -c1-16
}
page() {
	. "$ST/tb.env"
	local addr
	addr=$(ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }')
	curl -s -m 3 -o /dev/null -w '%{http_code}' --cacert "$TESTBED_ISSUING_ROOT" --resolve "page.$TESTBED_ZONE:443:$addr" "https://page.$TESTBED_ZONE/"
}

# The test bed's zone, listed by a zone transfer signed with the test bed's key: a record a
# line, sorted, the SOA left out (its serial is not a record anyone asked for).
zone() {
	. "$ST/tb.env"
	dig +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" -k "$TESTBED_TSIG_FILE" "$TESTBED_ZONE" AXFR | grep -v -E '^;|SOA|TSIG|^$' | LC_ALL=C sort
}
dq() { dig +short +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" "$1" "${2:-A}" | sort | paste -sd, -; }
# shown prints records with no address and an ownership record's value cut short.
# An address in 192.0.2.0/24, kept for documentation, is shown; any other is not.
shown() { awk '{ v = $5; if ($4 == "A" && $5 !~ /^192\.0\.2\./) v = "<address>"; else if ($4 == "TXT") v = substr($5, 1, 13) "..."; print "    " $1, $4, v }'; }
noaddr() { sed -E 's/192\.0\.2\./@DOC@/g; s/[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}/<address>/g; s/@DOC@/192.0.2./g'; }
# The test authority's order lines, counted in its log.
orders() { . "$ST/tb.env"; grep -c -i 'new-order\|order.*created\|POST /order-plz' "$(dirname "$TESTBED_ISSUING_ROOT")/pebble.log"; }
ZL=/var/tmp/drill-zone-lost # the zone as the lost machine left it

case $PHASE in
life1)
	say "== First life"
	[ -e /etc/nextgen ] || [ -e /var/lib/nextgen ] && die "the machine has an installation"
	rm -f "$FACTS"
	t0=$(date +%s)
	NEXTGEN=$BIN bash "$SRC/scripts/home2-node.sh" setup nextgen >/dev/null || die "home2-node.sh setup"
	i=0
	until [ "$(page)" = 200 ]; do i=$((i + 1)); [ $i -ge 120 ] && die "the page does not answer 200 in 120 s"; sleep 1; done
	say "  installed with install.sh (by scripts/home2-node.sh setup); test bed, domain, page and counter up, the page answering 200 with a verified certificate, in $(($(date +%s) - t0)) s"
	nx secret generate pg password --tenant $T || die "secret generate: $OUT"
	say "$OUT" | head -2 | sed 's/^/  /'
	nx apply -f "$EX/postgres.json" --tenant $T || die "postgres.json: $OUT"
	ready pg 300
	ready pg-backup 120
	nx apply -f "$EX/writer.json" --tenant $T || die "writer.json: $OUT"
	ready pg-writer 120
	i=0
	until [ "$(acked)" -ge 100 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 90 ] && die "the writer acknowledged $(acked) rows in 90 s"; sleep 1; done
	say "  Postgres, its dumps and the writer up; acknowledged so far: $(acked)"
	DUMPS=$A/volumes/$(volid pg-dumps)/data
	echo "$DUMPS" >/var/tmp/drill-dumps-dir

	# Before the backup: two routes the backup will know. old is deleted while the restored
	# control plane is held. moved is served by a second gateway at a documentation address,
	# which this node does not hold and so does not serve; the records controller writes its
	# record all the same, and the gateway's address is changed while held.
	. "$ST/tb.env"
	Z=$TESTBED_ZONE
	[ -n "$(zone)" ] || die "the test bed's zone cannot be listed by a signed transfer: $(dig +norecurse -p "$TESTBED_DNS_PORT" @"$TESTBED_DNS" -k "$TESTBED_TSIG_FILE" "$Z" AXFR 2>&1 | grep -v '^$' | tail -2 | noaddr)"
	printf '{"changes":[{"op":"put","kind":"gateway","name":"side","fields":{"node":"node-1","address":"192.0.2.10"}}]}' >/var/tmp/drill-side.json
	nx apply -f /var/tmp/drill-side.json --tenant root || die "gateway side: $OUT"
	printf '{"changes":[{"op":"put","kind":"route","name":"old","fields":{"host":"old.%s","to":"page","port":8080,"who":"public"}},{"op":"put","kind":"route","name":"moved","fields":{"host":"moved.%s","gateway":"side","to":"page","port":8080,"who":"public"}}]}' "$Z" "$Z" >/var/tmp/drill-routes.json
	nx apply -f /var/tmp/drill-routes.json --tenant $T || die "routes old and moved: $OUT"
	i=0
	until [ -n "$(dq "old.$Z")" ] && [ -n "$(dq "_nextgen.old.$Z" TXT)" ] && [ "$(dq "moved.$Z")" = 192.0.2.10 ] && [ -n "$(dq "_nextgen.moved.$Z" TXT)" ]; do
		i=$((i + 1)); [ $i -ge 60 ] && die "old.$Z and moved.$Z do not have their records in the zone after 60 s: old \"$(dq "old.$Z" | noaddr)\", moved \"$(dq "moved.$Z")\""; sleep 1
	done
	rm -f /var/tmp/drill-side.json /var/tmp/drill-routes.json

	# The control-plane backup, by its unit, to a target directory.
	mkdir -p /var/tmp/drill-backup-target
	sed -i 's|^NEXTGEN_BACKUP_TARGET=.*|NEXTGEN_BACKUP_TARGET=/var/tmp/drill-backup-target|' /etc/nextgen/backup.env
	systemctl start nextgen-backup.service || die "the backup unit failed: $(journalctl -u nextgen-backup --no-pager -n 5 -o cat)"
	say "  backup unit: $(systemctl show -p Result --value nextgen-backup.service); $(ls /var/tmp/drill-backup-target)"

	# After the backup: a route the backup does not have. Its record and its ownership record
	# go into the zone, so the zone is newer than anything a restore can bring back.
	printf '{"changes":[{"op":"put","kind":"route","name":"late","fields":{"host":"late.%s","to":"page","port":8080,"who":"public"}}]}' "$Z" >/var/tmp/drill-late.json
	tl=$(date +%s)
	nx apply -f /var/tmp/drill-late.json --tenant $T || die "route late: $OUT"
	i=0
	until [ -n "$(dq "late.$Z")" ] && [ -n "$(dq "_nextgen.late.$Z" TXT)" ]; do i=$((i + 1)); [ $i -ge 60 ] && die "late.$Z has no record and ownership record in the zone after 60 s"; sleep 1; done
	say "  after the backup, route late: its record and ownership record are in the zone $(($(date +%s) - tl)) s after the apply. The routes' records, listed by a zone transfer:"
	zone | grep -E "^(_nextgen\.)?(page|late|old|moved)\." | shown

	# One dump, on demand; the writer goes on.
	n0=$(grep -c 'restore test ok' "$DUMPS/report" 2>/dev/null)
	touch "$DUMPS/now"
	i=0
	until [ "$(grep -c 'restore test ok' "$DUMPS/report" 2>/dev/null)" -gt "${n0:-0}" ]; do
		i=$((i + 1))
		grep -q FAILED "$DUMPS/report" 2>/dev/null && die "the dump failed: $(tail -2 "$DUMPS/report")"
		[ $i -ge 180 ] && die "no dump in 180 s"
		sleep 1
	done
	say "  dump: $(grep 'dump ok' "$DUMPS/report" | tail -1)"
	sleep 10 # rows written after the dump: what a lost machine loses
	fact cert "$(certsum)"
	fact pw "$(pwsum)"
	fact incarnation "$(nx node node-1 --field incarnation; say "$OUT")"
	fact pgdata "$(volid pg-data)"
	say "  served certificate sha256 $(sed -n 's/^cert=//p' "$FACTS")…; the password file's sha256 $(sed -n 's/^pw=//p' "$FACTS")…"
	;;

lose)
	say ""
	say "== The machine is lost"
	last=$(acked)
	fact acked "$last"
	say "  the writer's last acknowledged row before the loss: $last"
	pv=$(pvs --noheadings -o pv_name,vg_name | awk '$2 == "nextgen" { print $1; exit }')
	[ -n "$pv" ] || die "no physical volume for nextgen"
	bash "$SRC/scripts/home-trial/install.sh" remove --purge 2>&1 | sed 's/^/  remove: /'
	for lv in $(lvs --noheadings -o lv_name nextgen | tr -d ' '); do lvremove -qq -y "nextgen/$lv"; done
	vgremove -qq -y nextgen && vgcreate -qq nextgen "$pv" >/dev/null || die "remaking the volume group"
	rm -rf /etc/nextgen /var/lib/nextgen /run/nextgen /var/tmp/drill-backup-target /var/tmp/drill-dumps-dir
	find "$ST" -mindepth 1 ! -name tb.env -delete 2>/dev/null # the filled declarations and copies; tb.env is the outside world's address book
	left=""
	for p in /etc/nextgen /var/lib/nextgen /run/nextgen /usr/local/bin/nextgen /usr/local/lib/nextgen /var/tmp/drill-backup-target; do [ -e "$p" ] && left="$left $p"; done
	[ -n "$(systemctl list-unit-files 'nextgen*' --no-legend 2>/dev/null)" ] && left="$left units"
	id -u nextgen-gw >/dev/null 2>&1 && left="$left user-nextgen-gw"
	[ -n "$(lvs --noheadings nextgen 2>/dev/null)" ] && left="$left logical-volumes"
	nft list table inet nextgen >/dev/null 2>&1 && left="$left nft-table"
	ip link show nextgen0 >/dev/null 2>&1 && left="$left nextgen0"
	findmnt -rn -o TARGET | grep -q nextgen && left="$left mounts"
	[ -n "$($RS list -quiet 2>/dev/null)" ] && left="$left sandboxes"
	pgrep -f 'runsc|bin/nextgen' >/dev/null && left="$left processes($(pgrep -f 'runsc|bin/nextgen' | wc -l))"
	ls /run/netns 2>/dev/null | grep -q '^ng-' && left="$left namespaces"
	[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] && left="$left ip_forward"
	[ -z "$left" ] || die "left of the first life:$left"
	say "  left of the first life: nothing (no files under /etc/nextgen, /var/lib/nextgen, /run/nextgen; no binary, units, user, logical volumes, mounts, sandboxes, namespaces, nft table, nextgen0 or IPv4 forwarding); volume group nextgen made again, empty"
	say "  kept on the machine: the test bed (the outside world: DNS and the certificate authority, with its issuing root) and its address book"
	rm -f /var/tmp/drill-late.json
	zone >"$ZL"
	[ -s "$ZL" ] || die "the zone cannot be listed after the loss"
	grep -q "^late\." "$ZL" && grep -q "^_nextgen\.late\." "$ZL" || die "late's record or ownership record is not in the zone the lost machine left"
	fact orders "$(orders)"
	say "  the outside world as the lost machine left it: the zone has $(wc -l <"$ZL" | tr -d ' ') records (the SOA not counted), late's among them; the test authority's log has $(orders) order lines"
	;;

life2)
	say ""
	say "== Second life, from the three things the owner holds"
	H=/var/tmp/drill-held
	B=$(ls -d "$H"/backup/nextgen-* | sort | tail -1)
	. "$ST/tb.env"
	t0=$(date +%s)
	el() { echo "$(($(date +%s) - t0)) s"; }
	say "-- 1. Install"
	owner bash "$SRC/scripts/home-trial/install.sh" install --bin "$BIN" --volume-group nextgen --server-flags "--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT"
	say "-- 2. Restore the control plane"
	# One command puts the control plane back (plans/home-trial.md, "Build log: restore as a
	# command"). What the owner sees when they run it as they first would: with the server
	# running, then with it stopped but nothing said about what is there or about the node.
	RESTORE="nextgen restore --from $B --secret-key $H/secrets.key --secret-key-to /etc/nextgen/secrets.key --dir /var/lib/nextgen/server --tokens /etc/nextgen/tokens"
	owner $RESTORE
	owner systemctl stop nextgen-agent nextgen-gateway nextgen-server
	owner $RESTORE
	owner $RESTORE --replace
	# The drill's own look at the backup, into a scratch directory, through the same command.
	owner bash "$SRC/scripts/home-trial/restore-drill.sh" --from "$B" --into /var/tmp/drill-check --secret-key "$H/secrets.key" --bin /usr/local/bin/nextgen --node-kept node-1
	rm -rf /var/tmp/drill-check
	owner $RESTORE --replace --node-lost node-1
	[ -f /var/lib/nextgen/server/restored ] || die "nextgen restore did not put the store in place"
	grep -q '"held": true' /var/lib/nextgen/server/restored || die "the restored store is not held"
	say "-- 3. The server starts, before the node: what it believes"
	owner systemctl start nextgen-server
	ts=$(date +%s)
	sleep 3
	# The restored token file holds the first life's hashes; the tokens themselves were not
	# held. What the owner sees with the tokens install made a minute ago:
	onx status --field applied
	owner systemctl start nextgen-agent
	sleep 8
	owner sh -c "journalctl -u nextgen-agent --since '@$t0' --no-pager -o cat | grep -v '^nextgen-agent.service\\|^Started\\|^Stopp' | tail -2"
	owner systemctl stop nextgen-agent
	owner sh -c "nextgen token add --file /etc/nextgen/tokens --person owner --role admin | tail -1 >/etc/nextgen/owner.token"
	tok=$(nextgen token add --file /etc/nextgen/tokens --node node-1 | tail -1)
	say "owner\$ nextgen token add --file /etc/nextgen/tokens --node node-1   # then that token into agent.env's NEXTGEN_TOKEN"
	sed -i "s|^NEXTGEN_TOKEN=.*|NEXTGEN_TOKEN=$tok|" /etc/nextgen/agent.env
	# No restart: the running server sees the token file change at its next request.
	i=0
	until nx status --field applied && [ -n "$OUT" ] && [ "$OUT" -gt 0 ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 60 ] && die "the server did not start: $OUT"; sleep 1; done
	say "owner\$ nextgen status"
	nx status
	say "$OUT" | grep -E '^(applied|snapshot|rebuilt_from|last_stop|sessions_open|restored_at|restored_from|restored_index) ' | sed 's/^/    /'
	onx node node-1
	onx view workload pg --tenant $T
	onx list volume --tenant $T
	# The writer would write into the empty database the moment pg starts: it is held first,
	# by a changeset that names it, and lifted only after the dump is back.
	sed 's/"fields": {/"fields": {"hold": "recovering", /' "$EX/writer.json" >/var/tmp/drill-writer-held.json
	sed 's/"fields": {/"fields": {"hold": "none", /' "$EX/writer.json" >/var/tmp/drill-writer-lift.json
	say "owner\$ nextgen apply -f writer-held.json --tenant $T   # writer.json with \"hold\": \"recovering\""
	nx apply -f /var/tmp/drill-writer-held.json --tenant $T || die "the writer's hold: $OUT"
	say "$OUT" | sed 's/^/    /'
	# It reads held before the node enrols: the server ends the record of a node given as lost
	# at the restore when it starts (the session registry's Start), and the hold does not wait
	# for a removed node to report the execution stopped (the instance controller's hold).
	i=0
	until [ "$(vf pg-writer instance.state)" = held ]; do i=$((i + 1)); [ $i -ge 60 ] && die "pg-writer is not held 60 s after its hold: $(vf pg-writer instance.state); $(vf pg-writer diagnosis.line)"; sleep 1; done
	[ "$(vf pg-writer hold)" = recovering ] || die "pg-writer's hold reads \"$(vf pg-writer hold)\""
	GW=$(vf pg-writer instance.generation)
	say "  the writer is held at generation $GW before the node enrols (hold recovering, set by $(vf pg-writer hold.by))"
	say "PASS H1 the writer is held by a changeset that names it, before the node enrols"
	say "-- 4. The node enrols with a new identity"
	owner systemctl start nextgen-agent nextgen-gateway
	ta=$(date +%s)
	i=0
	until nx node node-1 --field incarnation && [ "$OUT" != "$(sed -n 's/^incarnation=//p' "$FACTS")" ] && [ -n "$OUT" ]; do i=$((i + 1)); [ $i -ge 240 ] && die "the node did not enrol: $OUT"; sleep 1; done
	say "  the new agent's session opened $(($(date +%s) - ta)) s after it started, $(el) after install; what it was told meanwhile:"
	owner sh -c "journalctl -u nextgen-agent --since '@$ta' --no-pager -o cat | grep -E 'refused|S01' | sort -u | head -3"
	journalctl -u nextgen-agent --since "@$ta" --no-pager -o cat | grep -q S0101 && die "the new agent was made to wait (S0101) for a node given as lost at the restore"
	sleep 5
	onx node node-1
	onx view workload pg --tenant $T
	say "-- 5. Each lost volume replaced empty"
	for v in $(nx list volume --tenant $T; say "$OUT" | awk '$NF == "live" { print $1 }'); do
		onx volume replace "$v" --empty --tenant $T
	done
	ready pg 300
	ready pg-backup 120
	say "  pg and pg-backup ready at $(el) after install"
	say "-- 6. The dump restored, through pg, while the writer is held"
	[ "$(vf pg-writer instance.state)" = held ] && [ "$(vf pg-writer instance.generation)" = "$GW" ] || die "pg-writer is not held at generation $GW before the restore: $(vf pg-writer instance.state) at $(vf pg-writer instance.generation)"
	tables() { sql "select count(*) from pg_tables where schemaname = 'public'"; }
	t0db=$(tables)
	DF=$(ls "$H"/app-*.dump)
	# pgrestore FILE: pg_restore in pg's own instance, the dump on standard input, as one
	# transaction; its output indented, its exit code returned.
	pgrestore() {
		$RS exec "$(eid pg)" pg_restore -U postgres -d app --clean --if-exists --single-transaction --no-owner <"$1" >/var/tmp/drill-restore.out 2>&1
		local rc=$?
		sed 's/^/    /' /var/tmp/drill-restore.out
		rm -f /var/tmp/drill-restore.out
		return $rc
	}
	# First a restore that fails: the dump without its last 64 bytes, so that pg_restore reads
	# its table of contents, makes the tables and fails reading the data. The hold is not lifted.
	head -c $(($(wc -c <"$DF") - 64)) "$DF" >/var/tmp/drill-cut.dump
	say "owner\$ runsc exec <pg> pg_restore -U postgres -d app --clean --if-exists --single-transaction --no-owner < cut.dump   # the dump without its last 64 bytes"
	pgrestore /var/tmp/drill-cut.dump && die "pg_restore of the dump without its last 64 bytes exited 0"
	rm -f /var/tmp/drill-cut.dump
	[ "$(vf pg-writer instance.state)" = held ] && [ "$(vf pg-writer hold)" = recovering ] && [ "$(vf pg-writer instance.generation)" = "$GW" ] || die "after the failed restore pg-writer is not held at generation $GW"
	[ "$(tables)" = "$t0db" ] || die "the failed restore changed the database: $t0db tables before, $(tables) after; it should have run as one transaction"
	say "  the restore failed, so the hold is not lifted: pg-writer is still held at generation $GW, and the database is as it was ($t0db tables): the restore ran as one transaction"
	say "PASS H2 a restore that fails leaves the writer held and says so"
	say "owner\$ runsc exec <pg> pg_restore -U postgres -d app --clean --if-exists --single-transaction --no-owner < $(basename "$DF")"
	pgrestore "$DF" || die "pg_restore of $(basename "$DF") failed; the writer stays held"
	tdb=$(el)
	last=$(sed -n 's/^acked=//p' "$FACTS")
	max=$(sql "select coalesce(max(n), 0) from acks")
	cnt=$(sql "select count(*) from acks")
	say "  the database answers at $tdb: $cnt rows, the highest $max; the writer's last acknowledged row before the loss was $last"
	[ "$cnt" = "$max" ] || die "the restored rows have a gap: $cnt rows, highest $max"
	if [ "$max" -ge "$last" ]; then
		say "  nothing acknowledged was lost"
	else
		say "  lost: rows $((max + 1)) to $last, $((last - max)) rows, exactly those acknowledged since the last dump"
	fi
	pw=$(pwsum)
	[ "$pw" = "$(sed -n 's/^pw=//p' "$FACTS")" ] || die "the password file differs from the first life's"
	say "  the generated password came back with the secrets (sha256 $pw…, the same)"
	say "PASS H3 the dump restored through pg: pg_restore in pg's own instance read it on standard input, and the rows are the dump's"
	sleep 5
	[ "$(sql "select count(*) || ' ' || coalesce(max(n), 0) from acks")" = "$cnt $max" ] || die "rows went from $cnt (highest $max) to $(sql "select count(*) || ' ' || coalesce(max(n), 0) from acks") while the writer was held"
	[ "$(vf pg-writer instance.state)" = held ] && [ "$(vf pg-writer instance.generation)" = "$GW" ] || die "pg-writer is not held at generation $GW 5 s after the restore"
	say "  through the failed restore, the restore and 5 s after it the held writer wrote nothing: $cnt rows, the highest $max; generation $GW"
	say "PASS H4 a held writer writes nothing while the restore runs"
	# The original declaration, which names no hold, applied again while held: refused.
	say "owner\$ nextgen apply -f writer.json --tenant $T   # the original declaration, which names no hold"
	nx apply -f "$EX/writer.json" --tenant $T && die "writer.json applied again while the writer is held was accepted: $OUT"
	say "$OUT" | grep -m1 'error\[P0523\]' | cut -c1-240 | sed 's/^/    /'
	say "$OUT" | grep -q 'error\[P0523\] pg-writer.hold: pg-writer is held: recovering since ' || die "writer.json applied again was refused, but not with P0523: $OUT"
	sleep 2
	[ "$(vf pg-writer instance.state)" = held ] && [ "$(vf pg-writer instance.generation)" = "$GW" ] || die "pg-writer is not held at generation $GW after writer.json was refused"
	say "PASS H5 the original declaration applied again during the restore is refused (P0523), and nothing starts"
	say "owner\$ nextgen apply -f writer-lift.json --tenant $T   # writer.json with \"hold\": \"none\""
	nx apply -f /var/tmp/drill-writer-lift.json --tenant $T || die "the lift: $OUT"
	say "$OUT" | sed 's/^/    /'
	i=0
	until [ "$(vf pg-writer instance.generation)" = $((GW + 1)) ] && [ "$(vf pg-writer ready)" = ready ]; do i=$((i + 1)); [ $i -ge 120 ] && die "pg-writer is not ready at generation $((GW + 1)) 120 s after the lift"; sleep 1; done
	i=0
	until [ "$(acked)" -ge $((max + 20)) ] 2>/dev/null; do i=$((i + 1)); [ $i -ge 120 ] && die "the writer acknowledged \"$(acked)\" rows 120 s after the lift"; sleep 1; done
	from=$(sed -n 's/^writer: from //p' "$A/exec/$(eid pg-writer)/log" | head -1)
	first=$(sed -n 's/^ack //p' "$A/exec/$(eid pg-writer)/log" | head -1)
	[ "$from" = "$max" ] && [ "$first" = $((max + 1)) ] || die "after the lift the writer says \"writer: from $from\" and first acknowledges $first; want from $max and $((max + 1))"
	[ "$(sql "select count(*) = max(n) from acks")" = t ] || die "the rows have a gap after the lift"
	say "  lifted: the writer signs in over TCP with the restored password: \"writer: from $from\", then ack $first to $(acked), with no gap"
	say "PASS H6 after the lift the rows are the dump's and the writer goes on from its last row"
	rm -f /var/tmp/drill-writer-held.json /var/tmp/drill-writer-lift.json
	say "-- 7. The owner says this is the live one"
	# The first life's machine is gone, so this restored control plane is the live one, and
	# only the owner knows it. Until they say so it has written nothing outside this machine:
	# no DNS record, no certificate order, no backup.
	onx status --field held
	[ -n "$OUT" ] && nx status --field held || die "the restored control plane does not show that it is held: $OUT"
	# The restored store is older than the zone: it has route page and no route late.
	Z=$TESTBED_ZONE
	o0=$(sed -n 's/^orders=//p' "$FACTS")
	nx list route --tenant $T || die "list route: $OUT"
	say "$OUT" | awk '$1 == "page"' | grep -q . || die "the restored store has no route page: $OUT"
	say "$OUT" | awk '$1 == "late"' | grep -q . && die "the restored store has route late: the backup is not older than the zone"
	# While held the owner declares a route, which wants a record, and a domain, which wants
	# a certificate.
	printf '{"changes":[{"op":"put","kind":"route","name":"new","fields":{"host":"new.%s","to":"page","port":8080,"who":"public"}}]}' "$Z" >/var/tmp/drill-new-route.json
	printf '{"changes":[{"op":"put","kind":"domain","name":"sub","fields":{"domain":"sub.%s","zone":"%s","dns":"rfc2136","credential":"tsig","dns_server":"%s","dns_key_name":"%s","directory":"%s","directory_root":%s}}]}' \
		"$Z" "$Z" "$TESTBED_DNS:$TESTBED_DNS_PORT" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" "$(python3 -I -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$TESTBED_API_ROOT")" >/var/tmp/drill-sub.json
	say "owner\$ nextgen apply -f new-route.json --tenant $T   # route new, host new.$Z"
	nx apply -f /var/tmp/drill-new-route.json --tenant $T || die "route new: $OUT"
	say "owner\$ nextgen apply -f sub.json --tenant root   # domain sub.$Z, which needs a certificate"
	nx apply -f /var/tmp/drill-sub.json --tenant root || die "domain sub: $OUT"
	# And two changes to what the zone already holds: a route the restored store knows is
	# deleted, and gateway side moves, so moved's record should point somewhere else.
	nx list route --tenant $T || die "list route: $OUT"
	say "$OUT" | awk '$1 == "old"' | grep -q . && say "$OUT" | awk '$1 == "moved"' | grep -q . || die "the restored store lacks route old or route moved: $OUT"
	say "owner\$ nextgen delete route old --tenant $T"
	nx delete route old --tenant $T || die "delete route old: $OUT"
	printf '{"changes":[{"op":"put","kind":"gateway","name":"side","fields":{"node":"node-1","address":"192.0.2.20"}}]}' >/var/tmp/drill-side.json
	say "owner\$ nextgen apply -f side.json --tenant root   # gateway side moves from 192.0.2.10 to 192.0.2.20"
	nx apply -f /var/tmp/drill-side.json --tenant root || die "gateway side: $OUT"
	th=$(date +%s)
	sleep 10 # five passes of the records and certificates controllers (2 s apart)
	zn=$(zone)
	[ -n "$zn" ] || die "the zone cannot be listed"
	[ "$zn" = "$(cat "$ZL")" ] || { diff "$ZL" <(say "$zn") | noaddr | cut -c1-120 | head -6; die "the zone changed while the control plane was held"; }
	[ "$(orders)" = "$o0" ] || die "the test authority saw an order while the control plane was held ($o0 -> $(orders) order lines)"
	[ -z "$(dq "new.$Z")" ] || die "new.$Z has a record while held"
	say "  held: $(($(date +%s) - ts)) s after the restored server started, the last $(($(date +%s) - th)) s of them with route new and domain sub declared, route old deleted and gateway side moved, the zone is record for record as the lost machine left it ($(say "$zn" | wc -l | tr -d ' ') records, listed by a zone transfer): nothing written, nothing removed"
	say "  held: the test authority's log has $(orders) order lines, as when the machine was lost: nothing ordered"
	say "  in the zone and unknown to the restored store, left as they are:"
	say "$zn" | grep -E "^(_nextgen\.)?late\." | shown
	say "  still in the zone though the store now wants them gone or changed:"
	say "$zn" | grep -E "^(_nextgen\.)?(old|moved)\." | shown
	[ "$(dq "moved.$Z")" = 192.0.2.10 ] && [ -n "$(dq "old.$Z")" ] || die "old's or moved's record changed while held"
	nx decisions --from 1.0 --kind diagnosis
	if say "$OUT" | grep -q "R0411"; then r0411held=yes; else r0411held=no; fi
	for r in $(nx list route --tenant $T; say "$OUT" | awk '$NF == "live" { print $1 }' | head -1); do
		nx get route "$r" --tenant $T
		say "owner\$ nextgen get route $r --tenant $T   # its held line"
		say "$OUT" | grep -q '^  held' || die "route $r does not show the hold: $OUT"
		say "$OUT" | grep '^  held' | sed 's/^/    /'
	done
	say "owner\$ backup.sh --target /var/tmp/drill-no-backup"
	mkdir -p /var/tmp/drill-no-backup
	if out=$(bash "$SRC/scripts/home-trial/backup.sh" --target /var/tmp/drill-no-backup 2>&1); then die "backup.sh made a backup from a held control plane"; fi
	say "    $out"
	rmdir /var/tmp/drill-no-backup
	onx restore live
	nx status --field held && die "still held after the lift: $OUT"
	grep -q '"lifted_by": "owner"' /var/lib/nextgen/server/restored || die "the marker does not record who lifted the hold"
	tl=$(date +%s)
	owner sh -c "journalctl -u nextgen-server --since '@$t0' --no-pager -o cat | grep -E '^HELD|said this control plane is the live one' | cut -c1-200"
	# After the lift, with no restart: the record is written, the certificate is ordered, and
	# the record no route here wants is reported and stays.
	i=0
	until [ -n "$(dq "new.$Z")" ] && [ -n "$(dq "_nextgen.new.$Z" TXT)" ]; do i=$((i + 1)); [ $i -ge 60 ] && die "new.$Z has no record and ownership record 60 s after the lift"; sleep 1; done
	say "  lifted: new.$Z's record and ownership record are in the zone $(($(date +%s) - tl)) s after the lift"
	i=0
	until nx get certificate sub --tenant root && say "$OUT" | grep -q serial; do i=$((i + 1)); [ $i -ge 180 ] && die "sub.$Z has no certificate 180 s after the lift: $(say "$OUT" | tail -2)"; sleep 1; done
	[ "$(orders)" -gt "$o0" ] || die "no order reached the test authority after the lift"
	say "  lifted: sub.$Z's certificate ordered and issued $(($(date +%s) - tl)) s after the lift (the test authority's log: $o0 order lines before, $(orders) now)"
	i=0
	until nx decisions --from 1.0 --kind diagnosis && say "$OUT" | grep -q "R0411.*late\.$Z A"; do i=$((i + 1)); [ $i -ge 60 ] && die "R0411 does not list late.$Z 60 s after the lift: $(say "$OUT" | tail -2 | noaddr)"; sleep 1; done
	say "  R0411 (open before the lift: $r0411held), $(($(date +%s) - tl)) s after the lift:"
	say "$OUT" | grep "R0411" | tail -1 | sed 's/ \[.*//' | noaddr | cut -c1-300 | sed 's/^/    /'
	# The deleted route's record goes, with its ownership record; the moved gateway's record
	# is written at the new address, and the controller says in which order.
	i=0
	until [ -z "$(dq "old.$Z")" ] && [ -z "$(dq "_nextgen.old.$Z" TXT)" ]; do i=$((i + 1)); [ $i -ge 60 ] && die "old.$Z still has a record or an ownership record 60 s after the lift"; sleep 1; done
	say "  lifted: old.$Z's record and ownership record are gone from the zone $(($(date +%s) - tl)) s after the lift"
	i=0
	until [ "$(dq "moved.$Z")" = 192.0.2.20 ]; do i=$((i + 1)); [ $i -ge 60 ] && die "moved.$Z is \"$(dq "moved.$Z")\" 60 s after the lift, want 192.0.2.20"; sleep 1; done
	i=0
	until nx decisions --from 1.0 --kind dns_record && say "$OUT" | grep -q "moved\.$Z now points at 192\.0\.2\.20, not 192\.0\.2\.10.*the new value was written before the old was removed"; do
		i=$((i + 1)); [ $i -ge 30 ] && die "no decision says moved.$Z was written new before old: $(say "$OUT" | grep moved | tail -2 | noaddr)"; sleep 1
	done
	say "  lifted: moved.$Z points at 192.0.2.20 and no longer at 192.0.2.10, $(($(date +%s) - tl)) s after the lift; the controller's decision:"
	say "$OUT" | grep "moved\.$Z now points at" | tail -1 | sed 's/ \[.*//' | noaddr | cut -c1-300 | sed 's/^/    /'
	zn=$(zone)
	gone=$(LC_ALL=C comm -23 "$ZL" <(say "$zn"))
	say "$gone" | grep -q "^old\.$Z" && say "$gone" | grep -q "^_nextgen\.old\.$Z" && say "$gone" | grep -q "^moved\.$Z.*192\.0\.2\.10" || die "the zone does not show old's two records and moved's old record gone: $(say "$gone" | noaddr | cut -c1-100 | head -4)"
	other=$(say "$gone" | grep -v -E "^(_nextgen\.)?(old|moved)\.$Z" | grep .)
	[ -z "$other" ] || die "records nobody asked to remove are gone after the lift: $(say "$other" | noaddr | cut -c1-100 | head -3)"
	say "$zn" | grep -q "^late\." && say "$zn" | grep -q "^_nextgen\.late\." || die "late's record or ownership record was removed"
	say "  the zone after the lift, against the zone the lost machine left. Gone, as asked:"
	say "$gone" | shown
	say "  written since:"
	LC_ALL=C comm -13 "$ZL" <(say "$zn") | shown
	say "  every other record is as it was, late's with them"
	say "-- 8. The page"
	i=0
	until [ "$(page)" = 200 ]; do i=$((i + 1)); [ $i -ge 300 ] && die "the page does not answer 200 with a verified certificate in 300 s: $(page)"; sleep 1; done
	tpage=$(el)
	c=$(certsum)
	if [ "$c" = "$(sed -n 's/^cert=//p' "$FACTS")" ]; then
		say "  the page answers 200 at $tpage, with the first life's certificate ($c…): restored from the store with its key, still valid, so not issued again"
	else
		say "  the page answers 200 at $tpage, with a new certificate ($c…, the first life's was $(sed -n 's/^cert=//p' "$FACTS")…)"
	fi
	say ""
	say "second life: the page served at $tpage and the database answering at $tdb after the install began"
	onx node node-1
	say "PASS"
	;;

clean)
	bash "$SRC/scripts/home-trial/install.sh" remove --purge >/dev/null 2>&1
	for lv in $(lvs --noheadings -o lv_name nextgen 2>/dev/null | tr -d ' '); do lvremove -qq -y "nextgen/$lv"; done
	[ -d "$SRC" ] && bash "$SRC/scripts/home-trial/testbed.sh" down >/dev/null 2>&1
	# home2-node.sh setup's unit, which probes forwarding at each boot: the first life made it.
	systemctl disable ng-boot-probe.service >/dev/null 2>&1
	rm -f /etc/systemd/system/ng-boot-probe.service
	systemctl daemon-reload
	rm -rf "$ST" /var/tmp/drill-held /var/tmp/drill-check /var/tmp/drill-backup-target /var/tmp/drill-dumps-dir "$FACTS" /etc/nextgen /var/lib/nextgen \
		"$ZL" /var/tmp/drill-late.json /var/tmp/drill-new-route.json /var/tmp/drill-sub.json /var/tmp/drill-side.json /var/tmp/drill-routes.json \
		/var/tmp/drill-writer-held.json /var/tmp/drill-writer-lift.json /var/tmp/drill-cut.dump /var/tmp/drill-restore.out
	say "cleaned: no installation, no logical volumes, no unit of the drill's, the test bed down"
	;;
*) die "node PHASE: life1 | lose | life2 | clean" ;;
esac

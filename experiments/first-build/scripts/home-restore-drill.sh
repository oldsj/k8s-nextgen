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
# what it says; the node enrols with a new identity; each lost volume is replaced empty; the
# dump is restored; then the checks: the rows, the password, the page and its certificate, and
# the time from install to a served page and an answering database.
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

	# The control-plane backup, by its unit, to a target directory.
	mkdir -p /var/tmp/drill-backup-target
	sed -i 's|^NEXTGEN_BACKUP_TARGET=.*|NEXTGEN_BACKUP_TARGET=/var/tmp/drill-backup-target|' /etc/nextgen/backup.env
	systemctl start nextgen-backup.service || die "the backup unit failed: $(journalctl -u nextgen-backup --no-pager -n 5 -o cat)"
	say "  backup unit: $(systemctl show -p Result --value nextgen-backup.service); $(ls /var/tmp/drill-backup-target)"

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
	say "-- 6. The dump restored"
	nx delete workload pg-writer --tenant $T
	say "owner\$ nextgen delete workload pg-writer --tenant $T   # the writer would write into the empty database first"
	D2=$A/volumes/$(volid pg-dumps)/data
	DF=$(ls "$H"/app-*.dump)
	owner install -o 70 -g 70 -m 600 "$DF" "$D2/$(basename "$DF")"
	say "owner\$ runsc exec <pg-backup> pg_restore -h pg -U postgres -d app --clean --if-exists --no-owner /dumps/$(basename "$DF")"
	$RS exec "$(eid pg-backup)" sh -c 'PGPASSWORD=$(cat /run/secrets/pg-password) pg_restore -h pg -U postgres -d app --clean --if-exists --no-owner "$0"' "/dumps/$(basename "$DF")" 2>&1 | sed 's/^/    /'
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
	say "  the generated password came back with the secrets (sha256 $pw…, the same); pg_restore signed in with it over TCP, nobody typed it"
	say "-- 7. The owner says this is the live one"
	# The first life's machine is gone, so this restored control plane is the live one, and
	# only the owner knows it. Until they say so it has written nothing outside this machine:
	# no DNS record, no certificate order, no backup.
	onx status --field held
	[ -n "$OUT" ] && nx status --field held || die "the restored control plane does not show that it is held: $OUT"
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
	owner sh -c "journalctl -u nextgen-server --since '@$t0' --no-pager -o cat | grep -E '^HELD|said this control plane is the live one' | cut -c1-200"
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
	rm -rf "$ST" /var/tmp/drill-held /var/tmp/drill-check /var/tmp/drill-backup-target /var/tmp/drill-dumps-dir "$FACTS" /etc/nextgen /var/lib/nextgen
	say "cleaned: no installation, no logical volumes, the test bed down"
	;;
*) die "node PHASE: life1 | lose | life2 | clean" ;;
esac

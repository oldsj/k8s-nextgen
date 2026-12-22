# lib.sh: helpers on the node, as root. Sourced.
BIN=/usr/local/bin/nextgen ADIR=/var/lib/nextgen/agent SC=/var/tmp/sc T=root/home
unq() { sed 's/^"\(.*\)"$/\1/'; }
rec() { "$BIN" get volume_backup "$1" --tenant home --field "$2" 2>/dev/null </dev/null | unq; }
vid() { "$BIN" get volume "$1" --tenant home --field id 2>/dev/null </dev/null | unq; }
vf() { "$BIN" view workload "$1" --tenant root/home --field "$2" 2>/dev/null </dev/null; }
jl() { journalctl -u nextgen-agent.service -o cat --no-pager 2>/dev/null; }
KEYF=$(sed -n 's/^NEXTGEN_SECRET_KEY=//p' /etc/nextgen/server.env 2>/dev/null | tail -1)
KEYF=${KEYF:-/etc/nextgen/secrets.key}
taddr() { "$BIN" get backup_target default --tenant root --field address 2>/dev/null </dev/null | unq; }
off() {
	local verb=$1 v=$2
	shift 2
	"$BIN" backup "$verb" --repo "root/home/$v=$(taddr)/root.home.$v" --credential /etc/nextgen/backup.cred --secret-key "$KEYF" --cacert /etc/nextgen/backup-ca.pem --cache "$SC/rcache" "$@" </dev/null
}
cpath() { echo "$ADIR/volumes/$(vid "$1")/data/sc-counter"; }
wstart() {
	systemctl stop sc-writer >/dev/null 2>&1
	systemctl reset-failed sc-writer >/dev/null 2>&1
	systemd-run -q --unit sc-writer python3 -I "$SC/writer.py" "$(cpath tasks-db)" "$(cpath tasks-files)" "$SC/writer.log"
}
wstop() { systemctl stop sc-writer >/dev/null 2>&1; }
waitready() {
	local end=$((SECONDS + $1))
	until [ "$(vf tasks ready)" = ready ] && [ "$(vf tasks-db ready)" = ready ]; do
		[ $SECONDS -lt $end ] || return 1
		sleep 2
	done
}
lastn() { tail -1 "$1" 2>/dev/null | awk '{print $1}'; }
# frozen: prints each mounted volume a synced write to which does not end in 5 s
frozen() {
	local m n=0
	for m in "$ADIR"/volumes/*; do
		mountpoint -q "$m" || continue
		n=$((n + 1))
		timeout 5 sh -c "echo p >'$m/.sc-probe' && sync -f '$m/.sc-probe' && rm -f '$m/.sc-probe'" || echo "FROZEN $m"
	done
	echo "frozen: $n mounted volumes probed"
}
# fetchcheck IDA IDB STATED [LIVEA LIVEB]: fetch the two backups; compare the counters with the live files.
fetchcheck() {
	local ida=$1 idb=$2 st=$3 la=${4:-$(cpath tasks-db)} lb=${5:-$(cpath tasks-files)} fa fb
	rm -rf "$SC/fetch"
	off fetch tasks-db --id "$ida" --to "$SC/fetch/a" >"$SC/fetch-a.out" 2>&1 || { echo "fetch a failed: $(tail -2 "$SC/fetch-a.out")"; return 1; }
	off fetch tasks-files --id "$idb" --to "$SC/fetch/b" >"$SC/fetch-b.out" 2>&1 || { echo "fetch b failed: $(tail -2 "$SC/fetch-b.out")"; return 1; }
	fa=$(find "$SC/fetch/a" -name sc-counter | head -1)
	fb=$(find "$SC/fetch/b" -name sc-counter | head -1)
	python3 -I "$SC/datacheck.py" "$fa" "$fb" "$st" "$la" "$lb"
	local rc=$?
	rm -rf "$SC/fetch"
	return $rc
}

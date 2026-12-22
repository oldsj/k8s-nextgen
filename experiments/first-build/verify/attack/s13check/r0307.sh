#!/usr/bin/env bash
# r0307.sh W: what the backups controller does when a volume's period becomes shorter by a
# changeset, as it does when a volume carried from release 12 with the old default (24h) has its
# unchanged declaration applied under release 13 (the default is then 1h). The controller reads
# due as newest_at + period and opens R0307 when now is a whole period past that, so a period
# that shrinks below half the newest backup's age opens R0307 at once: "a run was owed and no
# good backup came", though none was owed under the period that applied.
#
# Release 13 only, a fake node. A volume with the default period (1h) is backed up; 125 s
# later its declaration is applied with backup_every 1m (the shortest), with the fake node told
# to answer no further run, so the diagnosis stays to be read. Prints `problems` before and after.
set -u
S13=${S13:?} W=${1:?}
. "$S13/scripts/lib.sh"
NEW=$B/ng13
rm -rf "$W"
mkdir -p "$W"
"$NEW" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/token.owner"
"$NEW" token add --file "$W/tokens" --node fake-a | tail -1 >"$W/token.node"
D=$W/s
start "$D" "$NEW" || die "release 13 did not start"
cat >"$W/mk.py" <<'PY'
import json, sys
def put(kind, name, fields): return {"op": "put", "kind": kind, "name": name, "fields": fields}
W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}
V = {"class": "pinned", "size": "64Mi"}
c = sys.argv[1]
if c == "tenants":
    ch = [put("tenant", "a", {"description": "s13check a"})]
elif c == "target":
    ch = [put("backup_target", "default", {"address": "https://backup.example.com/nextgen", "credential": "backup-target"})]
elif c == "a":
    ch = [put("volume", "data", V), put("workload", "web", dict(W, mounts=[{"volume": "data", "path": "/data"}]))]
elif c == "short":
    ch = [put("volume", "data", dict(V, backup_every="1m"))]
print(json.dumps({"changes": ch}))
PY
for n in tenants target a short; do python3 -I "$W/mk.py" $n >"$W/$n.json"; done
must "$D" "$NEW" apply -f "$W/tenants.json" --tenant root
(
	umask 077
	printf 'nextgen' >"$W/cred.user"
	printf 'not-a-real-password' >"$W/cred.pass"
)
must "$D" "$NEW" secret set backup-target "username=@$W/cred.user" "password=@$W/cred.pass" --tenant root
must "$D" "$NEW" apply -f "$W/target.json" --tenant root
must "$D" "$NEW" apply -f "$W/a.json" --tenant a --no-wait
fake "$D" "$NEW" "$W/agent"
end=$((SECONDS + 60))
until nx "$D" "$NEW" get volume_backup data --tenant a --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && die "no backup of a/data after 60 s: $OUT"
	sleep 0.3
done
nx "$D" "$NEW" get volume_backup data --tenant a --field newest_at
say "the volume's newest backup: $OUT; its period: the default"
nx "$D" "$NEW" waits
say "$OUT" | grep 'volume data' | sed 's/^ *//' | cut -c1-230
nx "$D" "$NEW" problems --tenant a
say "problems before (exit $CODE): $(say "$OUT" | head -3 | tr '\n' '|' | cut -c1-200)"
# The fake node answers no further run, unless ANSWER=done (a node that backs up at once).
[ "${ANSWER:-nothing}" = done ] || printf 'nothing\n' >"$W/agent/backup-script"
say "waiting 125 s, so that the backup is more than two minutes old"
sleep 125
nx "$D" "$NEW" plan -f "$W/short.json" --tenant a
say "the plan of the shorter period:"
say "$OUT" | cut -c1-240 | sed 's/^/    /'
nx "$D" "$NEW" apply -f "$W/short.json" --tenant a "${WAITFLAG:---no-wait}"
say "applied with ${WAITFLAG:---no-wait} (exit $CODE) at $(date -u +%H:%M:%S): $(say "$OUT" | tail -4 | tr '\n' '|' | cut -c1-700)"
nx "$D" "$NEW" explain volume data --tenant a
say "explain volume data, right after: $(say "$OUT" | grep -E 'R0307|diagnos' | head -3 | tr '\n' '|' | cut -c1-500)"
sleep 3
nx "$D" "$NEW" problems --tenant a
say "problems 3 s after (exit $CODE):"
say "$OUT" | cut -c1-600 | sed 's/^/    /'
nx "$D" "$NEW" waits
say "$OUT" | grep 'volume data' | sed 's/^ *//' | cut -c1-230
stopnode
stop
say "== done"

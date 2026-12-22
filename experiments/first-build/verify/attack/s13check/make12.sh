#!/usr/bin/env bash
# make12.sh W [SNAPSHOT_EVERY]: a release 12 store at W/r12, made by release 12's binary, stopped
# clean: tenants a and b; volumes that took the default period (data, heldvol, b/bdata, late), one
# that declared its own (logs, 6h keep 7), one that declared the old default in words (exact, 24h
# keep 14), one with backup off (off); a held workload; a done job; a backup target and a fake
# node that answers each run, so volume_backup records exist; and a last write (volume late)
# made after the others. Writes W/dump.r12 (every table), W/hash.r12 and W/r12.fields.
set -u
S13=${S13:?} W=${1:?} EVERY=${2:-12}
. "$S13/scripts/lib.sh"
OLD=$B/ng12
rm -rf "$W"
mkdir -p "$W"
"$OLD" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/token.owner"
"$OLD" token add --file "$W/tokens" --node fake-a | tail -1 >"$W/token.node"
D=$W/r12
start "$D" "$OLD" --snapshot-every "$EVERY" || die "release 12 did not start: $(tail -3 "$D.err")"
cat >"$W/mk.py" <<'PY'
import json, sys
def put(kind, name, fields): return {"op": "put", "kind": kind, "name": name, "fields": fields}
W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}
V = {"class": "pinned", "size": "64Mi"}
c = sys.argv[1]
if c == "tenants":
    ch = [put("tenant", "a", {"description": "s13check a"}), put("tenant", "b", {"description": "s13check b"})]
elif c == "target":
    ch = [put("backup_target", "default", {"address": "https://backup.example.com/nextgen", "credential": "backup-target"})]
elif c == "a":
    ch = [put("volume", "data", V), put("volume", "logs", dict(V, backup_every="6h", backup_keep=7)),
          put("volume", "exact", dict(V, backup_every="24h", backup_keep=14)), put("volume", "off", dict(V, backup="off")),
          put("volume", "heldvol", V),
          put("workload", "web", dict(W, mounts=[{"volume": "data", "path": "/data"}])),
          put("workload", "logger", dict(W, mounts=[{"volume": "logs", "path": "/logs"}])),
          put("workload", "exactw", dict(W, mounts=[{"volume": "exact", "path": "/d"}])),
          put("workload", "offw", dict(W, mounts=[{"volume": "off", "path": "/d"}])),
          put("workload", "held", dict(W, hold="recovering", mounts=[{"volume": "heldvol", "path": "/d"}])),
          put("workload", "done", {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"})]
elif c == "b":
    ch = [put("volume", "bdata", V), put("workload", "bweb", dict(W, mounts=[{"volume": "bdata", "path": "/data"}]))]
elif c == "late":
    ch = [put("volume", "late", V), put("workload", "latew", dict(W, mounts=[{"volume": "late", "path": "/data"}]))]
elif c == "new":
    ch = [put("volume", "new", V), put("workload", "neww", dict(W, mounts=[{"volume": "new", "path": "/data"}]))]
elif c == "data-again":
    ch = [put("volume", "data", V)]
print(json.dumps({"changes": ch}))
PY
mk() { python3 -I "$W/mk.py" "$1" >"$W/$1.json"; }
mk tenants
must "$D" "$OLD" apply -f "$W/tenants.json" --tenant root
(
	umask 077
	printf 'nextgen' >"$W/cred.user"
	printf 'not-a-real-password' >"$W/cred.pass"
)
must "$D" "$OLD" secret set backup-target "username=@$W/cred.user" "password=@$W/cred.pass" --tenant root
mk target
must "$D" "$OLD" apply -f "$W/target.json" --tenant root
mk a
must "$D" "$OLD" apply -f "$W/a.json" --tenant a --no-wait
mk b
must "$D" "$OLD" apply -f "$W/b.json" --tenant b --no-wait
mk new
mk data-again
fake "$D" "$OLD" "$W/agent"
end=$((SECONDS + 90))
for tv in a/data a/logs a/exact b/bdata; do
	until nx "$D" "$OLD" get volume_backup "${tv#*/}" --tenant "${tv%/*}" --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
		[ "$SECONDS" -ge "$end" ] && die "no backup of $tv recorded under release 12 after 90 s: $OUT; $(tail -3 "$W/agent.log")"
		sleep 0.3
	done
done
mk late
must "$D" "$OLD" apply -f "$W/late.json" --tenant a --no-wait
until nx "$D" "$OLD" get volume_backup late --tenant a --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && die "no backup of a/late after 90 s: $OUT"
	sleep 0.3
done
sleep 3
fields "$D" "$OLD" | tee "$W/r12.fields"
must "$D" "$OLD" status
say "$OUT" | grep -E 'cluster_version|last|snapshot|failed' | tr '\n' ' '
say
nx "$D" "$OLD" waits
say "$OUT" | grep 'backed up every' | sed 's/^/r12 waits: /' | cut -c1-220
stopnode
stop
ls "$D" "$D/snap" 2>/dev/null | tr '\n' ' '
say
dump "$D" "$W/dump.r12" && say "dumped $(grep -c '^TABLE' "$W/dump.r12") tables to $W/dump.r12"
hashdir "$D" >"$W/hash.r12"

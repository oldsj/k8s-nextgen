#!/usr/bin/env bash
# frames.sh W: "a node held to protocol 16 is sent what release 12 sends it", on a scenario of
# this check's own (not release-13-shapes.sh's): two tenants, a volume backed up, a volume with
# backup off, a held workload with a volume, a done job, and a volume whose first backup run the
# fake node never answers, so a backup order (the message protocol 17 changes) stays in the
# node's set. Release 12 makes the store and stops. Then, each on a copy of the stopped store
# and of the node's folder, release 12 reopens it and release 13 raises it, and a fake node of
# release 13's binary held to 10-16 records every frame it is sent (--test-frames). The assign
# frames of the two sessions are compared byte for byte, with the session, the set's version and
# nothing else masked.
set -u
S13=${S13:?} W=${1:?}
. "$S13/scripts/lib.sh"
OLD=$B/ng12 NEW=$B/ng13
rm -rf "$W"
mkdir -p "$W"
"$OLD" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/token.owner"
"$OLD" token add --file "$W/tokens" --node fake-a | tail -1 >"$W/token.node"
D=$W/r12
start "$D" "$OLD" || die "release 12 did not start"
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
    ch = [put("volume", "data", V), put("volume", "off", dict(V, backup="off")), put("volume", "heldvol", V),
          put("workload", "web", dict(W, env={"MODE": "one"}, mounts=[{"volume": "data", "path": "/data"}])),
          put("workload", "offw", dict(W, mounts=[{"volume": "off", "path": "/d"}])),
          put("workload", "held", dict(W, hold="recovering", mounts=[{"volume": "heldvol", "path": "/d"}])),
          put("workload", "done", {"image": "docker.io/library/busybox:1.37", "user": "1000", "lifecycle": "job"})]
elif c == "b":
    ch = [put("volume", "bdata", V), put("workload", "bweb", dict(W, mounts=[{"volume": "bdata", "path": "/data"}]))]
elif c == "late":
    ch = [put("volume", "late", V), put("workload", "latew", dict(W, mounts=[{"volume": "late", "path": "/data"}]))]
print(json.dumps({"changes": ch}))
PY
for n in tenants target a b late; do python3 -I "$W/mk.py" $n >"$W/$n.json"; done
must "$D" "$OLD" apply -f "$W/tenants.json" --tenant root
(
	umask 077
	printf 'nextgen' >"$W/cred.user"
	printf 'not-a-real-password' >"$W/cred.pass"
)
must "$D" "$OLD" secret set backup-target "username=@$W/cred.user" "password=@$W/cred.pass" --tenant root
must "$D" "$OLD" apply -f "$W/target.json" --tenant root
must "$D" "$OLD" apply -f "$W/a.json" --tenant a --no-wait
must "$D" "$OLD" apply -f "$W/b.json" --tenant b --no-wait
fake "$D" "$NEW" "$W/agent" --protocol 10-16
end=$((SECONDS + 60))
for tv in a/data b/bdata; do
	until nx "$D" "$OLD" get volume_backup "${tv#*/}" --tenant "${tv%/*}" --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
		[ "$SECONDS" -ge "$end" ] && die "no backup of $tv after 60 s: $OUT"
		sleep 0.3
	done
done
printf 'nothing\n' >"$W/agent/backup-script"
must "$D" "$OLD" apply -f "$W/late.json" --tenant a --no-wait
until nx "$D" "$OLD" get volume_backup late --tenant a --field run && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && die "no run of a/late ordered after 60 s: $OUT"
	sleep 0.3
done
sleep 4
stopnode
stop
for r in 12 13; do
	bin=$B/ng$r
	cp -Rp "$W/r12" "$W/s$r"
	cp -Rp "$W/agent" "$W/agent$r"
	start "$W/s$r" "$bin" || die "release $r did not start on the copy: exit $CODE: $(tail -2 "$W/s$r.err")"
	fake "$W/s$r" "$NEW" "$W/agent$r" --protocol 10-16 --test-frames "$W/frames.$r"
	sleep 8
	must "$W/s$r" "$bin" status
	say "release $r: $(say "$OUT" | grep -E '^(cluster_version|undeclared_reads)' | tr '\n' ' ')"
	stopnode
	stop
done
python3 -I - "$W/frames.12" "$W/frames.13" <<'PY'
import json, re, sys
def frames(p):
    out = []
    for raw in open(p):
        raw = raw.rstrip("\n")
        if raw:
            out.append((next(iter(json.loads(raw))), raw))
    return out
a, b = frames(sys.argv[1]), frames(sys.argv[2])
def mask(k, s):
    s, n = re.subn(r'^\{"(welcome|assign|ack)":\{"session":\{"gen":\d+,"term":\d+,"n":\d+\}', r'{"\1":{"session":S', s)
    if k == "assign":
        s = re.sub(r'^(\{"assign":\{"session":S,"version":)\d+,', r'\1V,', s)
    if k == "ack":
        s = re.sub(r'^(\{"ack":\{"session":S,"seq":)\d+,', r'\1Q,', s)
    if k == "ping":
        s = re.sub(r'"tick":\d+', '"tick":T', s)
    if k == "welcome":
        s = re.sub(r',"cluster_version":\d+,', ',"cluster_version":C,', s)
    return s
count = lambda fs: ", ".join("%d %s" % (sum(1 for k, _ in fs if k == x), x) for x in sorted(set(k for k, _ in fs)))
print("release 12 sent: %s; release 13 sent: %s" % (count(a), count(b)))
ma = [mask(k, s) for k, s in a]
mb = [mask(k, s) for k, s in b]
sa = [s for (k, _), s in zip(a, ma) if k == "assign"]
sb = [s for (k, _), s in zip(b, mb) if k == "assign"]
wa = [s for (k, _), s in zip(a, ma) if k == "welcome"]
wb = [s for (k, _), s in zip(b, mb) if k == "welcome"]
print("protocol in the welcomes: %s / %s" % (re.findall(r'"protocol":\d+', wa[0]), re.findall(r'"protocol":\d+', wb[0])))
print("the welcomes, masked, are the same bytes: %s" % (wa == wb))
print("the last set of each: %d and %d bytes; the same bytes: %s; it holds a backup order: %s; any frame of release 13 holds \"set\": %s" % (
    len(sa[-1]), len(sb[-1]), sa[-1] == sb[-1], '"backup":{"run":' in sb[-1], any('"set":' in s for s in mb)))
extra = [s for s in mb if s not in set(ma)]
print("frames release 13 sent that release 12 did not send, masked: %d" % len(extra))
for s in extra[:3]:
    print("   " + s[:300])
if sa[-1] != sb[-1]:
    i = next((i for i, (x, y) in enumerate(zip(sa[-1], sb[-1])) if x != y), min(len(sa[-1]), len(sb[-1])))
    print("   first difference at byte %d: %r / %r" % (i, sa[-1][max(0, i - 80):i + 80], sb[-1][max(0, i - 80):i + 80]))
PY
say "== done"

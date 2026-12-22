#!/usr/bin/env bash
# bcheck item 4: one fixed scenario on a binary; prints its decisions by controller and kind, with
# identities and numbers removed, for a diff between the base (b99147d) and the tree. The backup
# period is an hour, so only each volume's first run is time-driven.
set -u
BIN=${NEXTGEN:?}; WORK=${WORKDIR:?}
rm -rf "$WORK"; mkdir -p "$WORK"
TOK=$WORK/tokens D=$WORK/main A=$WORK/agent
PID="" NPID="" OUT="" CODE=0
cleanup() { for p in $NPID $PID; do kill -TERM "$p" 2>/dev/null; done; sleep 0.3; for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
nx() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null); CODE=$?; [ "$CODE" = 0 ] || echo "  nextgen $1 $2 exited $CODE: $(echo "$OUT" | head -2)" >&2; }
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node fake-a | tail -1 >"$WORK/token.node"
mkdir -p "$D" "$A"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=3600s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
PID=$!
i=0; until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && exit 1; sleep 0.1; done
NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-a --dir "$A" --script "w1=listen:8101,w2=listen:8102" >>"$WORK/fake.log" 2>&1 &
NPID=$!
j() { python3 -I -c '
import json, sys
a = sys.argv[1:]
B = "docker.io/library/busybox:" + a[2]
if a[0] == "wl":
    w = {"image": B, "ports": [{"port": 8101}], "mounts": [{"volume": v, "path": "/" + v} for v in a[4:]], "env": {"TOKEN": {"secret": "s1", "key": "k"}}} if a[3] != "noenv" else {"image": B, "ports": [{"port": 8101}], "mounts": [{"volume": v, "path": "/" + v} for v in a[4:]]}
    if a[3] not in ("-", "noenv"): w["hold"] = a[3]
    print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": a[1], "fields": w}]}))
' "$@"; }
ap() { nx apply -f "$1" --tenant "${2:-a}"; sleep "${3:-2}"; }
echo '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"bcheck"}}]}' >"$WORK/x.json"; ap "$WORK/x.json" root 0.5
umask 077; printf 'u' >"$WORK/cu"; printf 'not-a-real-password' >"$WORK/cp"
nx secret set backup-target "username=@$WORK/cu" "password=@$WORK/cp" --tenant root
echo '{"changes":[{"op":"put","kind":"backup_target","name":"default","fields":{"address":"https://backup.example.com/nextgen","credential":"backup-target"}}]}' >"$WORK/x.json"; ap "$WORK/x.json" root 0.5
for v in v1 v2; do echo "{\"changes\":[{\"op\":\"put\",\"kind\":\"volume\",\"name\":\"$v\",\"fields\":{\"class\":\"pinned\",\"size\":\"1Gi\"}}]}" >"$WORK/x.json"; ap "$WORK/x.json" a 0.3; done
j wl w1 1.37 noenv v1 >"$WORK/x.json"; ap "$WORK/x.json" a 5       # 1 a workload mounting v1
j wl w1 1.36 noenv v1 >"$WORK/x.json"; ap "$WORK/x.json" a 5       # 2 its image changes
python3 -I -c '
import json; w = json.load(open("'"$WORK"'/x.json")); w["changes"][0]["fields"]["hold"] = "recovering"; print(json.dumps(w))' >"$WORK/h.json"; ap "$WORK/h.json" a 4   # 3 held
python3 -I -c '
import json; w = json.load(open("'"$WORK"'/x.json")); w["changes"][0]["fields"]["hold"] = "none"; print(json.dumps(w))' >"$WORK/h.json"; ap "$WORK/h.json" a 5   # 4 lifted
python3 -I -c '
import json; w = json.load(open("'"$WORK"'/x.json")); w["changes"][0]["fields"]["hold"] = "none"; w["changes"][0]["fields"]["mounts"].append({"volume": "v2", "path": "/v2"}); print(json.dumps(w))' >"$WORK/h.json"; ap "$WORK/h.json" a 6   # 5 mounts v2 too
python3 -I -c '
import json; w = json.load(open("'"$WORK"'/x.json")); w["changes"][0]["fields"]["hold"] = "none"; w["changes"][0]["fields"]["mounts"] = [{"volume": "v2", "path": "/v2"}]; print(json.dumps(w))' >"$WORK/h.json"; ap "$WORK/h.json" a 6   # 6 drops v1
echo '{"changes":[{"op":"delete","kind":"workload","name":"w1"}]}' >"$WORK/x.json"; ap "$WORK/x.json" a 6   # 7 deleted
# 8 a held workload deleted, then its volume
echo '{"changes":[{"op":"put","kind":"volume","name":"v3","fields":{"class":"pinned","size":"1Gi"}}]}' >"$WORK/x.json"; ap "$WORK/x.json" a 0.3
j wl w2 1.37 noenv v3 >"$WORK/x.json"; ap "$WORK/x.json" a 5
j wl w2 1.37 recovering v3 >"$WORK/x.json"; sed -i '' 's/"env"[^}]*}}, //' "$WORK/x.json"; ap "$WORK/x.json" a 3
nx get workload w2 --tenant a --field id; W2=$OUT; nx get volume v3 --tenant a --field id; V3=$OUT
echo '{"changes":[{"op":"delete","kind":"workload","name":"w2"}]}' >"$WORK/x.json"; ap "$WORK/x.json" a 2
nx get --id "$W2" --field state; echo "held w2, 2 s after its delete: $OUT"
echo '{"changes":[{"op":"delete","kind":"volume","name":"v3"}]}' >"$WORK/x.json"; ap "$WORK/x.json" a 6
nx get --id "$W2" --field state; echo "w2 8 s after its delete: $OUT"; nx get --id "$V3" --field state; echo "v3 6 s after its delete: $OUT"
nx decisions --from 1.0
echo "$OUT" >"$WORK/decisions.txt"
echo "decisions: $(grep -cE '^[0-9]+\.[0-9]+ ' "$WORK/decisions.txt")"
grep -E '^[0-9]+\.[0-9]+ ' "$WORK/decisions.txt" | cut -d' ' -f2- | sed -E 's/[0-9a-f]{8}-?[0-9a-f-]{4,}/ID/g; s/[0-9a-f]{8,}/ID/g; s/[0-9]+(\.[0-9]+)?(ms|s|m|h)?/N/g; s/T[0-9:.]+Z/T/g' | cut -c1-110 | sort | uniq -c >"$WORK/kinds.txt"
awk '{print $2}' "$WORK/decisions.txt" | grep controller | sort | uniq -c
nx status --field undeclared_reads; echo "undeclared_reads $OUT"
nx audit; echo "$OUT" | cut -c1-200
echo "missed triggers in the log: $(cat "$D.out" "$D.err" | grep -c 'a trigger was missed')"
nx status; echo "$OUT" | grep -E 'invocations|store_reads|audit' | tr '\n' ';' | cut -c1-600; echo

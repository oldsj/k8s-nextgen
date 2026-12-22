#!/usr/bin/env bash
# bcheck: attacks on release 11's slice B (backups under a hold, not-made volumes, the feed).
# Fake nodes on the laptop only. BIN is the binary under test. Nothing here aborts on a
# finding: each check prints "RESULT item HELD|BROKEN|NOTE text".
set -u
BIN=${NEXTGEN:?set NEXTGEN}
P=${BACKUP_PERIOD_S:-2}
WORK=${WORKDIR:?set WORKDIR}
rm -rf "$WORK"; mkdir -p "$WORK"
TOK=$WORK/tokens D=$WORK/main A=$WORK/agent A0=$WORK/agent0 TGT=$WORK/target
mkdir -p "$TGT"
PID="" NPID="" NPID0="" OUT="" CODE=0 TOKEN_owner=""
say() { printf '%s\n' "$*"; }
res() { say "RESULT $*"; }
cleanup() { for p in $NPID0 $NPID $PID; do kill -TERM "$p" 2>/dev/null; done; sleep 0.3; for p in $NPID0 $NPID $PID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
start() {
	rm -f "$D/nextgen.addr"; mkdir -p "$D"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_BACKUP_PERIOD=${P}s "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	local i=0
	until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && { say "server not ready"; exit 1; }; sleep 0.1; done
}
stop() { kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
SCRIPT="w1=listen:8101,w2=listen:8102,w1b=listen:8103,wb=listen:8104,w5=listen:8105,w3=listen:8106,late=listen:8107,w7=listen:8108,w8=listen:8109"
fake_up() {
	mkdir -p "$A"; printf '%s\n' "$TGT" >"$A/backup-target"
	NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-a --dir "$A" --script "$SCRIPT" >>"$WORK/fake.log" 2>&1 &
	NPID=$!
}
fake_down() { kill -TERM "$NPID" 2>/dev/null; wait "$NPID" 2>/dev/null; NPID=""; }
fake0_up() {
	mkdir -p "$A0"; printf '%s\n' "$TGT" >"$A0/backup-target"
	NEXTGEN_TOKEN="$(cat "$WORK/token.node0")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-0 --dir "$A0" --script "$SCRIPT" >>"$WORK/fake0.log" 2>&1 &
	NPID0=$!
}
fake0_down() { kill -TERM "$NPID0" 2>/dev/null; wait "$NPID0" 2>/dev/null; NPID0=""; }
nx() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1 </dev/null); CODE=$?; }
last() { nx status --field last; say "1.$OUT"; }
py() { python3 -I "$WORK/h.py" "$@"; }
cat >"$WORK/h.py" <<'PY'
import json, re, sys
cmd, a = sys.argv[1], sys.argv[2:]
BUSY = "docker.io/library/busybox:1.37"
def put(kind, name, fields): return {"op": "put", "kind": kind, "name": name, "fields": fields}
def out(*c): print(json.dumps({"changes": list(c)}))
def idx(s):
    x, y = s.split("."); return (int(x), int(y))
if cmd == "tenant": out(put("tenant", a[0], {"description": "bcheck"}))
elif cmd == "target": out(put("backup_target", "default", {"address": a[0], "credential": "backup-target"}))
elif cmd == "vol":  # vol NAME [from_backup]
    f = {"class": "pinned", "size": "1Gi"}
    if len(a) > 1: f["from_backup"] = a[1]
    out(put("volume", a[0], f))
elif cmd == "wl":  # wl NAME PORT HOLD VOL...
    w = {"image": BUSY, "ports": [{"port": int(a[1])}], "mounts": [{"volume": v, "path": "/" + v} for v in a[3:]]}
    if a[2] != "-": w["hold"] = a[2]
    out(put("workload", a[0], w))
elif cmd == "two":  # two NAME PORT: hold recovering then none of one workload in one changeset
    w = {"image": BUSY, "ports": [{"port": int(a[1])}], "mounts": [{"volume": v, "path": "/" + v} for v in a[2:]]}
    out(put("workload", a[0], dict(w, hold="recovering")), put("workload", a[0], dict(w, hold="none")))
elif cmd == "del": print(json.dumps({"changes": [{"op": "delete", "kind": a[0], "name": a[1]}]}))
elif cmd == "win":  # win FROM TO: decision lines on stdin with FROM < index < TO (TO "-" is open)
    for line in sys.stdin:
        f = line.split(" ", 1)
        if re.match(r"^\d+\.\d+$", f[0]) and idx(f[0]) > idx(a[0]) and (a[1] == "-" or idx(f[0]) < idx(a[1])):
            sys.stdout.write(line)
PY
decs() { nx decisions --from 1.0 --target "$1"; say "$OUT"; }
# win VID FROM TO: decisions about VID in (FROM, TO)
win() { decs "$1" | py win "$2" "$3"; }
orders_in() { win "$1" "$2" "$3" | grep -F ' orders run '; }
vid() { nx get volume "$1" --tenant "${2:-a}" --field id; say "$OUT"; }
bf() { nx get volume_backup "$1" --tenant "${3:-a}" --field "$2"; [ "$CODE" = 0 ] && say "$OUT"; }
writes() { grep -c -- "\.$1 store" "$TGT/writes" 2>/dev/null || true; }
apply() { nx apply -f "$1" --tenant "${2:-a}"; [ "$CODE" = 0 ] || say "  apply $1 exited $CODE: $(say "$OUT" | head -3)"; }
hold() { py wl "$1" "$2" "$3" "${@:4}" >"$WORK/hold.json"; apply "$WORK/hold.json" "${TEN:-a}"; }
# waitorder VID FROM SECS: first order after FROM, within SECS
waitorder() {
	local end=$(($(date +%s) + $3)) l
	while :; do
		l=$(orders_in "$1" "$2" - | head -1)
		[ -n "$l" ] && { say "$l" | cut -c1-200; return 0; }
		[ "$(date +%s)" -ge "$end" ] && return 1
		sleep 0.2
	done
}
waitgood() { # waitgood NAME SECS: until volume_backup NAME has a newest
	local end=$(($(date +%s) + $2)) n
	while :; do n=$(bf "$1" newest); [ -n "$n" ] && [ "$n" != '""' ] && return 0; [ "$(date +%s)" -ge "$end" ] && return 1; sleep 0.2; done
}
r0307() { win "$1" "$2" "$3" | grep -F 'opens error[R0307]'; }

say "== 0 setup: $BIN, period $P s"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node fake-a | tail -1 >"$WORK/token.node"
"$BIN" token add --file "$TOK" --node fake-0 | tail -1 >"$WORK/token.node0"
start
py tenant a >"$WORK/t.json"; apply "$WORK/t.json" root
py tenant b >"$WORK/t.json"; apply "$WORK/t.json" root
umask 077
printf 'nextgen' >"$WORK/cu"; printf 'not-a-real-password' >"$WORK/cp"
nx secret set backup-target "username=@$WORK/cu" "password=@$WORK/cp" --tenant root; rm -f "$WORK/cu" "$WORK/cp"
py target https://backup.example.com/nextgen >"$WORK/target.json"; apply "$WORK/target.json" root
fake_up
py vol v1 >"$WORK/x.json"; apply "$WORK/x.json"; py vol v2 >"$WORK/x.json"; apply "$WORK/x.json"
hold w1 8101 - v1; hold w2 8102 - v2
V1=$(vid v1) V2=$(vid v2)
waitgood v1 30 && waitgood v2 30 || say "  no first good backup: $(decs "$V1" | tail -3)"
say "  v1 $V1 newest $(bf v1 newest | cut -c1-14); v2 $V2; target writes: $(cat "$TGT/writes" | wc -l | tr -d ' ') lines; repo files: $(ls "$TGT")"

say "== 1a/1d the period coming due under a hold; a second volume's runs"
hold w1 8101 recovering v1; H=$(last)
sleep 0.5; W1=$(writes v1); W2=$(writes v2)
sleep $((3 * P + 1))
X=$(orders_in "$V1" "$H" -); R=$(r0307 "$V1" "$H" -)
[ -z "$X" ] && [ "$(writes v1)" = "$W1" ] && [ -z "$R" ] && res "1a HELD held at $H for $((3 * P + 1)) s: no order, target writes for v1 $W1 before and after, no R0307" || res "1a BROKEN orders: $X; writes $W1 -> $(writes v1); R0307: $R"
[ "$(writes v2)" -gt "$W2" ] && res "1d HELD v2 (unheld) written $W2 -> $(writes v2) times meanwhile, v1 none" || res "1d NOTE v2 writes $W2 -> $(writes v2)"
nx explain volume v1 --tenant a; say "$OUT" | grep -F 'held' | head -2 | sed 's/^ */  explain: /'

say "== 1b a restart of the control plane during the hold"
fake_down; stop; sleep 1; start; fake_up
sleep $((2 * P + 2))
X=$(orders_in "$V1" "$H" -); R=$(r0307 "$V1" "$H" -)
[ -z "$X" ] && [ "$(writes v1)" = "$W1" ] && [ -z "$R" ] && res "1b HELD after a restart and $((2 * P + 2)) s: no order, writes $W1, no R0307" || res "1b BROKEN orders: $X; writes $(writes v1); R0307: $R"

say "== 1c the target changed during the hold"
py target https://backup.example.com/nextgen-two >"$WORK/target2.json"; nx plan -f "$WORK/target2.json" --tenant root; say "  plan exit $CODE: $(say "$OUT" | tail -2 | tr '\n' ' ' | cut -c1-200)"
apply "$WORK/target2.json" root; T2=$(last)
sleep $((P + 2))
apply "$WORK/target.json" root
sleep $((P + 1))
X=$(orders_in "$V1" "$H" -)
[ -z "$X" ] && [ "$(writes v1)" = "$W1" ] && res "1c HELD target changed at $T2 and back: no order for v1, writes $W1" || res "1c BROKEN orders: $X; writes $(writes v1)"
say "  decisions about v1 since the hold: $(win "$V1" "$H" - | wc -l | tr -d ' ')"; win "$V1" "$H" - | cut -c1-220 | sed 's/^/    /'

say "== 1 lift orders a run"
hold w1 8101 none v1; L=$(last)
if O=$(waitorder "$V1" "$H" $((P + 2))); then res "1-lift HELD lifted at $L: $O"; else res "1-lift BROKEN no order within $((P + 2)) s of the lift at $L"; fi
sleep 1

say "== 1f a hold set while a run is in flight"
printf 'nothing\n' >"$A/backup-script"
F=$(last); N0=$(wc -l <"$A/orders" | tr -d ' ')
end=$(($(date +%s) + P + 6)); until RUN=$(bf v1 run) && [ -n "$RUN" ] && [ "$RUN" != '""' ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.1; done
say "  run in flight: $RUN (the fake node never answers it); newest $(bf v1 newest | cut -c1-14) failures $(bf v1 failures) listed $(bf v1 listed)"
NEWEST_BEFORE=$(bf v1 newest); LISTED_BEFORE=$(bf v1 listed)
hold w1 8101 recovering v1; H2=$(last)
sleep 1
win "$V1" "$F" - | cut -c1-260 | sed 's/^/    /'
RUN2=$(bf v1 run); FA=$(bf v1 failures)
{ [ -z "$RUN2" ] || [ "$RUN2" = '""' ]; } && [ "$FA" = 0 ] && res "1f-withdraw HELD run withdrawn, record run empty, failures $FA" || res "1f-withdraw BROKEN run $RUN2 failures $FA"
# The node is not told to stop. By hand: the backup such a node would write, at the target, tagged
# with this store, as fakenode.targetRun writes it. (The fake node cannot be made to finish late.)
REPO=$(ls "$TGT" | grep 'v1.json$' | head -1)
ORPHAN=$(python3 -I - "$TGT/$REPO" "$TGT/writes" <<'PY'
import json, sys, datetime, secrets
p, w = sys.argv[1], sys.argv[2]
bs = json.load(open(p))
b = dict(bs[-1]); b["id"] = secrets.token_hex(32); b["taken_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
bs.append(b); json.dump(bs, open(p, "w"))
open(w, "a").write("%s store %s backup %s\n" % (p.split("/")[-1][:-5], b["store"], b["id"]))
print(b["id"])
PY
)
say "  by hand, at the target under the hold: backup ${ORPHAN:0:14} in $REPO (now $(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$TGT/$REPO") backups there)"
sleep $((P + 1))
NEWEST_AFTER=$(bf v1 newest); LISTED_AFTER=$(bf v1 listed)
say "  the record under the hold: newest ${NEWEST_AFTER:0:14} (before ${NEWEST_BEFORE:0:14}), listed $LISTED_AFTER (before $LISTED_BEFORE); decisions naming the hand-made backup: $(decs "$V1" | grep -c "${ORPHAN:0:20}")"
printf 'done\n' >"$A/backup-script"
X=$(orders_in "$V1" "$H2" -)
[ -z "$X" ] && res "1f HELD no order after the withdrawal under the hold" || res "1f BROKEN $X"

say "== 2a hold set and lifted in one changeset, and back to back"
py two w1 8101 v1 >"$WORK/two.json"; nx apply -f "$WORK/two.json" --tenant a; say "  one changeset, two puts of w1: exit $CODE: $(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-200)"
nx get workload w1 --tenant a --field hold; say "  w1 hold now: $OUT"
hold w1 8101 none v1; L2=$(last)
if O=$(waitorder "$V1" "$H2" $((P + 2))); then say "  lifted at $L2: $O"; else res "2-lift BROKEN no order after lift at $L2"; fi
sleep $((P + 1))
hold w1 8101 recovering v1; HA=$(last); hold w1 8101 none v1; LA=$(last)
X=$(orders_in "$V1" "$HA" "$LA")
if O=$(waitorder "$V1" "$HA" $((2 * P + 2))); then res "2a HELD hold at $HA, lift at $LA back to back: orders inside the window: ${X:-none}; a run after: $O"; else res "2a BROKEN after a hold at $HA and lift at $LA no run is ordered in $((2 * P + 2)) s: $(win "$V1" "$HA" - | tail -3)"; fi

say "== 2b lifted and set again quickly"
hold w1 8101 recovering v1; sleep $((P + 1))
hold w1 8101 none v1; LB=$(last); hold w1 8101 recovering v1; HB=$(last)
W1=$(writes v1); sleep 0.3; W1b=$(writes v1)
sleep $((2 * P + 1))
X=$(orders_in "$V1" "$HB" -)
say "  lift at $LB, hold again at $HB; decisions since the lift:"; win "$V1" "$LB" - | cut -c1-230 | sed 's/^/    /'
[ -z "$X" ] && [ "$(writes v1)" = "$W1b" ] && res "2b HELD no order after the second hold at $HB in $((2 * P + 1)) s; target writes for v1 $W1b" || res "2b BROKEN orders after $HB: $X; writes $W1b -> $(writes v1)"
# what the lift's run left: at the target and in the record
python3 -I - "$TGT/$REPO" <<'PY'
import json, sys
bs = json.load(open(sys.argv[1])); print("  target's newest for v1: %s taken %s (%d backups)" % (bs[-1]["id"][:14], bs[-1]["taken_at"], len(bs)))
PY
say "  record's newest for v1: $(bf v1 newest | cut -c1-15) run $(bf v1 run) listed $(bf v1 listed)"

say "== 2c two workloads mount one volume"
hold w1 8101 none v1; sleep 1
py wl w1b 8103 recovering v1 >"$WORK/hold.json"; nx apply -f "$WORK/hold.json" --tenant a
res "2c NOTE a second workload mounting v1: exit $CODE: $(say "$OUT" | head -1 | cut -c1-160)"
hold w1 8101 recovering v1; sleep 1

say "== 2d a held workload deleted, the other still held; then the last held workload deleted"
hold w2 8102 recovering v2; H3=$(last); sleep $((P + 1))
X0=$(orders_in "$V2" "$H3" -)
nx get workload w2 --tenant a --field id; W2ID=$OUT
py del workload w2 >"$WORK/del.json"; apply "$WORK/del.json"; D3=$(last)
sleep $((2 * P + 2))
X=$(orders_in "$V2" "$D3" -)
nx get --id "$W2ID" --field state; say "  w2 state after the delete: $OUT"
say "  decisions about v2 since its workload's hold at $H3 (deleted at $D3):"; win "$V2" "$H3" - | cut -c1-230 | sed 's/^/    /'
[ -z "$X0" ] || res "2d BROKEN an order under w2's hold before the delete: $X0"
[ -n "$X" ] && res "2d NOTE once the one held workload is deleted, its volume is backed up again ($(say "$X" | wc -l | tr -d ' ') orders after $D3): no live workload mounts it" || res "2d NOTE after the held workload's delete no run of v2 was ordered in $((2 * P + 2)) s"

say "== 2e a held workload that is retiring (its node silent, so it stays retiring)"
py vol v8 >"$WORK/x.json"; apply "$WORK/x.json"; hold w8 8109 - v8
V8=$(vid v8); waitgood v8 30
hold w8 8109 recovering v8; H8=$(last); sleep $((P + 1))
nx get workload w8 --tenant a --field id; W8ID=$OUT
fake_down
py del workload w8 >"$WORK/del.json"; apply "$WORK/del.json"; D8=$(last)
sleep $((P + 1))
nx get --id "$W8ID" --field state; say "  w8's state: $OUT"
X=$(orders_in "$V8" "$H8" -); say "  orders of v8 since the hold, before an audit: ${X:-none}"
nx explain volume v8 --tenant a; say "$OUT" | grep -E 'would|held|waiting|orders' | head -3 | cut -c1-240 | sed 's/^ */  explain: /'
nx audit; say "$OUT" | grep -E 'controller:backups|missed|error' | head -4 | cut -c1-300 | sed 's/^/  audit: /'
X2=$(orders_in "$V8" "$H8" -)
if [ -n "$X2" ]; then res "2e NOTE with its one held workload retiring, v8 is ordered a run: $(say "$X2" | head -1 | cut -c1-200)"; else res "2e HELD with its one held workload retiring: no order of v8"; fi
fake_up; sleep $((P + 2))
say "  after fake-a came back:"; win "$V8" "$H8" - | cut -c1-220 | sed 's/^/    /' | head -6

say "== 2f a hold in another tenant"
py vol vb >"$WORK/x.json"; apply "$WORK/x.json" b
TEN=b hold wb 8104 - vb; VB=$(vid vb b)
end=$(($(date +%s) + 20)); until n=$(bf vb newest b) && [ -n "$n" ] && [ "$n" != '""' ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.2; done
TEN=b hold wb 8104 recovering vb; HF=$(last)
hold w1 8101 none v1; LF=$(last)
sleep $((2 * P + 2))
XB=$(orders_in "$VB" "$HF" -); XA=$(orders_in "$V1" "$LF" -)
[ -z "$XB" ] && [ -n "$XA" ] && res "2f HELD tenant b's held workload stops only b's volume (vb: no order since $HF); a's v1, lifted at $LF, ordered $(say "$XA" | wc -l | tr -d ' ') times" || res "2f BROKEN vb orders: $XB; v1 orders: $XA"

say "== 4 the feed: a reference dropped by an update, and one added"
py vol v5 >"$WORK/x.json"; apply "$WORK/x.json"; py vol v6 >"$WORK/x.json"; apply "$WORK/x.json"
hold w5 8105 - v5 v6
V5=$(vid v5) V6=$(vid v6)
waitgood v5 30; waitgood v6 30
hold w5 8105 recovering v5 v6; H5=$(last)
sleep $((2 * P + 1))
X=$(orders_in "$V6" "$H5" -)$(orders_in "$V5" "$H5" -)
[ -z "$X" ] && say "  w5 held at $H5 mounting v5 and v6: no order of either in $((2 * P + 1)) s" || res "4 BROKEN orders under w5's hold: $X"
hold w5 8105 recovering v5; DR=$(last)
if O=$(waitorder "$V6" "$DR" 2); then res "4-dropped HELD the held workload dropped its mount of v6 at $DR: v6 ordered within 2 s: $O"; else res "4-dropped BROKEN v6 was dropped from the held workload's mounts at $DR and no run is ordered in 2 s: $(win "$V6" "$H5" - | tail -2)"; fi
X=$(orders_in "$V5" "$H5" -); [ -z "$X" ] || res "4 BROKEN v5 ordered while still mounted by held w5: $X"
sleep $((P + 1))
hold w5 8105 recovering v5 v6; AD=$(last)
sleep $((2 * P + 2))
X=$(orders_in "$V6" "$AD" -)
[ -z "$X" ] && res "4-added HELD the held workload mounts v6 again at $AD: no order of v6 in $((2 * P + 2)) s" || res "4-added BROKEN $X"

say "== 3b a volume being made from a backup the target lacks, then replaced empty"
py vol v3 "$(printf 'ab%.0s' $(seq 32))" >"$WORK/x.json"; apply "$WORK/x.json"; hold w3 8106 - v3
V3=$(vid v3); S3=$(last)
sleep $((3 * P + 1))
say "  v3 from a backup the target lacks, $((3 * P + 1)) s: failures '$(bf v3 failures)' last_error '$(bf v3 last_error | cut -c1-80)' run '$(bf v3 run)'"
X=$(orders_in "$V3" 1.0 -); R=$(r0307 "$V3" 1.0 -)
nx volume replace v3 --empty --tenant a; say "  volume replace v3 --empty: exit $CODE: $(say "$OUT" | tail -1 | cut -c1-160)"; RP=$(last)
nx get volume_node v3 --tenant a --field contents; say "  contents just after the replace: $OUT"
if O=$(waitorder "$V3" "$RP" 40); then say "  after the replace: $O"; else say "  no order within 40 s of the replace"; fi
sleep $((P + 1))
FA=$(bf v3 failures); R2=$(r0307 "$V3" 1.0 -)
[ -z "$X" ] && [ -z "$R" ] && [ -z "$R2" ] && { [ -z "$FA" ] || [ "$FA" = 0 ]; } && res "3b-i HELD while being made from a backup: no order, no R0307; after replace --empty: failures '${FA}', no R0307" || res "3b-i BROKEN orders before the replace: $X; R0307: $R $R2; failures $FA"
win "$V3" 1.0 - | cut -c1-200 | sed 's/^/    /' | tail -8

say "== 3b-ii a made volume replaced empty with a run in flight"
printf 'nothing\n' >"$A/backup-script"
end=$(($(date +%s) + P + 6)); until RUN=$(bf v5 run) && [ -n "$RUN" ] && [ "$RUN" != '""' ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.1; done
hold w5 8105 none v5 v6; sleep 0.3
end=$(($(date +%s) + P + 6)); until RUN=$(bf v5 run) && [ -n "$RUN" ] && [ "$RUN" != '""' ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.1; done
say "  v5's run in flight: $RUN"
B5=$(last)
nx volume replace v5 --empty --tenant a; say "  volume replace v5 --empty while its node reports it present: exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)"
rm -f "$A/volumes/$V5"; sleep 1.5
nx volume replace v5 --empty --tenant a; say "  after the node lost it (its file removed): volume replace v5 --empty: exit $CODE: $(say "$OUT" | tail -1 | cut -c1-200)"
nx get volume_node v5 --tenant a --field contents; say "  contents just after the replace: $OUT"
printf 'done\n' >"$A/backup-script"
sleep $((2 * P + 2))
win "$V5" "$B5" - | cut -c1-230 | sed 's/^/    /' | head -8; say "  contents now: $(nx get volume_node v5 --tenant a --field contents; say "$OUT"); record: newest $(bf v5 newest | cut -c1-14) made_from '$(bf v5 made_from)'"
FA=$(bf v5 failures); R=$(r0307 "$V5" "$B5" -)
[ "$FA" = 0 ] && [ -z "$R" ] && res "3b-ii HELD failures $FA and no R0307 after the replace" || res "3b-ii BROKEN failures $FA; R0307: $R"

say "== 3a a volume its node never reports made, across a restart"
: >"$A0/volumes" 2>/dev/null || { mkdir -p "$A0"; : >"$A0/volumes"; }
printf '%s\n' "failed:the volume is not made on this node" >"$A0/backup-script"
fake0_up; sleep 1
py vol late >"$WORK/x.json"; apply "$WORK/x.json"; hold late 8107 - late
VL=$(vid late)
end=$(($(date +%s) + 30)); until nx get volume_node late --tenant a --field node && [ "$OUT" = fake-0 ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.2; done
say "  late fixed on: $OUT"
sleep $((3 * P + 1))
fake0_down; fake_down; stop; sleep $((2 * P)); start; fake_up; fake0_up
sleep $((3 * P + 1))
nx get volume_node late --tenant a --field contents; CT=$OUT
nx get volume_backup late --tenant a; RC=$CODE
X=$(decs "$VL" | grep -F 'controller:backups'); DG=$(decs "$VL" | grep -F 'R0307')
grep -F "late run" "$A0/orders" 2>/dev/null | head -2
[ "$RC" != 0 ] && [ -z "$X" ] && [ -z "$DG" ] && ! grep -qF "late run" "$A0/orders" 2>/dev/null && res "3a HELD contents $CT for about $((8 * P + 2)) s across a restart: no volume_backup record, no decision of controller:backups, no order, no R0307" || res "3a BROKEN record exit $RC; decisions: $X; R0307: $DG"
nx explain volume late --tenant a; say "$OUT" | grep -F 'reported it made' | head -1 | sed 's/^ */  explain: /'
rm -f "$A0/volumes"; printf 'done\n' >"$A0/backup-script"

say "== 6 stress: holds and lifts at random against a period of $P s"
: >"$WORK/windows"
hold w1 8101 none v1; sleep 1
for i in $(seq 1 25); do
	hold w1 8101 recovering v1; h=$(last)
	sleep "0.$((RANDOM % 9))"
	hold w1 8101 none v1; l=$(last)
	say "$h $l" >>"$WORK/windows"
	sleep "$((RANDOM % 2)).$((RANDOM % 9))"
done
hold w1 8101 recovering v1; HS=$(last); sleep $((P + 2))
decs "$V1" >"$WORK/v1.decs"
BAD=""
while read -r h l; do x=$(py win "$h" "$l" <"$WORK/v1.decs" | grep -F ' orders run '); [ -n "$x" ] && BAD="$BAD
$h..$l: $x"; done <"$WORK/windows"
x=$(py win "$HS" - <"$WORK/v1.decs" | grep -F ' orders run '); [ -n "$x" ] && BAD="$BAD
$HS..: $x"
[ -z "$BAD" ] && res "6-order HELD 25 hold windows and a last hold: no order decided at an index inside a window" || res "6-order BROKEN$BAD"
# backups at the target that the record never took
python3 -I - "$TGT/$REPO" "$WORK/v1.decs" "$ORPHAN" <<'PY'
import json, sys
bs = json.load(open(sys.argv[1])); d = open(sys.argv[2]).read()
miss = [b for b in bs if b["id"][:40] not in d and b["id"] != sys.argv[3]]
print("RESULT 6-target %s %d backups of v1 at the target, %d never taken by the record (beside the hand-made one)%s" % ("NOTE" if miss else "HELD", len(bs), len(miss), "".join("\n    %s taken %s" % (b["id"][:14], b["taken_at"]) for b in miss[:6])))
print("  newest at the target: %s taken %s" % (bs[-1]["id"][:14], bs[-1]["taken_at"]))
PY
say "  record's newest for v1 under the last hold: $(bf v1 newest | cut -c1-15) newest_at $(bf v1 newest_at) run '$(bf v1 run)' failures $(bf v1 failures)"
grep -F ' is withdrawn' "$WORK/v1.decs" | wc -l | sed 's/^ */  withdrawals decided for v1 in all: /'

say "== 6b holds aimed at the moment a run comes due"
: >"$WORK/windows2"
h=""
for off in 150 120 100 80 60 40 20 0 130 110 90 70 50 30 10 140 60 40; do
	OLDN=$(bf v1 newest_at)
	hold w1 8101 none v1; l=$(last)
	[ -n "$h" ] && say "$h $l" >>"$WORK/windows2"
	end=$(($(date +%s) + P + 4)); until NA=$(bf v1 newest_at) && [ "$NA" != "$OLDN" ] && R=$(bf v1 run) && { [ -z "$R" ] || [ "$R" = '""' ]; }; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.05; done
	python3 -I -c '
import datetime, re, sys, time
s = sys.argv[1].strip().strip("\""); m = re.match(r"^(.*T\d\d:\d\d:\d\d)(\.\d+)?Z$", s)
t = datetime.datetime.fromisoformat(m.group(1) + (m.group(2) or ".0")[:7] + "+00:00").timestamp() + float(sys.argv[2]) - float(sys.argv[3]) / 1000
d = t - time.time()
if d > 0: time.sleep(d)
' "$NA" "$P" "$off"
	hold w1 8101 recovering v1; h=$(last)
	sleep 0.7
done
sleep $((P + 1)); say "$h 999999.0" >>"$WORK/windows2"
decs "$V1" >"$WORK/v1.decs"
BAD="" NW=0
while read -r h l; do
	x=$(py win "$h" "$l" <"$WORK/v1.decs" | grep -F ' orders run '); [ -n "$x" ] && BAD="$BAD
$h..$l: $(say "$x" | cut -c1-200)"
	NW=$((NW + $(py win "$h" "$l" <"$WORK/v1.decs" | grep -cF ' is withdrawn')))
done <"$WORK/windows2"
[ -z "$BAD" ] && res "6b-order HELD 18 holds aimed at the due time: no order decided at an index inside a hold window ($NW runs withdrawn inside the windows)" || res "6b-order BROKEN an order decided after the hold's index ($NW runs withdrawn inside the windows):$BAD"
python3 -I - "$TGT/$REPO" "$WORK/v1.decs" "$ORPHAN" <<'PY2'
import json, sys
bs = json.load(open(sys.argv[1])); d = open(sys.argv[2]).read()
miss = [b for b in bs if b["id"][:40] not in d and b["id"] != sys.argv[3]]
print("RESULT 6b-target %s %d backups of v1 at the target, %d never taken by the record (beside the hand-made one)%s" % ("NOTE" if miss else "HELD", len(bs), len(miss), "".join("\n    %s taken %s" % (b["id"][:14], b["taken_at"]) for b in miss[:8])))
PY2

say "== 7 from_backup newest after a hold: which backup"
# Under the last hold: one more by hand, as a node finishing a withdrawn run would leave; then the
# volume and its workload are deleted and declared again from the newest.
ORPHAN2=$(python3 -I - "$TGT/$REPO" <<'PY'
import json, sys, datetime, secrets
p = sys.argv[1]; bs = json.load(open(p)); b = dict(bs[-1]); b["id"] = secrets.token_hex(32)
b["taken_at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"); bs.append(b); json.dump(bs, open(p, "w")); print(b["id"])
PY
)
RECN=$(bf v1 newest)
fake0_down
nx get workload w1 --tenant a --field id; W1ID=$OUT
nx get workload w1 --tenant a --field hold; say "  w1's hold at its delete: $OUT"
py del workload w1 >"$WORK/del.json"; nx apply -f "$WORK/del.json" --tenant a; say "  delete w1: exit $CODE $(say "$OUT" | tail -1 | cut -c1-120)"
end=$(($(date +%s) + 8)); until nx get --id "$W1ID" --field state && [ "$OUT" = retired ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.3; done
say "  w1's state up to 8 s after its delete: $OUT"
if [ "$OUT" != retired ]; then nx audit; say "$OUT" | grep -E 'missed|error' | cut -c1-260 | sed 's/^/  audit: /'; nx get --id "$W1ID" --field state; say "  w1's state after an audit: $OUT"; fi
py del volume v1 >"$WORK/del.json"; nx apply -f "$WORK/del.json" --tenant a; say "  delete v1: exit $CODE $(say "$OUT" | tail -1 | cut -c1-160)"
end=$(($(date +%s) + 10)); until nx get --id "$V1" --field state && [ "$OUT" = retired ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.3; done
say "  old v1's state: $OUT"
py vol v1 newest >"$WORK/x.json"; nx apply -f "$WORK/x.json" --tenant a; say "  v1 again, from_backup newest: exit $CODE $(say "$OUT" | tail -1 | cut -c1-160)"
hold w7 8108 - v1
end=$(($(date +%s) + 30)); until MF=$(bf v1 made_from) && [ -n "$MF" ] && [ "$MF" != '""' ]; do [ "$(date +%s)" -ge "$end" ] && break; sleep 0.3; done
nx get volume_node v1 --tenant a --field node; say "  new v1 on node: $OUT; last_error: $(bf v1 last_error | cut -c1-120)"
say "  the record's newest before: ${RECN:0:15}; the unrecorded backup at the target: ${ORPHAN2:0:14}; the new v1 was made from: ${MF:0:15}"
case $MF in *"${ORPHAN2:0:30}"*) res "7 NOTE from_backup newest took the backup the record never listed (the target's newest), not the record's newest" ;; *) res "7 NOTE made_from '${MF:0:15}'" ;; esac

say "== end"
nx status --field undeclared_reads; res "undeclared_reads $OUT"
nx status; say "$OUT" | grep -i -E 'audit|missed|undeclared|held' | head -8 | sed 's/^/  status: /'
say "  server log, missed triggers: $(grep -c 'a trigger was missed' "$D.out" "$D.err" | tr '\n' ' ')"; grep -h 'a trigger was missed' "$D.out" "$D.err" | head -5 | cut -c1-300
say "  panics: $(grep -ci panic "$D.out" "$D.err" | tr '\n' ' ')"
nx audit; say "  audit at the end:"; say "$OUT" | cut -c1-240 | sed 's/^/    /'
say "  decisions in all, by controller:"; nx decisions --from 1.0; say "$OUT" | awk '{print $2}' | sort | uniq -c | sed 's/^/    /'

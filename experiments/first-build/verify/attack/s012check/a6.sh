#!/usr/bin/env bash
# a6.sh (WORKDIR set): attack 6. fake-b, which ran f1, f2 (declared files) and w2 and went silent under
# release 11, returns to the raised store held to 14, then held to 15. The control: the same
# two sessions against release 11 restarted on a copy of the stopped store, with a copy of
# fake-b's state.
W=${WORKDIR:?set WORKDIR to the work folder the setup made}
. "$(dirname "$0")/lib.sh"
. "$(dirname "$0")/scn.sh"
B11=${NEXTGEN_R11:?set NEXTGEN_R11 to a release 11 binary}
TOKEN_owner=$(cat "$W/token.owner")
[ -e "$W/ctl3" ] && { echo "ctl3 exists"; exit 1; }
cp "$W/fake-b/instances.json" "$W/fake-b.instances.atkill"
mkdir -p "$W/ctl3n"
cp -Rp "$W/fake-b" "$W/ctl3n/fake-b"
# run NODEDIR FRAMES PROTO SECS: fake-b against $D for SECS
run() {
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$W/token.fake-b")" "$B12" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-b --dir "$1" \
		--script "$FSCRIPT" --time-scale "$SCALE" --protocol "$3" --test-frames "$2" >>"$1.log" 2>&1 &
	local p=$!
	sleep "$4"
	kill -TERM $p; wait $p 2>/dev/null
}
# --- the control: release 11 restarted on a copy
cp -Rp "$W/store.r11.stopped" "$W/ctl3"
cp "$W/main.secrets.key" "$W/ctl3.secrets.key"
D=$W/ctl3 CLI=$B11
start $B11 "$W/ctl3" || exit 1
run "$W/ctl3n/fake-b" "$W/frames.ctl3" 10-14 10
run "$W/ctl3n/fake-b" "$W/frames.ctl3" 10-15 10
for w in f1 f2 w2; do say "  control, release 11: $w instance $(vf $w instance.state) on $(vf $w instance.node), diagnosis $(vf $w diagnosis.code)"; done
stop
# --- release 12, the raised store (its server is running)
D=$W/main CLI=$B12
nx status --field cluster_version; say "the raised store: cluster version $OUT"
nx status --field last; L0=$OUT
run "$W/fake-b" "$W/frames.fake-b.r12" 10-14 10
for w in f1 f2 w2; do say "  release 12, fake-b back at 14: $w cut_off $(nx get workload $w --tenant a --field cut_off; say "$OUT"), instance $(vf $w instance.state) on $(vf $w instance.node), diagnosis $(vf $w diagnosis.code)"; done
cp "$W/fake-b/instances.json" "$W/fake-b.instances.r12-14"
run "$W/fake-b" "$W/frames.fake-b.r12" 10-15 10
cp "$W/fake-b/instances.json" "$W/fake-b.instances.r12-15"
nx decisions --from "1.$L0"; say "decisions since fake-b returned, backups aside:"; say "$OUT" | grep -v 'controller:backups' | cut -c1-260 | head -20
python3 -I - "$W/fake-b.instances.atkill" "$W/fake-b.instances.r12-14" "$W/fake-b.instances.r12-15" <<'PY'
import json, sys
def rows(p):
    d = json.load(open(p))
    return {r["assignment"]["name"]: (r["assignment"]["instance"], r["assignment"]["generation"], r.get("start"), r.get("stopped_at")) for r in d.get("instances") or []}
a, b, c = (rows(p) for p in sys.argv[1:4])
for k in sorted(set(a) | set(b) | set(c)):
    print("  fake-b %-6s %s" % (k, "identity, generation and start the same at the kill, back at 14 and back at 15" if a.get(k) == b.get(k) == c.get(k) else "DIFFERS: %s / %s / %s" % (a.get(k), b.get(k), c.get(k))))
PY
say "== release 11's own session at 14 before the raise"
python3 -I "$HERE/frames.py" "$W/frames.fake-b" | cut -c1-500
say "== release 12's sessions at 14 and at 15 after the raise"
python3 -I "$HERE/frames.py" "$W/frames.fake-b.r12" | cut -c1-500
say "== at 14: release 11 restarted (A) against release 12 raised (B)"
python3 -I "$HERE/frames.py" cmp "$W/frames.ctl3" 0 "$W/frames.fake-b.r12" 0 | cut -c1-500
say "== at 15: release 11 restarted (A) against release 12 raised (B)"
python3 -I "$HERE/frames.py" cmp "$W/frames.ctl3" 1 "$W/frames.fake-b.r12" 1 | cut -c1-500

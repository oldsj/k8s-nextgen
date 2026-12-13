#!/usr/bin/env bash
# bcheck item 5: after a sign-in's code's end the gateway's node is sent no code, also across a
# restart of the control plane, and with the code's end in the past at start. Fake node only.
set -u
BIN=${NEXTGEN:?set NEXTGEN}
ROOT=${TREE:?set TREE (experiments/first-build of the tree under test)}
WORK=${WORKDIR:?set WORKDIR}
FOR=6
PORT=$((30000 + RANDOM % 10000))
rm -rf "$WORK"; mkdir -p "$WORK"; chmod 700 "$WORK"
TOK=$WORK/tokens D=$WORK/main SENT=$WORK/fake-b.json
SPID="" FPID="" OUT="" CODE=0
say() { printf '%s\n' "$*"; }
res() { say "RESULT $*"; }
cleanup() { for p in $FPID $SPID; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT
nx() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1); CODE=$?; }
start() {
	rm -f "$D/nextgen.addr"; mkdir -p "$D"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_SIGN_IN_CODE_FOR=${FOR}s "$BIN" server --listen 127.0.0.1:$PORT --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	SPID=$!
	local i=0
	until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && { say "server not ready"; exit 1; }; sleep 0.1; done
}
stop() { kill -TERM "$SPID" 2>/dev/null; wait "$SPID" 2>/dev/null; SPID=""; }
fake_up() {
	mkdir -p "$WORK/fake-b"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$TOKEN_fake_b" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-b --dir "$WORK/fake-b" \
		--script page=listen:8080 --test-sign-ins-out "$SENT" >>"$WORK/fake-b/log" 2>&1 &
	FPID=$!
}
fake_down() { kill -TERM "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""; }
# back: after a start, wait up to 4 s for the node to be sent something new; else start it again.
back() {
	local i=0
	until [ -f "$SENT" ]; do i=$((i + 1)); [ $i -gt 40 ] && break; sleep 0.1; done
	if [ -f "$SENT" ]; then say "  the fake node came back by itself and was sent a set $(python3 -I -c 'import os,sys,time; print("%.1f" % (time.time() - os.stat(sys.argv[1]).st_mtime))' "$SENT") s ago"; else say "  the fake node was sent nothing in 4 s; started again"; fake_down; fake_up; fi
}
code() { python3 -I -c 'import secrets; a="ABCDEFGHJKMNPQRSTUVWXYZ23456789"; print("".join(secrets.choice(a) for _ in range(8)))'; }
# watch.py PATH ID MADE FOR SECS: poll what the node was last sent, every 10 ms for SECS. Prints
# the last time (ms relative to the code's end) the sign-in was seen with a code, the first time
# seen without, and whether any dump written after the code's end carried the code.
cat >"$WORK/watch.py" <<'PY'
import datetime, json, os, sys, time
path, sid, made, life, secs = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4]), float(sys.argv[5])
end = datetime.datetime.strptime(made, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp() + life
start = time.time(); last_with = None; first_without = None; late = 0; seen = 0; last_m = None
while time.time() - start < secs:
    try:
        m = os.stat(path).st_mtime
        ls = [l for s in (json.load(open(path)) or []) for l in ((s.get("built_in") or {}).get("live") or []) if l["id"] == sid]
    except Exception:
        ls = None; m = None
    now = time.time()
    if ls:
        seen += 1
        if ls[0]["code"]:
            last_with = int((now - end) * 1000)
            if m is not None and m > end + 0.05 and m != last_m:
                late += 1; last_m = m
        elif first_without is None:
            first_without = int((now - end) * 1000)
    time.sleep(0.01)
print("polls with the sign-in %d; last seen with its code %s ms; first seen without %s ms; dumps written after the code's end that carried it: %d" % (seen, last_with, first_without, late))
sys.exit(0 if late == 0 and first_without is not None and first_without <= 1000 else 1)
PY
admit() { # admit CODE [ARGS]: sets ID, MADE
	nx sign-in admit "$1" --yes "${@:2}"
	ID=$(say "$OUT" | sed -n 's/^admitted: sign-in [^ ]* (\([^)]*\)).*/\1/p')
	[ -n "$ID" ] || { say "admit printed no identity: $(say "$OUT" | sed -E 's/[A-HJKMNP-Z2-9]{8}/CODE/g' | head -3)"; return 1; }
	nx sign-in list
	MADE=$(say "$OUT" | grep "$ID" | sed -n 's/.* made \([^ ]*\) .*/\1/p')
}

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_fake_b=$("$BIN" token add --file "$TOK" --node fake-b | tail -1)
start; fake_up
sed 's/NAME/app/' "$ROOT/examples/stage2/tenant.json" >"$WORK/tenant.json"
nx apply -f "$WORK/tenant.json" --tenant root
printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$WORK/in"; OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set tsig --tenant root --dir "$D" <"$WORK/in" 2>&1)
printf '{"changes":[
	{"op":"put","kind":"gateway","name":"gw","fields":{"node":"fake-b","address":"192.0.2.10","sign_in_host":"sign-in.d.example.com"}},
	{"op":"put","kind":"domain","name":"d","fields":{"domain":"d.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k"}}]}' >"$WORK/edge.json"
nx apply -f "$WORK/edge.json" --tenant root; [ "$CODE" = 0 ] || say "edge: $OUT"
printf '{"changes":[
	{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
	{"op":"put","kind":"route","name":"page","fields":{"host":"page.d.example.com","to":"page","port":8080,"gateway":"gw"}}]}' >"$WORK/page.json"
nx apply -f "$WORK/page.json" --tenant app; [ "$CODE" = 0 ] || say "page: $OUT"
i=0; until python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d and d[0].get("built_in") is not None else 1)' "$SENT" 2>/dev/null; do i=$((i + 1)); [ $i -gt 150 ] && { say "the fake node was sent no built-in sign-in"; break; }; sleep 0.1; done

say "== 5a no restart: a full-life sign-in and one with a life of 20 s"
admit "$(code)" && { G=$(python3 -I "$WORK/watch.py" "$SENT" "$ID" "$MADE" $FOR $((FOR + 4))) && res "5a-full HELD $G" || res "5a-full BROKEN $G"; }
admit "$(code)" --test-lifetime 20s && { G=$(python3 -I "$WORK/watch.py" "$SENT" "$ID" "$MADE" $FOR $((FOR + 4))) && res "5a-short HELD $G" || res "5a-short BROKEN $G"; }

say "== 5b the control plane restarted before the code's end (the node stays up)"
for life in "" "--test-lifetime 20s"; do
	admit "$(code)" $life || continue
	sleep 1.5; stop; rm -f "$SENT"; sleep 1; start; back
	say "  the watch starts $(python3 -I -c 'import datetime,sys,time; print("%.1f" % (time.time() - datetime.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc).timestamp()))' "$MADE") s after the sign-in's made time $MADE; the code's life is $FOR s"
	grep -h 'sign-in' "$D.out" | tail -2 | cut -c1-260 | sed -E 's/[A-HJKMNP-Z2-9]{8}/CODE/g; s/^/  server: /'
	G=$(python3 -I "$WORK/watch.py" "$SENT" "$ID" "$MADE" $FOR $((FOR + 4))) && res "5b${life:+-short} HELD restart about 2.5 s into the code's 6 s: $G" || res "5b${life:+-short} BROKEN restart about 2.5 s into the code's 6 s: $G"
done

say "== 5c the control plane down across the code's end (the end in the past at start)"
for life in "" "--test-lifetime 20s"; do
	admit "$(code)" $life || continue
	sleep 1.5; stop; rm -f "$SENT"; sleep $((FOR + 1)); start; back
	G=$(python3 -I "$WORK/watch.py" "$SENT" "$ID" "$MADE" $FOR 8)
	say "  $G"
	# What the node holds last, after the start: with a code or without?
	python3 -I - "$SENT" "$ID" <<'PY' && res "5c${life:+-short} HELD after a start past the code's end, what the node was last sent carries no code" || res "5c${life:+-short} BROKEN after a start past the code's end, 8 s on, what the node was last sent still carries the code (or not the sign-in)"
import json, sys
ls = [l for s in (json.load(open(sys.argv[1])) or []) for l in ((s.get("built_in") or {}).get("live") or []) if l["id"] == sys.argv[2]]
print("  the node's last: %s" % ("no such sign-in" if not ls else ("with a code" if ls[0]["code"] else "no code, ends " + ls[0]["ends"])))
sys.exit(0 if ls and not ls[0]["code"] else 1)
PY
done

say "== 5d the node reconnects after the code's end"
admit "$(code)" --test-lifetime 30s && {
	sleep 1; fake_down; sleep $((FOR + 1)); rm -f "$SENT"; fake_up; sleep 3
	python3 -I - "$SENT" "$ID" <<'PY' && res "5d HELD a node that connects after the code's end is sent the sign-in with no code" || res "5d BROKEN"
import json, sys
ls = [l for s in (json.load(open(sys.argv[1])) or []) for l in ((s.get("built_in") or {}).get("live") or []) if l["id"] == sys.argv[2]]
print("  the node's first after reconnecting: %s" % ("no such sign-in" if not ls else ("with a code" if ls[0]["code"] else "no code, ends " + ls[0]["ends"])))
sys.exit(0 if ls and not ls[0]["code"] else 1)
PY
}
nx status --field undeclared_reads; res "undeclared_reads $OUT"
say "  panics: $(grep -ci panic "$D.out" "$D.err" | tr '\n' ' ')"

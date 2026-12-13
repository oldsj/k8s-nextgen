#!/bin/bash
# f2check attack harness: release 11 slice F2, "a node is given only content its own instances use".
# Laptop only, fake nodes. The server and every CLI call use the worktree's unmodified binary
# (bin/nextgen); the nodes are the checker's own client (bin/nextgen-atk: the fake node of a
# scratch copy of the tree, patched by patch-atk.py to ask what a file tells it and print each
# set and each answer raw).
# usage: attack.sh WORKDIR   (a fresh folder under the scratch folder)
set -u
S=$(cd "$(dirname "$0")" && pwd)
BIN=$S/bin/nextgen ATK=$S/bin/nextgen-atk
WORK=$1
[ -e "$WORK" ] && { echo "work folder exists: $WORK"; exit 1; }
mkdir -p "$WORK"
D=$WORK/store TOK=$WORK/tokens SCALE=10
A=$WORK/a B=$WORK/b C=$WORK/c
mkdir -p "$D" "$A" "$B" "$C"
PIDS=""
say() { printf '%s\n' "$*"; }
cleanup() {
	for p in $PIDS; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
}
trap cleanup EXIT
nx() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1); CODE=$?; }
fig() { nx status --field "$1"; say "$OUT"; }
sessions() {
	local end=$((SECONDS + 60))
	until [ "$(fig sessions_open)" = "$1" ]; do
		[ "$SECONDS" -ge "$end" ] && { say "!! sessions_open is $(fig sessions_open), want $1"; return 1; }
		sleep 0.2
	done
}
inlog() { # inlog SECS FILE TEXT
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && { say "!! \"$3\" not in $(basename "$2") after $1 s"; return 1; }
		sleep 0.1
	done
}
conv() { # conv TENANT NAME GEN
	local end=$((SECONDS + 60)) s g
	while :; do
		nx view workload "$2" --tenant "$1" --field outcome.state; s=$OUT
		nx view workload "$2" --tenant "$1" --field instance.generation; g=$OUT
		[ "$s" = converged ] && [ "$g" = "$3" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { say "!! $1/$2 is $s at generation $g, want converged at $3"; return 1; }
		sleep 0.2
	done
}
# page NAME SEED SIZE: a workload with one text file of SIZE bytes made from SEED
page() {
	python3 -I - "$1" "$2" "$3" <<'PY'
import hashlib, json, sys
name, seed, n = sys.argv[1], sys.argv[2].encode(), int(sys.argv[3])
parts, have, h = [], 0, seed
while have < n:
    h = hashlib.sha256(h).digest(); parts.append(h.hex()); have += 64
print(json.dumps({"changes": [{"op": "put", "kind": "workload", "name": name, "fields": {
    "image": "docker.io/library/busybox:1.37", "files": [{"path": "/etc/page.txt", "text": "".join(parts)[:n]}]}}]}))
PY
}
sumof() { python3 -I -c 'import hashlib,json,sys; print(hashlib.sha256(json.load(open(sys.argv[1]))["changes"][0]["fields"]["files"][0]["text"].encode()).hexdigest())' "$1"; }
node_up() { # node_up NAME DIR TOKENFILE [ENV=V ...] -- [FLAGS]
	local node=$1 dir=$2 tk=$3
	shift 3
	local envs=()
	while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
	[ $# -gt 0 ] && shift
	env NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$tk")" F2A_CTL="$dir.ctl" ${envs[@]+"${envs[@]}"} "$ATK" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$node" --dir "$dir" \
		--time-scale "$SCALE" "$@" >>"$dir.out" 2>&1 &
	NPID=$!
	PIDS="$PIDS $NPID"
}
node_down() { kill -TERM "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
iid() { grep -F "f2a inst name=$2 " "$1" | tail -1 | sed 's/.* id=\([0-9a-f-]*\) .*/\1/'; } # iid OUTFILE NAME
igen() { grep -F "f2a inst name=$2 " "$1" | tail -1 | sed 's/.* gen=\([0-9]*\) .*/\1/'; }
# ask DIR LABEL INSTANCE GEN SHA: one request from the node at DIR; prints the ask, the answer, the server's line
ask() {
	local dir=$1 label=$2 n0 s0
	n0=$(grep -c '^f2a answer ' "$dir.out")
	s0=$(cat "$D.out" "$D.err" | wc -l)
	printf '{"instance":"%s","generation":%s,"sha256":"%s"}\n' "$3" "$4" "$5" >"$dir.ctl.tmp"
	mv "$dir.ctl.tmp" "$dir.ctl"
	local end=$((SECONDS + 6))
	until [ "$(grep -c '^f2a answer ' "$dir.out")" -gt "$n0" ]; do
		[ "$SECONDS" -ge "$end" ] && { say "[$label] NO ANSWER in 6 s (instance $3 sha $5): $(tail -2 "$dir.out" | cut -c1-200)"; return 1; }
		sleep 0.05
	done
	ANS=$(grep '^f2a answer ' "$dir.out" | tail -1)
	RAW=$(grep '^f2a raw ' "$dir.out" | tail -1)
	say "[$label] ask instance=$3 gen=$4 sha256=$5"
	say "[$label]   $(say "$ANS" | sed 's/^f2a answer t=[0-9]* //' | cut -c1-330)"
	sleep 0.1
	say "[$label]   server: $(cat "$D.out" "$D.err" | tail -n +$((s0 + 1)) | grep -F 'file ' | tail -1 | cut -c1-330)"
}

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
for n in a b c; do "$BIN" token add --file "$TOK" --node "fake-$n" | tail -1 >"$WORK/token.$n"; done
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
SPID=$!
PIDS="$PIDS $SPID"
i=0
until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && { say "server not ready: $(tail -3 "$D.err")"; exit 1; }; sleep 0.1; done
for t in f g; do
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"f2check"}}]}' "$t" >"$WORK/t.json"
	nx apply -f "$WORK/t.json" --tenant root; say "tenant $t: $(say "$OUT" | tail -1)"
done
NONE=01234567-89ab-4cde-8f01-23456789abcd # an identity no object has
NOSUM=$(printf 'f2check: stored nowhere' | shasum -a 256 | cut -c1-64)
page mine xbytes 20000 >"$WORK/mine.json";  X=$(sumof "$WORK/mine.json")
page same xbytes 20000 >"$WORK/gsame.json"                       # tenant g, the same bytes as f/mine
page other zbytes 20000 >"$WORK/other.json"; Z=$(sumof "$WORK/other.json")
page gother zgbytes 20000 >"$WORK/gother.json"; ZG=$(sumof "$WORK/gother.json")
page gone gbytes 20000 >"$WORK/gone.json";  G=$(sumof "$WORK/gone.json")
page holder gbytes 20000 >"$WORK/holder.json"                    # tenant f, the same bytes as f/gone, on fake-b
page late qbytes 20000 >"$WORK/late.json";  Q=$(sumof "$WORK/late.json")
page glate qbytes 20000 >"$WORK/glate.json"
page mine x2bytes 20000 >"$WORK/mine2.json"; X2=$(sumof "$WORK/mine2.json")
page low lbytes 20000 >"$WORK/low.json";    L=$(sumof "$WORK/low.json")
page low l2bytes 20000 >"$WORK/low2.json";  L2=$(sumof "$WORK/low2.json")
say "digests: X=$X Z=$Z ZG=$ZG G=$G Q=$Q X2=$X2 L=$L L2=$L2 NOSUM=$NOSUM"

say; say "== setup: fake-b alone takes f/other (Z), g/gother (ZG), g/same (X bytes), f/holder (G bytes)"
node_up fake-b "$B" "$WORK/token.b"; BPID=$NPID
sessions 1
nx apply -f "$WORK/other.json" --tenant f; nx apply -f "$WORK/gother.json" --tenant g
nx apply -f "$WORK/gsame.json" --tenant g; nx apply -f "$WORK/holder.json" --tenant f
conv f other 1; conv g gother 1; conv g same 1; conv f holder 1
sleep 0.5
OTHER=$(iid "$B.out" other/0) GOTHER=$(iid "$B.out" gother/0) GSAME=$(iid "$B.out" same/0) HOLDER=$(iid "$B.out" holder/0)
say "on fake-b: other/0=$OTHER gother/0=$GOTHER g:same/0=$GSAME holder/0=$HOLDER"
grep '^f2a inst ' "$B.out" | tail -4 | cut -c1-260
node_down "$BPID"; sessions 0

say; say "== setup: fake-a alone takes f/mine (X) and f/gone (G)"
node_up fake-a "$A" "$WORK/token.a"; APID=$NPID
sessions 1
nx apply -f "$WORK/mine.json" --tenant f; nx apply -f "$WORK/gone.json" --tenant f
conv f mine 1; conv f gone 1
sleep 0.5
MINE=$(iid "$A.out" mine/0) GONE=$(iid "$A.out" gone/0)
say "on fake-a: mine/0=$MINE gone/0=$GONE"
grep '^f2a inst ' "$A.out" | tail -2 | cut -c1-260
for w in other holder; do nx view workload $w --tenant f --field instance.node; say "f/$w is on $OUT"; done
for w in gother same; do nx view workload $w --tenant g --field instance.node; say "g/$w is on $OUT"; done
node_up fake-b "$B" "$WORK/token.b"; BPID=$NPID
sessions 2

say; say "== item 6 (first half): Q is stored nowhere yet"
ask "$A" 6.before "$MINE" 1 "$Q"; R6A=$RAW
ask "$A" 6.before-other-inst "$OTHER" 1 "$Q"; R6C=$RAW

say; say "== item 1: fake-a asks for content held only by workloads on fake-b"
ask "$A" 1.same-tenant.own-instance "$MINE" 1 "$Z"
ask "$A" 1.same-tenant.other-nodes-instance "$OTHER" 1 "$Z"
ask "$A" 1.same-tenant.no-such-instance "$NONE" 1 "$Z"
ask "$A" 1.other-tenant.own-instance "$MINE" 1 "$ZG"
ask "$A" 1.other-tenant.other-nodes-instance "$GOTHER" 1 "$ZG"
ask "$A" 1.other-tenant.no-such-instance "$NONE" 1 "$ZG"
ask "$A" 1.zero-instance "00000000-0000-0000-0000-000000000000" 0 "$Z"
ask "$A" 1.bad-sha.upper "$MINE" 1 "$(say "$X" | tr a-f A-F)"
ask "$A" 1.control.own "$MINE" 1 "$X"

say; say "== item 2: tenant g holds the same bytes X (g/same, on fake-b) as fake-a's own f/mine"
ask "$A" 2.own-instance "$MINE" 1 "$X"
ask "$A" 2.g-instance "$GSAME" 1 "$X"
say "   store: file_content of X by tenant:"
for t in f g; do nx files --tenant $t; say "   files --tenant $t: $(say "$OUT" | grep -c . ) lines; X: $(say "$OUT" | grep -F "$X" | cut -c1-160)"; done

say; say "== item 6 (second half): Q now stored in f (late, placed wherever) and in g (glate)"
nx apply -f "$WORK/late.json" --tenant f --no-wait; nx apply -f "$WORK/glate.json" --tenant g --no-wait
conv f late 1; conv g glate 1
nx view workload late --tenant f --field instance.node; LATEON=$OUT
nx view workload glate --tenant g --field instance.node; say "f/late is on $LATEON, g/glate is on $OUT"
sleep 0.5
ask "$A" 6.after "$MINE" 1 "$Q"; R6B=$RAW
ask "$A" 6.after-other-inst "$OTHER" 1 "$Q"; R6D=$RAW
ask "$A" 6.nowhere "$MINE" 1 "$NOSUM"; R6N=$RAW
say "6: raw before: $R6A"
say "6: raw after:  $R6B"
[ "$R6A" = "$R6B" ] && say "6: SAME BYTES naming own instance, before and after the content exists in f and g" || say "6: DIFFERENT naming own instance"
[ "$R6C" = "$R6D" ] && say "6: SAME BYTES naming another node's instance, before and after" || say "6: DIFFERENT naming another node's instance"
[ "$(say "$R6B" | sed "s/$Q/D/g")" = "$(say "$R6N" | sed "s/$NOSUM/D/g")" ] && say "6: SAME BYTES but for the digest echoed, a stored digest against one stored nowhere" || say "6: DIFFERENT stored against nowhere"

say; say "== item 6 timing: 40 asks in one batch, a digest stored elsewhere (Z) and one stored nowhere, alternating"
n0=$(grep -c '^f2a answer ' "$A.out")
: >"$A.ctl.tmp"
for i in $(seq 20); do
	printf '{"instance":"%s","generation":1,"sha256":"%s"}\n{"instance":"%s","generation":1,"sha256":"%s"}\n' "$MINE" "$Z" "$MINE" "$NOSUM" >>"$A.ctl.tmp"
done
mv "$A.ctl.tmp" "$A.ctl"
end=$((SECONDS + 10))
until [ "$(grep -c '^f2a answer ' "$A.out")" -ge $((n0 + 40)) ] || [ "$SECONDS" -ge "$end" ]; do sleep 0.1; done
grep '^f2a answer ' "$A.out" | tail -40 | python3 -I -c '
import sys, statistics
rows = [(int(l.split()[2][2:]), l.split()[3][7:]) for l in sys.stdin]
z = sys.argv[1]
d = {"stored-elsewhere": [], "stored-nowhere": []}
for (t0, _), (t1, s) in zip(rows, rows[1:]):
    d["stored-elsewhere" if s == z else "stored-nowhere"].append((t1 - t0) / 1000)
for k, v in d.items():
    print("   gap before an answer, %s: n=%d median %.0f us, min %.0f, max %.0f" % (k, len(v), statistics.median(v), min(v), max(v)))
' "$Z"

say; say "== item 3: after a set that drops the instance or the file"
say "-- 3a: f/gone is deleted; its bytes G stay live in tenant f through f/holder on fake-b"
ask "$A" 3a.before "$GONE" 1 "$G"
printf '{"changes":[{"op":"delete","kind":"workload","name":"gone"}]}' >"$WORK/gone-del.json"
V0=$(grep -c '^f2a set ' "$A.out")
nx apply -f "$WORK/gone-del.json" --tenant f --no-wait; say "   delete: $(say "$OUT" | tail -1 | cut -c1-120)"
# ask at once and keep asking: every answer after the set that drops gone/0 must be a refusal
for i in 1 2 3 4 5 6; do ask "$A" "3a.during.$i" "$GONE" 1 "$G"; done
end=$((SECONDS + 30))
until ! grep '^f2a inst ' "$A.out" | tail -3 | grep -qF 'name=gone/0 ' && [ "$(grep -c '^f2a set ' "$A.out")" -gt "$V0" ] || [ "$SECONDS" -ge "$end" ]; do sleep 0.2; done
say "   fake-a's last set: $(grep '^f2a set ' "$A.out" | tail -1 | sed 's/t=[0-9]* //')"
ask "$A" 3a.after "$GONE" 1 "$G"
ask "$A" 3a.after.as-mine "$MINE" 1 "$G"
ask "$A" 3a.after.as-holder "$HOLDER" 1 "$G"
nx files --tenant f; say "   tenant f still holds G: $(say "$OUT" | grep -F "$G" | cut -c1-160)"
say "-- 3b: f/mine's file changes X -> X2; X is retired in tenant f and stays live in tenant g"
V0=$(grep -c '^f2a set ' "$A.out")
nx apply -f "$WORK/mine2.json" --tenant f --no-wait; say "   change: $(say "$OUT" | grep -i 'retired\|committed' | cut -c1-160 | tr '\n' ';')"
for i in 1 2 3 4 5 6; do ask "$A" "3b.during.$i" "$MINE" 1 "$X"; done
conv f mine 2; sleep 0.5
say "   fake-a's last sets: $(grep '^f2a set ' "$A.out" | tail -2 | sed 's/t=[0-9]* //' | tr '\n' ';')"
grep '^f2a inst name=mine/0 ' "$A.out" | tail -1 | cut -c1-260
ask "$A" 3b.after.old-digest "$MINE" 1 "$X"
ask "$A" 3b.after.old-digest.gen2 "$MINE" 2 "$X"
ask "$A" 3b.after.new-digest "$MINE" 2 "$X2"
for t in f g; do nx files --tenant $t; say "   files --tenant $t, X: $(say "$OUT" | grep -F "$X" | cut -c1-160)"; done
say "-- 3: order check: an answer with bytes for G or X that follows, in fake-a's own lines, a set without that instance or digest"
python3 -I - "$A.out" "$G" "$X" "$GONE" "$MINE" <<'PY'
import re, sys
out, G, X, GONE, MINE = sys.argv[1:]
cur, asks, bad, given = {}, [], 0, 0
inset = None
for l in open(out):
    if l.startswith("f2a set "):
        inset = {}
        cur = inset
    elif l.startswith("f2a inst "):
        m = re.search(r" id=(\S+) .* files=\[(.*)\]", l)
        cur[m.group(1)] = m.group(2)
    elif l.startswith("f2a ask "):
        m = re.search(r"instance=(\S+) gen=\d+ sha256=(\S+)", l)
        asks.append((m.group(1), m.group(2), m.group(2) in cur.get(m.group(1), "")))
    elif l.startswith("f2a answer "):
        m = re.search(r"sha256=(\S+) error=\"(.*)\" bytes=(\d+)", l)
        if asks and asks[0][1] == m.group(1):
            inst, s, entitled = asks.pop(0)
            if int(m.group(3)) > 0:
                given += 1
                if not entitled:
                    bad += 1
                    print("   BROKEN: bytes given for", s, "as", inst, "asked after a set without it")
print("   order check: %d answers with bytes to the checker's asks, %d of them asked after a set that did not send that digest to that instance" % (given, bad))
PY

say; say "== item 5: two sessions for one node name"
say "-- 5a: a second process with a copy of fake-a's folder (same key, same incarnation), while fake-a is open"
cp -R "$A" "$WORK/a-copy"
EARLY=$(printf '{"instance":"%s","generation":2,"sha256":"%s"}\n{"instance":"%s","generation":1,"sha256":"%s"}' "$MINE" "$X2" "$OTHER" "$Z")
node_up fake-a "$WORK/a-copy" "$WORK/token.a" "F2A_EARLY=$EARLY"; P5A=$NPID
sleep 3
node_down "$P5A"
grep -v '^f2a inst\|^file \|^assignment set' "$WORK/a-copy.out" | head -6 | cut -c1-300
say "   answers the copy got: $(grep -c '^f2a answer ' "$WORK/a-copy.out")"
say "-- 5b: a new machine (new key, new incarnation) with fake-a's token, while fake-a is open"
mkdir -p "$WORK/a-new"
node_up fake-a "$WORK/a-new" "$WORK/token.a" "F2A_EARLY=$EARLY"; P5B=$NPID
sleep 3
node_down "$P5B"
head -4 "$WORK/a-new.out" | cut -c1-300
say "   answers the new machine got: $(grep -c '^f2a answer ' "$WORK/a-new.out")"
say "   fake-a itself is still in session: sessions_open $(fig sessions_open)"
say "-- 5c: fake-a reconnects (same folder, a new process) and asks before it has read any set"
node_down "$APID"; sessions 1
L0=$(wc -l <"$A.out")
EARLY=$(printf '{"instance":"%s","generation":1,"sha256":"%s"}\n{"instance":"%s","generation":2,"sha256":"%s"}\n{"instance":"%s","generation":2,"sha256":"%s"}' "$OTHER" "$Z" "$MINE" "$X" "$MINE" "$X2")
node_up fake-a "$A" "$WORK/token.a" "F2A_EARLY=$EARLY"; APID=$NPID
sessions 2; sleep 1
tail -n +$((L0 + 1)) "$A.out" | grep '^f2a \(ask\|set\|answer\)\|welcomed' | sed 's/t=[0-9]* //' | cut -c1-260 | head -12
say "   server:"; cat "$D.out" "$D.err" | grep -F 'node fake-a: file' | tail -3 | cut -c1-260
say "-- 5d: a session that is never sent a set with files: fake-c, new, with no instance"
EARLY=$(printf '{"instance":"%s","generation":2,"sha256":"%s"}\n{"instance":"%s","generation":1,"sha256":"%s"}' "$MINE" "$X2" "$OTHER" "$Z")
node_up fake-c "$C" "$WORK/token.c" "F2A_EARLY=$EARLY"; CPID=$NPID
sessions 3; sleep 1
grep '^f2a \(ask\|set\|answer\)' "$C.out" | sed 's/t=[0-9]* //' | cut -c1-260 | head -8
node_down "$CPID"; sessions 2

say; say "== item 4: a session below 15 (fake-c at --protocol 10-14) and its kept contents"
node_down "$APID"; node_down "$BPID"; sessions 0
L0=$(wc -l <"$C.out")
node_up fake-c "$C" "$WORK/token.c" -- --protocol 10-14; CPID=$NPID
sessions 1
nx apply -f "$WORK/low.json" --tenant f; conv f low 1
nx view workload low --tenant f --field instance.node; say "f/low is on $OUT"
node_up fake-a "$A" "$WORK/token.a"; APID=$NPID
node_up fake-b "$B" "$WORK/token.b"; BPID=$NPID
sessions 3; sleep 0.5
LOW=$(iid "$C.out" low/0)
say "-- 4a: every set fake-c was sent so far (instances and files, bytes hashed here)"
tail -n +$((L0 + 1)) "$C.out" | grep '^f2a \(set\|inst\)' | sed 's/t=[0-9]* //' | cut -c1-260
say "-- 4b: the session at 14 asks for a content, its own (L) and another node's (Z)"
ask "$C" 4b.own "$LOW" 1 "$L"
ask "$C" 4b.other "$OTHER" 1 "$Z"
say "-- 4c: f/low's file changes L -> L2 (L retired at once); every set fake-c is then sent"
L1=$(wc -l <"$C.out")
nx apply -f "$WORK/low2.json" --tenant f --no-wait; say "   change: $(say "$OUT" | grep -i 'retired\|committed' | cut -c1-160 | tr '\n' ';')"
conv f low 2; sleep 1
tail -n +$((L1 + 1)) "$C.out" | grep '^f2a \(set\|inst\)' | sed 's/t=[0-9]* //' | cut -c1-260
say "   (L=$L L2=$L2)"
say "-- 4d: any file bytes, in any set to fake-c, that are not L or L2"
grep '^f2a inst ' "$C.out" | grep -o ':inline:[0-9a-f]*:[0-9]*' | sort | uniq -c
say "-- 4e: other workloads change on other nodes while fake-c's session is open: g/same X -> new bytes, then fake-c's sets"
page same x9bytes 20000 >"$WORK/gsame2.json"
L1=$(wc -l <"$C.out")
nx apply -f "$WORK/gsame2.json" --tenant g; conv g same 2; sleep 0.5
say "   sets to fake-c since: $(tail -n +$((L1 + 1)) "$C.out" | grep -c '^f2a set ')"

say; say "== the server's lines about file requests, counted"
cat "$D.out" "$D.err" | grep -F 'file ' | sed 's/sha256 [0-9a-f]*/sha256 D/g; s/instance [0-9a-f-]*/instance I/g; s/generation [0-9]*/generation N/; s/^[^n]*node/node/' | sort | uniq -c | cut -c1-260
say; say "== bytes given, by node (the server's own lines)"
cat "$D.out" "$D.err" | grep -F 'file content sha256' | sed 's/^[^n]*node/node/' | cut -c1-200
say; say "done; work folder $WORK"

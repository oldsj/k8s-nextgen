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


# ---- attack2: the windows run 1 did not hit, and a takeover. (The helpers above are attack.sh's.)
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
for n in a b c; do "$BIN" token add --file "$TOK" --node "fake-$n" | tail -1 >"$WORK/token.$n"; done
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
SPID=$!
PIDS="$PIDS $SPID"
i=0
until [ -f "$D/nextgen.addr" ]; do i=$((i + 1)); [ $i -gt 300 ] && { say "server not ready: $(tail -3 "$D.err")"; exit 1; }; sleep 0.1; done
for t in f g; do
	printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"f2check"}}]}' "$t" >"$WORK/t.json"
	nx apply -f "$WORK/t.json" --tenant root
done
page mine xbytes 20000 >"$WORK/mine.json";  X=$(sumof "$WORK/mine.json")
page same xbytes 20000 >"$WORK/gsame.json"
page mine x2bytes 20000 >"$WORK/mine2.json"; X2=$(sumof "$WORK/mine2.json")
page low lbytes 20000 >"$WORK/low.json";    L=$(sumof "$WORK/low.json")
python3 -I - "$WORK/low.json" >"$WORK/low2.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["changes"][0]["fields"]["files"][0]["text"] = "changed " + c["changes"][0]["fields"]["files"][0]["text"][8:]
c["changes"].append({"op": "put", "kind": "workload", "name": "lowb", "fields": {"image": "docker.io/library/busybox:1.37"}})
print(json.dumps(c))
PY
say "digests: X=$X X2=$X2 L=$L"
node_up fake-b "$B" "$WORK/token.b"; BPID=$NPID
sessions 1
nx apply -f "$WORK/gsame.json" --tenant g; conv g same 1
node_down "$BPID"; sessions 0
node_up fake-a "$A" "$WORK/token.a"; APID=$NPID
sessions 1
nx apply -f "$WORK/mine.json" --tenant f; conv f mine 1; sleep 0.5
MINE=$(iid "$A.out" mine/0)
node_up fake-b "$B" "$WORK/token.b"; BPID=$NPID
sessions 2
nx view workload same --tenant g --field instance.node; say "g/same (X bytes) is on $OUT; f/mine (X) is on fake-a as $MINE"

say; say "== W1: fake-a floods asks for X as mine/0 while f/mine's file changes X -> X2 (X retired in f, live in g)"
(
	end=$((SECONDS + 4))
	while [ "$SECONDS" -lt "$end" ]; do
		for i in $(seq 400); do printf '{"instance":"%s","generation":1,"sha256":"%s"}\n' "$MINE" "$X"; done >"$A.ctl.tmp"
		mv "$A.ctl.tmp" "$A.ctl"
		while [ -e "$A.ctl" ]; do sleep 0.005; done
	done
) &
FLOOD=$!
sleep 1
nx apply -f "$WORK/mine2.json" --tenant f --no-wait; say "   change: $(say "$OUT" | grep -i 'retired\|committed' | cut -c1-160 | tr '\n' ';')"
wait "$FLOOD"
sleep 1
say "   fake-a's own lines, in order, run-length (asks left out):"
grep '^f2a \(set\|answer\)\|^f2a inst name=mine/0' "$A.out" | python3 -I -c '
import re, sys
x, x2 = sys.argv[1], sys.argv[2]
seq = []
def add(k):
    if seq and seq[-1][0] == k: seq[-1][1] += 1
    else: seq.append([k, 1])
for l in sys.stdin:
    if l.startswith("f2a set "):
        add("SET " + re.search(r"version=\d+", l).group(0))
    elif l.startswith("f2a inst "):
        add("  mine/0 " + re.search(r"gen=\d+", l).group(0) + " sent " + ("X" if x in l else "X2" if x2 in l else "?"))
    else:
        m = re.search(r"sha256=(\S+) error=\"(.*)\" bytes=(\d+)", l)
        name = "X" if m.group(1) == x else "X2" if m.group(1) == x2 else m.group(1)[:8]
        e = m.group(2)
        kind = "GIVEN %s bytes" % m.group(3) if not e else "could not be read: " + e.split("could not be read: ")[1] if "could not be read" in e else "refused (not sent to that instance)" if e.startswith("no instance of this node") else e
        add("answer for %s: %s" % (name, kind))
for k, n in seq:
    print("   %5d x %s" % (n, k[:230]))
' "$X" "$X2"
say "   the server's lines for fake-a, counted:"
cat "$D.out" "$D.err" | grep -F 'node fake-a: file ' | sed 's/^[^n]*node/node/; s/instance [0-9a-f-]*/instance I/' | sed "s/$X/X/g; s/$X2/X2/g" | sort | uniq -c | cut -c1-300
for t in f g; do nx files --tenant $t; say "   files --tenant $t, X: $(say "$OUT" | grep -F "$X" | cut -c1-160)"; done

say; say "== W2: a session at 14 (fake-c, alone open) while one changeset changes f/low's file and adds f/lowb"
node_down "$APID"; node_down "$BPID"; sessions 0
node_up fake-c "$C" "$WORK/token.c" -- --protocol 10-14; CPID=$NPID
sessions 1
nx apply -f "$WORK/low.json" --tenant f; conv f low 1; sleep 0.5
L2=$(sumof "$WORK/low2.json")
L1=$(wc -l <"$C.out")
nx apply -f "$WORK/low2.json" --tenant f --no-wait; say "   change: $(say "$OUT" | grep -i 'retired\|committed' | cut -c1-160 | tr '\n' ';')"
conv f low 2; conv f lowb 1; sleep 1
say "   (L=$L, retired by the change; L2=$L2)"
say "   every set fake-c was sent after the change:"
tail -n +$((L1 + 1)) "$C.out" | grep '^f2a \(set\|inst\)' | sed 's/t=[0-9]* //; s/01[0-9a-f]*-\([0-9a-f]*\)-[0-9a-f-]* /\1.. /' | sed "s/$L2/L2/g; s/$L/L/g" | cut -c1-200
say "   the server's lines about fake-c: $(cat "$D.out" "$D.err" | grep -F 'node fake-c' | grep -ci 'file\|content')"

say; say "== 5e: fake-a's process is gone; a new machine (new key) comes with a copy of fake-a's token and asks at once"
mkdir -p "$WORK/a-new"
EARLY=$(printf '{"instance":"%s","generation":2,"sha256":"%s"}' "$MINE" "$X2")
node_up fake-a "$WORK/a-new" "$WORK/token.a" "F2A_EARLY=$EARLY"; P5=$NPID
sleep 8
node_down "$P5"
grep -v '^file \|^assignment set' "$WORK/a-new.out" | sed 's/t=[0-9]* //' | cut -c1-420 | uniq -c | head -12
say "   answers with bytes the new machine got: $(grep '^f2a answer ' "$WORK/a-new.out" | grep -vc 'bytes=0 ')"
say; say "done; work folder $WORK"

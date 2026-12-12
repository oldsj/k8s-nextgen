#!/bin/bash
# backup-drill.sh: tests scripts/home-trial/backup.sh and restore-drill.sh against a server
# taking writes (plans/home-trial.md, C6, "The control plane"). Linux only (GNU tools).
#
# A writer adds, one after another, a volume vN and a secret wN in tenant root/bk. While it
# runs, backup.sh copies the store; the drill restores the copy into an empty directory and
# starts a server on it. The copy is consistent when the restored volumes are exactly
# v1..vK with no gap, K is at least the count before the backup began, every secret version
# opens, and no file in the backup equals the root key. Then: the refusals of a target that
# would hold the key, and a restore whose sealed file is older than its store, which the
# drill must report (a version that does not open, and R0501). Last: a node given as lost at
# a restore, whose server reads a token file that still holds its old line, enrolled again.
set -uo pipefail
cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-$PWD/bin/nextgen}
HT=$PWD/scripts/home-trial
WORK=$(mktemp -d "${TMPDIR:-/tmp}/backup-drill.XXXXXX")
PID="" WPID=""
say() { printf '%s\n' "$*"; }
fail() { say "FAIL: $*"; exit 1; }
cleanup() {
	[ -n "$WPID" ] && kill "$WPID" 2>/dev/null
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	pkill -f "server --dir $WORK/" 2>/dev/null
	pkill -f "fake run .*--dir $WORK/" 2>/dev/null
}
trap cleanup EXIT

D=$WORK/main
KEYDIR=$WORK/keys
mkdir -p "$KEYDIR" "$WORK/agent"
export NEXTGEN_TOKEN
NEXTGEN_TOKEN=$("$BIN" token add --file "$WORK/tokens" --person owner --role admin | tail -1)
"$BIN" server --dir "$D" --tokens "$WORK/tokens" --secret-key "$KEYDIR/secrets.key" >"$WORK/main.out" 2>"$WORK/main.err" &
PID=$!
until [ -s "$D/nextgen.addr" ]; do kill -0 "$PID" 2>/dev/null || fail "server: $(tail -3 "$WORK/main.err")"; sleep 0.1; done
nx() { "$BIN" "$@" --dir "$D"; }
printf '{"changes":[{"op":"put","kind":"tenant","name":"bk"}]}' >"$WORK/t.json"
nx apply -f "$WORK/t.json" --tenant root >/dev/null || fail "tenant"
printf 'not a real key\n' >"$WORK/agent/key"

say "== the writer"
(
	i=0
	while :; do
		i=$((i + 1))
		printf '{"changes":[{"op":"put","kind":"volume","name":"v%d","fields":{"class":"pinned","size":"64Mi"}}]}' $i >"$WORK/v.json"
		nx apply -f "$WORK/v.json" --tenant root/bk >/dev/null 2>&1 || exit 1
		head -c 24 /dev/urandom | base64 | nx secret set "w$i" value=- --tenant root/bk >/dev/null 2>&1 || exit 1
		echo $i >"$WORK/written"
	done
) &
WPID=$!
until [ "$(cat "$WORK/written" 2>/dev/null || echo 0)" -ge 30 ]; do sleep 0.5; done
before=$(cat "$WORK/written")
say "$before volumes and secrets written; the backup starts while the writer runs"

say "== refusals"
out=$("$HT/backup.sh" --target "$KEYDIR/.." --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" 2>&1) && fail "a target holding the key was accepted"
say "$out" | grep -q "would hold the secrets root key" || fail "refusal: $out"
say "  $out"
out=$("$HT/backup.sh" --target "$D/bk" --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" 2>&1) && fail "a target in the store was accepted"
say "  $out"

say "== the backup"
"$HT/backup.sh" --target "$WORK/backups" --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" || fail "backup"
B1=$(ls -d "$WORK"/backups/nextgen-* | tail -1)
sleep 3
kill "$WPID"; wait "$WPID" 2>/dev/null; WPID=""
after=$(cat "$WORK/written")
say "the writer stopped at $after"
find "$B1" -type f -print0 | while IFS= read -r -d '' f; do cmp -s "$f" "$KEYDIR/secrets.key" && echo "$f"; done | grep -q . && fail "a file in the backup equals the key"
say "no file in the backup equals the root key; files: $(cd "$B1" && find . -type f | sort | tr '\n' ' ')"

say "== the restore"
"$HT/restore-drill.sh" --from "$B1" --into "$WORK/r1" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" --keep-running | tee "$WORK/drill1" || fail "the restore drill"
names=$("$BIN" list volume --tenant root/bk --dir "$WORK/r1/server" | awk '$NF=="live"{print $1}' | sed 's/^v//' | sort -n)
k=$(echo "$names" | wc -l)
[ "$names" = "$(seq 1 "$k")" ] || fail "the restored volumes are not v1..v$k with no gap: $(echo $names)"
[ "$k" -ge "$before" ] || fail "restored $k volumes, fewer than the $before written before the backup"
say "restored volumes v1..v$k, no gap ($before written before the backup began, $after at the end)"
pkill -f "server --dir $WORK/r1/server"

say "== a sealed file older than the store"
nx snapshot >/dev/null
"$HT/backup.sh" --target "$WORK/backups" --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" >/dev/null || fail "backup 2"
printf 'x' | nx secret set late value=- --tenant root/bk >/dev/null || fail "secret late"
sleep 1
"$HT/backup.sh" --target "$WORK/backups" --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" >/dev/null || fail "backup 3"
old=$(ls -d "$WORK"/backups/nextgen-* | tail -2 | head -1)
new=$(ls -d "$WORK"/backups/nextgen-* | tail -1)
[ "$old" != "$new" ] || fail "backups 2 and 3 share a name"
cp -a "$new" "$WORK/mixed"
cp "$old/server/secrets.sealed" "$WORK/mixed/server/secrets.sealed"
sum=$(sha256sum "$WORK/mixed/server/secrets.sealed" | cut -d' ' -f1)
sed -i "s|^[0-9a-f]\{64\}  ./server/secrets.sealed$|$sum  ./server/secrets.sealed|" "$WORK/mixed/MANIFEST"
# The MANIFEST was changed by hand, so its MAC no longer verifies: restore must refuse it.
"$BIN" restore --from "$WORK/mixed" --secret-key "$KEYDIR/secrets.key" --dir "$WORK/r2x/server" >"$WORK/drill2x" 2>&1 && fail "restore took a backup whose MANIFEST was changed after its MAC"
grep -q "does not verify under the root key" "$WORK/drill2x" || fail "drill 2x: $(cat "$WORK/drill2x")"
say "  a MANIFEST changed after its MAC: $(cut -c1-120 "$WORK/drill2x" | head -1)"
# The owner mixing two of their own backups, with the key at hand, makes the MAC again.
sed -i '/^key_id /d; /^mac /d' "$WORK/mixed/MANIFEST"
"$BIN" backup mac --dir "$WORK/mixed" --secret-key "$KEYDIR/secrets.key" || fail "backup mac"
"$HT/restore-drill.sh" --from "$WORK/mixed" --into "$WORK/r2" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" >"$WORK/drill2" 2>&1 && fail "the drill passed a sealed file older than the store: $(cat "$WORK/drill2")"
# `nextgen restore`, the drill's first step, now names the version before anything is put in place.
grep -q "secret late version 1 in root/bk is missing from the backup's sealed file" "$WORK/drill2" || fail "drill 2: $(cat "$WORK/drill2")"
grep "secret late" "$WORK/drill2" | sed 's/^/  /' | cut -c1-200

say "== a lost node enrolled again while its old line is still in the token file"
# The case: the server reads a token file the restore did not write, so the lost node's old
# line is still there. The old agent must stay out; `token add --node` beside the old line
# must not fail without a word; and with the store named it must simply work.
addr() { a=$(cat "$1/nextgen.addr"); case $a in http*) say "$a" ;; *) say "http://$a" ;; esac; }
fakes=""
fake() { NEXTGEN_TOKEN="$2" "$BIN" fake run --server "$1" --node n1 --dir "$3" >>"$3.log" 2>&1 & fakes="$fakes $!"; }
opened() { grep -c "session .* opened for" "$1" || true; }
OLDTOK=$("$BIN" token add --file "$WORK/tokens" --node n1 | tail -1)
fake "$(addr "$D")" "$OLDTOK" "$WORK/fake-old"
i=0; until nx node n1 2>/dev/null | grep -q session; do i=$((i + 1)); [ $i -gt 100 ] && fail "the node did not open a session before the backup"; sleep 0.1; done
OLDTOK2=$("$BIN" token add --file "$WORK/tokens" --node n1 | tail -1) # a second old line, left as token add wrote it
nx snapshot >/dev/null
"$HT/backup.sh" --target "$WORK/backups" --dir "$D" --tokens "$WORK/tokens" --agent-dir "$WORK/agent" --secret-key "$KEYDIR/secrets.key" --bin "$BIN" >/dev/null || fail "backup 4"
kill $fakes 2>/dev/null; fakes=""
B4=$(ls -d "$WORK"/backups/nextgen-* | tail -1)
"$BIN" restore --from "$B4" --secret-key "$KEYDIR/secrets.key" --dir "$WORK/r3/server" --tokens "$WORK/r3/written-by-restore" --node-lost n1 >"$WORK/restore3" 2>&1 || fail "restore 3: $(tail -2 "$WORK/restore3")"
mkdir -p "$WORK/elsewhere"
cp -p "$WORK/tokens" "$WORK/elsewhere/tokens" # the file the server reads: it still holds n1's old lines
# The edge, on purpose: the first old line is stamped as an older build would have written it
# in the restore's own second, a whole-second time. It cannot be told from a line added
# before the restore within that second, so it must be refused (authz.notAfter).
python3 -I - "$WORK/elsewhere/tokens" "$WORK/r3/server/restored" "$OLDTOK" <<'PY' || fail "stamping the old line"
import hashlib, json, sys
path, marker, token = sys.argv[1:]
second = json.load(open(marker))["at"][:19] + "Z"
want = hashlib.sha256(token.encode()).hexdigest()
out, hit = [], 0
for line in open(path):
    l = json.loads(line)
    if l.get("sha256") == want:
        l["added"], hit = second, hit + 1
    out.append(json.dumps(l, separators=(",", ":")) + "\n")
assert hit == 1, hit
open(path, "w").writelines(out)
PY
"$BIN" server --dir "$WORK/r3/server" --listen 127.0.0.1:0 --tokens "$WORK/elsewhere/tokens" --secret-key "$KEYDIR/secrets.key" >"$WORK/r3.log" 2>&1 &
R3=$!
until [ -s "$WORK/r3/server/nextgen.addr" ]; do kill -0 "$R3" 2>/dev/null || fail "server 3: $(tail -3 "$WORK/r3.log")"; sleep 0.1; done
U3=$(addr "$WORK/r3/server")
fake "$U3" "$OLDTOK" "$WORK/fake-old"
fake "$U3" "$OLDTOK2" "$WORK/fake-old2"
sleep 3
[ "$(opened "$WORK/r3.log")" = 0 ] || fail "the lost node's old agent opened a session"
grep -q "^tokens: the line for node n1 .* is refused: it was added before the restore" "$WORK/r3.log" || fail "the server did not say it refuses the old line: $(grep '^tokens:' "$WORK/r3.log")"
grep -q "^tokens: the line for node n1 added [0-9T:-]*Z is refused: its time is kept to the second and is the second of the restore" "$WORK/r3.log" ||
	fail "the server did not refuse the line stamped with the restore's own second: $(grep '^tokens:' "$WORK/r3.log")"
say "  the old agent, with either old token: no session. $(grep -c '^tokens: the line for node n1' "$WORK/r3.log") lines in the server's log, one for each refused line"
say "  the line stamped with the restore's own second, to the second: refused, and the server says why:"
grep "^tokens: the line for node n1 .* its time is kept to the second" "$WORK/r3.log" | sed "s|$WORK|WORK|g" | cut -c1-330 | sed 's/^/    /'
# Added beside the old line, with nothing to tell token add about the restore: refused, and said once.
sleep 1
out=$("$BIN" token add --file "$WORK/elsewhere/tokens" --node n1) || fail "token add: $out"
T2=$(say "$out" | tail -1)
# token add found no store to ask (this one is not beside the file), and says so where the person is.
say "$out" | grep -q "^note: could not tell whether n1 was given as lost at a restore.*--dir D.*token remove --file" || fail "token add did not say it could not tell whether n1 was lost: $(say "$out" | sed '$d')"
say "  token add, no store to ask: $(say "$out" | grep '^note:' | sed "s|$WORK|WORK|g" | cut -c1-140)..."
fake "$U3" "$T2" "$WORK/fake-beside"
sleep 5
[ "$(opened "$WORK/r3.log")" = 0 ] || fail "a line carrying the lost node's actor opened a session"
n=$(grep -c "^tokens: the line for node n1 .* is refused: it was added beside" "$WORK/r3.log")
[ "$n" = 1 ] || fail "the server said $n times, not once, why the line added beside the old one is refused: $(grep '^tokens:' "$WORK/r3.log")"
say "  added beside the old line: no session, and the server says why, once:"
grep "^tokens: the line for node n1 .* added beside" "$WORK/r3.log" | cut -c1-330 | sed 's/^/    /'
grep -q "^tokens: the line for node n1 .* added beside.*token remove --file .* Or in one step.*token add --file .* --node n1 --dir $WORK/r3/server" "$WORK/r3.log" || fail "the server's line does not name token remove and token add --dir: $(grep 'added beside' "$WORK/r3.log")"
say "    ...and it names both ways out: token remove, or token add with --dir"
kill $fakes 2>/dev/null; fakes=""
# With the store named, token add removes the refused lines first, and the new node is welcomed.
out=$("$BIN" token add --file "$WORK/elsewhere/tokens" --node n1 --dir "$WORK/r3/server") || fail "token add --dir: $out"
say "$out" | grep "^removed" | cut -c1-260 | sed 's/^/  token add --dir: /'
say "$out" | grep -q "^removed 3 line(s) of node n1 first" || fail "token add did not remove the lost node's three lines: $out"
fake "$U3" "$(say "$out" | tail -1)" "$WORK/fake-new"
i=0; until [ "$(opened "$WORK/r3.log")" = 1 ]; do i=$((i + 1)); [ $i -gt 100 ] && fail "the new node opened no session: $(tail -3 "$WORK/r3.log")"; sleep 0.1; done
say "  after it: $(grep 'session .* opened for' "$WORK/r3.log" | tail -1 | cut -c1-160)"
kill $fakes "$R3" 2>/dev/null
say ""
say "PASS"
rm -rf "$WORK"

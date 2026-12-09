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
# drill must report (a version that does not open, and R0501).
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
say ""
say "PASS"
rm -rf "$WORK"

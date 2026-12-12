#!/usr/bin/env bash
# store-backup.sh: the store's own backup leaves the machine (plans/lose-the-machine.md, slice
# L4, and "Build log: L4"). It runs on this machine: a server on a store of its own, and a restic
# REST server on loopback in append-only mode as the target off the machine.
#
#   scripts/store-backup.sh
#   RESTIC=/path/to/restic REST_SERVER=/path/to/rest-server scripts/store-backup.sh
#
# restic and rest-server are taken from RESTIC and REST_SERVER, else from PATH; where either is
# absent the script prints SKIP and exits 0. restic must be 0.16.4 or later.
#
# "One run of the timer's unit" is nextgen-backup.service's own lines, run by this script, since
# systemd is not here: its EnvironmentFile lines (sourced, with /etc/nextgen moved under the work
# directory), its ExecCondition and its ExecStart, with the paths of this test's install added
# at the end of the command (--dir, --tokens, --agent-dir, --bin, --owner-token): on a machine
# set up by install.sh they are backup.sh's defaults. A run's result is 0 (done), 1 (the unit
# failed) or 2 (skipped by its condition).
#
# Steps: L4.1 to L4.5 as the plan lists them, and three lines beside them, each checked: with no
# directory target the staging copy is pushed and removed; the push refuses on a held control
# plane; no output, backup.last or the target's log holds the credential or the root key.
#
# What it relies on from nextgen:
#   - `backup push` prints "pushed backup ID8 ..." and writes DIR/backup.last, one JSON object with
#     time, index, id, ok, error, good_time, good_id;
#   - `backup fetch` prints "fetched backup ID8 ... its MAC verifies under root key KEYID", and a
#     failure "nextgen backup fetch: ...; nothing was written";
#   - `backup try list --store` (slice L0b) prints one line per backup, "ID TIME host=H tags=T";
#   - `backup key check` prints "key KEYID" first.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
HT=$ROOT/scripts/home-trial
UNIT=$HT/nextgen-backup.service
say() { printf '%s\n' "$*"; }

RESTIC=${RESTIC:-$(command -v restic 2>/dev/null || true)}
REST_SERVER=${REST_SERVER:-$(command -v rest-server 2>/dev/null || true)}
if [ -z "$RESTIC" ] || [ ! -x "$RESTIC" ]; then
	say "SKIP L4.1 to L4.5: restic is not installed here (set RESTIC to a restic binary, 0.16.4 or later)"
	exit 0
fi
if [ -z "$REST_SERVER" ] || [ ! -x "$REST_SERVER" ]; then
	say "SKIP L4.1 to L4.5: rest-server is not installed here (set REST_SERVER to a rest-server binary)"
	exit 0
fi
command -v python3 >/dev/null 2>&1 || { say "FAIL: python3 is needed" >&2; exit 1; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/store-backup.XXXXXX")
WORK=$(cd "$WORK" && pwd -P)
BIN=${NEXTGEN:-$WORK/nextgen}
STEP="" RSPID="" PID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
cleanup() {
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$RSPID" ] && kill -TERM "$RSPID" 2>/dev/null && wait "$RSPID" 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go build"
fi
say "restic: $("$RESTIC" version | head -1)"
say "rest-server: $("$REST_SERVER" --version 2>&1 | head -1)"

umask 077
D=$WORK/main
mkdir -p "$WORK/etc" "$WORK/keys" "$WORK/agent" "$WORK/target" "$WORK/backups"
KEY=$WORK/keys/secrets.key
OTHER=$WORK/keys/other.key
openssl rand -hex 32 >"$OTHER"

# The target: rest-server on loopback, append-only, each credential in its own repositories.
PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
CPASS=$(openssl rand -hex 24)
printf 'cluster:%s\n' "$CPASS" >"$WORK/etc/backup.cred"
if command -v htpasswd >/dev/null 2>&1; then
	htpasswd -B -b -n cluster "$CPASS" 2>/dev/null | head -1 >"$WORK/htpasswd"
else
	printf 'cluster:{SHA}%s\n' "$(printf '%s' "$CPASS" | python3 -I -c 'import sys,hashlib,base64; print(base64.b64encode(hashlib.sha1(sys.stdin.buffer.read()).digest()).decode())')" >"$WORK/htpasswd"
fi
rest_start() {
	"$REST_SERVER" --path "$WORK/target" --listen "127.0.0.1:$PORT" --append-only --private-repos --htpasswd-file "$WORK/htpasswd" >>"$WORK/rest.log" 2>&1 &
	RSPID=$!
	for _ in $(seq 1 50); do
		[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null)" != 000 ] && break
		sleep 0.1
	done
	kill -0 "$RSPID" 2>/dev/null || fail "rest-server did not start: $(tail -3 "$WORK/rest.log")"
}
rest_start
REPO=http://127.0.0.1:$PORT/cluster/store

# The store: a server taking writes, with a marker in a volume's name and in a secret's value.
MARK=l4mark$(openssl rand -hex 6)
"$BIN" token add --file "$WORK/etc/tokens" --person owner --role admin | tail -1 >"$WORK/etc/owner.token"
"$BIN" server --dir "$D" --tokens "$WORK/etc/tokens" --secret-key "$KEY" >"$WORK/server.out" 2>"$WORK/server.err" &
PID=$!
until [ -s "$D/nextgen.addr" ]; do kill -0 "$PID" 2>/dev/null || fail "server: $(tail -3 "$WORK/server.err")"; sleep 0.1; done
nx() { NEXTGEN_TOKEN=$(cat "$WORK/etc/owner.token") "$BIN" "$@" --dir "$D"; }
printf '{"changes":[{"op":"put","kind":"tenant","name":"bk"}]}' >"$WORK/t.json"
nx apply -f "$WORK/t.json" --tenant root >/dev/null || fail "tenant"
printf '{"changes":[{"op":"put","kind":"volume","name":"%s","fields":{"class":"pinned","size":"64Mi"}}]}' "$MARK" >"$WORK/v.json"
nx apply -f "$WORK/v.json" --tenant root/bk >/dev/null || fail "volume"
printf '%s-secret' "$MARK" | nx secret set "s$MARK" value=- --tenant root/bk >/dev/null || fail "secret"
printf 'not a real key\n' >"$WORK/agent/key"
KEYID=$("$BIN" backup key check --secret-key "$KEY" | sed -n 's/^key //p')
OTHERID=$("$BIN" backup key check --secret-key "$OTHER" | sed -n 's/^key //p')
[ -n "$KEYID" ] && [ -n "$OTHERID" ] && [ "$KEYID" != "$OTHERID" ] || fail "key identifiers: '$KEYID' '$OTHERID'"

printf 'NEXTGEN_LISTEN=127.0.0.1:0\nNEXTGEN_SECRET_KEY=%s\n' "$KEY" >"$WORK/etc/server.env"
benv() { # benv DIR REPO: write backup.env
	{
		printf 'NEXTGEN_BACKUP_TARGET=%s\n' "$1"
		if [ -n "$2" ]; then
			printf 'NEXTGEN_BACKUP_REPO=%s\nNEXTGEN_BACKUP_CREDENTIAL=%s\nNEXTGEN_RESTIC=%s\n' "$2" "$WORK/etc/backup.cred" "$RESTIC"
		fi
	} >"$WORK/etc/backup.env"
}

# unit_run OUT: one run of the unit's lines, its output in OUT. Sets CODE: 0 done, 1 failed,
# 2 skipped by its condition.
RUNS=0
unit_run() {
	# A backup's directory is named by the second it was made in; two runs in one second clash.
	sleep 1
	RUNS=$((RUNS + 1))
	OUT=$WORK/unit$RUNS.out
	(
		unset NEXTGEN_TOKEN NEXTGEN_BACKUP_TARGET NEXTGEN_BACKUP_REPO NEXTGEN_BACKUP_CREDENTIAL NEXTGEN_BACKUP_CA NEXTGEN_RESTIC NEXTGEN_SECRET_KEY
		set -a
		while IFS= read -r f; do
			opt=""
			case $f in -*) opt=1 f=${f#-} ;; esac
			f=$WORK/etc/${f#/etc/nextgen/}
			if [ -r "$f" ]; then . "$f"; elif [ -z "$opt" ]; then echo "unit: no $f"; exit 1; fi
		done < <(sed -n 's/^EnvironmentFile=//p' "$UNIT")
		set +a
		cond=$(sed -n 's/^ExecCondition=//p' "$UNIT" | sed 's/\$\$/$/g')
		eval "$cond" || exit 2
		start=$(sed -n 's/^ExecStart=//p' "$UNIT" | sed -e "s#^/usr/local/lib/nextgen/backup.sh#bash \"\$HT/backup.sh\"#" -e 's/\${\([A-Za-z_]*\)}/"${\1}"/g')
		eval "$start"' --dir "$D" --tokens "$WORK/etc/tokens" --agent-dir "$WORK/agent" --bin "$BIN" --owner-token "$WORK/etc/owner.token"'
	) >"$OUT" 2>&1
	CODE=$?
	[ "$CODE" -le 2 ] || CODE=1
	sed 's/^/  | /' "$OUT"
}
last() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2]); print("" if v is None else (str(v).lower() if isinstance(v,bool) else v))' "$D/backup.last" "$1"; }
listed() { "$BIN" backup try list --store --repo "$REPO" --credential "$WORK/etc/backup.cred" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/listcache" --timeout 3m; }
nlocal() { find "$WORK/backups" -maxdepth 1 -name 'nextgen-*' | wc -l | tr -d ' '; }

step "L4.1 one run of the timer's unit: the target lists the store's backup, and backup.last names it"
benv "$WORK/backups" "$REPO"
unit_run
[ "$CODE" = 0 ] || fail "the unit ended $CODE"
[ -f "$D/backup.last" ] || fail "no backup.last in the store's directory"
[ "$(last ok)" = true ] || fail "backup.last is not ok: $(cat "$D/backup.last")"
ID1=$(last id)
[ ${#ID1} = 64 ] || fail "backup.last names no backup: $(cat "$D/backup.last")"
L=$(listed) || fail "list: $L"
say "$L" | sed 's/^/  list: /'
say "$L" | grep -q "^$ID1 .*tags=.*nextgen-store" || fail "the target does not list backup $ID1 as the store's"
[ "$(nlocal)" = 1 ] || fail "the directory target holds $(nlocal) backups, not 1"
B1=$(find "$WORK/backups" -maxdepth 1 -name 'nextgen-*')
grep -rqa "$MARK" "$B1" || fail "the positive control: the marker is not in the local backup"
grep -rqa "$MARK" "$WORK/target" && fail "the target's files hold the marker: the store's contents are not encrypted there"
say "PASS L4.1 one run of the timer's unit: the target lists the store's backup, and backup.last names it ($(cut -c1-8 <<<"$ID1"); the marker, plain in the local backup, is in no file at the target)"

step "L4.2 fetch on another directory with the key: the files match the MANIFEST and its MAC verifies"
OUT=$("$BIN" backup fetch --target "$REPO" --credential "$WORK/etc/backup.cred" --secret-key "$KEY" --restic "$RESTIC" --to "$WORK/elsewhere/fetched" 2>&1) && fail "fetch into a missing parent was taken: $OUT"
mkdir -p "$WORK/elsewhere"
OUT=$("$BIN" backup fetch --target "$REPO" --credential "$WORK/etc/backup.cred" --secret-key "$KEY" --restic "$RESTIC" --to "$WORK/elsewhere/fetched" 2>&1) || fail "fetch: $OUT"
say "  $OUT"
case $OUT in *"fetched backup $(cut -c1-8 <<<"$ID1")"*"MAC verifies under root key $KEYID"*) ;; *) fail "fetch did not name backup $ID1 and the MAC" ;; esac
F=$WORK/elsewhere/fetched
(cd "$F" && grep -E '^[0-9a-f]{64}  \./' MANIFEST | sha256sum --check --strict - >/dev/null) || fail "a fetched file does not match the MANIFEST"
n=$(grep -cE '^[0-9a-f]{64}  \./' "$F/MANIFEST")
[ "$(cd "$F" && find . -type f ! -name MANIFEST | wc -l | tr -d ' ')" = "$n" ] || fail "the fetched directory holds files the MANIFEST does not name"
diff -r "$B1" "$F" >/dev/null || fail "the fetched backup differs from the local one"
# The MAC once more, by restore, which checks it before it reads anything else.
R=$("$BIN" restore --from "$F" --dir "$WORK/restored" --tokens "$WORK/restored.tokens" --secret-key "$KEY" 2>&1) || fail "restore of the fetched backup: $(tail -3 <<<"$R")"
say "PASS L4.2 fetch on another directory with the key: the files match the MANIFEST and its MAC verifies ($n files, the same bytes as the local backup; nextgen restore takes it)"

step "L4.3 fetch with another key: nothing is written, and the line names the key's identifier and says it is not the one"
OUT=$("$BIN" backup fetch --target "$REPO" --credential "$WORK/etc/backup.cred" --secret-key "$OTHER" --restic "$RESTIC" --to "$WORK/elsewhere/wrong" 2>&1) && fail "fetch with another key ended well: $OUT"
say "  $OUT"
[ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "more than one line"
case $OUT in *"$OTHERID"*"not the key"*) ;; *) fail "the line does not name key $OTHERID and say it is not the one" ;; esac
[ "$(ls -A "$WORK/elsewhere")" = fetched ] || fail "something was written beside --to: $(ls -A "$WORK/elsewhere")"
say "PASS L4.3 fetch with another key: nothing is written, and the line names the key's identifier and says it is not the one"

step "with no directory target, the staging copy is pushed and removed"
benv "" "$REPO"
unit_run
[ "$CODE" = 0 ] || fail "the unit ended $CODE"
ID2=$(last id)
[ "$(last ok)" = true ] && [ "$ID2" != "$ID1" ] || fail "backup.last does not name a new good backup: $(cat "$D/backup.last")"
listed | grep -q "^$ID2 " || fail "the target does not list $ID2"
[ "$(nlocal)" = 1 ] || fail "a directory backup was made"
ls -d "$WORK"/.nextgen-backup.* >/dev/null 2>&1 && fail "the staging copy was left: $(ls -d "$WORK"/.nextgen-backup.*)"
say "shown: the target lists $(cut -c1-8 <<<"$ID2"), and no staging copy is left"

step "the push refuses on a held control plane"
cp "$D/backup.last" "$WORK/last.before"
# The marker the restore of L4.2 wrote, which says held, put beside this store.
grep -q '"held": *true' "$WORK/restored/restored" || fail "the restore of L4.2 left no held marker"
cp "$WORK/restored/restored" "$D/restored"
OUT=$("$BIN" backup push --from "$F" --dir "$D" --target "$REPO" --credential "$WORK/etc/backup.cred" --secret-key "$KEY" --restic "$RESTIC" 2>&1) && fail "a push from a held control plane was taken: $OUT"
say "  $OUT"
case $OUT in *"restored and is held"*) ;; *) fail "the refusal does not say the store is held" ;; esac
cmp -s "$D/backup.last" "$WORK/last.before" || fail "backup.last changed"
rm -f "$D/restored"
[ "$(listed | grep -c tags=)" = 2 ] || fail "the target does not hold exactly 2 backups"
say "shown: refused, backup.last unchanged, the target still holds 2 backups"

step "L4.4 the target unreachable: the unit fails, backup.last says not ok with one line, and the local backup is still made"
kill -TERM "$RSPID" 2>/dev/null
wait "$RSPID" 2>/dev/null
RSPID=""
benv "$WORK/backups" "$REPO"
unit_run
[ "$CODE" = 1 ] || fail "the unit ended $CODE, not failed"
[ "$(last ok)" = false ] || fail "backup.last is not 'not ok': $(cat "$D/backup.last")"
E=$(last error)
[ -n "$E" ] && [ "$(printf '%s\n' "$E" | wc -l | tr -d ' ')" = 1 ] || fail "backup.last's error is not one line: $E"
case $E in *"could not be reached"*) ;; *) fail "the line does not say the target could not be reached: $E" ;; esac
[ "$(last good_id)" = "$ID2" ] || fail "backup.last lost the newest good backup: $(cat "$D/backup.last")"
[ "$(nlocal)" = 2 ] || fail "the local backup was not made: $(nlocal) in the directory"
say "  backup.last: $(cat "$D/backup.last")"
say "PASS L4.4 the target unreachable: the unit fails, backup.last says not ok with one line, and the local backup is still made"

step "L4.5 with no target declared the run makes its local backup as today and says the backup has not left the machine"
cp "$D/backup.last" "$WORK/last.before"
benv "$WORK/backups" ""
unit_run
[ "$CODE" = 0 ] || fail "the unit ended $CODE"
[ "$(nlocal)" = 3 ] || fail "the local backup was not made"
grep -q "has not left the machine" "$OUT" || fail "the run does not say the backup has not left the machine"
cmp -s "$D/backup.last" "$WORK/last.before" || fail "backup.last changed with no target"
benv "" ""
unit_run
[ "$CODE" = 2 ] || fail "with no target at all the unit ended $CODE, not skipped"
grep -q "no backup made: no backup target is set" "$OUT" || fail "the skipped run does not say why"
[ "$(nlocal)" = 3 ] || fail "a backup was made with no target"
say "PASS L4.5 with no target declared the run makes its local backup as today and says the backup has not left the machine (and with no target at all the run is skipped, in one line)"

step "no line holds the credential or the root key"
for s in "$CPASS" "$(cat "$KEY")"; do
	grep -rqaF -- "$s" "$WORK"/unit*.out "$D/backup.last" "$WORK/rest.log" "$WORK/target" && fail "a secret is in an output, backup.last, the target's log or the target"
done
say "shown: the unit's output, backup.last, the target's log and files hold neither"

PASSED=1
say ""
say "PASS all steps"

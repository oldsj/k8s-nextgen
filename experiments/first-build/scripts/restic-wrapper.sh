#!/usr/bin/env bash
# restic-wrapper.sh: the restic wrapper and the repository key (plans/lose-the-machine.md,
# slice L0b, and "Build log: L0b"). It runs on this machine, against a REST server it starts on
# loopback in append-only mode, and drives the binary from outside:
#
#   scripts/restic-wrapper.sh
#   RESTIC=/path/to/restic REST_SERVER=/path/to/rest-server scripts/restic-wrapper.sh
#
# restic and rest-server are taken from RESTIC and REST_SERVER, else from PATH. Where either is
# absent the script prints SKIP and exits 0: the gate does not need them. restic must be
# 0.16.4 or later (the version Ubuntu 24.04 ships); rest-server 0.15.0 was used. A credential
# for the server is hashed with htpasswd -B where htpasswd is installed, else as {SHA} (the
# two forms rest-server 0.15.0 takes); it is a test credential on loopback.
#
# Steps: L0b.1 to L0b.6 as the plan lists them, and L0b.7, not in the plan's list: a prune
# with the cluster's own credential is refused by the append-only server and every backup stays.
# L0b.7 waits about a minute, for restic gives up on a refused delete only after its retries;
# RESTIC_WRAPPER_PRUNE=0 leaves it out.
#
# While the steps run, a loop samples the process list with each process's environment
# (ps -E on macOS, ps e on Linux) every 50 ms. L0b.4 fails if a sample holds the credential, the
# root key or a repository key, or if no sample caught restic running.
#
# Owners: run as a user, restic restores files owned by that user, so L0b.2 compares the same
# owner on both sides; owners that differ are restored only as root, on a node (L3, L5).
#
# What it relies on from nextgen:
#   - `backup try init` prints "made the repository" or "the repository is there and opens";
#   - `backup try push` prints "pushed ID: N bytes added, ...";
#   - `backup try list` prints one line per backup, "ID TIME host=H tags=T", then "N backups";
#   - `backup try restore` prints "restored ID";
#   - each failure is one line on standard error, "nextgen backup try OP: restic OP: WORDS", with
#     "a wrong key", "holds no repository", "refused the credential", "could not be reached",
#     "refused the request (HTTP 403)";
#   - `backup key check` prints "key ID" first, "repository key ID for volume ..." with --tenant
#     and --volume, and with --dir "this file is that key" (exit 0) or "not the store's key"
#     (exit 1);
#   - `server` makes its root key at --secret-key on its first start, and secrets.sealed in --dir.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }

RESTIC=${RESTIC:-$(command -v restic 2>/dev/null || true)}
REST_SERVER=${REST_SERVER:-$(command -v rest-server 2>/dev/null || true)}
if [ -z "$RESTIC" ] || [ ! -x "$RESTIC" ]; then
	say "SKIP L0b.1 to L0b.7: restic is not installed here (set RESTIC to a restic binary, 0.16.4 or later)"
	exit 0
fi
if [ -z "$REST_SERVER" ] || [ ! -x "$REST_SERVER" ]; then
	say "SKIP L0b.1 to L0b.7: rest-server is not installed here (set REST_SERVER to a rest-server binary)"
	exit 0
fi
command -v python3 >/dev/null 2>&1 || { say "FAIL: python3 is needed" >&2; exit 1; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/restic-wrapper.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEP="" RSPID="" SAMPLER="" SPID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $SAMPLER $SPID $RSPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $SAMPLER $SPID $RSPID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go build"
fi
say "restic: $("$RESTIC" version | head -1)"
say "rest-server: $("$REST_SERVER" --version 2>&1 | head -1)"

umask 077
mkdir -p "$WORK/target" "$WORK/cache" "$WORK/tmp" "$WORK/vol/data" "$WORK/copy"
PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
CPASS=$(openssl rand -hex 24)
printf 'cluster:%s\n' "$CPASS" >"$WORK/cred"
if command -v htpasswd >/dev/null 2>&1; then
	htpasswd -B -b -n cluster "$CPASS" 2>/dev/null | head -1 >"$WORK/htpasswd"
else
	printf 'cluster:{SHA}%s\n' "$(printf '%s' "$CPASS" | python3 -I -c 'import sys,hashlib,base64; print(base64.b64encode(hashlib.sha1(sys.stdin.buffer.read()).digest()).decode())')" >"$WORK/htpasswd"
fi
"$REST_SERVER" --path "$WORK/target" --listen "127.0.0.1:$PORT" --append-only --private-repos --htpasswd-file "$WORK/htpasswd" >"$WORK/rest.log" 2>&1 &
RSPID=$!
for _ in $(seq 1 50); do
	[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null)" != 000 ] && break
	sleep 0.1
done
kill -0 "$RSPID" 2>/dev/null || fail "rest-server did not start: $(tail -3 "$WORK/rest.log")"

KEY=$WORK/root.key KEY2=$WORK/other.key
openssl rand -hex 32 >"$KEY"
openssl rand -hex 32 >"$KEY2"
chmod 600 "$KEY" "$KEY2" "$WORK/cred"
# hkdf ROOTFILE PATH NAME: a repository's key in hex, by a second implementation of the
# derivation (RFC 5869 with python's hmac), standing in for another machine.
hkdf() {
	python3 -I - "$1" "$2" "$3" <<'EOF'
import hmac, hashlib, struct, sys
def hkdf(ikm, info):
    prk = hmac.new(b"\0" * 32, ikm, hashlib.sha256).digest()
    return hmac.new(prk, info + b"\1", hashlib.sha256).digest()
root = bytes.fromhex(open(sys.argv[1]).read().strip())
p, v = sys.argv[2].encode(), sys.argv[3].encode()
base = hkdf(root, b"nextgen backup repositories v1")
k = hkdf(base, b"volume\0" + struct.pack(">H", len(p)) + p + struct.pack(">H", len(v)) + v)
print(k.hex(), hashlib.sha256(b"nextgen backup repository key id\0" + k).hexdigest()[:16])
EOF
}
RKEY=$(hkdf "$KEY" root/home pg-data | cut -d' ' -f1)
RKEY2=$(hkdf "$KEY2" root/home pg-data | cut -d' ' -f1)
SECRETS=("$CPASS" "$(cat "$KEY")" "$(cat "$KEY2")" "$RKEY" "$RKEY2")

REPO=http://127.0.0.1:$PORT/cluster/root-home-pg-data
COMMON=(--restic "$RESTIC" --credential "$WORK/cred" --cache "$WORK/cache" --timeout 3m)
nx() { # nx WANT ARGS...: run nextgen with restic's temporary files in WORK/tmp
	local want=$1
	shift
	OUT=$(TMPDIR=$WORK/tmp "$BIN" "$@" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $1 $2 $3 exited $CODE, want $want: $OUT"
}
try() { # try WANT OP KEYFILE VOLUME [ARGS...]: one backup try against REPO
	local want=$1 op=$2 key=$3 vol=$4
	shift 4
	nx "$want" backup try "$op" --repo "${TRYREPO:-$REPO}" --secret-key "$key" --tenant root/home --volume "$vol" "${COMMON[@]}" "$@"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
sha256f() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi
}
ownmode() {
	if [ "$(uname)" = Darwin ]; then stat -f '%Su %Lp' "$1"; else stat -c '%U %a' "$1"; fi
}
manifest() { # manifest DIR: each entry below DIR with its SHA-256 (files), owner and mode
	(cd "$1" && find . -mindepth 1 | LC_ALL=C sort | while IFS= read -r p; do
		if [ -d "$p" ]; then say "$p dir $(ownmode "$p")"; else say "$p $(sha256f "$p") $(ownmode "$p")"; fi
	done)
}
nofile() { # nofile WHAT DIR...: no file under DIR holds a secret
	local s hit
	for s in "${SECRETS[@]}"; do
		hit=$(grep -r -l -F -- "$s" "${@:2}" 2>/dev/null | head -1)
		[ -z "$hit" ] || fail "$1: a secret is in $hit"
	done
}
sample() {
	if [ "$(uname)" = Darwin ]; then
		while :; do ps -axwwE -o command; sleep 0.05; done
	else
		while :; do ps axwwe -o command; sleep 0.05; done
	fi
}

D=$WORK/vol/data
MARKER=marker-$(openssl rand -hex 16)
head -c 16777216 /dev/urandom >"$D/big.bin"
mkdir -p "$D/etc" "$D/empty"
printf 'listen 5432\n' >"$D/etc/settings.conf"
printf '#!/bin/sh\necho hi\n' >"$D/etc/start.sh"
# The marker sits between two runs of random bytes, so compression stores the block as it is:
# only encryption keeps it from the target's files.
{ head -c 65536 /dev/urandom; printf '%s' "$MARKER"; head -c 65536 /dev/urandom; } >"$D/etc/marker.bin"
: >"$D/etc/empty.txt"
chmod 640 "$D/etc/settings.conf"
chmod 755 "$D/etc/start.sh"
chmod 600 "$D/etc/marker.bin"
chmod 700 "$D/empty"
chmod 750 "$D/etc"

sample >"$WORK/ps.txt" 2>/dev/null &
SAMPLER=$!

step "L0b.1 a directory is backed up twice; the second run sends less than a tenth of the first's bytes"
try 0 init "$KEY" pg-data
need "made the repository"
try 0 init "$KEY" pg-data
need "the repository is there and opens"
try 0 push "$KEY" pg-data --dir "$D" --tag store=s1 --tag key=k1
say "$OUT"
ID1=$(say "$OUT" | sed -n 's/^pushed \([0-9a-f]*\): \([0-9]*\) bytes added.*/\1/p')
A1=$(say "$OUT" | sed -n 's/^pushed \([0-9a-f]*\): \([0-9]*\) bytes added.*/\2/p')
[ -n "$ID1" ] && [ -n "$A1" ] || fail "no identifier or size in: $OUT"
manifest "$D" >"$WORK/manifest1"
printf 'listen 5433\n' >"$D/etc/settings.conf"
printf 'one more small file\n' >"$D/etc/new.txt"
try 0 push "$KEY" pg-data --dir "$D" --tag store=s1 --tag key=k1
say "$OUT"
A2=$(say "$OUT" | sed -n 's/^pushed \([0-9a-f]*\): \([0-9]*\) bytes added.*/\2/p')
[ -n "$A2" ] || fail "no size in: $OUT"
[ $((A2 * 10)) -lt "$A1" ] || fail "the second run added $A2 bytes, the first $A1: not under a tenth"
try 0 list "$KEY" pg-data
say "$OUT"
need "2 backups"
need "$ID1"
say "PASS L0b.1 a directory is backed up twice; the second run sends less than a tenth of the first's bytes ($A2 bytes against $A1)"

step "L0b.2 a restore of the first backup has the same SHA-256 for every file, and the same owner and mode"
try 0 restore "$KEY" pg-data --id "$ID1" --to "$WORK/restored"
need "restored $ID1"
manifest "$WORK/restored" >"$WORK/manifest2"
diff "$WORK/manifest1" "$WORK/manifest2" >"$WORK/manifest.diff" || fail "the restore differs from the directory at the first backup: $(head -5 "$WORK/manifest.diff")"
N=$(wc -l <"$WORK/manifest1" | tr -d ' ')
say "PASS L0b.2 a restore of the first backup has the same SHA-256 for every file, and the same owner and mode ($N entries; each owned by the user the script runs as)"

step "L0b.3 the repository's files hold no byte string of a marker written in the directory"
grep -q -F -- "$MARKER" "$WORK/restored/etc/marker.bin" || fail "the marker is not in the restored file: the check would see nothing"
hit=$(grep -r -l -F -- "$MARKER" "$WORK/target" "$WORK/cache" "$WORK/tmp" 2>/dev/null | head -1)
[ -z "$hit" ] || fail "the marker is in $hit"
NF=$(find "$WORK/target/cluster" -type f | wc -l | tr -d ' ')
say "PASS L0b.3 the repository's files hold no byte string of a marker written in the directory ($NF files at the target, and restic's cache, searched)"

step "L0b.4 a wrong key opens nothing and the line says the key is wrong; no setting appears in the process list or in the line"
before=$(find "$WORK/target/cluster" -type f | LC_ALL=C sort | shasum | cut -c1-16)
try 1 list "$KEY2" pg-data
need "a wrong key" "list under another key"
L1=$OUT
try 1 init "$KEY2" pg-data
need "a wrong key" "init under another key"
L2=$OUT
printf 'after\n' >"$D/etc/after.txt"
try 1 push "$KEY2" pg-data --dir "$D"
need "a wrong key" "push under another key"
L3=$OUT
try 1 restore "$KEY2" pg-data --id "$ID1" --to "$WORK/restored2"
need "a wrong key" "restore under another key"
[ -z "$(ls -A "$WORK/restored2" 2>/dev/null)" ] || fail "a restore under another key wrote files"
after=$(find "$WORK/target/cluster" -type f | LC_ALL=C sort | shasum | cut -c1-16)
[ "$before" = "$after" ] || fail "the target's files changed under another key"
try 0 list "$KEY" pg-data
need "2 backups"
say "$L1"
# The other failures read differently: the diagnosis rests on telling them apart.
TRYREPO=http://127.0.0.1:$PORT/cluster/nothing-here try 1 list "$KEY" pg-data
need "holds no repository" "a repository that is not there"
L4=$OUT
say "$OUT"
printf 'cluster:not-it\n' >"$WORK/badcred"
chmod 600 "$WORK/badcred"
COMMON=(--restic "$RESTIC" --credential "$WORK/badcred" --cache "$WORK/cache" --timeout 3m)
try 1 list "$KEY" pg-data
need "refused the credential" "a wrong credential"
L5=$OUT
say "$OUT"
COMMON=(--restic "$RESTIC" --credential "$WORK/cred" --cache "$WORK/cache" --timeout 3m)
CLOSED=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
TRYREPO=http://127.0.0.1:$CLOSED/cluster/root-home-pg-data try 1 list "$KEY" pg-data
need "could not be reached" "a closed port"
L6=$OUT
say "$OUT"
for line in "$L1" "$L2" "$L3" "$L4" "$L5" "$L6"; do
	[ "$(printf '%s\n' "$line" | wc -l | tr -d ' ')" = 1 ] || fail "not one line: $line"
	for s in "${SECRETS[@]}" "$MARKER" 127.0.0.1 cluster/ big.bin marker.bin settings.conf; do
		case $line in *"$s"*) fail "the line holds a setting, an address or a file's name: $line" ;; esac
	done
done
kill "$SAMPLER" 2>/dev/null
wait "$SAMPLER" 2>/dev/null
SAMPLER=""
NR=$(grep -c 'RESTIC_PASSWORD_FILE=/dev/fd/4' "$WORK/ps.txt")
[ "$NR" -gt 0 ] || fail "no sample of the process list caught restic with its environment: the check saw nothing"
for s in "${SECRETS[@]}"; do
	grep -q -F -- "$s" "$WORK/ps.txt" && fail "a secret is in the process list"
done
[ -z "$(ls -A "$WORK/tmp")" ] || fail "restic left files in its temporary folder: $(ls -A "$WORK/tmp" | head -3)"
nofile "the target, the cache, the temporary folder and the server's log" "$WORK/target" "$WORK/cache" "$WORK/tmp" "$WORK/rest.log"
say "PASS L0b.4 a wrong key opens nothing and the line says the key is wrong; no setting appears in the process list or in the line ($NR samples caught restic with its environment; no file left in its temporary folder)"

step "L0b.5 two volumes' keys differ; the same path and name under the same root key give the same key on another machine"
nx 0 backup key check --secret-key "$KEY" --tenant root/home --volume pg-data
K_DATA=$(say "$OUT" | sed -n 's/^repository key \([0-9a-f]*\) for volume pg-data.*/\1/p')
nx 0 backup key check --secret-key "$KEY" --tenant root/home --volume pg-dump
K_DUMP=$(say "$OUT" | sed -n 's/^repository key \([0-9a-f]*\) for volume pg-dump.*/\1/p')
nx 0 backup key check --secret-key "$KEY" --tenant root/work --volume pg-data
K_WORK=$(say "$OUT" | sed -n 's/^repository key \([0-9a-f]*\) for volume pg-data.*/\1/p')
[ -n "$K_DATA" ] && [ -n "$K_DUMP" ] && [ -n "$K_WORK" ] || fail "no repository key identifier: $OUT"
[ "$K_DATA" != "$K_DUMP" ] || fail "pg-data and pg-dump have one key ($K_DATA)"
[ "$K_DATA" != "$K_WORK" ] || fail "root/home and root/work give pg-data one key ($K_DATA)"
try 1 list "$KEY" pg-dump
need "a wrong key" "pg-data's repository under pg-dump's key"
PY=$(hkdf "$KEY" root/home pg-data | cut -d' ' -f2)
[ "$PY" = "$K_DATA" ] || fail "a second implementation gives $PY, nextgen $K_DATA"
cp "$KEY" "$WORK/copy/root.key"
nx 0 backup key check --secret-key "$WORK/copy/root.key" --tenant root/home --volume pg-data
need "repository key $K_DATA for volume pg-data"
printf '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f\n' >"$WORK/vector.key"
chmod 600 "$WORK/vector.key"
nx 0 backup key check --secret-key "$WORK/vector.key" --tenant root/home --volume pg-data
need "repository key 6fb0d8fe68d78afb for volume pg-data in tenant root/home" "the fixed vector"
say "PASS L0b.5 two volumes' keys differ; the same path and name under the same root key give the same key on another machine (pg-data $K_DATA, pg-dump $K_DUMP, root/work's pg-data $K_WORK; a second implementation and the fixed vector agree)"

step "L0b.6 key check prints the same identifier for the key file and for a copy of it, and another for another key"
nx 0 backup key check --secret-key "$KEY"
I1=$(say "$OUT" | sed -n 's/^key \([0-9a-f]*\)$/\1/p' | head -1)
nx 0 backup key check --secret-key "$WORK/copy/root.key"
I2=$(say "$OUT" | sed -n 's/^key \([0-9a-f]*\)$/\1/p' | head -1)
nx 0 backup key check --secret-key "$KEY2"
I3=$(say "$OUT" | sed -n 's/^key \([0-9a-f]*\)$/\1/p' | head -1)
[ -n "$I1" ] && [ "$I1" = "$I2" ] || fail "the file and its copy print \"$I1\" and \"$I2\""
[ -n "$I3" ] && [ "$I3" != "$I1" ] || fail "another key prints \"$I3\", the key \"$I1\""
# A store's own key: a server made once, its key copied by hand.
"$BIN" token add --file "$WORK/tokens" --person owner --role admin >/dev/null || fail "token add"
"$BIN" server --dir "$WORK/store" --tokens "$WORK/tokens" --secret-key "$WORK/store.key" --listen 127.0.0.1:0 >"$WORK/server.out" 2>"$WORK/server.err" &
SPID=$!
for _ in $(seq 1 100); do
	[ -s "$WORK/store/secrets.sealed" ] && break
	sleep 0.1
done
kill -TERM "$SPID" 2>/dev/null
wait "$SPID" 2>/dev/null
SPID=""
[ -s "$WORK/store/secrets.sealed" ] || fail "the server made no sealed file: $(tail -3 "$WORK/server.err")"
cp "$WORK/store.key" "$WORK/copy/store.key"
nx 0 backup key check --secret-key "$WORK/copy/store.key" --dir "$WORK/store"
need "this file is that key" "the hand copy against the store"
nx 1 backup key check --secret-key "$KEY2" --dir "$WORK/store"
need "not the store's key" "another key against the store"
say "PASS L0b.6 key check prints the same identifier for the key file and for a copy of it, and another for another key ($I1, $I1, $I3; a hand copy of a store's key matches its sealed file, another key does not)"

if [ "${RESTIC_WRAPPER_PRUNE:-1}" = 1 ]; then
	step "L0b.7 prune under the cluster's credential is refused by the append-only target, and every backup stays"
	t0=$SECONDS
	try 1 prune "$KEY" pg-data --keep 1
	need "refused the request (HTTP 403)" "prune under an append-only credential"
	say "$OUT"
	try 0 list "$KEY" pg-data
	need "2 backups"
	try 0 unlock "$KEY" pg-data
	need "stale locks removed"
	say "PASS L0b.7 prune under the cluster's credential is refused by the append-only target, and every backup stays (refused after $((SECONDS - t0)) s; stale locks may still be removed)"
else
	say "SKIP L0b.7: RESTIC_WRAPPER_PRUNE=0"
fi

PASSED=1
say ""
say "PASS all steps"

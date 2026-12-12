#!/usr/bin/env bash
# A fresh store adopts people's secrets from the kept file, under the kept key
# (plans/recoverable.md, A2), shown on one machine with no node. It needs bash 3.2 and no jq,
# works in a fresh temporary directory, prints each step's result, and on any failure prints
# the step and exits 1.
#
#   scripts/recoverable-secrets.sh
#   NEXTGEN=/path/to/nextgen scripts/recoverable-secrets.sh   # a prebuilt binary
#
# The first store has tenant root/home with two secrets: pg, generated and generated again
# (version 2, rolled), and api-key, set and then set again with --stage (version 2, staged and
# never rolled, so version 1 is the one that runs). The server stops. A fresh store directory
# gets the kept root key and the first store's sealed file as secrets.adopt, and the fresh
# store adopts pg (the highest version) and api-key (version 1, named, as install.sh fresh
# passes the running version). Steps 1.7 and 1.8 are the plan's; R1 to R5 are the refusals:
# a store directory with the kept key and no secrets.adopt, a wrong key, a reserved name, a
# name the store has, and a sealed file with no map of tenants. R6 and R7 are C1a's: an adopt
# of two names that a write budget refuses after the first says what was written and what was
# not, and a second run with no name takes the one left; a name given twice is refused.
#
# The same steps run on a node's own store, with Postgres signing in on the adopted password,
# in scripts/recoverable.sh (1.7 to 1.9); this is the form for the laptop alone.
#
# No value is printed or written to a file by this script. Values are read into shell
# variables only to check that no reply, log or file in the work directory holds one, and
# reach the hash through a pipe.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/recoverable-secrets.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
KEY=$WORK/keys/secrets.key
D1=$WORK/first
D2=$WORK/fresh
STEP="" PID="" D=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR KEY: start a server on DIR with the root key KEY and wait until it is ready.
start() {
	local i=0
	D=$1
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$2" >>"$D.out" 2>>"$D.err" &
	PID=$!
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID"
	wait "$PID" || fail "server did not stop cleanly"
	PID=""
}
# refused DIR KEY: a server start that must exit non-zero within 10 s; its stderr is in $OUT.
refused() {
	local p i=0
	mkdir -p "$1"
	"$BIN" server --dir "$1" --tokens "$TOK" --secret-key "$2" >/dev/null 2>"$1.err" &
	p=$!
	while kill -0 "$p" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -gt 100 ] || [ -f "$1/nextgen.addr" ]; then
			kill -9 "$p" 2>/dev/null
			wait "$p" 2>/dev/null
			fail "the server started on $1"
		fi
		sleep 0.1
	done
	wait "$p"
	CODE=$?
	OUT=$(cat "$1.err")
	[ "$CODE" != 0 ] || fail "the server started on $1"
}
# nx WANT ARGS...: a client command against $D with the owner's token; output in $OUT.
OUT=""
CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
nonzero() {
	nx any "$@"
	[ "$CODE" != 0 ] || fail "nextgen $* was not refused: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
# value NAME VERSION: the value of a secret's version, on stdout, for a variable only.
value() { NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal "$1" --tenant home --version "$2" --dir "$D" 2>/dev/null; }
sha() { NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal "$1" --tenant home --version "$2" --dir "$D" 2>/dev/null | shasum -a 256 | cut -c1-64; }
# nowhere VALUE WHAT: the value is in no reply so far, no server log and no file of the work
# directory but the sealed files, where it is encrypted.
nowhere() {
	case $ALLOUT in *"$1"*) fail "$2's value was printed" ;; esac
	grep -rlF -- "$1" "$WORK" 2>/dev/null | grep -v "/nextgen$" | grep -q . && fail "$2's value is in a file: $(grep -rlF -- "$1" "$WORK" | grep -v '/nextgen$' | head -3)"
	return 0
}
ALLOUT=""
keep() { ALLOUT="$ALLOUT
$OUT"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
mkdir -p "$WORK/keys" && chmod 700 "$WORK/keys"

step "the first store: tenant home, secret pg generated twice, api-key set and staged"
start "$D1" "$KEY"
printf '{"changes":[{"op":"put","kind":"tenant","name":"home"}]}' >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret generate pg --tenant home
nx 0 secret generate pg --tenant home
need "version 2"
head -c 24 /dev/urandom | base64 | NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set api-key --tenant home --dir "$D" >/dev/null || fail "secret set api-key"
head -c 24 /dev/urandom | base64 | NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret set api-key --stage --tenant home --dir "$D" >/dev/null || fail "secret set api-key --stage"
nx 0 secret list --tenant home
say "$OUT"
PG2=$(value pg 2)
AK1=$(value api-key 1)
AK2=$(value api-key 2)
[ -n "$PG2" ] && [ -n "$AK1" ] && [ -n "$AK2" ] || fail "a reveal gave no value"
SHA_PG=$(sha pg 2)
SHA_AK=$(sha api-key 1)
say "sha256 of pg v2 ${SHA_PG%"${SHA_PG#????????????}"}..., of api-key v1 ${SHA_AK%"${SHA_AK#????????????}"}... (the values are not printed)"
grep -q '"tenants":"' "$D1/secrets.sealed" || fail "the sealed file holds no map of tenants"
grep -qF "root/home" "$D1/secrets.sealed" && fail "the tenant path is in the sealed file in clear"
say "the sealed file holds a sealed map of tenants; the path root/home is not in it in clear"
nonzero secret adopt --tenant home --plan
need "holds no secrets.adopt"
say "secret adopt on a store with no secrets.adopt: $OUT"
stop
say "the first store's server stopped"

step "R1 a fresh store directory with the kept key and no secrets.adopt is refused"
refused "$WORK/no-adopt" "$KEY"
case $OUT in *"secrets.sealed is missing, but the root key"*"as secrets.adopt (nothing was changed)"*) ;; *) fail "refusal: $OUT" ;; esac
[ -e "$WORK/no-adopt/secrets.sealed" ] && fail "a sealed file was made"
say "$OUT" | cut -c1-200
say "PASS R1 no secrets.adopt: the start is refused as before, and no sealed file was made"

step "R2 a wrong key does not open secrets.adopt"
head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$WORK/keys/wrong.key"
printf '\n' >>"$WORK/keys/wrong.key"
chmod 600 "$WORK/keys/wrong.key"
mkdir -p "$WORK/wrong"
cp "$D1/secrets.sealed" "$WORK/wrong/secrets.adopt"
refused "$WORK/wrong" "$WORK/keys/wrong.key"
case $OUT in *"secrets.adopt, an earlier store's sealed file: "*"a wrong key (nothing was changed)"*) ;; *) fail "refusal: $OUT" ;; esac
[ -e "$WORK/wrong/secrets.sealed" ] && fail "a sealed file was made under the wrong key"
say "$OUT" | cut -c1-200
say "PASS R2 a wrong key: the start is refused, and no sealed file was made"

step "1.7 the fresh store, under the kept key, with the old file as secrets.adopt"
mkdir -p "$D2"
cp "$D1/secrets.sealed" "$D2/secrets.adopt"
start "$D2" "$KEY"
grep -q "a new secrets.sealed was made under the kept root key" "$D2.out" || fail "the server did not say it made a new file: $(cat "$D2.out")"
grep -q "secrets.adopt, an earlier store's sealed file, opens under the root key" "$D2.out" || fail "the server did not say it opened secrets.adopt"
grep "^secrets: " "$D2.out"
[ -s "$D2/secrets.sealed" ] || fail "no new sealed file"
cmp -s "$D2/secrets.sealed" "$D2/secrets.adopt" && fail "the new sealed file is the old one"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret list --tenant home
need "has no secrets"
nx 0 secret adopt --tenant home --plan
keep
say "$OUT"
need "root/home/pg: versions held 1, 2; takes 2; fields value"
need "root/home/api-key: versions held 1, 2; takes 2; fields value"
need "secret root/home/pg: would be adopted as version 1, imported, from the earlier store's version 2"
nx 0 secret list --tenant home
need "has no secrets" "the plan wrote: secret list"
nowhere "$PG2" pg
nowhere "$AK1" api-key
nowhere "$AK2" api-key
say "PASS 1.7 the fresh store started under the kept key and offers the earlier store's secrets by tenant path and name; no value was printed"

step "1.8 adopt pg (the highest version) and api-key (the running version, named)"
nx 0 secret adopt pg --tenant home
keep
say "$OUT"
need "secret root/home/pg: adopted as version 1, imported, from the earlier store's version 2"
nx 0 secret adopt api-key --version 1 --tenant home
keep
need "secret root/home/api-key: adopted as version 1, imported, from the earlier store's version 1"
nx 0 secret show pg --tenant home
keep
say "$OUT"
say "$OUT" | grep -Eq '^  v1  [^ ]+  owner  imported  fields: value' || fail "pg v1 is not imported by owner: $OUT"
nx 0 secret show api-key --tenant home
keep
say "$OUT" | grep -Eq '^  v1  [^ ]+  owner  imported  fields: value' || fail "api-key v1 is not imported by owner: $OUT"
[ "$(sha pg 1)" = "$SHA_PG" ] || fail "pg's sha256 differs from the first store's version 2"
[ "$(sha api-key 1)" = "$SHA_AK" ] || fail "api-key's sha256 differs from the first store's version 1"
say "sha256 of pg v1 in the fresh store is the first store's v2's; of api-key v1, the first store's v1's"
stop
start "$D2" "$KEY"
grep -c "a new secrets.sealed was made" "$D2.out" | grep -qx 1 || fail "the second start made the file again"
[ "$(sha pg 1)" = "$SHA_PG" ] || fail "after a restart, pg's sha256 differs"
say "after a restart the fresh store opens its own file, and pg's sha256 is the same"
nowhere "$PG2" pg
nowhere "$AK1" api-key
nowhere "$AK2" api-key
say "PASS 1.8 secret pg adopted in home: imported, by the owner; its value's sha256 is the same as before the fresh store"

step "R3 a reserved name is refused"
nonzero secret adopt acme-account --tenant root
need "reserved for controller:certificates"
say "$OUT"
nonzero secret adopt tls-www --tenant root --plan
need "reserved for controller:certificates"
nx 0 secret list --tenant root
has "acme-account" && fail "the refusal wrote: $OUT"
say "PASS R3 a reserved name in the root tenant is refused, also by the plan, and nothing was written"

step "R4 a name the store has is refused"
nonzero secret adopt pg --tenant home
need "this store has a secret pg already"
say "$OUT"
nx 0 secret show pg --tenant home
need "latest: v1"
say "PASS R4 a name the store has is refused, and pg is still at version 1"

step "R5 a sealed file with no map of tenants, as a build before A2 wrote it, is refused"
stop
mkdir -p "$WORK/nomap"
python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("tenants"); json.dump(d, open(sys.argv[2], "w"))' "$D1/secrets.sealed" "$WORK/nomap/secrets.adopt" || fail "writing a file with no map"
start "$WORK/nomap" "$KEY"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nonzero secret adopt --tenant home --plan
need "holds no map of tenants"
say "$OUT" | cut -c1-200
nx 0 secret list --tenant home
need "has no secrets"
stop
say "PASS R5 a file with no map of tenants is refused by adopt, which says what to do"

step "R6 an adopt that a write budget stops part way says what was written, and a second run takes the rest"
mkdir -p "$WORK/budget"
cp "$D1/secrets.sealed" "$WORK/budget/secrets.adopt"
start "$WORK/budget" "$KEY"
# home with a write budget of 60 bytes a minute (600 at most): the first adopt's changeset is
# admitted while the level is above zero and leaves it below, so the second is refused.
printf '{"changes":[{"op":"put","kind":"tenant","name":"home","fields":{"write_budget":60}}]}' >"$WORK/tenant-budget.json"
nx 0 apply -f "$WORK/tenant-budget.json" --tenant root
nx 2 secret adopt --tenant home
keep
say "$OUT"
need "error[Q0102] tenant root/home has spent its write budget" "the partial adopt"
need "nothing of this changeset was written" "the partial adopt"
has "; nothing was written" && fail "the partial adopt says nothing was written: $OUT"
need "written: api-key; not written: pg. Run secret adopt --tenant root/home again with no name to take the names left"
nx 0 secret show api-key --tenant home
need "latest: v1"
nx 1 secret show pg --tenant home
say "the reply names api-key written and pg not; the store has api-key and no pg"
nx 0 apply -f "$WORK/tenant.json" --tenant root
nx 0 secret adopt --tenant home
keep
say "$OUT"
need "root/home/api-key: versions held 1, 2; takes 2; not adopted: this store has a secret api-key already (latest version 1, writer owner), adopted"
need "secret root/home/pg: adopted as version 1, imported, from the earlier store's version 2"
has "secret root/home/api-key: adopted" && fail "the second run adopted api-key again: $OUT"
[ "$(sha pg 1)" = "$SHA_PG" ] || fail "pg's sha256 differs from the first store's version 2"
nowhere "$PG2" pg
nowhere "$AK1" api-key
nowhere "$AK2" api-key
say "PASS R6 a partial adopt names what it wrote and what it did not; with the budget lifted, a second run with no name took pg alone"

step "R7 a name given twice is refused"
nonzero secret adopt pg pg --tenant home --plan
need "secret pg is named twice"
say "$OUT"
stop
say "PASS R7 a name given twice in one request is refused"

rm -rf "$WORK"
say ""
say "PASS"

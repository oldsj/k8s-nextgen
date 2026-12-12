#!/usr/bin/env bash
# backup-offline.sh: what a person runs with no cluster (plans/lose-the-machine.md, slice L7,
# and "Build log: L7"). It runs on this machine, against restic's REST server on loopback:
#
#   scripts/backup-offline.sh
#   RESTIC=/path/to/restic REST_SERVER=/path/to/rest-server scripts/backup-offline.sh
#
# restic and rest-server are taken from RESTIC and REST_SERVER, else from PATH. Where either is
# absent the script prints SKIP and exits 0. restic 0.16.4 and 0.19.1 were used.
#
# The target is two rest-server processes over one directory, each with --private-repos:
#   - A, in append-only mode, with the cluster's credential: it writes and reads, and may not
#     delete. rest-server's append-only mode is for the whole server, so
#   - B, not append-only, with a second credential, is how a person deletes: in a real home,
#     a second process on the target's machine, reached only by the owner.
# Backups are written with `nextgen backup try push` (slice L0b's test bed), standing in for
# the node's run (L3) and the store's push (L4), neither built yet. How a repository is named
# by tenant path and volume is theirs to fix: here each address is given by the person.
#
# Steps:
#   L7.1 list, run with a clean environment in a folder that holds only the root key's copy,
#        the declarations, and the target's addresses and credential, names every backup of
#        every volume and of the store, with times and sizes; a volume never backed up is
#        listed as having none.
#   L7.2 status --max-age exits 0 on each round while backups arrive for longer than the age,
#        then, with one volume's backups stopped and the others' going on, exits 1 and names
#        that volume, and only it.
#   L7.3 prune under the cluster's credential (A) is refused and every backup stays; under the
#        second (B), with backup_keep read from a cluster for two volumes and --keep for the
#        rest, each repository keeps that many, the newest of each stays, and the newest of a
#        volume restores to the files it was taken from.
#
# What it relies on from nextgen:
#   - `backup try init` and `push` (L0b): "pushed ID: N bytes added, ...";
#   - `backup list` prints, for each repository, "volume PATH/NAME: N backups, ..." or "the
#     store's own: N backups, ...", then a line "  ID8 TIME N bytes ..." for each backup, and
#     "volume PATH/NAME: no backups: ..." for one the target does not hold;
#   - `backup status` prints "ok REPO: ..." or "STALE REPO: ..." for each, and exits 1 when any
#     is stale, with "stale REPO" in its last line;
#   - `backup prune` prints "REPO: kept the newest K of N backups", and under an append-only
#     credential "refused the request (HTTP 403)" and "nothing more was tried";
#   - `backup fetch --id newest` prints "restored backup ID8".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }

RESTIC=${RESTIC:-$(command -v restic 2>/dev/null || true)}
REST_SERVER=${REST_SERVER:-$(command -v rest-server 2>/dev/null || true)}
if [ -z "$RESTIC" ] || [ ! -x "$RESTIC" ]; then
	say "SKIP L7.1 to L7.3: restic is not installed here (set RESTIC to a restic binary, 0.16.4 or later)"
	exit 0
fi
if [ -z "$REST_SERVER" ] || [ ! -x "$REST_SERVER" ]; then
	say "SKIP L7.1 to L7.3: rest-server is not installed here (set REST_SERVER to a rest-server binary)"
	exit 0
fi
command -v python3 >/dev/null 2>&1 || { say "FAIL: python3 is needed" >&2; exit 1; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/backup-offline.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEP="" APID="" BPID="" SPID="" PASSED=0 OUT="" CODE=0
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
	for p in $SPID $APID $BPID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $SPID $APID $BPID; do kill -9 "$p" 2>/dev/null; done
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
mkdir -p "$WORK/target" "$WORK/cache" "$WORK/tmp" "$WORK/src"
freeport() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
htline() { # htline USER PASSWORD: one htpasswd line rest-server 0.15.0 takes
	if command -v htpasswd >/dev/null 2>&1; then
		htpasswd -B -b -n "$1" "$2" 2>/dev/null | head -1
	else
		printf '%s:{SHA}%s\n' "$1" "$(printf '%s' "$2" | python3 -I -c 'import sys,hashlib,base64; print(base64.b64encode(hashlib.sha1(sys.stdin.buffer.read()).digest()).decode())')"
	fi
}
serve() { # serve PORT HTPASSWD [--append-only]: a rest-server over WORK/target; prints its pid
	"$REST_SERVER" --path "$WORK/target" --listen "127.0.0.1:$1" --private-repos --htpasswd-file "$2" ${3:+"$3"} >>"$WORK/rest.log" 2>&1 &
	local pid=$! i
	for i in $(seq 1 50); do
		[ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$1/" 2>/dev/null)" != 000 ] && break
		sleep 0.1
	done
	kill -0 "$pid" 2>/dev/null || fail "rest-server did not start: $(tail -3 "$WORK/rest.log")"
	echo "$pid"
}
PA=$(freeport)
PB=$(freeport)
CPASS=$(openssl rand -hex 24)
OPASS=$(openssl rand -hex 24)
printf 'cluster:%s\n' "$CPASS" >"$WORK/cred.cluster"
printf 'cluster:%s\n' "$OPASS" >"$WORK/cred.delete"
htline cluster "$CPASS" >"$WORK/htpasswd.a"
htline cluster "$OPASS" >"$WORK/htpasswd.b"
APID=$(serve "$PA" "$WORK/htpasswd.a" --append-only)
BPID=$(serve "$PB" "$WORK/htpasswd.b")
KEY=$WORK/root.key
openssl rand -hex 32 >"$KEY"
chmod 600 "$KEY" "$WORK/cred.cluster" "$WORK/cred.delete"

# The repositories, by name, and their addresses at A and at B. The store's own is "store".
REPOS="root/home/pg-data root/home/pg-dumps root/work/files store"
slug() { case $1 in store) echo store ;; *) echo "$1" | tr / - ;; esac; }
addr() { echo "http://127.0.0.1:$1/cluster/$(slug "$2")"; }
reposfile() { # reposfile PORT [EXTRA...]: the person's list of addresses
	local r
	for r in $REPOS "${@:2}"; do say "$r=$(addr "$1" "$r")"; done
}

# nx WANT ARGS...: nextgen ARGS, with restic's temporary files in WORK/tmp.
nx() {
	local want=$1
	shift
	OUT=$(TMPDIR=$WORK/tmp "$BIN" "$@" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $1 $2 exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
sha256f() {
	if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi
}
manifest() { # manifest DIR: each file below DIR with its SHA-256
	(cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r p; do say "$p $(sha256f "$p")"; done)
}
bytesof() { # bytesof DIR: the sum of the sizes of the files below DIR
	find "$1" -type f -print0 | xargs -0 stat $([ "$(uname)" = Darwin ] && echo -f %z || echo -c %s) | awk '{s += $1} END {print s + 0}'
}

# push REPO: change REPO's source folder a little and back it up through A, as the node would.
# Its identifier is in WORK/ids/SLUG (one a line) and the folder's manifest at that backup in
# WORK/at/SLUG.ID.
mkdir -p "$WORK/ids" "$WORK/at"
NPUSH=0
push() {
	local r=$1 s src args
	s=$(slug "$r")
	src=$WORK/src/$s
	if [ ! -d "$src" ]; then
		mkdir -p "$src/sub"
		head -c $((262144 + RANDOM * 8)) /dev/urandom >"$src/base.bin"
		if [ "$r" = store ]; then args=(--store); else args=(--tenant "${r%/*}" --volume "${r##*/}"); fi
		nx 0 backup try init --repo "$(addr "$PA" "$r")" --credential "$WORK/cred.cluster" --secret-key "$KEY" "${args[@]}" --restic "$RESTIC" --cache "$WORK/cache"
	fi
	NPUSH=$((NPUSH + 1))
	printf 'change %s %s\n' "$NPUSH" "$(openssl rand -hex 8)" >"$src/sub/change-$NPUSH.txt"
	if [ "$r" = store ]; then args=(--store); else args=(--tenant "${r%/*}" --volume "${r##*/}"); fi
	nx 0 backup try push --repo "$(addr "$PA" "$r")" --credential "$WORK/cred.cluster" --secret-key "$KEY" "${args[@]}" --restic "$RESTIC" --cache "$WORK/cache" --dir "$src" --tag store=s1
	local id
	id=$(say "$OUT" | sed -n 's/^pushed \([0-9a-f]*\): .*/\1/p')
	[ -n "$id" ] || fail "push of $r printed no identifier: $OUT"
	say "$id" >>"$WORK/ids/$s"
	manifest "$src" >"$WORK/at/$s.$id"
	bytesof "$src" >"$WORK/at/$s.$id.bytes"
}
pushall() { local r; for r in "$@"; do push "$r"; done; }

for _ in 1 2 3; do pushall $REPOS; done
say "three backups of each of: $REPOS (through A, the cluster's credential)"

step "L7.1 list on a machine that has only the three things names every volume's backups and the store's own"
# The person's machine: a folder holding a copy of the root key, the declarations and the
# target's addresses and credential, and nothing else; HOME is that folder, no NEXTGEN_ or
# RESTIC_ setting is set, and nextgen is given no server and no token.
L=$WORK/laptop
mkdir -p "$L/declarations" "$L/cache"
cp "$KEY" "$L/recovery.key"
cp "$WORK/cred.cluster" "$L/target.credential"
reposfile "$PA" root/home/never-backed-up >"$L/target.repos"
cat >"$L/declarations/home.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "volume", "name": "pg-data", "fields": {"class": "pinned", "size": "512Mi", "backup_keep": 3}},
  {"op": "put", "kind": "volume", "name": "pg-dumps", "fields": {"class": "pinned", "size": "256Mi", "backup_keep": 2}},
  {"op": "put", "kind": "volume", "name": "never-backed-up", "fields": {"class": "pinned", "size": "64Mi"}}
]}
EOF
chmod 600 "$L"/recovery.key "$L"/target.credential
OUT=$(cd "$L" && env -i PATH=/usr/bin:/bin HOME="$L" TMPDIR="$WORK/tmp" "$BIN" backup list --repos target.repos \
	--credential target.credential --secret-key recovery.key --restic "$RESTIC" --cache "$L/cache" 2>&1)
CODE=$?
say "$OUT"
[ "$CODE" = 0 ] || fail "list exited $CODE"
for r in $REPOS; do
	s=$(slug "$r")
	if [ "$r" = store ]; then head="the store's own: 3 backups"; else head="volume $r: 3 backups"; fi
	need "$head" "list"
	# Each of its backups under its own heading, with its time and its size in bytes: the size
	# of the files in its folder when it was taken.
	block=$(say "$OUT" | awk -v h="$head" 'index($0, h) == 1 {on = 1; next} /^[^ ]/ {on = 0} on')
	while IFS= read -r id; do
		want=$(cat "$WORK/at/$s.$id.bytes")
		line=$(say "$block" | grep "^  ${id:0:8} ")
		[ -n "$line" ] || fail "list names no backup ${id:0:8} under \"$head\": $block"
		case $line in *" $want bytes"*) ;; *) fail "backup ${id:0:8} of $r: list says \"$line\", its files held $want bytes" ;; esac
		say "$line" | grep -Eq '^  [0-9a-f]{8} [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z ' || fail "no time in \"$line\""
	done <"$WORK/ids/$s"
done
need "volume root/home/never-backed-up: no backups" "list"
need "5 repositories, 12 backups" "list"
say "PASS L7.1 list on a machine that has only the three things names every volume's backups and the store's own (3 volumes and the store, 3 backups each, each with its time and the size of its files; a declared volume never backed up is listed as having none; a clean environment, no server or token given)"

step "L7.2 status --max-age exits 0 while backups arrive and 1 once they stop, with the volume named"
MAXAGE=${BACKUP_OFFLINE_MAX_AGE:-20}
reposfile "$PA" >"$WORK/repos.a"
reposfile "$PB" >"$WORK/repos.b"
status() { nx any backup status --repos "$WORK/repos.a" --credential "$WORK/cred.cluster" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/cache" --max-age "${MAXAGE}s"; }
t0=$SECONDS
rounds=0 lastpg=$SECONDS
while [ $((SECONDS - t0)) -le $((MAXAGE + 5)) ]; do
	for r in $REPOS; do
		push "$r"
		[ "$r" = root/home/pg-data ] && lastpg=$SECONDS
	done
	status
	[ "$CODE" = 0 ] || fail "status exited $CODE while every repository was being backed up: $OUT"
	rounds=$((rounds + 1))
done
say "$OUT"
say "  status exited 0 in each of $rounds rounds over $((SECONDS - t0)) s, longer than --max-age ${MAXAGE}s"
stopped=$lastpg
others="root/home/pg-dumps root/work/files store"
while :; do
	pushall $others
	status
	[ "$CODE" = 0 ] || break
	[ $((SECONDS - stopped)) -le $((MAXAGE + 45)) ] || fail "pg-data's backups stopped $((SECONDS - stopped)) s ago and status still exits 0: $OUT"
done
took=$((SECONDS - stopped))
say "$OUT"
[ "$CODE" = 1 ] || fail "status exited $CODE, want 1: $OUT"
need "STALE volume root/home/pg-data: the newest backup" "status"
for r in $others; do
	if [ "$r" = store ]; then need "ok the store's own:" "status"; else need "ok volume $r:" "status"; fi
done
[ "$(say "$OUT" | grep -c '^STALE')" = 1 ] || fail "more than one stale: $OUT"
need "stale volume root/home/pg-data" "status's last line"
# SECONDS counts whole seconds: a second's slack.
[ "$took" -ge $((MAXAGE - 1)) ] || fail "status said stale $took s after the last backup, before --max-age ${MAXAGE}s"
say "PASS L7.2 status --max-age exits 0 while backups arrive and 1 once they stop, with the volume named (--max-age ${MAXAGE}s: 0 in $rounds rounds; exit 1 naming root/home/pg-data alone $took s after its backups stopped, the others still arriving)"

step "L7.3 prune with the cluster's own credential is refused by the target; with the second credential it leaves keep backups, and the newest still restores"
counts() { # counts: each repository's number of backups, as list prints them, on one line
	nx 0 backup list --repos "$WORK/repos.a" --credential "$WORK/cred.cluster" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/cache"
	say "$OUT" | sed -nE 's/^(volume [^:]*|the store.s own): ([0-9]+) backups.*/\1 \2/p' | tr '\n' ';'
}
B4=$(counts)
say "  before: $B4"
t=$SECONDS
nx 1 backup prune --repos "$WORK/repos.a" --credential "$WORK/cred.cluster" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/cache" --keep 2
say "$OUT"
need "refused the request (HTTP 403)" "prune under the cluster's credential"
need "nothing more was tried" "prune under the cluster's credential"
lacks "kept the newest" "prune under the cluster's credential"
[ "$(counts)" = "$B4" ] || fail "after a refused prune the counts are $(counts), before $B4"
say "  refused after $((SECONDS - t)) s; every backup stays: $B4"

# A cluster that is reachable: a server whose root tenant holds home's volumes, pg-data with
# backup_keep 3 and pg-dumps with 2, as the declarations say. root/work/files is not in it, so
# --keep applies to it, as to the store's own.
TOK=$WORK/tokens
TOKEN=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$TOKEN" ] || fail "token add printed no token"
S=$WORK/store
mkdir -p "$S"
"$BIN" server --dir "$S" --tokens "$TOK" --secret-key "$WORK/store.key" >"$WORK/server.out" 2>"$WORK/server.err" &
SPID=$!
for _ in $(seq 1 300); do [ -f "$S/nextgen.addr" ] && break; sleep 0.1; done
[ -f "$S/nextgen.addr" ] || fail "server not ready: $(tail -3 "$WORK/server.err")"
printf '{"changes": [{"op": "put", "kind": "tenant", "name": "home", "fields": {"description": "made by backup-offline.sh"}}]}\n' >"$WORK/tenant.json"
OUT=$(NEXTGEN_TOKEN=$TOKEN "$BIN" apply -f "$WORK/tenant.json" --tenant root --dir "$S" 2>&1) || fail "apply tenant home: $OUT"
OUT=$(NEXTGEN_TOKEN=$TOKEN "$BIN" apply -f "$L/declarations/home.json" --tenant home --dir "$S" 2>&1) || fail "apply home's volumes: $OUT"
t=$SECONDS
OUT=$(cd "$WORK" && NEXTGEN_TOKEN=$TOKEN TMPDIR=$WORK/tmp "$BIN" backup prune --repos "$WORK/repos.b" --credential "$WORK/cred.delete" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/cache" --keep 2 --from-cluster --dir "$S" 2>&1)
CODE=$?
say "$OUT"
[ "$CODE" = 0 ] || fail "prune under the second credential exited $CODE"
kill -TERM "$SPID" 2>/dev/null
wait "$SPID" 2>/dev/null
SPID=""
need "volume root/home/pg-data: backup_keep 3, from the cluster"
need "volume root/home/pg-dumps: backup_keep 2, from the cluster"
need "volume root/work/files: not in the cluster; --keep applies"
AF=$(counts)
say "  after, in $((SECONDS - t)) s: $AF"
want="volume root/home/pg-data 3;volume root/home/pg-dumps 2;volume root/work/files 2;the store's own 2;"
[ "$AF" = "$want" ] || fail "after the prune: $AF, want $want"
for r in $REPOS; do
	s=$(slug "$r")
	newest=$(tail -1 "$WORK/ids/$s")
	if [ "$r" = store ]; then head="the store's own:"; else head="volume $r:"; fi
	say "$OUT" | grep -F "$head" | grep -q "the newest ${newest:0:8} " || fail "the newest backup of $r, ${newest:0:8}, is not the newest listed: $OUT"
done
nx 0 backup fetch --repo "root/home/pg-data=$(addr "$PA" root/home/pg-data)" --credential "$WORK/cred.cluster" --secret-key "$KEY" --restic "$RESTIC" --cache "$WORK/cache" --id newest --to "$WORK/fetched"
say "$OUT"
newest=$(tail -1 "$WORK/ids/root-home-pg-data")
need "restored backup ${newest:0:8}"
manifest "$WORK/fetched" >"$WORK/fetched.manifest"
diff "$WORK/at/root-home-pg-data.$newest" "$WORK/fetched.manifest" >/dev/null || fail "the fetched files differ from pg-data's at its newest backup"
NF=$(wc -l <"$WORK/fetched.manifest" | tr -d ' ')
say "PASS L7.3 prune with the cluster's own credential is refused by the target; with the second credential it leaves keep backups, and the newest still restores (refused, nothing removed; then pg-data kept 3 and pg-dumps 2 by their backup_keep read from the cluster, files and the store 2 by --keep; each newest stayed; pg-data's newest restored, $NF files with the SHA-256 they had)"

PASSED=1
say ""
say "PASS all steps"

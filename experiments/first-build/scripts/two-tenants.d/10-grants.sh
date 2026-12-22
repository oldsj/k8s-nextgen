#!/usr/bin/env bash
# Slice G1 of plans/two-tenants.md: the grant check in the turn. A write is authorized inside
# its admission turn on the turn's view; a token whose line holds on a tenant, while its actor
# holds admin there or above, may plan, apply, approve, delete and set and reveal secrets in
# that tenant and below it, and nowhere else; what a removed grant ends. Sourced by
# scripts/two-tenants.sh after its setup (see its header), or run alone, when it makes a fresh
# store, tenants a and b and the tokens it needs the same way, with no node:
#
#   scripts/two-tenants.d/10-grants.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/10-grants.sh   # a prebuilt binary
#
# rows: writes.own=G1.1 writes.other=G1.2 writes.tenant=G1.4 cp.tenants=G1.4 writes.secrets=G1.9
#
# G1.3 (a's reader) waits for slice T0, which adds the role reader to the seed in release 10.
# Every object it makes is named g1-*, and it declares a kind g1note in a and in b. Besides
# alice (TOKEN_a) and bob (TOKEN_b) it adds three people with a line on a, ada, amy and abe,
# and removes ada's and amy's lines in G1.6 and G1.7; no other file's token is touched.
#
# What it relies on from nextgen:
#   - a refusal of the grant check exits 2 and prints "error[A0101] ACTOR may not OP in tenant
#     T: ..."; one made in the write's turn ends "(the grants were read on the view at index I,
#     the one this write is admitted against)"; an approval whose approver holds no grant now
#     is refused "error[A0101] approval A does not count: it was given by NAME, ...";
#   - POST /v1/test/hold (NEXTGEN_TEST_HOOKS=1, a root token): ?actor=NAME holds that actor's
#     applies after their check at the request and before the write queue, ?release=1
#     releases them, and the reply is {"actor": ..., "held": N}. It is reached through
#     bash's /dev/tcp: no curl;
#   - `token remove --person P` takes every line of P from the file, and enrolment retires the
#     actor: its objects' writer reads "P (retired)";
#   - `changesets --tenant T` (the root) lists every changeset admitted in T, with its actor.

G1_ALONE=0
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	# Alone: the frame's setup, cut to what this file uses (scripts/two-tenants.sh).
	G1_ALONE=1
	set -u
	ROOT=$(cd "$(dirname "$0")/../.." && pwd)
	TMPROOT=${TMPDIR:-/tmp}
	WORK=$(mktemp -d "${TMPROOT%/}/two-tenants-g1.XXXXXX")
	BIN=${NEXTGEN:-$WORK/nextgen}
	D=$WORK/main TOK=$WORK/tokens
	STEP=setup PID="" PASSED=0 G1_OK=0 OUT="" CODE=0
	BGPIDS=$WORK/bgpids
	: >"$BGPIDS"
	say() { printf '%s\n' "$*"; }
	step() { STEP=$1; say ""; say "== $1"; }
	fail() {
		say "FAIL in step \"$STEP\": $*" >&2
		[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
		say "work directory kept: $WORK" >&2
		kill -TERM $$ 2>/dev/null
		exit 1
	}
	trap 'exit 1' TERM
	export NEXTGEN_READ_CHECK=$WORK/read-check
	cleanup() {
		local p
		for p in $(cat "$BGPIDS" 2>/dev/null) $PID; do kill -9 "$p" 2>/dev/null; done
		wait 2>/dev/null
		[ "$G1_OK" = 1 ] && rm -rf "$WORK"
	}
	trap cleanup EXIT
	bgpid() { say "$1" >>"$BGPIDS"; }
	pass() {
		local id=$1
		shift
		PASSED=$((PASSED + 1))
		say "PASS $id $*"
	}
	as() {
		local tok=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
	}
	nx() {
		local want=$1
		shift
		as "$TOKEN_root" "$want" "$@"
	}
	has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
	need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
	lacks() { has "$1" && fail "${2:-output} holds \"$1\": $OUT"; return 0; }
	put_json() { printf '%s\n' "$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }
	index() {
		local o
		o=$(NEXTGEN_TOKEN=$TOKEN_root "$BIN" status --field last --dir "$D" 2>&1) || fail "status --field last: $o"
		say "$o"
	}
	if [ -z "${NEXTGEN:-}" ]; then
		(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
		go version
	fi
	say "running on $(uname -s) $(uname -m), alone: no node"
	TOKEN_root=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
	[ -n "$TOKEN_root" ] || fail "token add owner printed no token"
	mkdir -p "$D"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
	PID=$!
	i=0
	until [ -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
		sleep 0.1
	done
	ADDR=$(cat "$D/nextgen.addr")
	put_json tenants '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by scripts/two-tenants.d/10-grants.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/two-tenants.d/10-grants.sh"}}]}' >/dev/null
	nx 0 apply -f "$WORK/tenants.json" --tenant root
	need committed "the tenants"
	TOKEN_a=$("$BIN" token add --file "$TOK" --person alice --role admin --tenant a | tail -1)
	TOKEN_b=$("$BIN" token add --file "$TOK" --person bob --role admin --tenant b | tail -1)
	[ -n "$TOKEN_a" ] && [ -n "$TOKEN_b" ] || fail "token add alice or bob printed no token"
	say "server at $ADDR; tenants a and b; owner on the root; alice admin on a, bob admin on b"
fi

# g1tok PERSON TENANT: a token for PERSON, admin, its line on TENANT; it returns once the token
# reads TENANT, that is once enrolment has written its grant.
g1tok() {
	local t end
	t=$("$BIN" token add --file "$TOK" --person "$1" --role admin --tenant "$2" | tail -1)
	[ -n "$t" ] || fail "token add $1 printed no token"
	end=$((SECONDS + 20))
	until as "$t" any list workload --tenant "$2" && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the token of $1 reads nothing of $2 after 20 s: $OUT"
		sleep 0.2
	done
	say "$t"
}
# hook QUERY: POST /v1/test/hold?QUERY as the owner; the reply's body in OUT.
hook() {
	exec 3<>"/dev/tcp/${ADDR%:*}/${ADDR##*:}" || fail "cannot reach the server at $ADDR"
	printf 'POST /v1/test/hold?%s HTTP/1.0\r\nHost: %s\r\nAuthorization: Bearer %s\r\nContent-Length: 0\r\n\r\n' "$1" "$ADDR" "$TOKEN_root" >&3
	OUT=$(cat <&3)
	exec 3<&- 3>&-
	case $OUT in "HTTP/1."?" 200"*) ;; *) fail "POST /v1/test/hold?$1: $OUT" ;; esac
	OUT=$(say "$OUT" | tail -1)
}
held() { hook ""; say "$OUT" | sed -n 's/.*"held":\([0-9]*\).*/\1/p'; }
# untilheld N WHAT: wait until N applies are held.
untilheld() {
	local n=0
	until [ "$(held)" = "$1" ]; do
		n=$((n + 1))
		[ $n -gt 100 ] && fail "$2 was not held within 10 s"
		sleep 0.1
	done
}
# retire PERSON MARK: remove PERSON's lines; return once enrolment has retired the actor, read
# as the writer of the note MARK in a.
retire() {
	local n=0
	"$BIN" token remove --file "$TOK" --person "$1" >/dev/null || fail "token remove $1"
	until nx any get g1note "$2" --tenant a --field writer && [ "$OUT" = "$1 (retired)" ]; do
		n=$((n + 1))
		[ $n -gt 100 ] && fail "$1 was not retired within 10 s: $OUT"
		sleep 0.1
	done
}
# settle: the store's last index once it has not moved for two seconds.
settle() {
	local a b n=0
	a=$(index)
	while :; do
		sleep 1
		b=$(index)
		[ "$a" = "$b" ] && break
		a=$b
		n=$((n + 1))
		[ $n -gt 60 ] && fail "the store's index did not settle in 60 s"
	done
	say "$a"
}
# csets: the changesets admitted in a, as the root lists them.
csets() { nx 0 changesets --tenant a; say "$OUT"; }
# g1same A B WHAT: the two answers are the same bytes.
g1same() { [ "$1" = "$2" ] || fail "$3: the two answers differ:
  $1
  $2"; }
# g1wl NAME [SECONDS]: a workload's changeset in $WORK/NAME.json.
g1wl() { put_json "$1" '{"changes":[{"op":"put","kind":"workload","name":"'"$1"'","fields":{"image":"docker.io/library/busybox:1.37","command":["sleep","'"${2:-3600}"'"],"user":"1000"}}]}' >/dev/null; }
g1note() { put_json "$1" '{"changes":[{"op":"put","kind":"g1note","name":"'"$1"'","fields":{"text":"made by scripts/two-tenants.d/10-grants.sh"}}]}' >/dev/null; }
g1id() { say "$1" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1; }

step "G1.1 a's admin plans, applies, reads and deletes in a"
g1wl g1-w1
as "$TOKEN_a" 0 plan -f "$WORK/g1-w1.json" --tenant a
need "g1-w1" "alice's plan"
lacks "error[" "alice's plan"
as "$TOKEN_a" 0 apply -f "$WORK/g1-w1.json" --tenant a
need committed "alice's apply"
as "$TOKEN_a" 0 get workload g1-w1 --tenant a --field writer
[ "$OUT" = alice ] || fail "g1-w1's writer, as alice reads it: $OUT"
as "$TOKEN_a" 0 delete workload g1-w1 --tenant a
need committed "alice's delete"
as "$TOKEN_a" 1 get workload g1-w1 --tenant a
need "H0101" "alice's read of the deleted g1-w1"
put_json g1-kind-note '{"changes":[{"op":"put","kind":"kind","name":"g1note","fields":{"class":"declared","fields":[{"name":"text","type":{"base":"string","max_len":256},"effect":"live"}]}}]}' >/dev/null
as "$TOKEN_a" 0 apply -f "$WORK/g1-kind-note.json" --tenant a
need committed "alice's kind g1note in a"
as "$TOKEN_b" 0 apply -f "$WORK/g1-kind-note.json" --tenant b
need committed "bob's kind g1note in b"
say "alice plans, applies, reads and deletes g1-w1 in a with her own token; alice and bob each declare a kind in their tenant"
pass G1.1 "a's admin plans and applies a workload in a, reads it, and deletes it"

step "G1.2 a's admin in b"
g1wl g1-bw
as "$TOKEN_b" 0 apply -f "$WORK/g1-bw.json" --tenant b
need committed "bob's apply in b"
g1wl g1-w2
put_json g1-approve-b '{"changes":[{"op":"put","kind":"workload","name":"g1-bw2","fields":{"image":"docker.io/library/busybox:1.37","user":"1000"}}]}' >/dev/null
I0=$(index_still)
for op in "plan -f $WORK/g1-w2.json" "apply -f $WORK/g1-w2.json" "approve -f $WORK/g1-approve-b.json" "delete workload g1-bw"; do
	as "$TOKEN_a" 2 $op --tenant b
	need "error[A0101] alice may not" "alice: $op in b"
	need "in tenant root/b: this token holds on root/a" "alice: $op in b"
	lacks "g1-bw" "alice: $op in b"
	A=$OUT
	as "$TOKEN_a" 2 $op --tenant g1-nope
	g1same "$A" "$(say "$OUT" | sed 's#root/g1-nope#root/b#g')" "alice: $op in b and in a tenant that does not exist"
	say "  ${op/$WORK\//} in b: $(say "$A" | head -1 | cut -c1-150)"
done
# A delete of an object b holds and of one it does not: one answer.
as "$TOKEN_a" 2 delete workload g1-bw --tenant b
A=$OUT
as "$TOKEN_a" 2 delete workload g1-nosuch --tenant b
g1same "$A" "$OUT" "alice's delete of g1-bw, which b holds, and of g1-nosuch, which it does not"
[ "$(index)" = "$I0" ] || fail "alice's refused writes in b moved the index from $I0"
pass G1.2 "a's admin is refused A0101 for plan, apply, approve and delete in b, and the refusal names no object of b"

# G1.3 (a's reader reads a and is refused every write and every secret command) waits for slice
# T0: release 8's seed has no role reader.

step "G1.4 a's own tenant object, and a tenant beside a"
nx 0 get tenant a --tenant root --field description
DESC=$OUT
put_json g1-self '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"changed by alice"}}]}' >/dev/null
put_json g1-beside '{"changes":[{"op":"put","kind":"tenant","name":"g1-c","fields":{"description":"made by alice"}}]}' >/dev/null
for f in g1-self g1-beside; do
	as "$TOKEN_a" 2 plan -f "$WORK/$f.json" --tenant root
	need "error[A0101] alice may not plan in tenant root: this token holds on root/a" "alice's plan of $f"
	as "$TOKEN_a" 2 apply -f "$WORK/$f.json" --tenant root
	need "error[A0101] alice may not apply in tenant root: this token holds on root/a" "alice's apply of $f"
done
nx 0 get tenant a --tenant root --field description
[ "$OUT" = "$DESC" ] || fail "tenant a's description was \"$DESC\" and is now \"$OUT\""
nx 1 get tenant g1-c --tenant root
need "not found" "tenant g1-c"
say "alice's change to tenant a and her tenant g1-c under the root: refused A0101 at plan and at apply; tenant a is unchanged and g1-c does not exist"
pass G1.4 "a's admin is refused a change to a's own tenant object, and a tenant beside a under the root"

step "G1.5 a child tenant under a"
put_json g1-kid '{"changes":[{"op":"put","kind":"tenant","name":"g1-kid","fields":{"description":"a child of a, made by alice"}}]}' >/dev/null
as "$TOKEN_a" 0 apply -f "$WORK/g1-kid.json" --tenant a
need committed "alice's tenant g1-kid in a"
g1wl g1-kw
as "$TOKEN_a" 0 apply -f "$WORK/g1-kw.json" --tenant a/g1-kid
need committed "alice's workload in a/g1-kid"
as "$TOKEN_a" 0 get workload g1-kw --tenant a/g1-kid --field writer
[ "$OUT" = alice ] || fail "g1-kw's writer: $OUT"
as "$TOKEN_b" 2 apply -f "$WORK/g1-kw.json" --tenant a/g1-kid
need "error[A0101] bob may not apply in tenant root/a/g1-kid: this token holds on root/b" "bob in a/g1-kid"
say "alice makes tenant a/g1-kid and applies g1-kw into it; bob is refused there"
pass G1.5 "a's admin declares a child tenant under a and applies into it"

step "G1.6 a write held in the queue while its token's line is removed"
TOKEN_ada=$(g1tok ada a)
g1note g1-mark-ada
as "$TOKEN_ada" 0 apply -f "$WORK/g1-mark-ada.json" --tenant a
need committed "ada's mark"
g1note g1-held-ada
hook "actor=ada"
(
	NEXTGEN_TOKEN=$TOKEN_ada "$BIN" apply -f "$WORK/g1-held-ada.json" --tenant a --dir "$D" >"$WORK/g1-held-ada.out" 2>&1
	echo $? >"$WORK/g1-held-ada.code"
) &
HP=$!
bgpid "$HP"
untilheld 1 "ada's apply"
say "ada's apply passed its check at the request and is held before the write queue"
retire ada g1-mark-ada
C1=$(csets)
I1=$(index_still) # settle's 1 s missed an outcome that converges a second after ready
say "ada's line is removed; enrolment retired ada; the store's index is $I1"
hook "release=1"
wait "$HP"
OUT=$(cat "$WORK/g1-held-ada.out")
[ "$(cat "$WORK/g1-held-ada.code")" = 2 ] || fail "the held apply exited $(cat "$WORK/g1-held-ada.code"), want 2: $OUT"
need "error[A0101] ada may not apply in tenant root/a: it holds no role that allows apply on root/a or a tenant above it" "the held apply"
need "the grants were read on the view at index" "the held apply"
say "  the held apply: $(say "$OUT" | head -1)"
I2=$(settle)
[ "$I1" = "$I2" ] || fail "the index moved from $I1 to $I2"
[ "$(csets)" = "$C1" ] || fail "a changeset was admitted in a"
nx 1 get g1note g1-held-ada --tenant a
need "not found" "the held write's object"
pass G1.6 "a write held in the queue while its token's line is removed is refused in its turn, and the store's index does not move"

step "G1.7 approvals in flight when a line is removed"
TOKEN_amy=$(g1tok amy a)
TOKEN_abe=$(g1tok abe a)
g1note g1-mark-amy
as "$TOKEN_amy" 0 apply -f "$WORK/g1-mark-amy.json" --tenant a
need committed "amy's mark"
g1note g1-y0
as "$TOKEN_amy" 0 approve -f "$WORK/g1-y0.json" --tenant a --for abe
Y0=$(g1id "$OUT")
[ -n "$Y0" ] || fail "amy's approval for abe printed no approval: $OUT"
as "$TOKEN_abe" 0 apply --approval "$Y0" --tenant a
need committed "abe applying an approval amy gave"
say "while amy holds her line, abe applies an approval amy gave him: committed"
g1note g1-x1
as "$TOKEN_amy" 0 approve -f "$WORK/g1-x1.json" --tenant a
X1=$(g1id "$OUT")
[ -n "$X1" ] || fail "amy's approval printed no approval: $OUT"
g1note g1-y1
as "$TOKEN_amy" 0 approve -f "$WORK/g1-y1.json" --tenant a --for abe
Y1=$(g1id "$OUT")
[ -n "$Y1" ] || fail "amy's approval for abe printed no approval: $OUT"
hook "actor=amy"
(
	NEXTGEN_TOKEN=$TOKEN_amy "$BIN" apply --approval "$X1" --tenant a --dir "$D" >"$WORK/g1-held-amy.out" 2>&1
	echo $? >"$WORK/g1-held-amy.code"
) &
HP=$!
bgpid "$HP"
untilheld 1 "amy's apply of her approval"
retire amy g1-mark-amy
C1=$(csets)
I1=$(index_still)
hook "release=1"
wait "$HP"
OUT=$(cat "$WORK/g1-held-amy.out")
[ "$(cat "$WORK/g1-held-amy.code")" = 2 ] || fail "amy's held apply exited $(cat "$WORK/g1-held-amy.code"), want 2: $OUT"
need "error[A0101] amy may not apply in tenant root/a" "amy's apply of the approval she proposed"
need "the grants were read on the view at index" "amy's apply of the approval she proposed"
say "  the approval amy proposed: $(say "$OUT" | head -1 | cut -c1-170)"
as "$TOKEN_abe" 2 apply --approval "$Y1" --tenant a
need "error[A0101] approval $Y1 does not count: it was given by amy (retired), who holds no role that allows approve on root/a" "abe's apply of the approval amy gave"
say "  the approval amy gave: $(say "$OUT" | head -1 | cut -c1-170)"
I2=$(settle)
[ "$I1" = "$I2" ] || fail "the index moved from $I1 to $I2"
[ "$(csets)" = "$C1" ] || fail "a changeset was admitted in a"
for n in g1-x1 g1-y1; do
	nx 1 get g1note $n --tenant a
	need "not found" "note $n"
done
pass G1.7 "an approval a's admin proposed cannot be applied after the line is removed, and one it gave no longer counts"

step "G1.8 the root in a"
g1wl g1-from-root
nx 0 apply -f "$WORK/g1-from-root.json" --tenant a
need committed "the owner's workload in a"
as "$TOKEN_a" 0 get workload g1-from-root --tenant a --field id
FR=$OUT
as "$TOKEN_a" 0 history --id "$FR"
need " by owner" "alice's history of g1-from-root"
say "  alice reads g1-from-root's history: $(say "$OUT" | grep ' by owner' | head -1 | cut -c1-140)"
g1wl g1-alices
as "$TOKEN_a" 0 apply -f "$WORK/g1-alices.json" --tenant a
need committed "alice's workload"
g1wl g1-alices 60
nx 2 apply -f "$WORK/g1-alices.json" --tenant a
need "error[P0401]" "the owner's change to alice's workload"
need "its writer is alice" "the owner's change to alice's workload"
nx 2 delete workload g1-alices --tenant a
need "error[P0401]" "the owner's delete of alice's workload"
need "its writer is alice" "the owner's delete of alice's workload"
say "the owner is refused P0401 for a change and for a delete of g1-alices"
pass G1.8 "the root creates a workload in a; a's admin sees the root named in history; the root is refused a change to a workload a's admin wrote (P0401)"

step "G1.9 a secret"
printf '%s' "a-value-of-alice" >"$WORK/g1-value"
as "$TOKEN_a" 0 secret set g1-key --tenant a <"$WORK/g1-value"
need committed "alice's secret set"
as "$TOKEN_a" 0 secret reveal g1-key --tenant a
need "a-value-of-alice" "alice's reveal"
need "the reveal is recorded" "alice's reveal"
say "alice sets g1-key in a and reveals it"
as "$TOKEN_b" 1 get secret g1-key --tenant a
need "H0101" "bob's read of a's secret"
A=$OUT
as "$TOKEN_b" 1 get secret g1-nosuch --tenant a
g1same "$A" "$(say "$OUT" | sed 's/g1-nosuch/g1-key/g')" "bob's read of g1-key and of g1-nosuch in a"
as "$TOKEN_b" 2 secret reveal g1-key --tenant a
need "error[A0101] bob may not apply in tenant root/a: this token holds on root/b" "bob's reveal in a"
lacks "a-value-of-alice" "bob's reveal in a"
A=$OUT
as "$TOKEN_b" 2 secret reveal g1-nosuch --tenant a
g1same "$A" "$OUT" "bob's reveal of g1-key and of g1-nosuch in a"
printf '%s' "bobs" >"$WORK/g1-value-b"
as "$TOKEN_b" 2 secret set g1-key --tenant a <"$WORK/g1-value-b"
need "error[A0101] bob may not apply in tenant root/a: this token holds on root/b" "bob's secret set in a"
as "$TOKEN_b" 1 secret reveal g1-key --tenant b
lacks "a-value-of-alice" "bob's reveal of g1-key in b"
as "$TOKEN_a" 0 secret reveal g1-key --tenant a
need "a-value-of-alice" "alice's reveal after bob's set"
# Adopt reads an earlier store's sealed file and names every tenant in it: the root's only.
as "$TOKEN_a" any secret adopt --tenant a --plan
[ "$CODE" != 0 ] || fail "alice's secret adopt in a was answered: $OUT"
need "error[A0101] alice may not admin" "alice's secret adopt in a"
say "bob gets H0101 for g1-key in a, the same bytes as for a name a does not hold; his reveal and set there are refused A0101; alice's secret adopt in a is refused A0101"
pass G1.9 "a's admin sets a secret in a and reveals it; b's admin gets H0101 for the same name"

if [ "$G1_ALONE" = 1 ]; then
	[ -s "$NEXTGEN_READ_CHECK" ] && fail "a controller read what it does not declare: $(cat "$NEXTGEN_READ_CHECK")"
	kill -0 "$PID" 2>/dev/null || fail "the server is gone: $(tail -3 "$D.err")"
	say ""
	say "10-grants.sh alone: $PASSED of 8 passed (G1.3 waits for slice T0)"
	G1_OK=1
	exit 0
fi

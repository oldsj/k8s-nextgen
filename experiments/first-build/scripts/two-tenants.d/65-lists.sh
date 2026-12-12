#!/usr/bin/env bash
# Slice R2 of plans/two-tenants.md: a tenant's changesets, decisions, workload view, subscribe
# and secret lists. A token whose line holds below the root lists and reads these for its own
# tenants; for any other tenant it gets H0101, byte for byte the answer for a tenant that does
# not exist, and an answer never counts or names what it leaves out (decision 14). One actor
# holds at most four subscriptions open. Secret show and secret list need the role admin.
# Sourced by scripts/two-tenants.sh after its setup (see its header). Run alone, it runs the
# frame with this file only:
#
#   scripts/two-tenants.d/65-lists.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/65-lists.sh   # a prebuilt binary
#
# rows: reads.changesets=R2.3 reads.secrets=R2.5 cp.subscribe=R2.4
#
# Every object it makes is named r2-*. In a, by a's writer: a workload r2-alpha and a secret
# r2-key with a random value. In b, by b's writer: a workload r2-bravo and a secret r2-bkey.
# While subscriptions are open, b applies r2-bravo-late and then a applies r2-alpha-late.
# a's reads are made with a's reader, carol (TOKEN_a_reader); its admin is alice (TOKEN_a);
# b's admin is bob (TOKEN_b). Every answer given to b's token is kept in $WORK/r2-b-answers.
#
# What it relies on from nextgen: `changesets`, `decisions`, `view`, `subscribe` and `secret
# list|show`, as text; H0101 as the one answer for "absent" and "not yours"; a fifth
# subscription answered "... holds 4 subscriptions open, the most one actor may ..."; secret
# list to a reader answered A0101.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	# Alone: the frame, with this file only.
	TWO_TENANTS_FILES=65 exec bash "$(cd "$(dirname "$0")/.." && pwd)/two-tenants.sh"
fi

R2_READER=$TOKEN_a_reader
R2_READER_NAME=carol
if [ -z "$R2_READER" ]; then
	say "no reader token (the seed has no role reader): a's reads are made with a's admin, and R2.5's reader step is left out"
	R2_READER=$TOKEN_a
	R2_READER_NAME=alice
fi
R2_B=$WORK/r2-b-answers
: >"$R2_B"
R2_N=0
# bsee ARGS...: as b's admin, any exit; the answer is kept for R2.6.
bsee() {
	as "$TOKEN_b" any "$@"
	printf '%s\n' "$OUT" >>"$R2_B"
	R2_N=$((R2_N + 1))
}
r2apply() { # r2apply TOKEN TENANT NAME JSON: apply; it must commit. The changeset in R2_CS.
	put_json "$3" "$4" >/dev/null
	as "$1" 0 apply -f "$WORK/$3.json" --tenant "$2"
	need committed "apply $3 in $2"
	R2_CS=$(say "$OUT" | sed -n 's/^changeset \([0-9a-f-]*\),.*/\1/p' | head -1)
	[ -n "$R2_CS" ] || fail "apply $3 in $2 printed no changeset: $OUT"
}
# same WHAT TOKEN ARGS-A -- ARGS-B: both answers are H0101 and byte for byte equal.
same() {
	local what=$1 t=$2 a=() first
	shift 2
	while [ "$1" != -- ]; do a+=("$1"); shift; done
	shift
	as "$t" any "${a[@]}"
	need "error[H0101]" "$what: nextgen ${a[*]}"
	first=$OUT
	as "$t" any "$@"
	need "error[H0101]" "$what: nextgen $*"
	[ "$OUT" = "$first" ] || fail "$what: \"$first\" for nextgen ${a[*]}, \"$OUT\" for nextgen $*"
}
# sub NAME TOKEN ARGS...: a subscription in the background, its lines in $WORK/NAME.sub; its
# process in R2_SUB_NAME.
sub() {
	local n=$1 t=$2
	shift 2
	NEXTGEN_TOKEN=$t "$BIN" subscribe "$@" --dir "$D" >"$WORK/$n.sub" 2>&1 &
	bgpid $!
	eval "R2_SUB_${n//-/_}=$!"
}
# waitfor FILE TEXT WHAT: up to 20 s for TEXT in FILE.
waitfor() {
	local end=$((SECONDS + 20))
	until grep -qF -- "$2" "$1" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "$3: \"$2\" not seen in 20 s: $(cat "$1")"
		sleep 0.2
	done
}
wl() { printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37"%s}}' "$1" "${2:+,$2}"; }

step "R2 setup"
r2apply "$WRITER_a" a r2-alpha '{"changes":['"$(wl r2-alpha)"']}'
R2_CS_A=$R2_CS
r2apply "$WRITER_b" b r2-bravo '{"changes":['"$(wl r2-bravo)"']}'
R2_CS_B=$R2_CS
R2_VALUE="r2-value-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
printf '%s' "$R2_VALUE" >"$WORK/r2-value"
as "$WRITER_a" 0 secret set r2-key password=- --tenant a <"$WORK/r2-value"
as "$WRITER_b" 0 secret set r2-bkey password=- --tenant b <"$WORK/r2-value"
nx 0 get workload r2-alpha --tenant a --field id
R2_ID_A=$OUT
nx 0 get workload r2-bravo --tenant b --field id
R2_ID_B=$OUT
nx 0 get secret r2-key --tenant a --field id
R2_KEY_A=$OUT
# Both run before the reads: the view's output line, and a decision about each.
for X in a b; do
	if [ $X = a ]; then W=r2-alpha; else W=r2-bravo; fi
	end=$((SECONDS + 30))
	until nx any view workload $W --tenant $X && has "started $W"; do
		[ "$SECONDS" -ge "$end" ] && fail "$W in $X has no output after 30 s: $OUT"
		sleep 0.5
	done
done
say "a: r2-alpha $R2_ID_A (changeset $R2_CS_A), secret r2-key; b: r2-bravo $R2_ID_B (changeset $R2_CS_B), secret r2-bkey; both print"

step "R2.1 a's reader lists a's changesets and decisions and reads a workload's view"
as "$R2_READER" 0 changesets --tenant a
need "$R2_CS_A" "a's reader lists a's changesets"
lacks "$R2_CS_B" "a's reader lists a's changesets"
as "$R2_READER" 0 decisions --from 0 --cause
need "workload r2-alpha: " "a's reader lists the decisions of its line's tenant"
lacks "r2-bravo" "a's reader lists the decisions of its line's tenant"
lacks "$R2_ID_B" "a's reader lists the decisions of its line's tenant"
as "$R2_READER" 0 decisions --from 0 --tenant a --workload r2-alpha
need "controller:instances workload r2-alpha: " "a's reader lists r2-alpha's decisions"
as "$R2_READER" 0 decisions --from 0 --target "$R2_ID_A" --count
[ "$OUT" -gt 0 ] || fail "a's reader counts no decision about r2-alpha by its identity"
as "$R2_READER" 0 view workload r2-alpha --tenant a
need "workload r2-alpha $R2_ID_A" "a's reader's view of r2-alpha"
need "started r2-alpha" "a's reader's view of r2-alpha: its output"
pass R2.1 "a's reader lists a's changesets and decisions and reads a workload's view"

step "R2.2 each of those for b, and for a tenant that does not exist"
for who in reader admin; do
	if [ $who = reader ]; then T=$R2_READER; else T=$TOKEN_a; fi
	same "a's $who: b's changesets" "$T" changesets --tenant b -- changesets --tenant nosuch
	same "a's $who: b's decisions" "$T" decisions --from 0 --tenant b -- decisions --from 0 --tenant nosuch
	same "a's $who: b's workload's decisions" "$T" decisions --from 0 --tenant b --workload r2-bravo -- decisions --from 0 --tenant nosuch --workload r2-bravo
	same "a's $who: b's workload's decisions by identity" "$T" decisions --from 0 --target "$R2_ID_B" -- decisions --from 0 --target 01a00000-0000-7000-8000-000000000000
	same "a's $who: b's workload's view" "$T" view workload r2-bravo --tenant b -- view workload r2-bravo --tenant nosuch
	same "a's $who: a workload a does not have" "$T" view workload r2-bravo --tenant b -- view workload r2-bravo --tenant a
	same "a's $who: a subscription to b" "$T" subscribe --tenant b -- subscribe --tenant nosuch
done
# And the other way, kept for R2.6.
bsee changesets --tenant a
need "error[H0101]" "b's admin lists a's changesets"
bsee decisions --from 0 --tenant a
need "error[H0101]" "b's admin lists a's decisions"
bsee decisions --from 0 --target "$R2_ID_A"
need "error[H0101]" "b's admin lists r2-alpha's decisions by identity"
bsee view workload r2-alpha --tenant a
need "error[H0101]" "b's admin reads r2-alpha's view"
bsee subscribe --tenant a
need "error[H0101]" "b's admin subscribes to a"
say "a's reader and a's admin: b's changesets, decisions (by tenant, by workload, by identity), view and subscription each get the bytes of the answer for a tenant that does not exist; b's admin the same for a's"
pass R2.2 "each of those for b gives H0101 or an empty list, the same as for a tenant that does not exist"

step "R2.3 a's subscription while b applies"
sub r2-sub-a "$R2_READER"
sub r2-sub-at "$R2_READER" --tenant a
sub r2-sub-b "$TOKEN_b"
sub r2-sub-root "$TOKEN_root"
sleep 1
r2apply "$WRITER_b" b r2-bravo-late '{"changes":['"$(wl r2-bravo-late)"']}'
R2_CS_BL=$R2_CS
r2apply "$WRITER_a" a r2-alpha-late '{"changes":['"$(wl r2-alpha-late)"']}'
waitfor "$WORK/r2-sub-a.sub" "workload r2-alpha-late in root/a" "a's subscription"
waitfor "$WORK/r2-sub-at.sub" "workload r2-alpha-late in root/a" "a's subscription to a"
waitfor "$WORK/r2-sub-root.sub" "workload r2-alpha-late in root/a" "the root's subscription"
waitfor "$WORK/r2-sub-b.sub" "workload r2-bravo-late in root/b" "b's subscription"
# From the log's start: b's every change, r2-bravo-late among them, came before r2-alpha-late.
for f in r2-sub-a r2-sub-at; do
	OUT=$(cat "$WORK/$f.sub")
	lacks "r2-bravo" "a's subscription ($f)"
	lacks "root/b" "a's subscription ($f)"
	lacks "secret r2-key" "a's subscription ($f): a token below the root is sent no secret"
done
OUT=$(cat "$WORK/r2-sub-root.sub")
need "workload r2-bravo-late in root/b" "the root's subscription"
say "a's subscriptions, with and without --tenant a, saw r2-alpha-late and nothing of b, which applied first; the root's saw both"
pass R2.3 "a's subscription sees a's entries and none of b's while b applies"

step "R2.4 four subscriptions for one actor"
sub r2-sub-3 "$R2_READER" --from 1.0 --tenant a
sub r2-sub-4 "$R2_READER" --from 1.0 --tenant a
waitfor "$WORK/r2-sub-3.sub" "in root/a" "$R2_READER_NAME's third subscription"
waitfor "$WORK/r2-sub-4.sub" "in root/a" "$R2_READER_NAME's fourth subscription"
sub r2-sub-5 "$R2_READER" --from 1.0 --tenant a
end=$((SECONDS + 10))
while kill -0 "$R2_SUB_r2_sub_5" 2>/dev/null; do
	if [ "$SECONDS" -ge "$end" ]; then
		kill "$R2_SUB_r2_sub_5" 2>/dev/null
		fail "$R2_READER_NAME's fifth subscription was not refused: $(head -3 "$WORK/r2-sub-5.sub")"
	fi
	sleep 0.2
done
OUT=$(cat "$WORK/r2-sub-5.sub")
need "holds 4 subscriptions open, the most one actor may" "$R2_READER_NAME's fifth subscription"
lacks "in root/a" "$R2_READER_NAME's fifth subscription"
say "the fifth: $OUT"
# Another actor is not counted with it; one ended frees its place.
sub r2-sub-alice "$TOKEN_a" --from 1.0 --tenant a
waitfor "$WORK/r2-sub-alice.sub" "in root/a" "alice's subscription while carol holds four"
kill "$R2_SUB_r2_sub_3"
sleep 1
sub r2-sub-6 "$R2_READER" --from 1.0 --tenant a
waitfor "$WORK/r2-sub-6.sub" "in root/a" "$R2_READER_NAME's subscription after one ended"
say "alice's opens while $R2_READER_NAME holds four; with one of the four ended, $R2_READER_NAME's next opens"
pass R2.4 "a fifth subscription by one actor is refused"

step "R2.5 secret lists"
as "$TOKEN_a" 0 secret list --tenant a
need "r2-key" "a's admin lists a's secrets"
lacks "r2-bkey" "a's admin lists a's secrets"
lacks "$R2_VALUE" "a's admin lists a's secrets"
as "$TOKEN_a" 0 secret show r2-key --tenant a
need "r2-key" "a's admin shows r2-key"
lacks "$R2_VALUE" "a's admin shows r2-key"
if [ -n "$TOKEN_a_reader" ]; then
	for c in "secret list --tenant a" "secret show r2-key --tenant a"; do
		# shellcheck disable=SC2086
		as "$TOKEN_a_reader" any $c
		need "error[A0101]" "a's reader: $c"
		need "need the role admin" "a's reader: $c"
		lacks "r2-key " "a's reader: $c"
	done
fi
same "b's admin: a's secret list" "$TOKEN_b" secret list --tenant a -- secret list --tenant nosuch
printf '%s\n' "$OUT" >>"$R2_B"; R2_N=$((R2_N + 1))
same "b's admin: a's secret" "$TOKEN_b" secret show r2-key --tenant a -- secret show r2-key --tenant nosuch
printf '%s\n' "$OUT" >>"$R2_B"; R2_N=$((R2_N + 1))
bsee secret list --tenant b
[ "$CODE" = 0 ] || fail "b's admin lists b's secrets: exit $CODE: $OUT"
need "r2-bkey" "b's admin lists b's secrets"
nx 0 secret list --tenant a
need "r2-key" "the root lists a's secrets"
say "a's admin lists and shows a's; a's reader gets A0101; b's admin gets the bytes of the answer for a tenant that does not exist, and lists b's own"
pass R2.5 "a's admin lists a's secrets; a's reader and b's admin do not"

step "R2.6 every answer given to b's token"
bsee changesets --tenant b
need "$R2_CS_B" "b's admin lists b's changesets"
bsee decisions --from 0 --cause
need "r2-bravo" "b's admin lists b's decisions"
bsee decisions --from 0 --tenant b --workload r2-bravo --cause
bsee view workload r2-bravo --tenant b
need "started r2-bravo" "b's admin's view of r2-bravo"
bsee explain workload r2-bravo --tenant b
bsee explain --changeset "$R2_CS_B"
bsee explain --changeset "$R2_CS_A"
bsee explain --id "$R2_ID_A"
bsee explain workload r2-alpha --tenant a
bsee what-if node "$NODE" silent --json
bsee what-if node "$NODE" rebooted
bsee secret show r2-bkey --tenant b
cat "$WORK/r2-sub-b.sub" >>"$R2_B"; R2_N=$((R2_N + 1))
OUT=$(cat "$R2_B")
for p in r2-alpha r2-key root/a alice carol "$R2_ID_A" "$R2_KEY_A" "$R2_CS_A" "started r2-alpha" "$R2_VALUE"; do
	lacks "$p" "an answer to b's token"
done
need "r2-bravo-late" "b's answers"
say "$R2_N answers to b's token, $(wc -c <"$R2_B" | tr -d ' ') bytes, kept in r2-b-answers: none holds a's names, tenant, people, identities, changeset, output or secret value"
pass R2.6 "a search of every answer given to b's token finds no name, identity or output byte of a"

for n in r2_sub_a r2_sub_at r2_sub_b r2_sub_root r2_sub_4 r2_sub_alice r2_sub_6; do
	eval "kill \"\$R2_SUB_$n\" 2>/dev/null"
done

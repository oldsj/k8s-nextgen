#!/usr/bin/env bash
# Slice G4 of plans/two-tenants.md: a memory quota on a tenant. A tenant object's memory is a
# quota in bytes, 0 for none. The declared memory of the live workloads in the tenant and below
# it, with the quotas of the quota'd tenants below it, may not pass it: plan refuses Q0201 with
# the quota, what is held and what the changeset asks. A child's quota is held to what its
# parent has left (Q0202). It is checked again in the write's turn. Sourced by
# scripts/two-tenants.sh after its setup; run alone, it runs the frame with this file only:
#
#   scripts/two-tenants.d/40-quota.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/40-quota.sh   # a prebuilt binary
#
# rows: res.memory=G4.1
#
# Every workload it makes is named q4-*, and it deletes them at the end. It reads what a holds
# before it (other files leave workloads there), gives a that plus 1 GiB, and takes the quota
# back at the end, so a's object is as the setup left it. Alone, a holds nothing first and its
# quota is exactly 1 GiB.
#
# What it relies on from nextgen:
#   - plan prints under a tenant given a quota "memory quota Q: its workloads hold H", and the
#     refusals "error[Q0201] OBJECT.memory: tenant T has a memory quota of Q: its workloads hold
#     H, and this changeset asks A more" and "error[Q0202] ..."; figures as exact binary units;
#   - POST /v1/test/hold, as scripts/two-tenants.d/10-grants.sh describes it (the frame starts
#     the server with NEXTGEN_TEST_HOOKS=1).

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	TWO_TENANTS_FILES=40 exec bash "$(cd "$(dirname "$0")/.." && pwd)/two-tenants.sh"
fi

MI=1048576 GI=1073741824
# q4bytes FIGURE: "768 MiB" and the like, as plan prints them, in bytes.
q4bytes() {
	case $2 in
	B) say "$1" ;;
	KiB) say $(($1 * 1024)) ;;
	MiB) say $(($1 * MI)) ;;
	GiB) say $(($1 * GI)) ;;
	*) fail "a figure in an unknown unit: $*" ;;
	esac
}
# q4fig BYTES: the figure as plan prints it (internal/diag, Bytes).
q4fig() {
	local u
	for u in GiB:$GI MiB:$MI KiB:1024; do
		if [ "$1" -ge "${u#*:}" ] && [ $(($1 % ${u#*:})) = 0 ]; then
			say "$(($1 / ${u#*:})) ${u%%:*}"
			return
		fi
	done
	say "$1 B"
}
# q4wl NAME MEMORY...: a changeset putting a workload NAME of MEMORY for each pair, on stdout.
q4wl() {
	local s=""
	while [ $# -gt 0 ]; do
		s="$s${s:+,}"'{"op":"put","kind":"workload","name":"'"$1"'","fields":{"image":"docker.io/library/busybox:1.37","command":["sleep","3600"],"user":"1000","memory":"'"$2"'"}}'
		shift 2
	done
	say '{"changes":['"$s"']}'
}
q4del() {
	local s=""
	for n in "$@"; do s="$s${s:+,}"'{"op":"delete","kind":"workload","name":"'"$n"'"}'; done
	say '{"changes":['"$s"']}'
}
# q4quota TENANT MEMORY: the root sets TENANT's quota, in $WORK/q4-quota-TENANT.json.
q4quota() { put_json "q4-quota-$1" '{"changes":[{"op":"put","kind":"tenant","name":"'"$1"'","fields":{"description":"made by scripts/two-tenants.sh","memory":'"$2"'}}]}'; }
# hook QUERY, held, untilheld N WHAT: the hold hook, as in 10-grants.sh.
hook() {
	exec 3<>"/dev/tcp/${ADDR%:*}/${ADDR##*:}" || fail "cannot reach the server at $ADDR"
	printf 'POST /v1/test/hold?%s HTTP/1.0\r\nHost: %s\r\nAuthorization: Bearer %s\r\nContent-Length: 0\r\n\r\n' "$1" "$ADDR" "$TOKEN_root" >&3
	OUT=$(cat <&3)
	exec 3<&- 3>&-
	case $OUT in "HTTP/1."?" 200"*) ;; *) fail "POST /v1/test/hold?$1: $OUT" ;; esac
	OUT=$(say "$OUT" | tail -1)
}
held() { hook ""; say "$OUT" | sed -n 's/.*"held":\([0-9]*\).*/\1/p'; }
untilheld() {
	local n=0
	until [ "$(held)" = "$1" ]; do
		n=$((n + 1))
		[ $n -gt 100 ] && fail "$2 was not held within 10 s"
		sleep 0.1
	done
}

# What a holds before this file: the owner plans a quota of 1 TiB and reads the line under a.
nx 0 plan -f "$(q4quota a '"1Ti"')" --tenant root
need "memory quota 1024 GiB: its workloads hold " "the owner's plan of a quota for a"
lacks "the quotas of the tenants below it" "the owner's plan of a quota for a"
U=$(q4bytes $(say "$OUT" | sed -n 's/.*memory quota 1024 GiB: its workloads hold \([0-9]*\) \([A-Za-z]*\).*/\1 \2/p' | head -1))
Q=$((U + GI))
nx 0 plan -f "$(q4quota a "$Q")" --tenant root
need "memory quota $(q4fig "$Q"): its workloads hold $(q4fig "$U")" "the root's plan of a's quota"
nx 0 apply -f "$WORK/q4-quota-a.json" --tenant root
need committed "the root gives a a memory quota"
say "a's workloads held $(q4fig "$U") before this file; the root gives a a quota of $(q4fig "$Q"): 1 GiB free"
fig() { q4fig $((U + $1 * MI)); }

step "G4.1 a's quota and four workloads"
put_json q4-three "$(q4wl q4-1 256Mi q4-2 256Mi q4-3 256Mi)" >/dev/null
as "$WRITER_a" 0 plan -f "$WORK/q4-three.json" --tenant a
need "memory quota: tenant root/a holds $(fig 768) of its $(q4fig "$Q") after this changeset" "alice's plan of three workloads"
as "$WRITER_a" 0 apply -f "$WORK/q4-three.json" --tenant a
need committed "alice's three workloads"
as "$TOKEN_a" 0 usage --tenant a; need "memory quota $(q4fig "$Q"): its workloads hold $(fig 768); 256 MiB left" "a's own usage, read with a's token"
put_json q4-fourth "$(q4wl q4-4 512Mi)" >/dev/null
as "$WRITER_a" 2 apply -f "$WORK/q4-fourth.json" --tenant a
need "error[Q0201] q4-4.memory: tenant root/a has a memory quota of $(q4fig "$Q"): its workloads hold $(fig 768), and this changeset asks 512 MiB more" "alice's fourth workload"
say "  $(say "$OUT" | grep 'Q0201' | head -1)"
as "$WRITER_a" 1 get workload q4-4 --tenant a
need "not found" "q4-4 after the refused apply"
pass G4.1 "a, with 1 GiB, applies three workloads of 256 MiB and is refused a fourth of 512 MiB with all three figures"

step "G4.2 a workload raised past the quota; a delete makes room"
put_json q4-raise "$(q4wl q4-1 768Mi)" >/dev/null
as "$WRITER_a" 2 apply -f "$WORK/q4-raise.json" --tenant a
need "error[Q0201] q4-1.memory: tenant root/a has a memory quota of $(q4fig "$Q"): its workloads hold $(fig 768), and this changeset asks 512 MiB more" "alice raising q4-1 to 768 MiB"
say "  $(say "$OUT" | grep 'Q0201' | head -1)"
as "$WRITER_a" 0 apply -f "$(put_json q4-del2 "$(q4del q4-2)")" --tenant a
need committed "alice deleting q4-2"
as "$WRITER_a" 0 plan -f "$WORK/q4-raise.json" --tenant a
need "memory quota: tenant root/a holds $(q4fig "$Q") of its $(q4fig "$Q") after this changeset" "the plan of the raise after the delete"
as "$WRITER_a" 0 apply -f "$WORK/q4-raise.json" --tenant a
need committed "alice raising q4-1 to 768 MiB after q4-2 is deleted"
say "  q4-2 deleted; the same raise commits, and a holds all of its quota"
pass G4.2 "raising a workload's memory past the quota is refused; deleting one makes room"

step "G4.3 two applies racing for the last 256 MiB"
as "$WRITER_a" 0 apply -f "$(put_json q4-del3 "$(q4del q4-3)")" --tenant a
need committed "alice deleting q4-3"
say "q4-3 deleted: 256 MiB of a's quota is free"
put_json q4-r1 "$(q4wl q4-r1 256Mi)" >/dev/null
put_json q4-r2 "$(q4wl q4-r2 256Mi)" >/dev/null
for r in q4-r1 q4-r2; do
	as "$WRITER_a" 0 plan -f "$WORK/$r.json" --tenant a
done
say "each of q4-r1 and q4-r2 plans alone"
hook "actor=alice"
for r in q4-r1 q4-r2; do
	(
		NEXTGEN_TOKEN=$WRITER_a "$BIN" apply -f "$WORK/$r.json" --tenant a --dir "$D" >"$WORK/$r.out" 2>&1
		echo $? >"$WORK/$r.code"
	) &
	bgpid $!
	eval "P_${r#q4-}=\$!"
done
untilheld 2 "alice's two applies"
say "both applies passed their check at the request and are held before the write queue"
hook "release=1"
wait "$P_r1" "$P_r2"
WON="" LOST=""
for r in q4-r1 q4-r2; do
	c=$(cat "$WORK/$r.code")
	case $c in
	0) WON="$WON $r" ;;
	2) LOST="$LOST $r" ;;
	*) fail "the apply of $r exited $c: $(cat "$WORK/$r.out")" ;;
	esac
done
set -- $WON
[ $# = 1 ] || fail "want one apply committed, got:$WON (refused:$LOST)"
OUT=$(cat "$WORK/$1.out")
need committed "the apply of $1"
set -- $LOST
[ $# = 1 ] || fail "want one apply refused, got:$LOST"
OUT=$(cat "$WORK/$1.out")
need "error[Q0201] $1.memory: tenant root/a has a memory quota of $(q4fig "$Q"): its workloads hold $(q4fig "$Q"), and this changeset asks 256 MiB more" "the apply of $1"
say "  committed:$WON; refused:$LOST: $(say "$OUT" | grep 'Q0201' | head -1)"
pass G4.3 "two applies that each take the last 256 MiB: one commits, one is refused"

step "G4.4 b while a is at its quota"
put_json q4-a-more "$(q4wl q4-more 256Mi)" >/dev/null
as "$WRITER_a" 2 plan -f "$WORK/q4-a-more.json" --tenant a
need "error[Q0201]" "alice's plan while a is at its quota"
put_json q4-b "$(q4wl q4-b1 512Mi q4-b2 1Gi q4-b3 1Gi)" >/dev/null
as "$WRITER_b" 0 apply -f "$WORK/q4-b.json" --tenant b
need committed "bob's three workloads"
lacks "error[Q02" "bob's three workloads"
say "  a is refused 256 MiB more; b commits 2.5 GiB, more than a's whole quota"
pass G4.4 "b's applies are not refused while a is at its quota"

step "a child's quota and what a has left (Q0202)"
as "$WRITER_a" 0 apply -f "$(put_json q4-del-r "$(q4del $WON)")" --tenant a
need committed "alice deleting$WON"
put_json q4-kid '{"changes":[{"op":"put","kind":"tenant","name":"q4-kid","fields":{"description":"made by scripts/two-tenants.d/40-quota.sh","memory":"512Mi"}}]}' >/dev/null
as "$WRITER_a" 2 plan -f "$WORK/q4-kid.json" --tenant a
need "error[Q0202] q4-kid.memory: tenant root/a/q4-kid would be given a memory quota of 512 MiB, and tenant root/a has 256 MiB left of its quota of $(q4fig "$Q"): its workloads hold $(fig 768)" "a child of a given 512 MiB"
say "  $(say "$OUT" | grep 'Q0202' | head -1)"
put_json q4-kid2 '{"changes":[{"op":"put","kind":"tenant","name":"q4-kid","fields":{"description":"made by scripts/two-tenants.d/40-quota.sh","memory":"256Mi"}}]}' >/dev/null
as "$WRITER_a" 0 plan -f "$WORK/q4-kid2.json" --tenant a
need "memory quota 256 MiB: its workloads hold 0 B" "a child of a given 256 MiB"
say "  the same child given 256 MiB plans"

step "G4.5 a tenant with no quota"
nx 0 apply -f "$(q4quota a 0)" --tenant root
need committed "the root takes back a's quota"
as "$WRITER_a" 0 apply -f "$WORK/q4-a-more.json" --tenant a
need committed "alice's 256 MiB more with no quota"
lacks "error[Q02" "alice's 256 MiB more with no quota"
lacks "memory quota" "alice's 256 MiB more with no quota"
say "  with a's quota taken back, the 256 MiB a was refused in G4.4 commits"
pass G4.5 "a tenant with no quota is not refused"

as "$WRITER_a" 0 apply -f "$(put_json q4-clean-a "$(q4del q4-1 q4-more)")" --tenant a
need committed "alice deleting q4-1 and q4-more"
as "$WRITER_b" 0 apply -f "$(put_json q4-clean-b "$(q4del q4-b1 q4-b2 q4-b3)")" --tenant b
need committed "bob deleting q4-b1 to q4-b3"

#!/usr/bin/env bash
# PLAN.md, slice S4: three members of one store under load, each in its own network namespace
# on one machine, through six faults in turn and then a start of every member:
#
#   1. the leader killed with kill -9 five times, each started again;
#   1b. a follower killed while the others write, started, and made to lead (the leader and the
#      other follower killed, the other started a second later; up to three tries): its first
#      stamps must not go back, or every member halts;
#   2. the leader cut off from the other two (an nftables table in its namespace drops what it
#      sends to them and what they send it): the other two elect a leader, the cut leader does
#      not answer a read through the check, and at the heal it follows;
#   3. a follower cut off for longer than an election takes, then healed: the leader and the term
#      are the same after the heal (pre-vote: the cut follower did not raise the term);
#   4. a follower killed and kept down until the leader's log floor has passed the follower's last
#      entry, then started: it must catch up through a snapshot sent to it (installed >= 1);
#   4b. the same three times under load, the follower started with NG_PAUSE at one of the
#      install's three points in turn (install-file: the received snapshot written, before the
#      log's floor; install-floor: the floor written, before the database is replaced;
#      install-replaced: the database replaced, before the older snapshots are sorted), killed
#      with kill -9 once it says it paused, its folder read, and started with no pause: it must
#      come to the leader's digest. The line says what the folder held at the kill (the
#      snapshots, the received mark, the log's head and segments, the database's applied index)
#      and what the start did with it;
#   4c. the same follower paused at install-file, asked for a snapshot of its own there, and let
#      go on: it must keep the received one, install it and come to the leader's digest; then,
#      killed, its log, which the install started again, is verified, and a rebuild from its
#      snapshot and that log must give the digest it served;
#   5. a follower killed, its folder removed, and started with nothing under its old id: it must
#      apply nothing, since openraft refuses a log that went back (a voter that lost its log can
#      lose a committed entry if it votes again), while the other two go on;
#   6. a voter replaced: member 4 starts empty beside step 5's member, is added as a learner (a
#      snapshot into an empty log), the voters are replaced with it in that member's place, and
#      that member is stopped;
#   7. once their digests are equal, every voter killed and started again, and more writes: the
#      members that took a snapshot from another start from the log the install left.
#
# The load client spreads its clients over the members and sends a write that had no definite
# answer (421 from a member that does not lead, 503, 504, or no answer) to the next member under
# the same request ID. At the end, once no write is running, every voter's live digest must be
# the same at the same index; the voters are stopped cleanly and the rebuilt check runs against
# one of them: every acknowledged write in the state at the index it was acknowledged at, none
# applied twice. The last line says PASS or FAIL.
#
# The break is ngstore built with --features break-ack-local: the leader answers a write once its
# own log has synced it. In step 2 the cut leader then acknowledges writes no other member holds,
# which are gone after the heal, and the check fails.
#
# Step 4b's break is ngstore built with --features break-install-order: the install replaces the
# database before it writes the log's floor. Killed at install-replaced, the member holds a
# database ahead of its log, its start refuses it, and the step fails.
#
# Namespaces (the default): needs root, ip (iproute2), nft, curl, timeout, awk and od. It makes
# the namespaces PREFIX0 (a bridge, and where the load client and curl run) and PREFIX1 to
# PREFIX3 (one member each), joined by veth links, all inside those namespaces; it removes them
# at the end and before it starts. Nothing else on the machine is changed. Member N listens at
# SUBNET.N, HTTP on port 8000+ID and raft on 7000+ID.
#
# Addresses (--hosts A,B,C): three machines, for slice S5. WRITTEN AND NOT RUN: no run of this
# mode has been made, and it needs one before any line of it is believed. A, B and C are each an
# IPv4 address the other two reach, and an ssh destination that runs `sudo -n` without a
# password; NG_SSH in the environment is the ssh command, split on spaces (default "ssh"). The
# script runs on a fourth machine, which runs the load client and curl, keeps the
# acknowledgement files and runs the end's check; it needs curl, timeout, awk, od and ssh. Each
# of the three needs nft, and ngstore at the same path as --ngstore here; DIR on each holds its
# members' folders and logs, and is removed first. Member N runs on the Nth address, member 4
# beside the member it replaces, at that address, HTTP on port 8000+ID and raft on 7000+ID. The
# places that differ: on, the cut and the heal (nft over ssh), launch, alive and kill9 (the
# process on the machine, by its id), the member's log and folder (read over ssh), and the end's
# check (the leader's state database copied here first). DIR must hold no space.
#
# NG_PAUSE for a member: PAUSE_ID=N PAUSE=POINT in the environment starts member N with
# NG_PAUSE=POINT each time (the install's points are install-file, install-floor and
# install-replaced), for a run by hand; only step 4b uses the switch itself.
#
# Usage: fault-three.sh --data DIR [--clients 16] [--seconds 3] [--prefix ngft] [--subnet 10.231.7]
#            [--ngstore PATH] [--loadgen PATH] [--hosts A,B,C]
# NGSTORE and LOADGEN in the environment stand for --ngstore and --loadgen. DIR is removed first.
set -uo pipefail

usage() {
    echo "usage: fault-three.sh --data DIR [--clients N] [--seconds S] [--prefix P] [--subnet A.B.C] [--ngstore PATH] [--loadgen PATH] [--hosts A,B,C]" >&2
    echo "FAIL"
    exit 2
}

CLIENTS=16
EACH=3
PFX=ngft
SUBNET=10.231.7
DATA=""
HOSTS=""
NGSTORE=${NGSTORE:-}
LOADGEN=${LOADGEN:-}
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
        --clients) CLIENTS=$2 ;;
        --seconds) EACH=$2 ;;
        --prefix) PFX=$2 ;;
        --subnet) SUBNET=$2 ;;
        --data) DATA=$2 ;;
        --ngstore) NGSTORE=$2 ;;
        --loadgen) LOADGEN=$2 ;;
        --hosts) HOSTS=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$DATA" ] || usage

fail() {
    echo "fault-three: $*"
    echo "FAIL"
    exit 1
}
say() { echo "fault-three: $*"; }

[ "${#PFX}" -le 10 ] || fail "--prefix is at most 10 characters (an interface name is at most 15)"
case $DATA in *' '*) fail "DIR must hold no space" ;; esac
declare -A H
if [ -n "$HOSTS" ]; then
    MODE=hosts
    IFS=, read -r h1 h2 h3 extra <<<"$HOSTS"
    [ -n "${h3:-}" ] && [ -z "${extra:-}" ] || fail "--hosts takes three addresses, A,B,C"
    H[1]=$h1
    H[2]=$h2
    H[3]=$h3
    read -ra SSH <<<"${NG_SSH:-ssh}"
    need="curl timeout awk od ${SSH[0]}"
else
    MODE=namespaces
    [ "$(id -u)" = 0 ] || fail "namespaces need root"
    need="ip nft curl timeout awk od"
fi
for tool in $need; do
    command -v "$tool" >/dev/null 2>&1 || { echo "fault-three: $tool not found"; echo "FAIL"; exit 2; }
done
[ -x "$NGSTORE" ] || { echo "fault-three: ngstore not found at '$NGSTORE' (--ngstore or NGSTORE)"; echo "FAIL"; exit 2; }
[ -x "$LOADGEN" ] || { echo "fault-three: loadgen not found at '$LOADGEN' (--loadgen or LOADGEN)"; echo "FAIL"; exit 2; }

hex16() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }
if [ "$MODE" = hosts ]; then HUB=(); else HUB=(ip netns exec "${PFX}0"); fi

# hsh N SNIPPET: runs a one-line shell snippet as root at place N: over ssh on the Nth machine,
# or here, where every namespace shares the files. rsh ID SNIPPET: at member ID's place.
hsh() {
    if [ "$MODE" = hosts ]; then
        "${SSH[@]}" -n "${H[$1]}" "sudo -n bash -c $(printf %q "$2")"
    else
        bash -c "$2"
    fi
}
rsh() { hsh "${WHERE[$1]}" "$2"; }
# addr_of N: the address of place N.
addr_of() { if [ "$MODE" = hosts ]; then echo "${H[$1]#*@}"; else echo "$SUBNET.$1"; fi; }
# mlog ID: member ID's log.
mlog() { if [ "$MODE" = hosts ]; then rsh "$1" "cat $DATA/m$1.log"; else cat "$DATA/m$1.log"; fi; }
# alive ID: whether member ID's process runs.
alive() {
    [ -n "${PID[$1]:-}" ] || return 1
    if [ "$MODE" = hosts ]; then rsh "$1" "kill -0 ${PID[$1]}" 2>/dev/null; else kill -0 "${PID[$1]}" 2>/dev/null; fi
}

# ---- the places: namespace N (1 to 3), its address, what runs there ----
net_down() {
    local n
    if [ "$MODE" = hosts ]; then
        # A member of an earlier run on DIR, and a cut left by one ([r] so pkill does not match
        # the shell that runs it).
        for n in 1 2 3; do
            hsh "$n" "pkill -9 -f '[r]un --dir $DATA/m'; nft delete table inet ${PFX}cut 2>/dev/null; true"
        done
        return 0
    fi
    for n in 0 1 2 3; do
        # Whatever still runs in a namespace would outlive it, so it is killed first.
        ip netns pids "$PFX$n" 2>/dev/null | xargs -r kill -9 2>/dev/null
        ip netns del "$PFX$n" 2>/dev/null
    done
    return 0
}
net_up() {
    local n
    net_down
    if [ "$MODE" = hosts ]; then
        for n in 1 2 3; do
            hsh "$n" "command -v nft >/dev/null && test -x $NGSTORE && rm -rf $DATA && mkdir -p $DATA" ||
                fail "machine $n (${H[$n]}): no ssh with sudo -n, no nft, no ngstore at $NGSTORE, or DIR not made"
        done
        return 0
    fi
    ip netns add "${PFX}0" || fail "cannot make namespace ${PFX}0"
    "${HUB[@]}" ip link set lo up
    "${HUB[@]}" ip link add "${PFX}br" type bridge || fail "cannot make the bridge"
    "${HUB[@]}" ip addr add "$SUBNET.254/24" dev "${PFX}br"
    "${HUB[@]}" ip link set "${PFX}br" up
    for n in 1 2 3; do
        ip netns add "$PFX$n" || fail "cannot make namespace $PFX$n"
        ip link add "$PFX${n}h" type veth peer name "$PFX${n}m" || fail "cannot make the link of $PFX$n"
        ip link set "$PFX${n}h" netns "${PFX}0"
        ip link set "$PFX${n}m" netns "$PFX$n"
        "${HUB[@]}" ip link set "$PFX${n}h" master "${PFX}br" up
        ip netns exec "$PFX$n" ip addr add "$SUBNET.$n/24" dev "$PFX${n}m"
        ip netns exec "$PFX$n" ip link set "$PFX${n}m" up
        ip netns exec "$PFX$n" ip link set lo up
    done
}
# on N CMD...: runs CMD at place N, its standard input passed on.
on() {
    local n=$1
    shift
    if [ "$MODE" = hosts ]; then
        "${SSH[@]}" "${H[$n]}" "sudo -n $(printf '%q ' "$@")"
    else
        ip netns exec "$PFX$n" "$@"
    fi
}
# cut_off N: drops what place N sends to the other members' addresses and what it gets from them.
# The hub (the load client) still reaches it.
cut_off() {
    local n=$1 others="" j
    for j in 1 2 3; do [ "$j" != "$n" ] && others="$others${others:+, }$(addr_of "$j")"; done
    on "$n" nft -f - <<EOF || fail "the cut of $n could not be made"
table inet ${PFX}cut {
  chain in { type filter hook input priority 0; policy accept; ip saddr { $others } drop; }
  chain out { type filter hook output priority 0; policy accept; ip daddr { $others } drop; }
}
EOF
}
heal() { on "$1" nft delete table inet "${PFX}cut" 2>/dev/null; return 0; }
dir_of() { echo "$DATA/m$1"; }

# ---- members, by node id; WHERE[id] is the namespace each runs in ----
declare -A PID WHERE
STORE=$(hex16)
ACTOR=$(hex16)
TENANT=$(hex16)
KIND=$(hex16)
ROUND=0
KILLS=0
VOTERS="1 2 3"
http_of() { echo "$(addr_of "${WHERE[$1]}"):$((8000 + $1))"; }
raft_of() { echo "$(addr_of "${WHERE[$1]}"):$((7000 + $1))"; }
url_of() { echo "http://$(http_of "$1")"; }

# launch ID [flags]: starts member ID in namespace WHERE[ID] on its folder. PAUSE_NOW=POINT
# before the call starts it with NG_PAUSE=POINT this once (steps 4b and 4c); a paused member goes
# on once the file DIR/go exists at its place.
launch() {
    local id=$1 pause=${PAUSE_NOW:-}
    shift
    [ -z "$pause" ] && [ "${PAUSE_ID:-}" = "$id" ] && pause=${PAUSE:-}
    if [ "$MODE" = hosts ]; then
        # Started in the background on its machine, its output to its log there; sh prints the
        # process id, and nohup and env exec, so it is ngstore's.
        local cmd
        cmd="cd / && nohup env NG_PAUSE_GO=$DATA/go ${pause:+NG_PAUSE=$pause} $(printf '%q ' "$NGSTORE" run --dir "$(dir_of "$id")" --id "$id" \
            --listen "$(http_of "$id")" --raft "$(raft_of "$id")" --store "$STORE" "$@")>>$DATA/m$id.log 2>&1 </dev/null & echo \$!"
        PID[$id]=$(rsh "$id" "$cmd")
        [ -n "${PID[$id]}" ] || fail "member $id was not started on machine ${WHERE[$id]}"
        return 0
    fi
    # Not through on(): a function sent to the background runs in a subshell, and $! would be
    # that subshell. ip netns exec and env both exec, so here $! is ngstore's process.
    ip netns exec "$PFX${WHERE[$id]}" env NG_PAUSE_GO="$DATA/go" ${pause:+NG_PAUSE=$pause} "$NGSTORE" run --dir "$(dir_of "$id")" --id "$id" \
        --listen "$(http_of "$id")" --raft "$(raft_of "$id")" --store "$STORE" "$@" >>"$DATA/m$id.log" 2>&1 &
    PID[$id]=$!
}
# ready ID: waits up to 240 s until member ID serves its status and has not halted. A member's
# own "ready" is true on the leader only, so it is not used here.
ready() {
    local id=$1 n=0 st
    while :; do
        st=$("${HUB[@]}" curl -s -m 3 "$(url_of "$id")/status")
        if [ -n "$st" ]; then
            printf '%s' "$st" | grep -q '"halted":null' && return 0
            fail "member $id halted: $st"
        fi
        alive "$id" || fail "member $id ended at its start; see $DATA/m$id.log: $(mlog "$id" | tail -n 3)"
        [ "$n" -ge 2400 ] && fail "member $id did not serve its status 240 s after a start"
        sleep 0.1
        n=$((n + 1))
    done
}
kill9() {
    local id=$1
    [ -n "${PID[$id]:-}" ] || return 0
    if [ "$MODE" = hosts ]; then
        local n=0
        rsh "$id" "kill -9 ${PID[$id]}" 2>/dev/null
        while alive "$id"; do
            [ "$n" -ge 50 ] && fail "member $id did not end 10 s after kill -9"
            sleep 0.2
            n=$((n + 1))
        done
    else
        kill -9 "${PID[$id]}" 2>/dev/null
        wait "${PID[$id]}" 2>/dev/null
    fi
    PID[$id]=""
    KILLS=$((KILLS + 1))
}
stop_clean() {
    local id=$1 out n=0
    out=$(timeout 150 "${HUB[@]}" "$LOADGEN" stop --url "$(url_of "$id")" 2>&1) || fail "the clean stop of member $id failed: $out"
    while alive "$id"; do
        [ "$n" -ge 300 ] && fail "member $id did not end after its clean stop"
        sleep 0.1
        n=$((n + 1))
    done
    [ "$MODE" = hosts ] || wait "${PID[$id]}" 2>/dev/null
    PID[$id]=""
}
cleanup() {
    local id
    [ -n "${LPID:-}" ] && kill "$LPID" 2>/dev/null
    for id in "${!PID[@]}"; do
        [ -n "${PID[$id]}" ] || continue
        if [ "$MODE" = hosts ]; then rsh "$id" "kill -9 ${PID[$id]}" 2>/dev/null; else kill -9 "${PID[$id]}" 2>/dev/null; fi
    done
    wait 2>/dev/null
    net_down
}
trap cleanup EXIT

# field ID NAME: a scalar field of member ID's status, quotes removed; empty when it does not answer.
field() {
    "${HUB[@]}" curl -s -m 3 "$(url_of "$1")/status" | grep -o "\"$2\":[^,}]*" | head -n 1 | cut -d: -f2- | tr -d '"'
}
voters_of() { "${HUB[@]}" curl -s -m 3 "$(url_of "$1")/status" | grep -o '"voters":\[[^]]*\]' | sed 's/.*\[\(.*\)\]/\1/'; }
# leader IDS...: the member among IDS that says it leads, once one does and the others agree.
leader() {
    local id
    for id in "$@"; do
        [ -n "${PID[$id]:-}" ] || continue
        if [ "$(field "$id" state)" = leader ]; then
            echo "$id"
            return 0
        fi
    done
    return 1
}
# wait_leader IDS...: as leader, waiting up to 30 s. Run in $(...), so it returns 1 and the
# caller fails.
wait_leader() {
    local n=0 l
    until l=$(leader "$@"); do
        [ "$n" -ge 150 ] && return 1
        sleep 0.2
        n=$((n + 1))
    done
    echo "$l"
}
followers_of() { local l=$1 id; shift; for id in "$@"; do [ "$id" != "$l" ] && echo "$id"; done; }
# caught_up ID WANT: waits up to 120 s until member ID has applied index WANT.
caught_up() {
    local id=$1 want=$2 n=0 a
    while :; do
        a=$(field "$id" applied)
        [ -n "$a" ] && [ "$a" != null ] && [ "$a" -ge "$want" ] && return 0
        [ "$n" -ge 1200 ] && fail "member $id has not applied $want in 120 s (applied ${a:-?})"
        sleep 0.1
        n=$((n + 1))
    done
}

# ---- load ----
urls() { local id u=""; for id in $VOTERS; do u="$u${u:+,}$(url_of "$id")"; done; echo "$u"; }
start_load() {
    ROUND=$((ROUND + 1))
    "${HUB[@]}" "$LOADGEN" run --url "$(urls)" --clients "$CLIENTS" --duration "${1}s" --grace 60s \
        --out "$DATA/acks/round-$ROUND.txt" --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND" \
        >"$DATA/acks/round-$ROUND.out" 2>&1 &
    LPID=$!
}
end_load() {
    local st
    wait "$LPID"
    st=$?
    LPID=""
    [ "$st" -eq 0 ] || fail "round $ROUND: the load client ended $st: $(tail -n 3 "$DATA/acks/round-$ROUND.out")"
}
acks_of() { grep -o 'acknowledged=[0-9]* unknown=[0-9]* failed=[0-9]*' "$DATA/acks/round-$ROUND.out"; }
rand_pause() { awk -v s="$RANDOM" 'BEGIN { srand(s); printf "%.2f", 0.3 + rand() * 1.7 }'; }

# same_digests WHAT: waits up to 30 s until every voter serves the same digest at the same index.
same_digests() {
    local n=0 ds id
    while :; do
        ds=""
        for id in $VOTERS; do ds="$ds$(timeout 30 "${HUB[@]}" "$LOADGEN" digest --url "$(url_of "$id")" 2>/dev/null)"$'\n'; done
        [ "$(printf '%s' "$ds" | sort -u | grep -c .)" = 1 ] && break
        [ "$n" -ge 60 ] && { printf '%s' "$ds" | sed 's/^/fault-three: digest /'; fail "$1: the voters' digests are not equal 30 s after the load"; }
        sleep 0.5
        n=$((n + 1))
    done
    say "$1: every voter: $(printf '%s' "$ds" | head -n 1)"
}

# push_floor F WHAT: kills follower F of leader L and writes, a snapshot on the leader after each
# round, until the leader's log floor has passed F's last entry. Sets FL and floor.
push_floor() {
    local f=$1 tries=0
    FL=$(field "$f" last_log)
    case $FL in '' | *[!0-9]*) fail "$2: member $f does not say where its log ends: '$FL'" ;; esac
    kill9 "$f"
    while :; do
        floor=$(field "$L" floor)
        [ -n "$floor" ] && [ "$floor" != null ] && [ "$floor" -gt "$FL" ] && return 0
        [ "$tries" -ge 30 ] && fail "$2: the leader's floor has not passed $FL after 30 rounds (floor ${floor:-?})"
        start_load "$EACH"
        end_load
        "${HUB[@]}" curl -s -m 60 -X POST "$(url_of "$L")/snapshot" >/dev/null
        tries=$((tries + 1))
    done
}

# Read as root at the member's place while it is down, changing nothing in its folder:
# snaps_of ID: its whole snapshots, INDEX-TERM each, "+received" when the received mark is there.
snaps_of() {
    rsh "$1" "d=$(dir_of "$1")/snap; "'out=; for s in "$d"/*.sum; do [ -e "$s" ] || continue; n=$(basename "$s" .sum); [ -e "$d/$n.db" ] || continue; out="$out${out:+ }$n"; [ -e "$d/$n.received" ] && out="$out+received"; done; echo "${out:-none}"'
}
# head_of ID: the first and last segment its log's head names.
head_of() { rsh "$1" "grep -o 'first=[0-9]* last=[0-9]*' $(dir_of "$1")/log/head 2>/dev/null || echo none"; }
# segs_of ID: the numbers of the segments in its log folder.
segs_of() {
    rsh "$1" "find $(dir_of "$1")/log -maxdepth 1 -name '*.seg' -printf '%f\n'"' | sed "s/\.seg\$//; s/^0*\([0-9]\)/\1/" | sort -n | paste -sd, -'
}
# db_index_of ID: its state database's applied index, read from a copy of the database and its
# write-ahead log, so that nothing in the folder is opened.
db_index_of() {
    local d p
    d=$(dir_of "$1")
    p="$DATA/peek$1"
    rsh "$1" "rm -rf $p; mkdir -p $p; if cp $d/state.db $p/state.db 2>/dev/null; then [ -e $d/state.db-wal ] && cp $d/state.db-wal $p/; $NGSTORE digest --db $p/state.db 2>/dev/null | grep -o 'index=[0-9]*' | cut -d= -f2 | grep . || echo unreadable; else echo none; fi; rm -rf $p"
}

# ---- the run ----
rm -rf "$DATA"
mkdir -p "$DATA/acks" || { echo "fault-three: cannot make $DATA"; echo "FAIL"; exit 2; }
net_up
if [ "$MODE" = hosts ]; then say "store $STORE; machines ${H[1]} ${H[2]} ${H[3]}"; else say "store $STORE; namespaces ${PFX}0 to ${PFX}3"; fi
for id in 1 2 3; do WHERE[$id]=$id; done
launch 1 --init "1=$(raft_of 1),2=$(raft_of 2),3=$(raft_of 3)"
launch 2
launch 3
for id in 1 2 3; do ready "$id"; done
L=$(wait_leader 1 2 3) || fail "no leader among 1 2 3 in 30 s"
say "made the store with voters 1 2 3; leader $L"
start_load "$EACH"
end_load
say "round $ROUND: no fault; $(acks_of)"

# 1. The leader killed five times.
for k in 1 2 3 4 5; do
    L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
    start_load "$EACH"
    p=$(rand_pause)
    sleep "$p"
    kill9 "$L"
    sleep 0.5
    launch "$L"
    ready "$L"
    end_load
    say "1.$k round $ROUND: leader $L killed after ${p}s and started; $(acks_of); leader now $(wait_leader $VOTERS || echo none)"
done

# 1b. A member that started while another led comes to lead. Its clock goes on from the newest
# stamp its log held at its start, so it is behind the stamps written while it was down; as
# leader it must stamp after every entry its log holds, or every member halts on "the stamp goes
# back". It is behind by its time down, so it is kept down for three rounds' time, and each try
# writes a round just before it, so that the newest stamp is younger than that. To make it lead:
# the leader and the other follower are killed, it stands alone for a second, and the other is
# started, which most often grants it its vote before its own election timer runs out. Up to
# three tries.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$(followers_of "$L" $VOTERS | head -n 1)
kill9 "$F"
start_load $((EACH * 3))
end_load
launch "$F"
ready "$F"
caught_up "$F" "$(field "$L" last_log)"
led=""
for try in 1 2 3; do
    L=$(wait_leader $VOTERS) || fail "1b: no leader among $VOTERS in 30 s"
    if [ "$L" = "$F" ]; then
        led=$try
        break
    fi
    O=$(followers_of "$L" $VOTERS | grep -vx "$F")
    start_load "$EACH"
    end_load
    kill9 "$L"
    kill9 "$O"
    sleep 1
    launch "$O"
    ready "$O"
    N=$(wait_leader "$F" "$O") || fail "1b: no leader among $F and $O in 30 s"
    if [ "$N" = "$F" ]; then
        led=$try
        break
    fi
    launch "$L"
    ready "$L"
done
[ -n "$led" ] || fail "1b: member $F did not come to lead in 3 tries"
# It stamps now, while the member killed last is still down.
start_load "$EACH"
wait "$LPID"
st=$?
LPID=""
for id in $VOTERS; do
    [ -n "${PID[$id]:-}" ] || continue
    h=$(field "$id" halted)
    [ "$h" = null ] || fail "1b: member $id halted after member $F came to lead: ${h:-no status; its log: $(mlog "$id" | tail -n 1)}"
done
[ "$st" -eq 0 ] || fail "1b round $ROUND: the load client ended $st: $(tail -n 3 "$DATA/acks/round-$ROUND.out")"
for id in $VOTERS; do
    if [ -z "${PID[$id]:-}" ]; then
        launch "$id"
        ready "$id"
    fi
done
say "1b round $ROUND: member $F, started while $L led, came to lead at try $led and stamped; no member halted; $(acks_of)"

# 2. The leader cut off.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
start_load $((EACH * 2))
sleep 1
cut_off "$L"
n=0
# shellcheck disable=SC2046 # the ids are split on purpose
until N=$(leader $(followers_of "$L" $VOTERS)); do
    [ "$n" -ge 100 ] && fail "2: no new leader among the others 20 s after leader $L was cut off"
    sleep 0.2
    n=$((n + 1))
done
code=$("${HUB[@]}" curl -s -o /dev/null -w '%{http_code}' -m 8 "$(url_of "$L")/latest")
[ "$code" = 200 ] && fail "2: the cut leader $L answered a read through the check"
end_load
heal "$L"
sleep 2
# shellcheck disable=SC2046 # the ids are split on purpose
[ "$(field "$L" state)" = leader ] && [ -n "$(leader $(followers_of "$L" $VOTERS))" ] && fail "2: two members say they lead after the heal"
say "2 round $ROUND: leader $L cut off; $N leads; the cut leader's read answered $code; $(acks_of); after the heal $L is $(field "$L" state)"

# 3. A follower cut off, and no election at the heal.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$(followers_of "$L" $VOTERS | head -n 1)
T=$(field "$L" term)
start_load $((EACH * 3))
sleep 0.5
cut_off "$F"
sleep 4
heal "$F"
end_load
sleep 1
[ "$(leader $VOTERS)" = "$L" ] || fail "3: the leader changed at the heal of follower $F ($L before, $(leader $VOTERS) after)"
[ "$(field "$L" term)" = "$T" ] || fail "3: the term changed at the heal of follower $F ($T before, $(field "$L" term) after)"
say "3 round $ROUND: follower $F cut off for 4 s and healed; leader $L and term $T unchanged; $(acks_of)"

# 4. A member down past the floor.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$(followers_of "$L" $VOTERS | head -n 1)
push_floor "$F" 4
WANT=$(field "$L" last_log)
start_load "$EACH"
launch "$F"
ready "$F"
caught_up "$F" "$WANT"
end_load
inst=$(field "$F" installed)
[ "${inst:-0}" -ge 1 ] || fail "4: member $F caught up past the floor with no snapshot installed"
say "4 round $ROUND: follower $F down at $FL until the leader's floor passed it ($floor); caught up to $WANT with $inst snapshot(s) installed; $(acks_of)"

# 4b. A follower killed during a snapshot install, at each of the install's three points, under
# load, and started again with no pause. The install writes the received snapshot (its copy, a
# received mark, its sum), then the log's floor (a new segment after the snapshot's entry, which
# the head names alone), then replaces the database. Before each kill the line says what the
# folder held, so it shows the kill landed at that point; after, what the start did with it. The
# member must come to the leader's digest.
# paused_at ID POINT LINES WHAT: waits up to 60 s until member ID says it paused at POINT, in its
# log after its first LINES lines.
paused_at() {
    local n=0
    until mlog "$1" | tail -n +"$(($3 + 1))" | grep -q "ng-member: paused at $2"; do
        alive "$1" || fail "$4: member $1 ended before it paused: $(mlog "$1" | tail -n 3)"
        [ "$n" -ge 300 ] && fail "$4: member $1 did not reach $2 in 60 s"
        sleep 0.2
        n=$((n + 1))
    done
}
k=0
for point in install-file install-floor install-replaced; do
    k=$((k + 1))
    L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
    F=$(followers_of "$L" $VOTERS | sed -n "$(( (k + 1) % 2 + 1 ))p")
    push_floor "$F" "4b $point"
    h0=$(head_of "$F")
    s0=$(snaps_of "$F")
    n0=$(mlog "$F" | wc -l)
    start_load $((EACH * 3))
    PAUSE_NOW=$point launch "$F"
    paused_at "$F" "$point" "$n0" "4b $point"
    kill9 "$F"
    h1=$(head_of "$F")
    s1=$(snaps_of "$F")
    g1=$(segs_of "$F")
    d1=$(db_index_of "$F")
    # The received snapshot: the one marked received.
    r=$(printf '%s\n' $s1 | grep '+received$' | head -n 1 | sed 's/+received$//')
    [ -n "$r" ] || fail "4b $point: no received snapshot in member $F's folder at the kill (snapshots $s1)"
    ri=${r%-*}
    # Each point's own write is there; the order of the writes is not asserted, so that the
    # break (the floor after the replace) is met by the start, not here.
    case $point in
        install-file)
            [ "$h1" = "$h0" ] || fail "4b $point: the log's head changed before the floor ($h0, then $h1)"
            [ "$d1" != unreadable ] && [ "$d1" != none ] && [ "$d1" -lt "$ri" ] || fail "4b $point: the database is at $d1, not below snapshot $r"
            ;;
        install-floor)
            [ "$h1" != "$h0" ] || fail "4b $point: the log's head is unchanged ($h1) at the floor"
            ;;
        install-replaced)
            [ "$d1" = "$ri" ] || fail "4b $point: the database is at $d1, not at snapshot $r"
            ;;
    esac
    held="snapshots $s1 (before: $s0); the log's head $h1 (before: $h0), segment files in the log folder: $g1; the database applied through $d1"
    n1=$(mlog "$F" | wc -l)
    launch "$F"
    ready "$F"
    WANT=$(field "$L" last_log)
    caught_up "$F" "$WANT"
    end_load
    st=$(mlog "$F" | tail -n +"$((n1 + 1))" | grep 'ngstore: start:' | tail -n 1 | sed 's/^ngstore: start: //')
    same_digests "4b $point"
    say "4b $point round $ROUND: follower $F down at $FL past the leader's floor ($floor), started paused at $point and killed there; it held: $held; started again: $st; caught up to $WANT, $(field "$F" installed) snapshot(s) installed since; $(acks_of)"
done

# 4c. A snapshot of the member's own, made between the receipt of the leader's and its install.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$(followers_of "$L" $VOTERS | head -n 1)
push_floor "$F" 4c
n0=$(mlog "$F" | wc -l)
PAUSE_NOW=install-file launch "$F"
paused_at "$F" install-file "$n0" 4c
"${HUB[@]}" curl -s -m 60 -X POST "$(url_of "$F")/snapshot" >/dev/null
n=0
until [ "$(field "$F" snapshots)" = 1 ]; do
    [ "$n" -ge 150 ] && fail "4c: member $F made no snapshot of its own in 30 s: $(mlog "$F" | tail -n 3)"
    sleep 0.2
    n=$((n + 1))
done
own=$(field "$F" snapshot)
held=$(snaps_of "$F")
rsh "$F" "touch $DATA/go"
WANT=$(field "$L" last_log)
n=0
until [ "$(field "$F" installed)" = 1 ]; do
    alive "$F" || fail "4c: member $F ended at the install: $(mlog "$F" | grep -v 'went on' | tail -n 3)"
    [ "$n" -ge 300 ] && fail "4c: member $F installed nothing in 60 s: $(mlog "$F" | tail -n 3)"
    sleep 0.2
    n=$((n + 1))
done
rsh "$F" "rm -f $DATA/go"
caught_up "$F" "$WANT"
start_load "$EACH"
end_load
same_digests 4c
say "4c round $ROUND: follower $F made its own snapshot $own with the leader's received and not installed (snapshots $held); it installed the leader's; $(acks_of)"
live=$(timeout 30 "${HUB[@]}" "$LOADGEN" digest --url "$(url_of "$F")") || fail "4c: member $F's digest could not be read"
kill9 "$F"
out=$(rsh "$F" "$NGSTORE verify --dir $(dir_of "$F") 2>&1") || fail "4c: verify: $out"
printf '%s' "$out" | grep -q ' first=0 ' && fail "4c: the log starts at 0, so the install did not start it again: $out"
say "4c: $out"
d="$DATA/rebuilt$F.db"
out=$(rsh "$F" "rm -f $d; $NGSTORE rebuild --dir $(dir_of "$F") --out $d --through $(printf '%s' "$live" | sed 's/^index=\([0-9]*\).*/\1/') 2>&1") || fail "4c: $out"
printf '%s' "$out" | grep -q ' from=snapshot-' || fail "4c: the rebuild does not say which snapshot it began from: $out"
say "4c: $out"
want=$(rsh "$F" "$NGSTORE digest --db $d 2>&1; rm -f $d")
[ "$live" = "$want" ] || fail "4c: member $F served $live, and its rebuild is $want"
launch "$F"
ready "$F"

# 5. A member with an empty folder under its old id. It is not caught up: openraft keeps the
# leader's record of what the member held (Config::allow_log_reversion is off), since a voter
# that lost its log and votes again can lose a committed entry (openraft's FAQ, "Can I wipe out
# the data of ONE node"). The other two go on taking writes. The safe form is step 6, which
# replaces this member under a new id. The member must say so itself, in its status and its log.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$(followers_of "$L" $VOTERS | tail -n 1)
start_load $((EACH * 2))
sleep 0.5
kill9 "$F"
rsh "$F" "rm -rf $(dir_of "$F")"
launch "$F"
ready "$F"
end_load
a=$(field "$F" applied)
[ -z "$a" ] || [ "$a" = null ] || fail "5: member $F, started with an empty folder under its old id, applied $a: the leader took a log that went back"
n=0
until why=$(field "$F" refused); [ -n "$why" ] && [ "$why" != null ]; do
    [ "$n" -ge 50 ] && fail "5: member $F, which the leader sends nothing, does not say why"
    sleep 0.2
    n=$((n + 1))
done
say "5: member $F says: $(mlog "$F" | grep -o 'refused by the leader: .*' | tail -n 1)"
say "5 round $ROUND: follower $F started with an empty folder under its old id; applied ${a:-null} after the round, while the others took $(acks_of)"
WIPED=$F

# 6. A voter replaced: member 4 in the place of step 5's member, which lost its folder.
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
F=$WIPED
[ "$F" = "$L" ] && fail "6: member $F, which lost its folder, leads"
WHERE[4]=${WHERE[$F]}
launch 4
ready 4
start_load $((EACH * 2))
out=$("${HUB[@]}" curl -s -m 120 -X POST "$(url_of "$L")/add-learner?id=4&addr=$(raft_of 4)")
printf '%s' "$out" | grep -q '"learner":4' || fail "6: the learner was not added: $out"
NEW=$(for id in $VOTERS; do [ "$id" != "$F" ] && echo "$id"; done; echo 4)
NEW=$(echo $NEW | tr ' ' ',')
out=$("${HUB[@]}" curl -s -m 60 -X POST "$(url_of "$L")/replace-voters?ids=$NEW")
printf '%s' "$out" | grep -q '"voters"' || fail "6: the voters were not replaced: $out"
end_load
kill9 "$F"
VOTERS=$(echo "$NEW" | tr ',' ' ')
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
got=$(voters_of "$L")
[ "$got" = "$NEW" ] || fail "6: the leader's voters are $got, not $NEW"
say "6 round $ROUND: member 4 added as a learner and made a voter in $F's place; voters $got; $(acks_of)"

same_digests "after step 6"

# 7. Every voter killed and started again: a member that took a snapshot from another starts
# from its log as the install left it, and all of them take more writes.
for id in $VOTERS; do kill9 "$id"; done
for id in $VOTERS; do launch "$id"; done
for id in $VOTERS; do ready "$id"; done
L=$(wait_leader $VOTERS) || fail "7: no leader among $VOTERS in 30 s after they started again"
start_load "$EACH"
end_load
say "7 round $ROUND: every voter killed and started again; leader $L; $(acks_of)"

# ---- the end: digests equal on every voter, a clean stop of each, and the check ----
same_digests "at the end"
L=$(wait_leader $VOTERS) || fail "no leader among $VOTERS in 30 s"
for id in $VOTERS; do
    why=$(field "$id" refused)
    [ "$why" = null ] || fail "member $id, which holds every entry, says it is refused: $why"
done
for id in $(followers_of "$L" $VOTERS) "$L"; do stop_clean "$id"; done
for id in $VOTERS; do
    d=$(rsh "$id" "$NGSTORE digest --db $(dir_of "$id")/state.db 2>&1") || fail "member $id's digest after its stop: $d"
    say "member $id stopped: $d"
done
# The leader's database, read here: in place, or copied from its machine.
END_DB="$(dir_of "$L")/state.db"
if [ "$MODE" = hosts ]; then
    END_DB="$DATA/end-state.db"
    rsh "$L" "cat $(dir_of "$L")/state.db" >"$END_DB" || fail "the leader's database was not copied from machine ${WHERE[$L]}"
fi
"$NGSTORE" check --db "$END_DB" --actor "$ACTOR" --tenant "$TENANT" --unrecorded 0 \
    "$DATA"/acks/round-*.txt >"$DATA/check.txt" 2>&1
checked=$?
grep -E '^(LOST|TWICE|WRONG|COUNT|UNRECORDED)' "$DATA/check.txt" | head -n 10 | sed 's/^/fault-three: /'
summary=$(grep '^check:' "$DATA/check.txt" || tail -n 1 "$DATA/check.txt")
say "$summary"
acked=$(cat "$DATA"/acks/round-*.txt | grep -c '^A ')
lost=$(printf '%s\n' "$summary" | grep -o 'lost=[0-9]*' | cut -d= -f2)
twice=$(printf '%s\n' "$summary" | grep -o 'twice=[0-9]*' | cut -d= -f2)
line="mode=$MODE rounds=$ROUND kills=$KILLS acknowledged=$acked lost=${lost:-?} twice=${twice:-?} digests=equal voters=$(echo $VOTERS | tr ' ' ',')"
if [ "$checked" -eq 0 ]; then
    echo "PASS $line"
else
    echo "FAIL $line"
    exit 1
fi

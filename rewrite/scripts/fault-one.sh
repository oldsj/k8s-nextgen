#!/usr/bin/env bash
# PLAN.md, slices S1 to S3: one member under load, killed with kill -9 again and again; in the
# damage mode its files damaged between the kills; in the snapshot mode killed while it makes a
# snapshot and while it cuts the log; in the upgrade mode raised to the next release; in the power
# mode its machine powered off under load.
#
# kill: each round starts the load client for a few seconds of new writes, kills the member with
# kill -9 at a random moment, starts it again, and waits for the client, which retries every
# write under its request ID until the write has a definite answer. Beside the rounds, every
# tenth of a second, the sizes of the database and its write-ahead log and the log's index (its
# length, what is copied of it and its salt, in state.db-shm) are sampled, and whether a
# snapshot's copy has read the database since the log last restarted. The mode fails when the
# checkpointer said it failed, when the write-ahead log passed 16 MiB with the database still at
# two pages or less (the checkpointer copied nothing), when the database was away for more than ten
# samples in a row beside its log, when the log passed 64 MiB with no such
# copy, or when it passed 256 MiB with one (the applier waits past 48 MiB, and past 240 MiB for
# the copy too).
#
# damage: kill rounds until the log has at least three segments, then four steps, with kill
# rounds between them:
#   1. a byte flipped in the middle of the first segment: the start is refused, naming that
#      segment and an offset at or before the byte, and the folder is byte for byte as it was;
#      the byte is put back and the member starts;
#   2. the first half of a group appended after the last whole group of the last segment, as a
#      write torn by the kill leaves it: the start keeps those bytes in a file, cuts them and the
#      member starts;
#   3. after a clean stop, the last segment moved away: the start is refused, naming the segment
#      the log's head names and is absent, the folder is as it was, and once the segment is back
#      the member starts and trusts the database; then the same after kill -9;
#   4. the database's pages put back to a copy taken at an earlier clean stop, all but the page
#      that holds its applied index, under a later clean stop's marker: the member starts, and
#      its digest equals a rebuild from the log through the same index.
#
# snapshot: kill rounds until two snapshots are kept and a segment has moved to history, then:
#   1. at each of six pause points the member is started with NG_PAUSE naming it, asked for
#      snapshots under load until it stops there, and killed: after the copy (snapshot-copied),
#      after the rename (snapshot-renamed), after the sum (snapshot-summed), after the floor
#      record's sync (cut-floor-synced), after the head's write (cut-head-synced) and after a
#      segment's move (cut-moved); each start after it must serve;
#   2. the newest snapshot damaged: the older snapshot's pages under the newest's meta page, so
#      that only its sum tells them apart, and the member killed: the start must fall back to the
#      older snapshot and set the newest aside, and the live digest must equal a rebuild from the
#      log through the same index;
#   3. the start time after kill -9, with the snapshots and from the log alone (a copy of the
#      member folder with its history put back and no snapshot).
#
# upgrade (ADR 0020): release 1 is --ngstore and release 2 is --next, ngstore built with
# --features next-release.
#   1. release 1 makes the store at cluster version 1, writes until its log no longer starts at 0,
#      takes a snapshot, writes and is killed; release 2 starts from release 1's snapshot and the
#      log, and writes;
#   2. before the finalize, release 2 makes at least three snapshots and writes until its two
#      newest, and its floor, are past the whole segment release 1's snapshot needs; then release
#      1 starts again on what release 2 wrote, from its own snapshot, which release 2's status
#      named with the bytes kept for it, and serves the log's digest;
#   3. release 1 is given the finalize entry to version 2 under load: it halts at that entry with
#      P0506, and halts there again at its next start, nothing after it applied; release 2 goes
#      on through it, and after its next snapshots keeps nothing for a rollback;
#   4. release 1 is refused with P0506, the folder as it was: after release 2's clean stop, which
#      names the state database; after its kill -9; with no database, which names a snapshot; and
#      with no snapshot, which names the log's last entry. Release 2 then starts.
#
# starttime: load rounds with no kill until the store has applied --fill entries, then the start
# times of the snapshot mode's step 3.
#
# power: run on a machine with ssh to --host. The member and the load client run on that host,
# the client syncing its acknowledgements every 100 ms; mid-load --power-off CMD runs there with
# MEMBER_PID and LOADGEN_PID in its environment (the host may go away and come back); once ssh
# answers again the member is started and the same check runs there, against the
# acknowledgements that reached its disk; writes the client had in flight or had not synced may
# land with no line naming them, and up to 50 a client are allowed and counted (UNRECORDED). The
# break for it: the syncs taken out of ng-seglog. The local side needs bash, ssh, awk and sleep.
# --data, --ngstore and --loadgen are paths on the host, absolute or from its home folder. (power-start
# and power-finish are the halves run on the host.)
#
# After the last round every mode takes the live digest, kills the member, rebuilds a state
# database from the log and its history alone (a rebuild that used a snapshot fails), and passes
# only when:
#   - the live digest equals the rebuild's, at the same index;
#   - every acknowledged write is in the rebuilt state at the index it was acknowledged at;
#   - no write landed twice, and the tenant's Applied entries are exactly the objects made (in
#     the power mode, up to 50 a client more, counted).
# The last line says PASS or FAIL.
#
# Usage: fault-one.sh kill|damage|snapshot|upgrade|starttime|power --data DIR [--rounds N]
#            [--clients 32] [--port P] [--seconds 3] [--fill N] [--ngstore PATH] [--loadgen PATH]
#            [--next PATH]
#            [--host SSH_TARGET --power-off CMD [--after S] [--host-wait 600]]
# NGSTORE and LOADGEN in the environment stand for --ngstore and --loadgen. DIR is removed first.
# The port is the first free one from 27800 to 27899 unless --port names one. --rounds is the
# number of kill rounds (kill, default 20) or of kill rounds between two steps (damage, snapshot
# and upgrade, default 2).
set -uo pipefail

usage() {
    echo "usage: fault-one.sh kill|damage|snapshot|upgrade|starttime|power --data DIR [--rounds N] [--clients N] [--port P] [--seconds S] [--fill N] [--ngstore PATH] [--loadgen PATH] [--next PATH] [--host TARGET --power-off CMD [--after S] [--host-wait S]]" >&2
    echo "FAIL"
    exit 2
}

MODE=${1:-}
case "$MODE" in
    kill) ROUNDS=20 ;;
    damage | snapshot | upgrade | starttime | power | power-start | power-finish) ROUNDS=2 ;;
    *) usage ;;
esac
shift
CLIENTS=32
PORT=""
EACH=3
FILL=100000
DATA=""
HOST=""
POWER_OFF=""
AFTER=""
HOST_WAIT=600
NEXT=""
NGSTORE=${NGSTORE:-}
LOADGEN=${LOADGEN:-}
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
        --rounds) ROUNDS=$2 ;;
        --clients) CLIENTS=$2 ;;
        --port) PORT=$2 ;;
        --seconds) EACH=$2 ;;
        --fill) FILL=$2 ;;
        --data) DATA=$2 ;;
        --ngstore) NGSTORE=$2 ;;
        --loadgen) LOADGEN=$2 ;;
        --next) NEXT=$2 ;;
        --host) HOST=$2 ;;
        --power-off) POWER_OFF=$2 ;;
        --after) AFTER=$2 ;;
        --host-wait) HOST_WAIT=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$DATA" ] || usage

fail() {
    echo "fault-one: $*"
    echo "FAIL"
    exit 1
}

# ---- power: the local side, on bash 3.2 with ssh, awk and sleep ----
if [ "$MODE" = power ]; then
    [ -n "$HOST" ] && [ -n "$POWER_OFF" ] || usage
    [ -n "$NGSTORE" ] && [ -n "$LOADGEN" ] || fail "power needs --ngstore and --loadgen, paths on the host"
    [ "$EACH" = 3 ] && EACH=30
    SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=2 -o ServerAliveCountMax=3"
    q() { printf '%q' "$1"; }
    REMOTE_SH="$DATA.fault-one.sh"
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$HOST" "mkdir -p $(q "$(dirname "$DATA")") && cat > $(q "$REMOTE_SH")" <"$0" || fail "the script could not be copied to the host"
    ARGS="--data $(q "$DATA") --ngstore $(q "$NGSTORE") --loadgen $(q "$LOADGEN") --clients $CLIENTS --seconds $EACH"
    [ -n "$PORT" ] && ARGS="$ARGS --port $PORT"
    # shellcheck disable=SC2086
    started=$(ssh $SSH_OPTS "$HOST" "bash $(q "$REMOTE_SH") power-start $ARGS") || {
        printf '%s\n' "$started"
        fail "power-start failed on the host"
    }
    printf '%s\n' "$started" | grep '^fault-one:'
    MEMBER_PID=$(printf '%s\n' "$started" | awk -F= '/^MEMBER_PID=/ { print $2 }')
    LOADGEN_PID=$(printf '%s\n' "$started" | awk -F= '/^LOADGEN_PID=/ { print $2 }')
    BOOT=$(printf '%s\n' "$started" | awk -F= '/^BOOT=/ { print $2 }')
    [ -n "$MEMBER_PID" ] && [ -n "$LOADGEN_PID" ] && [ -n "$BOOT" ] || fail "power-start did not name the member, the client and the boot: $started"
    if [ -z "$AFTER" ]; then
        AFTER=$(awk -v s="$RANDOM" -v e="$EACH" 'BEGIN { srand(s); printf "%.1f", 3 + rand() * (e / 2) }')
    fi
    echo "fault-one: power: the command runs on the host after ${AFTER}s of load"
    sleep "$AFTER"
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$HOST" "MEMBER_PID=$MEMBER_PID LOADGEN_PID=$LOADGEN_PID; export MEMBER_PID LOADGEN_PID; $POWER_OFF" >/dev/null 2>&1 &
    CPID=$!
    n=0
    while kill -0 "$CPID" 2>/dev/null && [ "$n" -lt 40 ]; do
        sleep 0.5
        n=$((n + 1))
    done
    kill "$CPID" 2>/dev/null
    wait "$CPID" 2>/dev/null
    # Wait for the host: either a new boot, or the same boot with the member gone.
    waited=0
    RESTARTED=""
    while [ "$waited" -lt "$HOST_WAIT" ]; do
        # shellcheck disable=SC2086
        st=$(ssh $SSH_OPTS -o ConnectTimeout=5 "$HOST" "cat /proc/sys/kernel/random/boot_id; kill -0 $MEMBER_PID 2>/dev/null && echo alive || echo gone" 2>/dev/null)
        now_boot=$(printf '%s\n' "$st" | sed -n 1p)
        alive=$(printf '%s\n' "$st" | sed -n 2p)
        if [ -n "$now_boot" ] && [ "$now_boot" != "$BOOT" ]; then
            RESTARTED=yes
            break
        fi
        if [ "$now_boot" = "$BOOT" ] && [ "$alive" = gone ]; then
            RESTARTED=no
            break
        fi
        sleep 2
        waited=$((waited + 3))
    done
    [ -n "$RESTARTED" ] || fail "after ${HOST_WAIT}s the host has neither restarted nor lost the member"
    echo "fault-one: power: the host answers again; restarted=$RESTARTED"
    # shellcheck disable=SC2086
    ssh $SSH_OPTS -o ServerAliveCountMax=30 "$HOST" "bash $(q "$REMOTE_SH") power-finish $ARGS --rounds $ROUNDS"
    st=$?
    # shellcheck disable=SC2086
    ssh $SSH_OPTS "$HOST" "rm -f $(q "$REMOTE_SH")"
    exit "$st"
fi

# ---- everything else runs on the member's machine (Linux) ----
for tool in timeout od awk dd stat sha256sum find curl setsid; do
    command -v "$tool" >/dev/null 2>&1 || { echo "fault-one: $tool not found"; echo "FAIL"; exit 2; }
done
[ -x "$NGSTORE" ] || { echo "fault-one: ngstore not found at '$NGSTORE' (--ngstore or NGSTORE)"; echo "FAIL"; exit 2; }
[ -x "$LOADGEN" ] || { echo "fault-one: loadgen not found at '$LOADGEN' (--loadgen or LOADGEN)"; echo "FAIL"; exit 2; }

[ "$MODE" != upgrade ] || [ -x "$NEXT" ] || { echo "fault-one: the next release's ngstore not found at '$NEXT' (--next)"; echo "FAIL"; exit 2; }

free_port() {
    local p
    for p in $(seq 27800 27899); do
        if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

hex16() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }
PID=""
LPID=""
SPID=""
KILLS=0
ROUND=0
MEMBER=$DATA/member
LOG=$MEMBER/log
SNAP=$MEMBER/snap
PAUSE=""

if [ "$MODE" = power-finish ]; then
    [ -f "$DATA/power.env" ] || fail "no $DATA/power.env: power-start did not run"
    # shellcheck disable=SC1091
    . "$DATA/power.env"
else
    rm -rf "$DATA"
    mkdir -p "$DATA/acks" || { echo "fault-one: cannot make $DATA"; echo "FAIL"; exit 2; }
    if [ -z "$PORT" ]; then
        PORT=$(free_port) || fail "no free port from 27800 to 27899"
    fi
    ACTOR=$(hex16)
    TENANT=$(hex16)
    KIND=$(hex16)
fi
URL=http://127.0.0.1:$PORT

cleanup() {
    [ -n "$SPID" ] && kill "$SPID" 2>/dev/null
    [ -n "$LPID" ] && kill "$LPID" 2>/dev/null
    [ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
    wait 2>/dev/null
}
trap cleanup EXIT

# Starts a member on folder $1 (the member's by default), with NG_PAUSE=$PAUSE when it is set.
launch_member() {
    local dir=${1:-$MEMBER}
    # shellcheck disable=SC2086
    env ${PAUSE:+NG_PAUSE=$PAUSE} "$NGSTORE" run --dir "$dir" --listen "127.0.0.1:$PORT" >>"$DATA/ngstore.log" 2>&1 &
    PID=$!
}

# Starts a member on folder $1 (the member's by default) and waits until it is ready or ends.
start_member() {
    local w
    launch_member "$@"
    timeout 900 "$LOADGEN" wait-ready --url "$URL" --timeout 840s >>"$DATA/ready.log" 2>&1 &
    w=$!
    if ! wait -n "$w" "$PID"; then
        kill "$w" 2>/dev/null
        tail -n 5 "$DATA/ngstore.log"
        fail "the member was not ready after a start; see $DATA/ngstore.log"
    fi
}

# Waits up to $2 seconds for process $1 to end and returns its exit status.
wait_for() {
    local pid=$1 limit=$2 waited=0
    while kill -0 "$pid" 2>/dev/null; do
        [ "$waited" -ge $((limit * 10)) ] && return 124
        sleep 0.1
        waited=$((waited + 1))
    done
    wait "$pid"
}

# The load client in the background for $1 seconds of new writes, into round $ROUND's files.
start_load() {
    "$LOADGEN" run --url "$URL" --clients "$CLIENTS" --duration "${1}s" --grace 60s \
        --out "$DATA/acks/round-$ROUND.txt" --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND" \
        >"$DATA/acks/round-$ROUND.out" 2>&1 &
    LPID=$!
}

# The wait for the load client of round $1, which must end 0.
end_load() {
    local r=$1 st
    wait_for "$LPID" 180
    st=$?
    LPID=""
    [ "$st" -eq 0 ] || fail "round $r: the load client ended $st: $(tail -n 3 "$DATA/acks/round-$r.out")"
    kill -0 "$PID" 2>/dev/null || fail "round $r: the member stopped under load; see $DATA/ngstore.log"
}

acks_of() { grep -o 'acknowledged=[0-9]* unknown=[0-9]* failed=[0-9]*' "$DATA/acks/round-$1.out"; }

# One round: new writes for $EACH seconds, a kill -9 at a random moment, a start, and the wait
# for the client's every write to have an answer.
kill_round() {
    ROUND=$((ROUND + 1))
    local r=$ROUND pause
    start_load "$EACH"
    pause=$(awk -v s="$RANDOM" 'BEGIN { srand(s); printf "%.2f", 0.3 + rand() * 2.2 }')
    sleep "$pause"
    kill -0 "$PID" 2>/dev/null || fail "round $r: the member had stopped before the kill; see $DATA/ngstore.log"
    kill_member
    start_member
    end_load "$r"
    echo "fault-one: round $r: killed after ${pause}s; $(acks_of "$r"); $(start_line)"
}

# New writes for $EACH seconds with no kill.
load_round() {
    ROUND=$((ROUND + 1))
    local r=$ROUND
    "$LOADGEN" run --url "$URL" --clients "$CLIENTS" --duration "${EACH}s" --grace 40s \
        --out "$DATA/acks/round-$r.txt" --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND" \
        >"$DATA/acks/round-$r.out" 2>&1 || fail "round $r: the load client failed: $(tail -n 3 "$DATA/acks/round-$r.out")"
    echo "fault-one: round $r: no kill; $(acks_of "$r")"
}

kill_member() {
    kill -9 "$PID"
    wait "$PID" 2>/dev/null
    PID=""
    KILLS=$((KILLS + 1))
}

# The clean stop, and the wait for the process to end.
stop_member() {
    out=$(timeout 150 "$LOADGEN" stop --url "$URL" 2>&1) || fail "the clean stop failed: $out"
    wait_for "$PID" 30 || fail "the member did not end after its clean stop"
    PID=""
    [ -f "$MEMBER/state.clean" ] || fail "no clean-stop marker after a clean stop"
}

# How the last start went, from the member's log.
start_line() {
    grep 'ngstore: start:' "$DATA/ngstore.log" | tail -n 1 \
        | sed -e 's/^ngstore: start: //' -e 's/^\(.*\); \([0-9]* entries\) in [^;]*; [^;]*; \([0-9]* ms\)$/\1; \2; started in \3/'
}

# A start that must be refused: exit status 3, and every file in the member folder as it was.
refused_start() {
    local what=$1 before after line
    before=$(cd "$MEMBER" && find . -type f -printf '%p %s\n' | sort && find . -type f -print0 | sort -z | xargs -0 sha256sum)
    timeout 120 "$NGSTORE" run --dir "$MEMBER" --listen "127.0.0.1:$PORT" >"$DATA/refused.log" 2>&1
    st=$?
    cat "$DATA/refused.log" >>"$DATA/ngstore.log"
    line=$(grep 'the start is refused' "$DATA/refused.log" | tail -n 1)
    [ "$st" -eq 3 ] || fail "$what: the start ended $st, not 3 (refused): $(tail -n 2 "$DATA/refused.log")"
    after=$(cd "$MEMBER" && find . -type f -printf '%p %s\n' | sort && find . -type f -print0 | sort -z | xargs -0 sha256sum)
    [ "$before" = "$after" ] || fail "$what: the refused start changed the member folder"
    REFUSAL=${line#ngstore: }
}

# Commits an entry whose body is $1, and prints the answer.
commit_body() {
    local none=00000000000000000000000000000000
    curl -s -m 20 -H 'content-type: application/json' "$URL/commit" -d "{\"base\":null,\"generation\":1,\"tenant\":\"$none\",\"actor\":\"$none\",\"body\":$1,\"request\":null,\"rows\":[],\"refs\":[]}"
}

# The member must end with status 1, halted with P0506, and say so in its log after its first $1
# lines. Sets HALT to the entry it halted at and why.
halted_after() {
    local line
    wait_for "$PID" 60
    st=$?
    PID=""
    line=$(tail -n +"$(($1 + 1))" "$DATA/ngstore.log" | grep -o 'entry [0-9]*: P0506: .* or later' | head -n 1)
    [ "$st" -eq 1 ] && [ -n "$line" ] || fail "step 3: release 1 ended $st, not 1 with P0506: $(tail -n 2 "$DATA/ngstore.log")"
    HALT=$line
}

segments() { find "$LOG" -maxdepth 1 -name '*.seg' | sort; }
# The index of a segment's first entry, from its header.
first_of() { od -An -tu8 -j36 -N8 "$1" | tr -d ' '; }
history_count() { find "$LOG/history" -maxdepth 1 -name '*.seg' 2>/dev/null | wc -l; }
# The whole snapshots, newest first, as INDEX-TERM.
snapshots() {
    local f b
    for f in "$SNAP"/*.sum; do
        [ -e "$f" ] || continue
        b=$(basename "$f" .sum)
        echo "${b%%-*} $b"
    done | sort -n -r | awk '{ print $2 }'
}
status_field() { curl -s -m 5 "$URL/status" | grep -o "\"$1\":[^,}]*" | cut -d: -f2; }
ms_now() { date +%s%N | cut -c1-13; }

# Asks for a snapshot and waits until there is one at index $2 or later. It asks again each
# second: a request that comes while the member makes one of its own is dropped, and that one may
# be of an earlier index.
snapshot_from() {
    local waited=0 newest
    while newest=$(snapshots | head -n 1); [ "${newest%-*}" = "" ] || [ "${newest%-*}" -lt "$2" ]; do
        [ "$waited" -lt 300 ] || fail "$1: no snapshot at $2 or later in 30 s"
        [ $((waited % 10)) -ne 0 ] || curl -s -m 60 -X POST "$URL/snapshot" >/dev/null
        sleep 0.1
        waited=$((waited + 1))
    done
}

# The digest the member serves, against a rebuild from the log through the same index. The
# member is killed.
digest_against_rebuild() {
    local what=$1 live at out want
    live=$(timeout 120 "$LOADGEN" digest --url "$URL") || fail "$what: the live digest could not be read"
    kill_member
    at=$(printf '%s\n' "$live" | sed 's/^index=\([0-9]*\).*/\1/')
    rm -f "$DATA/through.db"
    out=$("$NGSTORE" rebuild --dir "$MEMBER" --out "$DATA/through.db" --through "$at" 2>&1) || fail "$what: the rebuild failed: $out"
    printf '%s\n' "$out" | grep -q ' from=log ' || fail "$what: the rebuild is not from the log alone: $out"
    want=$("$NGSTORE" digest --db "$DATA/through.db" 2>&1) || fail "$what: $want"
    echo "fault-one: $what: live    $live"
    echo "fault-one: $what: rebuilt $want"
    [ "$live" = "$want" ] || fail "$what: the member served a digest other than the log's at index $at"
}

# The start time after kill -9, with the snapshots and from the log alone. The member is killed
# when it is called and is running when it returns.
start_times() {
    local t0 t1 with without plain=$DATA/plain
    t0=$(ms_now)
    start_member
    t1=$(ms_now)
    with="ready in $((t1 - t0)) ms; $(start_line)"
    kill_member
    rm -rf "$plain"
    cp -a "$MEMBER" "$plain"
    if [ -d "$plain/log/history" ]; then
        find "$plain/log/history" -maxdepth 1 -name '*.seg' -exec mv {} "$plain/log/" \;
        rm -rf "$plain/log/history"
    fi
    rm -rf "$plain/snap"
    t0=$(ms_now)
    start_member "$plain"
    t1=$(ms_now)
    without="ready in $((t1 - t0)) ms; $(start_line)"
    kill_member
    rm -rf "$plain"
    echo "fault-one: start after kill -9 with snapshots: $with"
    echo "fault-one: start after kill -9 from the log alone: $without"
    start_member
}

# The write-ahead log's sampler: every tenth of a second, the database's size, the write-ahead
# log's size, mxFrame, nBackfill and the first salt from the log's index, and the snapshot last
# made, with + while a copy is being made, appended to wal.samples. The salt changes at each
# restart of the log. The snapshots are read after the index, so a copy that held the log when the
# index was read is seen, being made or made. A start after a kill removes the database before its
# log, so for a moment there is a log and no database: that is "gone", which is not an empty one.
wal_sampler() {
    local w db wal newest
    while :; do
        if [ -f "$MEMBER/state.db-shm" ]; then
            read -r -a w < <(od -An -v -tu4 -w100 -N100 "$MEMBER/state.db-shm" 2>/dev/null)
            newest=$(cd "$SNAP" 2>/dev/null && find . -maxdepth 1 -name '*.db' | sort -V | tail -n 1)
            [ -e "$SNAP/making.tmp" ] && newest=$newest+
            if db=$(stat -c %s "$MEMBER/state.db" 2>/dev/null); then
                wal=$(stat -c %s "$MEMBER/state.db-wal" 2>/dev/null || echo 0)
                echo "$db $wal ${w[4]:-0} ${w[24]:-0} ${w[8]:-0} ${newest:-none}"
            else
                echo gone
            fi
        fi
        sleep 0.1
    done >>"$DATA/wal.samples"
}

# The sampler stopped and its samples judged.
wal_check() {
    local said verdict
    kill "$SPID" 2>/dev/null
    wait "$SPID" 2>/dev/null
    SPID=""
    said=$(grep -c 'ng-sqlstate: the checkpointer:' "$DATA/ngstore.log")
    verdict=$(awk -v mib=1048576 '
        $1 == "gone" { gone++; if (++row > longest) longest = row; next }
        { row = 0; n++; db = $1; wal = $2; log_now = $3 * 4120; back = ($3 - $4) * 4120
          if ($5 != salt) held = 0
          if ($6 ~ /\+$/ || (n > 1 && $6 != newest)) held = 1
          salt = $5; newest = $6
          if (held) { nheld++; if (log_now > maxheld) maxheld = log_now } else if (log_now > maxfree) maxfree = log_now
          if (wal > maxwal) maxwal = wal; if (db > maxdb) maxdb = db; if (back > maxback) maxback = back
          if (wal > 16 * mib && db <= 8192) stuck++
          sum += back }
        END { printf "%d samples; write-ahead log at most %.1f MiB, and %.1f MiB in the %d samples with a snapshot copied since its last restart; its file at most %.1f MiB; database at most %.1f MiB; frames not copied at most %.1f MiB, %.2f MiB on average; %d samples with the log past 16 MiB and the database at two pages or less; %d samples between a database removed and its log, at most %d in a row\n", n, maxfree / mib, maxheld / mib, nheld, maxwal / mib, maxdb / mib, maxback / mib, (n ? sum / n : 0) / mib, stuck, gone, longest
              if (n == 0) exit 2; if (stuck > 0 || longest > 10 || maxfree > 64 * mib || maxheld > 256 * mib || maxwal > 256 * mib) exit 1 }' "$DATA/wal.samples")
    st=$?
    echo "fault-one: the write-ahead log: $verdict; the checkpointer said it failed $said times"
    [ "$said" -eq 0 ] || fail "the checkpointer failed: $(grep -m1 'ng-sqlstate: the checkpointer:' "$DATA/ngstore.log")"
    [ "$st" -ne 2 ] || fail "the write-ahead log was never sampled"
    [ "$st" -eq 0 ] || fail "the write-ahead log was not kept within its bounds: $verdict"
}

# A kill at a pause point: the member started with NG_PAUSE=$1; once it is ready the load, and
# snapshots asked for every half second, until the member says it stopped there (which may be in
# the start itself, when it purges); a moment more of load, the kill, and a start.
pause_step() {
    local point=$1 r from waited=0 loaded=no files
    kill_member
    from=$(($(wc -l <"$DATA/ngstore.log") + 1))
    PAUSE=$point
    launch_member
    PAUSE=""
    ROUND=$((ROUND + 1))
    r=$ROUND
    until tail -n +"$from" "$DATA/ngstore.log" | grep -q "paused at $point"; do
        [ "$waited" -lt 360 ] || fail "$point: the member did not stop there in 180 s"
        kill -0 "$PID" 2>/dev/null || fail "$point: the member ended; see $DATA/ngstore.log"
        if [ "$loaded" = no ] && [ "$(status_field ready)" = true ]; then
            start_load 20
            loaded=yes
        fi
        [ "$loaded" = yes ] && curl -s -m 5 -X POST "$URL/snapshot" >/dev/null 2>&1
        sleep 0.5
        waited=$((waited + 1))
    done
    sleep 0.5
    files="snap: $(find "$SNAP" -maxdepth 1 -type f -printf '%f ' 2>/dev/null)history: $(history_count) segments"
    kill_member
    # A copy with no sum, left by the kill, must not outlive the start without one.
    local halves="" f
    for f in "$SNAP"/*.db; do
        [ -e "$f" ] && [ ! -e "${f%.db}.sum" ] && halves="$halves $f"
    done
    start_member
    for f in $halves; do
        [ -e "$f" ] && [ ! -e "${f%.db}.sum" ] && fail "$point: $(basename "$f") has no sum and outlived the start"
    done
    if [ "$loaded" = yes ]; then
        end_load "$r"
        echo "fault-one: $point: stopped there after $((waited / 2))s under load and killed; $files; $(acks_of "$r"); $(start_line)"
    else
        echo "fault-one: $point: stopped there in the start and killed; $files; $(start_line)"
    fi
    return 0
}

case "$MODE" in
kill)
    echo "fault-one: kill, $ROUNDS rounds, $CLIENTS clients, ${EACH}s of new writes a round, port $PORT"
    start_member
    grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'
    wal_sampler &
    SPID=$!
    for _ in $(seq 1 "$ROUNDS"); do
        kill_round
    done
    wal_check
    ;;
damage)
    echo "fault-one: damage, $ROUNDS kill rounds between steps, $CLIENTS clients, ${EACH}s of new writes a round, port $PORT"
    start_member
    grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'
    while [ "$(segments | wc -l)" -lt 3 ]; do
        [ "$ROUND" -lt 40 ] || fail "the log has fewer than three segments after 40 rounds"
        kill_round
    done
    echo "fault-one: the log has $(segments | wc -l) segments"

    # 1. A byte flipped in the middle of the first segment.
    kill_member
    seg1=$(segments | head -n 1)
    name1=$(basename "$seg1")
    size1=$(stat -c %s "$seg1")
    flip=$((size1 / 2))
    cp "$seg1" "$DATA/segment-1.copy"
    byte=$(od -An -tu1 -j "$flip" -N1 "$seg1" | tr -d ' ')
    printf "$(printf '\\%03o' $((byte ^ 255)))" | dd of="$seg1" bs=1 seek="$flip" conv=notrunc status=none
    refused_start "step 1, a flipped byte"
    named=$(printf '%s\n' "$REFUSAL" | grep -o "$name1 at offset [0-9]*" | awk '{ print $4 }')
    [ -n "$named" ] || fail "step 1: the refusal does not name $name1 and an offset: $REFUSAL"
    [ "$named" -le "$flip" ] || fail "step 1: the refusal names offset $named, after the flipped byte at $flip"
    echo "fault-one: step 1: byte $flip of $name1 flipped: $REFUSAL"
    cp "$DATA/segment-1.copy" "$seg1"
    start_member
    echo "fault-one: step 1: the byte put back, the member starts: $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done

    # 2. A write torn by the kill: the first half of a group after the last whole one.
    kill_member
    last=$(segments | tail -n 1)
    lsize=$(stat -c %s "$last")
    # The segment's base group starts after the 48-byte header and is 142 bytes long.
    dd if="$last" bs=1 skip=48 count=71 status=none >>"$last"
    start_member
    torn=$(grep 'cut a torn tail' "$DATA/ngstore.log" | tail -n 1)
    printf '%s\n' "$torn" | grep -q "71 bytes at offset $lsize of $(basename "$last")" \
        || fail "step 2: the start did not cut the 71 torn bytes at offset $lsize: ${torn:-nothing cut}"
    kept=$MEMBER/$(printf '%s\n' "$torn" | sed -n 's/.*, kept in //p')
    dd if="$last" bs=1 skip=48 count=71 status=none | cmp - "$kept" || fail "step 2: the torn bytes are not in a file of their own: $torn"
    echo "fault-one: step 2: ${torn#ngstore: }; $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    [ -f "$kept" ] || fail "step 2: a later start took the torn bytes' file away"

    # 3. After a clean stop, the last segment moved away.
    stop_member
    last=$(segments | tail -n 1)
    mv "$last" "$DATA/last.seg"
    refused_start "step 3, a deleted last segment"
    printf '%s\n' "$REFUSAL" | grep -q "$(basename "$last") at offset 0: segment [0-9]* is named by the head as the log's last and is absent" \
        || fail "step 3: the refusal does not name $(basename "$last") as named by the head and absent: $REFUSAL"
    echo "fault-one: step 3: $(basename "$last") moved away: $REFUSAL"
    mv "$DATA/last.seg" "$last"
    start_member
    start_line | grep -q '^the database was trusted' || fail "step 3: the start after the segment came back did not trust the database: $(start_line)"
    echo "fault-one: step 3: the segment put back, the member starts: $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    # The same after kill -9, with no marker (finding F1 of the store's check).
    kill_member
    last=$(segments | tail -n 1)
    mv "$last" "$DATA/last.seg"
    refused_start "step 3, a deleted last segment after kill -9"
    printf '%s\n' "$REFUSAL" | grep -q "$(basename "$last") at offset 0: segment [0-9]* is named by the head as the log's last and is absent" \
        || fail "step 3: after kill -9, the refusal does not name $(basename "$last") as named by the head and absent: $REFUSAL"
    echo "fault-one: step 3: after kill -9, $(basename "$last") moved away: $REFUSAL"
    mv "$DATA/last.seg" "$last"
    start_member
    echo "fault-one: step 3: the segment put back, the member starts: $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done

    # 4. The database's pages put back to an older copy, all but its meta page.
    stop_member
    cp "$MEMBER/state.db" "$DATA/old.db"
    old_page=$("$NGSTORE" meta-page --db "$DATA/old.db") || fail "step 4: $old_page"
    start_member
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    load_round
    stop_member
    new_page=$("$NGSTORE" meta-page --db "$MEMBER/state.db") || fail "step 4: $new_page"
    [ "$old_page" = "$new_page" ] || fail "step 4: the meta page moved: $old_page then $new_page"
    psize=$(printf '%s\n' "$new_page" | sed 's/.*page_size=\([0-9]*\).*/\1/')
    root=$(printf '%s\n' "$new_page" | sed 's/.*root=\([0-9]*\).*/\1/')
    cp "$DATA/old.db" "$DATA/mixed.db"
    dd if="$MEMBER/state.db" of="$DATA/mixed.db" bs="$psize" skip=$((root - 1)) seek=$((root - 1)) count=1 conv=notrunc status=none
    old_index=$("$NGSTORE" digest --db "$DATA/old.db" | sed 's/^index=\([0-9]*\).*/\1/')
    cp "$DATA/mixed.db" "$MEMBER/state.db"
    start_member
    echo "fault-one: step 4: pages from index $old_index under the meta page of a later stop ($new_page): $(start_line)"
    digest_against_rebuild "step 4"
    start_member
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    ;;
snapshot)
    echo "fault-one: snapshot, $ROUNDS kill rounds between steps, $CLIENTS clients, ${EACH}s of new writes a round, port $PORT"
    start_member
    grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'
    while [ "$(snapshots | wc -l)" -lt 2 ] || [ "$(history_count)" -lt 1 ]; do
        [ "$ROUND" -lt 60 ] || fail "after 60 rounds there are $(snapshots | wc -l) snapshots and $(history_count) segments in history"
        kill_round
    done
    echo "fault-one: snapshots $(snapshots | tr '\n' ' ')and $(history_count) segments in history after $ROUND rounds; floor $(status_field floor)"

    # 1. A kill at each pause point, under load.
    for point in snapshot-copied snapshot-renamed snapshot-summed cut-floor-synced cut-head-synced cut-moved; do
        pause_step "$point"
        for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    done

    # 2. The newest snapshot damaged so that only its sum tells it from the older one's pages.
    kill_member
    newest=$(snapshots | sed -n 1p)
    older=$(snapshots | sed -n 2p)
    [ -n "$older" ] || fail "step 2: fewer than two snapshots: $(snapshots | tr '\n' ' ')"
    np=$("$NGSTORE" meta-page --db "$SNAP/$newest.db") || fail "step 2: $np"
    op=$("$NGSTORE" meta-page --db "$SNAP/$older.db") || fail "step 2: $op"
    [ "$np" = "$op" ] || fail "step 2: the snapshots' meta pages differ: $np and $op"
    psize=$(printf '%s\n' "$np" | sed 's/.*page_size=\([0-9]*\).*/\1/')
    root=$(printf '%s\n' "$np" | sed 's/.*root=\([0-9]*\).*/\1/')
    cp "$SNAP/$older.db" "$DATA/mixed-snap.db"
    dd if="$SNAP/$newest.db" of="$DATA/mixed-snap.db" bs="$psize" skip=$((root - 1)) seek=$((root - 1)) count=1 conv=notrunc status=none
    cp "$DATA/mixed-snap.db" "$SNAP/$newest.db"
    start_member
    echo "fault-one: step 2: snapshot $newest made of $older's pages under its own meta page: $(start_line)"
    digest_against_rebuild "step 2"
    line=$(start_line)
    printf '%s\n' "$line" | grep -q "rebuilt from snapshot $older and the log" \
        || fail "step 2: the start did not fall back to snapshot $older: $line"
    printf '%s\n' "$line" | grep -q "snapshot $newest set aside" || fail "step 2: the start did not set $newest aside: $line"
    [ -f "$SNAP/damaged/$newest.db" ] || fail "step 2: $newest.db is not in snap/damaged"
    start_member
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done

    # 3. The start time with snapshots and from the log alone.
    load_round
    echo "fault-one: step 3: applied $(status_field applied), snapshots $(snapshots | tr '\n' ' ')and $(history_count) segments in history"
    kill_member
    start_times
    [ "$(history_count)" -ge 1 ] || fail "no segment is in history at the end"
    ;;
upgrade)
    echo "fault-one: upgrade, $ROUNDS kill rounds a step, $CLIENTS clients, ${EACH}s of new writes a round, port $PORT"
    FIRST=$NGSTORE
    # 1. Release 1's store, its log cut, then release 2 from its snapshot and the log.
    start_member
    out=$(commit_body '{"Bootstrap":{"cluster_version":1}}')
    printf '%s' "$out" | grep -q '"verdict":"Applied"' || fail "step 1: the store was not made at cluster version 1: $out"
    while [ "$(history_count)" -lt 1 ]; do
        [ "$ROUND" -lt 60 ] || fail "step 1: after 60 rounds release 1 has cut nothing from its log"
        kill_round
    done
    load_round
    snapshot_from "step 1" "$(status_field applied)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    kill_member
    snap=$(snapshots | head -n 1)
    NGSTORE=$NEXT
    start_member
    grep 'features:' "$DATA/ngstore.log" | tail -n 1 | grep -q next-release || fail "--next is not a build with next-release"
    start_line | grep -q "rebuilt from snapshot $snap and the log" || fail "step 1: release 2 did not start from release 1's snapshot $snap: $(start_line)"
    echo "fault-one: step 1: release 2 on release 1's store: $(start_line)"
    # The segment release 2 writes to now holds entries after release 1's snapshot.
    seg=$(segments | tail -n 1)
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done

    # 2. Release 1 again, before the finalize, once a cut that knew only release 2's own two
    # newest snapshots would have moved that segment.
    made=0
    while next=$(segments | awk -v s="$seg" '$0 > s { print; exit }'); older=$(snapshots | sed -n 2p); floor=$(status_field floor)
        [ "$made" -lt 3 ] || [ -z "$next" ] || [ "${older%-*}" -lt "$(first_of "$next")" ] || [ "${floor:-0}" -lt "$(first_of "$next")" ]; do
        [ "$made" -lt 40 ] || fail "step 2: after 40 snapshots of release 2 the segment $(basename "$seg") is not due to be cut"
        load_round
        snapshot_from "step 2" "$(status_field applied)"
        made=$((made + 1))
    done
    kept_from=$(status_field rollback_from)
    kept_bytes=$(status_field rollback_bytes)
    has="snapshots $(snapshots | tr '\n' ' ')and the log from $(first_of "$(segments | head -n 1)")"
    kill_member
    NGSTORE=$FIRST
    start_member
    start_line | grep -q "rebuilt from snapshot $snap and the log" || fail "step 2: release 1 did not start from its own snapshot $snap: $(start_line)"
    [ "$kept_from" = "\"snapshot $snap\"" ] || fail "step 2: release 2's status named $kept_from for the rollback, not snapshot $snap"
    [ "$kept_bytes" -gt "$(stat -c %s "$SNAP/$snap.db")" ] || fail "step 2: release 2's status counted $kept_bytes bytes for the rollback, not more than the snapshot's own"
    echo "fault-one: step 2: after $made snapshots of release 2 it had $has, $kept_bytes bytes of it for the rollback; release 1 on it: $(start_line)"
    digest_against_rebuild "step 2"
    start_member

    # 3. The finalize entry, first met by release 1.
    ROUND=$((ROUND + 1))
    start_load "$((EACH * 2))"
    sleep 1
    lines=$(wc -l <"$DATA/ngstore.log")
    commit_body '{"Finalize":{"from":1,"to":2}}' >/dev/null
    halted_after "$lines"
    first=$HALT
    lines=$(wc -l <"$DATA/ngstore.log")
    launch_member
    halted_after "$lines"
    [ "$first" = "$HALT" ] || fail "step 3: release 1 halted at another entry at its next start: $first; then $HALT"
    at=$(printf '%s\n' "$HALT" | sed 's/^entry \([0-9]*\):.*/\1/')
    rm -rf "$DATA/peek"
    mkdir "$DATA/peek"
    cp "$MEMBER"/state.db* "$DATA/peek/"
    applied=$("$NGSTORE" digest --db "$DATA/peek/state.db" | sed 's/^index=\([0-9]*\).*/\1/')
    [ "$applied" -lt "$at" ] || fail "step 3: release 1's database applied through $applied, and it halted at $at"
    echo "fault-one: step 3: release 1 halted twice at $HALT; its database applied through $applied"
    NGSTORE=$NEXT
    start_member
    end_load "$ROUND"
    echo "fault-one: step 3: release 2 went on through it: $(acks_of "$ROUND"); $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    snapshot_from "step 3" "$at"
    load_round
    snapshot_from "step 3" "$(status_field applied)"
    [ "$(status_field rollback_from)" = null ] && [ "$(status_field rollback_bytes)" = 0 ] && [ "$(snapshots | wc -l)" -le 2 ] \
        || fail "step 3: after the finalize release 2 keeps $(status_field rollback_from), $(status_field rollback_bytes) bytes, and snapshots $(snapshots | tr '\n' ' ')"

    # 4. Release 1 refused.
    refused_by_first() {
        NGSTORE=$FIRST
        refused_start "step 4, $1"
        NGSTORE=$NEXT
        printf '%s\n' "$REFUSAL" | grep -q "P0506: $2" || fail "step 4, $1: the refusal is not P0506 for $2: $REFUSAL"
        echo "fault-one: step 4: $1: $REFUSAL"
    }
    stop_member
    refused_by_first "after a clean stop" "the state database"
    start_member
    start_line | grep -q '^the database was trusted' || fail "step 4: release 2 did not trust its database after the refusal: $(start_line)"
    for _ in $(seq 1 "$ROUNDS"); do kill_round; done
    kill_member
    refused_by_first "after kill -9" ""
    mkdir "$DATA/away"
    mv "$MEMBER"/state.db* "$DATA/away/"
    refused_by_first "with no database" "snapshot"
    mv "$SNAP" "$DATA/away/snap"
    refused_by_first "with no snapshot" "the log's entry"
    mv "$DATA/away/snap" "$SNAP"
    mv "$DATA"/away/state.db* "$MEMBER/"
    start_member
    ;;
starttime)
    echo "fault-one: starttime, filled to $FILL entries, $CLIENTS clients, port $PORT"
    [ "$EACH" = 3 ] && EACH=20
    start_member
    grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'
    while :; do
        applied=$(status_field applied)
        [ "${applied:-0}" -ge "$FILL" ] && break
        [ "$ROUND" -lt 200 ] || fail "the store has applied $applied entries after 200 rounds"
        load_round
    done
    echo "fault-one: the store has applied $applied entries; snapshots $(snapshots | tr '\n' ' ')and $(history_count) segments in history"
    kill_member
    start_times
    ;;
power-start)
    # The member and the client outlive this script; a failure here stops them.
    trap 'kill -9 $(cat "$DATA/member.pid" "$DATA/loadgen.pid" 2>/dev/null) 2>/dev/null' EXIT
    BOOT=$(cat /proc/sys/kernel/random/boot_id)
    : >"$DATA/ngstore.log"
    setsid sh -c 'echo $$ >"$0"; exec "$@"' "$DATA/member.pid" "$NGSTORE" run --dir "$MEMBER" --listen "127.0.0.1:$PORT" \
        </dev/null >>"$DATA/ngstore.log" 2>&1 &
    sleep 0.5
    timeout 150 "$LOADGEN" wait-ready --url "$URL" --timeout 120s >>"$DATA/ready.log" 2>&1 || fail "the member was not ready; see $DATA/ngstore.log"
    grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'
    setsid sh -c 'echo $$ >"$0"; exec "$@"' "$DATA/loadgen.pid" "$LOADGEN" run --url "$URL" --clients "$CLIENTS" \
        --duration "${EACH}s" --grace 60s --sync-every 100ms --out "$DATA/acks/round-1.txt" \
        --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND" </dev/null >"$DATA/acks/round-1.out" 2>&1 &
    sleep 0.5
    MPID=$(cat "$DATA/member.pid")
    GPID=$(cat "$DATA/loadgen.pid")
    cat >"$DATA/power.env" <<EOF
BOOT=$BOOT
OLD_MEMBER=$MPID
OLD_LOADGEN=$GPID
PORT=$PORT
ACTOR=$ACTOR
TENANT=$TENANT
KIND=$KIND
EOF
    sync "$DATA/power.env" 2>/dev/null || sync
    echo "fault-one: power: member $MPID and load client $GPID on port $PORT, ${EACH}s of writes"
    echo "MEMBER_PID=$MPID"
    echo "LOADGEN_PID=$GPID"
    echo "BOOT=$BOOT"
    trap - EXIT
    exit 0
    ;;
power-finish)
    NOW_BOOT=$(cat /proc/sys/kernel/random/boot_id)
    RESTARTED=no
    [ "$NOW_BOOT" != "$BOOT" ] && RESTARTED=yes
    if [ "$RESTARTED" = no ]; then
        kill -0 "$OLD_MEMBER" 2>/dev/null && fail "the host did not restart and the member is still running"
    fi
    ROUND=1
    KILLS=1
    start_member
    echo "fault-one: power: host restarted=$RESTARTED; $(start_line)"
    if [ "$RESTARTED" = no ]; then
        waited=0
        while kill -0 "$OLD_LOADGEN" 2>/dev/null; do
            [ "$waited" -lt 1800 ] || fail "the load client did not end in 180 s"
            sleep 0.1
            waited=$((waited + 1))
        done
    fi
    # Only whole lines that reached the disk are checked.
    raw=$DATA/acks/round-1.raw
    mv "$DATA/acks/round-1.txt" "$raw" 2>/dev/null || : >"$raw"
    if [ -s "$raw" ] && [ "$(tail -c 1 "$raw" | od -An -tx1 | tr -d ' \n')" != 0a ]; then
        sed '$d' "$raw"
    else
        cat "$raw"
    fi | grep -aE '^[AFU] [0-9a-f]{32} [A-Za-z-]+ [0-9]+ ([0-9a-f]{32}|-) [0-9a-f]{32}(,[0-9a-f]{32})*$' >"$DATA/acks/round-1.txt"
    echo "fault-one: power: $(grep -c '^A ' "$DATA/acks/round-1.txt") acknowledgements reached the disk of $(wc -l <"$raw") lines; $(acks_of 1 2>/dev/null || echo 'the client did not end')"
    load_round
    MODE="power restarted=$RESTARTED"
    # The client died with the member: writes it had in flight, or acknowledged since its last
    # sync, may have landed with no line naming them. Allowed up to 50 a client, and counted.
    CHECK_UNRECORDED=$((CLIENTS * 50))
    ;;
esac

timeout 60 "$LOADGEN" wait-ready --url "$URL" --timeout 30s >>"$DATA/ready.log" 2>&1 || fail "the member was not ready after the last round"
LIVE=$(timeout 120 "$LOADGEN" digest --url "$URL") || fail "the live digest could not be read"
kill -9 "$PID"
wait "$PID" 2>/dev/null
PID=""

echo "fault-one: $("$NGSTORE" verify --dir "$MEMBER" 2>&1)"
REBUILD=$("$NGSTORE" rebuild --dir "$MEMBER" --out "$DATA/rebuilt.db" 2>&1) || fail "the rebuild failed: $REBUILD"
echo "fault-one: $REBUILD"
printf '%s\n' "$REBUILD" | grep -q ' from=log ' || fail "the last rebuild is not from the log alone: $REBUILD"
REBUILT=$("$NGSTORE" digest --db "$DATA/rebuilt.db" 2>&1) || fail "the rebuild's digest could not be read: $REBUILT"
echo "fault-one: live    $LIVE"
echo "fault-one: rebuilt $REBUILT"

"$NGSTORE" check --db "$DATA/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" --unrecorded "${CHECK_UNRECORDED:-0}" \
    "$DATA"/acks/round-*.txt >"$DATA/check.txt" 2>&1
checked=$?
grep -E '^(LOST|TWICE|WRONG|COUNT|UNRECORDED)' "$DATA/check.txt" | head -n 10 | sed 's/^/fault-one: /'
summary=$(grep '^check:' "$DATA/check.txt" || tail -n 1 "$DATA/check.txt")
echo "fault-one: $summary"

acked=$(cat "$DATA"/acks/round-*.txt | grep -c '^A ')
lost=$(printf '%s\n' "$summary" | grep -o 'lost=[0-9]*' | cut -d= -f2)
twice=$(printf '%s\n' "$summary" | grep -o 'twice=[0-9]*' | cut -d= -f2)
digests=equal
[ "$LIVE" = "$REBUILT" ] || digests=differ
line="mode=$MODE rounds=$ROUND kills=$KILLS acknowledged=$acked lost=${lost:-?} twice=${twice:-?} digests=$digests"
if [ "$checked" -eq 0 ] && [ "$digests" = equal ]; then
    echo "PASS $line"
else
    echo "FAIL $line"
    exit 1
fi

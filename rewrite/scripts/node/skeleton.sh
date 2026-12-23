#!/usr/bin/env bash
# The whole platform on one real machine, from outside (PLAN.md, B1): a page applied through the
# API runs in its sandbox and answers at its address, and `kill -9` of ngd or of the agent at any
# moment changes nothing for it and starts nothing twice.
#
# Usage, as root: skeleton.sh BIN
#
#   BIN     holds ngd, ng-agent, ng-super, ng-fetch, ng-edge and ng-fakenode, built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#   KILLS   how often each of the two programs is killed (default 20)
#   ONLY    "page" stops once the page answers and leaves all of it running, for a look by hand;
#           "clean" removes what that left
#
# It needs mkfs.erofs, mkfs.ext4, nft, ip, jq, curl, file and a static busybox, and a machine that is no
# node: it stops at once where it finds anything of one. What it makes is under one folder, and it
# removes all of it, also after a failure.
#
#   1. enroll: a join file from the API, an agent that joins with it;
#   2. apply a page; `curl` to its address answers;
#   3. 2,000 connections that say nothing, of each sort: a person and a new agent are served;
#   4. half the kills at random moments while the page stands: every request to it is answered, by
#      the process that answered the first;
#   5. the other half at random moments after a new command is applied, so during the start too:
#      each command ends up running, as one generation;
#   6. the outcome of the last command is decided, and at rest no entry is written;
#   7. a delete that a kill of ngd cuts off, when the node has it done, is finished by the next;
#   8. an agent that finds a record of a form it cannot read ends that execution, says so, and
#      starts the page as the set has it;
#   9. ngd is gone: for 30 s nothing is started, then the node starts again itself what ended, also
#      with an agent that was started with no ngd to ask; when ngd is back, it counts each end and
#      starts nothing;
#  10. a second workload fetches the page by its name once it declares the call, and no longer once the
#      call is taken away; neither starts it again. It listens on IPv4 alone, and is relayed;
#  11. delete: nothing is left of it on the machine.
#
# All the while the controllers are asked about everything again every 10 s, and what that finds to
# write is a cause they missed: there is none.
#
# "Nothing twice" is read from outside: `runsc` is called through a wrapper that writes down every
# start, and no generation of an instance may be started a second time while there is an ngd.
#
# Ends SKELETON PASS or SKELETON FAIL.
set -euo pipefail

BIN=${1:?usage: skeleton.sh BIN}
BIN=$(cd "$BIN" && pwd)
RUNSC=${RUNSC:-/usr/local/bin/runsc}
KILLS=${KILLS:-20}
W=/var/lib/nextgen-skeleton
RUN=/run/nextgen-skeleton
SLICE=/sys/fs/cgroup/nextgen.slice
PORT=27800
NGD='' AGENT='' WATCHER='' CROWD=''

say() { echo "skeleton: $*"; }
die() {
    echo "skeleton: $*" >&2
    exit 1
}

# What the agent may change of the machine's own, and gives back.
settings() { (cd /proc/sys/net && grep -H . ipv4/ip_forward ipv6/conf/all/forwarding && grep -H . ipv6/conf/*/accept_ra | grep -v -e /ng -e /nextgen0/); }
SETTINGS=$(settings)
# A hosted runner has Docker, whose rules drop what others forward. The script makes room for the time
# it runs: the agent changes no table but its own.
docker() { for t in iptables ip6tables; do "$t" "$1" DOCKER-USER -j ACCEPT 2>/dev/null || true; done; }

# ---- What is on the machine of a node. ----

left() {
    { pgrep -af "$W|$RUN" || true; } | { grep -v -e skeleton.sh -e pgrep || true; } | sed 's/^/process /'
    # The node's own mount, for secrets, stays while it is a node. What is in it is counted below.
    { grep -F -e "$W" -e "$RUN" /proc/self/mounts || true; } | { grep -v "^nextgen $RUN/s tmpfs " || true; } | sed 's/^/mount /'
    losetup -a | grep -F "$W" | sed 's/^/loop /' || true
    ip netns list | grep '^ng-' | sed 's/^/netns /' || true
    ip -o link | grep -oE ' (ngv|ngp|nextgen0)[^ :@]*' | sed 's/^/link/' || true
    nft list tables | grep nextgen | sed 's/^/nft /' || true
    ip -6 rule show | grep '^7000:' | sed 's/^/routing rule /' || true
    { diff <(echo "$SETTINGS") <(settings) || true; } | sed 's/^/setting /'
    if [ -d "$SLICE" ]; then find "$SLICE" -mindepth 1 -type d | sed 's/^/cgroup /'; fi
    for f in "$W/state/x" "$RUN/s/x" "$RUN/s/b" "$RUN/s/v"; do [ ! -d "$f" ] || find "$f" -mindepth 1 -maxdepth 1 | sed 's/^/folder /'; done
}

# Every step may have nothing to do.
clean() {
    set +e
    [ -z "$WATCHER" ] || kill "$WATCHER" 2>/dev/null
    [ -z "$CROWD" ] || kill "$CROWD" 2>/dev/null
    pkill -9 -f -e -- "--(state|store) $W/" >/dev/null
    wait 2>/dev/null
    if [ -d "$SLICE" ]; then
        for g in "$SLICE"/*/; do echo 1 >"$g/cgroup.kill"; done 2>/dev/null
        sleep 1
        find "$SLICE" -depth -type d -exec rmdir {} + 2>/dev/null
    fi
    grep -oE " ($W|$RUN)[^ ]*" /proc/self/mounts | sort -r | while read -r m; do umount "$m"; done
    ip netns list | grep -oE '^ng-[^ ]*' | while read -r n; do ip netns del "$n"; done
    ip link del nextgen0 2>/dev/null
    nft delete table inet nextgen 2>/dev/null
    ip -6 rule show | grep '^7000:' | while read -r _ r; do ip -6 rule del $r; done
    while IFS=: read -r f v; do echo "$v" >"/proc/sys/net/$f"; done <"$W/settings"
    docker -D
    rm -rf "$W" "$RUN"
}

finish() {
    local code=$?
    if [ "$code" != 0 ]; then
        for log in ngd agent; do
            [ ! -s "$W/$log.log" ] || { echo "--- the end of $log.log"; tail -25 "$W/$log.log"; } >&2
        done
        { echo "--- on the machine"; left; } >&2
    fi
    clean
    if [ "$code" = 0 ]; then echo "SKELETON PASS"; else echo "SKELETON FAIL"; fi
    exit "$code"
}

# ---- The two programs. ----

start_ngd() {
    "$BIN/ngd" --store "$W/store" --listen "127.0.0.1:$PORT" --tokens "$W/tokens" --root-key "$W/root-key" --audit-every 10 >>"$W/ngd.log" 2>&1 &
    NGD=$!
}

start_agent() {
    "$BIN/ng-agent" --state "$W/state" --run "$RUN" --programs "$W/programs" --join "$W/join" >>"$W/agent.log" 2>&1 &
    AGENT=$!
}

# Kills one of them as it is, and starts it again.
kill_one() {
    case $1 in
    ngd) { kill -9 "$NGD" && wait "$NGD"; } 2>/dev/null || true; start_ngd ;;
    agent) { kill -9 "$AGENT" && wait "$AGENT"; } 2>/dev/null || true; start_agent ;;
    esac
}

# Between $1 and $2 milliseconds.
pause() { sleep "$(awk -v a="$1" -v b="$2" -v r="$RANDOM" 'BEGIN { printf "%.3f", (a + (b - a) * r / 32767) / 1000 }')"; }

now() { date +%s%3N; }

# ---- The API. ----

# call METHOD PATH [BODY]: asks until ngd answers at all.
call() {
    local until=$(($(now) + 30000)) out code
    while :; do
        out=$("$BIN/ng-fakenode" call "127.0.0.1:$PORT" "$PIN" "$TOKEN" "$1" "$2" <<<"${3:-}" 2>"$W/call.err") && { echo "$out"; return; }
        code=$?
        [ "$code" = 2 ] || die "$1 $2: $out"
        [ "$(now)" -lt "$until" ] || die "$1 $2: no answer in 30 s: $(cat "$W/call.err")"
        sleep 0.05
    done
}

# until SECONDS WHAT COMMAND...: waits until it holds.
until_so() {
    local until=$(($(now) + $1 * 1000)) what=$2
    shift 2
    until "$@"; do
        [ "$(now)" -lt "$until" ] || die "after a wait: $what"
        sleep 0.02
    done
}

apply() { call POST /v1/apply "{\"tenant\":\"root\",\"request_id\":\"$(cat /proc/sys/kernel/random/uuid)\",\"changeset\":{\"changes\":[$1]}}"; }

field() { jq -r --arg f "$1" '.fields[] | select(.name == $f) | .value'; }

# ---- The page. ----

# The page says which command it is of and which process: a number it makes up when it starts.
page() {
    local start="n=\$(busybox head -c 8 /dev/urandom | busybox hexdump -ve '1/1 \"%02x\"'); echo $1 \$n >/www/index.html; exec busybox httpd -f -p [::]:8080 -h /www"
    jq -cn --arg image "example.test/page@sha256:$DIGEST" --arg start "$start" \
        '{op: "put", kind: "workload", name: "page", fields: {image: $image, command: ["/bin/busybox", "sh", "-c", $start], ports: [{port: 8080}], memory: "64Mi", stop_grace: "1s"}}'
}

look() { curl -s -g -m 2 "http://[$ADDRESS]:8080/"; }
says() { [ "$(look | cut -d' ' -f1)" = "$1" ]; }

# Every start of a sandbox so far, as INSTANCE GENERATION EXECUTION.
starts() { cat "$W/starts" 2>/dev/null || true; }
nothing_twice() {
    local twice
    twice=$(starts | cut -d' ' -f1,2 | sort | uniq -d)
    [ -z "$twice" ] || die "started twice: $twice"
}

ends_told() { [ -z "$(find "$W/state/x" -mindepth 1 -maxdepth 1 | sed 1d)" ]; }

# ---- The run. ----

[ "$(id -u)" = 0 ] || die "it needs root"
for tool in mkfs.erofs mkfs.ext4 nft ip jq curl busybox losetup file; do command -v "$tool" >/dev/null || die "there is no $tool"; done
[ -x "$RUNSC" ] || die "there is no runsc at $RUNSC"
for p in ngd ng-agent ng-super ng-fetch ng-edge ng-fakenode; do [ -x "$BIN/$p" ] || die "there is no $BIN/$p"; done
if [ "${ONLY:-}" = clean ]; then
    # Never on a machine this script did not make a node of: what it removes is any node's.
    [ -d "$W" ] || die "there is no $W here"
    clean
    exit 0
fi
[ ! -e "$W" ] && [ ! -e "$RUN" ] && [ -z "$(left)" ] || die "this machine has a node, or what is left of one: $(left)"
file -L "$(command -v busybox)" | grep -q 'statically linked' || die "busybox is not static"
trap finish EXIT
trap 'exit 1' INT TERM
# The programs in it are started by users of their own, who may enter and see no name.
mkdir -m 711 "$W" && mkdir -m 700 "$RUN"
docker -I
echo "$SETTINGS" >"$W/settings"
say "$(uname -m), $(nproc) CPUs, kernel $(uname -r), $("$RUNSC" --version | head -1)"

mkdir "$W/programs" "$W/image" "$W/image/bin" "$W/image/www" "$W/image/tmp"
cp "$BIN/ng-super" "$BIN/ng-fetch" "$BIN/ng-edge" "$W/programs/"
cat >"$W/programs/runsc" <<S
#!/bin/sh
# Writes down each start before it makes it.
case " \$* " in *" run "*)
    for bundle; do [ "\$before" = --bundle ] && break; before=\$bundle; done
    jq -r --arg x "\${bundle##*/}" '"\(.asked.id) \(.asked.generation) \(\$x)"' "$W/state/x/\${bundle##*/}/record" >>"$W/starts" ;;
esac
exec "$RUNSC" "\$@"
S
chmod +x "$W/programs/runsc"

cp -L "$(command -v busybox)" "$W/image/bin/busybox"
for a in sh httpd head hexdump sleep; do ln -s busybox "$W/image/bin/$a"; done
mkdir -p "$W/state/images"
mkfs.erofs --quiet "$W/page.erofs" "$W/image" >/dev/null
DIGEST=$(sha256sum "$W/page.erofs" | cut -d' ' -f1)
mv "$W/page.erofs" "$W/state/images/$DIGEST.erofs"
jq -cn --arg d "$DIGEST" --argjson bytes "$(stat -c %s "$W/state/images/$DIGEST.erofs")" \
    '{manifest: $d, sha256: $d, bytes: $bytes, config: {command: [], env: [{name: "PATH", value: "/bin"}], user: {uid: 0, gid: 0}, groups: [], stop_signal: 15, folder: "/", tmp_is_empty: true}}' \
    >"$W/state/images/$DIGEST.json"
# Who may run it is asked of the registry, and there is none: these words say that it was.
echo '[{"repository":"example.test/page","login":null}]' >"$W/state/images/$DIGEST.rights"

(umask 077 && head -c 32 /dev/urandom | od -An -vtx1 | tr -d ' \n' >"$W/root-key" && : >"$W/tokens")
TOKEN=$("$BIN/ngd" token add "$W/tokens" ann admin root never | tail -1)
start_ngd
until_so 20 "ngd does not listen: $(cat "$W/ngd.log")" grep -q listening "$W/ngd.log"
PIN=$(grep -oE 'authority [^,]*' "$W/ngd.log" | head -1 | cut -d' ' -f2)
grep -o 'features .*' "$W/ngd.log" | head -1 | sed 's/^/skeleton: ngd /'

(umask 077 && call POST /v1/node/add "{\"name\":\"one\",\"request_id\":\"$(cat /proc/sys/kernel/random/uuid)\"}" | jq -r .join >"$W/join")
start_agent
until_so 20 "the agent has no session" grep -q 'ng-agent: session' "$W/agent.log"
grep -o 'features .*' "$W/agent.log" | head -1 | sed 's/^/skeleton: ng-agent /'
say "1. the machine has joined"

T0=$(now)
apply "$(page one)" >/dev/null
T1=$(now)
found_instance() { call GET "/v1/objects?tenant=root&kind=instance" >"$W/instances" && jq -e 'length == 1' "$W/instances" >/dev/null; }
until_so 20 "no instance was made" found_instance
ADDRESS=$(jq '.[0]' "$W/instances" | field address)
until_so 30 "the page does not answer" says one
say "2. the page answers, $(($(now) - T1)) ms after the answer to apply, which took $((T1 - T0)) ms"
FIRST=$(look)
nothing_twice
if [ "${ONLY:-}" = page ]; then
    trap - EXIT
    say "left running: token $W/token, pin $W/pin, address $W/address"
    echo "$TOKEN" >"$W/token" && echo "$PIN" >"$W/pin" && echo "$ADDRESS" >"$W/address"
    exit 0
fi

mkfifo "$W/hold"
ulimit -n 8192
for sort in tcp node api; do
    # Its input never ends, so it holds them until it is killed.
    "$BIN/ng-fakenode" silent "127.0.0.1:$PORT" "$PIN" "$sort" 2000 <>"$W/hold" >"$W/silent" &
    CROWD=$!
    until_so 120 "2,000 silent connections ($sort) could not be opened" grep -q open "$W/silent"
    T0=$(now)
    call GET /v1/status >/dev/null
    T1=$(now)
    SESSIONS=$(grep -c 'ng-agent: session' "$W/agent.log")
    kill_one agent
    new_session() { [ "$(grep -c 'ng-agent: session' "$W/agent.log")" -gt "$SESSIONS" ]; }
    until_so 20 "no node can join beside 2,000 silent connections ($sort)" new_session
    say "3. with 2,000 silent connections ($sort): a request is answered in $((T1 - T0)) ms, a new agent has a session in $(($(now) - T1)) ms"
    kill "$CROWD"
    wait "$CROWD" 2>/dev/null || true
    CROWD=
done
nothing_twice
[ "$(look)" = "$FIRST" ] || die "the page is another process now"

(while :; do
    look >"$W/look" || echo "no answer" >>"$W/wrong"
    [ "$(cat "$W/look")" = "$FIRST" ] || cat "$W/look" >>"$W/wrong"
    echo >>"$W/looks"
    sleep 0.05
done) &
WATCHER=$!
for n in $(seq "$KILLS"); do
    pause 0 1500
    if [ $((n % 2)) = 0 ]; then kill_one ngd; else kill_one agent; fi
done
until_so 40 "the node has no session after the kills" bash -c "sleep 2; tail -1 '$W/agent.log' | grep -qv 'no session'"
kill "$WATCHER"
wait "$WATCHER" 2>/dev/null || true
WATCHER=
[ ! -e "$W/wrong" ] || die "the page did not stand: $(sort "$W/wrong" | uniq -c)"
nothing_twice
[ "$(starts | wc -l)" = 1 ] || die "the page was started $(starts | wc -l) times"
say "4. $KILLS kills while it stood, $((KILLS / 2)) of each: $(wc -l <"$W/looks") requests, each answered by the first process"

for n in $(seq "$KILLS"); do
    apply "$(page "n$n")" >/dev/null
    pause 0 400
    if [ $((n % 2)) = 0 ]; then kill_one ngd; else kill_one agent; fi
    until_so 60 "the command $n does not run" says "n$n"
    nothing_twice
done
found_instance
GENERATION=$(jq '.[0]' "$W/instances" | field generation)
[ "$GENERATION" = $((KILLS + 1)) ] || die "$KILLS new commands made $GENERATION generations"
[ "$(starts | wc -l)" = $((KILLS + 1)) ] || die "$((KILLS + 1)) generations had $(starts | wc -l) starts"
say "5. $KILLS kills while a new command started: generation $GENERATION, and as many starts"

until_so 20 "records of ended executions stay" ends_told
decided() { call GET "/v1/objects?tenant=root&kind=outcome" | jq -e 'length > 0 and all(.[]; any(.fields[]; .name == "state" and .value != "progressing"))' >/dev/null; }
until_so 60 "an outcome is never decided" decided
sleep 1
last() { call GET /v1/status | jq -r '.[] | select(.name == "last") | .value'; }
LAST=$(last)
sleep 15
[ "$(last)" = "$LAST" ] || die "at rest the store went from $LAST to $(last)"
say "6. 15 s at rest: no entry was written"

# An image that is nowhere is tried and leaves no end to tell. The agent is held while the set
# without the workload comes, so it reads it from a connection whose ngd is gone.
apply "$(jq -cn --arg image "example.test/page@sha256:$(printf '%064d' 0)" '{op: "put", kind: "workload", name: "missing", fields: {image: $image}}')" >/dev/null
until_so 20 "the missing image is not tried" grep -q 'did not start: ImageUnreachable' "$W/agent.log"
missing() { call GET "/v1/objects?tenant=root&kind=instance" | jq -r '.[] | select(.name | startswith("missing/0-"))' | field state; }
is() { [ "$(missing)" = "$1" ]; }
kill -STOP "$AGENT"
apply '{"op":"delete","kind":"workload","name":"missing"}' >/dev/null
until_so 10 "the deleted workload is still placed" is stopped
sleep 0.5
{ kill -9 "$NGD" && wait "$NGD"; } 2>/dev/null || true
LOST=$(grep -c 'no session' "$W/agent.log" || true)
kill -CONT "$AGENT"
lost_it() { [ "$(grep -c 'no session' "$W/agent.log")" -gt "$LOST" ]; }
until_so 20 "the agent has not seen that ngd is gone" lost_it
sleep 0.5
start_ngd
until_so 40 "a delete that a kill cut off is never finished" is ""
says "n$KILLS" || die "the page does not answer"
say "7. a delete that a kill of ngd cut off is finished"

OLD=$(look)
X=$(find "$W/state/x" -mindepth 1 -maxdepth 1)
{ kill -9 "$AGENT" && wait "$AGENT"; } 2>/dev/null || true
jq -c '.form = 999' "$X/record" >"$W/record"
mv "$W/record" "$X/record"
start_agent
another() { [ "$(look | cut -d' ' -f1)" = "${OLD% *}" ] && [ "$(look)" != "$OLD" ]; }
until_so 30 "the page is not started again" another
grep -q "${X##*/}.*its form is 999" "$W/agent.log" || die "the agent does not say that it ended $X"
[ ! -e "$X" ] && [ ! -e "$SLICE/i-${X##*/}" ] && [ ! -e "$SLICE/s-${X##*/}" ] || die "something is left of $X"
say "8. an execution whose record cannot be read was ended, and the page runs again"

# Ends the page as a fault of its own would. What answers after that is another process.
end_page() {
    OLD=$(look)
    echo 1 >"$SLICE/i-$(starts | tail -1 | cut -d' ' -f3)/cgroup.kill"
    until_so 5 "the page does not end" bash -c "! curl -s -g -m 1 'http://[$ADDRESS]:8080/' >/dev/null"
}
BEFORE=$(starts | wc -l)
T0=$(now)
{ kill -9 "$NGD" && wait "$NGD"; } 2>/dev/null || true
sleep 1
end_page
until_so 60 "the page is not started again by a node on its own" another
WAITED=$(($(now) - T0))
[ "$WAITED" -ge 30000 ] || die "a node without ngd started the page after $WAITED ms"
{ kill -9 "$AGENT" && wait "$AGENT"; } 2>/dev/null || true
end_page
T0=$(now)
start_agent
until_so 60 "the page is not started again by an agent that has never had a session" another
[ $(($(now) - T0)) -ge 30000 ] || die "an agent with no session started the page after $(($(now) - T0)) ms"
[ "$(starts | wc -l)" = $((BEFORE + 2)) ] || die "two ends without ngd made $(($(starts | wc -l) - BEFORE)) starts"
[ "$(starts | tail -3 | cut -d' ' -f1,2 | sort -u | wc -l)" = 1 ] || die "a node on its own started another generation"
[ "$(find "$W/state/x" -mindepth 1 -maxdepth 1 | wc -l)" = 3 ] || die "a node on its own does not keep the ends it has to tell"
AFTER=$(look)
ENDED=$(starts | tail -3 | head -2 | cut -d' ' -f3)
start_ngd
# Both are counted in the instance's row, whose generation stays. The node keeps their records for as
# long as it is asked for that generation.
counted() {
    found_instance || return 1
    local ends
    ends=$(jq '.[0]' "$W/instances" | field last_end | jq -r '.ends' | tr -d -)
    for x in $ENDED; do grep -qw "$x" <<<"$ends" || return 1; done
}
until_so 60 "the ends of the time without ngd are not told" counted
sleep 5
found_instance
[ "$(jq '.[0]' "$W/instances" | field generation)" = "$GENERATION" ] || die "the ends that were told made another generation"
[ "$(starts | wc -l)" = $((BEFORE + 2)) ] && [ "$(look)" = "$AFTER" ] || die "the ends that were told started something"
say "9. without ngd: the page started again after $WAITED ms, and again by a new agent; both ends were counted after, and started nothing"

# It serves what it fetched last, on IPv4 alone, so the node relays to it.
caller() {
    local start='busybox httpd -p 0.0.0.0:8080 -h /www; while :; do busybox wget -q -T 2 -O /tmp/got http://page:8080/ || echo nothing >/tmp/got; busybox mv /tmp/got /www/index.html; busybox sleep 0.1; done'
    jq -cn --arg image "example.test/page@sha256:$DIGEST" --arg start "$start" --argjson calls "$1" \
        '{op: "put", kind: "workload", name: "caller", fields: {image: $image, command: ["/bin/busybox", "sh", "-c", $start], calls: $calls, ports: [{port: 8080, ipv4: true}], memory: "64Mi", stop_grace: "1s"}}'
}
fetched() { [ "$(curl -s -g -m 2 "http://[$CALLER]:8080/")" = "$1" ]; }
BEFORE=$(starts | wc -l)
apply "$(caller '[]')" >/dev/null
found_caller() { CALLER=$(call GET "/v1/objects?tenant=root&kind=instance" | jq -r '.[] | select(.name | startswith("caller/"))' | field address) && [ -n "$CALLER" ]; }
until_so 20 "the caller has no instance" found_caller
until_so 30 "the caller does not answer, or reaches what it does not declare" fetched nothing
T0=$(now)
apply "$(caller '["page"]')" >/dev/null
until_so 10 "a declared call does not hold" fetched "$(look)"
T1=$(now)
apply "$(caller '[]')" >/dev/null
until_so 10 "a call that was taken away holds" fetched nothing
T2=$(now)
[ "$(starts | wc -l)" = $((BEFORE + 1)) ] || die "a changed call started something: $(starts | tail -3)"
say "10. another workload fetches the page by name $((T1 - T0)) ms after its call was applied, and no longer $((T2 - T1)) ms after that was taken away; it was started once"

apply '{"op":"delete","kind":"workload","name":"caller"}' >/dev/null
apply '{"op":"delete","kind":"workload","name":"page"}' >/dev/null
gone() { [ -z "$(left | grep -v -F -e "$BIN/" -e "process $NGD " -e "process $AGENT ")" ]; }
until_so 30 "something of the page is left" gone
! look >/dev/null || die "the page still answers"
audits() { grep 'causes missed since the start' "$W/ngd.log"; }
until_so 60 "no audit ran" audits >/dev/null
! audits | grep -v 'the start: 0$' || die "an audit found a cause that was missed"
found_none() { call GET "/v1/objects?tenant=root&kind=instance" | jq -e 'length == 0' >/dev/null; }
# After so many commands its controller's budget may hold the last decision about it, for 30 s.
until_so 45 "the instance is still in the store" found_none
kill "$AGENT" "$NGD"
wait "$AGENT" "$NGD" 2>/dev/null || true
AGENT='' NGD=''
[ -z "$(left)" ] || die "something is left on the machine"
say "11. deleted: no process, mount, loop device, namespace, link, rule, cgroup or folder of it is left"

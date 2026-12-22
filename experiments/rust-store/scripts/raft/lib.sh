#!/usr/bin/env bash
# Shared helpers for the three-member runs. Sourced by the other scripts, which run on one Linux
# machine with passwordless sudo. Each member runs in its own network namespace rsN with the
# address 10.77.0.N, joined to a bridge rsbr0 in the root namespace (10.77.0.254), where the
# client runs. A cut is an nftables table inside a member's namespace that drops traffic to and
# from the other members; the client can still reach the member.
#
#   BIN   the rstore binary            (default ~/rust-raft-spike/src/target/release/rstore)
#   LG    the Go client, built for linux (default ~/rust-raft-spike/bin/loadgen)
#   D     the data folder for a run     (set by the caller)
set -euo pipefail

BIN=${BIN:-$HOME/rust-raft-spike/src/target/release/rstore}
LG=${LG:-$HOME/rust-raft-spike/bin/loadgen}
PEERS=1=10.77.0.1,2=10.77.0.2,3=10.77.0.3,4=10.77.0.4
ADDRS=1=10.77.0.1:7000,2=10.77.0.2:7000,3=10.77.0.3:7000
MEMBER_FLAGS=${MEMBER_FLAGS:-}

ip_of() { echo "10.77.0.$1"; }

net_up() {
  sudo ip link add rsbr0 type bridge 2>/dev/null || true
  sudo ip addr replace 10.77.0.254/24 dev rsbr0
  sudo ip link set rsbr0 up
  for i in "$@"; do
    if ! sudo ip netns list | grep -qw "rs$i"; then
      sudo ip netns add "rs$i"
      sudo ip link add "rs$i-h" type veth peer name "rs$i-n" netns "rs$i"
      sudo ip link set "rs$i-h" master rsbr0 up
      sudo ip netns exec "rs$i" ip addr add "10.77.0.$i/24" dev "rs$i-n"
      sudo ip netns exec "rs$i" ip link set "rs$i-n" up
      sudo ip netns exec "rs$i" ip link set lo up
    fi
  done
}

net_down() {
  for i in 1 2 3 4 5; do
    sudo ip netns del "rs$i" 2>/dev/null || true
    sudo ip link del "rs$i-h" 2>/dev/null || true
  done
  sudo ip link del rsbr0 2>/dev/null || true
}

# start N [extra flags...]: starts member N in its namespace, as this user, logging to D/mN.log.
start() {
  local i=$1; shift
  mkdir -p "$D/m$i"
  rm -f "$D/m$i/pid" "$D/m$i/kvmember.addr"
  sudo ip netns exec "rs$i" sudo -u "$USER" -- "$BIN" run --id "$i" --dir "$D/m$i" --peers "$PEERS" $MEMBER_FLAGS "$@" >>"$D/m$i.log" 2>&1 &
  disown
  local t0=$(date +%s%N)
  until [ -s "$D/m$i/kvmember.addr" ]; do
    sleep 0.02
    if [ $(( ($(date +%s%N) - t0) / 1000000 )) -gt 120000 ]; then echo "member $i did not start in 120 s"; tail -5 "$D/m$i.log"; return 1; fi
  done
  echo $(( ($(date +%s%N) - t0) / 1000000 ))
}

pid_of() { cat "$D/m$1/pid"; }
kill9() { kill -9 "$(pid_of "$1")" 2>/dev/null || true; }
stop() { local p; p=$(pid_of "$1" 2>/dev/null) || return 0; kill "$p" 2>/dev/null || true; while kill -0 "$p" 2>/dev/null; do sleep 0.05; done; }

status() { curl -s -m 2 "http://10.77.0.$1:7000/status" || echo '{}'; }
field() { status "$1" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('$2',''))" 2>/dev/null || true; }

# leader: the id the members agree leads, from the first member that answers.
leader() {
  local i l
  for i in "$@"; do
    l=$(field "$i" Leader)
    if [ -n "$l" ] && [ "$l" != 0 ] && [ "$(field "$l" State)" = Leader ]; then echo "$l"; return; fi
  done
  echo 0
}

wait_leader() {
  local t0=$(date +%s) l
  while :; do
    l=$(leader "$@")
    [ "$l" != 0 ] && { echo "$l"; return; }
    [ $(( $(date +%s) - t0 )) -gt 30 ] && { echo 0; return; }
    sleep 0.1
  done
}

# wait_applied N... : until every named member has applied the leader's last log index.
wait_applied() {
  local t0=$(date +%s) l want i ok
  while :; do
    l=$(leader "$@"); want=$(field "$l" LastLog); ok=1
    for i in "$@"; do [ "$(field "$i" Applied)" = "$want" ] || ok=0; done
    [ $ok = 1 ] && [ -n "$want" ] && return 0
    [ $(( $(date +%s) - t0 )) -gt 120 ] && { echo "members did not catch up in 120 s"; return 1; }
    sleep 0.2
  done
}

# cut_off N: drop all traffic between member N and the other members. heal N: remove the drop.
cut_off() {
  local i=$1 others="" j
  for j in 1 2 3 4; do [ "$j" != "$i" ] && others="$others${others:+, }10.77.0.$j"; done
  sudo ip netns exec "rs$i" nft -f - <<EOF
table inet rscut {
  chain in { type filter hook input priority 0; policy accept; ip saddr { $others } drop; }
  chain out { type filter hook output priority 0; policy accept; ip daddr { $others } drop; }
}
EOF
}
heal() { sudo ip netns exec "rs$1" nft delete table inet rscut 2>/dev/null || true; }

# digests N...: stops the named members and prints each one's kv digest.
digests() {
  local i
  for i in "$@"; do stop "$i"; done
  for i in "$@"; do echo "member $i: $("$BIN" digest --db "$D/m$i/state.db")"; done
}

# same_digest N...: the digests printed by digests, all equal.
same_digest() { [ "$(digests "$@" | awk '{print $5}' | sort -u | wc -l)" = 1 ]; }

stop_all() { local i; for i in 1 2 3 4; do [ -f "$D/m$i/pid" ] && stop "$i"; done; return 0; }

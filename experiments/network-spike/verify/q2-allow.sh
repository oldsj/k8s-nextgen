#!/bin/bash
# Part 2, point 2: allow lists from declared dependencies on the forward path, keyed by the instance's
# interface, on both the caller's node (egress) and the target's node (ingress). With conntrack, and
# without it (notrack, stateless rules that match replies by reversing the same sets).
# A = i11 (n1) declares "calls L:9000" (L = i21 on n2, TCP echo). B = i12 (n1) declares nothing.
. "$(dirname "$0")/lib.sh"
A=$P:1::11 B=$P:1::12 L=$P:1::21
table() { # table MODE  (ct | stateless | stateless-nosyn)
  local mode=$1 est="" raw="" rev_e="" rev_i="" syn="tcp flags & (syn|ack) != syn"
  [ $mode = ct ] && est="ct state established,related accept"
  [ $mode != ct ] && raw="chain notrk { type filter hook prerouting priority raw; ip6 saddr $P::/48 ip6 daddr $P::/48 notrack; }
    chain notrkout { type filter hook output priority raw; ip6 saddr $P::/48 ip6 daddr $P::/48 notrack; }"
  [ $mode = stateless-nosyn ] && syn=""
  [ $mode != ct ] && rev_e="ip6 daddr . iifname . th sport @allow_in $syn return" && rev_i="oifname . ip6 saddr . th sport @allow_out $syn return"
  echo "flush ruleset
table inet mesh {
  set allow_out { type ifname . ipv6_addr . inet_service; }
  set allow_in  { type ipv6_addr . ifname . inet_service; }
  $raw
  chain fwdc {
    type filter hook forward priority filter; policy accept;
    $est
    icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem } accept
    iifname \"vi*\" jump deps_out
    oifname \"vi*\" jump deps_in
  }
  chain deps_out {
    iifname . ip6 daddr . th dport @allow_out return
    $rev_e
    counter reject with icmpv6 type admin-prohibited
  }
  chain deps_in {
    ip6 saddr . oifname . th dport @allow_in return
    $rev_i
    meta l4proto tcp counter reject with tcp reset
    counter reject with icmpv6 type admin-prohibited
  }
}"; }
load() { local mode=$1
  on 1 "nft -f - <<'EOF'
$(table $mode)
EOF
nft add element inet mesh allow_out '{ \"vi11\" . $L . 9000, \"vi11\" . $L . 7777, \"vi11\" . $L . 7778, \"vi11\" . $L . 7779 }'"
  on 2 "nft -f - <<'EOF'
$(table $mode)
EOF
nft add element inet mesh allow_in '{ $A . \"vi21\" . 9000, $A . \"vi21\" . 7777, $A . \"vi21\" . 7778, $A . \"vi21\" . 7779 }'"
}
call() { # call NS DST [extra socat opts]
  on ${1:1:1} "echo hi | timeout 3 ip netns exec $1 socat -t1 - TCP6:[$2]:9000$3 2>&1 | sed 's/.*E //' | head -1"; }
ctrs() { on $1 "nft list chain inet mesh $2 | grep -o 'packets [0-9]*' | head -1"; }
SP=7776
for mode in ct stateless-nosyn stateless; do
  SP=$((SP+1))
  echo "=== mode: $mode"
  load $mode
  echo "A -> L:9000 (declared):          $(call i11 $L)"
  echo "B -> L:9000 (not declared):      $(call i12 $L)   [n1 egress rejects: $(ctrs 1 deps_out)]"
  on 1 "nft flush chain inet mesh deps_out"
  echo "B -> L with n1's egress rules gone (a node that skips its own rules): $(call i12 $L)   [n2 ingress rejects: $(ctrs 2 deps_in)]"
  load $mode
  echo "L -> A:9000 from source port $SP, a declared port of L (the target opens a connection to its caller): $(call i21 $A ,bind=[$L]:$SP)"
  t0=$(date +%s.%N)
  on 1 "nft add element inet mesh allow_out '{ \"vi12\" . $L . 9000 }'" ; on 2 "nft add element inet mesh allow_in '{ $B . \"vi21\" . 9000 }'"
  echo "B -> L right after its declaration is pushed to both ends: $(call i12 $L)  (push + call took $(echo "$(date +%s.%N) - $t0" | bc | cut -c1-5) s from the laptop)"
done
echo "=== cost, indicative: iperf3 between two instances on n1 (i11 -> i12, forward path veth to veth), 5 s each"
on 1 "nohup ip netns exec i12 iperf3 -s -B $B -p 5201 >/dev/null 2>&1 &"; sleep 0.5
for mode in none ct stateless; do
  if [ $mode = none ]; then on 1 "nft flush ruleset"; else
    on 1 "nft -f - <<'EOF'
$(table $mode)
EOF
nft add element inet mesh allow_out '{ \"vi11\" . $B . 5201 }'; nft add element inet mesh allow_in '{ $A . \"vi12\" . 5201 }'"; fi
  echo "$mode: $(on 1 "ip netns exec i11 iperf3 -c $B -p 5201 -t 5 -f m | grep sender | awk '{print \$7, \$8}'")"
done
on 1 "pkill -f 'iperf3 -s -B $B'; nft flush ruleset"; on 2 "nft flush ruleset"

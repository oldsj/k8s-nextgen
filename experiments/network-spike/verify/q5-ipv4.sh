#!/bin/bash
# Part 2, point 5: IPv4 at the edges on a real node (n1).
#  (a) outbound SNAT from the instance's node-local IPv4 (100.64.1.11), with a declared-outbound set.
#  (b) an IPv4 alias for a declared dependency, translated in the kernel by Jool SIIT (NAT46) with an
#      explicit address map (EAMT): alias 100.64.255.1 <-> L = P:1::21 (on n2), and the caller's IPv4
#      100.64.1.11 <-> A' = P:1:4::11, a second IPv6 address of instance A placed with it.
#      Also shown: why A' and not A's own address P:1::11.
. "$(dirname "$0")/lib.sh"
A=$P:1::11 A2=$P:1:4::11 L=$P:1::21
on 1 "nft flush ruleset; jool_siit instance remove nat46 2>/dev/null; true"
c4() { on 1 "ip netns exec i11 curl -4 -s -o /dev/null -m 4 -w '%{http_code} in %{time_total}s' https://$1/ 2>&1; echo \" exit \$?\""; }
echo "== (a) SNAT"
echo "no rules, 1.1.1.1:443: $(c4 1.1.1.1)"
on 1 "nft -f - <<'EOF'
table ip edge {
  set declared { type ipv4_addr . inet_service; elements = { 1.1.1.1 . 443 } }
  chain post { type nat hook postrouting priority srcnat; ip saddr 100.64.0.0/10 oifname \"eth0\" masquerade; }
  chain fwdc {
    type filter hook forward priority filter; policy accept;
    iifname \"vi*\" oifname \"eth0\" ip daddr . tcp dport @declared accept
    iifname \"vi*\" oifname \"eth0\" counter reject with icmp type admin-prohibited
  }
}
EOF"
echo "masquerade + declared set, 1.1.1.1:443 (declared): $(c4 1.1.1.1)"
echo "masquerade + declared set, 9.9.9.9:443 (undeclared): $(c4 9.9.9.9)"
echo "== (b) NAT46 with Jool SIIT"
on 1 "modprobe jool_siit; jool_siit instance add nat46 --netfilter
  jool_siit -i nat46 eamt add $L/128 100.64.255.1/32
  jool_siit -i nat46 eamt add $A2/128 100.64.1.11/32
  jool_siit -i nat46 eamt display"
# n2 must accept A' from n1: A' is placed with A, so it is in n1's AllowedIPs like A.
on 2 "wg set wg0 peer $(wgpub 1) allowed-ips $P::1/128,$A/128,$P:1::12/128,$A2/128"
on 2 "pkill -f 'socat TCP6-LISTEN:5432'; nohup ip netns exec i21 socat TCP6-LISTEN:5432,bind=[$L],fork,reuseaddr SYSTEM:'echo from \$SOCAT_PEERADDR' > /dev/null 2>&1 &"; sleep 0.5
echo "IPv4-only client in i11 -> 100.64.255.1:5432: $(on 1 "echo hi | ip netns exec i11 socat -t1 - TCP4:100.64.255.1:5432 2>&1")"
echo "SNAT to the internet with Jool loaded (1.1.1.1:443): $(c4 1.1.1.1)"
on 1 "jool_siit -i nat46 stats display 2>/dev/null | head -5"
echo "-- round trips, 2000 on one connection: IPv6 direct vs through the alias"
cat > $STATE/rt.py <<'PY'
import socket,sys,time
fam=socket.AF_INET6 if ':' in sys.argv[1] else socket.AF_INET
s=socket.socket(fam); s.connect((sys.argv[1],int(sys.argv[2]))); s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY,1)
n=2000; t=time.time()
for i in range(n): s.sendall(b'x'); s.recv(10)
print(f"{1e6*(time.time()-t)/n:.0f} us per round trip")
PY
limactl copy $STATE/rt.py ${VMS[0]}:/tmp/rt.py
on 2 "nohup ip netns exec i21 socat TCP6-LISTEN:5433,bind=[$L],fork,reuseaddr PIPE > /dev/null 2>&1 &"; sleep 0.5
for k in 1 2 3; do echo "direct IPv6: $(on 1 "ip netns exec i11 python3 /tmp/rt.py $L 5433")   alias via Jool: $(on 1 "ip netns exec i11 python3 /tmp/rt.py 100.64.255.1 5433")"; done
echo "-- the collision if the caller's IPv4 maps to its own address A instead of A'"
on 1 "jool_siit -i nat46 eamt remove $A2/128 100.64.1.11/32; jool_siit -i nat46 eamt add $A/128 100.64.1.11/32"
echo "IPv4 client via alias: $(on 1 "echo hi | ip netns exec i11 socat -t1 - TCP4:100.64.255.1:5432 2>&1")"
echo "A's native IPv6 connection to L: $(on 1 "echo hi | timeout 4 ip netns exec i11 socat -t2 - TCP6:[$L]:5432 2>&1 | head -1"; echo " (exit $?)")"
on 1 "jool_siit instance remove nat46; nft flush ruleset"
on 2 "pkill -f 'socat TCP6-LISTEN'; wg set wg0 peer $(wgpub 1) allowed-ips $P::1/128,$A/128,$P:1::12/128"

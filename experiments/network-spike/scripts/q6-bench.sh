#!/bin/bash
# Q6: WireGuard vs kernel ESP-in-UDP (AES-256-GCM) vs plain, between two pods, same inner MTU 1300.
# Needs net-bench-a/-b running (manifests/gen-bench.sh | kubectl apply -f -). Usage: q6-bench.sh [secs] [repeats]
. "$(dirname "$0")/lib.sh"
SECS=${1:-20} REP=${2:-2}   # 3 tunnels x 2 stream counts x REP runs must fit a 10-minute hold
bx() { p=$1; shift; kc exec "net-$p" -- sh -c "$*"; }
for p in bench-a bench-b; do until bx $p 'test -f /tmp/ready' 2>/dev/null; do sleep 2; done; done
IA=$(kc get pod net-bench-a -o jsonpath='{.status.podIP}'); IB=$(kc get pod net-bench-b -o jsonpath='{.status.podIP}')
GW=$(bx bench-a "ip route show default | awk '{print \$3}'")
kc cp "$STATE/agent" net-bench-a:/usr/local/bin/agent >/dev/null; kc cp "$STATE/agent" net-bench-b:/usr/local/bin/agent >/dev/null
K1=0x$(od -An -N36 -tx1 /dev/urandom | tr -d ' \n'); K2=0x$(od -An -N36 -tx1 /dev/urandom | tr -d ' \n')
setup() { # setup <me> <myIP> <peerIP> <i> <j> <spi-out> <spi-in> <key-out> <key-in>
  local me=$1 mi=$2 pi=$3 i=$4 j=$5
  bx $me "chmod +x /usr/local/bin/agent; ip link del wg0 2>/dev/null; ip xfrm state flush; ip xfrm policy flush; ip link del inner0 2>/dev/null; true
    ip route replace $pi/32 via $GW dev eth0 mtu 1370
    wg genkey > /tmp/wg.key; wg pubkey < /tmp/wg.key > /tmp/wg.pub
    ip link add wg0 type wireguard; wg set wg0 private-key /tmp/wg.key listen-port 51820
    ip -6 addr add fd00:77::$i/128 dev wg0; ip link set wg0 mtu 1300 up; ip -6 route add fd00:77::$j/128 dev wg0
    ip link add inner0 type dummy; ip link set inner0 up; ip -6 addr add fd00:88::$i/128 dev inner0 nodad
    ip xfrm state add src $mi dst $pi proto esp spi $6 reqid $6 mode tunnel encap espinudp 4500 4500 0.0.0.0 aead 'rfc4106(gcm(aes))' $8 128 flag af-unspec
    ip xfrm state add src $pi dst $mi proto esp spi $7 reqid $7 mode tunnel encap espinudp 4500 4500 0.0.0.0 aead 'rfc4106(gcm(aes))' $9 128 flag af-unspec
    ip xfrm policy add src fd00:88::$i/128 dst fd00:88::$j/128 dir out tmpl src $mi dst $pi proto esp reqid $6 mode tunnel
    ip xfrm policy add src fd00:88::$j/128 dst fd00:88::$i/128 dir in tmpl src $pi dst $mi proto esp reqid $7 mode tunnel
    ip -6 route add fd00:88::$j/128 dev eth0 mtu 1300 src fd00:88::$i
    (nohup agent espudp > /tmp/espudp.log 2>&1 &)
    pkill iperf3; (nohup iperf3 -s > /tmp/iperfs.log 2>&1 &)"
}
setup bench-a $IA $IB 1 2 0x101 0x102 $K1 $K2
setup bench-b $IB $IA 2 1 0x102 0x101 $K2 $K1
bx bench-a "wg set wg0 peer $(bx bench-b 'cat /tmp/wg.pub') endpoint $IB:51820 allowed-ips fd00:77::2/128"
bx bench-b "wg set wg0 peer $(bx bench-a 'cat /tmp/wg.pub') endpoint $IA:51820 allowed-ips fd00:77::1/128"
sleep 1
echo "checks: wg $(bx bench-a 'ping -c2 -W1 -M do -s 1252 fd00:77::2 | grep -o "[0-9]* received"'), esp $(bx bench-a 'ping -c2 -W1 -M do -s 1252 -I fd00:88::1 fd00:88::2 | grep -o "[0-9]* received"'), plain $(bx bench-a "ping -c2 -W1 $IB | grep -o '[0-9]* received'")"
bx bench-a "grep -c ^cpu /proc/stat" | sed 's/^/cpus visible in \/proc\/stat: /'
cpu() { bx $1 "cat /sys/fs/cgroup/cpu.stat | awk '/usage_usec|throttled_usec/{printf \"%s \", \$2}'"; }
host() { bx bench-a "head -1 /proc/stat | awk '{print \$2+\$3+\$4+\$7+\$8, \$5+\$6}'"; } # busy, idle (jiffies)
lock_take
h0=($(host)); sleep $SECS; h1=($(host))
echo "host busy CPU s over $SECS s with no test running (other tracks' load): $(echo "(${h1[0]}-${h0[0]})/100" | bc -l | cut -c1-5)"
echo "| Tunnel | Streams | Run | Gbit/s (receiver) | Retransmits | Sender pod CPU s | Sender throttled s | Receiver pod CPU s | Host busy CPU s (all 24 vCPU) |"
echo "|---|---|---|---|---|---|---|---|---|"
for mode in plain wg esp; do
  case $mode in plain) T=$IB; B=$IA;; wg) T=fd00:77::2; B=fd00:77::1;; esp) T=fd00:88::2; B=fd00:88::1;; esac
  for P in 1 4; do for r in $(seq 1 $REP); do
    a0=($(cpu bench-a)); b0=($(cpu bench-b)); h0=($(host))
    out=$(bx bench-a "iperf3 -c $T -B $B -P $P -t $SECS -f g" | grep -E '(SUM|^\[ *[0-9]+\]).*(sender|receiver)')
    a1=($(cpu bench-a)); b1=($(cpu bench-b)); h1=($(host))
    gb=$(echo "$out" | grep receiver | tail -1 | awk '{for(i=1;i<=NF;i++) if($i=="Gbits/sec") print $(i-1)}')
    rt=$(echo "$out" | grep sender | tail -1 | awk '{for(i=1;i<=NF;i++) if($i=="Gbits/sec") print $(i+1)}')
    printf "| %s | %s | %s | %s | %s | %.1f | %.1f | %.1f | %.1f |\n" $mode $P $r "$gb" "$rt" \
      $(echo "(${a1[0]}-${a0[0]})/1000000" | bc -l) $(echo "(${a1[1]}-${a0[1]})/1000000" | bc -l) \
      $(echo "(${b1[0]}-${b0[0]})/1000000" | bc -l) $(echo "(${h1[0]}-${h0[0]})/100" | bc -l)
  done; done
done
echo "plain UDP, 1300-byte datagrams, unlimited rate, $SECS s: $(bx bench-a "iperf3 -c $IB -u -b 0 -l 1300 -t $SECS" | grep receiver)"
lock_drop

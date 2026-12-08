#!/bin/bash
# Part 2, point 6: WireGuard against kernel IPsec (ESP, AES-256-GCM, route-based with an xfrm
# interface; raw ESP and ESP-in-UDP), iperf3 between n1 and n2, 1 and 4 streams, REP runs each.
# CPU: guest busy CPU-seconds from /proc/stat on each VM (2 vCPU each), and host-side CPU-seconds of
# each VM's Virtualization.framework process plus Lima's userspace network switch (the underlay).
# Indicative only: two VMs on one laptop, a userspace switch as the underlay, arm64 with AES
# instructions (ARMv8 crypto extensions) inside the guests, no NIC.
# Usage: q6-bench.sh [secs] [repeats]     Host PIDs come from VZPIDS="pid1 pid2" and USERNET_PID.
. "$(dirname "$0")/lib.sh"
SECS=${1:-10} REP=${2:-3}
U1=$(uip 1) U2=$(uip 2)
K1=0x$(od -An -N36 -tx1 /dev/urandom | tr -d ' \n'); K2=0x$(od -An -N36 -tx1 /dev/urandom | tr -d ' \n')
esp() { # esp N MY PEER SPI_OUT SPI_IN KEY_OUT KEY_IN i j ENCAP
  on $1 "ip link del ipsec0 2>/dev/null; ip xfrm state flush; ip xfrm policy flush; pkill -f 'agent espudp'; true
  ip link add ipsec0 type xfrm dev eth0 if_id 42; ip link set ipsec0 mtu 1420 up
  ip -6 addr add $P:fffe::$8/128 dev ipsec0 nodad; ip -6 route add $P:fffe::$9/128 dev ipsec0 src $P:fffe::$8
  ip xfrm state add src $2 dst $3 proto esp spi $4 reqid 42 mode tunnel if_id 42 ${10} aead 'rfc4106(gcm(aes))' $6 128 flag af-unspec
  ip xfrm state add src $3 dst $2 proto esp spi $5 reqid 43 mode tunnel if_id 42 ${10} aead 'rfc4106(gcm(aes))' $7 128 flag af-unspec
  ip xfrm policy add src ::/0 dst ::/0 dir out if_id 42 tmpl src $2 dst $3 proto esp reqid 42 mode tunnel
  ip xfrm policy add src ::/0 dst ::/0 dir in if_id 42 tmpl src $3 dst $2 proto esp reqid 43 mode tunnel
  ${10:+nohup agent espudp > /tmp/espudp.log 2>&1 &}"
}
setup_esp() { local enc=$1
  esp 1 $U1 $U2 0x201 0x202 $K1 $K2 1 2 "$enc"; esp 2 $U2 $U1 0x202 0x201 $K2 $K1 2 1 "$enc"; sleep 0.5; }
gcpu() { on $1 "head -1 /proc/stat | awk '{print \$2+\$3+\$4+\$7+\$8+\$9}'"; }   # busy jiffies, all vCPUs
hcpu() { ps -o time= -p $1 | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else print $1*3600+$2*60+$3+$4/100 }'; }
on 2 "pkill iperf3; nohup iperf3 -s > /tmp/iperfs.log 2>&1 &"
setup_esp ""
echo "checks: wg $(on 1 "ping -c2 -W1 -M do -s 1372 $P::2 | grep -o '[0-9]* received'"), esp $(on 1 "ping -c2 -W1 -M do -s 1372 $P:fffe::2 | grep -o '[0-9]* received'"), plain $(on 1 "ping -c2 -W1 $U2 | grep -o '[0-9]* received'")"
on 1 "ip -s xfrm state | grep -A0 -m2 'lifetime current' ; ip -s xfrm state | awk '/bytes/' | head -2"
echo "| Tunnel | Streams | Run | Gbit/s (receiver) | Retransmits | n1 guest busy CPU-s | n2 guest busy CPU-s | n1 VM host CPU-s | n2 VM host CPU-s | userspace switch host CPU-s |"
echo "|---|---|---|---|---|---|---|---|---|---|"
read V1 V2 <<<"$VZPIDS"
for mode in plain wg esp espudp; do
  case $mode in plain) T=$U2 B=$U1;; wg) T=$P::2 B=$P::1;; esp) T=$P:fffe::2 B=$P:fffe::1;; espudp) setup_esp "encap espinudp 4500 4500 0.0.0.0"; T=$P:fffe::2 B=$P:fffe::1;; esac
  for S in 1 4; do for r in $(seq 1 $REP); do
    a0=$(gcpu 1) b0=$(gcpu 2) h1=$(hcpu $V1) h2=$(hcpu $V2) hu=$(hcpu $USERNET_PID)
    out=$(on 1 "iperf3 -c $T -B $B -P $S -t $SECS -f g" | grep -E '(SUM|^\[ *[0-9]+\]).*(sender|receiver)')
    a1=$(gcpu 1) b1=$(gcpu 2) g1=$(hcpu $V1) g2=$(hcpu $V2) gu=$(hcpu $USERNET_PID)
    gb=$(echo "$out" | grep receiver | tail -1 | awk '{for(i=1;i<=NF;i++) if($i=="Gbits/sec") print $(i-1)}')
    rt=$(echo "$out" | grep sender | tail -1 | awk '{for(i=1;i<=NF;i++) if($i=="Gbits/sec") print $(i+1)}')
    printf "| %s | %s | %s | %s | %s | %.1f | %.1f | %.1f | %.1f | %.1f |\n" $mode $S $r "$gb" "$rt" \
      $(echo "($a1-$a0)/100" | bc -l) $(echo "($b1-$b0)/100" | bc -l) $(echo "$g1-$h1" | bc -l) $(echo "$g2-$h2" | bc -l) $(echo "$gu-$hu" | bc -l)
  done; done
done
on 1 "ip -s xfrm state | awk '/current/{getline; print}' | head -2"
for i in 1 2; do on $i "ip link del ipsec0; ip xfrm state flush; ip xfrm policy flush; pkill -f 'agent espudp'; pkill iperf3; true"; done

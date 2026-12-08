#!/usr/bin/env bash
# net.sh init | cut A B | cutc A | healc A | heal [A B] | show
# Cuts are iptables DROP rules in a SPIKE chain inside the guests (not a real switch).
# Never drops the gateway except TCP port 8765 (the controller C).
source "$(dirname "$0")/lib.sh"
IPF=$STATE/ips.env
[ -f "$IPF" ] || { for n in 1 2 3; do echo "IP$n=$(vmip $n)"; done > "$IPF"; }
source "$IPF"
ipof() { eval echo \$IP$1; }
case "$1" in
init)
  for n in 1 2 3; do vm $n 'iptables -N SPIKE 2>/dev/null; iptables -F SPIKE; iptables -C INPUT -j SPIKE 2>/dev/null || iptables -I INPUT -j SPIKE; iptables -C OUTPUT -j SPIKE 2>/dev/null || iptables -I OUTPUT -j SPIKE'; done
  : > $STATE/cut-c ;;
cut)
  A=$2 B=$3; IA=$(ipof $A) IB=$(ipof $B)
  vm $A "iptables -A SPIKE -s $IB -j DROP; iptables -A SPIKE -d $IB -j DROP; echo \$(date +%s.%N) cut $A-$B >> /var/tmp/net.log" &
  vm $B "iptables -A SPIKE -s $IA -j DROP; iptables -A SPIKE -d $IA -j DROP; echo \$(date +%s.%N) cut $A-$B >> /var/tmp/net.log" &
  wait ;;
heal2)  # heal one pair
  A=$2 B=$3; IA=$(ipof $A) IB=$(ipof $B)
  vm $A "iptables -D SPIKE -s $IB -j DROP; iptables -D SPIKE -d $IB -j DROP; echo \$(date +%s.%N) heal $A-$B >> /var/tmp/net.log" &
  vm $B "iptables -D SPIKE -s $IA -j DROP; iptables -D SPIKE -d $IA -j DROP; echo \$(date +%s.%N) heal $A-$B >> /var/tmp/net.log" &
  wait ;;
cutc)
  A=$2; vm $A "iptables -A SPIKE -p tcp --dport 8765 -j DROP; echo \$(date +%s.%N) cutc $A >> /var/tmp/net.log"; echo $A >> $STATE/cut-c ;;
healc)
  A=$2; vm $A "iptables -D SPIKE -p tcp --dport 8765 -j DROP; echo \$(date +%s.%N) healc $A >> /var/tmp/net.log"; grep -v "^$A\$" $STATE/cut-c > $STATE/cut-c.tmp; mv $STATE/cut-c.tmp $STATE/cut-c ;;
heal)
  for n in 1 2 3; do vm $n 'iptables -F SPIKE; echo $(date +%s.%N) heal-all >> /var/tmp/net.log' & done; wait; : > $STATE/cut-c ;;
show)
  for n in 1 2 3; do echo "== $n"; vm $n 'iptables -S SPIKE'; done ;;
esac

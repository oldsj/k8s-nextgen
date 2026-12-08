# Sourced by every verify script. Three Lima VMs on the laptop are the nodes n1..n3.
# VM names come from the environment (default: the storage spike's three VMs, reused).
VERIFY=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VMS=(${VMS:-nextgen-drbd-1 nextgen-drbd-2 nextgen-drbd-3})
STATE=${STATE:-/tmp/network-verify-state}
mkdir -p "$STATE"
# The cluster's random ULA /48, made once and kept outside the repository.
if [ ! -s "$STATE/prefix" ]; then
  r=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')
  echo "fd${r:0:2}:${r:2:4}:${r:6:4}" > "$STATE/prefix"
fi
P=$(cat "$STATE/prefix")
# on N 'script'  : run a bash script as root on node N (1..3); the prefix is exported as $P.
on() { local n=$1; shift; { echo "P=$P; set -o pipefail"; echo "$*"; } | limactl shell "${VMS[$((n-1))]}" sudo bash -s; }
# onbg N name 'cmd' : start cmd in the background on node N, output in /tmp/name.log
onbg() { local n=$1 name=$2; shift 2; on $n "[ -f /tmp/$name.pid ] && kill \$(cat /tmp/$name.pid) 2>/dev/null; nohup bash -c '$*' > /tmp/$name.log 2>&1 & echo \$! > /tmp/$name.pid"; }
onstop() { on $1 "[ -f /tmp/$2.pid ] && kill -INT \$(cat /tmp/$2.pid) 2>/dev/null; pkill -INT -P \$(cat /tmp/$2.pid 2>/dev/null) 2>/dev/null; rm -f /tmp/$2.pid; true"; }
uip() { cat "$STATE/ip.n$1"; }       # underlay IPv4 of node N
wgpub() { cat "$STATE/pub.n$1"; }    # WireGuard public key of node N
# scrub: replace the prefix and underlay addresses in output before it is written to the repository.
scrub() { sed -e "s/$P/P/g" -e "s/$(cat $STATE/ip.n1 2>/dev/null || echo NONE)/U1/g" -e "s/$(cat $STATE/ip.n2 2>/dev/null || echo NONE)/U2/g" -e "s/$(cat $STATE/ip.n3 2>/dev/null || echo NONE)/U3/g" -e 's/192\.168\.[0-9]*\.[0-9]*/U/g'; }

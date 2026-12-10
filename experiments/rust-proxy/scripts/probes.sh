#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, after `cargo build --release` in probes/. Runs each
# probe as root, shows what the machine then holds with the usual tools, and removes it.
set -uo pipefail
cd "$(dirname "$0")/../probes"
P=target/release/probes
clean() {
  sudo ip link del rpprobe0 2>/dev/null; sudo ip link del rpprobeh 2>/dev/null
  sudo ip netns del rp-probe 2>/dev/null; sudo ip link del rpwg0 2>/dev/null
  sudo nft delete table inet rp_probe 2>/dev/null; true
}
clean

echo "== netlink"
sudo $P netlink
ip -6 -o addr show dev rpprobe0 scope global
ip -6 route show dev rpprobeh | grep fd00
sudo ip -n rp-probe -o link show | awk '{print "in the namespace:", $2}'

echo "== wg"
sudo $P wg
ip -d link show rpwg0 2>/dev/null | grep -c wireguard | sed 's/^/wireguard links left: /'

echo "== dns"
sudo $P dns & sleep 1
for q in "declared.example A" "declared.example AAAA" "other.example A"; do
  set -- $q
  printf '%s %s udp: ' "$1" "$2"; dig +short +tries=1 +time=2 -p 5399 @127.0.0.1 "$1" "$2" | tr '\n' ' '; dig +tries=1 +time=2 -p 5399 @127.0.0.1 "$1" "$2" | grep -o 'status: [A-Z]*'
done
printf 'declared.example A tcp: '; dig +tcp +short +tries=1 +time=2 -p 5399 @127.0.0.1 declared.example A
sudo pkill -x probes

echo "== nft"
sudo $P nft
sudo nft list table inet rp_probe
clean

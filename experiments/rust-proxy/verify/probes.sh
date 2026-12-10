#!/usr/bin/env bash
# The verifier's probes of both proxies with hostile and awkward HTTP/1.1 requests. Run on the
# laptop with MICROVM_SSH set; it copies this folder to rp/verify on the machine and runs there,
# after the spike's setup.sh, build and sync.sh --go. Both proxies serve the same snapshot
# file, with route a.test pointed at rawbackend.py, which records the bytes each proxy sends.
set -uo pipefail
if [ "${1:-}" != --here ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the measuring machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p rp/verify'
  scp -q "$here"/*.sh "$here"/*.py "$MICROVM_SSH:rp/verify/"
  exec ssh "$MICROVM_SSH" 'bash rp/verify/probes.sh --here'
fi
cd "$(dirname "$0")/../work"
T=../target/release
V=../verify
cleanup() { pkill -x rust-proxy; pkill -f 'nextgen gateway'; pkill -f rawbackend.py; true; }
trap cleanup EXIT
cleanup; sleep 0.3
jq -c '.gateways[0].routes[0].backends[0].addr = "127.0.0.1:9100"' base.json > verify-probe.json
rm -f verify-backend.log
python3 -I $V/rawbackend.py 9100 verify-backend.log &
NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --test-snapshot verify-probe.json --test-https 8443 --test-http 8080 2>verify-go.log &
$T/rust-proxy --snapshot verify-probe.json --https 9443 --http 9080 2>verify-rust.log &
sleep 1.5
for c in cl-te te-cl cl-cl te-obfuscated dup-host dup-host-other-first big-header many-headers ws-refused ws-bad101 slow; do
  for side in go:8443 rust:9443; do
    n=${side%:*}; p=${side#*:}
    printf '=== probe %s %s\n' "$c" "$n" >> verify-backend.log
    printf '%-5s ' "$n"; python3 -I $V/rawclient.py "$p" a.test ca.pem "$c"
    sleep 1
  done
done
echo; echo "== what reached the app (request lines and framing headers)"
grep -a -iE '^=== probe|^[A-Z]+ /[^ ]* HTTP/|^(content-length|transfer-encoding|host|connection|upgrade):' verify-backend.log | tr -d '\r'
echo; echo "== the proxies' logs"; tail -n 5 verify-go.log; tail -n 5 verify-rust.log

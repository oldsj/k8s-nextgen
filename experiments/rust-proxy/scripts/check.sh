#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, after setup.sh and a build. Checks that both proxies
# do the same job from the same snapshot file, then the Rust proxy's hold and both stops.
# Prints one line per check; exits 1 if any fails.
set -uo pipefail
cd "$(dirname "$0")/../work"
T=../target/release
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want $3, got $2"; fi; }
cleanup() { pkill -f 'rp-tool backend' ; pkill -x rust-proxy; pkill -f 'nextgen gateway'; true; }
trap cleanup EXIT
cleanup; sleep 0.3

$T/rp-tool backend --listen 127.0.0.1:9000 &
cp base.json cur.json
NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --test-snapshot cur.json --test-https 8443 --test-http 8080 2>go.log &
GO=$!
$T/rust-proxy --snapshot cur.json --https 9443 --http 9080 --hold-ms 3000 2>rust.log &
RUST=$!
sleep 1

c() { # port host [curl args]: prints the status code
  p=$1; h=$2; shift 2
  curl -sS -o /dev/null -w '%{http_code}' --cacert ca.pem --resolve "$h:$p:127.0.0.1" "$@" "https://$h:$p/" 2>/dev/null
}
fp() { echo | openssl s_client -connect "127.0.0.1:$1" -servername "$2" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null; }

for side in go:8443:8080 rust:9443:9080; do
  IFS=: read -r n P H <<<"$side"
  is "$n: HTTP/1.1" "$(c $P a.test --http1.1)" 200
  is "$n: HTTP/2" "$(curl -sS -o /dev/null -w '%{http_code} %{http_version}' --cacert ca.pem --resolve a.test:$P:127.0.0.1 --http2 https://a.test:$P/)" "200 2"
  is "$n: wildcard certificate, names from the certificate" "$(c $P x.w.test)" 200
  is "$n: no certificate for the name fails the handshake" "$(c $P nosuch.test)" 000
  is "$n: host with a certificate and no route" "$(c $P y.w.test)" 404
  is "$n: Host differs from the server name" "$(c $P a.test -H 'Host: b.test' --http1.1)" 421
  is "$n: port 80 redirects" "$(curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' --resolve a.test:$H:127.0.0.1 "http://a.test:$H/x?y=1")" "308 https://a.test/x?y=1"
  hdrs=$(curl -sS -D - -o /dev/null --cacert ca.pem --resolve a.test:$P:127.0.0.1 --http1.1 -H 'X-Forwarded-For: 192.0.2.9' -H 'X-Nextgen-User: evil' -H 'X_Nextgen_Email: evil' https://a.test:$P/ | tr -d '\r' | grep -i '^x-saw' | tr 'A-Z' 'a-z' | sort | tr '\n' ' ')
  is "$n: forwarded-for set, identity headers stripped" "$hdrs" "x-saw-forwarded-for: 127.0.0.1 "
  is "$n: an h2c upgrade is refused" "$(c $P a.test --http1.1 -H 'Connection: Upgrade, HTTP2-Settings' -H 'Upgrade: h2c' -H 'HTTP2-Settings: AAMAAABkAAQAoAAAAAIAAAAA')" 400
  is "$n: WebSocket echo" "$($T/rp-tool ws --target 127.0.0.1:$P --sni a.test --ca ca.pem --secs 1 | sed 's/[0-9]* echoes/N echoes/')" "ws: N echoes, 0 failed"
  if [ $n = go ]; then is "$n: not ready is 503 at once" "$(c $P sleepy.w.test)" 503; fi
done

# A route added and a certificate replaced, with a WebSocket open across it.
$T/rp-tool ws --target 127.0.0.1:8443 --sni a.test --ca ca.pem --secs 3 > ws-go.out &
W1=$!
$T/rp-tool ws --target 127.0.0.1:9443 --sni a.test --ca ca.pem --secs 3 > ws-rust.out &
W2=$!
before_go=$(fp 8443 b.test); before_rust=$(fp 9443 b.test)
sleep 0.5; cp alt.json cur.json; sleep 0.8
is "go: route added" "$(c 8443 flip.w.test)" 200
is "rust: route added" "$(c 9443 flip.w.test)" 200
[ "$(fp 8443 b.test)" != "$before_go" ] && ok "go: certificate replaced" || bad "go: certificate replaced" "same fingerprint"
[ "$(fp 9443 b.test)" != "$before_rust" ] && ok "rust: certificate replaced" || bad "rust: certificate replaced" "same fingerprint"
cp base.json cur.json; sleep 0.8
is "go: route removed" "$(c 8443 flip.w.test)" 404
is "rust: route removed" "$(c 9443 flip.w.test)" 404
wait $W1 $W2 2>/dev/null
is "go: WebSocket open across the changes" "$(sed 's/[0-9]* echoes/N echoes/' ws-go.out)" "ws: N echoes, 0 failed"
is "rust: WebSocket open across the changes" "$(sed 's/[0-9]* echoes/N echoes/' ws-rust.out)" "ws: N echoes, 0 failed"
# A bad pair keeps the certificate held before.
jq -c '.certs[1].key_pem = "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"' base.json > cur.json; sleep 0.8
is "go: a bad pair keeps the old certificate" "$(c 8443 b.test)" 200
is "rust: a bad pair keeps the old certificate" "$(c 9443 b.test)" 200
cp base.json cur.json; sleep 0.5

# The hold (Rust only). The backend at 9001 starts 1 s after the request.
t0=$(date +%s%N)
( sleep 1; exec $T/rp-tool backend --listen 127.0.0.1:9001 ) &
code=$(c 9443 sleepy.w.test)
ms=$(( ($(date +%s%N) - t0) / 1000000 ))
is "rust: a held request is released when the backend listens" "$code" 200
[ $ms -ge 950 ] && [ $ms -le 1300 ] && ok "rust: released after $ms ms" || bad "rust: hold time" "$ms ms"
pkill -f 'rp-tool backend --listen 127.0.0.1:9001'; sleep 0.2
t0=$(date +%s%N); code=$(c 9443 sleepy.w.test); ms=$(( ($(date +%s%N) - t0) / 1000000 ))
is "rust: the hold ends at its limit" "$code" 503
[ $ms -ge 2950 ] && [ $ms -le 3400 ] && ok "rust: 503 after $ms ms" || bad "rust: hold limit" "$ms ms"
# A client that gives up while held: the count goes up and comes back down.
curl -sS -m 0.5 -o /dev/null --cacert ca.pem --resolve sleepy.w.test:9443:127.0.0.1 https://sleepy.w.test:9443/ 2>/dev/null
sleep 0.5
grep holding rust.log | tail -n 2 | tr '\n' ';'; echo
is "rust: a held request whose client left is dropped" "$(grep holding rust.log | tail -n 1)" "rust-proxy: holding 0 requests"

# The stop: a request in flight finishes, new connections are refused.
for side in go:8443:$GO rust:9443:$RUST; do
  IFS=: read -r n P PID <<<"$side"
  curl -sS -o /dev/null -w '%{http_code}' --cacert ca.pem --resolve a.test:$P:127.0.0.1 https://a.test:$P/slow > slow-$n.out &
  S=$!
  sleep 0.3; t0=$(date +%s%N); kill -TERM $PID; sleep 0.1
  is "$n: no new connection after the stop" "$(c $P a.test)" 000
  wait $S 2>/dev/null
  while kill -0 $PID 2>/dev/null; do sleep 0.02; done
  ms=$(( ($(date +%s%N) - t0) / 1000000 ))
  is "$n: the request in flight finished" "$(cat slow-$n.out)" 200
  echo "     $n exited $ms ms after SIGTERM"
done
tail -n 2 rust.log
exit $fail

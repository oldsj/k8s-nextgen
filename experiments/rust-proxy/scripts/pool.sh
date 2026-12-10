#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, after buildtime.sh (it needs work/first-build and Go).
# A sensitivity check on one setting both proxies share: at most 16 idle connections kept to
# one instance. Under 64 requests at once a proxy may open new connections to the instance all
# the time. This counts the connections each proxy opened to the test app during a 10 s run,
# then repeats both runs with the limit at 256. The Go variant is built here from the copy of
# the sources, with that one number changed; the repository is not touched.
set -uo pipefail
cd "$(dirname "$0")/../work"
T=../target/release
GO="$HOME/go-1.26.5/go/bin/go"
ulimit -n 100000
stopall() { pkill -x rust-proxy; pkill -f 'nextgen gateway'; pkill -x gwonly; pkill -x gwonly256; pkill -x rp-tool; sleep 0.5; }
trap stopall EXIT
cpu() { awk '{print ($14+$15)*10}' /proc/$1/stat; }

( cd first-build && sed 's/MaxIdleConnsPerHost:    16,/MaxIdleConnsPerHost:    256,/' internal/agent/gateway/proxy.go > /tmp/proxy.go.256 \
  && cp internal/agent/gateway/proxy.go /tmp/proxy.go.orig && cp /tmp/proxy.go.256 internal/agent/gateway/proxy.go \
  && CGO_ENABLED=0 $GO build -trimpath -ldflags='-s -w' -o ../gwonly256 ./cmd/gwonly; cp /tmp/proxy.go.orig internal/agent/gateway/proxy.go )

run() { # label, command...
  label=$1; shift
  stopall
  $T/rp-tool backend --listen 127.0.0.1:9000 &
  rm -f feed.sock
  $T/rp-tool feed --socket feed.sock --base base.json </dev/null 2>/dev/null &
  sleep 0.3
  "$@" 2>/dev/null &
  PID=$!
  sleep 2
  for mode in "h1 -c 64 --http-version 1.1" "h2 -c 8 -p 8 --http2"; do
    set -- $mode; m=$1; shift
    # Connections the test app accepted: passive opens on the machine, less the load generator's own.
    p0=$(nstat -az TcpPassiveOpens | awk '/TcpPassiveOpens/{print $2}'); c0=$(cpu $PID)
    ./oha --no-tui --cacert ca.pem --connect-to a.test:8443:127.0.0.1:8443 --output-format json -z 10s "$@" https://a.test:8443/ > pool.json
    p1=$(nstat -az TcpPassiveOpens | awk '/TcpPassiveOpens/{print $2}'); c1=$(cpu $PID)
    jq -r --arg l "$label $m" --arg p "$((p1 - p0))" --arg c "$((c1 - c0))" \
      '"\($l): \(.summary.requestsPerSec | floor) req/s, p50 \(.latencyPercentiles.p50 * 1e6 | floor) us, p99 \(.latencyPercentiles.p99 * 1e6 | floor) us, \($p) connections accepted on the machine, \(($c | tonumber) * 1000 / (.statusCodeDistribution["200"] + 1) | floor) us CPU per request"' pool.json
  done
}
run "go, 16 idle (as built)" env NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080
run "go gateway alone, 16 idle" ./gwonly feed.sock
run "go gateway alone, 256 idle" ./gwonly256 feed.sock
run "rust, 16 idle (as built)" $T/rust-proxy --socket feed.sock --https 8443 --http 8080
run "rust, 256 idle" $T/rust-proxy --socket feed.sock --https 8443 --http 8080 --pool-idle 256

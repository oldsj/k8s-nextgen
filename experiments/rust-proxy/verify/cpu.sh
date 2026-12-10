#!/usr/bin/env bash
# The verifier's recomputation of CPU per request, and one Go fix. Run on the laptop with
# MICROVM_SSH set; it copies this folder to rp/verify on the machine and runs there, after the
# spike's setup.sh, build, sync.sh --go and buildtime.sh (for work/gwonly). One run each.
#
# For a fixed count of requests (oha -n) it reads each proxy's CPU two ways: the spike's own
# (user and system ticks from /proc/<pid>/stat) and perf's task-clock for the process. It runs
# the prototype's binary, the gateway alone, the gateway alone with a buffer pool for
# httputil.ReverseProxy (which otherwise allocates 32 KiB for every response it copies), and the
# Rust proxy. Then the gateway alone and the Rust proxy again with the load generator, the test
# app and the proxy each on their own CPUs.
set -uo pipefail
if [ "${1:-}" != --here ]; then
  : "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the measuring machine}"
  here=$(cd "$(dirname "$0")" && pwd)
  ssh "$MICROVM_SSH" 'mkdir -p rp/verify'
  scp -q "$here"/*.sh "$here"/*.py "$MICROVM_SSH:rp/verify/"
  exec ssh "$MICROVM_SSH" 'bash rp/verify/cpu.sh --here'
fi
cd "$(dirname "$0")/../work"
T=../target/release
GO="$HOME/go-1.26.5/go/bin/go"
N=${N:-200000}
ulimit -n 100000
stopall() { pkill -x rust-proxy; pkill -f 'nextgen gateway'; pkill -x gwonly; pkill -x gwonly-pool; pkill -x rp-tool; sleep 0.5; }
trap stopall EXIT

# The gateway alone with a buffer pool: the copy of the sources in work/first-build, built
# elsewhere, so nothing the spike uses changes.
if ! [ -x ../verify/gwonly-pool ]; then
  rm -rf ../verify/fb && mkdir -p ../verify/fb && cp -r first-build/go.mod first-build/go.sum first-build/cmd first-build/internal ../verify/fb/
  f=../verify/fb/internal/agent/gateway/proxy.go
  sed -i 's/^\t\tTransport: tr,$/\t\tTransport: tr,\n\t\tBufferPool: bufPool{},/' "$f"
  cat >> "$f" <<'GO'

// bufPool lends httputil.ReverseProxy its copy buffers (the verifier's change).
type bufPool struct{}

var bufs = sync.Pool{New: func() any { b := make([]byte, 32<<10); return &b }}

func (bufPool) Get() []byte  { return *(bufs.Get().(*[]byte)) }
func (bufPool) Put(b []byte) { bufs.Put(&b) }
GO
  grep -c 'BufferPool: bufPool{}' "$f" | sed 's/^/buffer pool lines patched: /'
  (cd ../verify/fb && CGO_ENABLED=0 $GO build -trimpath -ldflags='-s -w' -o ../gwonly-pool ./cmd/gwonly) || exit 1
fi

ticks() { awk '{print $14+$15}' /proc/$1/stat; }
run() { # label, pin ("" or "yes"), command...
  label=$1; pin=$2; shift 2
  stopall
  if [ "$pin" = yes ]; then PB="taskset -c 2"; PP="taskset -c 0,1"; PL="taskset -c 3"; else PB=; PP=; PL=; fi
  $PB $T/rp-tool backend --listen 127.0.0.1:9000 &
  rm -f feed.sock
  $T/rp-tool feed --socket feed.sock --base base.json </dev/null 2>/dev/null &
  sleep 0.3
  $PP "$@" 2>/dev/null &
  PID=$!
  sleep 2
  modes=("h1 -c 64 --http-version 1.1" "h2 -c 8 -p 8 --http2")
  [ "$pin" = yes ] && modes=("h1 -c 64 --http-version 1.1")
  for mode in "${modes[@]}"; do
    set -- $mode; m=$1; shift
    sudo perf stat -e task-clock -x, -p $PID -o perf.out 2>/dev/null &
    PERF=$!; sleep 0.5
    t0=$(ticks $PID)
    $PL ./oha --no-tui --cacert ca.pem --connect-to a.test:8443:127.0.0.1:8443 --output-format json -n $N "$@" https://a.test:8443/ > cpu.json
    t1=$(ticks $PID)
    sudo kill -INT $PERF; wait $PERF 2>/dev/null; sleep 0.2
    ms=$(awk -F, '/task-clock/{print $1}' perf.out)
    jq -r --arg l "$label $m" --arg t "$((t1 - t0))" --arg ms "$ms" '
      (.statusCodeDistribution["200"] // 0) as $ok
      | "\($l): \($ok) answered 200 at \(.summary.requestsPerSec | floor) req/s; CPU per request \(($t | tonumber) * 10000 / $ok | floor) us by ticks, \(($ms | tonumber) * 1000 / $ok | floor) us by perf task-clock (\($ms | tonumber | floor) ms over \(.summary.total * 1000 | floor) ms)"' cpu.json
  done
}
run "go, the prototype's binary" no env NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080
run "go, the gateway alone" no ./gwonly feed.sock
run "go, the gateway alone with a buffer pool" no ../verify/gwonly-pool feed.sock
run "go, the gateway alone with a buffer pool, GOGC=400" no env GOGC=400 ../verify/gwonly-pool feed.sock
run "rust" no $T/rust-proxy --socket feed.sock --https 8443 --http 8080
run "go, the gateway alone, pinned" yes ./gwonly feed.sock
run "go, the gateway alone with a buffer pool, pinned" yes ../verify/gwonly-pool feed.sock
run "rust, pinned" yes $T/rust-proxy --socket feed.sock --https 8443 --http 8080

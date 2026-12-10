#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, after setup.sh, a build and check.sh.
#   scripts/measure.sh PASSES        (default 3)
# One proxy runs at a time, on the same ports, from the same feed socket, to the same
# backend. Appends "pass proxy metric value" lines to work/results.tsv.
set -uo pipefail
cd "$(dirname "$0")/../work"
T=../target/release
PASSES=${1:-3}
ulimit -n 100000
OUT=results.tsv
emit() { printf '%s\t%s\t%s\t%s\n' "$pass" "$side" "$1" "$2" | tee -a $OUT; }
rss() { awk '/^VmRSS/{print $2}' /proc/$1/status; }
cpu() { awk '{print ($14+$15)*10}' /proc/$1/stat; } # ms of CPU, user and system
stopall() { pkill -x rust-proxy; pkill -f 'nextgen gateway'; pkill -x rp-tool; exec 9>&- 2>/dev/null; sleep 0.5; }
trap stopall EXIT

start() { # go|rust [extra args for the rust proxy]
  stopall
  $T/rp-tool backend --listen 127.0.0.1:9000 &
  rm -f feed.ctl feed.sock; mkfifo feed.ctl
  $T/rp-tool feed --socket feed.sock --base base.json --alt alt.json < feed.ctl 2>>feed.log &
  exec 9>feed.ctl
  sleep 0.3
  if [ "$1" = go ]; then
    NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080 2>proxy-go.log &
  else
    shift
    $T/rust-proxy --socket feed.sock --https 8443 --http 8080 "$@" 2>proxy-rust.log &
  fi
  PID=$!
  sleep 2
}

load() { # label, then oha's arguments
  label=$1; shift
  c0=$(cpu $PID)
  ./oha --no-tui --cacert ca.pem --connect-to a.test:8443:127.0.0.1:8443 --output-format json "$@" https://a.test:8443/ > "oha-$side-$label-$pass.json"
  c1=$(cpu $PID)
  jq -r --arg c "$((c1 - c0))" '
    ((.statusCodeDistribution["200"] // 0)) as $ok
    | ([.statusCodeDistribution | to_entries[] | select(.key != "200") | .value] | add // 0) as $other
    | ([.errorDistribution | to_entries[] | select(.key != "aborted due to deadline") | .value] | add // 0) as $err
    | "rps \(.summary.requestsPerSec | floor)",
      "p50_us \(.latencyPercentiles.p50 * 1e6 | floor)",
      "p99_us \(.latencyPercentiles.p99 * 1e6 | floor)",
      "p999_us \(.latencyPercentiles["p99.9"] * 1e6 | floor)",
      "max_us \(.summary.slowest * 1e6 | floor)",
      "not200 \($other)", "errors \($err)",
      "cpu_us_per_req \(($c | tonumber) * 1000 / ($ok + 1) | floor)"' "oha-$side-$label-$pass.json" |
  while read -r k v; do emit "$label.$k" "$v"; done
}

for pass in $(seq 1 "$PASSES"); do
  for side in go rust; do
    # Phase 1, a fresh process: memory idle and with open connections. The Rust proxy gets a
    # 120 s header timeout here, because hyper's one timer is also its idle timeout and the
    # Go gateway's idle timeout is 120 s.
    if [ $side = go ]; then start go; else start rust --header-timeout-s 120; fi
    sleep 3
    emit rss_idle_kb "$(rss $PID)"
    emit threads_idle "$(awk '/^Threads/{print $2}' /proc/$PID/status)"
    for n in 1000 10000; do
      $T/rp-tool conns --target 127.0.0.1:8443 --sni a.test --ca ca.pem --n $n --secs 8 > conns.out &
      C=$!
      until grep -q '^conns: open' conns.out; do sleep 0.2; done
      sleep 5
      emit "rss_${n}_conns_kb" "$(rss $PID)"
      emit "conns_${n}" "$(head -n 1 conns.out | sed 's/conns: //; s/ /_/g')"
      wait $C
      emit "conns_${n}_closed_by_server" "$(tail -n 1 conns.out | sed 's/.*s, //; s/ of.*//')"
    done
    sleep 10
    emit rss_10s_after_close_kb "$(rss $PID)"

    # Phase 2, a fresh process: a new connection's time to first byte, then load.
    start $side
    emit ttfb "$($T/rp-tool ttfb --target 127.0.0.1:8443 --sni a.test --ca ca.pem --n 500 | sed 's/ttfb_us //; s/ /_/g')"
    load h1max -z 10s -c 64 --http-version 1.1
    load h2max -z 10s -c 8 -p 8 --http2
    load h1rate -z 8s -c 64 -q 5000 --latency-correction --http-version 1.1
    ( sleep 4; echo flip >&9 ) &
    load h1rate_1change -z 8s -c 64 -q 5000 --latency-correction --http-version 1.1
    echo flip >&9
    echo "burst 100 8" >&9
    load h1rate_100changes -z 8s -c 64 -q 5000 --latency-correction --http-version 1.1
    sleep 1
    load h2rate -z 8s -c 8 -p 8 -q 5000 --latency-correction --http2
    echo "burst 100 8" >&9
    load h2rate_100changes -z 8s -c 8 -p 8 -q 5000 --latency-correction --http2
    sleep 1
    emit rss_after_load_kb "$(rss $PID)"
    emit rss_peak_kb "$(awk '/^VmHWM/{print $2}' /proc/$PID/status)"
    emit snapshots_loaded "$(grep -c 'loaded' proxy-$side.log)"
    kill -TERM $PID; wait $PID 2>/dev/null
  done
done

#!/usr/bin/env bash
# Run on the measuring machine, in ~/rp, after measure.sh and buildtime.sh. Small probes
# behind single sentences in the note. One run each.
set -uo pipefail
cd "$(dirname "$0")/../work"
T=../target/release
rss() { awk '/^VmRSS/{print $2}' /proc/$1/status; }
stopall() { pkill -x rust-proxy; pkill -f 'nextgen gateway'; pkill -x gwonly; pkill -x rp-tool; sleep 0.5; }
trap stopall EXIT
feed() {
  $T/rp-tool backend --listen 127.0.0.1:9000 &
  rm -f feed.sock
  $T/rp-tool feed --socket feed.sock --base base.json </dev/null 2>/dev/null &
  sleep 0.3
}

echo "== the soft limit on open files, started with a soft limit of 1024 (ulimit -Sn 1024)"
stopall; feed
( ulimit -Sn 1024; NEXTGEN_TEST_HOOKS=1 exec ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080 2>/dev/null ) &
P=$!; sleep 1; echo "go:   $(grep 'open files' /proc/$P/limits)"
stopall; feed
( ulimit -Sn 1024; exec $T/rust-proxy --socket feed.sock --https 8443 --http 8080 2>/dev/null ) &
P=$!; sleep 1; echo "rust: $(grep 'open files' /proc/$P/limits)"

echo "== idle keep-alive connections with the Go gateway's 10 s header timeout given to hyper"
stopall; feed; ulimit -n 100000
$T/rust-proxy --socket feed.sock --https 8443 --http 8080 2>/dev/null &
sleep 1
$T/rp-tool conns --target 127.0.0.1:8443 --sni a.test --ca ca.pem --n 200 --secs 15
stopall; feed
NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080 2>/dev/null &
sleep 1
$T/rp-tool conns --target 127.0.0.1:8443 --sni a.test --ca ca.pem --n 200 --secs 15

echo "== memory after 10,000 connections close (kB resident)"
after() { # label, pid
  $T/rp-tool conns --target 127.0.0.1:8443 --sni a.test --ca ca.pem --n 10000 --secs 6 > conns.out &
  C=$!
  until grep -q '^conns: open' conns.out; do sleep 0.2; done
  sleep 4; a=$(rss $2); wait $C
  sleep 10; b=$(rss $2); sleep 50; c=$(rss $2); sleep 120; d=$(rss $2)
  echo "$1: open $a, 10 s after close $b, 60 s $c, 180 s $d"
}
stopall; feed
NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080 2>/dev/null &
P=$!; sleep 2; after "go" $P
stopall; feed
$T/rust-proxy --socket feed.sock --https 8443 --http 8080 --header-timeout-s 120 2>/dev/null &
P=$!; sleep 2; after "rust, glibc malloc as it comes" $P
stopall; feed
MALLOC_ARENA_MAX=1 $T/rust-proxy --socket feed.sock --https 8443 --http 8080 --header-timeout-s 120 2>/dev/null &
P=$!; sleep 2; after "rust, MALLOC_ARENA_MAX=1" $P
stopall; feed
MALLOC_MMAP_THRESHOLD_=4096 $T/rust-proxy --socket feed.sock --https 8443 --http 8080 --header-timeout-s 120 2>/dev/null &
P=$!; sleep 2; after "rust, MALLOC_MMAP_THRESHOLD_=4096" $P

echo "== idle resident memory, split into anonymous and file-backed"
split() { awk '/^VmRSS|^RssAnon|^RssFile/{printf "%s %s kB  ", $1, $2}' /proc/$1/status; echo; }
stopall; feed
NEXTGEN_TEST_HOOKS=1 ./nextgen gateway --socket feed.sock --test-https 8443 --test-http 8080 2>/dev/null &
P=$!; sleep 4; echo "go, the whole binary:  $(split $P)"
stopall; feed
if [ -x ./gwonly ]; then # built by buildtime.sh
  ./gwonly feed.sock 2>/dev/null &
  P=$!; sleep 4; echo "go, the gateway alone: $(split $P)"
fi
stopall; feed
$T/rust-proxy --socket feed.sock --https 8443 --http 8080 2>/dev/null &
P=$!; sleep 4; echo "rust:                  $(split $P)"

echo "== a held request whose client leaves, over HTTP/1.1 and over HTTP/2"
stopall; feed
$T/rust-proxy --socket feed.sock --https 8443 --http 8080 --hold-ms 5000 2>hold.log &
sleep 1
for v in --http1.1 --http2; do
  curl -sS -m 0.5 $v -o /dev/null --cacert ca.pem --resolve sleepy.w.test:8443:127.0.0.1 https://sleepy.w.test:8443/ 2>/dev/null
  sleep 0.6
  echo "$v: $(grep holding hold.log | tail -n 2 | tr '\n' ' ')"
done

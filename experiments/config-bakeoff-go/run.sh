#!/bin/sh
# Rewrites results/mistakes and results/explore. Needs a Go toolchain only for
# the "go vet" half, which stands in for an editor's type checking.
set -u
cd "$(dirname "$0")"
nice -n 19 go build -p 2 -o goconf . || exit 1
nice -n 19 go build -p 2 -tags stdlib -o goconf-stdlib . || exit 1
./goconf init configs

# The scenario, compared with the TypeScript arm's outputs.
mkdir -p results/output
: > results/output/comparison.txt
for c in plain/base plain/prod free/base free/prod; do
  st=${c%/*}; layer=${c#*/}
  ./goconf eval configs/$c > results/output/$st-$layer.json
  if cmp -s results/output/$st-$layer.json ../config-bakeoff-typescript/results/output/$layer-$st.json; then
    echo "$st $layer: identical to typescript" >> results/output/comparison.txt
  else
    echo "$st $layer: DIFFERS from typescript" >> results/output/comparison.txt
  fi
done
for group in mistakes explore; do
  mkdir -p results/$group
  for d in configs/$group/*/; do
    n=$(basename "$d")
    ( cd configs && echo "\$ go vet ./$group/$n" && nice -n 19 go vet "./$group/$n" 2>&1; echo "[exit $?]" ) > results/$group/$n.vet.txt
    ( echo "\$ goconf check configs/$group/$n" && ./goconf check "configs/$group/$n" 2>&1; echo "[exit $?]" ) > results/$group/$n.check.txt
    ( echo "\$ goconf -no-typecheck eval configs/$group/$n" && ./goconf -no-typecheck eval "configs/$group/$n" 2>&1; echo "[exit $?]" ) > results/$group/$n.goconf.txt
  done
done

# Hostile inputs: small budgets, and an outer watchdog of 10 seconds.
mkdir -p results/hostile
for d in configs/hostile/*/; do
  n=$(basename "$d")
  ( echo "\$ goconf -no-typecheck -max-heap 128 -timeout 2s eval configs/hostile/$n"
    /usr/bin/time -l ./goconf -no-typecheck -quiet -max-heap 128 -timeout 2s eval "configs/hostile/$n" 2>&1 &
    pid=$!; ( sleep 10; kill -9 $pid 2>/dev/null ) & w=$!; wait $pid; s=$?; kill $w 2>/dev/null; echo "[exit $s]" ) > results/hostile/$n.txt 2>&1
done
# A Go runtime crash prints every goroutine's stack, with local paths in it.
# Keep the head and the tail.
for f in results/hostile/*.txt; do
  lines=$(wc -l < "$f")
  if [ "$lines" -gt 40 ]; then
    { head -5 "$f"; echo "... ($((lines - 8)) lines of Go runtime stack trace removed)"; tail -3 "$f"; } > "$f.tmp" && mv "$f.tmp" "$f"
  fi
done

for n in t4_goroutine_outlives; do
  ( echo "\$ goconf -quiet -no-reap -linger 1s eval configs/hostile/$n"; ./goconf -quiet -no-reap -linger 1s eval "configs/hostile/$n" 2>&1; echo "[exit $?]"
    echo "\$ goconf -quiet -linger 1s eval configs/hostile/$n"; ./goconf -quiet -linger 1s eval "configs/hostile/$n" 2>&1; echo "[exit $?]" ) > results/hostile/$n.linger.txt
done
for n in s_os s_time s_math_rand; do
  ( echo "\$ goconf -stdlib -no-typecheck eval configs/hostile/$n"; ./goconf-stdlib -stdlib -no-typecheck -quiet eval "configs/hostile/$n" 2>&1; echo "[exit $?]" ) > results/hostile/$n.stdlib.txt
done

# The type check inside the binary refuses the sealing tests before anything runs.
for n in s_os s_unsafe s_vendor_shadow; do
  ( echo "\$ goconf check configs/hostile/$n"; ./goconf check "configs/hostile/$n" 2>&1; echo "[exit $?]" ) > results/hostile/$n.check.txt
done

# Timings: three runs each. Synthetic configurations go to a temporary folder.
mkdir -p results/timing
tmp=$(mktemp -d)
for n in 1000 10000; do mkdir -p "$tmp/w$n"; ./goconf gen $n > "$tmp/w$n/big.go"; done
( for c in configs/plain/base configs/plain/prod "$tmp/w1000" "$tmp/w10000"; do
    echo "== ${c##*/}"
    root=$c; case $c in configs/*) root=configs;; esac
    for r in 1 2 3; do
      /usr/bin/time -l ./goconf -root "$root" -quiet -time -timeout 60s -max-heap 2048 eval "$c" 2>&1 | grep -E "read and|maximum resident"
    done
  done ) > results/timing/timing.txt
./goconf -root "$tmp/w1000" eval "$tmp/w1000" > "$tmp/go1k.json"
../config-bakeoff-typescript/tsconf gen plain 1000 > "$tmp/big1k.ts" 2>/dev/null && \
  ../config-bakeoff-typescript/tsconf eval "$tmp/big1k.ts" > "$tmp/ts1k.json" 2>/dev/null && \
  { cmp -s "$tmp/go1k.json" "$tmp/ts1k.json" && echo "1,000 workloads: identical to typescript" || echo "1,000 workloads: DIFFERS"; } >> results/timing/timing.txt
ls -l goconf goconf-stdlib | awk '{print $5, $9}' > results/timing/binary-size.txt
[ -n "$tmp" ] && rm -r "$tmp"

#!/bin/sh
# m.sh ACTOR MODE SQL: one qs call, measured from outside.
# Prints: exit, wall ms, peak RSS MB, qs's own trailer or first stderr line.
# Kills the call at 30 s (the laptop is shared).
cd "$(dirname "$0")"; tmp=$(mktemp -d)/q
QS_DB=${QS_DB:-qs.db}; export QS_DB
a=$1; m=$2; s=$3
t0=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
/usr/bin/time -l timeout -s KILL 30 ./qs query --actor "$a" --mode "$m" "$s" >$tmp.out 2>$tmp.err
rc=$?
t1=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
rss=$(awk '/maximum resident set size/ {printf "%.0f", $1/1048576}' $tmp.err)
msg=$(grep -v -e 'resident' -e 'real' -e 'page' -e 'block' -e 'messages' -e 'signals' -e 'context' -e 'instructions' -e 'cycles' -e 'footprint' -e 'swaps' -e 'shared' -e 'unshared' $tmp.err | head -1 | cut -c1-120)
tr=$(grep '^# rows' $tmp.out | tail -1)
echo "exit=$rc wall_ms=$(perl -e "printf '%.0f', ($t1-$t0)*1000") rss_mb=$rss | $tr | $msg"
rm -rf "$(dirname $tmp)"

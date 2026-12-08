#!/bin/sh
cd "$(dirname "$0")"
export SPEC=FencingX.tla
for n in g-cwg-e4w1 g-cnwg-e4w1; do ./v.sh $n 1800; sleep 5; done
echo LANEI-DONE >> out/summary.txt

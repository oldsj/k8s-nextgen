#!/bin/sh
cd "$(dirname "$0")"
export SPEC=FencingX.tla
for n in g-cwg-e4w2 g-cnwg-e4w2 g-cwg-e3w3 g-cnwg-fl-e4w2; do ./v.sh $n 2400; sleep 5; done
echo LANEG-DONE >> out/summary.txt

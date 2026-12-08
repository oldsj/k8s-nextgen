#!/bin/sh
cd "$(dirname "$0")"
export SPEC=FencingX.tla
for n in g-cap-e3w2 g-cap-e4w2; do ./v.sh $n 2400; sleep 5; done
echo LANEH-DONE >> out/summary.txt

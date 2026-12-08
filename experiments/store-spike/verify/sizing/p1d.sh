#!/usr/bin/env bash
# Part 1, the best combination: three 10-minute runs at 300/s and at 2,000/s on 1,000,000 objects.
cd "$(dirname "$0")"; . ./best.env
for i in 1 2 3; do for r in 300 2000; do ./run.sh p1d-best-$r-$i 5k $r 600 --ckpt inc; done; done

#!/bin/bash
# B8 (new): admission is per actor, not per tenant. Actors that all read
# root/a (one tenant's service accounts) take every global slot; bob queues
# behind them in FIFO order: ~250 ms with 8 such actors, ~2 s and "over
# budget: queue" with 48.
. "$(dirname "$0")/lib2.sh"
m -exec pool -attackers alice,a2,a3,a4 -k 4 -for 5s -vsql "$VS"
m -exec pool -attackers alice,a2,a3,a4,a5,a6,a7,a8 -k 4 -for 5s -vsql "$VS"
m -exec pool -attackers "$(seq -s, -f 'x%g' 1 48)" -k 4 -for 6s -vsql "$VS"

#!/bin/bash
# B13 (final retest): the admission key is the actor's shortest grant,
# not its own tenant. mal (tenant root/m) is granted read on root/b, which
# sorts first, so mal's queries are charged to root/b and bob queues behind
# them. Actors whose grant expired (e1..e64) each get their own budget.
. "$(dirname "$0")/lib3.sh"
"$W/h3" exec "INSERT INTO tenants VALUES('root/m','root')" \
  "INSERT INTO grants VALUES('mal','root/m','2026-01-01T00:00:00Z','9999-01-01T00:00:00Z')" \
  "INSERT INTO grants VALUES('mal','root/b','2026-01-01T00:00:00Z','9999-01-01T00:00:00Z')"
for a in alice mal; do echo "== attacker $a x4"; "$W/h3" multi -exec pool -attackers $a -k 4 -for 5s -base 20 | f; done
echo "== 64 actors with expired grants x4"; "$W/h3" multi -exec pool -attackers "$(seq -s, -f 'e%g' 1 64)" -k 4 -for 5s -vsql "$VS" | f
echo "== 8 child tenants of root/a x4 (no gain: one budget)"; "$W/h3" multi -exec pool -attackers "$(seq -s, -f 'ca%g' 1 8)" -k 4 -for 5s -vsql "$VS" | f

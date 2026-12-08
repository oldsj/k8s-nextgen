#!/bin/bash
# B14 (final retest): with the fair queue, an ordinary query still waits for
# a deadline-length query to finish. 8, 16, 32 tenants each at its cap with
# cross joins; bob's ordinary query. Then the steady-versus-burst cases.
. "$(dirname "$0")/lib3.sh"
for n in 8 16 32; do echo "== $n tenants x4"; "$W/h3" multi -exec pool -attackers "$(seq -s, -f 'v%g' 1 $n)" -k 4 -for 6s -base 20 | f; done
echo "== 4 tenants x4 steady, 8 tenants bursting"; "$W/h3" fair -steady v1,v2,v3,v4 -sk 4 -attack "$CJ" -burst v5,v6,v7,v8,v9,v10,v11,v12 -bn 4 -bq "$VS" -every 500ms -for 6s | f
echo "== alice x1 steady, 12 tenants bursting cross joins"; "$W/h3" fair -steady alice -sk 1 -attack "$CJ" -burst v1,v2,v3,v4,v5,v6,v7,v8,v9,v10,v11,v12 -bn 4 -bq "$CJ" -every 1s -for 6s | f

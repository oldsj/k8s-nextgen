#!/bin/bash
# B12 (final retest): an idle pool worker keeps the read copy of its last
# query open after the supervisor deletes it. 8 tenants query one second
# apart, then idle: count deleted-but-open copies.
. "$(dirname "$0")/lib3.sh"
"$W/h3" pin -exec pool -tenants v1,v2,v3,v4,v5,v6,v7,v8 -gap 1100ms -idle 2s
"$W/h3" pin -exec pool -tenants "$(seq -s, -f 'v%g' 1 32)" -gap 150ms -idle 1s

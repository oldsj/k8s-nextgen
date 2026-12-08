#!/bin/sh
# B5: interruptible queries, but many at once from one actor. With 16 to 32
# concurrent cross joins the watchdog's abort comes more than 50 ms after the
# deadline (laptop also loaded by other work; numbers vary run to run), and
# bob's 5 ms query sometimes runs past its own 200 ms deadline.
. "$(dirname "$0")/lib.sh"
"$W/harness" pair -repeat 4s -n 16 -vsql "SELECT name, node FROM instance ORDER BY node, name LIMIT 20" -attack "SELECT count(*) FROM instance a, instance b"
"$W/harness" pair -repeat 4s -n 32 -amode gv -vsql "SELECT name, node FROM instance ORDER BY node, name LIMIT 20" -attack "SELECT count(*) FROM instance a JOIN instance b ON a.tenant = b.tenant"

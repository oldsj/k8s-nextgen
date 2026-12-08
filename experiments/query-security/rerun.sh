#!/usr/bin/env bash
# Builds qs, seeds the fixture, reruns the builder's key checks, then replays
# every red-team repro in redteam/. Run from anywhere; laptop only.
set -uo pipefail
cd "$(dirname "$0")"
go build -o qs . || exit 1
./qs seed
q() { echo "\$ qs query $*"; ./qs query "$@"; echo "exit $?"; echo; }
echo "== design queries"
Q1="SELECT w.name, d.code, d.started_at FROM diagnosis d JOIN workload w ON d.target = w.id WHERE d.code = 'R0102' AND d.started_at >= '2026-12-01T00:00:00Z' AND d.ended_at IS NULL ORDER BY w.name"
Q2="SELECT w.name FROM workload w JOIN reference r ON r.from_id = w.id JOIN database db ON r.to_id = db.id WHERE db.name = 'orders'"
Q3="SELECT i.name, i.revision, i.node FROM instance i WHERE i.revision = 7 AND i.state = 'running'"
for m in v gv; do
  q --mode $m --actor alice "$Q1"
  q --mode $m --actor alice "$Q2"
  q --mode $m --actor bob "$Q2"
  q --mode $m --actor alice --as-of 2026-12-03T03:00:00Z "$Q3"
done
echo "== must fail for alice"
q --actor alice "WITH widget AS (SELECT * FROM main.objects) SELECT * FROM widget"
q --actor alice "SELECT * FROM sqlite_dbpage"
q --actor alice --as-of 2026-12-01T12:00:00Z "SELECT color FROM widget"
q --actor bob --as-of 2026-12-01T12:00:00Z --tenant root/a "SELECT * FROM widget"
echo "== budget"
q --actor alice "SELECT 1 UNION ALL SELECT count(*) FROM instance a, instance b WHERE a.name = b.name || ''"
QS_LEGACY=1 q --actor alice "SELECT length(k) FROM (SELECT printf('%.*c', 900000, 'x') || name AS k FROM instance ORDER BY k)"
echo "== fix round: worker cost on the design's queries"
./qs wbench -n 10
echo "== red team repros (against the default: worker per query, fixed construction)"
shopt -s nullglob
for r in redteam/repro-*.sh redteam-a/repro-*.sh redteam-b/repro-b1-*.sh redteam-b/repro-b2-*.sh; do
  echo "---- $r"
  bash "$r"
  echo "exit $?"
done
echo "== red team B's b3 to b5 run their own in-process harness (the first construction);"
echo "   the worker-process versions are run/fix/pair.sh, on Linux as root."

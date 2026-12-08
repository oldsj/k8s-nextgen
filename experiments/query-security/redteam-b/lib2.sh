# Sourced by the retest scripts (fix round). Builds qs and harness2 (the
# builder's fix-round code, unchanged, plus harness2/zz_rtb.go) into a temp
# dir, copies the fixture there and adds actors a2..a8, t1..t8, x1..x64 that
# read root/a. On Linux run as root in a throwaway VM: workers go into cgroups
# under $QS_CGROUP (default /sys/fs/cgroup/qs-rtb). On macOS only the kill applies.
set -e
RB=$(cd "$(dirname "$0")" && pwd)
QSDIR=$(dirname "$RB")
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
[ -f "$QSDIR/run/qs.db" ] || (cd "$QSDIR" && go build -o "$W/qs-seed" . && "$W/qs-seed" seed)
(cd "$QSDIR" && CGO_ENABLED=0 go build -o "$W/qs" .)
(cd "$RB/harness2" && CGO_ENABLED=0 go build -o "$W/harness2" .)
cp "$QSDIR/run/qs.db" "$W/qs.db"
export QS_DB="$W/qs.db" QS_LOG="$W/server.log" QS_CGROUP="${QS_CGROUP-/sys/fs/cgroup/qs-rtb}"
"$W/harness2" seedx >/dev/null
VS="SELECT name, node FROM instance ORDER BY node, name LIMIT 20"
VG="SELECT group_concat(name || node, ',') FROM instance"
# H: ~46 MB of SQLite heap from group_concat alone (no printf), then 13 rows out.
H="WITH b AS MATERIALIZED (SELECT group_concat('xxxxxxxxxx', '') s FROM (SELECT 1 FROM instance LIMIT 7500)), c AS MATERIALIZED (SELECT i.name || b.s k FROM b, instance i LIMIT 600) SELECT k FROM c"
m() { "$W/harness2" multi "$@" | sed 's/| past deadline (total.*//' | grep -E '^(victim|attack|supervisor)'; }

# Sourced by the final-retest scripts (second fix round). Builds harness3
# (the builder's second-round code, unchanged, plus harness3/zz_rtb.go) into
# a temp dir, copies the fixture and adds: actors a2..a8, x1..x64 (root/a),
# tenants root/u1..u8 (builder's seedt), root/v1..v32 (actor vN, 2,000
# instances each), child tenants root/a/c1..c8 (actor caN) and actors
# e1..e64 whose grant on root/a has expired. Linux, as root, in a throwaway
# VM: workers go into cgroups under $QS_CGROUP (default /sys/fs/cgroup/qs-rtb).
set -e
RB=$(cd "$(dirname "$0")" && pwd)
QSDIR=$(dirname "$RB")
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
(cd "$RB/harness3" && CGO_ENABLED=0 go build -o "$W/h3" .)
cp "$QSDIR/run/qs.db" "$W/qs.db"
export QS_DB="$W/qs.db" QS_LOG="$W/server.log" QS_CGROUP="${QS_CGROUP-/sys/fs/cgroup/qs-rtb}"
"$W/h3" seedx >/dev/null; "$W/h3" seedt >/dev/null; "$W/h3" seedn -n 32 >/dev/null
VS="SELECT name, node FROM instance ORDER BY node, name LIMIT 20"
CJ="SELECT count(*) FROM instance a, instance b"
f() { sed 's/| past deadline (total.*//' | grep -E '^(victim|attack|supervisor|sampler|read copy|steady|bursts|bob|outcomes|copies|idle|journal)'; }

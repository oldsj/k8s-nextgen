#!/bin/zsh
# N6/N7 (final retest): the read copy. Builds a scratch copy of the package plus
# rtcopy/zz_rtcopy.go.txt (the builder's files are not changed) and runs
#   revoke: how long a revoked grant still reads (about 1 s)
#   asof idle|bulk|longtx: lag between "data as of" and when a tenant first sees
#   that copy, while another tenant is idle, bulk-inserts or writes slowly.
set -e
cd "$(dirname "$0")/.."
SP="${TMPDIR:-/tmp}/qs-rt-a"; rm -rf "$SP/qsa"; mkdir -p "$SP/qsa" "$SP/rc"
cp *.go go.mod go.sum "$SP/qsa/"; cp redteam-a/rtcopy/zz_rtcopy.go.txt "$SP/qsa/zz_rtcopy.go"
(cd "$SP/qsa" && go build -o qsa .)
cp run/qs.db "$SP/rc/live.db"; QS_DB="$SP/rc/live.db" "$SP/qsa/qsa" rtcopy revoke
for a in idle bulk; do cp run/qs.db "$SP/rc/live.db"; echo "== other tenant: $a"; QS_DB="$SP/rc/live.db" "$SP/qsa/qsa" rtcopy asof $a; done

#!/usr/bin/env bash
# Reads work/results.tsv (pass, proxy, metric, value) and prints, for each metric, the median
# and the range over the passes for each proxy: "metric  go: median (min to max)  rust: ...".
cd "$(dirname "$0")/../work"
awk -F'\t' '
$4 ~ /^[0-9]+$/ { k = $3 SUBSEP $2; n[k]++; v[k, n[k]] = $4; if (!($3 in seen)) { seen[$3] = 1; order[++m] = $3 } }
function stat(metric, side,   k, i, j, c, a, t) {
  k = metric SUBSEP side; c = n[k]; if (!c) return "-"
  for (i = 1; i <= c; i++) a[i] = v[k, i]
  for (i = 1; i <= c; i++) for (j = i + 1; j <= c; j++) if (a[j] < a[i]) { t = a[i]; a[i] = a[j]; a[j] = t }
  return sprintf("%d (%d to %d)", a[int((c + 1) / 2)], a[1], a[c])
}
END { for (i = 1; i <= m; i++) printf "%-34s go: %-28s rust: %s\n", order[i], stat(order[i], "go"), stat(order[i], "rust") }
' results.tsv
grep -P '\tttfb\t|closed_by_server|\tconns_' results.tsv | sort -k3,3 -k2,2

#!/usr/bin/env bash
# scripts/lock.sh acquire | release    the shared benchmark lock, owner store-faults.
# acquire retries every 10 s, waits 120 s after this track's last release,
# and breaks a lock older than 30 minutes. Holds are at most 25 minutes:
# callers release between runs.
set -euo pipefail
source "$(dirname "$0")/../../local.env"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
STAMP=${TMPDIR:-/tmp}/store-faults-lock-released
case "${1:-}" in
acquire)
	if [ -f "$STAMP" ]; then
		age=$(( $(date +%s) - $(cat "$STAMP") ))
		[ "$age" -lt 120 ] && sleep $((120 - age))
	fi
	while ! kc create configmap bench-lock --from-literal=owner=store-faults >/dev/null 2>&1; do
		created=$(kc get configmap bench-lock -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null || true)
		if [ -n "$created" ]; then
			c=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$created" +%s 2>/dev/null || date -u -d "$created" +%s)
			if [ $(( $(date +%s) - c )) -gt 1800 ]; then
				echo "lock: breaking a lock older than 30 minutes" >&2
				kc delete configmap bench-lock --ignore-not-found >/dev/null
				continue
			fi
		fi
		sleep 10
	done
	echo "lock: acquired $(date -u +%H:%M:%SZ)" ;;
release)
	kc delete configmap bench-lock --ignore-not-found >/dev/null
	date +%s > "$STAMP"
	echo "lock: released $(date -u +%H:%M:%SZ)" ;;
*) echo "usage: $0 acquire | release" >&2; exit 2 ;;
esac

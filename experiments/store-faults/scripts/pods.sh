#!/usr/bin/env bash
# scripts/pods.sh up | down        create or delete sf-0 and sf-1
# SF_PRIVILEGED=1 uses privileged: true instead of CAP_SYS_ADMIN (the fallback).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/../../local.env"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
if [ "${SF_PRIVILEGED:-0}" = 1 ]; then
	SEC='      privileged: true'
else
	SEC='      capabilities: {add: [SYS_ADMIN]}'
fi
mk() { # name cpu mem shm
	sed -e "s/__NAME__/$1/" -e "s/__CPU__/$2/g" -e "s/__MEM__/$3/g" -e "s/__SHM__/$4/" -e "s/__NODE__/$SPIKE_NODE/" "$HERE/pod.yaml" |
		awk -v sec="$SEC" '{ if ($0 == "__SEC__") print sec; else print }'
}
case "${1:-}" in
up)
	{ mk sf-0 8 10Gi 6Gi; echo ---; mk sf-1 4 8Gi 5Gi; } | kc apply -f -
	kc wait --for=condition=Ready pod/sf-0 pod/sf-1 --timeout=300s
	for p in sf-0 sf-1; do kc exec "$p" -- mkdir -p /work/bin /work/tpl /work/results /mem; done ;;
down) kc delete pod sf-0 sf-1 --ignore-not-found ;;
*) echo "usage: $0 up | down" >&2; exit 2 ;;
esac

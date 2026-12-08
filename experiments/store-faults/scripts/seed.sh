#!/usr/bin/env bash
# scripts/seed.sh homelab | 1k [pod...]   make a seed template in the pods (no lock), for FIRSTBUILD_REV
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/../../local.env"
kc() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
REV=$(git -C "$HERE/../../.." rev-parse --short "${FIRSTBUILD_REV:?}")
SIZE=$1; shift
for pod in "${@:-sf-0 sf-1}"; do
	for p in $pod; do
		kc exec "$p" -- env REV="$REV" bash /work/scripts/seed.sh "$SIZE"
	done
done

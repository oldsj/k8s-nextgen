#!/usr/bin/env bash
# Run on the laptop. Copies this folder's sources to the measuring machine. With --go it also
# builds the prototype's Go binary for linux/amd64 from this worktree and copies it and the
# Go sources (for the build-time comparison). MICROVM_SSH is the ssh target.
set -euo pipefail
: "${MICROVM_SSH:?set MICROVM_SSH to the ssh target of the measuring machine}"
here=$(cd "$(dirname "$0")/.." && pwd)
ssh "$MICROVM_SSH" 'mkdir -p rp/src/bin rp/scripts rp/work rp/probes/src'
scp -q "$here/Cargo.toml" "$MICROVM_SSH:rp/"
if [ -f "$here/Cargo.lock" ]; then scp -q "$here/Cargo.lock" "$MICROVM_SSH:rp/"; fi
scp -q "$here/src/main.rs" "$MICROVM_SSH:rp/src/"
scp -q "$here/src/bin/rp-tool.rs" "$MICROVM_SSH:rp/src/bin/"
scp -q "$here"/scripts/*.sh "$MICROVM_SSH:rp/scripts/"
scp -q "$here/probes/Cargo.toml" "$MICROVM_SSH:rp/probes/"
if [ -f "$here/probes/Cargo.lock" ]; then scp -q "$here/probes/Cargo.lock" "$MICROVM_SSH:rp/probes/"; fi
scp -q "$here/probes/src/main.rs" "$MICROVM_SSH:rp/probes/src/"
if [ "${1:-}" = "--go" ]; then
  mkdir -p "$here/bin"
  (cd "$here/../first-build" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 nice -n 19 go build -p 2 -trimpath -ldflags='-s -w' -o "$here/bin/nextgen-linux-amd64" ./cmd/nextgen)
  scp -q "$here/bin/nextgen-linux-amd64" "$MICROVM_SSH:rp/work/nextgen"
  (cd "$here/../first-build" && COPYFILE_DISABLE=1 tar czf - --exclude bin go.mod go.sum cmd internal) |
    ssh "$MICROVM_SSH" 'mkdir -p rp/work/first-build && tar xzf - -C rp/work/first-build 2>/dev/null'
fi
echo synced

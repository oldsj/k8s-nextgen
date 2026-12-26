#!/usr/bin/env bash
# Builds the programs of the bundle as they ship, for the processor of this machine: with the
# profile `bundle`, and ng-super linked statically against musl.
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree bundle/programs.sh OUT      OUT is a folder
#
# Each is built alone. Built in one call, two programs share each crate with the features that either
# asked for: ng-agent, which runs as root, would hold what ng-edge offers the public.
set -euo pipefail

[ "$#" -eq 1 ] && [ -n "${CARGO_TARGET_DIR:-}" ] || { echo "usage: CARGO_TARGET_DIR=DIR programs.sh OUT" >&2; exit 2; }
mkdir -p "$1"
OUT=$(realpath -- "$1")
MUSL=$(uname -m)-unknown-linux-musl
cd "$(dirname "$0")/.."
rustup target add "$MUSL"

build() {
	local package=$1 program=$2
	cargo build --locked --profile bundle -p "$package" "${@:3}"
	cp "$CARGO_TARGET_DIR/${4:+$4/}bundle/$program" "$OUT/"
}
build ng-server ngd
build ng-agent ng-agent
build ng-fetch ng-fetch
build ng-edge ng-edge
build ng-cli nextgen
build ng-super ng-super --target "$MUSL"

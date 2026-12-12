#!/usr/bin/env bash
# A raw read of the store named in ng-api is refused: ng-api has no store crate among its
# dependencies, so the store's reader cannot be named (E0433).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" raw-read mistake-raw-read E0433

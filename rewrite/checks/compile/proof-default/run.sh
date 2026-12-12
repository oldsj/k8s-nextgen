#!/usr/bin/env bash
# A proof made by `Default` in ng-api is refused: a proof has no Default (E0277).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-default mistake-proof-default E0277

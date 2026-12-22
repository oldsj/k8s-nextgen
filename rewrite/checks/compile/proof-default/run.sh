#!/usr/bin/env bash
# A proof made by `Default` in ng-api is refused: the proof's type cannot be named outside
# ng-authz (E0425, "cannot find type").
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-default mistake-proof-default E0425

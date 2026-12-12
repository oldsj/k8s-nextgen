#!/usr/bin/env bash
# A proof made by field literal in ng-api is refused: its fields are private to ng-authz (E0451).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-literal mistake-proof-literal E0451

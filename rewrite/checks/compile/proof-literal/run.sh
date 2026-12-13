#!/usr/bin/env bash
# A proof made by field literal in ng-api is refused: the proof is private to ng-authz, so there
# is no struct of that name to make (E0422).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-literal mistake-proof-literal E0422

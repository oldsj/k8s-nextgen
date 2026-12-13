#!/usr/bin/env bash
# A proof asked for by a handler, to keep past its request (its actor leaked to 'static), is
# refused: no route is given a proof; `prove` is private to ng-authz and the proof is made and
# spent inside `Reads::read` (E0624, a private method).
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" proof-kept mistake-proof-kept E0624

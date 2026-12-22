#!/usr/bin/env bash
# A handler that writes a credential file of its own, opens it and offers the actor it gets for
# a read is refused: the reads check a token against the server's credentials only and take no
# actor from a caller, and the only way to a proof is private to ng-authz (E0624, a private
# method). The verifier's planted route of C2's check did this and was given another tenant's
# objects.
exec bash "$(dirname "${BASH_SOURCE[0]}")/../proof.sh" own-auth mistake-own-auth E0624

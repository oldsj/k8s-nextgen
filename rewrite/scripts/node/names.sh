#!/usr/bin/env bash
# A route under the cluster's own domain, from a real ngd to a client that checks everything (PLAN.md,
# B10a).
#
# Usage, as root: names.sh BIN
#
#   BIN     holds ngd, ng-agent, ng-super, ng-edge, ng-fakenode and the bundle's mkfs.erofs
#           (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs what secrets.sh needs, and openssl. It gives the machine 192.0.2.7 for as long as it runs,
# on a link of its own.
#
#   1. a gateway whose address the machine does not have, and then one whose port another program has:
#      each is told, with what it takes, and ends when the page is served;
#   2. the root comes from the gateway over plain HTTP and from the API, and a route's plan has its
#      fingerprint. It vouches for the cluster's domain and nothing else. A client that has it and checks
#      everything gets the page, and one that is not signed in is sent to the sign-in host;
#   3. the key's file is removed and ngd killed, also between the key's sealing and the entry that names
#      it: each time there is one certificate again, under the same root, with nobody asked;
#   4. certificates are renewed, by times made shorter, while a client asks without a pause: no request
#      fails, and the keys that nothing uses are gone;
#   5. a second node, whose agent cannot sign people in, is sent its gateway alone: no route that needs a
#      sign-in, and no key of a name that it does not serve;
#   6. the route and the domain are deleted, and nothing is served.
#
# Ends NAMES PASS or NAMES FAIL.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/names_run.py" "$@"

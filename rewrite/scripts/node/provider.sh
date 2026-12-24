#!/usr/bin/env bash
# Sign-in by an identity provider, from a real ngd and gateway to a browser that checks everything (PLAN.md,
# B10b). The provider is a stand-in, agent/provider_standin.py: no real one is asked.
#
# Usage, as root: provider.sh BIN
#
#   BIN     holds ngd, ng-agent, ng-super, ng-edge, ng-fakenode and the bundle's mkfs.erofs
#           (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs what names.sh needs. It gives the machine 192.0.2.7 for as long as it runs, on a link of its own,
# and the provider a machine, which is a network namespace. ngd finds it by a hosts file that it alone sees.
#
#   1. a provider is declared, first with another issuer than its own. A person of its group is let in to a
#      route for groups, and to the next page with no other sign-in. They are no person of the cluster,
#      whatever their name: a page for members is not theirs;
#   2. who is in none of a route's groups is not let in. A group that is taken away counts from the next
#      sign-in;
#   3. a token for another client, of another issuer, late, of another sign-in, with no signature or with no
#      subject signs nobody in, nor does what another browser brought back, a second time, or a node that does
#      not serve the gateway;
#   4. while the provider takes 6 s, the node's link carries a sign-in by a code. While it is away, who is
#      signed in stays so, also after a kill of ngd, and a code lets people in;
#   5. the root ends a sign-in, and all of a provider's end with it. No code, token or secret is in a log.
#
# Ends PROVIDER PASS or PROVIDER FAIL. The break: the audience of a token is not checked, and one that was
# made for another client signs a person in.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/provider_run.py" "$@"

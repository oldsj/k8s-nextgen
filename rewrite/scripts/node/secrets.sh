#!/usr/bin/env bash
# Secrets on a real machine, and the right to a private image (PLAN.md, B8).
#
# Usage, as root: secrets.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super, ng-fetch, ng-edge and the
#           bundle's mkfs.erofs (bundle/mkfs-erofs.sh), built for this machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#   MOST    how many instances at their limits it starts at most (default: as many as the node takes)
#
# It needs what limits.sh needs, and openssl. While it runs, /etc/hosts and the machine's list of
# certificate authorities are its own, mounted over the system's. The registry is the script's, on an
# address of its own, and so is its password.
#
#   1. the largest that admission allows one instance starts, in each of its forms: the most files,
#      the most variables, the longest command; and none takes more than 2 MiB of the memory that is
#      kept for secrets;
#   2. the least that a workload may declare, 32 MiB, is its own: one alone and 23 at once, plain and
#      with all the secrets an instance may have, run and do not end; and as many of the largest as
#      the node takes, and one more, small, starts and reads its secret;
#   3. a new version: the instance reads it, and the old value is nowhere in the node's memory for it;
#   4. a value that was not sent stops its own instance, and one that is sent later starts it;
#   5. that memory full: what runs goes on, what cannot start says so, and the rest is made up for
#      when there is room, so that an agent with no control plane starts from it;
#   6. a private image runs for the login that may pull it, and is refused to others in the same words
#      while it is on its way and when it is here; who has shown the right starts it with the registry
#      away; a new password shows it again, with one document asked for and no layer; and a fetcher
#      that lies about it is not believed;
#   7. the same image by a tag: with it here, a new generation asks for manifests and no layer; with the
#      registry stopped, out of order or asked too often, it starts with what that tag last gave to that
#      login, and with no other; on a refusal and on "there is none" it does not start.
#
# Ends SECRETS PASS or SECRETS FAIL. The break: `may` in ng-agent's images.rs made to
# let an image that is here start for whoever names it; and `given` there made to look past
# the login, which 7 shows. The break of 2: ng-agent with `memory` for the
# limit in place of `limit`, which shows only on a kernel where gVisor takes the more (ADR 0013), as
# the hosted machines' is.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/secrets_run.py" "$@"

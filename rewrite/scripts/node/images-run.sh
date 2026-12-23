#!/usr/bin/env bash
# Twenty public images a home cluster runs (images/public.txt) start as they were published (PLAN.md,
# B5): fetched and built by the agent, then run in a sandbox with their own command, user, environment
# and signal. A run by hand: it fetches gigabytes.
#
# Usage, as root: CACHE=FOLDER images-run.sh BIN [WORD...]
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super, ng-edge, ng-fetch and the
#           bundle's mkfs.erofs (bundle/mkfs-erofs.sh), built for this machine
#   WORD    only the images whose name holds one of these
#   CACHE   a folder that keeps the images: a registry is asked for each once
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# An image that needs a setting to start gets it, and the list in images_run.py says which. One whose
# application waits for another program is expected to start and to say so. It needs what limits.sh
# needs, gcc, a network, 8 GiB of free disk and 2 GiB of memory.
#
# Ends IMAGES-RUN PASS or IMAGES-RUN FAIL, after a table of what each did.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/images_run.py" "$@"

#!/bin/bash
# hold.sh <pod> <script> : take the bench lock (time-sliced), run the script in the pod for at most 10 minutes, release
cd "$(dirname "$0")"
./lock.sh take || exit 1
timeout 590 ${KR:-/private/tmp/claude-501/s/265205078425/scratchpad/kr} "$1" "$2"
rc=$?; ./lock.sh drop; exit $rc

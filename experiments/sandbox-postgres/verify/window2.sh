#!/bin/bash
# window2.sh <pod> <script> : one benchmark-lock hold (at most 10 minutes) running one script
cd "$(dirname "$0")"; ../lock.sh take || exit 1; date +%T; timeout 570 ./kr.sh "$1" "$2"; date +%T; ../lock.sh drop

#!/bin/bash
# window1.sh : one benchmark-lock hold: kata then runc, like for like (kq1.sh)
cd "$(dirname "$0")"; ../lock.sh take || exit 1
date +%T; timeout 280 ./kr.sh sbpg-kata kq1.sh kata; timeout 280 ./kr.sh sbpg-node kq1.sh runc; date +%T
../lock.sh drop

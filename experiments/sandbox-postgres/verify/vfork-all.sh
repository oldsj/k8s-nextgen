#!/bin/bash
# vfork-all.sh : runs the author's fork.sh three times, each followed by vident.sh and fork-reset.sh
for i in 1 2 3; do echo "######## run $i $(date +%T)"; bash /work/sp/fork.sh; echo "######## vident run $i"; bash /work/v/vident.sh; bash /work/sp/fork-reset.sh >/dev/null 2>&1; sleep 3; done

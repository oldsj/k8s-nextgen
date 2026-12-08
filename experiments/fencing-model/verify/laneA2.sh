#!/bin/sh
cd "$(dirname "$0")"
for n in nowit-bug twotie twotie-race twotie-B wit wit-nonetpat degraded-nowit-pending degraded-nowit-fl degraded-nowit-flfix degraded-wit-fl degraded-wit degraded-nowit restart-resume restart-resume-wit restart-resume-pending restore-asis restore-fix witany witany-fix rejoin-noepoch rejoin-naive rejoin-fix rejoin-naive-small witany-small combined-nowit combined-wit combined-nowit-grant-small combined-nowit-small combined-wit-small combined-wit-grant-n0 combined-wit-grant-w2n0 combined-wit-n0; do
  ./v.sh $n 1200; sleep 5
done
echo LANEA-DONE >> out/summary.txt

#!/usr/bin/env bash
# reset.sh RES : heal the network, make VM 1 the only primary, wait for UpToDate everywhere, reset C.
source "$(dirname "$0")/lib.sh"
RES=${1:-rw}; NODES="1 2 3"; [ "$RES" = rn ] && NODES="1 2"; RUN_DIR=$STATE
"$D/net.sh" heal >/dev/null
for n in $NODES; do vm $n "rm -f /var/tmp/stop-x; touch /var/tmp/stop-all; pkill -f writer.sh; true"; done
for n in $NODES; do [ $n != 1 ] && vm $n "drbdadm secondary $RES 2>/dev/null; true"; done
for n in $NODES; do vm $n "drbdadm adjust $RES 2>&1 | grep -v '^$' ; true"; done
ctl reset 1 1,2
for i in $(seq 20); do vm 1 "drbdadm status $RES" | grep -q Connecting || break; sleep 1; done
vm 1 "drbdadm primary $RES 2>&1 || true"
wait_synced 120
for n in $NODES; do vm $n "drbdadm status $RES"; done
ctl reset 1 1,2

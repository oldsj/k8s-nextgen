#!/usr/bin/env bash
# Who reaches what on a node, each pair tried (PLAN.md, B6; ADRs 0023, 0032 and 0033): an instance
# reaches the workloads it calls and the destinations it declares, by name, and nothing else.
#
# Usage, as root: net.sh BIN
#
#   BIN     holds ng-agent, ng-standin (an example of ng-agent), ng-super and ng-edge, built for this
#           machine
#   RUNSC   the pinned runsc, with its helpers beside it (default /usr/local/bin/runsc)
#
# It needs python3, a static busybox, mkfs.erofs, mkfs.ext4, nft, ip and setpriv, and a machine that is
# no node. While it runs, the machine asks a name server of the script's, which passes on what it does not
# know. It removes all it made.
#
#   1. three instances, the node, a machine beside it and one on the internet, over IPv6 and IPv4, by
#      address and by name; one that tries from its first moment on; the users of our own programs;
#   2. calls and destinations given and taken away while they run, and what is open then; an execution
#      that is over and of which something is left;
#   3. an application on IPv4 alone, and its relay: who may call it, false sources, a call taken away, one
#      that opens connections without end, its program killed; the agent replaced, in 6;
#   4. names: declared, not declared, private, of many addresses, one asked for without end;
#   5. a taken gVisor process: false sources, what passes without a connection, false neighbors, and
#      connections without end, also of a tenant of 16 executions, to many destinations and to one; the
#      socket that a taken resolver has;
#   6. the resolver killed, and the agent, in every tool that it changes the machine with; the relay,
#      the resolver and the gateway killed in turn, under requests; another name server on the resolver's port;
#   7. rules that fail to load;
#   8. a connection opened while our rules were gone; another program's rules that drop what is
#      forwarded; an answer that has run out;
#   9. nothing is left, and the machine's settings are as before.
#
# Ends NET PASS or NET FAIL. The breaks: a tenant's part of the ports toward one destination
# taken out of the rules; the source check taken out; and who may call taken out for what is relayed.
set -euo pipefail
exec python3 -I "$(cd "$(dirname "$0")" && pwd)/agent/net.py" "$@"

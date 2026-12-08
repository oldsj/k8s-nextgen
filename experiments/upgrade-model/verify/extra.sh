#!/bin/bash
# Variants the author did not run: fixes A and B at releases 0 to 2, fix C at 0 to 2 with lagging members.
cd "$(dirname "$0")"
I="TypeOK U1 NoLostField NoFlipBack NoOldWrite"
L="LAG=TRUE MaxRollbacks=2 REINSTALL=TRUE MaxReinstall=1"
W='MaxRel=2 START="window" SKIP=TRUE'
one() { name=$1; inv=$2; shift 2; ./mkcfg.sh "$name" "$inv" "$@"; ./tlc.sh "$name" | head -1;
  grep -oE "Invariant [A-Za-z0-9]+ is violated|No error has been found|[0-9]+ distinct states found|depth of the complete state graph search is [0-9]+" out/$name.log | sort -u | tr '\n' ' '; echo; }
one x-generic2-window "$I" $W EXPANDGATE='"generic"'
one x-refuse2-window  "$I" $W EXPANDGATE='"refuse"'
one x-onefinal2-window-lag "$I" $W EXPANDGATE='"atfinal1"' $L MaxDecides=1 MaxWrites=1
one x-generic2-window-lag  "$I" $W EXPANDGATE='"generic"' $L MaxDecides=1 MaxWrites=1
one x-generic2-window-np   "$I" $W EXPANDGATE='"generic"' PRESERVE=FALSE

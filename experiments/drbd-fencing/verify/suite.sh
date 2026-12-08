#!/usr/bin/env bash
# suite.sh CASE[:N] ... : runs cases.py for each case N times; prints the VERIFY lines.
cd "$(dirname "$0")"
for c in "$@"; do n=${c#*:}; [ "$n" = "$c" ] && n=1; python3 cases.py ${c%%:*} $n 2>&1 | grep -E 'VERIFY|RESET FAILED|Traceback|Error' ; done

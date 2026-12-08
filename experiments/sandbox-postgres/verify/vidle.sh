#!/bin/bash
# vidle.sh : an idle scale-1 instance "i" under the author's runsc root, in netns sb5 (10.77.5.2), as in the author's Q4
cd /work; [ -e /var/run/netns/sb5 ] || ./mknet.sh sb5 5; [ -d /work/pg/i ] || ./initdb.sh /work/pg/i; ./bundle.sh /work/b/i /work/pg/i sb5
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"; $R list | grep -q '^i ' || $R run -detach -bundle /work/b/i i > /work/logs/i.out 2>&1
until psql -h 10.77.5.2 -U postgres -Atc 'select 1' >/dev/null 2>&1; do sleep 0.1; done; pgbench -h 10.77.5.2 -U postgres -i -s 1 -q postgres >/dev/null 2>&1; echo idle ready

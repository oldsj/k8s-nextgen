#!/bin/bash
# vfork.sh : one image restored twice onto two copies of its paired volume (the fork), each at a NEW address
# (so this is also the address-change test, host network), both written to. What do they share?
source /work/_v/vlib.sh; H=$(ip_of 24)
setup c4 /work/vpg/c4 v4 24 5
psql -h $H -Atc "select 'slot='||slot_name from pg_create_physical_replication_slot('standby1', true)"
load $H; sleep 3; I=/work/vimg/c4; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I c4; unload; A=$(cat /work/logs/acked.$H); echo "acked=$A"
$R delete -force c4
snap /work/vpg/c4 /work/vpg/c4-f1; snap /work/vpg/c4 /work/vpg/c4-f2
( cd /work/vpg/c4 && find . -type f ! -name postmaster.pid -exec md5sum {} + | sort -k2 > /tmp/origin.md5 )
net v5 25; net v6 26; bundle /work/vb/f1 /work/vpg/c4-f1 v5; bundle /work/vb/f2 /work/vpg/c4-f2 v6
restore f1 /work/vb/f1 $I & restore f2 /work/vb/f2 $I & wait
for n in 25 26; do waitup $(ip_of $n) 10000 && echo "answers at new address $(ip_of $n)"; done
psql -h $H -Atc 'select 1' >/dev/null 2>&1 && echo "OLD address $H answers (unexpected)" || echo "old address $H does not answer (expected: its netns has no server)"
for n in 25 26; do h=$(ip_of $n); echo "== fork at $h"
  psql -h $h -qc "create table tag(who text)" -c "insert into tag values ('$h')"
  checks $h $A
  psql -h $h -Atc "select 'sysid='||system_identifier from pg_control_system()"
  psql -h $h -Atc "select 'slots='||coalesce(string_agg(slot_name||':'||restart_lsn,','),'none') from pg_replication_slots"
  psql -h $h -Atc "select 'tags='||string_agg(who,',') from tag"
  psql -h $h -Atc "select 'server_addr='||inet_server_addr()"
done
for f in f1 f2; do echo "== $f: postmaster.pid $(head -3 /work/vpg/c4-$f/postmaster.pid | tr '\n' ' ')"
  pids=$($R ps $f 2>/dev/null | awk 'NR>1{print $2}' | head -0)
  # host processes of this sandbox (sandbox and gofer): which data directories do their open files point at?
  sp=$($R state $f | jq -r .pid); for p in $(pgrep -f "runsc.*$f" ) $sp; do ls -l /proc/$p/fd 2>/dev/null; done | grep -oE '/work/vpg/[^ ]*' | sed -E 's|(/work/vpg/[^/]*).*|\1|' | sort | uniq -c | sed "s/^/  $f open files under: /"
done
( cd /work/vpg/c4 && find . -type f ! -name postmaster.pid -exec md5sum {} + | sort -k2 > /tmp/origin2.md5 ); cmp -s /tmp/origin.md5 /tmp/origin2.md5 && echo "origin directory unchanged by both forks' writes" || echo "ORIGIN DIRECTORY CHANGED"
stopc f1; stopc f2

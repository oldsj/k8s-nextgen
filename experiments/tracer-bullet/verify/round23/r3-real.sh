#!/usr/bin/env bash
# Round 3 on the real node (the OrbStack machine, gVisor): probe address, IPv4-only, stop
# listening, accept-and-silent, child OOM, memory below gVisor's overhead, flapping, a
# crash after being ready. Port 7495. Cleans up every tb- container, netns and cgroup.
set -uo pipefail
export TB_PORT=${TB_PORT:-7495}
. "$(dirname "$0")/lib.sh"
WL=$(cd "$(dirname "$0")" && pwd)/wl
trap 'cleanup_all; real_stop >/dev/null 2>&1' EXIT
st() { q "select json_extract(fields,'\$.placement_generation') from objects where kind='instance' and json_extract(fields,'\$.workload_id')=(select id from objects where kind='workload' and name='$1')"; }
diags() { q "select h.log_index, w.name, json_extract(h.fields,'\$.code'), json_extract(h.fields,'\$.generation'), coalesce(json_extract(h.fields,'\$.ended_at'),'open'), coalesce(json_extract(h.fields,'\$.end_reason'),'') from history h join objects w on w.id=h.belongs_to where h.kind='diagnosis' and w.name='$1' order by h.log_index"; }
now() { "$TB" view workload $1 | grep -E '^  now' ; }
cid() { q "select id from objects where kind='instance' and json_extract(fields,'\$.workload_id')=(select id from objects where kind='workload' and name='$1')"; }

fresh; start_server; real_stop >/dev/null 2>&1; real_agent start | tail -1 || exit 1

echo "== 1. where the probe connects (probe: httpd on [::]:8080)"
"$TB" apply -f $WL/probe.json --request-id p1 | tail -1
ID=$(cid probe); echo "instance $ID"
"$TB" view workload probe | grep -E 'address|now|fd54|10\.88' | head -4
invm "R='runsc --root /run/tb-runsc'; ip netns list | grep tb-; for n in \$(ip netns list | awk '/^tb-/{print \$1}'); do echo \"netns \$n:\"; ip -n \$n -o addr | awk '{print \"   \",\$2,\$3,\$4}'; done
  echo 'runsc containers:'; \$R list | sed 's/^/   /'
  echo 'process tree of the sandbox (host view):'; ps -eo pid,ppid,comm,args --forest | grep -E 'runsc|gofer|sentry|gvisor' | grep -v grep | cut -c1-150 | sed 's/^/   /'
  echo 'processes inside the sandbox (runsc ps):'; for id in \$(\$R list -quiet | grep '^tb-'); do \$R ps \$id | sed 's/^/   /'; done
  echo 'the agent process: which netns is it in?'; readlink /proc/\$(cat /var/lib/tb/agent.pid)/ns/net; readlink /proc/1/ns/net
  echo 'routes from the host to the instance:'; ip -6 route | grep fd54 | head -3; ip route | grep 10.88 | head -3
  echo 'netstat inside the netns (gVisor owns the stack, so the host netns shows no listener):'; ip netns exec \$(ip netns list | awk '/^tb-/{print \$1}' | head -1) ss -ltn 2>&1 | head -4"

echo; echo "== 2. a process that listens on IPv4 only (httpd -p 0.0.0.0:8080)"
"$TB" apply -f $WL/v4only.json --request-id v1 2>&1 | grep -E 'R01|failed|converged|IPv4|help|listens' | head -8
"$TB" explain workload v4only 2>&1 | grep -E 'R010|IPv4|help|accepts' | head -6
curl -s "$TB_SERVER/v1/objects?kind=diagnosis" >/dev/null
echo "diagnosis facts: $(q "select json_extract(fields,'\$.code')||' '||coalesce(json_extract(fields,'\$.facts'),'') from objects where kind='diagnosis' and belongs_to=(select id from objects where kind='workload' and name='v4only')" | cut -c1-400)"
grep -o '"ipv4[^,]*' "$RUN/server.log" | head -2
"$TB" delete workload v4only --request-id v1d >/dev/null

echo; echo "== 3. listens, then stops after 12 s; a caller calls it every 2 s"
"$TB" apply -f $WL/stopper.json --request-id s1 | tail -2
for t in 5 15 25 35; do sleep $(( t==5 ? 0 : 10 )); echo "-- t+~${t}s:"; now stopper; now caller; done
diags stopper; diags caller
echo "caller output (last lines):"; "$TB" view workload caller | sed -n '/last output/,/^  [a-z]/p' | head -8
"$TB" delete workload stopper --request-id s1d >/dev/null; "$TB" delete workload caller --request-id s1e >/dev/null

echo; echo "== 4. accepts and never answers (nc -lk -e sleep); a caller with a 2 s timeout"
"$TB" apply -f $WL/silent.json --request-id n1 | tail -2
sleep 10; now silent; now caller2; diags silent
"$TB" view workload caller2 | sed -n '/last output/,/^  [a-z]/p' | head -6
"$TB" delete workload silent --request-id n1d >/dev/null; "$TB" delete workload caller2 --request-id n1e >/dev/null

echo; echo "== 5. a child process killed for memory (64 MiB; httpd as PID 1's child keeps running)"
"$TB" apply -f $WL/childoom.json --request-id o1 | tail -1
sleep 12; now childoom; diags childoom
"$TB" explain workload childoom | sed -n '/open diagnosis/,$p' | head -14
"$TB" view workload childoom | grep -iE 'memory|oom|kill' | head -6
ID=$(cid childoom); invm "cat /sys/fs/cgroup/tb/tb-$ID-g1/memory.events"
sleep 32; echo "-- 44 s after: "; now childoom; diags childoom
"$TB" delete workload childoom --request-id o1d >/dev/null

echo; echo "== 6. memory below gVisor's own overhead (memory_mib 16, then 8)"
"$TB" apply -f $WL/lowmem.json --request-id m1 2>&1 | grep -E 'P0|R01|converged|failed|ready' | tail -4
"$TB" explain workload lowmem | sed -n '/open diagnosis/,$p' | head -12
sed 's/"memory_mib": 16/"memory_mib": 8/' $WL/lowmem.json > $T/lowmem8.json
"$TB" plan -f $T/lowmem8.json 2>&1 | grep -E 'error|P0' | head -3
"$TB" delete workload lowmem --request-id m1d >/dev/null

echo; echo "== 7. flapping: up 4 s, down 4 s, for 60 s (ready_within_s 3)"
"$TB" apply -f $WL/flap.json --request-id f1 >/dev/null; sleep 60
echo "diagnosis entries for flap: $(q "select count(*) from history h join objects w on w.id=h.belongs_to where h.kind='diagnosis' and w.name='flap'") (log entries), distinct diagnoses $(q "select count(distinct h.id) from history h join objects w on w.id=h.belongs_to where h.kind='diagnosis' and w.name='flap'")"
diags flap
echo "instance status reports while flapping: $(q "select count(*) from history where kind='instance_status' and belongs_to=(select id from objects where kind='instance' and json_extract(fields,'\$.workload_id')=(select id from objects where kind='workload' and name='flap'))" 2>/dev/null)"
"$TB" delete workload flap --request-id f1d >/dev/null

echo; echo "== 8. ready for 4 s, then exits 1, over 90 s: does backoff grow?"
"$TB" apply -f $WL/crashready.json --request-id c1 >/dev/null; sleep 90
q "select revision, json_extract(fields,'\$.placement_generation'), json_extract(fields,'\$.failures'), json_extract(fields,'\$.restart_reason'), at from history where kind='instance' and json_extract(fields,'\$.workload_id')=(select id from objects where kind='workload' and name='crashready') order by revision"
diags crashready
"$TB" delete workload crashready --request-id c1d >/dev/null

echo; echo "== 9. round 1's case: the container dies while the agent is down"
"$TB" apply -f $WL/probe.json --request-id p2 >/dev/null 2>&1; sleep 2
ID=$(cid probe); real_agent kill >/dev/null 2>&1
invm "runsc --root /run/tb-runsc kill tb-$ID SIGKILL 2>&1; sleep 1; runsc --root /run/tb-runsc list | grep tb-$ID"
sleep 12; echo "-- agent down 12 s: $(now probe)"
real_agent start | tail -1; sleep 8
now probe; q "select revision, json_extract(fields,'\$.placement_generation'), coalesce(json_extract(fields,'\$.restart_reason'),'') from history where kind='instance' and id='$ID' order by revision"
diags probe
echo; echo "== cleanup"; real_stop | tail -1
invm "runsc --root /run/tb-runsc list -quiet | grep -c '^tb-'; ip netns list | grep -c '^tb-'; ls /sys/fs/cgroup/tb/ 2>/dev/null | grep -c '^tb-'"

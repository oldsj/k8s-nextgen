#!/bin/bash
# wake.sh <proxy|nfq|none|running> <id> <netns> <ip> <n> [restore flags]
# n cycles of: checkpoint (sleep) -> client connects -> held while restore runs -> first answer.
M=$1; ID=$2; NS=$3; IP=$4; N=$5; RF=${6:-}
R=${R:-"/work/gv/runsc --root=/work/rs --network=host --platform=systrap"}
B=$($R state $ID | jq -r .bundle)
mkdir -p /work/wake
# PRECREATE=1: the sandbox is created while asleep (a warm, empty sandbox waits), so waking runs only restore
if [ "${PRECREATE:-0}" = 1 ]; then PRE=""; else PRE="$R delete $ID; $R create -bundle $B $ID >/dev/null 2>&1 &&"; fi
# DELAY=<s>: add this many seconds before the restore, to see what the client sees when a restore is slow
cat > /work/restore.sh <<EOS
#!/bin/bash
sleep ${DELAY:-0}
{ $PRE $R restore -detach --image-path=\$(cat /work/wake/img) $RF -bundle $B $ID; } > /work/logs/wake-restore.out 2>&1
rc=\$?; rm -f /work/asleep; exit \$rc
EOS
chmod +x /work/restore.sh
pkill -f wake-proxy; pkill -f wake-nfq; nft delete table inet sbpg 2>/dev/null
DSN="postgres://postgres@$IP:5432/postgres?sslmode=disable&connect_timeout=30"
case $M in
proxy) /work/wake-proxy -listen 127.0.0.1:6432 -backend $IP:5432 > /work/logs/proxy.log 2>&1 & DSN="postgres://postgres@127.0.0.1:6432/postgres?sslmode=disable&connect_timeout=30";;
nfq) nft add table inet sbpg; nft add chain inet sbpg out '{ type filter hook output priority 0; }'
     nft add rule inet sbpg out ip daddr $IP tcp dport 5432 tcp flags syn meta skuid 999 queue num 0
     /work/wake-nfq -netns $NS > /work/logs/nfq.log 2>&1 & ;;
drop) : ;;  # per cycle below: drop SYNs while asleep, and start the restore when the client starts (what an eBPF hook that can only drop and signal would do)
esac
sleep 0.5
synr() { nstat -az TcpExtTCPSynRetrans 2>/dev/null | awk '/TcpExtTCPSynRetrans/{print $2}'; }
for k in $(seq $N); do
  if [ $M != running ]; then
    timeout 60 $R wait --restore $ID >/dev/null 2>&1
    img=/work/img/wake-$k; rm -rf $img; mkdir -p $img; echo $img > /work/wake/img
    t0=$EPOCHREALTIME; $R checkpoint --image-path=$img $ID; ck=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}')
    if [ "${PRECREATE:-0}" = 1 ]; then $R delete $ID; $R create -bundle $B $ID > /work/logs/wake-create.out 2>&1; fi
    touch /work/asleep; sz=$(du -sm $img | cut -f1); sleep 1
  fi
  s0=$(synr)
  if [ $M = drop ]; then
    nft add table inet sbpg; nft add chain inet sbpg out '{ type filter hook output priority 0; }'
    nft add rule inet sbpg out ip daddr $IP tcp dport 5432 tcp flags syn meta skuid 999 drop
    ( /work/restore.sh; until ip netns exec $NS ss -Hltn 'sport = :5432' | grep -q LISTEN; do sleep 0.005; done; nft delete table inet sbpg ) &
  fi
  out=$(setpriv --reuid=999 --regid=999 --clear-groups /work/wake-client -dsn "$DSN" 2>&1)
  echo "$M cycle=$k $out checkpoint_ms=${ck:-} image_mb=${sz:-} syn_retrans=$(( $(synr) - s0 ))"
  if [ $M = none ]; then /work/restore.sh; until psql -h $IP -U postgres -Atc 'select 1' >/dev/null 2>&1; do sleep 0.05; done; fi
done
timeout 60 $R wait --restore $ID >/dev/null 2>&1
pkill -f wake-proxy; pkill -f wake-nfq; nft delete table inet sbpg 2>/dev/null
tail -3 /work/logs/$M.log 2>/dev/null

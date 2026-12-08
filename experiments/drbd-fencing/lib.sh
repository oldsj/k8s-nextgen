# Shared helpers. Source from scripts in this folder. Nothing here names hosts or IPs.
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Machine-specific state (IPs) lives outside the repository.
STATE=${SPIKE_STATE:-$HOME/.cache/nextgen-drbd-spike}; mkdir -p "$STATE"
# vm N 'cmd' : run cmd as root on VM N
vm() { local n=$1; shift; limactl shell --workdir / nextgen-drbd-$n sudo bash -c "$*"; }
vmip() { vm "$1" "ip -4 -br addr show eth0 | awk '{print \$3}' | cut -d/ -f1"; }
ts() { python3 -c 'import time;print("%.3f"%time.time())'; }
log() { echo "$(ts) $*" | tee -a "${RUN_DIR:-$D/runs}/steps.log"; }
ctl() { python3 "$D/ctl.py" "$@"; }

# ---- scenario helpers ----
# run_begin NAME RES: new run folder runs/NAME-k, event logs on all VMs.
run_begin() {
  NAME=$1; RES=$2; local k=1; while [ -d "$D/runs/$NAME-$k" ]; do k=$((k+1)); done
  RUN_DIR=$D/runs/$NAME-$k; mkdir -p "$RUN_DIR"; RUN=$NAME-$k-$(date +%H%M%S); T0=$(date +%s)
  DEV=/dev/drbd0; [ "$RES" = rn ] && DEV=/dev/drbd1
  NODES="1 2 3"; [ "$RES" = rn ] && NODES="1 2"
  echo "RUN=$RUN RES=$RES" > "$RUN_DIR/run.env"
  for n in 1 2 3; do vm $n "pkill -f '^drbdsetup events2' ; : > /var/tmp/net.log; : > /var/tmp/handler.log; rm -f /var/tmp/stop-*; nohup setsid drbdsetup events2 --timestamps --statistics all > /var/tmp/events.log 2>&1 < /dev/null & true" & done; wait
  log "BEGIN $RUN"
}
snap() {  # snap LABEL: drbdadm status on every node
  for n in $NODES; do echo "== node $n $(date +%s.%N)"; vm $n "drbdadm status $RES 2>&1; drbdsetup show-gi $RES 2>/dev/null | head -0; drbdadm get-gi $RES 2>&1 | sed 's/^/gi: /'" ; done > "$RUN_DIR/status-$1.txt" 2>&1
  log "SNAP $1"
}
writer_start() {  # writer_start NODE START
  limactl shell --workdir / nextgen-drbd-$1 sudo /usr/local/sbin/writer.sh $DEV $RUN $1 $2 > "$RUN_DIR/ack-$1-$2.log" 2>&1 &
  log "WRITER node $1 start $2"
}
writers_stop() { ( for n in $NODES; do vm $n "touch /var/tmp/stop-$RUN" & done; wait ); log "WRITERS STOP"; }
wait_synced() {  # wait until every node reports UpToDate/Diskless, Connected, no sync
  local i=0; sleep 2
  while [ $i -lt ${1:-90} ]; do
    s=$(for n in $NODES; do vm $n "drbdadm status $RES"; done 2>&1)
    if ! echo "$s" | grep -qE 'Inconsistent|Outdated|Consistent|DUnknown|Sync|Connecting|StandAlone|Unconnected|out-of-sync|suspended|quorum:no|done:'; then log "SYNCED after ${i}s"; return 0; fi
    sleep 2; i=$((i+2))
  done
  log "NOT SYNCED after ${i}s"; echo "$s" > "$RUN_DIR/not-synced.txt"; return 1
}
sanitize() { source "$STATE/ips.env"; sed -i '' -e "s/$IP1/IP1/g" -e "s/$IP2/IP2/g" -e "s/$IP3/IP3/g" -E -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/IPx/g' "$@"; }
collect() {
  for n in 1 2 3; do
    vm $n "cat /var/tmp/events.log" > "$RUN_DIR/events-$n.log" 2>&1
    vm $n "journalctl -k --since @$T0 --no-pager -o short-unix | grep -iE 'drbd|quorum'" > "$RUN_DIR/kern-$n.log" 2>&1
    vm $n "cat /var/tmp/handler.log /var/tmp/net.log" > "$RUN_DIR/handler-net-$n.log" 2>&1
  done
  cp "$STATE/ctl-state.json" "$RUN_DIR/ctl-state.json" 2>/dev/null
  sanitize "$RUN_DIR"/*.log "$RUN_DIR"/*.txt
}

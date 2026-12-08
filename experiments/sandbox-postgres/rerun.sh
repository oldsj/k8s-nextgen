#!/bin/bash
# rerun.sh : reruns the spike's key results on the cluster node.
#   Q1 rows (a) runc and (b) runsc systrap netstack, and one checkpoint/restore cycle with checks.
# Needs experiments/local.env (SPIKE_KCTX, SPIKE_NODE, SPIKE_NS). Takes the shared bench lock.
set -e
cd "$(dirname "$0")"; source ../local.env
k() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
k get pod sbpg-node >/dev/null 2>&1 || { envsubst < node-pod.yaml | k apply -f -; k wait --for=condition=Ready pod/sbpg-node --timeout=180s; }
for f in bundle.sh mknet.sh initdb.sh bench.sh ckpt.sh; do k cp $f sbpg-node:/work/$f; done
cat > /tmp/sbpg-rerun-setup.sh <<'EOS'
set -e; cd /work; chmod +x *.sh; mkdir -p /work/logs /work/rs /work/rs-ns; chmod 777 /work/logs
command -v jq >/dev/null || { apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iproute2 nftables curl zstd procps jq >/dev/null; }
[ -x /work/gv/runsc ] || { mkdir -p /work/gv && cd /work/gv && URL=https://storage.googleapis.com/gvisor/releases/release/latest/$(uname -m) && curl -fsSLO $URL/gvisor.tar.zstd -O $URL/gvisor.tar.zstd.sha512 && sha512sum -c gvisor.tar.zstd.sha512 && tar --zstd -xf gvisor.tar.zstd; cd /work; }
/work/gv/runsc --version | head -1
ip netns list | grep -q '^sbr' || ./mknet.sh sbr 10
ip netns list | grep -q '^sb2' || ./mknet.sh sb2 2
ip netns list | grep -q '^sb1 ' || ip netns list | grep -q '^sb1$' || ./mknet.sh sb1 1
[ -d /work/pg/runc ] || ./initdb.sh /work/pg/runc
[ -d /work/pg/b ] || ./initdb.sh /work/pg/b
[ -d /work/pg/a ] || ./initdb.sh /work/pg/a
ip netns exec sbr su postgres -c "/usr/lib/postgresql/17/bin/pg_ctl -D /work/pg/runc -l /work/logs/runc.log -o '-c listen_addresses=* -c shared_buffers=512MB -c max_connections=50' -w start" >/dev/null 2>&1 || true
./bundle.sh /work/b/b /work/pg/b sb2; ./bundle.sh /work/b/a /work/pg/a sb1
/work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap list | grep -q '^b ' || /work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap run -detach -bundle /work/b/b b > /work/logs/b.out 2>&1
/work/gv/runsc --root=/work/rs --network=host --platform=systrap list | grep -q '^a ' || /work/gv/runsc --root=/work/rs --network=host --platform=systrap run -detach -bundle /work/b/a a > /work/logs/a.out 2>&1
for h in 10.77.10.2 10.77.2.2 10.77.1.2; do
  until psql -h $h -U postgres -Atc 'select 1' >/dev/null 2>&1; do sleep 0.2; done
  psql -h $h -U postgres -Atc "select 1 from pg_tables where tablename='pgbench_accounts'" | grep -q 1 || pgbench -h $h -U postgres -i -s 30 -q postgres >/dev/null 2>&1
  psql -h $h -U postgres -qc 'create extension if not exists amcheck' -c 'vacuum analyze'
done
EOS
k cp /tmp/sbpg-rerun-setup.sh sbpg-node:/work/rerun-setup.sh; k exec sbpg-node -- bash /work/rerun-setup.sh
cat > /tmp/sbpg-rerun-run.sh <<'EOS'
cd /work
./bench.sh 10.77.10.2 a-runc 3 60
./bench.sh 10.77.2.2 b-runsc-systrap-netstack 3 60
./ckpt.sh a 10.77.1.2 /work/img/rerun 1 2>&1 | grep -vE 'NOTICE|template1'
EOS
k cp /tmp/sbpg-rerun-run.sh sbpg-node:/work/rerun-run.sh
./lock.sh take; k exec sbpg-node -- bash /work/rerun-run.sh; ./lock.sh drop

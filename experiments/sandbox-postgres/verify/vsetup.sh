#!/bin/bash
# vsetup.sh : fresh node-pod setup for the verifier (after the pod was recreated): tools, runsc release-20261130.0
# (the author's build), runc Postgres in netns sbr, runsc netstack (b) in sb2, runsc host network (c) in sb1, scale 30.
set -e; cd /work; chmod +x /work/*.sh
DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iproute2 nftables curl zstd procps jq tcpdump >/dev/null
mkdir -p /work/gv && cd /work/gv && U=https://storage.googleapis.com/gvisor/releases/release/20261130.0/x86_64 && curl -fsSLO $U/gvisor.tar.zstd -O $U/gvisor.tar.zstd.sha512 && sha512sum -c gvisor.tar.zstd.sha512 && tar --zstd -xf gvisor.tar.zstd && rm gvisor.tar.zstd; cd /work
/work/gv/runsc --version | head -1
mkdir -p /work/logs /work/rs /work/rs-ns; chmod 777 /work/logs
./mknet.sh sbr 10; ./mknet.sh sb2 2; ./mknet.sh sb1 1
for d in runc b c; do ./initdb.sh /work/pg/$d; done
ip netns exec sbr su postgres -c "/usr/lib/postgresql/17/bin/pg_ctl -D /work/pg/runc -l /work/logs/runc.log -o '-c listen_addresses=* -c shared_buffers=512MB -c max_connections=50' -w start" >/dev/null
./bundle.sh /work/b/b /work/pg/b sb2; ./bundle.sh /work/b/c /work/pg/c sb1
/work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap run -detach -bundle /work/b/b b > /work/logs/b.out 2>&1
/work/gv/runsc --root=/work/rs --network=host --platform=systrap run -detach -bundle /work/b/c c > /work/logs/c.out 2>&1
for h in 10.77.10.2 10.77.2.2 10.77.1.2; do
  until psql -h $h -U postgres -Atc 'select 1' >/dev/null 2>&1; do sleep 0.2; done
  pgbench -h $h -U postgres -i -s 30 -q postgres >/dev/null 2>&1
  psql -h $h -U postgres -qc 'create extension amcheck' -c 'create extension pg_prewarm' -c 'vacuum analyze'; echo "$h ready"
done
df -h /work | tail -1; du -sh /work

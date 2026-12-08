#!/bin/bash
# bundle.sh <dir> <pgdata> <netns|none> : OCI bundle running postgres as uid 999 with PGDATA bind-mounted
set -euo pipefail
D=$1; PGD=$2; NS=$3
RUNSC=${RUNSC:-/work/gv/runsc}
mkdir -p "$D"
if [ ! -d /work/rootfs ]; then
  mkdir -p /work/rootfs
  tar -C / --one-file-system --exclude=./work --exclude=./proc --exclude=./sys -cf - . | tar -C /work/rootfs -xf -
fi
# share one rootfs read-only between bundles
ln -sfn /work/rootfs "$D/rootfs"
cd "$D"; rm -f config.json; $RUNSC spec
NSJ='[{"type":"pid"},{"type":"ipc"},{"type":"uts"},{"type":"mount"}]'
if [ "$NS" != none ]; then NSJ=$(jq -c --arg p /var/run/netns/$NS '. + [{"type":"network","path":$p}]' <<<"$NSJ"); else NSJ=$(jq -c '. + [{"type":"network"}]' <<<"$NSJ"); fi
jq --arg pgd "$PGD" --argjson ns "$NSJ" '
  .process.user={uid:999,gid:999} |
  .process.terminal=false |
  .process.args=["postgres","-D","/var/lib/postgresql/data","-c","listen_addresses=*","-c","shared_buffers=512MB","-c","max_connections=50"] |
  .process.env=["PATH=/usr/lib/postgresql/17/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin","PGDATA=/var/lib/postgresql/data","LANG=en_US.utf8"] |
  .process.cwd="/var/lib/postgresql" |
  .root={path:"rootfs",readonly:true} |
  .mounts += [{destination:"/var/lib/postgresql/data",type:"bind",source:$pgd,options:["rbind","rw"]},
              {destination:"/var/run/postgresql",type:"tmpfs",source:"tmpfs",options:["mode=1777"]},
              {destination:"/tmp",type:"tmpfs",source:"tmpfs",options:["mode=1777"]},
              {destination:"/dev/shm",type:"tmpfs",source:"shm",options:["mode=1777","size=1g"]}] |
  .linux.namespaces=$ns
' config.json > c && mv c config.json

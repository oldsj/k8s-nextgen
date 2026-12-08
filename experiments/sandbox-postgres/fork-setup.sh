#!/bin/bash
# fork-setup.sh : (Lima VM, root) thin pool on loop files, thin volume 0 with ext4, Postgres A under runsc in netns i1
set -eux
cd /work
modprobe dm-thin-pool
getent passwd 999 >/dev/null || useradd -r -u 999 -M -s /usr/sbin/nologin pg999
mkdir -p /work/thin /vols/v0 /work/logs /work/rs; chmod 777 /work/logs
truncate -s 4G /work/thin/data; truncate -s 64M /work/thin/meta
DATA=$(losetup -f --show /work/thin/data); META=$(losetup -f --show /work/thin/meta)
dd if=/dev/zero of=$META bs=4096 count=1 status=none
dmsetup create pool --table "0 $((4*1024*1024*2)) thin-pool $META $DATA 128 0"
dmsetup message /dev/mapper/pool 0 "create_thin 0"
dmsetup create v0 --table "0 $((3*1024*1024*2)) thin /dev/mapper/pool 0"
mkfs.ext4 -q /dev/mapper/v0; mount /dev/mapper/v0 /vols/v0
mkdir -p /vols/v0/pg; chown 999:999 /vols/v0/pg; chmod 700 /vols/v0/pg
setpriv --reuid=999 --regid=999 --clear-groups /usr/lib/postgresql/17/bin/initdb -D /vols/v0/pg --auth=trust -U postgres >/dev/null
echo "host all all 0.0.0.0/0 trust" >> /vols/v0/pg/pg_hba.conf
/work/sp/mknet.sh i1 1
/work/sp/bundle.sh /work/b/A /vols/v0/pg i1
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
$R run -detach -bundle /work/b/A A > /work/logs/A.out 2>&1
until psql -h 10.77.1.2 -U postgres -Atc 'select 1' >/dev/null 2>&1; do sleep 0.1; done
pgbench -h 10.77.1.2 -U postgres -i -s 10 -q postgres
psql -h 10.77.1.2 -U postgres -qc 'create table w(id bigint primary key, ts timestamptz default now())' -c 'create extension amcheck'

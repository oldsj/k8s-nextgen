#!/bin/bash
# Run inside mvm-node. Builds /work/img/rootfs.ext4 from the pod's own root (postgres:17-bookworm plus
# what was apt-installed), with /sbin/mvm-init as PID 1, and an empty ext4 data disk. Proven by the planner's probe
# (except the socat agent line, which is new).
set -e
cd /work/img
rm -rf root && mkdir root
tar -C / --one-file-system --exclude=./work --exclude=./proc --exclude=./sys --exclude=./dev -cf - . | tar -C root -xf -
mkdir -p root/proc root/sys root/dev root/run root/tmp root/pg
cat > root/sbin/mvm-init <<'INIT'
#!/bin/bash
mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm; mount -t devpts devpts /dev/pts; mount -t tmpfs tmpfs /dev/shm; mount -t tmpfs tmpfs /run; mount -t tmpfs tmpfs /tmp
echo "MVM-INIT $(cat /proc/uptime)"
ip link set lo up
IP=$(sed -n 's/.*mvm_ip=\([^ ]*\).*/\1/p' /proc/cmdline); ip addr add ${IP:-10.78.0.2}/24 dev eth0; ip link set eth0 up
socat TCP-LISTEN:7000,reuseaddr,fork EXEC:/bin/bash,stderr &   # root command agent on a private bridge
mount /dev/vdb /pg && mkdir -p /pg/data /run/postgresql && chown postgres:postgres /pg/data /run/postgresql
if [ ! -s /pg/data/PG_VERSION ]; then su postgres -c "/usr/lib/postgresql/17/bin/initdb -D /pg/data --auth=trust >/dev/null"; echo "host all all 0.0.0.0/0 trust" >> /pg/data/pg_hba.conf; fi
su postgres -c "/usr/lib/postgresql/17/bin/postgres -D /pg/data -c listen_addresses=* -c shared_buffers=512MB -c max_connections=50 >/tmp/pg.log 2>&1 &"
echo "MVM-PG-STARTED $(cat /proc/uptime)"
while true; do sleep 3600; done
INIT
chmod +x root/sbin/mvm-init
rm -f rootfs.ext4; truncate -s 2G rootfs.ext4; mkfs.ext4 -q -d root -F rootfs.ext4
rm -f data.ext4; truncate -s 4G data.ext4; mkfs.ext4 -q -F data.ext4
rm -rf root; ls -la

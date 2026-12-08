# Spike plan: Postgres in the Sandbox class (gVisor), with checkpoint, fork and wake

Read `experiments/OVERNIGHT.md` first (rules, budgets, privacy, 05:15 stop, 05:30 note done). This plan tests ADR 0013 (Sandbox class can snapshot, restore, clone, scale to zero, "resume in seconds"), ADR 0019 (a Sandbox instance gets its Portable volume as a host-mounted filesystem on dm-thin) and the design's follow-on demonstration "serverless Postgres with branches" (design.md, end of Build order; open questions on nested virtualization and wake triggers). Results note: `docs/research/spike-sandbox-postgres.md`. Write it as you go.

## Questions, in priority order

1. Does Postgres run under `runsc`, and what does it cost? pgbench read-write and read-only under runc, runsc systrap, runsc KVM, and inside a kata pod (a microVM under nested virtualization).
2. `runsc checkpoint` / `restore` of a running Postgres with a bind-mounted data volume: consistent? How long each step? How big is the image?
3. Fork: checkpoint plus a dm-thin snapshot, restored as a second instance at a new address, both taking divergent writes. Time to fork. Also the disk-only branch: snapshot a running instance's volume, cold-start Postgres on it, crash recovery succeeds.
4. Wake on first connection: instance checkpointed and stopped; a client connects; the host holds the connection while restore runs. Compare a userspace proxy with an nftables NFQUEUE hold of the SYN. Measure connect to first query answer.

## What the planner's probes proved (2026-12-07, runsc release-20261130.0)

| Where | Proved | Failed |
|---|---|---|
| Privileged runc pod on the cluster node (Talos, kernel 6.18, amd64) | `runsc do true` rootless and as root (`--network=none`); `--platform=kvm` works (/dev/kvm present, nested); `runsc run` + `checkpoint` + `create`/`restore` of a looping process with a bind mount: state and counter carried over; restore into a *different* bind-mount source works; two restores of one image run side by side with divergent writes; `nft ... queue num 0` rule accepted in the pod netns (nfnetlink_queue is loaded) | `dmsetup targets` has no `thin-pool` (only linear, snapshot, mirror, crypt...); loading `dm_thin_pool` would change the node: forbidden. `runsc do` with networking needs `iptables` in the image (irrelevant to the plan) |
| Privileged kata pod on the node | Root in guest kernel 6.18.35; `runsc --ignore-cgroups --network=none do true` works; loop devices work after `mknod /dev/loop-control c 10 237; mknod /dev/loop0 b 7 0`; ext4 on loop | No `thin-pool` target and no modules in the guest; no `/dev/kvm`; rootfs and emptyDir are virtiofs; runsc needs `--ignore-cgroups` |
| Lima VM `nextgen-sbpg` on the laptop (Ubuntu 24.04 arm64, 2 CPU, 3 GiB, 10 GiB) | `modprobe dm-thin-pool`, thin pool on loop files, thin volume, ext4, `create_snap`, mount the snapshot: all work; runsc arm64 `do true` works. Left **stopped** with runsc in `/work/gv` and `thin-provisioning-tools` installed | No /dev/kvm (systrap only) |

So: Q1, Q2 and Q4 run on the cluster node in a privileged runc pod (real amd64 numbers). Q1's kata row runs in a kata pod on the node. Q3 runs in the Lima VM (dm-thin works there; timings indicative, arm64). The kata path is not used for Q2 to Q4.

## Environment

gVisor: download as the docs now ship it (a tarball with `runsc` plus a `gvisor-bin/` sidecar dir; keep them together): `mkdir -p /work/gv && cd /work/gv && URL=https://storage.googleapis.com/gvisor/releases/release/latest/$(uname -m) && curl -fsSLO $URL/gvisor.tar.zstd -O $URL/gvisor.tar.zstd.sha512 && sha512sum -c gvisor.tar.zstd.sha512 && tar --zstd -xf gvisor.tar.zstd`. Record `runsc --version`.

**Node pod** `sbpg-node` (`experiments/sandbox-postgres/node-pod.yaml`, applied with `envsubst < node-pod.yaml | kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" apply -f -`):

```yaml
apiVersion: v1
kind: Pod
metadata: {name: sbpg-node, labels: {track: sandbox-postgres}}
spec:
  nodeSelector: {kubernetes.io/hostname: "${SPIKE_NODE}"}
  restartPolicy: Never
  containers:
  - name: main
    image: postgres:17-bookworm
    command: [sleep, infinity]
    securityContext: {privileged: true}
    resources: {requests: {cpu: "2", memory: 5Gi}, limits: {cpu: "2", memory: 5Gi}}
    volumeMounts: [{name: work, mountPath: /work}]
  volumes: [{name: work, emptyDir: {sizeLimit: 12Gi}}]
```

Then `apt-get update && apt-get install -y iproute2 nftables curl zstd procps` in the pod. `/work` is XFS on the node's NVMe-backed disk.

**Kata pod** `sbpg-kata`: same image, `runtimeClassName: kata`, normal entrypoint, env `POSTGRES_HOST_AUTH_METHOD=trust`, same 2 CPU / 4Gi limits, privileged (needed only for the loop variant), emptyDir at `/var/lib/postgresql/data`. The kata class adds 250m CPU and 2304Mi of pod overhead that counts against quota. Both pods together are 4.25 CPU and about 11.3 GiB: inside the 5 CPU / 12 GiB budget. Do not raise limits.

**Host resources the node pod may touch, and nothing else:** `/dev/kvm` (KVM platform row only), its own cgroup subtree, its own network namespace (veths, named netns, one nft table `sbpg`). Never in the node pod: `losetup`, `dmsetup create`, `modprobe`, `drop_caches`, non-namespaced `sysctl`, hostPath. To read a checkpoint image cold, use `runsc restore --direct-io=on`, not cache drops.

**OCI bundle** (script `bundle.sh <dir> <pgdata> <netns>`): rootfs by copying the pod's own root, `tar -C / --one-file-system --exclude=./work -cf - . | tar -C <dir>/rootfs -xf -` (in Lima use `crane export --platform linux/arm64 postgres:17-bookworm - | tar -x -C rootfs`; fetch `crane` from the go-containerregistry releases). `runsc spec` then edit `config.json` (use `jq`): process user 999:999; args `postgres -D /var/lib/postgresql/data -c listen_addresses=* -c shared_buffers=512MB -c max_connections=50`; PATH incl. `/usr/lib/postgresql/17/bin`; a bind mount `{destination:/var/lib/postgresql/data, type:bind, source:<pgdata>, options:[rbind,rw]}`; set the network namespace `path` to `/var/run/netns/<netns>`. `initdb -D <pgdata> --auth=trust` as uid 999 outside the sandbox, and append `host all all 0.0.0.0/0 trust` to `pg_hba.conf`.

**Network per instance** (script `mknet.sh <name> <n>`): `ip netns add <name>`, a veth pair, outer end `10.77.<n>.1/24` in the pod netns, inner end `10.77.<n>.2/24` in the netns, `lo` up. Clients connect to `10.77.<n>.2:5432`. Use `runsc --network=host` (gVisor's host network, scoped to that netns) as the default for Q2 to Q4: the docs say listeners are re-created on restore and connected sockets get ECONNRESET. `--network=sandbox` (netstack) is measured in Q1 and tried once in Q2; if a netstack restore into another netns fails, record the error and move on.

**Every runsc call uses the same top-level flags** (the docs require it for checkpoint and restore): `R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"`. Each checkpoint needs a fresh `--image-path`. Restore is `$R create -bundle B ID && $R restore -detach --image-path=IMG -bundle B ID`. Flags to know: `checkpoint --leave-running`, `--compression=none|flate-best-speed` (none is default and needed for background restore and direct I/O), `--direct`; `restore --background=true|false`, `--direct-io=auto|on|off`; `runsc wait --restore ID` waits for background page loading. Debug: `--debug --debug-log=/work/logs/`. Time with bash `$EPOCHREALTIME`.

## Steps (T = implementer start; about 270 minutes to 05:15)

**0. Gate, T+0 to T+20.** Apply `sbpg-node`, install tools, download runsc, build the bundle, `mknet.sh sb1 1`, initdb on `/work/pg/a`, start Postgres under runsc systrap with host network in `sb1`. **Done when** `psql -h 10.77.1.2 -U postgres -c 'select version()'` answers from the pod netns and a row written lands in `/work/pg/a` on the host. Write the setup section of the note now.
*Fallback:* if it fails, spend at most 15 more minutes with `--debug`, `--ignore-cgroups`, `--network=sandbox`, `--overlay2=none`, `--file-access-mounts=exclusive`. If still failing, move Q1, Q2 and Q4 to the Lima VM (`limactl start nextgen-sbpg`; arm64, numbers indicative only; kata row still on the node) and write the node error text into the note. If Lima also fails: Q1 kata and runc rows only, write the blocker, stop.

**1. Throughput, T+20 to T+80.** Same Postgres settings everywhere. `pgbench -i -s 30`; then 3 runs each of `pgbench -c 4 -j 2 -T 60` (read-write) and `pgbench -S -c 4 -j 2 -T 60` (read-only), all over TCP, client in the same pod. Rows, in order: (a) runc, Postgres directly in `sbpg-node` on `/work/pg/runc`; (b) runsc systrap, netstack; (c) runsc systrap, host network; (d) runsc KVM platform, netstack; (e) kata, PGDATA on the virtiofs emptyDir; (f) kata, PGDATA on ext4 on an in-guest loop device whose file is on the emptyDir. **Done when** the table has median TPS and mean latency for each row and the percent of runc. Box per row: 12 min. Cut (f), then (d), then (c). While runs go, start the Lima VM and build its bundle (step 3 prep).

**2. Checkpoint and restore, T+80 to T+125.** On the runsc host-network instance in `sb1`, scale 30, warm. A writer loop inserts `id` rows one commit at a time and logs the last acknowledged id; pgbench read-write runs alongside. Checkpoint (container stops). Record checkpoint seconds, `du` of the image and its files. Restore into the same netns; record `create`+`restore` seconds, seconds to first `select 1`, and seconds until `runsc wait --restore` returns. **Consistency checks:** `max(id) >= last acknowledged id`; pgbench invariant `sum(abalance) = sum(bbalance) = sum(tbalance) = sum(delta) from pgbench_history`; `pg_amcheck -a` clean; a clean `pg_ctl stop` and restart, checks again. Repeat 3 times; median. Variants (one run each): an idle fresh Postgres (small image); `--leave-running` (record the pause the writer sees); `--compression=flate-best-speed`; `restore --background=false`; `--direct-io=on` (cold image); netstack. **Done when** the table is filled for the warm and idle images. Cut variants from the end of that list.

**3. Fork on dm-thin, in Lima, T+125 to T+185.** `limactl start nextgen-sbpg`; run scripts with `limactl shell nextgen-sbpg sudo bash -s < script`. Thin pool on loop files in `/work` (data 4G, metadata 64M, block size 128 sectors), thin volume id 0 of 3G, ext4, mounted at `/vols/v0`, PGDATA there. Scale 10 (keep the laptop light). Instance A in netns `i1` (10.77.1.2).
*Full fork:* with A under pgbench load, T0; `runsc checkpoint` A; `dmsetup suspend` v0 (this freezes ext4), `dmsetup message pool 0 "create_snap 1 0"`, `dmsetup resume` v0; `dmsetup create v1` on thin id 1, mount at `/vols/v1`; restore A on v0 in `i1`; restore B from the same image with source `/vols/v1/...` in a new netns `i2` (10.77.2.2). T1 when both answer `select 1`. Write a distinct row into each; each sees only its own; invariants and `pg_amcheck` pass on both. Record `system_identifier` from `pg_control_system()` on both (expected equal: the fork keeps Postgres identity; only address and container change). The snapshot must come after the checkpoint stops A, so the image and the disk match; say so in the note.
*Disk-only branch:* with A running under load, snapshot v0 to id 2 (record how long A is suspended), mount v2, cold-start Postgres under runsc on it in netns `i3`. Done when the log shows crash recovery ("redo done") and invariants pass; record snapshot-to-first-answer seconds.
**Done when** both fork tables are filled, each step timed. Box 60 min. Cut the disk-only branch last; it is cheap. Stretch, only if ahead: `runsc pause` A, snapshot, `checkpoint --leave-running`, `resume` (a fork without stopping A).
*Fallback if dm-thin misbehaves:* on the node, fork onto `cp -a --reflink=always` of the data dir on XFS; label it file-level, not block-level.

**4. Wake on first connection, node pod, T+185 to T+235.** Write two small Go programs on the laptop, build with `GOOS=linux GOARCH=amd64 CGO_ENABLED=0`, `kubectl cp` them in. Look up `github.com/florianl/go-nfqueue/v2` and `github.com/jackc/pgx/v5` in Context7 first.
- `wake-proxy`: listens on `127.0.0.1:6432` in the pod netns, on first accept while asleep runs `restore.sh`, dials `10.77.1.2:5432` every 10 ms until it connects, then splices both ways. Connections arriving during the restore wait on the same restore.
- `wake-nfq`: nft table `sbpg`, output hook, `ip daddr 10.77.1.2 tcp dport 5432 tcp flags syn meta skuid 999 queue num 0`; on the first queued SYN it runs `restore.sh`, waits until `ip netns exec sb1 ss -ltn 'sport = :5432'` shows the listener, then accepts every queued packet. The client runs as uid 999, so the readiness check is not queued.
- `wake-client`: pgx connect plus `select 1`, prints milliseconds from dial to answer.
Measure 5 wakes each for: proxy and NFQUEUE; warm image in page cache and `--direct-io=on`; idle and warm (scale 30) images. Baselines: the same client against the running instance, and with no hold (expect connection refused). **Done when** the table has median and max per cell and the client error count. Cut NFQUEUE first, then `--direct-io=on`.

**5. Write-up, T+235 to 05:30.** At 05:15 stop new work. Finish the note, write `rerun.sh` (reruns Q1 rows (a) and (b), and one checkpoint/restore cycle with timings), list objects left in place.

## Cut order if late

Drop Q4 entirely before cutting Q3, and Q3 before cutting Q2. Q1 rows (a), (b), (e) are the minimum result. Within steps, cut in the order given above.

## Thresholds to judge against (state them in the note as this plan's, not the design's)

- Q1: runsc systrap at or above 50% of runc TPS on both modes means the Sandbox class is a viable home for the serverless Postgres demonstration; below 30% on read-write means it should wait for the MicroVM class (design.md says the spike decides this). If kata under nesting beats runsc, note it against the open question "MicroVM default on cloud VMs".
- Q2 and Q4: the design promises Sandbox resume "in seconds" (GKE Pod snapshots say "typically in a few seconds"). At or under 2 s from connect to first answer for the warm image meets it well; up to 5 s meets it; over 5 s fails. Checkpoint under 5 s. Any lost acknowledged commit or a failed invariant is a hard failure.
- Q3: dm-thin snapshot step under 100 ms; full fork (checkpoint start to both instances answering) under 5 s; zero cross-talk between branches.

## Results note structure (`docs/research/spike-sandbox-postgres.md`)

1. Title, date, one paragraph: what was tested and where.
2. **Answers**: one line per question: yes, no or partly, with the key number.
3. **Setup**: hardware described generically ("a 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe, itself nested under Hyper-V"; "an Apple M2 laptop running an arm64 Ubuntu 24.04 VM"); versions (runsc, kernels, Postgres, kata guest kernel); pod specs; runsc flags; Postgres settings.
4. **Results**, one subsection per question with a table:
   - Q1: row | runtime | platform | network | PGDATA on | RO TPS | RW TPS | RO % of runc | RW % of runc | RW latency ms.
   - Q2: image | checkpoint s | image MB (pages / kernel state) | create+restore s | first answer s | full restore s | consistency checks.
   - Q3: step | ms, for the full fork and for the disk-only branch; then the divergence and identity checks.
   - Q4: mechanism | image | cache | median ms | max ms | client errors; baselines below.
5. **What could not be verified** (for example: eBPF SYN hold not built; dm-thin only on arm64; KVM platform only nested; single machine).
6. **What this means for the ADRs**: name ADR 0013, ADR 0019, ADR 0023 (L4 wake path) and the design.md sentence to change, quoting it.
7. **Objects left in place**: pods, the Lima VM `nextgen-sbpg`, files.
8. **How to rerun**: the scripts and exact commands.

No node names, contexts, addresses outside 10.77.0.0/16, or usernames in any file. Scripts read `SPIKE_KCTX`, `SPIKE_NODE`, `SPIKE_NS` from `experiments/local.env`.

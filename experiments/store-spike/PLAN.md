# Store spike: plan

Tests [ADR 0009](../../docs/adr/0009-sqlite-under-raft-in-process.md) (SQLite behind `etcd-io/raft`, leader evaluates once, followers apply engine-neutral row results in batches), with 0002 (history kept in the shape it was written), 0003 (decisions: current table plus partitioned history), 0012 (logical schema) and 0027 (idempotent requests). Thresholds come from `docs/research/control-plane-store-ha.md`, "Go/no-go benchmarks". Rules, budgets and deadlines are in `experiments/OVERNIGHT.md`. Results go in `docs/research/spike-store.md`; write each number there as soon as you have it.

## Questions, in priority order

1. **B1.** Sustained replicated decision writes with batched apply on three members: highest sustained rate, and commit p99 at 2,000/s.
2. **B3.** A 150,000-object kind migration while decisions arrive at 500/s, three ways: results in one entry, results in 1,000-row chunks behind one switch entry, and a pinned command. Stall length, apply time on every replica, elections.
3. **Layout.** Typed tables per kind (A) against generic object tables with JSON fields and a generated view per kind (B): write cost, a point as-of query, an as-of join along references, the migration, and an as-of query across a migration with history kept in its old shape.
4. **B6.** Partitioned decision history dropped whole: does file size flatten, and write p99 during drops.
5. **B4.** Subscriptions, as-of queries, one long reader and an online backup against WAL growth.
6. If time allows: **B8** leader kill, then **B7** follower catch-up from a snapshot.
Also: `synchronous=NORMAL` against `FULL` (and a quick B2: one proposer in flight), and `modernc.org/sqlite` against a cgo build.

## Verified by the planner (2026-12-07), so you need not re-check

- A pod pinned to the node with a `local-path` PVC schedules and binds in about 30 s. The volume is XFS on a Hyper-V virtual disk (reported rotational) on NVMe. 4 KB `O_DSYNC` writes (`dd ... oflag=dsync`) take about 2.3 ms each, so roughly 430 unbatched fsyncs per second.
- Image `golang:1.26-bookworm` works (go1.26.11, gcc 12, tar, bash). Pods reach the Go module proxy. No NetworkPolicy exists in the namespace; Pod Security prints "restricted" warnings but enforces `privileged`. The LimitRange default is 1 CPU / 1 GiB, so always set resources.
- Build: `GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build` on the laptop gives a 15 MB binary; `kubectl cp` takes under a second. A cgo build with `github.com/mattn/go-sqlite3` v1.14.53 inside the pod takes 33 s at 2 CPUs. Both drivers embed SQLite 3.54.1 (`modernc.org/sqlite` v1.64.0), so a driver comparison is like for like.
- **`go.etcd.io/raft/v3` v3.7.0 is current and its `raftpb` is now generated with `google.golang.org/protobuf`.** Fields are pointers (`Index *uint64`): read with getters (`e.GetIndex()`, `m.GetTo()`), set with `new(v)`, encode with `proto.Marshal`. `Ready` embeds `*pb.HardState` and has `Entries, CommittedEntries []*pb.Entry`, `Snapshot *pb.Snapshot`; `MemoryStorage.Append([]*pb.Entry)`, `SetHardState(*pb.HardState)`, `CreateSnapshot(i, *pb.ConfState, data)`, `Compact(i)`; `Node.Step(ctx, *pb.Message)`. Examples written for v3.5/v3.6 (`raftpb.Message{Type: ...}`, `m.Marshal()`, etcd's `raftexample`) will not compile as written.
- `probe/` in this folder is the planner's compile-checked probe: a single-member `raft.Node` loop with an fsynced log file and batched SQLite apply. On the cluster node at 2 CPUs, 64 closed-loop proposers of 1 KB entries: **12,967/s, p50 3.6 ms, p99 17.9 ms**. Start from it.

## Deployment

- `k8s/store.yaml`: headless Service `store` and a StatefulSet `store` of 3 pods, labels `track=store`, `nodeSelector` from `$SPIKE_NODE` (substitute with `sed` in `scripts/deploy.sh`; never write the node name in a file), image `golang:1.26-bookworm`, command `sleep infinity`, requests = limits = 3 CPU and 6 GiB, `volumeClaimTemplates` of 12 GiB `local-path` at `/data`. Total 9 CPU, 18 GiB, 36 GiB disk. Stay at or under 10 CPU and 20 GiB: the quota is shared with the other tracks (18 CPU and 40 GiB in all).
- Peers are `store-0.store:7000` and so on (short DNS name, no namespace). Raft ID = ordinal + 1. Each member also serves HTTP `:8080` (`/status` as JSON: id, leader, term, applied index, file sizes).
- Run the harness with `kubectl exec store-N -- setsid nohup /data/bin/storespike member ... >/data/log/run.log 2>&1 &`. One process per run: each run starts from a copy of a seeded file, a fresh raft directory, and exits by itself when the scenario ends. Killing a process (`pkill -9`) is a crash.
- All three members share one node and one disk. Say so in the note: fsync contention is worse than three machines, network round trips are better.

## Harness design (one Go binary, `storespike`, in this folder)

**Subcommands.** `seed --size homelab|5k --layout A|B --out F` writes a deterministic database (fixed random seed, so every member gets the same file). `member --id --peers --db --layout --sync normal|full --scenario S --rate R --dur D ...` runs a member and, when leader, the scenario. `load` (B8 only) is an external HTTP client. Driver chosen by build tag: default modernc (`sqlite`), `-tags cgo` mattn (`sqlite3`); their DSN pragma syntax differs, so open plainly and run `PRAGMA journal_mode=WAL; synchronous=...; journal_size_limit=67108864` on the writer connection (`SetMaxOpenConns(1)`). Readers use a separate pool with `query_only`. Log `runtime.GOMAXPROCS(0)` at start.

**Raft loop** (follow the README ordering; keep apply out of it). Ticks every 100 ms, `ElectionTick 10`, `HeartbeatTick 1`, `PreVote` and `CheckQuorum` on, `MaxSizePerMsg 1 MiB`, `MaxInflightMsgs 256`, `MaxUncommittedEntriesSize 2 GiB`. For each `Ready`: append `Entries` and the `HardState` to the current log segment (`[len][crc32][proto bytes]`), `fsync` once, `MemoryStorage.Append`, send `Messages`, handle `EntryConfChange` with `proto.Unmarshal` and `ApplyConfChange`, hand `CommittedEntries` to the apply goroutine over a buffered channel, `Advance`. Track the leader from `rd.SoftState`. Every 100,000 applied entries: `CreateSnapshot(applied, confState, nil)`, `Compact(applied-50,000)`, delete segments wholly below that (segments rotate at 64 MiB). Replay on restart is not needed until B7.

**Transport.** One TCP connection per peer pair direction: frames of `[uint32 length][proto.Marshal(msg)]`. One writer goroutine per peer with a 4,096-message channel; when full, drop and `ReportUnreachable`; reconnect on error. One reader goroutine per inbound connection calling `n.Step`. Large migration entries share this connection with heartbeats, so watch for head-of-line blocking in B3 and record it rather than fixing it, unless elections make B3 unreadable; then add a second connection for `MsgApp` over 1 MiB.

**Log entry** (engine-neutral, ADR 0009; `encoding/json` first, a binary encoding only if apply CPU is the limit):
`Entry{V uint16 /*logical schema version*/, Op string, ReqID, Tenant, Actor, Cause string, SimTime int64, T0 int64 /*intended send time, bench only*/, Rows []Row, Arg map[string]any}` and `Row{Kind string, KindRev uint32, ID string, Op string /*put|del*/, SrcRev uint64, Fields map[string]any}`. Ops: `decide`, `changeset`, `mig_one` (all rows), `mig_chunk` (rows into staging), `mig_switch`, `mig_cmd` (kind, from, to, transform name, binary version pin; no rows), `part_drop`. The store revision is the raft index. Apply writes every row to the current table and a history row in the partition for `SimTime`; records `ReqID` in `requests(req_id PRIMARY KEY, rev)` and skips an entry whose ID is already there (ADR 0027); writes `applied_index` in the same transaction. A failed apply stops the member; never skip.

**Apply goroutine.** Drain the channel up to 2,000 entries, apply in one transaction, commit, then for each entry record `now - T0` into a histogram (all pods share one clock, so follower apply lag is measured the same way), publish rows to the subscription hub, wake waiters. A long migration stalls this goroutine but not ticks or heartbeats; that is the shape B3 measures.

**Load and latency.** Open-loop only, to avoid coordinated omission: a 1 ms ticker computes how many proposals are due at rate R and hands them to 8 sender goroutines calling `n.Propose`; each entry carries its intended send time `T0`. A decision is an `instance` placement: new `node`, plus copied facts (about 700 bytes of JSON) so the row is about 1 KB, with indexes on tenant, node and workload. The ramp is 2,000, 5,000, 10,000, 20,000/s for 60 s each; "highest sustained" is the highest step where applied rate is at least 99% of offered and p99 stays under 200 ms. Histograms: hand-written log buckets (2% wide), one per second. Each member writes `/data/results/<run>-m<id>.csv` every second: `ts, role, term, offered, applied, p50_ms, p99_ms, max_ms, batch_avg, apply_tx_ms_max, fsync_ms_p99, db_bytes, wal_bytes, raftlog_bytes, rss_bytes, cpu_s`. Copy CSVs into `results/` here.

**Envelopes.** Homelab (100 nodes): 100 nodes, 300 workloads, 3,000 instances, filler to 20,000 objects; decisions 10/s sustained, 300/s burst; migration of 3,000 instances; 150 subscribers; 5 as-of queries/s. 5,000 nodes: 5,000 nodes (3 zones), 10,000 workloads, 150,000 instances, filler (300-byte rows) to 1,000,000 objects; decisions 500/s sustained, 2,000 to 5,000 burst; migration of 150,000 instances; 5,000 subscribers; 20 as-of queries/s. Seed also writes one history row per object, so as-of works for objects never changed.

**Layout A, typed.** `kind_revs(kind, kind_rev, from_rev, to_rev, columns)` maps a logical kind and revision to physical tables (the ADR 0012 translation layer). `k_instance_r1(id TEXT PRIMARY KEY, rev, tenant, workload, node, cpu_milli INT, mem_mib INT, reason TEXT, facts TEXT, actor, req_id)` with indexes on tenant, node, workload; `k_node_r1(id, rev, zone, cpu, mem)`, `k_workload_r1(id, rev, tenant, name)`, `k_scale_r1(id, rev, count, reason, facts)`, `k_filler_r1(id, rev, tenant, body)`. History: `h_<kind>_r<k>_p<NNNN>` with the same columns, `PRIMARY KEY(id, rev)` and an index on `(tenant, rev)`, plus `partitions(kind, kind_rev, p, from_rev, to_rev)`.
**Layout B, generic.** `obj(kind, kind_rev, id, rev, tenant, f TEXT /*JSON fields*/, PRIMARY KEY(kind, kind_rev, id))`, index `(kind, tenant)`, partial expression indexes per indexed field such as `ON obj(kind, json_extract(f,'$.node')) WHERE kind='instance'`; history `hist_p<NNNN>(kind, kind_rev, id, rev, tenant, f, PRIMARY KEY(kind, id, rev))`; generated views `CREATE VIEW instance AS SELECT id, rev, tenant, json_extract(f,'$.node') AS node, ... FROM obj WHERE kind='instance' AND kind_rev=<current>`, and one history view per kind revision. Queries must use the same expression so the index applies. JSONB (`jsonb(?)`) is an optional third variant if cheap.
**Queries.** Point as-of: newest history row of instance X with `rev <= R`. As-of join: for tenant T at R, instances joined to their node (zone) and workload (name), each side resolved as of R. Run 200 of each, report p50/p99.

**Migration `instance` r1 → r2.** Adds `zone` (from the instance's node: a derivation the leader evaluates), renames `reason` to `explanation`, changes `cpu_milli` int to `cpu` text (`"250m"`). Each migrated object gets a new revision and its own history row under r2; r1 history is never rewritten (ADR 0002). Variants: `mig_one` (150,000 rows in one entry, about 200 to 300 MB); `mig_chunk` (150 entries of 1,000 rows into `k_instance_r2` staging, invisible until `mig_switch` flips `kind_revs`; in layout B the switch redefines the view and old-revision rows are deleted afterwards in chunks); `mig_cmd` (each member converts its own rows in one transaction, by SQL or Go). Decisions during B3 write the `scale` kind, not `instance`: admission is assumed to hold writes to a migrating kind (ADR 0027), and the note says so. After each variant compare a digest (hash of sorted `k_instance_r2` rows) across the three members.
**As-of across the migration.** Query instance X as of a revision before and after the switch: the first must return r1 columns (`reason`, `cpu_milli`), the second r2. A spanning query (count instances by zone at both revisions) must report `zone` as absent for the r1 side. Check this in both layouts.

## Steps (T = when you start; each step ends by writing its numbers into the note)

| # | Step | Done when | Box |
|---|---|---|---|
| 0 | **Feasibility gate.** Deploy `k8s/store.yaml`; copy and run `probe/` in `store-0`; from `store-0`, `getent hosts store-1.store` and `bash -c '</dev/tcp/store-1.store/8080'` once something listens | 3 pods Running on the node; probe number in the note | T+0:20 |
| 1 | Single member: entry format, log, apply goroutine, layout A, `seed`, open-loop generator, CSV. B1 ramp and 5 min at 2,000/s at 5k size; homelab 10/s and 300/s | **Single-member B1 numbers in the note** | T+1:00 |
| 2 | Three members: transport, conf change, leader-only generator. B1 ramp; 10 min at the highest sustained step (cap 5,000/s); 5 min at 2,000/s; both again with `synchronous=FULL`; B2 with 1 proposer in flight, NORMAL and FULL; homelab 300/s | B1 table with verdict | T+1:40 |
| 3 | B3, three members, layout A, 5k size, decisions at 500/s: `mig_one`, `mig_cmd`, then `mig_chunk`; `mig_one` at homelab size | B3 table: entry bytes, time to applied on each member, decision p99 and max during, term changes, digests equal | T+2:30 |
| 4 | Layout B, single member, 5k size: B1 ramp and 2,000/s, both layouts' as-of point and join p99, `mig_cmd` in both, as-of across the migration in both | Layout table and the as-of-across-migration result | T+3:15 |
| 5 | B6: three members, 2,000/s for 20 min, partitions of 50,000 decisions, keep 12, leader proposes `part_drop`. Then single member: time one `DROP TABLE` of 50k, 500k and 2M-row partitions | File-size series flat after the window (under 5% growth over the last 20 partitions); p99 in drop seconds against baseline; drop time against size | T+3:50 |
| 6 | B4, three members at 2,000/s, readers on the leader: 5,000 subscriptions (hub indexed by node, delivery lag from `T0`), 20 as-of/s, one 5-min read transaction, `VACUUM INTO` backup; first with no reader-age policy, then with a 30 s cap (`context` cancel; the long reader re-opens) | WAL peak, longest gap between full checkpoints (`PRAGMA wal_checkpoint(PASSIVE)` every 10 s), write p99 against step 2, subscription lag p99 | T+4:20 |
| 7 | cgo build in a pod (`-tags cgo`), B1 ramp and 2,000/s on one and three members. Then B8 if 20 min remain: `load` in `store-2` posts batches with request IDs to any member at 2,000/s, retries on another member with the same IDs; `pkill -9` the leader (not `store-2`); check every acknowledged ID appears once on both survivors and measure the write gap | Driver rows; B8 row | T+4:40 |

Stop new work at 05:15 whatever the step. Before each run delete the previous run's database and raft files (keep seed files and CSVs); check `df /data` in each pod, and stop if any volume passes 10 GiB.

**Gate fallbacks.** If the StatefulSet, PVCs or pod DNS fail at T+0:20: three processes in one pod (`store-0`, ports 7001 to 7003 on `127.0.0.1`, one directory each), same code. If no pod can run at all: the laptop, runs of 60 s or less, labeled laptop numbers. If three members do not elect and replicate by T+1:40, stop on it, run steps 3 to 6 single-member (B3 reports encode size and apply stall only), and record the failure as a finding.

**Cut first, in this order:** B7; B8; cgo driver; B4 subscriptions (keep the long reader and backup); homelab reruns beyond B1; three-member B6 (keep the single-member drop timings); layout B migration (keep its write cost and as-of). Never cut steps 1 and 2, or `mig_one` and `mig_cmd`.

## Pass and fail (from the research note; scaled runs say so)

| | Go | No-go | Scaled here |
|---|---|---|---|
| B1 | ≥5,000/s for 30 min; p99 ≤50 ms at 2,000/s | <2,000/s, or p99 >200 ms at 2,000/s | 10 min, not 30: 30 min at 5,000/s needs about 13 GB per member |
| B2 | ≥300 unbatched durable commits/s; ≥5,000/s grouped | <100 unbatched | through raft, one proposer |
| B3 | applied on every replica in ≤10 s; no election; decision p99 ≤2 s during | elections or follower timeouts, or a stall >10 s | as stated |
| B4 | WAL <1 GB; a full checkpoint at least every 60 s under the reader-age policy | WAL cannot be bounded without breaking a requirement | 5-min reader, not 10 |
| B6 | file size flat after the retention window; write p99 ≤1.5× baseline during drops; no `VACUUM` | compaction falls behind, or `VACUUM` needed | 50,000-row partitions, 20 min, not 7 days at 300/s; tests the mechanism and gives drop time against size |
| B7 | new follower current in ≤5 min; no write blocked >100 ms; no election | writes blocked for seconds, or no convergence | small file |
| B8 | writes resume in ≤5 s; nothing lost or duplicated | any lost committed decision, or resumption >60 s | no subscriptions |

## Results note: `docs/research/spike-store.md`

1. Title, date, a three-sentence verdict, and a table: benchmark, threshold, measured, verdict (go, no-go, not run).
2. **The questions.**
3. **The setup.** "A 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe through a Hyper-V virtual disk, XFS; three members as pods on one node, 3 CPU and 6 GiB each." Go, raft, driver and SQLite versions; pragmas; entry encoding; exact commands.
4. **Results**, one subsection per question, each a table: B1 (members, size, sync, driver, offered, applied, p50, p99, max, CPU); B2; B3 (variant, layout, entry bytes, time to applied per member, decision p99 and max during, elections, digests); layouts (metric, typed, generic); as-of across a migration (what each query returned); B6 (with the file-size series summarized); B4; B8; drivers.
5. **What could not be verified**, including one node, one shared disk, scaled durations, B3 decisions on another kind.
6. **What this means for the ADRs:** each ADR and the sentence to change (0009 on probation and the B3 choice; 0002 on chunked migrations; 0003 on partition size; 0012 on the layout).
7. **How to rerun:** `scripts/rerun.sh` reruns step 2's three-member B1 at 2,000/s and prints p99.
8. **Objects left in the namespace** (StatefulSet, Service, PVCs), all labeled `track=store`.

# Stage 1a: the log and the apply loop

> **Where the code is.** Stage 1a's code lives under `experiments/first-build/`, because the repository keeps all code under `experiments/` until the owner accepts the first build. Paths in this plan (`cmd/`, `internal/`, `go.mod`, `scripts/stage1a.sh`) are relative to that folder. Moving it to the repository root is `git mv experiments/first-build/* .` plus the `.gitignore` lines.

- **Status:** Plan for an implementer. The owner confirms the list at the end, where each decision is the smallest reversible thing.
- **Scope:** The part of [build-plan.md](../../../docs/build-plan.md) stage 1 that none of the owner's open choices touches: a one-member `etcd-io/raft` log on disk, and an apply loop that is the only writer to SQLite.
- **Verified against:** `go.etcd.io/raft/v3` v3.7.0 and `modernc.org/sqlite` v1.64.0 (SQLite 3.54.1), the latest releases, read from source and probed on macOS. Go 1.26.

## What it is and is not

Proposals go through a durable Raft log. Committed entries are applied in order, in batches, to SQLite, and the proposer hears back only after its entry is applied. Nothing here knows about kinds, objects, tenants, revisions, changesets or request IDs.

It stays clear of the six choices that fix the entry's content and the tables (build-plan.md, stage 1, Blocked by). These are the bootstrap (ADR 0001), a recovery generation in revisions (ADR 0009), field identity (ADR 0002), element changes for lists and maps (ADR 0009), tenant-leading keys (ADR 0012), and what a writer is (ADR 0004). The opaque payload is how:

- The store wraps each payload in an envelope it owns (a format version and a proposal ID) and never reads inside it. The six answers will go inside the payload.
- The store creates two tables of its own: one for the applied index and one for failed entries. Every other table is created by entries through the applier.
- An index is a log position, not a revision. "Bootstrap" here means Raft's voter entry at index 1, not ADR 0001's seed, which will be the first payloads after it.
- Rebuilding the database from this member's own snapshot and log brings back no older state, so it is not the restore that raises the recovery-generation question.

The SQLite driver, also open, sits behind a package with two functions. The only applier is test scaffolding: a key-value table in `cmd/kvmember`.

**ADR sentences this code tests.**
- ADR 0009: "a single-member Raft cluster from the first build, so every write goes through the log"; "the Raft log fsyncs groups of entries, and members apply entries in batches".
- ADR 0009: "The apply loop is the only writer of the state database, and it never stops on a data error". Its "no run reached it" becomes false once demonstration step 4 passes, so rewrite that sentence then.
- ADR 0009: "Checkpoint work stays off the apply loop's commit"; "`synchronous=NORMAL`, never `OFF`"; "The applied index is written in the same transaction as each batch".
- ADR 0009: "sends entries to followers before it syncs its own log, and applies committed entries before the next save". On one member, only the order of the calls is tested.
- ADR 0009: "A snapshot carries the cluster's membership, so ... a member can restart without the log's first entries"; "a verified snapshot plus the log suffix can always rebuild the database", tested with process kills only, not power cuts.
- ADR 0027: "It replies only after commit". ADR 0020: a member "halts at any log entry it cannot decode", applied to the envelope's version.

## Package layout

```text
go.mod                          module github.com/oldsj/k8s-nextgen, go 1.26
cmd/kvmember/                   TEST SCAFFOLDING: one member with a key-value applier, over HTTP on 127.0.0.1; deleted when stage 1's applier exists
internal/crashpoint/            crash points armed by the NEXTGEN_CRASH environment variable
internal/store/raftlog/         the durable Raft log: segments, hard state, log snapshots; serves raft.Storage; knows nothing of SQLite
internal/store/member/          one store member: the Raft loop, the apply loop, checkpoints, log snapshots
internal/store/internal/sqlite/ the only package that imports a SQLite driver; Go refuses imports of it from outside internal/store
scripts/stage1a.sh              the demonstration, the stage's only test
```

The rest of stage 1 adds `internal/store` (the narrow store interface) and its applier beside these, and the one binary beside `cmd/kvmember`. Nothing moves.

## Exported interfaces

```go
package crashpoint
func Hit(name string)                 // if NEXTGEN_CRASH=name[@n] and this is hit n (default 1): print "crash point <name>" to stderr, SIGKILL self
func During(name string) (end func()) // kills the process 200 µs into a call that is still running; otherwise stays armed for the next call
func Check(known []string) error      // refuses an armed name no package declares, listing the known ones

package sqlite // internal/store/internal/sqlite
func Open(path string, background bool) (*sql.DB, error) // one connection with the store's pragmas, each read back and checked
func IsFault(err error) bool                              // the storage's fault (IOERR, FULL, CORRUPT, NOTADB, NOMEM, BUSY, LOCKED, READONLY, CANTOPEN), not the statement's

package raftlog
func Open(dir string) (*Log, error)                                       // loads the newest snapshot and every segment; drops a torn tail; refuses other damage
func (l *Log) Storage() *raft.MemoryStorage                               // raft.Config.Storage, filled on Open and kept current by Save and Compact
func (l *Log) Fresh() bool                                                // no segment and no snapshot: the caller bootstraps
func (l *Log) Save(hs *raftpb.HardState, ents []*raftpb.Entry, sync bool) error // one write, one sync if sync, then the same into Storage
func (l *Log) Durable() (commit, last uint64)                              // the hard state's commit and the last entry index known synced
func (l *Log) LastSnapshot() (*raftpb.SnapshotMetadata, bool)              // the newest published snapshot's index, term and voters
func (l *Log) SnapshotData() (path string, err error)                     // its data file, after checking size and SHA-256
func (l *Log) PublishSnapshot(m *raftpb.SnapshotMetadata, data string) error // moves data into place, then writes the metadata: sync, rename, sync dir
func (l *Log) Compact(index uint64) error                                 // Storage.CreateSnapshot and Compact, rolls to a new segment, deletes segments wholly at or below index
func (l *Log) Close() error

package member
func Open(dir string, a Applier, o Options) (*Member, error)  // opens or bootstraps the member in dir, rebuilds the database if needed, returns once it leads
func (m *Member) Propose(ctx context.Context, payload []byte) (Outcome, error) // returns once the entry is applied or rejected; an error leaves it unknown whether it will apply
func (m *Member) Applied() uint64                                // the last index the apply loop committed
func (m *Member) Subscribe(ctx context.Context, from uint64) (<-chan Entry, error) // every index from `from`, in order, no gap; ErrCompacted below the log; closed if 1,024 behind
func (m *Member) Snapshot() (uint64, error)                     // takes a log snapshot now (the script, and every SnapshotEvery entries)
func (m *Member) Status() Status                                // applied, commit, first and last log index, term, leader, voters, WAL frames, checkpoint counts, pragmas
func (m *Member) Close() error                                  // stops proposals, finishes the current batch, releases waiters with ErrClosed

type Outcome struct { Index uint64; Result []byte; Rejected string }               // Rejected: the applier's reason, "" when applied
type Entry struct { Index uint64; Payload []byte; Internal bool; Rejected string } // Internal: Raft's own entry (empty or voter change), no payload
type Applier interface {                                        // must be deterministic; an error rejects the entry: its writes roll back, it is recorded as failed
	Apply(tx Tx, index uint64, payload []byte) (result []byte, err error)
}
type Tx interface { Exec(query string, args ...any) error; QueryRow(query string, args ...any) Row } // the applier's only handle on the database, valid during one Apply
type Row interface{ Scan(dest ...any) error }                  // *sql.Row satisfies it
type CheckpointPolicy interface {                               // where checkpoints run; ADR 0009 leaves it open
	Background() time.Duration           // period of the checkpointer goroutine's PASSIVE checkpoint; 0 turns it off
	AfterCommit(walFrames int64) bool    // run a PASSIVE checkpoint on the apply loop now, between transactions
}
type Options struct { Checkpoints CheckpointPolicy; SnapshotEvery uint64 } // defaults: DefaultCheckpoints(), 10,000
var ErrCompacted, ErrClosed, ErrDropped, ErrLeaderChanged error
var CrashPoints []string                                        // the names below, for crashpoint.Check
```

**How SQLite stays inside.** `Tx` and `Row` are this package's types; `Tx` wraps a `*sql.Tx` that never escapes. The wrapper refuses a statement whose first keyword is BEGIN, COMMIT, END, ROLLBACK, SAVEPOINT, RELEASE, ATTACH, DETACH, PRAGMA or VACUUM, and any statement with a `;` before its end. The probe showed modernc runs every statement in one `Exec` string, so `INSERT ...; COMMIT` would otherwise commit the batch. The wrapper is dead after `Apply` returns, and it records the first error that `sqlite.IsFault` calls the storage's. `database/sql` appears only inside `member`. The driver package sits under `internal/store/internal/`.

## On-disk formats

All integers are little-endian. All checksums are CRC-32C. Every format carries a version, and a reader refuses a version above its own, naming the file.

- **`raft/<seq:016x>.seg`.** A 24-byte header (magic `NGRAFTLG`, version u32 = 1, first index u64, a CRC of those 20 bytes), then records: length u32, CRC u32 over type and body, type u8, body. Type 1 is a `raftpb.Entry`, type 2 a `raftpb.HardState`, each `proto.Marshal`led. An entry record at index i replaces every earlier one at i or above, and the last hard state wins. A new segment starts at 64 MiB and at each compaction, and begins with the current hard state. Only the last segment may end in a torn record (short, over 64 MiB long, or a bad CRC); it is cut off and the file synced. Damage anywhere else refuses the start.
- **`snap/<index:016x>.snap`.** Magic `NGSNAPMT`, version u32 = 1, length u32, CRC u32, then `raftpb.Snapshot{Metadata{Index, Term, ConfState}, Data}`. Data is a JSON descriptor: `{"v":1,"engine":"sqlite","file":"<index>.data","size":N,"sha256":"…"}`. The `.data` file beside it is the verified database copy. Two snapshots are kept.
- **`state.db`.** WAL mode. `store_meta(id=1, format=1, applied_index, applied_term, conf_state BLOB)` and `store_failed_entries(idx PRIMARY KEY, reason)`. The applier's tables sit beside them.
- **Entry envelope.** Raft `EntryNormal` data is version u8 = 1, a 16-byte proposal ID (8 random bytes per process start, then a u64 counter), and the payload. A proposal ID only matches a reply to its proposer. It is not ADR 0027's request ID.
- **Pragmas.** Writer: `journal_mode=WAL`, `synchronous=NORMAL`, `wal_autocheckpoint=0`, `journal_size_limit=64 MiB`, `cache_size=-65536`, `busy_timeout=5000`, `_txlock=immediate`. The background connection has the same, without the cache. On macOS both also set `fullfsync=1` and `checkpoint_fullfsync=1`. Each is set through modernc's `_pragma=` DSN parameter, which applies it to every connection.

## Start and restart

1. Remove leftover temporary files in `snap/`. Run `raftlog.Open`.
2. Refuse to start if the hard state's commit is past the last entry or below the snapshot's index; if the log is fresh but `state.db` has an applied index; if the database's applied index is past the log's last index; or if the entry at that index carries a different term than `applied_term`.
3. Rebuild the database from the newest snapshot, after `SnapshotData` checks it, when `state.db` is missing, is not a database, or is behind the snapshot. Write the copy to a temporary file, sync it, remove the old `-wal` and `-shm`, rename, and sync the directory. With no snapshot, start from an empty database: the log is never compacted without one, so it still begins at index 1.
4. Start Raft: ID 1, a 100 ms tick, `ElectionTick` 10, `HeartbeatTick` 1, `PreVote`, `CheckQuorum`, `MaxSizePerMsg` 1 MiB, `MaxInflightMsgs` 256, `MaxCommittedSizePerReady` 8 MiB, `MaxUncommittedEntriesSize` 64 MiB. Use `StartNode(cfg, []raft.Peer{{ID: 1}})` if the log is fresh, `RestartNode(cfg)` otherwise. Leave `Config.Applied` unset: raft then hands back every committed entry after the snapshot, voter changes included. Setting it lost the prototype its voter, and raft panics if it is above the commit.
5. While the voters are this member alone and it is not leader, call `Campaign` every 100 ms for up to 10 s, as etcd shortens a one-member election. Open returns when it leads.

## The Raft loop, for each `Ready`

1. Record the leader and term from `SoftState`. On losing leadership, release waiters with `ErrLeaderChanged`.
2. If `Snapshot` is not empty, stop with "installing a leader's snapshot needs a second member". Only a leader sends one.
3. Hand `CommittedEntries` at or below `Durable().last` to the apply queue, so they apply while this save runs. The queue holds 64 groups and blocks when full.
4. If leader, `Send(Messages)` before the save (Raft thesis 10.2.1). On one member there are none, and the transport refuses a message to any other ID.
5. `Save(HardState, Entries, MustSync)`: one write and one sync. On macOS the sync is Go's `File.Sync`, which is `F_FULLFSYNC`.
6. Crash point `log-synced` if entries were saved.
7. Hand the rest of `CommittedEntries` to the apply queue. In sync mode raft v3.7 returns committed entries that are not yet stable; the bootstrap entry is one. So the database never runs ahead of the member's own log.
8. If not leader, `Send(Messages)` now. With a voter change among `CommittedEntries`, first wait for the apply loop to apply it, as etcd does.
9. `Advance()`, then publish `Durable()` to the snapshotter.

## The apply loop's transaction

1. Take the first waiting group, plus any already queued, up to 1,000 entries or 8 MiB. Crash point `apply-before`.
2. `BEGIN IMMEDIATE` on the writer connection.
3. For each entry, in index order:
   1. At or below `applied_index`: write nothing, but pass a voter change to `ApplyConfChange` all the same.
   2. Empty entry: nothing. Voter change: `ApplyConfChange`, and write the returned `ConfState` to `store_meta`.
   3. Envelope version unknown: halt (exit naming index and version; ADR 0020). Shorter than its header: record it as failed.
   4. `SAVEPOINT e`, then `Apply` with `recover`. On success, `RELEASE e`. On an error or a panic, `ROLLBACK TO e; RELEASE e` and insert the index and reason into `store_failed_entries`.
   5. A fault the `Tx` saw, or a failed savepoint statement, rolls back the batch and exits the process. It is this member's fault, not the entry's, and the restart replays the batch. At the batch's middle entry: crash point `apply-mid`.
4. `UPDATE store_meta` with the batch's last index and its term.
5. `COMMIT`. No checkpoint can run inside it, because autocheckpoint is off. A failed commit exits the process.
6. Publish the applied index and send `Entry` values to subscribers. Crash point `apply-after`. Then wake each waiting proposer with its `Outcome`.
7. Read WAL frames with `PRAGMA wal_checkpoint(NOOP)`, which counts without copying. If `AfterCommit` says so, run `wal_checkpoint(PASSIVE)` here, inside `During("checkpoint-mid")`. It copies what the background left, so the next `BEGIN` can restart the WAL. Then wake the snapshotter if `SnapshotEvery` entries were applied since the last snapshot.

The default checkpoint policy runs a background PASSIVE checkpoint every 1 s on its own connection, inside `During("checkpoint-mid")`. On the apply loop it runs one only above 4,096 frames (16 MiB). The background alone does not bound the WAL: at 2,000 entries a second on this laptop it reached 3,582 MB, against 16 MB with the apply loop's checkpoint (`r2-out.txt` and `r2-app.txt` in `experiments/store-spike/verify/cheap/results/`, in the main checkout, not yet written up).

**A log snapshot**, on the background connection:

1. Make a copy with `VACUUM INTO ?` into a temporary file, sync it, run `PRAGMA quick_check` on its own connection, read `store_meta` (index A, term, voters), close it, and hash it. The copy is a long reader: while it runs, the WAL cannot restart. Crash point `snapshot-copied`.
2. Wait until `Durable().commit` is at least A. Raft panics at restart if a snapshot's index is past the hard state's commit.
3. `PublishSnapshot`. Crash point `snapshot-published`.
4. `Compact(A)`, then delete all but the two newest snapshots.

## Crash points

`NEXTGEN_CRASH=<point>[@n]` is read once at start, and the points are always built in. Each kills the process with SIGKILL from inside it, so nothing is flushed or closed. The seven points:

- `log-synced`: entries synced, not yet committed. `apply-before`: committed and synced, not applied.
- `apply-mid`: in the middle of an apply batch. `apply-after`: applied and committed, before the reply.
- `checkpoint-mid`: during a checkpoint, on either goroutine. `snapshot-copied` and `snapshot-published`: during a log snapshot, after the copy and after publication (log not yet compacted).

## The demonstration: `scripts/stage1a.sh`

It is bash 3.2 (macOS's) and needs only Go: no `jq`, `curl`, `timeout`, GNU flags or associative arrays. It works in `mktemp -d` and drives `kvmember`'s subcommands `run`, `propose` (open loop: it records each key as acknowledged with its index, rejected, or lost, and prints latency from the intended send time), `check` (proposes a read-only `check` entry listing those keys, so the reading goes through the log) and `snapshot`. Any failure prints the step and exits 1. On Linux it runs as `docker run --rm -v "$PWD":/src -w /src golang:1.26 bash scripts/stage1a.sh`.

1. **Build.** `go vet ./...` and build `kvmember`. Prints the Go version, OS and architecture.
2. **Start empty.** Prints `member 1 leads at term T; voters [1]; log 1..L; applied L` and the pragmas read back, for example `journal_mode=wal synchronous=1 wal_autocheckpoint=0 fullfsync=1`.
3. **Propose and read back.** Send 200 puts at 100 a second, then check. Prints `200 acknowledged, each applied once at its index; applied = commit = last log index = N; subscription from 1: N entries, no gap`.
4. **A rejected entry.** Send `reject` (it writes a row, then errs), `panic`, and one put. Then kill -9 and restart. Prints `entry i rejected: "<reason>", its row rolled back; entry i+1 rejected: "panic: …"; entry i+2 applied`, then `after restart: the same two failed, nothing applied twice, member leads`.
5. **Crash points.** For each of the seven, start with `NEXTGEN_CRASH`, `--snapshot-every 100` and `--checkpoint-every 20ms`. Propose 400 at 200 a second until it dies, and check that its stderr names the point. For `checkpoint-mid`, repeat the load up to five times. Restart and check. Prints `crash <point>: acknowledged a, each applied once; unacknowledged u: x applied once, y never, 0 twice; applied = last log index = N`.
6. **Restart from a log snapshot.** Prints `snapshot at S; log now S+1..L, entry 1 gone`. Then kill -9 and restart: `voters [1]; leads at term T`. Then stop, delete `state.db*` and start: `database rebuilt from snapshot S and entries S+1..L`, and the check passes.
7. **Smoke load.** Send 3,000 puts at 300 a second. Prints `p50, p99 and max in ms; checkpoints: b background, a on the apply loop, 0 inside a commit; WAL peak f frames; log sync: F_FULLFSYNC or fsync`, labelled a smoke figure, not a benchmark. For scale only: the spike harness gave p50 8.3 ms and p99 45 ms at 300 a second on this laptop.

## Implementation order

1. Set up `go.mod`: `go.etcd.io/raft/v3 v3.7.0`, `google.golang.org/protobuf v1.36.11`, `modernc.org/sqlite v1.64.0`, and `modernc.org/libc v1.80.1`, exactly as modernc's go.mod asks. **Done when** `go build ./...` passes for darwin and linux, and `go vet` is clean.
2. `crashpoint`. **Done when** `kvmember run` refuses an unknown point and names the known ones.
3. The `sqlite` package. **Done when** `kvmember` prints the pragmas read back from both connections.
4. `raftlog`, without snapshots. **Done when** a member restarts with the same last index and hard state, and with the last segment cut by 3 bytes by hand it drops the torn record and starts.
5. `member` without snapshots, with failed entries and the background checkpointer, plus `kvmember`. **Done when** script steps 1 to 4 pass.
6. Wire in the first four crash points. **Done when** script step 5 passes for them.
7. `CheckpointPolicy`, the apply-loop checkpoint and `checkpoint-mid`. **Done when** script step 5 passes for it and script step 7 prints a bounded WAL.
8. Log snapshots, compaction and rebuild. **Done when** script step 6, and script step 5 for the snapshot points, pass.
9. `Subscribe`. **Done when** script step 3 prints its subscription line.
10. Run on Linux. **Done when** the script passes on macOS and on Linux, and ADR 0009's "no run reached it" is rewritten.

**Cut first, in this order:** (1) `Subscribe`; (2) `log-synced`, which `apply-before` nearly covers; (3) the database copy in a log snapshot. Without the copy a snapshot holds index, term and voters only, compaction stops at the applied index the last complete checkpoint made durable, the rebuild in demonstration step 6 goes, and ADR 0009's "verified snapshot plus the log suffix" goes untested. Never cut the apply crash points, the rejected entry, the voter kept across a snapshot, or the Linux run.

## What the rest of stage 1 adds here

- The applier of row-level results, in a package under `internal/store`. Its payload format carries the owner's six answers, and its request IDs are stored in the entry's own transaction (ADR 0027). Admission, one proposal at a time, sits above `Propose`.
- `internal/store`'s narrow interface: a commit returning a revision (from `Outcome.Index`), a snapshot reader with a cost budget (from a reader pool), subscriptions from a revision (over `Subscribe` and history), and history and as-of reads.
- Reader-aware checkpoints, with an age cap and a gate (ADR 0009), behind `CheckpointPolicy`.
- With a second member: a transport behind `Send`, installing a leader's snapshot, a catch-up margin before `Compact`, and `ProposeConfChange`.
- Power cuts during a checkpoint and during compaction, in a Linux VM, as ADR 0009 asks. The one binary, after which `cmd/kvmember` is deleted.

## Decided here, for the owner to confirm

1. **Where checkpoints run** (ADR 0009, Open). Automatic checkpoints are off. A background PASSIVE checkpoint runs every 1 s. A PASSIVE checkpoint runs on the apply loop between transactions, never inside a commit, when the WAL passes 4,096 frames. Both numbers sit behind `CheckpointPolicy`.
2. **What a log snapshot holds.** A copy of the database made with `VACUUM INTO`, checked by `quick_check` and SHA-256, plus index, term and voters. One is taken every 10,000 entries. The log is compacted only to a published snapshot, and two snapshots are kept. Cost: a whole copy each time, during which the WAL cannot restart.
3. **The envelope.** A version byte and a proposal ID around the payload. A proposal ID is not a request ID.
4. **Halt, fail or exit.** An unknown envelope version halts (ADR 0020). An applier error or panic records the entry as failed (ADR 0009). A storage fault exits, and the restart replays the batch.
5. **The database never runs ahead of the member's own log.** Committed entries that are not yet stable are applied after the save, so the refusals in Start and restart, step 2, hold for any number of members.
6. **On macOS, SQLite's syncs are `F_FULLFSYNC`** (`fullfsync` and `checkpoint_fullfsync`), as the Raft log's are. Without them, modernc's darwin build calls plain `fsync`, which reaches only the drive's cache, and `synchronous=NORMAL`'s promises fail on power loss. Each such sync costs about 4 ms on this laptop.
7. **Refuse, do not repair.** The member refuses to start on any of the conditions in Start and restart, step 2.
8. **Crash points are always in the binary**, armed by an environment variable, not a build tag.
9. **One process per member directory.** The member holds an exclusive `flock` on `LOCK` in its directory and refuses to start without it. Without the lock, a second process would fail to open `state.db` (busy), which the start rules read as a damaged database to rebuild under the first.
10. **A halt is an exit.** An entry the member cannot read (an unknown envelope version, a voter change that does not decode) ends the process with status 1 and a message naming the index and version, the same as a storage fault. Nothing yet tells the two apart but the message.
11. **Subscriptions replay from the log on the background connection.** A subscriber from an index already applied reads the entries back from the log and their failure reasons from `store_failed_entries` on the background connection, so a replay waits behind a running checkpoint or log snapshot copy.

## Departures from the plan

1. **`Outcome` is `Reply`, and `Rejected` is `Failed`** (in `Reply` and `Entry`, and in the script's output). CONTEXT.md defines an outcome as what became of a changeset, and ADR 0009 says an entry that breaks a constraint is "recorded as failed", in a table the plan already calls `store_failed_entries`.
2. **`raftlog` has `Sync()` and `Written()`.** Raft asks for no sync when only the commit index moves, so on an idle member the commit index on disk can stay below a snapshot's index for good, and the wait in a log snapshot's step 2 would never end. The snapshotter calls `Sync` once the commit index written has reached the snapshot's. `Save` is unchanged.
3. **The snapshotter reads `Durable()` itself.** The Raft loop does not publish it after `Advance` (step 9 of the Raft loop); the log's own lock is enough.
4. **`sqlite` has a third function, `OpenCopy(path)`**, a read-only, `immutable=1` open for checking a log snapshot's copy. `Open` would set WAL mode on the copy, changing a file already synced and about to be hashed.
5. **A rebuild removes the old `state.db` first**, then its `-wal` and `-shm`, then renames the copy in and syncs the directory. Removing the write-ahead log first, as the plan has it, can leave an old database file without its write-ahead log if the process dies before the rename; after a partial checkpoint that file is not consistent, and it would open as if it were. With `state.db` gone first, a crash at any point leaves it missing, and the next start rebuilds again.
6. **`PublishSnapshot` hashes the copy**, since its signature takes only the path; the snapshotter does not hash it separately.
7. **Small additions to the exported surface:** `member.Checkpoints`, the one concrete `CheckpointPolicy` (`DefaultCheckpoints` returns it); `member.ErrNoRows`, so an applier needs no `database/sql` import; and `Status` fields for the newest snapshot, the snapshot the database was rebuilt from, and the log's sync call.
8. **The `Tx` wrapper also closes rows the applier left unscanned** when `Apply` returns. An unscanned `*sql.Row` keeps the transaction open, and the batch's `COMMIT` would wait for it forever.
9. **The test applier's `reject` breaks a real constraint.** It writes its row and then inserts the same key again, so step 4 shows an entry whose rows break a primary key rolled back and recorded as failed, which is ADR 0009's sentence, rather than an applier's own error. ADR 0009's "no run reached it" is rewritten to say so.
10. **The script.** Step 4 prints "failed", not "rejected". Step 6 adds 20 puts after the snapshot, so the rebuild replays a log suffix and not only the snapshot. Step 7's "0 inside a commit" rests on `wal_autocheckpoint=0` read back; `database/sql` offers no hook to count checkpoints inside a commit. The crash points fire on a numbered hit (`apply-mid@50`, `checkpoint-mid@25`) so each fires under load rather than at start. `KVMEMBER=<binary>` skips the build, so the Linux run needs no Go: the Linux run used the OrbStack machine `nextgen-node` rather than a `golang:1.26` container, with `TMPDIR=/var/tmp`, because `/tmp` there is `tmpfs`, where a sync does nothing.

## Not handled

- **An applier statement that rolls back the whole transaction** (`INSERT OR ROLLBACK`, a column's `ON CONFLICT ROLLBACK`, a trigger's `RAISE(ROLLBACK)`). The `Tx` wrapper does not refuse these. One makes the savepoint's rollback fail, the member exits, and the restart replays the same entry: a crash loop on a data error, which ADR 0009 forbids. Refusing them, or replaying the batch with that entry failed, is left to stage 1's applier.

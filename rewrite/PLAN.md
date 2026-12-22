# The rewrite's foundation: plan

This is the plan two builders follow to build the foundation of the rewrite in Rust: the store, the typed core on it, and the measurements beside the Go build. It is a plan, not a design change: where it departs from an ADR it says so, and the ADR is changed only when the owner accepts the proposed text that the notes at the end of the work will carry.

It rests on three spikes ([spike-rust-store.md](../docs/research/spike-rust-store.md), [spike-rust-core.md](../docs/research/spike-rust-core.md), [spike-rust-raft.md](../docs/research/spike-rust-raft.md)), on the Go store's measurements ([spike-store.md](../docs/research/spike-store.md)), and on ADRs 0001 to 0004, 0008, 0009, 0012, 0020, 0022, 0027 and 0030. The contract both builds meet is [experiments/conformance](../experiments/conformance/README.md).

Rules for every slice:

- **Two tracks, no shared crate.** Track S builds the store. Track C builds the typed core. Each crate has one track as its owner. The two shared crates (`ng-model`, `ng-storeapi`) and the gate are slice 0: they are typed in from this plan before either track starts, and after that they change only between slices, on a request in a hand-back.
- **Everything runs on a Linux virtual machine.** No script assumes the laptop. Scripts are bash, refuse a flag they do not know, refuse to run without the binaries they are given by name (`NGSTORE`, `NGD`, `RUNNER`), end a step that does not return with a failure, compare named figures and never a word in a page, and end in one line that says PASS or FAIL. Binaries refuse unknown flags too.
- **Tests are the conformance cases, the fault scripts, the compile checks and a short set of store checks.** No property tests, fuzzing, proofs or models. Each slice shows one break of its main claim, lists what it did not verify, and does not chase the list.
- **A break is a Cargo feature,** off in every default build, and so is a pause point (the member waits at a named point so a script can kill it there). A binary prints the ones it was built with at start.
- **The gate runs at every hand-back:** `rewrite/gate.sh` builds the workspace with `--locked`, runs Clippy with the denied lints, `checks/deps.sh`, `checks/compile.sh` and `cargo test`, and ends `GATE PASS` or `GATE FAIL`.

## What is carried from the spikes, and what is written again

The spike folders stay as they are and nothing is copied whole. **Carried, as shapes to follow:** the log writer on its own thread, one sync for every record waiting when the last sync returned, and the durable callback fired only after it; the apply transaction (`BEGIN IMMEDIATE`, a savepoint per entry, the applied index in the same transaction, the answer after `COMMIT`); the snapshot by `VACUUM INTO` on a second connection, its index read from the copy itself; the order of a snapshot install; the framed TCP transport; the fault scripts' method (network namespaces, a cut by nftables drop, a client that records each outcome, the check of each member's database against that record, digests, the breaks); the type tree as one closed enum with five walkers; admission's order of checks; the read proof's shape; the controller-function crate and its check; the twin run on the same inputs; mistakes as features.

**Written again:** the log format and its code (the Go format, its protobuf and the shift of one at every index go); the key-value applier; the in-memory store that keeps a copy per index; authorization that shares a crate with unscoped reads; stored records encoded by `openraft`'s serde derives; blocking calls through `block_in_place` (the log and SQLite each get a thread); the one-crate layouts.

## The crates

A Cargo workspace at `rewrite/` with its crates under `rewrite/crates/`, edition 2024, `Cargo.lock` committed, the toolchain pinned in `rust-toolchain.toml` to the one the spikes used on Linux. Build output goes to one folder per track outside the tree, named by `CARGO_TARGET_DIR`. Every crate has `#![forbid(unsafe_code)]` but `ng-seglog` and `ng-sqlstate`, which may need one system call each and say why.

| Crate | Track | Owns | Workspace crates it may depend on |
|---|---|---|---|
| `ng-model` | 0 | Plain data both sides share: identities, indexes, the proposal, row operations, references, verdicts. No I/O, no traits. | none |
| `ng-storeapi` | 0 | The `Store` and `Reader` traits and their errors. | `ng-model` |
| `ng-seglog` | S | The log's files: groups, records, checksums, the chain, segments, the floor, the torn-tail rule, `verify`. | none |
| `ng-sqlstate` | S | The state machine on SQLite: tables, the applier and its verdicts, readers, checkpoints, snapshot files, the start rules for the database. The only crate that names `rusqlite`. | `ng-model`, `ng-storeapi` |
| `ng-member` | S | One store member: the only crate that names `openraft`. Adapts `ng-seglog` and `ng-sqlstate` to it, the network, membership, timeouts, and implements `Store`. | `ng-model`, `ng-storeapi`, `ng-seglog`, `ng-sqlstate` |
| `ng-storebin` | S | The binary `ngstore`: a member served over HTTP for the fault scripts and the measurements, with `verify`, `read` and `rebuild` commands on files. | `ng-model`, `ng-storeapi`, `ng-member` |
| `ng-memstore` | C | `Store` in memory, with the same verdicts. The core's first store and a test double after. | `ng-model`, `ng-storeapi` |
| `ng-storecheck` | C | The store's invariants as about ten checks generic over `Store`. Track S calls it against the real store from its own tests. | `ng-model`, `ng-storeapi` |
| `ng-kinds` | C | The type tree, the value tree, their walkers, the check of a kind object, the seed, and the encoding of a value to `Raw`. | `ng-model` |
| `ng-authz` | C | Actors, tokens, grants, the read proof, and every read a request may make of a tenant. | `ng-model`, `ng-storeapi`, `ng-kinds` |
| `ng-admission` | C | The admission turn: evaluate a changeset or a decision into a proposal, plan as the same with no commit, references, deletion, request IDs, the canonical diff. | `ng-model`, `ng-storeapi`, `ng-kinds`, `ng-authz` |
| `ng-api` | C | The HTTP routes of the conformance cases. | `ng-model`, `ng-kinds`, `ng-authz`, `ng-admission` |
| `ng-decide` | C | Controllers' functions. `#![no_std]`, no dependencies. | nothing |
| `ng-server` | C | The binary `ngd`: opens a store, hands it to `ng-authz` and `ng-admission`, serves `ng-api`. Wiring only. | all of track C, `ng-model`, `ng-storeapi`, `ng-member` |

The last column is an allow table for edges between workspace crates, and `checks/deps.sh` fails on any other edge. External crates are not listed per crate: a crate may use any external crate declared in the root `[workspace.dependencies]`, within the bans below, and adding one to the root is a request in a hand-back. `ng-storecheck` may also be a test dependency of `ng-member` and `ng-memstore`. The load client is not a crate: it is a Go program under `rewrite/tools/`, standard library only, written by track S.

The boundaries are the ones a compiler can hold:

- **A controller's function cannot write, reach the store or read the clock.** `ng-decide` takes its view by shared reference, has no dependency and no standard library. `checks/deps.sh` also fails on `static`, `unsafe` and any `extern crate` but `alloc` in its source, the holes the spike named. A reference cast to an address stays a matter for review.
- **A read of a tenant cannot be reached without a proof.** Only `ng-authz` makes a `ReadProof` (private fields, no `Clone`, `Default` or `Deserialize`, borrowed from the actor it was checked for), and it never leaves the crate: a route gives the bearer token and names the read (`Reads::read`), and the token is checked against the server's credentials, the one `Auth` that admission enrols, never against an actor a caller made. Only `ng-authz` and `ng-admission` depend on `ng-storeapi`. `ng-api` does not, so a handler cannot name an unscoped read, and no public item of `ng-authz` or `ng-admission` returns a `Reader` or carries a store type parameter. Admission needs unscoped reads (a referrer in another tenant, a waiting reference); it asks `ng-authz` for a proof before it names another tenant's object in an answer. Tenant ancestry is resolved once for a request, at its read point, into the proof.
- **A type construct cannot be missed by a walker.** `Type` and `Value` are closed enums in `ng-kinds`; `clippy::wildcard_enum_match_arm` is denied in the whole workspace, since Clippy cannot limit it to named enums. A match on a foreign enum that must keep a `_` arm takes a local allow with its reason, and the gate prints how many there are.
- **`openraft` and `rusqlite` are each named by one crate.** `checks/deps.sh` reads `cargo metadata` and fails on any other, on a dependency of `ng-decide`, on `ng-seglog` naming `tokio`, and on `ng-api` depending on a store crate.

## The contract between the store and the core

Slice 0 types these in as written. Track C builds against `ng-memstore` from its first hour and moves `ngd` onto `ng-member` when S1 lands. The store never decodes a field value and knows no kind: a kind is an object like any other (ADR 0001).

```rust
// ng-model: data only. Every type derives Clone, Debug, PartialEq, Eq, Serialize, Deserialize (deny_unknown_fields).
// Id, Index, Gen, FieldId and Hash also derive Copy, Hash, PartialOrd, Ord; the enums with no data derive Copy.
pub struct Id(pub [u8; 16]);     // an identity, in the UUIDv7 layout, made by the leader's admission
pub struct Index(pub u64);       // a log index
pub struct Gen(pub u32);         // the recovery generation: 1 until a restore exists
pub struct FieldId(pub u32);     // a field's identity within its kind, never reused
pub struct Raw(pub Vec<u8>);     // one encoded field value, made by ng-kinds, opaque to the store
// Id, Hash and Raw are written as lowercase hex strings and read back only from that form.
pub struct Hash(pub [u8; 32]);
pub type Fields = std::collections::BTreeMap<FieldId, Raw>;

pub enum Class { Declared, Decision }                    // observed objects are never in the log (ADR 0003)
pub enum State { Live, Retiring, Retired }
pub enum Op { Insert, Update, Retire, Tombstone }
pub enum Obligation { Dependency, BelongsTo, Evidence }  // ADR 0008

pub struct RowOp {
    pub op: Op, pub id: Id, pub tenant: Id, pub kind: Id, pub kind_rev: u64, pub class: Class,
    pub name: String, pub rev: u64,
    pub prev: u64,            // the revision replaced; 0 for an insert
    pub writer: Id,           // the writer's actor identity (ADR 0004)
    pub target: Option<Id>,   // the declared object a decision belongs to
    pub set: Fields,          // insert: every field; update: the changed fields
    pub old: Fields,          // update: those fields' values before
}
pub struct Ref { pub pos: u32, pub kind: Id, pub tenant: Id, pub name: String, pub target: Option<Id>, pub obligation: Obligation }
pub struct RefSet { pub from: Id, pub field: FieldId, pub refs: Vec<Ref> }   // replaces the field's whole set
pub struct Resolve { pub from: Id, pub field: FieldId, pub pos: u32, pub target: Id }
pub struct Request { pub actor: Id, pub id: Id, pub content: Hash, pub reply: Vec<u8> }
pub enum Body {
    Bootstrap { cluster_version: u32 },
    Changeset { id: Id, agent: Option<Id>, diff: Hash, changes: u32 },
    Decision { id: Id, target: Option<Id>, reason: String, read_at: Index },
    Finalize { from: u32, to: u32 },
}
pub struct Proposal {
    pub base: Option<Index>,  // the read point's `change` it was evaluated at; None only for the bootstrap and the store's tools
    pub generation: Gen, pub tenant: Id, pub actor: Id,   // the tenant is the one charged
    pub body: Body, pub request: Option<Request>,
    pub rows: Vec<RowOp>, pub refs: Vec<RefSet>, pub resolves: Vec<Resolve>,
}
pub enum Verdict { Applied, Replayed, FailedStale, FailedRequest, FailedPrev, FailedIdentity, FailedName, FailedHeld }
pub struct Committed { pub index: Index, pub time: i64, pub running: i64, pub verdict: Verdict, pub reply: Option<Vec<u8>> }

pub struct Row {
    pub id: Id, pub tenant: Id, pub kind: Id, pub kind_rev: u64, pub class: Class, pub state: State,
    pub name: String, pub rev: u64, pub index: Index, pub writer: Id, pub target: Option<Id>, pub fields: Fields,
}
pub struct RefRow { pub from: Id, pub field: FieldId, pub r: Ref, pub since: Index }
pub struct RequestRow { pub content: Hash, pub index: Index, pub reply: Vec<u8> }
pub struct EntryRow { pub index: Index, pub time: i64, pub running: i64, pub tenant: Id, pub actor: Id, pub body: Body, pub verdict: Verdict, pub bytes: u32, pub request: Option<Id> }
pub struct Point { pub index: Index, pub change: Index, pub time: i64, pub running: i64 }  // change: the last entry Applied
pub struct Page { pub after: Option<Vec<u8>>, pub limit: u32 }   // an opaque position on name and identity
pub struct Paged<T> { pub items: Vec<T>, pub next: Option<Vec<u8>> }
pub struct Change { pub index: Index, pub op: Op, pub id: Id, pub tenant: Id, pub kind: Id, pub fields: Vec<FieldId> }
pub enum Caller { System, Tenant(Id) }                            // whose share of the readers a read draws on
pub struct Budget { pub caller: Caller, pub millis: u32 }

// ng-storeapi: both errors derive Clone, Debug, PartialEq, Eq.
pub enum StoreError { NotLeader { leader: Option<u64> }, Unknown, TooLarge, NotYet, Busy, Stopped, Engine(String) }
pub enum ReadError { Expired, Reset, Engine(String) }

pub trait Store: Send + Sync + 'static {
    type Reader: Reader;
    /// Logs, replicates and applies one proposal. Returns after the apply. `Unknown`: it may still commit.
    fn commit(&self, p: Proposal) -> impl Future<Output = Result<Committed, StoreError>> + Send;
    /// The store now: waits on the leadership check, then on the apply of everything committed before it.
    fn read_latest(&self, b: Budget) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The store as of an index this member has applied. No leadership check: the answer names its read point.
    fn read_at(&self, at: Index, b: Budget) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The commit time and running time the next entry would get. Admission takes identities' time bits here.
    fn now(&self) -> (i64, i64);
}

/// The store at one read point. Calls block; hold one at a time and drop it before the next.
pub trait Reader: Send + 'static {
    fn point(&self) -> Point;
    fn get(&self, id: Id) -> Result<Option<Row>, ReadError>;                           // live, retiring or retired
    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, ReadError>; // live only
    fn list(&self, tenant: Id, kind: Id, page: Page) -> Result<Paged<Row>, ReadError>;  // live and retiring
    fn history(&self, id: Id, page: Page) -> Result<Paged<Row>, ReadError>;             // newest first
    fn about(&self, target: Id, page: Page) -> Result<Paged<Row>, ReadError>;           // decisions that belong to it
    fn refs_from(&self, from: Id) -> Result<Vec<RefRow>, ReadError>;
    fn refs_to(&self, target: Id, page: Page) -> Result<Paged<RefRow>, ReadError>;
    fn refs_waiting(&self, tenant: Id, kind: Id, name: &str) -> Result<Vec<RefRow>, ReadError>;
    fn request(&self, actor: Id, id: Id) -> Result<Option<RequestRow>, ReadError>;
    fn entry(&self, at: Index) -> Result<Option<EntryRow>, ReadError>;
    fn count(&self, tenant: Id, changesets_only: bool) -> Result<u64, ReadError>;      // entries Applied for a tenant
    fn index_at(&self, time: i64) -> Result<Option<Index>, ReadError>;                 // the last entry at or before a commit time
    fn changed(&self, after: Index, limit: u32) -> Result<Vec<Change>, ReadError>;     // in commit order; Reset when not held
    fn digest(&self) -> Result<Hash, ReadError>;                                       // objects, references and requests, in identity order
}
```

The store writes entries of its own that carry no proposal: the membership at `init`, and a blank entry each time a leader starts. Each takes an index, and a reader sees no entry there. So index 1 need not hold an entry, a read point's index may be one of the store's own, and nothing above the store may count on indexes being dense.


Besides the trait, track S hands over `async Member::open(dir, config) -> Result<Member, StartRefusal>` (async because `openraft`'s constructor is) with no `openraft` type in its signature, and track C hands over `ng-storecheck`. A check either store fails is fixed in that store, not in the check.

## The log format

New, format 1. **Kept from the Go format's ideas:** append-only segments, CRC-32C, a SHA-256 of each payload and a hash chain over index, term, type and payload hash, a torn tail cut and damage refused, votes and commit indexes as records beside entries. **Changed:** indexes and terms are `openraft`'s own, from 0, with no shift; the checksum covers a whole write, not a record; a cut back, the floor and a segment's base are records, so no side file marks anything; payloads are this project's encodings, never protobuf or a library's derive; each segment names its store. All integers are little-endian. A log id that does not exist is index and term `u64::MAX`.

- **Files.** `log/SEQ.seg`, where SEQ is a counter of 20 digits; records are read in file order. A segment rolls at 8 MiB, between groups.
- **Segment header,** 48 bytes: `"NGLOG\0\0\0"`, format `u32` = 1, store id (16 bytes, random at bootstrap), SEQ `u64`, first index `u64`, CRC-32C of the bytes before it. A segment of another store or format refuses the start.
- **Group:** `len u32 | crc u32 | records`, where `len` is the records' bytes (at most 64 MiB) and `crc` is CRC-32C over `len` and the records. One group is one `write` and one `fdatasync`. No write starts before the last sync returned, and no record is written outside a group. That is what makes the tail rule decidable: at most one group is ever unsynced, and it is the last.
- **Record:** `len u32 | type u8 | body`.
  - 1 `entry`: index `u64`, term `u64`, kind `u8` (0 blank, 1 normal, 2 membership), payload hash (32), chain (32), payload. `chain(i) = SHA-256(chain(i-1) ‖ index ‖ term ‖ kind ‖ payload hash)`, and the chain before index 0 is `SHA-256("nextgen-log-1" ‖ store id)`.
  - 2 `vote`: term `u64`, node `u64`, committed `u8`. Synced before the vote is answered.
  - 3 `commit`: a log id. Never synced for itself: it waits in memory and leaves with the next group.
  - 4 `cut-back`: index `u64`. Entries at and above it are gone. Synced before the truncation returns. An entry record at or below the log's end with no cut-back before it is damage.
  - 5 `floor`: a log id and its chain. Entries at and below it are covered by a snapshot and are no longer served to Raft. Synced before any segment is moved.
  - 6 `base`: the first record of every segment: the log id before the segment's first entry, the chain there, the newest vote, the newest commit and the floor. Any suffix of segments can be verified and started from without the ones before it.
- **Payloads.** A normal entry: `v u8` = 1, the release that wrote it `u32`, then the entry as strict JSON (the proposal plus `time` and `running`). A member reads `v` and the release before the rest and stops, before applying, at an entry from a release above its own (ADR 0020). A membership entry: `v u8` = 1, then `{"configs": [[ids]], "nodes": {id: address}}`, converted to and from `openraft`'s type inside `ng-member`. The applied membership is also a row in the state database, so a snapshot carries it.
- **A snapshot and the cut behind it.** A snapshot is a file `snap/INDEX-TERM.db` with `INDEX-TERM.sum` (its size and SHA-256), written, synced and renamed, the folder synced. Its index, term, membership and chain are rows inside it. Two are kept. The cut is the `floor` record. A segment leaves `log/` only when every entry in it is at or below both the floor and the older kept snapshot; it moves to `log/history/`, which is capped by size (1 GiB), oldest removed first, and is read by `verify` and never by a start.
- **At start,** reading only: a group that fails its checksum or runs past the end of the file is a torn tail when it is in the last segment and no whole group follows it, searched byte by byte to the file's end, and is cut; anywhere else it is damage and the start is refused, naming the segment and offset. So is a broken chain, a missing segment, and a log that ends below any of its marks: the clean-stop marker's applied index, the applied index in the database's main file read without its write-ahead log, the log's own commit record, and the newest snapshot's index (as first built, taken from the name of any snapshot file, whole or not; since the independent check, only from a snapshot that passed its test, and with a fifth mark, the head: see "The store's rules after its independent check"). The second is what catches a lost last segment after a kill. `--accept-log-loss`, which would start anyway and name what it dropped, is not built: no code names the flag.

## The entry, and who evaluates

**The leader evaluates once and every member applies rows.** That carries over from the Go build (ADR 0009, ADR 0020): members never run a changeset again, so two releases cannot compute two answers from one log. An entry holds the proposal above: who and for which tenant, the body (a changeset's identity and canonical diff hash, a decision's target and reason), the request, the row operations with every changed field's new and old value keyed by field identity, the reference sets and resolves, the recovery generation, and the commit time and running time the leader's store stamps (never decreasing; the applier halts if either goes back).

**The applier checks only what it can decide from rows it reads in the entry's own transaction,** in this order, and the verdict is the same on every member:

1. The request's actor and ID are stored with the same content: `Replayed`, nothing written, the stored reply returned. With other content: `FailedRequest`.
2. `base` is set and is not the index of the last entry that changed state: `FailedStale`. This is admission in commit order held by the store (ADR 0027): an entry evaluated before its leader had applied its whole log, or beside an entry whose fate was unknown, cannot apply. Blank, membership, failed and replayed entries do not move that index.
3. A row's previous revision does not match (`FailedPrev`), its identity exists (`FailedIdentity`), its live name is taken (`FailedName`), or a tombstone's object is still the target of a dependency reference (`FailedHeld`).

A failed entry is rolled back to its savepoint and recorded. **Any other error halts the member, naming the entry.** The Go build records it as a fourth verdict and runs on; halting is chosen here because the state may otherwise differ from what the leader meant with nothing to show it (open decision 3).

**Request IDs make a retry safe** this way. Admission looks the ID up in its turn: the same content returns the stored reply and writes nothing; other content is refused (P0701); otherwise the entry carries the request, and the applier stores it with the reply in the entry's transaction. A rejection is not stored. A commit that passes its timeout answers `Unknown`; the client retries under the same ID and gets the stored reply if the entry landed, or a fresh evaluation if it did not, and rule 2 fails whichever of the two entries lands second. No process exit is needed to settle it. Results are kept without a window.

**Admission takes one proposal at a time,** after the one before it applied, from a `read_latest`. That is the Go build's rule and its ceiling: one sync per turn. The store groups whatever is waiting, so decisions and many writers can be grouped later without a format change; an admission that evaluates against accepted proposals not yet applied is left out.

## The state machine on SQLite

**The layout is generic for the foundation:** fields are one encoded column, not a table per kind revision with typed columns as ADR 0012 lays out. Reason: the store then knows no kind, the trait above stays small, and no entry changes the database's schema. Cost: no SQL over typed columns, and the measurements are not like for like on reads. Not closed off: every row names its kind revision and every value is keyed by field identity, so a typed layout can be built from the same entries (open decision 1).

- `meta`: one row each for the store id, format, applied index and term, the last entry Applied, the chain at the applied index, the membership, the commit time and running time, the cluster version, and the stamp (release and index).
- `objects`: the current revision of every live and retiring object, by identity; a unique index on tenant, kind and name where live. `history`: every revision, with the index it was written at and the index it was replaced at, so a read as of an index is a range test; tombstones stay. Indexes by identity and by tenant, kind and name.
- `refs`: current references by holder, field and position, indexed by target and by waiting name. `ref_history`: a row at each change, indexed by holder and by target, so "what referred to this then" is a read.
- `requests`: by actor and ID: content hash, index, reply. `entries`: one row per normal entry: index, times, tenant, actor, body, bytes, verdict. It serves commit time to index, a tenant's counts and usage, and the failed entries.

**One transaction for a group.** The applier thread takes every committed entry `openraft` hands it, opens one `BEGIN IMMEDIATE`, applies each under a savepoint, writes `meta` once, commits, then answers. The applier's connection is the only writer. WAL mode, `synchronous=NORMAL`, never `OFF`.

**Checkpoints stay off the commit** as the Go build measured: SQLite's automatic checkpoint is off; a thread on its own connection runs a passive checkpoint each time the write-ahead log has grown 1 MiB and then syncs the database file itself, because SQLite syncs it only after a whole copy; past 16 MiB the applier checkpoints after its commit, and past 64 MiB it waits. The figures are the Go build's and are not tuned here.

**Readers** are four connections for the system and four for tenants, read-only, small page caches and a memory map. A reader past its budget is rolled back by the store and every later call returns `Expired`, so no reader holds the write-ahead log without bound. A wait for a reader fails after 1.5 s with `Busy`. One read at a time is a rule and not a type.

**Snapshots.** `VACUUM INTO` on a second connection, every 10,000 entries, with 1,000 entries kept behind the floor. An install writes the received file into `snap/` as above first, then the floor record, then replaces the database. A kill at any point is finished by the next start, which makes the log's floor match the newest whole snapshot when the log ends below it.

**The start rules of ADR 0009.** The start decides from a read-only pass, before it writes anything, and a refused start has written nothing.

| Rule | Here | How |
|---|---|---|
| The database is trusted only after a clean stop it can verify | Kept | The marker (size, SHA-256, applied index and term) is written at a clean stop and removed before the database opens for writing. After any other stop the database is rebuilt from the newest whole snapshot plus the log, by `ng-sqlstate` and `ng-seglog` alone, and old pages are not read. The store itself replays entries at or below the floor, which a snapshot covers; Raft applies the rest as they commit. |
| The stamp: this release's applier applied the last entry | Kept | Written in every apply transaction, tested at start; a snapshot carries it. Each entry also names its release (above). |
| Only a torn tail is cut | Kept, restated on groups | See the log format. |
| The log is kept and chained | Kept, simpler | The chain as above; history by size only, no age rule, no separate retention record (the base record does that job). |
| A damaged newest snapshot refuses the start | Replaced | Two snapshots are kept and the log reaches back to the older, so the start falls back to it and sets the damaged one aside. Reason: the rebuild after every unclean stop makes one bad file fatal on one member. With both damaged, and a log that starts above index 0, the start is still refused and writes nothing. |
| An entry that fails for any other reason is recorded | Replaced | The member halts (above). |
| A member that lost entries does not vote until caught up | Not built | A design note in ADR 0009 that waits on a model. Listed in "Left out". |

### The store's rules after its independent check

An independent check of the store with one member found that the rules above, as first built, let damage through. What changed, and now holds:

- **Checkpoints.** The checkpointer's connection reads the database once at start: SQLite answers a checkpoint on a connection that never read with nothing to do, and the first build of this store took that answer for done, so no frame was ever copied. An answer of -1 is an error, never done. The applier's rules are the first build's: past 16 MiB of log since its last restart, with at most 1 MiB left to copy, the applier copies the rest on its own connection so that its next write restarts the log; past 64 MiB it waits for the checkpointer's step and copies. The checkpointer runs a step at each MiB not copied and at least once a second while any frame is not copied. A replay copies past 16 MiB of log after each group. The fault script samples the log and the main file under load and fails when the log passes its bound beside an empty main file.
- **The head.** A file `log/head` names the first and the last segment the log folder must hold, with the store's identity and a CRC-32C. It is written to another name, synced, renamed, and its folder synced: at create, at each roll after the new segment is made and before it takes a write, and at each cut after the floor record is synced and before any segment moves. A segment the head names and the folder lacks refuses the start. This is what catches a lost last segment after a kill, and a first live segment removed after a cut. It costs two syncs at each roll and each cut.
- **The marks a log must reach are five:** the four above and the head. The newest snapshot's index counts only from a snapshot that passed its test, not from a file's name; a snapshot that fails is set aside before the snapshots are counted, so a stray file no longer decides which are kept or how far the log is cut. A trusted database below the log's first entry or below the newest good snapshot is rebuilt from that snapshot, not refused.
- **A start has two phases.** Everything that can refuse runs before the first write: the log's read pass and its head, the evidence, the database's test, each snapshot's test, and the release of the log's last normal entry. A refused start has written nothing and exits 3. What fails after the store is accepted is not a refusal: it says what the start had changed, and exits 1 when the applier halted and 4 otherwise. Committed entries are applied before `openraft` starts, so an entry the applier cannot take halts the start before anything new is written.
- **The marker finds damage, not forgery.** It has no key, so a marker rewritten to match a damaged database is believed. The same holds for a whole log folder, head included, put back from an older copy.
- **Left open:** the digest covers objects, references and requests, not the entries table; a store-only figure beside it is proposed and not built.

### The store's rules with three members

Slice S4 ran three members under faults and added these rules. Each came from a run that failed without it.

- **Every member of one store is started with the store's identity.** `ngstore run --raft ADDR --store HEX`; `--init ID=ADDR,...` makes the store with those voters. Each message between members names the store, and a member answers a message for another store with an error and does nothing else. A member whose log belongs to another store is refused at start, with nothing written.
- **The install order, in three steps, and the reset.** A snapshot sent by the leader is first written into the snapshot folder with its sum, synced and tested. Then the floor: when the log holds the snapshot's entry, an ordinary purge; when it does not, the log starts again in a new segment whose base names the snapshot's entry as both the entry before it and the floor, the head is written naming that segment alone, and the older segments move to history. Then every table is replaced in one transaction, so a reader sees the old state or the new. The loader reads a later segment that starts above the log's end as that new start only when its base names the floor so; any other segment past the end is damage, as before. A failure at any step halts the member.
- **A received snapshot carries a mark until the install is whole.** The file `INDEX-TERM.received` is written and synced before the snapshot's sum, and removed once the database is replaced. The install writes in order: the received snapshot, the floor, the database. A start that finds a marked snapshot above the log's reach (its last entry, or a reset floor) removes it as an install that stopped before its floor and does not count it as evidence of how far the log reached; at or below the log's reach it is used as any other. Without the mark a follower killed between the file and the floor was refused at every start after. The mark finds a stopped install, not forgery: a planted mark would hide a log that lost its tail. `fault-three.sh` step 4b kills a follower at each of the three points; its break, `break-install-order`, writes the floor after the replace and a start is then refused.
- **A leader stamps after every entry its log holds.** The log store keeps the newest stamp it has taken, on append, on apply and on install, and a leader raises its clock to it before it stamps. Without this a member that started while another led stamped behind it once it led, and every member halted on a stamp that went back, at an entry already committed: a store that could not start again without repair.
- **The applier answers every responder,** a blank or membership entry included. The library takes a responder dropped without an answer as a stopped member, and a membership change failed.
- **A voter that lost its log is not caught up under its old id.** `openraft` 0.10.2 keeps what the leader knew that member held and does not send older entries again unless `allow_log_reversion` is set, which adds no safety check: with three voters, a voter that lost its log and votes again can lose a committed entry. The setting stays off. The member applies nothing and says nothing of it; the way back is a replace under a new id (a learner added, the voters replaced). A build with debug assertions would panic the leader at this point; the binaries are release builds.
- **Reads through the check.** `GET /latest` answers only after the member has confirmed it still leads; a member that does not lead answers 421, naming the leader and the address the members reach it at.
- **Written, never run:** `fault-three.sh --hosts A,B,C`, the same steps on three machines over ssh, for slice S5.
- **Left open:** `ngstore rebuild` and `verify` cannot replay a log that a reset started again above index 0; a commit record pending at a reset is written into the new segment and was not checked against the loader; a snapshot the member makes of its own between receiving one and installing it would set the received file aside and halt the install (by reading; not run); the 64 MiB rule bounds nothing against a reader that never lets go (the log then grows and each commit pays a checkpoint), and a follower passed 64 MiB once in a run with no reader found.

## openraft

- **Pinned** to `=0.10.2` in the workspace, with `rusqlite` at `=0.44.0` (`bundled`). An upgrade is a slice of its own that reads the upgrade notes and reruns both fault scripts.
- **Set, not inherited.** `enable_pre_vote: Some(true)`. Heartbeat 100 ms, election timeout 300 to 600 ms, written out. The leader id of the standard Raft form (`leader_id_std`), so a vote is a term and a node. `SnapshotPolicy::LogsSinceLast(10_000)` and `max_in_snapshot_log_to_keep: 1_000`. `install_snapshot_timeout` written out. The transport floors the append timeout at 200 ms, since 0.10.2 ties it to the heartbeat. A unit test in `ng-member` fails if any of these reads back otherwise.
- **A timeout on every write.** `commit` wraps `client_write` in a timeout (5 s by default) and answers `Unknown` past it; `client_write` alone waits until a cut heals.
- **Reads through the check.** `read_latest` calls `ensure_linearizable(ReadPolicy::ReadIndex)` and waits for the apply; a cut-off leader gets no quorum and the read fails `NotLeader`. `LeaseRead` is not used, because it rests on bounded clock drift. The member never answers "am I the leader" from the metrics, which say `Leader` through a whole cut.
- **Wrapped.** `ng-member` is the only crate that names `openraft`. Its public types are its own: `Member`, `MemberConfig`, `StartRefusal`, `MemberStatus`, and `init`, `add_learner`, `replace_voters` and `snapshot_now` taking node ids and addresses. What is stored is in this plan's encodings. Messages between members use `openraft`'s serde forms as JSON for now: every member runs one binary, and that is replaced before a rolling upgrade exists.

## The slices

Each track takes its slices in order. A hand-back is the slice's script passing, its break shown and restored, the gate passing, and the list of what was not verified.

### Track S: the store

| Slice | Built | Shown by | The one break | Must not |
|---|---|---|---|---|
| S1 One member, end to end | `ng-seglog` (groups, records, chain, one segment), `ng-sqlstate` (tables, the applier and verdicts, `Reader`), `ng-member` with one voter, group sync, the write timeout, `ngstore` with `POST /commit` and `/status`, and the load client that retries under request IDs. | `scripts/fault-one.sh kill`: 20 rounds of `kill -9` under 32 clients. No acknowledged write lost, none applied twice, the live digest equal to `ngstore rebuild` from the log alone. `ng-storecheck` passes, once C1 has handed it over. | `break-ack-early`: the answer before the apply. The script must fail. | Decode a `Raw` or know a kind. Let an `openraft` type out of `ng-member`. Write a record outside a group. |
| S2 The start rules | Segment roll and base records, the read-only pass, damage refused, the clean-stop marker and the rebuild, the stamp, the release in each entry, the checkpointer. | `fault-one.sh damage`: a byte flipped mid-log is refused by segment and offset; a tail cut mid-group starts; a deleted last segment is refused; database pages put back to an older copy are rebuilt and the digest is right. Kills go on between the steps. | The marker test removed: the older pages are served and the digest differs. | Open any file for writing before the pass has accepted the store. |
| S3 Snapshots and the cut | `VACUUM INTO`, the sum, two kept, the floor record, history, the rebuild from a snapshot, the fall back to the older one. | `fault-one.sh snapshot`: kills during a snapshot and during the cut, under load; a damaged newest snapshot; start time printed with and without snapshots. With `power` and a command that powers its machine off hard, a power cut under load. All four parts are the one-member fault script. | `break-no-sync` with the power cut. If the cut does not make it fail on a virtual disk, the power step is reported as not shown. | Move a segment before its floor record is synced. |
| S4 Three members | The transport, `init`, a learner, voters replaced, the install order, `read_latest` through the check, the 421 answer naming the leader. Run first in three network namespaces on one machine. | `scripts/fault-three.sh`: a leader killed five times, a leader cut off, a follower cut off (no election at the heal), a member down past the floor, a member with an empty folder, a voter replaced. Digests equal on every member. (As built: the member with an empty folder under its old id is not caught up, and the script shows that; two steps were added. See "The store's rules with three members".) | `break-ack-local`: the leader answers on its own log alone, in the leader's cut. | Answer a read or a write from a member that has not passed the check or the commit. |
| S5 Three machines | The same script given three machines' addresses, plus a kill during a snapshot install at three pause points (after the file, after the floor, after the replace) and a power cut on the leader's machine under load. | `fault-three.sh` ends PASS with nothing lost, none applied twice, digests equal. | The S4 break again on the machines. | Run on any machine it was not given. |

The data-safety claims get one independent pass each, after S3 and after S5.

### Track C: the typed core

| Slice | Built | Shown by | The one break | Must not |
|---|---|---|---|---|
| C1 The cases in memory, on the trait | `ng-memstore`, `ng-storecheck`, `ng-kinds` (the seed as a data file holding the kinds the cases touch, written by the bootstrap entry), `ng-admission`, `ng-api`, `ngd --store memory`. | `scripts/conformance.sh`: every case passes; the walker checks compile-fail (a new construct names every walker; a wildcard arm is refused). | `break-refcheck`: the reference rule out of admission. The delete cases must fail. | Reach the store but through the trait. Put a wildcard arm on `Type`, `Value`, `Op` or `Verdict`. |
| C2 Tenants and the proof | `ng-authz`: actors and grants as objects made from the credential file, the proof, the scoped reads; writes authorized inside the admission turn; `ng-api` cut off from `ng-storeapi`. `ngd` takes its tokens in whatever form the cases' second token settles on. | The second-tenant cases pass. `checks/compile.sh`: a proof by field literal, by `Default`, asked for to keep, made from a credential file of the handler's own, and a raw read named from a crate with `ng-api`'s dependencies each fail with their error code, and each compiles with the mistake taken out. | `break-proof`: a proof given without the scope test. A second-tenant case must fail. | Answer differently for a tenant the actor may not read and a tenant that does not exist. |
| C3 On the store on disk | `ngd --store DIR` on `ng-member` with one voter (needs S1). Nothing a case depends on is kept in memory only. | `conformance.sh --kill`: `ngd` is killed with `kill -9` and started between cases; `last` and the digest are read before each kill and after each start and are equal; every case passes. | Request IDs kept in memory in place of the entry: the request cases fail across a kill. | Open the database or the log itself. |
| C4 One controller's function | In `ng-decide`: the outcomes controller's decision, taking its view, its observations and its due times as values and returning a decision, nothing to do with a reason, or a wait that names what ends it. | `scripts/twin.sh`: a test file laid into the Go package with `go test -overlay` drives the Go controller over generated cases and prints each case's inputs and answer as one line; the Rust side reads those inputs and must print the same answers. Last line `TWIN SAME n`. The three `ng-decide` compile checks fail as they must. | One condition of the port changed: the answers differ. | Take a dependency, a clock or a mutable view. Change a file of the first build. |
| C5 The whole contract | Whatever cases the contract has grown by then, on disk with kills; every compile check and `checks/deps.sh` in the gate. | `conformance.sh --kill` passes every case; `gate.sh` passes. Each hand-back says how many cases changed under it since the last. | The C1 and C2 breaks again on disk. | Change a case to pass it: a case the Rust build cannot meet is reported. |

The tenant boundary gets one independent pass, after C2.

## Measured

One table, Go beside Rust, single runs, no tuning, each figure with its number of runs and its machine. `scripts/measure.sh` runs it on Linux. The Go binaries are built from `main` at the commit the table names: `cmd/kvmember` for one store member, `experiments/store-spike` for three (the first build runs one member), and `nextgen server` for the control plane.

| Figure | How | Rust | Go |
|---|---|---|---|
| Resident memory, idle and under load | `VmRSS` 5 s after start and at the end of a 64-client run | `ngstore`, `ngd` | `kvmember`, `nextgen server` |
| Commits a second, p50 and p99, one member | the load client, 1 and 64 clients, 20 s after a 2 s warm-up, a fresh store; syncs and entries per sync recorded on both sides | `ngstore` | `kvmember` |
| The same, three members on three machines | as above, 32 clients | `ngstore` | the store spike's member |
| Applies a second, p50 and p99, through the API | one-object changesets through `POST /v1/apply`, 1 and 16 clients | `ngd` | `nextgen server` |
| The disk alone | 300 appends of 128 bytes, each with `fdatasync` | one figure per machine | |
| Start after `kill -9` | the member's own line, at 100,000 entries | `ngstore` | `kvmember` |
| Binary size | as built and stripped | `ngstore`, `ngd` | `kvmember`, `nextgen` |
| Build | cold release build, rebuild after one line, check after one line, build folder, crates or modules outside the repository | the workspace | the first build |

## Left out, and what must stay open

**Left out:** the node agent and the node protocol; a controller runtime, due times and decision budgets (one function is ported and nothing invokes it); observed objects; policy (approvals exist in their smallest form, an `approval` object under a decision entry, because three cases need them); the fair write queue and write budgets; admission against proposals not yet applied; kind migrations and a kind change's switch; a table per kind revision and SQL reads; history partitions and retention; a window on stored request results; a restore and a second recovery generation; finalize beyond the entry's shape; rolling upgrades; the rule for a member that lost entries; a log-only member; the gate for long readers; sign-in, secrets, backups, the gateway, the scheduler.

**Not closed off, and how:**

- **The node protocol.** Nothing in the store or the core assumes who proposes: a node's session and its reports enter as decisions through the same admission, and `Reader::changed` is the change feed a controller runtime and a node's assignment will read.
- **More than one tenant tree.** No crate holds a root tenant as a constant: the root is the tenant whose parent is itself in the bootstrap entry, and every read and proof takes a tenant identity. The log names its store, and identities do not carry it.
- **Kind migrations.** Every row names its kind revision, history keeps the revision each row was written under, and values are keyed by field identity, so a migration is an entry of row operations like any other. The 8 MiB cap on a proposal is the store's, named in `TooLarge`.
- **SQL reads.** The state database is behind `ng-sqlstate` alone, so a typed layout or a second database fed by the same entries changes no other crate. The read budget already names its caller.
- **Upgrades.** Each entry names the release that wrote it, the format byte comes first, decoding is strict, and the stamp is there from the first entry.

## Open decisions for the owner

Each has the default the builders proceed on.

1. **The foundation's tables are generic, not one per kind revision.** Default: generic, with ADR 0012's layout built later from the same entries. Overturning it puts kind revisions in the trait and schema changes in the applier.
2. **A database is rebuilt after every unclean stop.** Default: kept from ADR 0009, at the cost of a snapshot copy and a replay at each such start. The alternative trusts SQLite's own recovery and starts in tens of milliseconds, and does not see pages a disk put back.
3. **An entry that fails for a reason outside the named verdicts halts the member.** Default: halt. The Go build records it and runs on.
4. **The store refuses an entry evaluated at a stale read point (`FailedStale`).** Default: built. It is new, and it makes "a new leader never inherits a stale view" a rule of the entry format. Without it that rule rests on admission alone. Its cost: while every proposal carries a base, at most one entry that changes state lands per turn, so the store's grouping gains nothing for writes. Lifting that for decisions (no base, or a base narrower than the whole store) is left open and needs no format change.
5. **Entries are strict JSON behind a format byte and a release.** Default: JSON, as the Go build and readable by `ngstore read`. A binary encoding is smaller and faster and was not measured.
6. **Two snapshots kept and a fall back to the older.** Default: built. The Go build keeps the question open and refuses.
7. **Which controller's function is ported.** Default: the outcomes controller's decision. If it cannot be parted from its reads in a slice, the instances controller's start decision.
8. **Admission stays one proposal at a time.** Default: yes, as the Go build, so the API figures in the table are bound by one sync a turn on both sides.
9. **`openraft` stays at 0.10.2 through this work,** with two fixes merged after it and not released (catch-up after a reconnect, the append timeout's own setting). Default: stay, and floor the timeout in the transport.

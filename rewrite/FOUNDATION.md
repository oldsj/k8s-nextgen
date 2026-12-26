# The foundation's rules

What the store and the typed core hold, and what no later slice may break without changing this page in the same commit. [PLAN.md](PLAN.md) is the platform's plan and says which crates sit on these. This page was the first half of the earlier plan, whose slices are done: what they showed is in [rewrite-store.md](../docs/research/rewrite-store.md), [rewrite-core.md](../docs/research/rewrite-core.md) and [rewrite-measured.md](../docs/research/rewrite-measured.md). A comment in a crate that names a section of "PLAN.md" which is not there means the section of the same name here.

It rests on three spikes ([spike-rust-store.md](../docs/research/spike-rust-store.md), [spike-rust-core.md](../docs/research/spike-rust-core.md), [spike-rust-raft.md](../docs/research/spike-rust-raft.md)) and on ADRs 0001 to 0004, 0008, 0009, 0012, 0020, 0022, 0027 and 0030. The contract is [experiments/conformance](../experiments/conformance/README.md).

- **Every script runs on a Linux machine it is given.** Scripts are bash, refuse a flag they do not know, refuse to run without the binaries they are given by name, end a step that does not return with a failure, compare named figures and never a word in a page, and end in one line that says PASS or FAIL. Binaries refuse unknown flags too.
- **A break is a patch, made by hand and put back,** and never a Cargo feature, a flag or an environment variable. A pause point (the process waits at a named point so a script can kill it there) takes no guard out, and is a feature of `ng-member` that `ngstore` alone turns on. What only a test build has is a Cargo feature, off in every default build, and `ngd` and `ngstore` print the ones they were built with at start.
- **The gate runs at every hand-back:** `rewrite/gate.sh`, with the slice's own scripts. CI runs the rest before a merge, and what is long once a day. `rewrite/check-all.sh` is all that needs no node: `gate.sh` (build with `--locked`, Clippy with the denied lints, `checks/deps.sh`, `checks/jobs.py`, `cargo deny`, `checks/compile.sh`, `cargo test`), then `scripts/tls.sh` against `ngd` as it ships, then the contract cases against a test build of it with a plain listener, in memory, on disk, and with a kill before every write.

## The crates

A Cargo workspace, edition 2024, `Cargo.lock` committed, the toolchain pinned in `rust-toolchain.toml`. Build output goes to a folder outside the tree, named by `CARGO_TARGET_DIR`. Every crate has `#![forbid(unsafe_code)]` but `ng-seglog` and `ng-sqlstate`, which may need one system call each and say why.

| Crate | Owns | Workspace crates it may depend on |
|---|---|---|
| `ng-model` | Plain data both sides share: identities, indexes, the proposal, row operations, references, verdicts, and what kind of place an IP address is. No I/O, no traits. | none |
| `ng-storeapi` | The `Store` and `Reader` traits and their errors. | `ng-model` |
| `ng-seglog` | The log's files: groups, records, checksums, the chain, segments, the floor, the torn-tail rule, `verify`. | none |
| `ng-sqlstate` | The state machine on SQLite: tables, the applier and its verdicts, readers, checkpoints, snapshot files, the start rules for the database. The only crate that names `rusqlite`. | `ng-model`, `ng-storeapi` |
| `ng-member` | One store member: the only crate that names `openraft`. Adapts `ng-seglog` and `ng-sqlstate` to it, the network, membership, timeouts, and implements `Store`. | `ng-model`, `ng-storeapi`, `ng-seglog`, `ng-sqlstate` |
| `ng-storebin` | The binary `ngstore`: a member served over HTTP for the fault scripts and the measurements, with `verify`, `chain`, `read` and `rebuild` commands on files. | `ng-model`, `ng-storeapi`, `ng-member` |
| `ng-memstore` | `Store` in memory, with the same verdicts. The core's first store and a test double after. | `ng-model`, `ng-storeapi` |
| `ng-storecheck` | The store's invariants as about ten checks generic over `Store`. `ng-member`'s tests call it against the real store. | `ng-model`, `ng-storeapi` |
| `ng-kinds` | The type tree, the value tree, their walkers, the check of a kind object, the seed, and the encoding of a value to `Raw`. | `ng-model` |
| `ng-authz` | Actors, tokens, grants, the read proof, and every read a request may make of a tenant. | `ng-model`, `ng-storeapi`, `ng-kinds` |
| `ng-admission` | The admission turn: evaluate a changeset or a decision into a proposal, plan as the same with no commit, references, deletion, request IDs, the canonical diff. | `ng-model`, `ng-storeapi`, `ng-kinds`, `ng-authz`, and `ng-decide` for what a plan says of a set of volumes |
| `ng-api` | The HTTP routes of the conformance cases. | `ng-model`, `ng-kinds`, `ng-authz`, `ng-admission` |
| `ng-decide` | Controllers' functions. `#![no_std]`, no dependencies. | nothing |
| `ng-server` | The binary `ngd`: opens a store, hands it to `ng-authz` and `ng-admission`, serves `ng-api`. Wiring only. | every crate above but `ng-storebin`, `ng-seglog` and `ng-sqlstate` |

[PLAN.md](PLAN.md) adds crates and widens four rows: `ng-control` may depend on `ng-storeapi`, and `ng-api` and `ng-server` on the new control-plane crates. `checks/deps.sh` holds the whole table and fails on any other edge. A crate may use any external crate declared in the root `[workspace.dependencies]`, within the bans of both pages; adding one is a request in a hand-back that says why. `ng-storecheck` may also be a test dependency of `ng-member` and `ng-memstore`.

The boundaries are the ones a compiler can hold:

- **A controller's function cannot write, reach the store or read the clock.** `ng-decide` takes its view by shared reference, has no dependency and no standard library. `checks/deps.sh` also fails on `static`, `unsafe` and any `extern crate` but `alloc` in its source, the holes the spike named. A reference cast to an address stays a matter for review.
- **A read of a tenant cannot be reached without a proof.** Only `ng-authz` makes a `ReadProof` (private fields, no `Clone`, `Default` or `Deserialize`, borrowed from the actor it was checked for), and it never leaves the crate: a route gives the bearer token and names the read (`Reads::read`), and the token is checked against the server's credentials, the one `Auth` that admission enrols, never against an actor a caller made. Of the crates above the store, only `ng-authz`, `ng-admission` and `ng-control` depend on `ng-storeapi`. `ng-api` does not, so a handler cannot name an unscoped read, and no public item of `ng-authz`, `ng-admission` or `ng-control` returns a `Reader` or carries a store type parameter. Admission needs unscoped reads (a referrer in another tenant, a waiting reference); it asks `ng-authz` for a proof before it names another tenant's object in an answer. Tenant ancestry is resolved once for a request, at its read point, into the proof.
- **A type construct cannot be missed by a walker.** `Type` and `Value` are closed enums in `ng-kinds`; `clippy::wildcard_enum_match_arm` is denied in the whole workspace, since Clippy cannot limit it to named enums. A match on a foreign enum that must keep a `_` arm takes a local allow with its reason, and the gate prints how many there are.
- **`openraft` and `rusqlite` are each named by one crate.** `checks/deps.sh` reads `cargo metadata` and fails on any other, on a dependency of `ng-decide`, on `ng-seglog` naming `tokio`, and on `ng-api` depending on a store crate.

## The contract between the store and the core

The store never decodes a field value and knows no kind: a kind is an object like any other (ADR 0001).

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
pub struct Request { pub actor: Id, pub id: Id, pub content: Hash, pub reply: Vec<u8> }
pub enum Body {
    Bootstrap { cluster_version: u32 },
    Changeset { id: Id, agent: Option<Id>, diff: Hash, changes: u32 },
    // reads: what it was decided from; declared: the revision of its controller's declaration
    Decision { id: Id, target: Option<Id>, reason: String, read_at: Index, reads: Vec<Read>, declared: u64 },
    Finalize { from: u32, to: u32 },
}
pub struct Read { pub id: Id, pub rev: u64 }   // rev 0: it was not there
pub struct Proposal {
    pub base: Option<Index>,  // the read point's `change` it was evaluated at; None only for the bootstrap and the store's tools
    pub generation: Gen, pub tenant: Id, pub actor: Id,   // the tenant is the one charged
    pub body: Body, pub request: Option<Request>,
    pub rows: Vec<RowOp>, pub refs: Vec<RefSet>,   // an insert also resolves the references that wait for its name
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
pub struct Point { pub index: Index, pub generation: Gen, pub change: Index, pub time: i64, pub running: i64, pub cluster_version: u32 }  // change: the last entry Applied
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
    /// Logs, replicates and applies one proposal. Returns after the apply. `TooLarge` and `NotLeader`: it was not logged. After any other error it may still commit.
    fn commit(&self, p: Proposal) -> impl Future<Output = Result<Committed, StoreError>> + Send;
    /// The store now: waits on the leadership check, then on the apply of everything committed before it.
    fn read_latest(&self, b: Budget) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The store as of an index this member has applied. No leadership check: the answer names its read point.
    fn read_at(&self, at: Index, b: Budget) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The commit time and running time the next entry would get. Admission takes identities' time bits here.
    fn now(&self) -> (i64, i64);
    /// The term this member leads in, in which no other member ever leads and this one in no other process. `NotLeader` when it does not lead. Asked after `read_latest`.
    fn term(&self) -> Result<u64, StoreError>;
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
    fn refs_to(&self, target: Id, page: Page) -> Result<Paged<RefRow>, ReadError>;      // by obligation, holder, field and position
    fn waiting(&self, tenant: Id, kind: Id, name: &str, page: Page) -> Result<Paged<RefRow>, ReadError>;  // for a name no object has taken, in the same order
    fn request(&self, actor: Id, id: Id) -> Result<Option<RequestRow>, ReadError>;
    fn entry(&self, at: Index) -> Result<Option<EntryRow>, ReadError>;
    fn count(&self, tenant: Id, changesets_only: bool) -> Result<u64, ReadError>;      // entries Applied for a tenant
    fn index_at(&self, time: i64) -> Result<Option<Index>, ReadError>;                 // the last entry at or before a commit time
    fn changed(&self, after: Index, limit: u32) -> Result<Changes, ReadError>;         // All or Part, in commit order, whole entries; Reset when not held
    fn digest(&self) -> Result<Hash, ReadError>;                                       // objects, references and requests, in identity order
}
```

The store writes entries of its own that carry no proposal: the membership at `init`, and a blank entry each time a leader starts. Each takes an index, and a reader sees no entry there. So index 1 need not hold an entry, a read point's index may be one of the store's own, and nothing above the store may count on indexes being dense.

Besides the trait, a member is opened with `async Member::open(dir, config) -> Result<Member, StartRefusal>`, with no `openraft` type in its signature. `ng-storecheck` holds the store's invariants for both stores, and a check either store fails is fixed in that store, not in the check.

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
- **A snapshot and the cut behind it.** A snapshot is a file `snap/INDEX-TERM.db` with `INDEX-TERM.sum` (its size and SHA-256), written, synced and renamed, the folder synced. Its index, term, membership and chain are rows inside it. Two are kept, and until an upgrade's finalize what the release before starts from is kept beside them ("Snapshots", below). The cut is the `floor` record. A segment leaves `log/` only when every entry in it is at or below the floor, the older kept snapshot and the one kept for a rollback; it moves to `log/history/`, which is capped by size (1 GiB), oldest removed first, and is read by `verify` and never by a start. A sync that fails once a segment has moved ends the writer, as a failed write or sync of the log does, and the member halts; the next start reads the log as it is.
- **At start,** reading only: a group that fails its checksum or runs past the end of the file is a torn tail when it is in the last segment and no whole group follows it, searched byte by byte to the file's end, and is cut, its bytes first kept in a file beside the segments (`SEQ-OFFSET-CHECKSUM.torn`, the newest 8, at most 128 MiB together; a start that cannot write it says so and goes on); anywhere else it is damage and the start is refused, naming the segment and offset. So is a broken chain, a missing segment, and a log that ends below any of its marks: the clean-stop marker's applied index, the applied index in the database's main file read without its write-ahead log, the log's own commit record, and the newest snapshot's index (as first built, taken from the name of any snapshot file, whole or not; since the independent check, only from a snapshot that passed its test, and with a fifth mark, the head: see "The store's rules after its independent check"). The second is what catches a lost last segment after a kill. `--accept-log-loss`, which would start anyway and name what it dropped, is not built: no code names the flag.

## The entry, and who evaluates

**The leader evaluates once and every member applies rows.** That carries over from the Go build (ADR 0009, ADR 0020): members never run a changeset again, so two releases cannot compute two answers from one log. An entry holds the proposal above: who and for which tenant, the body (a changeset's identity and canonical diff hash, a decision's target and reason), the request, the row operations with every changed field's new and old value keyed by field identity, the reference sets, the recovery generation, and the commit time and running time the leader's store stamps (never decreasing; the applier halts if either goes back).

**The applier checks only what it can decide from rows it reads in the entry's own transaction,** in this order, and the verdict is the same on every member:

1. The request's actor and ID are stored with the same content: `Replayed`, nothing written, the stored reply returned. With other content: `FailedRequest`.
2. `base` is set and is not the index of the last entry that changed state: `FailedStale`. This is admission in commit order held by the store (ADR 0027): an entry evaluated before its leader had applied its whole log, or beside an entry whose fate was unknown, cannot apply. Blank, membership, failed and replayed entries do not move that index.
3. A row's previous revision does not match (`FailedPrev`), its identity exists (`FailedIdentity`), its live name is taken (`FailedName`), or a tombstone's object is still the target of a dependency reference (`FailedHeld`).

The rows are applied in the entry's order, and what still refers to a tombstone's object is looked at after the last of them. So an entry can end an object and begin another of its name: the tombstone first, then the insert, with the references moved in the same entry. A changeset does that with the op `replace` beside `put` and `delete` (ADR 0008). Storecheck holds both stores to it.

A failed entry is rolled back to its savepoint and recorded. **Any other error halts the member, naming the entry.** The Go build records it as a fourth verdict and runs on; halting is chosen here because the state may otherwise differ from what the leader meant with nothing to show it.

**Request IDs make a retry safe** this way. Admission looks the ID up in its turn: the same content returns the stored reply and writes nothing; other content is refused (P0701); otherwise the entry carries the request, and the applier stores it with the reply in the entry's transaction. A rejection is not stored. A commit that passes its timeout answers `Unknown`; the client retries under the same ID and gets the stored reply if the entry landed, or a fresh evaluation if it did not, and rule 2 fails whichever of the two entries lands second. No process exit is needed to settle it. Results are kept without a window.

**Admission takes one proposal at a time,** after the one before it applied, from a `read_latest`. That is the Go build's rule and its ceiling: one sync per turn. The store groups whatever is waiting, so decisions and many writers can be grouped later without a format change; an admission that evaluates against accepted proposals not yet applied is left out.

## The state machine on SQLite

**The layout is generic for the foundation:** fields are one encoded column, not a table per kind revision with typed columns as ADR 0012 lays out. Reason: the store then knows no kind, the trait above stays small, and no entry changes the database's schema. Cost: no SQL over typed columns, and the measurements are not like for like on reads. Not closed off: every row names its kind revision and every value is keyed by field identity, so a typed layout can be built from the same entries.

- `meta`: one row each for the store id, format, applied index and term, the last entry Applied, the chain at the applied index, the membership, the commit time and running time, the cluster version, and the stamp (release and index).
- `objects`: the current revision of every live and retiring object, by identity; a unique index on tenant, kind and name where live, and one with the identity for a turn's lists. `history`: every revision, with the index it was written at and the index it was replaced at, so a read as of an index is a range test; tombstones stay. Indexes by identity and by tenant, kind and name.
- `refs`: current references by holder, field and position, indexed by target and by waiting name. `ref_history`: a row at each change, indexed by holder and by target, so "what referred to this then" is a read.
- `resolved`: a row for each insert that references waited for: its tenant, kind and name, its index, its object, and the index of the name's row before. A reference written waiting stays as it was written. It reads as resolved to the first object that took its name since, at any read point from that index on. The insert writes this one row after two index searches, so other tenants' references cost the applier nothing by their number, and a replay or a snapshot carries the same row. The hold (`FailedHeld`) and `refs_to` count these references by the row's range of indexes.
- `requests`: by actor and ID: content hash, index, reply. `entries`: one row per normal entry: index, times, tenant, actor, body, bytes, verdict. It serves commit time to index, a tenant's counts and usage, and the failed entries.

**One transaction for a group.** The applier thread takes every committed entry `openraft` hands it, opens one `BEGIN IMMEDIATE`, applies each under a savepoint, writes `meta` once, commits, then answers. The applier's connection is the only writer. WAL mode, `synchronous=NORMAL`, never `OFF`.

**Checkpoints stay off the commit** as the Go build measured: SQLite's automatic checkpoint is off; a thread on its own connection runs a passive checkpoint each time the write-ahead log has grown 1 MiB and then syncs the database file itself, because SQLite syncs it only after a whole copy; past 16 MiB the applier checkpoints after its commit, and past 48 MiB it waits, which keeps the log within 64 MiB while neither a reader nor a snapshot's copy holds it, and within 256 MiB beside one: past 192 MiB tenants' readers are ended, and none opens until the log is copied, and past 240 MiB the system's too. The other figures are the Go build's and are not tuned here.

**A turn reads the current rows.** At the newest index a list, an object's references and its referrers come from `objects` and `refs`, so revisions long replaced cost a turn nothing. Each page is found by an index search on its position. A read as of an earlier index uses the history tables, and sorts an object's referrers for each page.

**Readers** are four connections for the system and four for tenants, which are what people's and agents' reads use, read-only, small page caches and a memory map. A reader past its budget is rolled back by the store and every later call returns `Expired`, so no reader holds the write-ahead log without bound. A wait for a reader fails after 1.5 s with `Busy`. One read at a time is a rule and not a type.

**Snapshots.** `VACUUM INTO` on a second connection, every 10,000 entries, with 1,000 entries kept behind the floor. The copy reads the whole database from one point, so the write-ahead log cannot restart until it ends. An install writes the received file into `snap/` as above first, then the floor record, then replaces the database. A kill at any point is finished by the next start, which makes the log's floor match the newest whole snapshot when the log ends below it.

**The way back from an upgrade.** While the store's cluster version is below the running release, the newest snapshot the cluster version's release can start from is kept beside the two newest, judged by the same rule for a stamp, and the log is not cut above it. When there is none and the log starts at 0, the log is not cut at all. A later release's snapshot is never taken as good by the release before, since nothing shows that one release may trust the pages another's applier wrote. The first snapshot after the finalize drops what was kept. The cost until then is one more copy of the database and every log segment since, about 1.1 KB a write, and each start reads all of that log. The member's status names what is kept and its bytes (`rollback_from`, `rollback_bytes`).

**The start rules of ADR 0009.** The start decides from a read-only pass, before it writes anything, and a refused start has written nothing.

| Rule | Here | How |
|---|---|---|
| The database is trusted only after a clean stop it can verify | Kept | The marker (size, SHA-256, applied index and term) is written at a clean stop and removed before the database opens for writing. After any other stop the database is rebuilt from the newest whole snapshot plus the log, by `ng-sqlstate` and `ng-seglog` alone, and old pages are not read. The store itself replays entries at or below the floor, which a snapshot covers; Raft applies the rest as they commit. |
| The stamp: this release's applier applied the last entry | Kept | Written in every apply transaction, tested at start; a snapshot carries it. Each entry names the store's cluster version when it was written, not the writer's release, so the release before can read it until the finalize. A stamp is judged by its own file: its index is the applied index; at this release's cluster version it is this release's; at an earlier one, any release from that version up to this one. |
| Only a torn tail is cut | Kept, restated on groups | See the log format. |
| The log is kept and chained | Kept, simpler | The chain as above; history by size only, no age rule, no separate retention record (the base record does that job). |
| A damaged newest snapshot refuses the start | Replaced | Two snapshots are kept and the log reaches back to the older, so the start falls back to it and sets the damaged one aside. Reason: the rebuild after every unclean stop makes one bad file fatal on one member. With both damaged, and a log that starts above index 0, the start is still refused and writes nothing. |
| A later release's store is refused | Kept | A finalize or bootstrap above the release halts the applier with P0506, and nothing of its transaction is applied. A start is refused with P0506, and writes nothing, when the database, a whole snapshot or the log's last write is at a later cluster version. |
| A release that cannot bring the store forward is refused | Kept, stricter | When the log's last entry or the database's main file names a cluster version below this release, `ngd` rebuilds the store into a folder of its own in `TMPDIR` and judges its seed on that copy before it opens the member. A refusal leaves every byte of the store's folder; the Go build had by then removed the clean-stop marker and written an election entry. It costs one rebuild from the log, and the room for one more database, at the first start of a release. A store at this release that another build of it made (P0507) is judged only after the member is open: it writes what any start writes, and no entry of a seed. |
| One member on a folder | Kept | The start locks the folder itself before it reads anything, so a refused second start writes nothing. The kernel drops the lock with the process. |
| An entry that fails for any other reason is recorded | Replaced | The member halts (above). |
| A member that lost entries does not vote until caught up | Not built | A design note in ADR 0009 that waits on a model. See PLAN.md, M3. |

### The store's rules after its independent check

An independent check of the store with one member found that the rules above, as first built, let damage through. What changed, and now holds:

- **Checkpoints.** The checkpointer's connection reads the database once at start: SQLite answers a checkpoint on a connection that never read with nothing to do, and the first build of this store took that answer for done, so no frame was ever copied. An answer of -1 is an error, never done. The applier's rules are the first build's: past 16 MiB of log since its last restart, with at most 1 MiB left to copy, the applier copies the rest on its own connection so that its next write restarts the log; past 48 MiB it waits for the checkpointer's step and copies. The rule is tested after a commit, so the log ends one group above the line, and the line stands 16 MiB below the bound: under load it ends at 48.5 to 50.8 MiB. The checkpointer runs a step at each MiB not copied and at least once a second while any frame is not copied. A replay copies past 16 MiB of log after each group. An open read point keeps the log from restarting, so beside a reader or a snapshot's copy it grows by what is written: 87.9 MiB beside a copy of 63 MiB, at 64 clients. Past 240 MiB, which with one group stays within 256 MiB, the applier waits for a copy to end and then ends every open reader. An ended reader answers `Expired`: a long read under heavy writes starts again at a newer point. A copy is waited for and not ended, since a store whose copies never finish never cuts its log: with a large database and heavy writes, writes stop until the copy ends, and the member's log says for how long. Both bounds assume a group of at most 16 MiB of frames. A program that opens the database on its own is not bounded.
- **The clean stop and readers.** Open readers have 5 s and are then ended. A reader outside the process still fails the stop: it returns an error and leaves no marker, and the next start rebuilds.
- **The checkpoint check.** The fault script samples the log and the main file under load and fails when the log passes its bound beside an empty main file.
- **The head.** A file `log/head` names the first and the last segment the log folder must hold, with the store's identity and a CRC-32C. It is written to another name, synced, renamed, and its folder synced: at create, at each roll after the new segment is made and before it takes a write, and at each cut after the floor record is synced and before any segment moves. A segment the head names and the folder lacks refuses the start. This is what catches a lost last segment after a kill, and a first live segment removed after a cut. It costs two syncs at each roll and each cut.
- **The marks a log must reach are five:** the four above and the head. The newest snapshot's index counts only from a snapshot that passed its test, not from a file's name; a snapshot that fails is set aside before the snapshots are counted, so a stray file no longer decides which are kept or how far the log is cut. A trusted database below the log's first entry or below the newest good snapshot is rebuilt from that snapshot, not refused.
- **A start has two phases.** Everything that can refuse runs before the first write: the log's read pass and its head, the evidence, the database's test, each snapshot's test, and the release of the log's last normal entry. A refused start has written nothing and exits 3. What fails after the store is accepted is not a refusal: it says what the start had changed, and exits 1 when the applier halted and 4 otherwise. Committed entries are applied before `openraft` starts, so an entry the applier cannot take halts the start before anything new is written.
- **The marker finds damage, not forgery.** It has no key, so a marker rewritten to match a damaged database is believed. The same holds for a whole log folder, head included, put back from an older copy.
- **Left open:** the digest covers objects, references, what resolved them and requests, not the entries table; a store-only figure beside it is proposed and not built.

### The store's rules with three members

Three members run under faults on one machine added these rules. Each came from a run that failed without it.

- **Every member of one store is started with the store's identity.** `ngstore run --raft ADDR --store HEX`; `--init ID=ADDR,...` makes the store with those voters. Each message between members names the store, and a member answers a message for another store with an error and does nothing else. A member whose log belongs to another store is refused at start, with nothing written.
- **The install order, in three steps, and the reset.** A snapshot sent by the leader is first written into the snapshot folder with its sum, synced and tested. Then the floor: when the log holds the snapshot's entry, an ordinary purge; when it does not, the log starts again in a new segment whose base names the snapshot's entry as both the entry before it and the floor, the head is written naming that segment alone, and the older segments move to history. Then every table is replaced in one transaction, so a reader sees the old state or the new. The loader reads a later segment that starts above the log's end as that new start only when its base names the floor so; any other segment past the end is damage, as before. A failure at any step halts the member.
- **A received snapshot carries a mark until the install is whole.** The file `INDEX-TERM.received` is written and synced before the snapshot's sum, and removed once the database is replaced. The install writes in order: the received snapshot, the floor, the database. A start that finds a marked snapshot above the log's reach (its last entry, or a reset floor) removes it as an install that stopped before its floor and does not count it as evidence of how far the log reached; at or below the log's reach it is used as any other. A snapshot the member makes meanwhile leaves the received one in place. Without the mark a follower killed between the file and the floor was refused at every start after. The mark finds a stopped install, not forgery: a planted mark would hide a log that lost its tail. `fault-three.sh` step 4b kills a follower at each of the three points; its break writes the floor after the replace and a start is then refused.
- **A leader stamps after every entry its log holds.** The log store keeps the newest stamp it has taken, on append, on apply and on install, and a leader raises its clock to it before it stamps. Without this a member that started while another led stamped behind it once it led, and every member halted on a stamp that went back, at an entry already committed: a store that could not start again without repair.
- **The applier answers every responder,** a blank or membership entry included. The library takes a responder dropped without an answer as a stopped member, and a membership change failed.
- **A voter that lost its log is not caught up under its old id.** `openraft` 0.10.2 keeps what the leader knew that member held and does not send older entries again unless `allow_log_reversion` is set, which adds no safety check: with three voters, a voter that lost its log and votes again can lose a committed entry. The setting stays off. The member applies nothing and says so in its status and log after 3 s; the way back is a replace under a new id (a learner added, the voters replaced). A build with debug assertions would panic the leader at this point; the binaries are release builds.
- **Reads through the check.** `GET /latest` answers only after the member has confirmed it still leads; a member that does not lead answers 421, naming the leader and the address the members reach it at.
- **Written, never run:** `fault-three.sh --hosts A,B,C`, the same steps on three machines over ssh, for PLAN.md's M3.
- **Left open:** a start refuses a store more than one release behind (P0527, ADR 0020), read from its database, its snapshots and its log's last entry; with one release so far, only a unit test and admission's own check have met it. A follower one release behind refuses a snapshot a later release stamped before the finalize, so it cannot catch up through one (by reading; M3). A member that installs a snapshot the later release made, before the finalize, has nothing the release before can start from: its log begins above any older snapshot. Its status then names no `rollback_from`, and going back means a new member (by reading; M3).

## openraft

- **Pinned** to `=0.10.2` in the workspace, with `rusqlite` at `=0.44.0` (`bundled`). An upgrade is a slice of its own that reads the upgrade notes and reruns both fault scripts.
- **Set, not inherited.** `enable_pre_vote: Some(true)`. Heartbeat 100 ms, election timeout 300 to 600 ms, written out. The leader id of the standard Raft form (`leader_id_std`), so a vote is a term and a node. `SnapshotPolicy::LogsSinceLast(10_000)` and `max_in_snapshot_log_to_keep: 1_000`. `install_snapshot_timeout` written out. The transport floors the append timeout at 200 ms, since 0.10.2 ties it to the heartbeat. A unit test in `ng-member` fails if any of these reads back otherwise.
- **A timeout on every write.** `commit` wraps `client_write` in a timeout (5 s by default) and answers `Unknown` past it; `client_write` alone waits until a cut heals.
- **Reads through the check.** `read_latest` calls `ensure_linearizable(ReadPolicy::ReadIndex)` and waits for the apply; a cut-off leader gets no quorum and the read fails `NotLeader`. `LeaseRead` is not used, because it rests on bounded clock drift. The member never answers "am I the leader" from the metrics, which say `Leader` through a whole cut.
- **Wrapped.** `ng-member` is the only crate that names `openraft`. Its public types are its own: `Member`, `MemberConfig`, `StartRefusal`, `MemberStatus`, and `init`, `add_learner`, `replace_voters` and `snapshot_now` taking node ids and addresses. What is stored is in this page's encodings. Messages between members use `openraft`'s serde forms as JSON for now: every member runs one binary, and M3 replaces them with a protocol of our own that has a version, over TLS.

## What stays open, and how

- **The node protocol.** Nothing in the store or the core assumes who proposes: a node's session and its reports enter as decisions through the same admission, and `Reader::changed` is the change feed a controller runtime and a node's assignment will read.
- **More than one tenant tree.** No crate holds a root tenant as a constant: the root is the tenant whose parent is itself in the bootstrap entry, and every read and proof takes a tenant identity. The log names its store, and identities do not carry it.
- **Kind migrations.** Every row names its kind revision, history keeps the revision each row was written under, and values are keyed by field identity, so a migration is an entry of row operations like any other. The 8 MiB cap on a proposal is the store's, named in `TooLarge`, which admission answers as P0603. It and an entry's `bytes` count a reference's target at one size, resolved or not (`ng_sqlstate::payload::counted`): a writer reads their own usage, and may not learn from it whether a name outside their tenant is there.
- **SQL reads.** The state database is behind `ng-sqlstate` alone, so a typed layout or a second database fed by the same entries changes no other crate. The read budget already names its caller.
- **Upgrades.** Each entry names the store's cluster version when it was written, the format byte comes first, decoding is strict, and the stamp is there from the first entry.

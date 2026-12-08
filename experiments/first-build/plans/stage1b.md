# Stage 1b: the store, kinds and changesets

> **Where the code is.** Under `experiments/first-build/`, beside stage 1a. Paths below (`cmd/`, `internal/`, `scripts/`, `examples/`) are relative to that folder.

- **Status:** Plan for implementers. The owner confirms the decisions at the end and may overturn the assumed choices.
- **Scope:** The rest of [build-plan.md](../../../docs/build-plan.md) stage 1, on top of stage 1a: everything under "Builds", until the stage's script runs its nine "Done when" steps and a tenth step for a runaway writer. Slice 1 first ports the sizing study's checkpoint shape into `member`.
- **Verified against:**
  - `modernc.org/sqlite` v1.64.0 (SQLite 3.54.1), the driver's current documentation (Context7):
    - `_txlock=immediate` makes every write transaction `BEGIN IMMEDIATE`. A read-only `BeginTx` issues a plain `BEGIN`, so the snapshot starts at the first read.
    - Cancelling a statement's context interrupts it and returns `ctx.Err()`.
    - An interrupted connection is discarded by `database/sql`, and its replacement parses the whole schema again.
  - SQLite's documentation:
    - Every `wal_checkpoint` mode takes the checkpoint lock, `NOOP` included. If another connection holds it, the call returns busy at once.
    - `PASSIVE` syncs the database file only when it copies every frame.
    - After a complete checkpoint, the next writer restarts the log if no reader is using it.
    - The wal-index header has `mxFrame` at byte 16 and `nBackfill` at byte 96, in the host's byte order. That page's prose gives 128 for `nBackfill`, but its own table, and the sizing spike that read it, give 96. Byte 128 is `nBackfillAttempted`.
  - Go 1.26:
    - `(*os.File).Sync` is `F_FULLFSYNC` on darwin (`internal/poll/fd_fsync_darwin.go`), which matches the store's `fullfsync=1`.
    - `binary.NativeEndian` exists.
  - `etcd-io/raft` v3.7.0: this stage uses no Raft API beyond stage 1a's.

## What it is and is not

**What it is:**
- A control-plane server with an HTTP API and a command-line tool, built as one binary.
- People and agents plan and apply changesets of declared objects in tenants. Each changeset passes every check before it is proposed, one proposal at a time.
- Each applied changeset commits through the log as row-level results. Its outcomes are opened in the same entry.

**What it is not:**
- It has no controllers, nodes or decisions other than opened outcomes. Outcomes stay `progressing` until stage 2's controller moves them.
- It does not change an existing kind. Creating kinds is built. Every change to an existing kind is refused, the ones the release reads with their own reason. Kind changes come in stage 3.
- It has no tenant queries.

**ADR sentences this code tests.**
- ADR 0001: "the leader refuses a changeset that changes any of them"; the three scenarios (a field the server reads, a decision kind, the kind that describes kinds).
- ADR 0004: "A put or delete by any actor other than the object's writer is rejected, for every object, kinds included".
- ADR 0008: identities "never change"; references "may be unresolved when created"; "Dependency ... cannot be deleted while the reference remains"; "Deletion is a retirement".
- ADR 0009: "row-level results, never SQL statements"; "A committed entry always applies"; checkpoint work off the commit.
- ADR 0011: the constructs the workload kind uses.
- ADR 0012: "a fixed set of system columns"; "Schema objects per database file have a budget, enforced at admission".
- ADR 0022: "an authorization hook (with a single admin role behind it) ... and a simple fair write queue".
- ADR 0027: request IDs (checked against stored results and in-flight proposals, reply after commit, stored in the same commit, same ID with other content refused, a rejection not stored); an approval bound to the canonical diff.

## Package layout

| Package | What it holds |
|---|---|
| `internal/crashpoint` | Stage 1a's package. Adds `Arm`, for arming a point at run time. |
| `internal/store/raftlog` | Stage 1a's package, unchanged. |
| `internal/store/member` | Stage 1a's package. Slice 1 changes the checkpoint policy. Slice 3 adds a reader pool and a halt error. |
| `internal/store/internal/sqlite` | Stage 1a's package. Adds `OpenReader`. The only importer of `modernc.org/sqlite`. |
| `internal/rev` | Revisions and log indexes, both carrying the recovery generation. |
| `internal/ident` | Identities: their format, generation and text form. |
| `internal/kinds` | The type system: values, field identities, the kind that describes kinds as compiled code, the seed, and the release's list of reads. Imports no SQL. |
| `internal/entry` | The log entry payload: encode, decode and the canonical diff. Imports no SQL. |
| `internal/store` | The narrow store interface, the applier, generated SQL, the bootstrap, subscriptions, history and as-of reads. The only importer of `member` and `sqlite` (except `cmd/kvmember`). |
| `internal/authz` | Principals, bearer tokens, the authorization hook and the admin role. |
| `internal/fairq` | The fair write queue, which is also what makes admission one at a time. |
| `internal/admission` | Plan, apply, approve, request IDs, every check, and building entries. |
| `internal/api` | The HTTP server and its client, sharing one set of wire types. |
| `internal/cli` | The command-line tool's commands. |
| `cmd/nextgen` | The one binary: `server`, the client commands, `token`, `test` and `debug`. |
| `cmd/kvmember` | Stage 1a's test binary. It is kept until the owner says otherwise. |
| `scripts/stage1.sh`, `examples/stage1/` | The demonstration and its changesets. |

`internal/store/member` is importable by the whole module, because of where its `internal` sits. A build check in `scripts/stage1.sh` step 1 enforces the boundary instead: only `internal/store/...` and `cmd/kvmember` may depend on `member`, `internal/store/internal/sqlite` or `modernc.org/sqlite` (`go list -deps`, run only when the script builds).

## Exported interfaces

### `internal/rev`: the recovery generation (assumed choice 1, in one place)

```go
type Gen uint32 // recovery generation; 1 from the first entry. No restore exists yet, so nothing starts 2.

// Revision is one immutable version of one object: the generation it was written in, and a counter per object.
type Revision struct{ Gen Gen; N uint64 }

// Index is a log position: a commit point, a read point or a subscription cursor.
type Index struct{ Gen Gen; I uint64 }

func (a Revision) Compare(b Revision) int // by Gen, then N
func (a Index) Compare(b Index) int
func (r Revision) String() string         // "1.7"; the tool prints "rev 7" while Gen is 1
func (x Index) String() string            // "1.42"
func ParseRevision(s string) (Revision, error)
func ParseIndex(s string) (Index, error)
```

Every revision, log index and cursor in tables, entries and the wire is one of these two types. Nothing compares raw counters.

### `internal/ident`: identities

```go
type ID [16]byte // RFC 9562 version 7 layout: 48-bit Unix milliseconds, version, variant, 74 random bits

func New() ID                         // leader's clock + crypto/rand; no counter, no monotonic guarantee
func Parse(s string) (ID, error)      // the hyphenated 36-character form
func (id ID) String() string
func (id ID) IsZero() bool
func (id ID) Time() time.Time         // what the identity reveals
```

The same format names objects, kind revisions, tenants, changesets, approvals and request IDs. The client makes request IDs (`nextgen id`).

### `internal/kinds`: the type system

```go
type FieldID uint32 // assumed choice 2: a field's identity, never reused within its kind

// Value is one field's value as stored and replicated. Assumed choice 4: a list or a map is one Value,
// replaced whole; there is no element-change form.
type Value struct {
	Absent bool
	Int    *int64          // int, bool (0/1), quantity in its base unit (bytes, milliseconds)
	Str    *string         // string, enum, single reference (the target's name)
	JSON   json.RawMessage // list or map, canonical JSON
}

type Type struct {
	Base   string   // "string" | "int" | "bool" | "enum" | "quantity" | "ref" | "list" | "map"
	Unit   string   // quantity: "bytes" | "duration"
	Values []string // enum
	Min, Max *int64 // int, quantity
	MaxLen int      // string
	Ref    string   // ref: the target kind's name, in the same tenant tree
	Elem   *Type    // list and map elements: a scalar or a ref; maps are keyed by name
}

type Field struct {
	ID       FieldID
	Name     string
	Type     Type
	Required bool
	Default  *Value
	Effect   string // "live" | "restart" | "replace"
	Indexed  bool   // decision kinds only; at most one per kind
}

type Class string // "declared" | "decision"

type KindRev struct {
	ID        ident.ID // names the tables
	Kind      ident.ID // the kind object
	Name      string
	Tenant    ident.ID
	N         int // 1 in this stage
	Class     Class
	Converges string // "commit" | "controller": when an object's outcome is converged
	Fields    []Field
	NextField FieldID
}

// CheckKind is the compiled code that checks objects of the kind that describes kinds.
func CheckKind(in json.RawMessage, prev *KindRev) (KindRev, []Rejection) // assigns field identities
// Validate checks one object's fields against its kind revision and fills defaults.
func Validate(kr KindRev, fields map[string]json.RawMessage) (map[FieldID]Value, []Rejection)
func Equal(a, b Value) bool

// Seed builds the bootstrap entry's kinds and objects (assumed choice 5, in one place: seed.go).
func Seed(gen rev.Gen) SeedSet

// Read is one kind and field the release's own code reads, with the code that reads it.
type Read struct{ Kind string; Field FieldID; FieldName, Reader string }
var ReleaseReads []Read // workload image, command, port, calls, lifecycle, isolation, memory, env;
                        // every field of every decision kind; the tenant kind; the kind that describes kinds
type Rejection struct{ Code, Object, Field, Message string }
```

Stage 1 builds the constructs that the seed's kinds use: scalars, quantities with units, enums, lists, maps keyed by name, references, optional fields with defaults, and a change effect per field. The kind that describes kinds already parses records, tagged unions, labels, secrets and CEL constraints. It refuses them with `P0505` ("not built yet"), so adding them later changes no stored kind revision.

### `internal/entry`: the log entry

```go
type Type string // "bootstrap" | "changeset" | "approval"; stage 2 adds "decision"
type Op string   // "insert" | "update" | "retire"

type Entry struct {
	V         int        `json:"v"`   // payload format, 1
	Gen       rev.Gen    `json:"gen"` // the generation the leader admitted under
	Type      Type       `json:"type"`
	Changeset *Changeset `json:"cs,omitempty"`
	Approval  *Approval  `json:"ap,omitempty"`
	Request   *Request   `json:"req,omitempty"`
	KindRevs  []kinds.KindRev `json:"krs,omitempty"` // new kind revisions; the applier generates their tables
	Rows      []Row      `json:"rows,omitempty"`
	Refs      []RefSet   `json:"refs,omitempty"`
	Resolves  []Resolve  `json:"res,omitempty"`
}

type Row struct {
	Op      Op                        `json:"op"`
	KindRev ident.ID                  `json:"kr"`
	ID      ident.ID                  `json:"id"`
	Tenant  ident.ID                  `json:"t"`
	Name    string                    `json:"n"`
	Rev     rev.Revision              `json:"rev"`
	Prev    rev.Revision              `json:"prev,omitempty"` // zero for insert; the apply loop's tripwire
	Writer  string                    `json:"w"`
	Set     map[kinds.FieldID]kinds.Value `json:"set,omitempty"` // insert: every field; update: changed fields
	Old     map[kinds.FieldID]kinds.Value `json:"old,omitempty"` // update: those fields' values before
}

type Obligation int // 1 dependency, 2 belongs to (stage 2); evidence is never a row here

type Ref struct {
	Pos    int      `json:"pos"`   // index in a list or map's key order; 0 for a single reference
	Kind   ident.ID `json:"k"`     // the target's kind
	Tenant ident.ID `json:"t"`
	Name   string   `json:"n"`
	Target ident.ID `json:"to,omitempty"` // zero while unresolved
	Obl    Obligation `json:"o"`
}
type RefSet struct{ From ident.ID; Field kinds.FieldID; Refs []Ref } // replaces every ref of (From, Field)
type Resolve struct{ From ident.ID; Field kinds.FieldID; Pos int; Target ident.ID }

type Changeset struct {
	ID ident.ID; Tenant ident.ID; Writer, Agent string
	RequestID ident.ID; Approval ident.ID; DiffHash [32]byte; Changes int
}
type Request struct {
	Actor string; ID ident.ID; Content [32]byte
	Reply json.RawMessage // built by the leader; the log index is read from the row, never patched in
}
type Approval struct {
	ID ident.ID; Tenant ident.ID; Writer, Agent string
	Input json.RawMessage; Diff json.RawMessage; DiffHash [32]byte; Policies []string
}

func Encode(e *Entry) ([]byte, error)
func Decode(b []byte) (*Entry, error) // unknown V: error; the store halts the member (ADR 0020)
// Canonical returns the canonical diff of e's rows, refs and resolves: what an approval binds to.
func Canonical(e *Entry, names Names) (json.RawMessage, [32]byte, error)
```

### `internal/store`: the narrow interface

No SQLite type, SQL string or `member` type crosses it.

```go
type Store interface {
	// Commit proposes one entry and returns once it applied, with its log index.
	// Failed is set if the apply loop rolled it back, which admission makes unreachable.
	Commit(ctx context.Context, e *entry.Entry) (Committed, error)
	// Read opens a snapshot at the latest applied index. Every call on the View counts against b.
	Read(ctx context.Context, b Budget) (View, error)
	// Subscribe streams changes after from, in log order. ErrCompacted if from is before the log's first entry.
	Subscribe(ctx context.Context, from rev.Index, f Filter) (<-chan Change, error)
	History(ctx context.Context, id ident.ID, b Budget) ([]Object, error) // every revision, oldest first
	AsOf(ctx context.Context, at rev.Index, id ident.ID, b Budget) (Object, error)
	Snapshot(ctx context.Context) (rev.Index, error) // a log snapshot, as stage 1a's
	Status() Status
	Close() error
}

func Open(dir string, o Options) (Store, error)
type Options struct{ Member member.Options; Readers int } // Readers default 4
type Committed struct{ Index rev.Index; Failed string }
type Budget struct{ Rows int; Time time.Duration }       // the Time is also the reader's age cap
var DefaultBudget = Budget{Rows: 10000, Time: 2 * time.Second}
var ErrBudget, ErrCompacted, ErrNotFound, ErrHalted error

type View interface {
	Index() rev.Index
	Tenant(path string) (Tenant, error)                      // "root/demo"
	Kind(tenant ident.ID, name string) (kinds.KindRev, error) // up the tenant tree
	KindRev(id ident.ID) (kinds.KindRev, error)
	Object(tenant, kind ident.ID, name string) (Object, error) // the live object; skips retiring ones
	ObjectByID(id ident.ID) (Object, error)
	List(tenant, kind ident.ID, after string, limit int) ([]Object, error)
	Referrers(target ident.ID) ([]Referrer, error)               // dependency refs that resolve to target
	Waiting(tenant, kind ident.ID, name string) ([]Referrer, error) // unresolved refs to that name
	Request(actor string, id ident.ID) (StoredRequest, bool, error)
	Changesets(tenant ident.ID, after ident.ID, limit int) ([]ChangesetRecord, error)
	Outcomes(changeset ident.ID) ([]Object, error)
	Approval(id ident.ID) (ApprovalRecord, error)
	SchemaObjects() (int, error)
	Close() error
}

type Object struct {
	ID, Tenant, Kind, KindRev ident.ID
	Name      string
	Rev       rev.Revision
	Index     rev.Index // log index that wrote this revision
	Writer    string
	Changeset ident.ID
	State     State // Live | Retiring (stage 2 adds Retired, the tombstone)
	Fields    map[kinds.FieldID]kinds.Value
}
type Change struct{ Index rev.Index; Op entry.Op; Object Object }
type Filter struct{ Kind, Tenant ident.ID } // zero matches all

func SchemaObjectsFor(kr kinds.KindRev) int // what one new kind revision adds: 5
var CrashPoints = []string{"apply-rows"}
```

The store's applier implements `member.Applier`. The view is a read transaction on a reader connection. Its first statement reads `store_meta.applied_index`, which pins the snapshot and gives `Index()`.

### Additions to `internal/store/member`

```go
// Read opens a read-only transaction on the reader pool (query_only, 8 MiB cache).
func (m *Member) Read(ctx context.Context) (*ReadTx, error)
type ReadTx struct{ /* ... */ }
func (r *ReadTx) Applied() uint64
func (r *ReadTx) Query(q string, args ...any) (Rows, error)
func (r *ReadTx) QueryRow(q string, args ...any) Row
func (r *ReadTx) Close() error

// ErrHalt, wrapped in an applier's error, stops the member as an undecodable envelope does, instead of
// recording a failed entry.
var ErrHalt = errors.New("halt")
```

`Options` gains `Readers int`. The checkpoint changes are slice 1's, under "Checkpoints" below.

### `internal/authz`

```go
type Principal struct {
	Person     string // the writer of what the person or their agent writes
	Agent      string // an agent acting for Person; recorded as the actor
	Controller string // stage 2: a controller acting for itself
	Roles      []string
}
// Writer is assumed choice 3, in one place: the person, not the agent.
func (p Principal) Writer() string
// Actor names who sent the request: "owner" or "owner via agent-a". Request IDs are scoped to it.
func (p Principal) Actor() string

type Op string // "read" | "plan" | "apply" | "approve" | "admin"
type Request struct{ Principal Principal; Tenant string; Op Op }
type Authorizer interface{ Authorize(ctx context.Context, r Request) error }
type AdminOnly struct{} // role "admin" may do everything; everyone else is refused with A0101

type Tokens struct{ /* SHA-256 of each token -> Principal */ }
func LoadTokens(path string) (*Tokens, error) // JSON lines {"sha256","person","agent","roles"}; file must be 0600
func (t *Tokens) Principal(bearer string) (Principal, bool)
func AddToken(path string, p Principal) (token string, err error) // used by `nextgen token add`

type Meter interface{ Write(tenant ident.ID, rows, bytes int) } // metering hook; a counter in stage 1
```

### `internal/fairq`

```go
type Key struct{ Tenant ident.ID; Actor string }
type Options struct{ MaxWaiting int } // per actor; default 4
func New(o Options) *Queue
// WaitIn returns when it is k's turn, with k.Tenant placed under its ancestors (identities from the
// root down, the root included). Only one turn is out at a time: the queue is admission's serializer.
// *OverShare at once if k already has MaxWaiting turns waiting. ctx.Err() if ctx ends while waiting:
// the request leaves the queue and is never proposed.
func (q *Queue) WaitIn(ctx context.Context, ancestors []ident.ID, k Key) (*Turn, error)
func (q *Queue) Wait(ctx context.Context, k Key) (*Turn, error) // WaitIn with no ancestors
const Forget = 1 << 16 // turns a node with nothing waiting is remembered, at least
func (t *Turn) End()
type OverShare struct{ Key Key; Waiting int; RetryAfter time.Duration }
func (q *Queue) Stats() Stats // waiting per tenant, turns served, over-share refusals, recent turn times
```

### `internal/admission`

```go
func New(s store.Store, q *fairq.Queue, o Options) *Admitter
type Options struct{ SchemaBudget int; MaxChanges int; Budget store.Budget } // 10,000; 1,000

// Run waits until the member has applied every entry in its log, writes the seed if the store has none,
// then opens admission. Nothing is admitted before it returns ready.
func (a *Admitter) Run(ctx context.Context, ready chan<- struct{}) error
func (a *Admitter) Plan(ctx context.Context, p authz.Principal, r PlanRequest) (Plan, error) // reads only
func (a *Admitter) Apply(ctx context.Context, p authz.Principal, r ApplyRequest) (Result, error)
func (a *Admitter) Approve(ctx context.Context, p authz.Principal, r ApproveRequest) (Result, error)
// Stage 2: func (a *Admitter) Decide(ctx context.Context, p authz.Principal, d Decision) (Result, error)

type Changeset struct{ Changes []Change }
type Change struct{ Op, Kind, Name string; Fields map[string]json.RawMessage } // op "put" | "delete"
type PlanRequest struct{ Tenant string; Changeset Changeset }
type ApplyRequest struct{ Tenant string; RequestID ident.ID; Changeset *Changeset; Approval ident.ID }
type ApproveRequest struct{ Tenant string; RequestID ident.ID; Changeset Changeset }
type Plan struct {
	ReadAt     rev.Index
	Objects    []ObjectDiff // op, kind, name, identity or "new", field old/new by name and identity
	References []RefPlan    // field, target, resolved identity | unresolved | new in this changeset
	Rejections []kinds.Rejection
	Canonical  json.RawMessage
	DiffHash   string // "sha256:..."
}
type Result struct {
	Changeset ident.ID; Approval ident.ID; Index rev.Index
	Objects []ObjectResult // kind, name, identity, revision, op
	Outcomes int
	Replayed bool
	Unchanged bool // nothing to propose; nothing stored
}
type Rejected struct{ Rejections []kinds.Rejection } // error: nothing was proposed
var CrashPoints = []string{"admit-propose"}
```

### `internal/api`, `internal/cli` and `cmd/nextgen`

```
POST /v1/plan        {tenant, changeset}                    -> 200 Plan (rejections are data)
POST /v1/apply       {tenant, request_id, changeset|approval} -> 200 Result | 409 Rejected | 429 OverShare
POST /v1/approve     {tenant, request_id, changeset}        -> 200 Result with the approval identity | 409
GET  /v1/object?tenant=&kind=&name=  | ?id=&at=1.42         -> Object (as-of by identity)
GET  /v1/objects?tenant=&kind=                              -> []Object
GET  /v1/history?id=                                        -> []Object
GET  /v1/changesets?tenant=                                 -> []Changeset with outcome counts
GET  /v1/subscribe?from=1.0&kind=&tenant=                   -> newline-delimited Change
GET  /v1/status                                             -> member, store, admission and queue figures
POST /v1/snapshot                                           -> log index of the snapshot
POST /v1/test/crash  {point, n}                             -> only with NEXTGEN_TEST_HOOKS=1, else 404
```

Every request carries `Authorization: Bearer <token>`. The server listens on `127.0.0.1:0` unless `--listen` is given, and writes the address to `<dir>/nextgen.addr`.

```
nextgen server --dir D [--listen A] [--tokens F] [--schema-budget N] [--fair-waiting N]
               [--snapshot-every N] [--checkpoint-every D] [--checkpoint-step B] [--checkpoint-restart B]
               [--checkpoint-cap B] [--checkpoint-sync=true]
nextgen plan|apply|approve -f FILE --tenant T [--request-id ID] [--approval A]
               [--abandon-after D] [--timing] [--dir D | --server URL] [--token T]
nextgen delete KIND NAME --tenant T [--request-id ID]
nextgen get KIND NAME --tenant T [--field F] | nextgen get --id ID [--at 1.42]
nextgen list KIND --tenant T | nextgen history --id ID | nextgen changesets --tenant T
nextgen subscribe --from 1.0 [--kind K] [--tenant T]
nextgen status [--field F] | nextgen snapshot | nextgen id
nextgen token add --file F --person P [--agent A] --role admin       (prints the token once)
nextgen load --tenant T --concurrency N --duration D --prefix P      (the runaway writer)
nextgen test crash POINT[@N]                                          (needs NEXTGEN_TEST_HOOKS=1)
nextgen check outcomes                                                (changesets without an outcome)
nextgen debug seed | nextgen debug validate -f FILE | nextgen debug fairq
```

The client reads the token from `--token` or `NEXTGEN_TOKEN`. Exit codes: 0 ok, 1 error, 2 rejected, 3 over its share, 4 connection lost. Output is text in the tracer bullet's style. Rejections print as `error[P0201] api: named twice in one changeset (changes 1 and 2)`.

## The log entry

Stage 1a's envelope stays as it is: a version byte (1), a 16-byte proposal ID, then the payload. The payload is `entry.Entry` as JSON, with its own format version `v: 1`.

**In a sentence:** an entry carries its type, the recovery generation, and the changeset (tenant, writer, agent, request ID, approval, diff hash). It also carries the request's content hash and stored reply, any new kind revisions, and one row per object written (op, kind revision, identity, tenant, name, new and previous revision, writer, values keyed by field identity, and the old values of changed fields). Last come the references each written field now holds and the waiting references the entry resolves.

- **Row-level results only.** The leader assigns identities and revisions, fills defaults, resolves references, opens outcomes and builds the reply. The applier writes what the entry says. For a new kind revision, it generates the tables with a pure function of `kinds.KindRev`. No SQL is in the entry, so another state machine could apply the same log.
- **Values are tagged** (`{"i":8080}`, `{"s":"api"}`, `{"j":["sh","-c","..."]}`, `{"a":true}` for absent), so the applier needs no kind to decode them, and integers never pass through floats.
- **Outcomes are rows of the `outcome` decision kind** in the changeset's own entry. There is one row per object changed, with state `progressing`, or `converged` for a kind whose `converges` is `commit` (the tenant kind and tenant-defined kinds). Their writer is `controller:outcomes`, the exempt path of ADR 0004.
- **The tripwire.** An update's `UPDATE` matches `id`, `gen` and `rev` against `Prev`. If no row matches, the entry fails and is recorded, the same way on every member. Admission makes this unreachable. The script asserts that `failed_entries` stays 0 after every step.
- **Decoding.** A payload whose `v` this release does not read halts the member through `member.ErrHalt` (ADR 0020). It is not recorded as failed.
- **Size.** An entry is capped at 8 MiB and a changeset at 1,000 changes. Both are refused at admission.

## The tables

The member creates `store_meta` and `store_failed_entries`, as in stage 1a. The applier creates the other system tables when it applies the bootstrap entry. All the SQL is generated in `internal/store`.

```sql
-- store_meta gains: generation (1), bootstrap_index, payload_format (1)
CREATE TABLE store_kind_revs (id BLOB PRIMARY KEY, kind BLOB NOT NULL, n INTEGER NOT NULL,
  def TEXT NOT NULL, log_index INTEGER NOT NULL) STRICT;
CREATE TABLE store_changesets (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, writer TEXT NOT NULL,
  agent TEXT NOT NULL, request_id BLOB, approval BLOB, diff_hash BLOB NOT NULL, changes INTEGER NOT NULL,
  gen INTEGER NOT NULL, log_index INTEGER NOT NULL) STRICT;
CREATE INDEX store_changesets_tenant ON store_changesets(tenant);
CREATE TABLE store_requests (actor TEXT NOT NULL, id BLOB NOT NULL, content BLOB NOT NULL,
  changeset BLOB, approval BLOB, reply TEXT NOT NULL, gen INTEGER NOT NULL, log_index INTEGER NOT NULL,
  PRIMARY KEY (actor, id)) STRICT, WITHOUT ROWID;
CREATE TABLE store_approvals (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, writer TEXT NOT NULL,
  agent TEXT NOT NULL, input TEXT NOT NULL, diff TEXT NOT NULL, diff_hash BLOB NOT NULL,
  policies TEXT NOT NULL, gen INTEGER NOT NULL, log_index INTEGER NOT NULL) STRICT;
CREATE TABLE store_refs (src BLOB NOT NULL, field INTEGER NOT NULL, pos INTEGER NOT NULL,
  kind BLOB NOT NULL, tenant BLOB NOT NULL, name TEXT NOT NULL, target BLOB, obligation INTEGER NOT NULL,
  PRIMARY KEY (src, field, pos)) STRICT, WITHOUT ROWID;
CREATE INDEX store_refs_target ON store_refs(target) WHERE target IS NOT NULL;
CREATE INDEX store_refs_waiting ON store_refs(tenant, kind, name) WHERE target IS NULL;

-- per kind revision <kr> (32 hex characters of its identity)
CREATE TABLE k_<kr> (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, name TEXT NOT NULL,
  gen INTEGER NOT NULL, rev INTEGER NOT NULL, writer TEXT NOT NULL, changeset BLOB NOT NULL,
  log_index INTEGER NOT NULL, state INTEGER NOT NULL,      -- 0 live, 1 retiring
  f1 TEXT, f2 INTEGER, f3 TEXT, ...) STRICT;               -- one column per field identity
CREATE UNIQUE INDEX k_<kr>_name ON k_<kr>(tenant, name) WHERE state = 0;   -- declared kinds
CREATE INDEX k_<kr>_f<n> ON k_<kr>(f<n>);                                  -- decision kinds: the one indexed field
CREATE TABLE h_<kr> (... the same columns ..., PRIMARY KEY (id, gen, rev)) STRICT;
```

- **System columns:** identity, tenant, name, generation, revision, writer, changeset, log index and state. The kind revision is the table. Kind fields may not use these names. Their columns are `f<id>` anyway.
- **Column types:** strings, enums and single references are `TEXT`. Ints, bools and quantities are `INTEGER`. Lists and maps are `TEXT` holding canonical JSON (assumed choice 4). `NULL` is an absent optional field. Defaults are written out at admission.
- **Five schema objects per kind revision:** the table, its key index, the name index (or the decision kind's one index), the history table and its key index. `SchemaObjectsFor` returns 5. The budget check adds it to `SELECT count(*) FROM sqlite_schema`.
- **Keys lead with the identity, never the tenant (assumed choice 6, in one place:** `internal/store/schema.go`, `createTable`). New time-ordered identities append at the right edge of the key and history indexes. The name index and `store_refs_waiting` lead with the tenant because they serve lookups by name, not because rows are stored in tenant order.
- **History.** Every insert, update and retire also inserts the new revision into `h_<kr>`. `AsOf(at, id)` reads the last history row of `id` with `log_index <= at.I`.
- **Tenants** are objects of the seed's `tenant` kind. The tenant column holds the tenant's identity, not its path. The root tenant's tenant is itself.

## Where each assumed choice lives

| Assumed choice | The one place | What else follows from it |
|---|---|---|
| 1. Recovery generation | `internal/rev` | `gen` columns, `Entry.Gen`, `store_meta.generation` |
| 2. Field identity | `kinds.FieldID`, assigned in `kinds.CheckKind` | columns `f<id>`, row values keyed by it, the reads list by identity |
| 3. Person is the writer, agent the actor | `authz.Principal.Writer` | the `writer` column, `Changeset.Agent`, request IDs scoped to `Actor()` |
| 4. Lists and maps as whole values | `kinds.Value` (no element form) | JSON columns, `RefSet` replacing a field's references whole |
| 5. The seed in the first entries, on one path | `internal/kinds/seed.go`, proposed by `Admitter.Run` | the bootstrap entry is applied by the same applier as every entry |
| 6. No tenant-leading keys | `internal/store/schema.go`, `createTable` | the timing channel between tenants stays open |
| 7. Pure-Go driver | `internal/store/internal/sqlite` | nothing outside the store package imports it |

## The seed

`Admitter.Run` proposes one bootstrap entry after Raft's voter entry and the leader's empty entry (index 3 on a fresh store), unless `store_meta.generation` is set. Before it decides, it waits until the member has applied every entry in its log. A crash after the bootstrap entry is saved therefore never yields a second bootstrap. Applying a bootstrap entry on a bootstrapped store fails and is recorded.

The entry writes:
- `store_meta.generation = 1` and the system tables.
- Seven kind objects in the root tenant, each with kind revision 1, field identities and tables:
  - `kind`, the kind that describes kinds.
  - `tenant`.
  - `workload`: `image` string, `command` list of strings, `port` int 1 to 65535, `calls` list of references to `workload` (default empty), `isolation` enum `sandbox`, `lifecycle` enum `service` or `job`, `memory` quantity in bytes (default 256 MiB), `ready_within` quantity in duration (default 10 s), `env` map of strings, `stop_grace` duration (default 10 s), each with its change effect.
  - The decision kinds `placement`, `instance`, `outcome` and `diagnosis`. `outcome` holds `changeset`, `target`, `target_rev`, `state`, `superseded_by` and `reason`, indexed on `changeset`. The other three have stage 2's first fields, each kind with its one index and the facts it copies.
- The root tenant object.

The writer of all of it is `release`. Until v0.1.0, a seed change needs a fresh store. There is no upgrade path.

## Admission, in order

Before the queue (in `internal/api`):
1. The bearer token becomes a principal. A missing or unknown token gets a 401.
2. The authorization hook runs (`AdminOnly`).
3. The size limits apply: an 8 MiB body and 1,000 changes.
4. The request waits in `fairq` for its turn. A client that disconnects while waiting leaves the queue, and nothing is proposed.

From then on, the request runs to its reply with `context.WithoutCancel`, whatever the client does.

In the turn (in `internal/admission`), one turn at a time, every read through one `View`:
1. Open the view. The previous turn's entry has applied, so the view includes it.
2. **Request ID.** If a result is stored under (actor, ID), compare content hashes. The same hash returns the stored reply with its log index (`replayed`). A different hash is `P0701`. A retry of the ID in flight cannot exist while turns are serial, but `Admitter` keeps the in-flight ID, so pipelining later cannot skip the check.
3. **Approval** (apply with `--approval`). Load it, check its tenant, and re-plan its stored input.
4. **Evaluate each change:**
   - The tenant exists.
   - The op is known (`P0203`).
   - No object is named twice (`P0201`).
   - The kind resolves up the tenant tree (`P0202`). A tenant kind may not take a name used by a kind above it (`P0207`).
   - The kind's class is declared (`P0206`).
   - Kind objects go through `kinds.CheckKind`:
     - the release's reads (`P0501`, naming the field and its reader)
     - decision kinds (`P0502`)
     - the kind that describes kinds (`P0503`)
     - any other change to an existing kind (`P0504`, "kind changes come in stage 3")
     - unbuilt constructs (`P0505`)
   - Fields go through `kinds.Validate` (`P0101` to `P0106`).
   - A put of a live name is an update of that object. If nothing changes it is `unchanged`: no row and no outcome.
   - The writer rule (`P0401`): the object's writer must equal `Principal.Writer()`.
   - Delete exists for workloads only (`P0504` otherwise). It is refused while a dependency resolves to the object (`P0301`, naming each referrer), unless the same changeset removes the reference or retires the referrer.
5. **References.**
   - Each reference resolves by name among live objects of its kind in the tenant, or to an object this changeset creates. Otherwise it is unresolved, which is allowed.
   - Waiting references to a name this changeset creates are resolved in the entry (`Resolves`).
   - A retiring object's name resolves to nothing, so a new reference to it stays unresolved.
6. **Schema budget** (`P0601`). The current count plus 5 per new kind revision must stay within `--schema-budget` (default 10,000).
7. **Build the entry.**
   - Identities come from `ident.New` and revisions from `rev`.
   - It holds the outcome rows, the changeset record and the request with its reply.
   - It holds the canonical diff from `entry.Canonical`. With an approval, that diff must equal the approved one (`P0702`, printing both).
8. **Rejections.** Any rejection returns `Rejected`. Nothing is proposed or stored, and the turn ends.
9. **Propose.** Hit `admit-propose`, then `store.Commit`, which returns after apply. End the turn.

An error from `Commit` other than a failed entry means the entry's fate is unknown. On one member that happens only at shutdown, so admission stops and the process exits. The restart settles it.

`Plan` runs the same evaluation on its own view, outside the queue, and proposes nothing. `Approve` takes a turn, evaluates, and commits an `approval` entry holding the input, the canonical diff and its hash, the actor and agent, the tenant and the policies (none in stage 1).

## The canonical diff

- **Derived from the entry's rows, refs and resolves**, never from the plan's display. What is approved is therefore what the leader proposes, which closes the admission model's M9 gap on the leader.
- **Canonical JSON:** sorted keys, no spaces, and objects ordered by (tenant, kind, name). For each object it gives:
  - the op
  - the kind's identity and kind revision
  - the object's identity, or `"new"`
  - each changed field by identity, with its old and new value after defaults
- **Each reference** gives its field and position, the target's tenant, kind and name, and one of `{"id": ...}`, `"unresolved"` or `{"new": name}`.
- **The rest:** the policies in force (`[]` in stage 1) and the result of every check that can reject (all passed, or the entry would not exist).
- **Not in it:** revisions, log indexes, timestamps and new identities. So unrelated writes do not change it, and neither do another object's writes.
- **The hash** is SHA-256 of these bytes, shown as `sha256:<hex>`.

## Checkpoints (slice 1)

This ports the sizing study's checkpointer (`experiments/.verify/store-sizing/verify/storespike/sizing.go`, `bgLoop` and `afterCommit`; settings in `verify/sizing/best.env`). The in-repo `sizing.patch` lacks the database sync after each step, so port from `sizing.go`.

```go
type CheckpointPolicy interface {
	Background() Background
	// AfterCommit runs on the apply loop after each COMMIT, with mxFrame and nBackfill from the WAL index.
	AfterCommit(logFrames, copied int64) Action
}
type Background struct {
	Poll   time.Duration // how often the goroutine reads the WAL index header; 0 turns it off
	Step   int64         // uncopied frames that start a PASSIVE step
	Every  time.Duration // a step runs at least this often while any frame is uncopied
	SyncDB bool          // sync the database file after each step
}
type Action int
const (
	None     Action = iota
	Restart  // TryLock; if the background is idle, PASSIVE on the apply connection, so the next write restarts the log
	Backstop // Lock, waiting for the background; then PASSIVE on the apply connection
)
type Checkpoints struct {
	Poll time.Duration; Every time.Duration; SyncDB bool
	StepBytes, RestartBytes, CapBytes int64 // turned into frames with the page size read at open
}
func (c Checkpoints) Background() Background
func (c Checkpoints) AfterCommit(logFrames, copied int64) Action
	// Backstop if logFrames-copied >= cap || logFrames >= cap
	// Restart  if logFrames >= restart && logFrames-copied <= step
func DefaultCheckpoints() Checkpoints // Poll 1 ms, Every 1 s, SyncDB true, 1 MiB, 16 MiB, 64 MiB
```

- **Reading the WAL index.** The apply loop reads `mxFrame` and `nBackfill` from the `-shm` file's header (bytes 16 and 96, `binary.NativeEndian`). It does not use `PRAGMA wal_checkpoint(NOOP)`, because `NOOP` takes the checkpoint lock and returns busy while a background step runs. The background goroutine reads the same header. A torn read costs one step too many or too few, nothing else. The member refuses to start on a big-endian host.
- **The background step.** It runs when `mx-bf >= Step`, or when `Every` has passed and `mx > bf`. It takes `ckMu` and runs `PASSIVE` on the background connection inside `crashpoint.During("checkpoint-mid")`. Then, with `SyncDB`, it runs `(*os.File).Sync` on the database file, which is `F_FULLFSYNC` on darwin and `fsync` on Linux. The `Every` floor is new, and it keeps `kvmember --checkpoint-every` meaningful: stage 1a's step 5 sets 20 ms and needs 25 hits of `checkpoint-mid`.
- **Restart and backstop** run on the apply loop after `COMMIT`, as `AfterCommit` says, with `ckMu` as in the spike: `TryLock` for a restart, `Lock` for the backstop.
- **Files are opened once.** The `-shm` and database files are opened after the first connection and closed only after every SQLite connection closes. Closing any descriptor of a file drops every POSIX lock the process holds on it, SQLite's own included (SQLite's "How to corrupt", section 2.2).
- **Status** keeps `checkpoints_background`, `checkpoints_apply_loop` (now restart plus backstop) and `wal_peak`, which `stage1a.sh` reads. It adds `checkpoints_restart`, `checkpoints_backstop`, `wal_restarts` (counted when `mxFrame` falls) and `db_syncs`.
- **`kvmember run`** keeps `--checkpoint-every` (now `Every`) and adds `--checkpoint-step`, `--checkpoint-restart`, `--checkpoint-cap` and `--checkpoint-sync`. The store-faults track's existing invocations keep working.

## The fair write queue, and its bound

One turn is out at a time. Fairness follows the tenant tree, as ADR 0022 takes quota from the tenant tree. (The rule before this, least recently served first among all tenants as one flat list, is in "Fixes after verification"; the verifier's second pass found it let fresh tenants and tenants that rotate jump the queue, findings N2 and N3.)
- **The tree.** Each tenant is a node. Its children are its child tenants and its own actors. An actor holds that actor's turns, first in, first out. Admission places each turn under the tenant's ancestors, from the root down (`WaitIn`).
- **When a turn ends, the next is chosen from the top.** At each node, among the children with turns waiting, it takes the one served least recently, then does the same inside it, down to an actor. One never served counts as served longest ago. Ties go by arrival.
- **A subtree shares its parent's turn.** A tenant with a thousand child tenants, or a thousand actors, gets the same share among its siblings as a tenant with one.
- **A node keeps the turn it was last served while it has nothing waiting.** It is kept for at least 65,536 turns (`Forget`) and dropped within 4,096 more, because the queue counts turns given and sweeps every 4,096. So a writer that leaves the queue between writes and rejoins gains nothing: it comes back as the one served most recently.
- **An actor may have at most `MaxWaiting` (4) turns waiting.** A fifth gets `OverShare` at once: HTTP 429 with `error[Q0101] actor loop in tenant root/loop has 4 writes waiting, its share; retry after 40 ms`. The retry time is the waiting turns times the recent mean turn.
- **No tenant has a reserved share.** A tenant alone gets every turn. Siblings that keep writing share their parent's turns equally. This is "orders writes by rate and reserves no quota" in its simplest form. Weights from the tenant tree come with real budgets.

**The bound, in turns.** Count the turn in service and the request's own. Take a request whose path is x₁ (the node below the queue's top) to x_d (its actor), with k of its actor's own turns ahead of it. Let s_i be the number of siblings of x_i that are given a turn during the wait.
- **Each sibling of x_i is given at most one turn between two turns of x_i.** Once served, it is served more recently than x_i, which is waiting the whole time.
- **So the request waits at most W ≤ 1 + (k + 1) × (1 + s₁) × (1 + s₂) × … × (1 + s_d) turns.** At each level, every sibling that writes during the wait takes at most one turn for each turn of the request's own branch. The product is the inverse of the request's share of the tree.
- **The siblings counted are those that write during the wait,** not those waiting when the request arrives. The earlier statement, "n tenants waiting gives n + 1 turns", was false: a writer that keeps 2 requests out, rotating over N tenants, made a victim wait N + 2 turns with only 3 tenants ever waiting (the verifier's N2).
- **What it gives, from `nextgen debug fairq --tree`.** That command drives the real queue turn by turn and checks every request against W.
  - **A newcomer tenant** beside one runaway tenant: 2 turns. It has not been served, so the runaway is not given a turn before it, and s = 0.
  - **A closed-loop writer that was served before,** beside one runaway tenant: 3 turns.
  - **k runaway actors in the victim's own tenant:** k + 2 turns.
  - **A writer that rotates over 16, 64 or 256 child tenants of its own tenant:** the victim in a sibling of that tenant waits 3 turns and gets 50 % of turns. Under the flat rule it waited N + 2.
  - **A writer that makes 1,000 tenants under its own tenant, then writes once into each, every turn of its own:** the victim waits 3 turns and gets 50 %. Under the flat rule it got 0.1 % (the verifier's N3).
  - **Random load** on a tree three deep, with fresh tenants and actors: 20,000 requests checked, none over W.
- **The limit that remains.** Siblings at a level are made by whoever may create tenants there. Creating tenants under your own tenant gains nothing against anyone outside it. Only whoever may create tenants directly under the root can add top-level shares, and in stage 1 that is every admin token. 1,000 fresh tenants directly under the root, each writing once, still take 1,000 turns ahead of a victim at the top level (1,003 turns, 0.1 %).
- **The cost of a dispatch** is O(d log w): d levels, and a heap of the w waiting children at each. `End`, which gives the next turn, took 0.4 to 0.8 µs on the laptop with 1,000 to 20,000 tenants waiting, one or three levels below the root. The flat queue scanned every remembered tenant, 374 µs a turn with 20,000 (the verifier's N7). The sweep that forgets idle nodes is the one cost that grows with every node remembered. It visits every node once every 4,096 turns, under the queue's lock: 6.1 to 6.5 ms with 20,000 tenants, which is about 1.5 µs a turn averaged over the 4,096 turns, and one handoff delayed by about a turn and a half each time it runs.
- **The bound counts turns, not time.** A turn is the admission of one changeset: the checks, the Raft log's sync, and the apply loop's commit. That is about 4 ms in the dev pod for a small changeset. A changeset of 1,000 objects is one turn of about 0.65 s. Whether a turn should be counted or timed is the owner's choice (the verifier's finding 4).
- **The script's bound** is two of the longest turns the server measured in the window (`admit_recent_max_ms`, over the last 1,000 turns), plus 50 ms for HTTP, decoding and scheduling, and never more than 500 ms. Its newcomer is always in a tenant or actor of its own, with only the runaway's tenant active.
- **A first-in, first-out queue** would put the same request behind every write the runaway has in flight. With 32 concurrent writers, that is about 32 turns. The script prints that figure beside the measured one.

## Crash points

| Point | Where | What it shows |
|---|---|---|
| `admit-propose` | `admission`, after every check, before `Commit` | nothing is stored, and a retry applies once |
| `log-synced` | `member` (stage 1a): the entry is in the log, not applied | the restart applies it, and a retry replays |
| `apply-rows` | `store` applier: object rows written, refs, changeset, request and outcomes not yet | the transaction is lost whole, and the restart applies it whole |
| `reply-before` | `api`, after `Apply` returns, before the response | a retry replays the stored reply |

Stage 1a's points (`apply-before`, `apply-mid`, `apply-after`, `checkpoint-mid`, `snapshot-copied`, `snapshot-published`) stay.
- `crashpoint.Check` gets the union of the packages' lists.
- `NEXTGEN_CRASH=point@n` still arms at start.
- `crashpoint.Arm(name, n)` arms at run time, through `POST /v1/test/crash`, which exists only when `NEXTGEN_TEST_HOOKS=1`. Run-time arming makes the hit count start at the changeset under test, whatever entries the leader wrote at start.

## The demonstration: `scripts/stage1.sh`

**How it runs:**
- It runs on macOS and on Linux, in bash 3.2 with no `jq` or `curl`, like `stage1a.sh`.
- With `NEXTGEN=<binary>` it uses a prebuilt binary (for example `GOOS=linux go build`, a static binary). Otherwise it builds with `nice -n 19 go build -p 2`, then runs the import check above.
- It works in `mktemp -d "${TMPDIR:-/tmp}/stage1.XXXXXX"`. On Linux use `TMPDIR=/var/tmp`.
- It creates three tokens with `nextgen token add`: `owner` (admin), `second` (admin) and `owner via agent-a` (admin). It also creates a `loop` token for step 10.
- Every step ends by checking `status --field failed_entries` is 0.
- Examples live in `examples/stage1/`.
- It reuses stage 1a's helpers: `start`, `kill9`, `stop`, `field` and `run`.

| Step | Runs | Checks |
|---|---|---|
| 1. Seed, crash in the seed, log snapshot | Start on an empty directory. Separately, start a second empty directory with `NEXTGEN_CRASH=apply-rows@1`, so the bootstrap's apply dies, then restart it. On the first: create tenant `demo`, `nextgen snapshot`, 20 more puts, `kill -9`, restart, then remove `state.db*` and restart. Then stop, zero the middle page of `state.db`, and start again. | `list kind --tenant root` shows the seven kinds with kind revision 1, and `get kind workload` shows field identities. `bootstrap_index` is 3 and `generation` is 1. In the crashed directory the seed exists once and `failed_entries` is 0. After the snapshot the log starts after it. After the restart, voters `[1]`, member 1 leads, and the seed and `demo` are there. After removing the database it prints "rebuilt from snapshot S" and the seed is there. After the zeroed page it prints "database check (full) found damage", rebuilds from snapshot S, and the seed and `demo` are there. |
| 2. Demonstration steps 1 to 3, and deletion | `plan -f two-workloads.json` (`web` calls `api`), `apply` with a request ID, `delete workload api`. Then `apply worker.json` (`worker` calls `queue`, which does not exist), then `apply queue.json`. | The plan lists `+ workload api (new)` and `+ workload web (new)` with typed fields after defaults. `web.calls[0] -> api (new in this changeset)`. No rejections. The apply commits one changeset with both objects and two outcomes, and `get workload web --field calls.resolved` is api's identity. The delete is `P0301` naming `web` and its identity, with `last` unchanged. `worker`'s reference is unresolved until `queue` applies, then resolves to queue's identity. |
| 3. Crash points | For each of `admit-propose`, `log-synced`, `apply-rows` and `reply-before`: create tenant `c-<point>`, `nextgen test crash <point>`, apply `two-workloads.json` with a saved request ID (exit 4), restart, apply the same ID twice. | stderr's last line is `crash point <point>`. The first retry says `committed` for `admit-propose` and `replayed` for the others. The second says `replayed` with the same changeset and identities. `list workload` shows `api` and `web` once each. `changesets` shows one changeset with 2 of 2 outcomes. |
| 4. Disconnects | For n in 1 to 12: `apply -f d<n>.json --abandon-after <n>ms` with its own request ID, one after another, in tenant `drop`. Then retry all twelve normally. | `nextgen check outcomes` prints `changesets without outcomes: 0` after the abandoned applies and again after the retries. The retries print `replayed` for those that had applied and `committed` for the rest. Twelve objects exist, once each. It prints how many applied while their client was gone. |
| 5. One object named twice | `apply -f twice.json`, then `apply -f after-twice.json`. | `P0201` and exit 2, with `last` unchanged. The next changeset commits. |
| 6. Request IDs and writers | Apply `v1.json` with ID R, then apply `v2.json` (other content) with R. As `second`, put `web`. As `owner via agent-a`, put `web` with a new image. | The second apply is `P0701`, with `last` unchanged. `second` gets `P0401 web: its writer is owner`. The agent's put commits: `get web --field writer` is `owner`, and `changesets` shows actor `owner via agent-a`. |
| 7. Approvals | In tenant `appr`: apply `back.json`. Approve `solo.json` (A1), change unrelated `other`, apply `--approval A1`. Approve `front.json` (`front` calls `back`) (A2), delete `back`, apply `back.json` again (new identity), apply `--approval A2`. Approve `front3.json` (calls `missing`) (A3), apply `missing.json`, apply `--approval A3`. | A1 commits: an unrelated write does not expire it. A2 is `P0702` and prints both diffs, `calls[0]` naming back's old and new identities. A3 is `P0702`: unresolved became resolved. `last` is unchanged by both refusals. |
| 8. Kinds the release reads | Put `kind-workload-image.json` (renames `image`), `kind-outcome.json` (adds a field to `outcome`) and `kind-kind.json` (changes `kind`). | `P0501 workload.image (field 1): read by this release (runtime spec compare)`, `P0502 outcome: a decision kind changes only with a release`, and `P0503 kind: the kind that describes kinds changes only with a release`. `last` is unchanged by each. |
| 9. Schema budget | Restart with `--schema-budget` set to `schema_objects + 17`. Put tenant kinds `thing1`, `thing2` and so on in `demo` until refused, at most 20. | `thing1` to `thing3` commit, each adding 5 objects. `thing4` is `P0601 needs 5 schema objects; the file has N of a budget of N+2`. `schema_objects` and `last` are unchanged by the refusal. |
| 10. A runaway writer | (a) `nextgen load --tenant loop --concurrency 32 --duration 6s` as `loop` in the background. After 1 s, apply `second.json` as `owner` in `demo` with `--timing`. (b) The same with `load` in `demo`, as `loop`. (c) and (d): as (a) and (b), with a runaway of 2 writers in a closed loop (`--concurrency 2 --pause 2ms`), so its next write arrives during its other write's turn and it never has a turn waiting when its own ends; the second applies 5 times. | In (a) and (b), `load` reports over-share refusals of at least 1 with `Q0101` text, and no other errors. The second's apply time is at most 2 × `admit_recent_max_ms` + 50 and below 500 ms. It prints the time, the bound and the first-in, first-out estimate (32 × `admit_recent_p50_ms`). The runaway kept committing throughout (`applied` > 0 after the second's apply). In (c) and (d) there are no refusals to require, and the longest of the 5 applies meets the same bound. |

The script ends with `PASS`. It runs nothing timed beyond step 10's single apply, and nothing as heavy as a benchmark. Before running it while the sizing study may be running, check `pgrep -f 'verify/sizing|storespike'`.

## Implementation order

Each slice ends in something runnable. The script grows with the slices.

1. **Checkpoints in `member`.** Packages: `member`, `cmd/kvmember`. *Done when* `scripts/stage1a.sh` passes unchanged on macOS and on Linux, and its step 7 shows `wal_restarts` ≥ 1 and `db_syncs` > 0 in `kvmember status`.
2. **Types and the entry.** Packages: `rev`, `ident`, `kinds` (seed and reads included), `entry`, and a `cmd/nextgen` with `debug` only. *Done when* `nextgen debug seed` prints the bootstrap entry and its canonical diff, and `nextgen debug validate -f examples/stage1/missing-image.json` prints `P0101`, `P0102` and `P0103` against the in-memory seed.
3. **The store and the server's read side.** Packages: `store`, `member` (reader pool, `ErrHalt`), `internal/sqlite` (`OpenReader`), `api` and `cli` (read endpoints, `snapshot`, `status`, `id`, `token`), `authz` (tokens and `AdminOnly`), and `cmd/nextgen server`. The bootstrap is proposed by a minimal `Admitter.Run`. *Done when* script step 1 passes.
4. **Admission.** Packages: `admission`, plus `api` and `cli` write endpoints and commands. The queue is a plain mutex until slice 6. *Done when* script steps 2 and 5 to 9 pass.
5. **The fair queue.** Package: `fairq`, plus one line in `cmd/nextgen`'s mode table for `debug fairq`, a simulation with a 5 ms admitter. *Done when* `nextgen debug fairq` shows a newcomer's wait of at most two turns behind 32 runaway writers, and over-share refusals.
6. **Crash points, disconnects and the runaway.** Packages: `crashpoint` (`Arm`), `admission`, `api` (test hook, `reply-before`, wiring `fairq` in place of the mutex), `store` (`apply-rows`), and `cli` (`--abandon-after`, `load`, `check outcomes`, `test crash`). *Done when* the whole script, steps 1 to 10, prints `PASS` on macOS and on Linux with a prebuilt binary.

**What can run in parallel.**
- **Slices 1 and 2** run in parallel. They share no package.
- **Slice 5** runs in parallel with slices 3 and 4. It touches only `fairq` and one line of `cmd/nextgen`.
- **The examples and steps 2 to 10 of `scripts/stage1.sh`** can be written by a second implementer during slice 4, against the commands above. They touch only `scripts/` and `examples/`.
- **These cannot run in parallel:**
  - Slice 3 needs slice 1 (both change `member`) and slice 2's types.
  - Slice 4 needs slice 3 to run, and shares `api` and `cli` with it.
  - Slice 6 shares `admission`, `api`, `store` and `cli` with slices 3 and 4, so it comes last.

## What stage 2 will need from stage 1

These are here so stage 2 adds to these interfaces instead of reshaping them:
- **Decisions admitted like changesets.**
  - `Admitter.Decide` takes a turn in the same queue, keyed by the target's tenant and the controller as actor.
  - It runs the same writer rule with `Principal.Controller` as the writer, and writes an entry of type `decision` with the same `Row`, `RefSet` and request fields.
  - A controller's request ID is a time-ordered identity made by the controller, so retries after a control-plane restart replay.
  - Decisions open no outcomes. Outcome rows already exist, so the outcome controller only updates them, as their writer.
- **Subscribe.**
  - `store.Subscribe(from, Filter)` gives row changes in log order, two-part cursors and `ErrCompacted`.
  - A controller starts with `Read` at index X, then subscribes from X.
  - Stage 2 needs no other cursor format.
- **The view.**
  - Decisions refer to the declared object they belong to through a `store_refs` row with obligation 2. `store_refs_target` already indexes it.
  - Stage 2 adds `View.Belonging(target, kind)` and the tombstone state `Retired` to `store.State`.
  - Each decision kind's one index is declared in the seed: `node` on `instance`, `workload` on `placement`, `changeset` on `outcome`, `target` on `diagnosis`.
- **Retirement.** The retirement controller completes a `retiring` row into a tombstone. Names are already unique among live objects only (assumed choice 10, which the name index fixes now).
- **Sessions and node credentials** need a principal kind for nodes in `authz`. `Principal` has room for it.

## Decided here, for the owner to confirm

Each is the smallest thing that works.

1. **Identity format.** 128 bits in the RFC 9562 version 7 layout: a 48-bit millisecond time from the leader's clock and 74 random bits, stored as a 16-byte blob and shown in the hyphenated form.
   - It reveals when its object was created, to the millisecond. History shows that anyway.
   - It reveals nothing about tenant, name, count or rate, unlike a counter. A changeset's identity reveals when it was admitted.
   - Nothing orders identities, so a clock step back costs only index locality.
   - Uniqueness rests on the random bits. A collision would fail at apply.
2. **Request IDs** use the same format, made by the client (`nextgen id`), and are ordered by their bytes. In stage 1 they are kept with no window and no high-water mark.
3. **A request's content** is the SHA-256 of canonical JSON of the tenant, the changeset as received, and the approval it names. It is not the canonical diff, so a retry after an unrelated default changes still replays.
4. **The canonical diff** is as described above: derived from the entry's rows, with old and new values by field identity, and references by identity, as unresolved, or as new.
5. **An unresolved reference** is a `store_refs` row with no target, holding the target's tenant, kind and name. The leader resolves waiting references in the entry that creates the target. The apply loop never resolves anything.
6. **The entry payload** is JSON with its own format version, inside stage 1a's envelope. Values are tagged.
7. **Revisions** count per object, `(generation, n)`, apart from log indexes `(generation, index)`.
8. **The tenant column** holds the tenant's identity, not its path, so renaming a tenant later rewrites no rows.
9. **Changesets, approvals and stored requests** are system tables, not kinds. Their history and queries come with stage 3.
10. **Approvals** are committed through the log, and `apply --approval` applies the approved input re-planned.
11. **Kind changes.** Stage 1 creates kinds and refuses every change to an existing kind. The release's reads, decision kinds and the kind that describes kinds are refused first, with their own codes. Deleting kinds, tenants and decision objects is refused too.
12. **The type system** builds what the seed uses. The kind that describes kinds already names records, tagged unions, labels, secrets and CEL, and refuses them.
13. **Outcomes** open `progressing`, or `converged` for kinds that converge at commit. Nothing moves them in stage 1.
14. **Delete** commits a retirement that stays `retiring`. Names are unique among live objects. This applies stage 2's assumed choice 10 now, because the name index is created now.
15. **Authentication** is bearer tokens from a 0600 file of SHA-256 hashes, with one role, `admin`.
16. **The fair queue:** the least recently served tenant with turns waiting, then its least recently served actor; four waiting per actor; 429 over the share.
17. **A read's budget** is rows and time (10,000 and 2 s by default), and its time is the reader's age cap. A reader interrupted by its budget is discarded, and its replacement parses the schema again.
18. **The tripwire:** updates match the previous revision, and a mismatch fails the entry.
19. **The schema budget** defaults to 10,000 objects (about 2,000 kind revisions at 5 each) as a server flag, checked only at admission.
20. **Admission stops the process** when a proposal's fate is unknown, which one member reaches only at shutdown.
21. **Crash points armed at run time**, behind `NEXTGEN_TEST_HOOKS=1`.
22. **The binary** is named `nextgen`. `cmd/kvmember` stays.

## Assumed, for the owner to overturn

1. **Revisions carry a recovery generation** (`internal/rev`). To overturn: drop `Gen` from `rev`. Every `gen` column and `Entry.Gen` go with it, and each counter needs its own restore rule.
2. **Fields have identities** (`kinds.FieldID`). To overturn: key values and columns by name. A rename then becomes a removal and an addition.
3. **The person is the writer, and the agent is the actor** (`authz.Principal.Writer`). Groups are not built. To overturn: return the agent from `Writer()`. Step 6's agent put then becomes `P0401`.
4. **Lists and maps replicate as whole values** (`kinds.Value`). To overturn: add element changes to `Value` and to the applier's merge. References would then update per element.
5. **The whole seed is in the first entry, on one path** (`kinds/seed.go`). To overturn: split the seed into a genesis entry and a seed changeset through admission, and add a crash point between them.
6. **No tenant-leading keys** (`store/schema.go`, `createTable`). The timing channel between tenants stays open: a tenant's query time depends on how other tenants' rows interleave with its own. To overturn: lead the key with the tenant. The cost was about a third of the write rate in one run on a decision table.
7. **The pure-Go driver** (`internal/store/internal/sqlite`). To overturn: change that package only.

## What this means for the ADRs

Not edited here. When the code passes, change these sentences in the same commit as `design.md` and `CONTEXT.md`.

- **ADR 0009, "A committed entry always applies":** replace "`experiments/stage1a/scripts/stage1a.sh`" with "`experiments/first-build/scripts/stage1a.sh`".
- **ADR 0009, "Checkpoint work stays off the apply loop's commit ...":** replace "Where checkpoints run is open (below)." with "A goroutine copies the log in steps of about 1 MiB and syncs the database file after each. The apply loop copies the rest once the log passes 16 MiB, so its next transaction restarts the log, and past 64 MiB it waits and copies ([store-sizing.md](../research/store-sizing.md))." Then delete the Open bullet "Where checkpoints run." and its counterpart in `design.md`'s open questions.
- **ADR 0009, Open, "Whether revisions carry a recovery generation":** becomes a decision: "Revisions carry a recovery generation: every revision and log index is two-part from the first entry, and the first build never starts a second generation."
- **ADR 0009, Open, "Whether list and map fields replicate as element changes":** becomes "List and map fields replicate as whole values, and the references in a changed field are rewritten whole."
- **ADR 0009, Open, "Which SQLite driver":** becomes "The pure-Go driver, `modernc.org/sqlite`; only the store's SQLite package imports it."
- **ADR 0001, Open, "What the bootstrap writes ...":** becomes a decision: "The first entry after the voter entry writes the whole seed through the same apply path as every other entry. A bug in the seed is a corrupt store, so the stage 1 script's first step checks the seed."
- **ADR 0002, Open, "Whether a field has an identity separate from its name":** becomes "Every field has an identity, a number never reused within its kind. Columns and log entries use it, so a rename changes no column."
- **ADR 0004, Open, "What a writer is for a team, and for an agent acting for a person":** for agents, becomes "An agent's writes carry the person as writer and the agent as actor." Teams stay open.
- **ADR 0012, Open, "Whether tables tenants query are clustered by tenant":** becomes "Tables are not clustered by tenant. Keys lead with the identity, and the timing channel between tenants stays open."
- **ADR 0012:** "Every logical table has a fixed set of system columns (identity, tenant, name, revision, writer, changeset, log index, kind revision)" becomes "(identity, tenant, name, recovery generation, revision, writer, changeset, log index, kind revision, state)".
- **ADR 0008:** after "The store assigns it at creation and it never changes.", add "It is 128 bits, a 48-bit millisecond time and random bits as in UUIDv7, so it reveals when its object was created and nothing else." After "It may be unresolved when created", add "; it is stored with its target's tenant, kind and name, and the leader resolves it in the entry that creates the target".
- **ADR 0027:** "So "what was approved is what is applied" is unchecked until the diff is derived from the committed rows" becomes "The first build derives the canonical diff from the rows the entry carries, so what was approved is what the leader proposes. Followers do not check it."
- **ADR 0022:** "a simple fair write queue" becomes "a simple fair write queue: the next turn goes to the tenant served least recently, and inside it to the actor served least recently, so leaving and rejoining the queue gains nothing; an actor with four writes waiting is told it is over its share".
- **ADR 0027:** after "rejects the same ID with different content", add "; the operation (apply or approve) is part of the content, so one ID cannot answer both".
- **ADR 0009 and ADR 0027:** after "The leader checks every constraint the apply loop enforces", add "including the store engine's own limits: a kind has at most 1,000 fields and field identities up to 1,000,000, so its table stays under SQLite's 2,000 columns".
- **ADR 0009, on the log:** add "At start the member cuts only a torn tail, the last incomplete record of the last segment. It refuses to start, naming the segment and offset, when a complete record with a valid checksum follows the first bad record, or when the cut would end the log below the index a clean-stop marker records. Damage that removes every record after some point looks exactly like a torn tail and cannot be told apart on one member; with three members, the entries it removed are still on a majority, which a member that lost them rejoins and catches up from."
- **ADR 0009:** add "At a clean stop the member syncs its database and records the database's size, its SHA-256 and its applied index in a marker file, synced. At start it removes the marker, synced, before opening the database for writing. It trusts the database only if the marker was there and the file still has that size, SHA-256 and applied index; after any other stop it rebuilds the database from the newest log snapshot whose SHA-256 checks, plus the log, without reading the old pages. A disk that loses acknowledged flushes can still lose the marker, which costs a needless rebuild, or lose the marker's removal together with every later write to the database, which leaves exactly the database the marker describes; it can also lose or revert log entries and snapshots, which this does not detect."
- **CONTEXT.md, Recovery generation:** "Whether revisions carry one is not yet decided." becomes "Revisions carry one from the first entry."

## Not handled

- **One member only.** There are no followers, no leader changes and no pipelined admission. Admission's in-flight check is never exercised.
- **Request results never expire.** There is no window and no per-actor high-water mark, so no request is answered "expired".
- **No change to an existing kind.** There are no migrations and no history partitions (stage 3).
- **No tenant queries.** That means no offers, no query workers and no checkpoint gate for long readers. The read budget is the only age cap.
- **No policy.** No approval is required. Delegation is whatever the token file says.
- **Constructs not built:** records, tagged unions, labels, secrets and CEL.
- **References** stay within the tenant. There are no cross-tenant references.
- **As-of reads** are by identity only, not by name.
- **Outcomes never converge** for workloads, and **retirements never complete** (stage 2).
- **No restore.** The generation is always 1.
- **Authentication** is a token file. The server listens on loopback without TLS.
- **The timing channel between tenants** stays open (assumed choice 6).
- **Metering** is counters only. There are no budgets.
- **Admission's joins and reference checks** are written by hand against the narrow interface. This is the cost of keeping the in-memory fallback reachable.
- **Whole-value lists** grow entries with list size and rewrite a field's references whole, as OVSDB did before 2021.
- **Followers do not verify the canonical diff.** The tripwire covers stale revisions only.
- **Storage faults** beyond stage 1a's handling are the store-faults track's.
- **Big-endian hosts** are refused.
- **The test hook** ships in the binary, behind an environment variable.
- **A seed change** needs a fresh store until v0.1.0.
- **The database check costs a start** a hash of `state.db` after a clean stop, and a rebuild from the log snapshot and the log after any other stop (timed in "Second fixes after verification"). The page checks, `--db-check full`, `quick` or `off`, remain as flags; a page that is wrong but well formed passes any of them.
- **A disk stall longer than the commit deadline ends the server.** Admission waits `--commit-deadline` (30 s, shown in `status` as `admit_commit_deadline_ms`) for each proposal to apply. Past it the entry's fate is unknown, so the process exits (decision 20), and the restart and the request ID settle it. A slow disk is therefore an outage, not a slow write.

## Build log

### Slice 1: what was built

**What changed.**
- `internal/store/member/checkpoint.go` is new. It holds `CheckpointPolicy`, `Background`, `Action`, `Checkpoints` and `DefaultCheckpoints` as the plan gives them, the background goroutine (`checkpointer`), the apply loop's `checkpointAfterCommit`, and `walIndex`, which reads `mxFrame` (byte 16) and `nBackfill` (byte 96) from the `-shm` header in the host's byte order. The old policy (`Background() time.Duration`, `AfterCommit(frames) bool`, `PRAGMA wal_checkpoint(NOOP)` after each commit) is gone from `member.go` and `apply.go`.
- The member opens the `-shm` and database files once, after both connections, and closes them in `closeFiles` after the connections. It reads `PRAGMA page_size` at open to turn the byte sizes into frames, and refuses to start on a big-endian host.
- A background step takes `ckMu`, runs `PASSIVE` on the background connection inside `crashpoint.During("checkpoint-mid")`, releases `ckMu`, then syncs the database file with `(*os.File).Sync` when `SyncDB` is set. A failed sync stops the member, as any other storage fault does.
- A restart (`TryLock`) or backstop (`Lock`) runs `PASSIVE` on the apply connection, also inside `checkpoint-mid`.
- `Status` adds `WALRestarts`, `CheckpointsRestart`, `CheckpointsBackstop` and `DBSyncs`. `WALFrames` is now `mxFrame` from the header. `kvmember status` prints `wal_restarts`, `checkpoints_restart`, `checkpoints_backstop` and `db_syncs` beside the old lines.
- `kvmember run` adds `--checkpoint-step`, `--checkpoint-restart`, `--checkpoint-cap` (bytes) and `--checkpoint-sync`. `--checkpoint-every` is now the `Every` floor.
- `scripts/dev-pod.yaml` is the shared dev pod (below).

**Departures from the plan.**
- **The page size reaches `Checkpoints` through an unexported method.** The plan says the byte sizes are "turned into frames with the page size read at open" but gives `Checkpoints` no way to receive it. The member calls an unexported `withPageSize` on any policy that has it. `Checkpoints` without it assumes 4,096-byte pages, which is SQLite's default and what the store uses.
- **A size or duration of 0 turns its trigger off.** `Step` 0 leaves only the `Every` floor, `Every` 0 removes the floor, and `RestartBytes` or `CapBytes` 0 turns that action off. The plan does not say what 0 means. This is what makes the old behaviour reachable with flags.
- **The sync runs outside `ckMu`,** as in the sizing study, so a restart can take the lock while the background goroutine syncs.
- **The darwin sync is `F_FULLFSYNC`,** as the plan says. The study's `best.env` used plain `fsync` on the laptop (`CK_BGSYNC=fsync`). On Linux both are `fsync`.
- **The background step does not count distinct pages or time its steps.** Those were the study's measurements, not part of the shape.

**Checked against documentation.** SQLite's WAL format page (sqlite.org/walformat.html, read 2026-12-08): the header table puts `mxFrame` at 16 and `nBackfill` at 96, in the host's byte order. Section 2.1.2's prose gives 128 for `nBackfill`; the table's 128 is `nBackfillAttempted`, so the prose is taken as an error, as the plan already notes. No new `modernc.org/sqlite` API is used: the code adds only `PRAGMA page_size` and keeps the existing `PRAGMA wal_checkpoint(PASSIVE)`.

**`scripts/stage1a.sh` on Linux: PASS, unchanged.** The cluster node, in the dev pod (a 24-vCPU amd64 VM with NVMe; the pod is limited to 4 CPUs), with `KVMEMBER` set to a binary cross-compiled with `GOOS=linux GOARCH=amd64 CGO_ENABLED=0` and `TMPDIR` on the pod's disk-backed `/work`. It took 35 s. Step 5's `checkpoint-mid@25` fired with `--checkpoint-every 20ms`, and the restart applied each acknowledged entry once. Step 7 printed "33 background, 2 on the apply loop" and a WAL peak of 4,100 frames.

The script does not print the new counters, so step 7's commands were repeated by hand on a fresh directory (3,000 puts at 300 a second, default flags), then `kvmember status`:

| Counter | Value |
|---|---|
| `wal_peak` | 4,098 frames |
| `wal_restarts` | 2 |
| `checkpoints_background` | 32 |
| `db_syncs` | 32 |
| `checkpoints_restart` | 2 |
| `checkpoints_backstop` | 0 |

**On macOS: not run.** The sizing study's timed benchmark was still running on the laptop (`p2-homelab-5000`), and the build rules forbid syncing work there while it runs. The plan's "Done when" asks for macOS too; that run is still owed.

**Sanity run (not a benchmark; no lock held).** In the dev pod, 18,000 puts through `kvmember propose` at 300 a second, about 60 s, default checkpoints. Latency is the client's, over HTTP on loopback, including the Raft log's fsync.

| Figure | Value |
|---|---|
| Acknowledged | 18,000 of 18,000, none failed or lost |
| Latency p50 / p99 / max | 3.7 ms / 12.1 ms / 32.4 ms |
| `wal_peak` | 4,099 frames (16 MiB of 4 KiB pages) |
| `wal_restarts` | 13 |
| `checkpoints_background` / `db_syncs` | 198 / 198 |
| `checkpoints_restart` / `checkpoints_backstop` | 13 / 0 |

This is the study's shape: the log restarts each time it reaches 16 MiB, the background copies it in about 1 MiB steps with a database sync after each, and the backstop never runs. About 3 frames are written per entry. One log snapshot (at entry 10,007) ran during the load without stopping restarts.

The old behaviour, with the flags below, for 6,000 puts at 300 a second: p50 3.6 ms, p99 12.0 ms; 20 background checkpoints, 0 database syncs, 4 backstops and 4 restarts.

**Flags for another track.**
- The new checkpoints are the default: `kvmember run --dir D`. Spelled out, that is `--checkpoint-every 1s --checkpoint-step 1048576 --checkpoint-restart 16777216 --checkpoint-cap 67108864 --checkpoint-sync=true`.
- The old behaviour, as near as the new code comes: `kvmember run --dir D --checkpoint-every 1s --checkpoint-step 0 --checkpoint-restart 0 --checkpoint-cap 16777216 --checkpoint-sync=false`. The background copies once a second with no database sync, and the apply loop copies after every commit once the log holds 16 MiB, until the log restarts. One difference remains: the old goroutine ran `PASSIVE` every second even with nothing to copy, while the new one skips that.

**The dev pod.** `scripts/dev-pod.yaml` creates `first-build-dev` (label `track=stage1`) on the cluster node, from the image `golang:1.26-bookworm`, with limits of 4 CPUs and 8 GiB and requests of 250m and 512 MiB. `/work` is an `emptyDir` of up to 20 GiB on the node's disk (xfs on the NVMe, not memory). The command to create it is in the file's first lines. Each implementer works in their own directory: copy a binary in with `kubectl cp bin/kvmember-linux-amd64 first-build-dev:/work/<you>/kvmember`, then run a whole script in one `kubectl exec first-build-dev -- bash -c '...'` with `TMPDIR=/work/<you>/tmp`. Slice 1 used `/work/stage1-slice1`.

### Slice 2: what was built

**What exists.** Five packages and five examples, all new. Nothing in `member`, `cmd/kvmember`, `scripts/` or `go.mod` changed, and no dependency was added.
- `internal/rev`: `Gen`, `Revision`, `Index`, compare, parse, text form `1.7`, and `Revision.Next`. Assumed choice 1 lives here.
- `internal/ident`: the version 7 layout from the clock and `crypto/rand`, the hyphenated form, `Time`, and `Compare` by bytes for request IDs.
- `internal/kinds`:
  - `types.go`: `Value` (assumed choice 4) with its tagged JSON, `Type`, `Field`, `KindRev`, `Rejection` and `Equal`.
  - `validate.go`: `Validate`, with codes P0101 to P0106.
  - `kindkind.go`: the kind that describes kinds as compiled code, and `CheckKind`, with P0501 to P0505. Field identities are assigned here (assumed choice 2).
  - `seed.go`: `Seed` (assumed choice 5).
  - `reads.go`: `ReleaseReads`.
- `internal/entry`: `Entry` and its parts, `Encode`, `Decode` (an unknown `v` returns `ErrFormat`), `FromSeed`, and `Canonical`.
- `cmd/nextgen`: a mode table with `debug` only. `debug seed` builds the seed, encodes and decodes the bootstrap entry, and prints it with its canonical diff. `debug validate -f FILE` checks each put against the in-memory seed.
- `examples/stage1/`: `missing-image.json`; `two-workloads.json` for step 2; `kind-workload-image.json`, `kind-outcome.json` and `kind-kind.json` for step 8.

**How the rejection codes split.**
- `Validate`:
  - P0101: a required field is missing.
  - P0102: a value has the wrong type.
  - P0103: the kind has no such field.
  - P0104: a value is out of range or too long.
  - P0105: a value is not one of the enum's values.
  - P0106: a reference or map key is not a valid name.
- `CheckKind` uses the same codes for a malformed kind, and its own:
  - P0501: a read of this release, naming the field, its identity and its reader.
  - P0502: a decision kind, changed or newly created by a tenant.
  - P0503: the kind that describes kinds.
  - P0504: any other change to an existing kind.
  - P0505: records, tagged unions, labels, secrets, CEL constraints, and a list or map inside a list or map. A tenant kind with `converges: controller` also gets P0505.
- A put identical to the stored kind is unchanged: no rejection. The exceptions are `kind` and the decision kinds, refused whatever the content. The writer rule would refuse them anyway, since their writer is `release`.

**The kind's authored form.** Each field is `{"id"?, "name", "type": {"base", "unit", "values", "min", "max", "max_len", "ref", "elem"}, "required", "default", "effect", "indexed"}`.
- A field keeps its identity by `id`, or by name if it has no `id`. A new field takes `next_field`, so no identity is reused.
- `effect` defaults to `replace`, and `converges` to `commit`.
- `next_field` is accepted on input and ignored, so a kind read back can be put again.
- The stored `fields` value holds the compiled records, identities included. Their defaults are in tagged form.

**Departures from the plan, and why.**
1. **`KindRev` gains `Copies []string`** (`"workload.image"` and so on). The plan asks the seed's decision kinds to name "the facts it copies" (ADR 0003), and its `KindRev` had no place for them. The kind that describes kinds has a `copies` field (identity 4) to match.
2. **System-column names are refused for tenant kinds only.** The plan reserves `changeset` and `state`, yet gives the seed's `outcome` fields with those names (and `instance` and `diagnosis` a `state`). Columns are `f<id>`, so nothing clashes in SQL. Stage 3's query layer must tell a system column from a release kind's field of the same name. CheckKind found this itself: the seed failed to check until the exemption.
3. **Hashes are `entry.Hash`,** a named `[32]byte` that encodes as `sha256:<hex>`. A bare `[32]byte` encodes as 32 numbers in JSON. `Canonical` returns `Hash`.
4. **`entry.Names`, which the plan left undefined,** has three methods: `KindRev(id)`, `KindName(kind)` and `TenantPath(id)`. `Canonical` looks in the entry first, for the kind revisions, kinds and tenants it creates. `entry.MapNames` implements it over maps. Slice 3's view should implement it.
5. **`entry.FromSeed(kinds.SeedSet)` builds the bootstrap entry.** `kinds` cannot import `entry`. The seed's content stays in `seed.go` alone.
6. **The canonical diff leaves out decision-kind rows.** Those are the outcomes the leader opens: they carry the changeset's new identity and nothing the approver chose. The plan said "derived from the entry's rows" without saying which.
7. **Optional identities and revisions use the `omitzero` JSON option** (Go 1.24 and later) instead of `omitempty`, which never omits an array or a struct.
8. **JSON keeps `encoding/json`'s HTML escaping** (`&&` is stored as `&&`). Every path that makes a stored value goes through `encoding/json`, so the bytes agree for `Equal` and for the hash. Turning the escaping off would need one encoder on every path, the applier's included.
9. **The seed's own choices.**
   - `command` and `port` are optional with no default. `isolation` defaults to `sandbox`, and `lifecycle` to `service`.
   - `memory` takes 16 MiB to 64 GiB, `ready_within` 1 s to 600 s, and `stop_grace` up to 300 s.
   - The tenant kind has one optional `description`.
   - The decision kinds have `converges: commit`. Decisions open no outcomes, so it is never used.
   - Stage 2's fields are as follows. Each list ends with the kind's one index.
     - `placement`: workload, node, generation, image, memory and isolation, the last three copied. Index: `workload`.
     - `instance`: workload, placement, node, state, failures, ready_within and stop_grace. Index: `node`.
     - `diagnosis`: target, code, state, facts, root_cause and fix. Index: `target`.
10. **`ReleaseReads`.**
    - The workload's eight reads name the code stages 2 and 4 will add, for example `runtime spec compare` for `image`.
    - The tenant kind is read as a whole (field 0), so any change to it is P0501.
    - Every field of each decision kind, and of the kind that describes kinds, is generated from the seed.
    - `init` panics if a listed identity drifts from the seed.
11. **`debug validate` checks puts only, against the seed.** It reads no store, so it checks no names, writers or reference targets. Reference targets in a kind (ADR 0001, "reference targets that exist") are admission's check in slice 4, because `CheckKind` has no store.

**What this means for the ADRs.** Nothing beyond the list above. The code disagrees with no ADR sentence.

**For slices 3 and 4.**
- Admission needs the references in a value. `kinds` has no helper yet. Slice 4 adds one, such as `kinds.Refs(kr, vals)`, giving the field, position, target kind and name.
- The `k_<kr>` table may keep the system column `state`, since tenant kinds cannot use the name.
- The bootstrap entry is 12,415 bytes.

**Output.** From `nice -n 19 go build -p 2 -o bin/nextgen ./cmd/nextgen` on the laptop. Identities differ on every run. The canonical diff's hash does not, because the seed's identities are all `"new"` in it.

```
$ bin/nextgen debug validate -f examples/stage1/missing-image.json; echo "exit $?"
error[P0101] broken.image: the field "image" is required
error[P0102] broken.port: the field "port" must be an integer, got "eighty"
error[P0103] broken.replicas: the kind workload has no field "replicas"
exit 2

$ bin/nextgen debug seed
bootstrap entry: 12415 bytes, 7 kind revisions, 8 rows, generation 1
  + kind kind 01a256fd-0391-7690-b0b6-ec10185618c6 rev 1.1
  + kind tenant 01a256fd-0391-7f2e-a26b-3173874b1722 rev 1.1
  + kind workload 01a256fd-0391-7efb-b568-06349e13e723 rev 1.1
  + kind placement 01a256fd-0391-7748-9ee9-8ceec5fd1216 rev 1.1
  + kind instance 01a256fd-0391-74ae-83c1-2e6fda1bf98c rev 1.1
  + kind outcome 01a256fd-0391-7946-8584-bd31a53335f3 rev 1.1
  + kind diagnosis 01a256fd-0391-77eb-9c88-766df3847fad rev 1.1
  + tenant root 01a256fd-0391-773b-851e-1803aad42263 rev 1.1

{ "v": 1, "gen": 1, "type": "bootstrap", "krs": [ ... ], "rows": [ ... ] }   (1,248 lines, indented)

canonical diff:
{"checks":"passed","objects":[{"fields":{"1":{"new":{"s":"decision"}},"2":{"new":{"s":"commit"}},"3":{"new":{"j":[{"effect":"live","id":1,"indexed":true,"name":"target", ...   (6,157 bytes on one line)
sha256:b11b16421a40d22653d24a4fdcc3462d65585975ecd31b12f67f227a3f7f5ba5
```

Step 8's three files, through `debug validate` against the seed, give:

```
error[P0501] workload.image (field 1): read by this release (runtime spec compare)
error[P0502] outcome: a decision kind changes only with a release
error[P0503] kind: the kind that describes kinds changes only with a release
```

### Slice 5: what was built

**What changed.**
- `internal/fairq/fairq.go` is new, with the plan's API: `Key`, `Options` (`MaxWaiting`, default 4), `New`, `Queue.Wait`, `Turn.End`, `OverShare` and `Queue.Stats`. It imports only `ident`.
  - A ring of tenants with turns waiting, and a ring of actors inside each tenant. A turn that ends gives the next one to the next tenant in the ring, from that tenant's next actor. Each actor's own turns are first-in, first-out.
  - A tenant that becomes active is inserted right after the tenant in service, and an actor right after the actor in service. When the one in service leaves the ring because it has nothing left waiting, its position moves back one, so a newcomer still lands where it was.
  - A fifth waiting turn for one actor gets `*OverShare` at once. `RetryAfter` is the waiting turns times the mean of the last 1,000 turns, or 10 ms per turn before any turn has ended.
  - A caller whose context ends while waiting leaves the queue. If its turn was granted in the same instant, the turn is passed on unused, and the caller still gets `ctx.Err()`.
  - `Stats` gives waiting turns per tenant, turns served, over-share refusals, and the p50, mean and max of the last 1,000 turn times. These are the server's `admit_recent_p50_ms` and `admit_recent_max_ms` once slice 6 wires the queue in.
- `cmd/nextgen/debug_fairq.go` is new. It runs `nextgen debug fairq [--writers 32] [--turn 5ms] [--runaway-for 1s] [--samples 20]`.
- `cmd/nextgen/debug.go` gains one `case "fairq"` in `runDebug`'s switch. Nothing else of slice 2's files changed. `debugUsage` does not list `fairq` yet, so slice 2's owner can add it when they next edit that line.

**Departures from the plan.**
- **`debug fairq` is a case in `runDebug`, not a line in the mode table.** `debug` is one mode, and its subcommands are dispatched in `debug.go`.
- **`OverShare.Error()` names the tenant by its identity.** The queue knows no tenant paths. The API formats the `Q0101` text with the tenant's path, as the simulation does.
- **Newcomers do not queue among themselves.** Two tenants that become active during the same turn are both inserted right after the tenant in service, so the later one goes first. That is the plan's rule taken literally. The bound for a single newcomer is unchanged.

**The simulation.** The runaway is 32 goroutines writing as actor `loop` in tenant `root/loop`. Each holds its turn for 5 ms and, when refused, sleeps for `RetryAfter`. After 1 s, actor `owner` makes 20 requests one at a time, 50 ms apart, each holding its turn for 5 ms. Case (a) puts `owner` in another tenant, `root/demo`. Case (b) puts it in the runaway's own tenant. The check is that the whole request, from `Wait` to `End`, takes at most twice the longest turn plus 1 ms for scheduling. It also requires at least one over-share refusal, and that the runaway is still committing afterwards.

| Machine | Case | Wait for the turn, max | Whole request, max | Bound | Refusals | First-in, first-out estimate |
|---|---|---|---|---|---|---|
| The laptop (busy with the sizing benchmark) | (a) | 6.4 ms | 11.6 ms (1.40 longest turns) | 2 × longest + 1 ms | about 2,700 | 32 × p50 ≈ 180 ms |
| The laptop | (b) | 5.6 ms | 11.2 ms (1.36) | 2 × longest + 1 ms | about 2,800 | ≈ 180 ms |
| The cluster node, dev pod | (a) | 3.5 ms | 9.0 ms (1.42) | 13.6 ms | 2,839 | 167.9 ms |
| The cluster node, dev pod | (b) | 4.3 ms | 9.8 ms (1.37) | 15.3 ms | 2,816 | 168.2 ms |

Both cases pass on both machines, and every refusal prints as `error[Q0101] actor loop in tenant root/loop has 4 writes waiting, its share; retry after 40 ms`. Turns ran 5.2 to 5.7 ms at the median: the 5 ms sleep plus wake-up. This is a simulation with no store and no disk, so it shows the queue's ordering, not admission's real turn time.

### `scripts/stage1.sh` steps 2 to 10 and the examples: what was written

**Unrun.** Every step needs `nextgen server`, `token`, `id` and the client commands from slices 3, 4 and 6, and none exists yet. The script was checked with `bash -n` and `shellcheck`, which raised nothing but three variables read through `eval`. Run against today's binary, it stops at setup with `FAIL ... token add printed no token`. A failure inside `$(...)` stops the whole script under bash 3.2, which was checked on the laptop.

**What it does.**
- It follows `stage1a.sh`: it runs on macOS and Linux, needs bash 3.2 and no `jq` or `curl`, and takes `NEXTGEN=<binary>` or builds with `nice -n 19 go build -p 2` and runs the import check. It works in `mktemp -d "${TMPDIR:-/tmp}/stage1.XXXXXX"`.
- `STEPS="2 5"` runs only those steps after setup. Step 6 creates `web` itself when step 2 has not run.
- Setup creates the four tokens (`owner`, `second`, `owner via agent-a`, `loop`), starts the server with `NEXTGEN_TEST_HOOKS=1`, and creates tenant `demo`.
- **Step 1 is a placeholder.** It prints `UNWRITTEN` and is left to slice 3's implementer, who owns the seed and the server's start.
- Steps 2 to 10 are the plan's table, step by step, and each ends with `failed_entries` 0.
- Step 10 runs `load` in the background, applies with `--timing` 1 s later, and reads `admit_recent_max_ms` and `admit_recent_p50_ms` right after. It checks:
  - the apply time is within 2 × max + 50 ms and below 500 ms;
  - `load` reported at least one `Q0101` refusal and zero other errors;
  - `applied` kept rising after the apply.

**The contract it assumes.** The plan fixes the command lines but not all the output. The script's header lists what it relies on:
- `nextgen.addr` once the server is ready, and `token add` printing the token as its last line.
- `status --field` and `get --field` printing the value alone, with `get` fields `id`, `writer` and `calls.resolved`.
- `apply` printing `committed` or `replayed`, a `changeset <id>` line, and a line per object with its identity.
- `approve` printing `approval <id>`, and `--timing` printing `timing: N ms`.
- `changesets` printing "N of M outcomes" and the actor, and `list` printing one line per object starting with its name.
- `load` printing `over-share refusals N` and `other errors N`.
- Client flags accepted after the positional arguments, as the plan writes them.

Slices 3, 4 and 6 should print these, or change the list and the script together.

**Departures.**
- **Step 4 makes `d1.json` to `d12.json` from one template.** They are written into the work directory from `examples/stage1/d.json`. The same goes for tenants (`tenant.json`) and step 9's `thing<n>` kinds (`thing.json`), with `NAME` replaced.
- **Step 10(b) applies `second-b.json`, not `second.json` again.** A second put of the same object would be `unchanged` and propose nothing.
- **Step 3 creates each `c-<point>` tenant before arming the point.** Otherwise the tenant's own entry would trip `apply-rows`.

**New examples** in `examples/stage1/`:
- `worker`, `queue`, `twice`, `after-twice`, `v1`, `v2`, `web-second`, `web-agent`;
- `back`, `solo`, `other`, `front`, `front3`, `missing`;
- `second`, `second-b`, and the templates `d`, `tenant` and `thing`.

Every workload example validates with `nextgen debug validate`. Slice 2's five examples are unchanged.

**`stage1a.sh` on macOS: still not run.** The sizing study was still running on the laptop (`p2-1k-100`) when this was written.

### Slice 3: what was built

**What exists.**
- `internal/store/internal/sqlite`: `OpenReader(path, n)`. It opens `n` read-only connections with `query_only=1`, `busy_timeout=5000` and an 8 MiB cache, set through the DSN's `_pragma` so each new connection gets them, and reads them back.
- `internal/store/member`:
  - `Options.Readers` (default 4) and the reader pool, opened after the database and closed first.
  - `Read(ctx)` returns a `ReadTx`. Its first statement reads `applied_index`, so `Applied()` is the snapshot's index.
  - `ErrHalt`: an applier error that wraps it stops the member with `fatal`, as an undecodable envelope does, and is not recorded as failed.
  - `checkpointError` and `IsFault` are untouched.
- `internal/store`:
  - `store.go`: `Store`, `Open`, `Commit`, `Snapshot`, `Status`, and the kind revision cache. `CrashPoints` is `apply-rows` plus the member's points.
  - `apply.go`: the applier. It decodes the entry; an unknown `v` halts through `ErrHalt`. The bootstrap creates the system tables and `store_info`. Then it writes kind revisions and their tables, rows (insert, update and retire, with the tripwire on update and retire), `apply-rows`, references, resolves, and the changeset, approval and request records. The stored reply is the entry's result.
  - `schema.go`: the system tables, and the five schema objects per kind revision.
  - `view.go`: every `View` method in the plan, plus `TenantByID`, and `History` and `AsOf`.
  - `subscribe.go`: `Subscribe`, one `Change` per row.
- `internal/admission`: `New(s, q, o)` and `Run`, which waits until the member has applied its whole log and writes the seed if there is none. Its proposal has a deadline, `Options.Deadline` (30 s); past it the seed's fate is unknown and the server exits.
- `internal/authz`: `Principal` (`Writer`, `Actor`), `AdminOnly` (`A0101`), `Tokens`, `LoadTokens` (refuses a file readable by group or others), `AddToken`, `Meter` (interface only).
- `internal/api`: the read endpoints and `POST /v1/snapshot`, with a bearer token on each (401 without one, then the hook). There is a client for each. The wire `Object` names its tenant by path and each field by identity and name, in the authored form.
- `internal/cli`: `get`, `list`, `history`, `changesets`, `subscribe`, `status`, `snapshot`, `id` and `token add`. Flags may follow positional arguments. A bare tenant name means `root/<name>`.
- `cmd/nextgen`: the `server` mode and the commands above. `debugUsage` names `fairq`.
- `scripts/stage1.sh` step 1, and `NO_ADMISSION=1`.

**Departures, and why.**
1. **`store_info`, not new columns on `store_meta`.** The member creates `store_meta` with a fixed `INSERT OR IGNORE ... VALUES (1,1,0,0,NULL)` at every open. New columns would break that insert, and the member should not know the store's columns. `store_info` (generation, bootstrap_index, payload_format, root) is created by the bootstrap. With `store_objects` (departure 3), the applier creates seven system tables, not five.
2. **`store_kind_revs` gains `tenant` and `name`, indexed.** `View.Kind(tenant, name)` walks up the tenant tree. Without the columns it would decode every kind revision's `def`.
3. **A `store_objects` table (id → kind revision), `WITHOUT ROWID`.** `ObjectByID`, `History` and `AsOf` take only an identity, and objects live in a table per kind revision.
4. **`View.TenantByID` and `store.Names(View)`.** The API shows tenants by path, and `entry.Canonical` needs `entry.Names`.
5. **`Status` is typed figures plus an ordered list.** `Generation`, `BootstrapIndex`, `Applied`, `Last`, `SchemaObjects` and `FailedEntries`, then `Figures` for display. `status` prints log positions as plain integers, so the script compares them with `-ge`.
6. **`Committed` gains `Result`,** the request's stored reply, which slice 4's replay needs.
7. **`Admitter.Run(ctx) (Seeded, error)` returns once the seed is there.** The plan's `Run(ctx, ready)` keeps running. Slice 3 has nothing else for it to do. Slice 4 can wrap it.
8. **A row's `changeset` column is the zero identity for the bootstrap** (and the API omits it). The column is `NOT NULL`.
9. **`AsOf` takes the newest revision with `log_index` at or before the index,** comparing the generation first. With one generation this is `log_index <= I`.
10. **`store.Checkpoints` and `store.DefaultCheckpoints` re-export the member's,** so `cmd/nextgen` does not import `member` and passes the import rule.
11. **`server` prints** "member 1 leads at term T; voters [1]; log F..L; applied A", the pragmas, "rebuilt from snapshot S, and entries ..." when it rebuilt, "seed written at index 1.3 ..." or "seed found at index 1.3 ...", and "listening on ...". It writes `nextgen.addr` atomically once it listens. On SIGTERM it stops and exits 0.
12. **`snapshot` prints "snapshot at index S".** The script reads the last word. The header lists the new figures (`first`, `generation`, `bootstrap_index`) and these lines.
13. **Step 1 runs the crashed directory with its own server process.** The main server keeps running meanwhile, on another directory.
14. **`NO_ADMISSION=1` is temporary.** Step 1 and the setup need `apply` (tenant `demo`, the 20 puts), which is slice 4. With the knob the script prints "SKIPPED without admission: ..." for those lines and stops after step 1. Slice 4 should delete the knob and the `admission` helper.

**Not built in slice 3.** `ErrHalted` is declared and not yet returned. The `Meter` hook has no implementation. `Read`'s budget counts rows and time; the time is the reader's age cap.

**Output.** Built on the laptop (`go vet ./...` and the import rule are clean). The sizing study was running there (`p2-1k-1000`), so the script ran in the dev pod, from a cross-compiled binary:

```
$ NEXTGEN=$PWD/bin/nextgen TMPDIR=/work/stage1-slice3/tmp NO_ADMISSION=1 STEPS=1 bash scripts/stage1.sh
running on Linux x86_64

== 1. Seed, crash in the seed, log snapshot
diagnosis  01a2570a-9e09-7bef-898f-41f72a1787f4  rev 1.1  release  live  kind revision 1
instance  01a2570a-9e09-7fa8-afd9-2f9283f165a4  rev 1.1  release  live  kind revision 1
kind  01a2570a-9e09-7316-af4c-2197304e726f  rev 1.1  release  live  kind revision 1
outcome  01a2570a-9e09-70b7-b19a-a7abd47bb744  rev 1.1  release  live  kind revision 1
placement  01a2570a-9e09-7e58-a15b-d60eecdf2955  rev 1.1  release  live  kind revision 1
tenant  01a2570a-9e09-75ca-abca-8d9e57f39b0a  rev 1.1  release  live  kind revision 1
workload  01a2570a-9e09-7974-a827-2daf208669f6  rev 1.1  release  live  kind revision 1
kind workload in root
  id         01a2570a-9e09-7974-a827-2daf208669f6
  kind       01a2570a-9e09-7316-af4c-2197304e726f (kind revision 01a2570a-9e09-7de5-8514-9ec9e71bb017)
  rev        1.1 at index 1.3
  writer     release, changeset none
  state      live
  describes  kind revision 1 (01a2570a-9e09-71f2-835e-49151dc06fae)
  fields
     1 class        "declared"
     2 converges    "controller"
     3 fields       10, by identity:
        1 image          string; required, effect replace
        2 command        list of string; effect replace
        3 port           int; effect replace
        4 calls          list of ref workload; default {"j":[]}, effect live
        5 isolation      enum; default {"s":"sandbox"}, effect replace
        6 lifecycle      enum; default {"s":"service"}, effect replace
        7 memory         quantity (bytes); default {"i":268435456}, effect restart
        8 ready_within   quantity (duration); default {"i":10000}, effect live
        9 env            map of string; default {"j":{}}, effect restart
       10 stop_grace     quantity (duration); default {"i":10000}, effect live
     4 copies       []
     5 next_field   11
seed: 7 kinds at kind revision 1, generation 1, bootstrap_index 3, schema objects 52
scripts/stage1.sh: line 108:  1926 Killed                  NEXTGEN_CRASH=apply-rows@1 ...
crashed in the seed's apply, restarted: the seed is there once, at index 3, and failed_entries is 0
SKIPPED without admission: create tenant demo
snapshot at index 3
after the snapshot at 3 the log starts at 4
SKIPPED without admission: 20 more puts
member 1 leads at term 3; voters [1]; log 4..4; applied 4
SKIPPED without admission: tenant demo is there
rebuilt from snapshot 3, and entries 4..5
SKIPPED without admission: tenant demo is there after the rebuild
after the rebuild the seed is there

NO_ADMISSION: stopping after step 1
exit 0
```

The 52 schema objects include the 35 of the seven kinds (5 each). The rest are the member's tables and the applier's system tables, their indexes, and SQLite's automatic primary-key indexes; that split was not counted. The read commands, also run in the pod: `history --id` shows the workload kind at 1.1, written at index 1.3. `get --id W --at 1.2` is not found, exit 1. `subscribe --from 1.0 --kind kind` prints the seven inserts at 1.3. A bad token gives `error[A0100]`, exit 2. A token without `admin` gives `error[A0101]`, exit 2. A missing object exits 1. No server exits 4. The server exits 0 on SIGTERM.

**For slice 4 to decide.**
- **Remove `NO_ADMISSION`** once `apply` exists. Then run step 1 as written: tenant `demo`, the 20 puts, and `get tenant demo` after the restart and the rebuild.
- **Q0101's text.** `fairq.OverShare.Error()` names the tenant by identity. The API should format the refusal itself with `View.TenantByID(...).Path`.
- **Where a "fate unknown" commit leaves the server.** `Run` returns an error and the server exits. For `apply`, the plan's reply is "fate unknown". Whether the admitter then stops admitting until the entry's fate is known is slice 4's to settle.
- **`Run`'s shape** (departure 7).

### Slice 4: what was built

**What exists.**
- `internal/kinds`:
  - `Refs(kr, vals)` gives the references a value holds: field, position (map keys in sorted order), target kind and name.
  - `HoldsRefs(f)`.
  - `Display`, moved here from `api` so admission can show values.
  - `Rejection.String()` leaves out the empty "`: `" when a rejection names no object.
- `internal/store`: `View.RefsFrom(id)`. `Referrer` now carries the target's tenant, kind and name.
- `internal/admission`:
  - `Plan`, `Apply` (a changeset, or `--approval`), `Approve`, `Figures` and `TenantPath`.
  - The plan's types, and `Rejected`.
  - Every check in "Admission, in order", the entry with its outcome rows, the changeset record and the stored request.
  - `admit-propose` before `Commit`.
- `internal/api`:
  - `POST /v1/plan`, `/v1/apply` and `/v1/approve`, each body capped at 8 MiB.
  - 409 with the rejections, and 429 with `Q0101` naming the tenant by path.
  - Objects now list their references, so `get ... --field calls.resolved` works.
  - `status` adds admission's and the queue's figures.
- `internal/cli` and `cmd/nextgen`: `plan`, `apply`, `approve` and `delete`, with `--timing`, and the server flag `--commit-deadline`.
- `scripts/stage1.sh`: `NO_ADMISSION` and its helper are gone. Step 1 runs whole: tenant `demo`, the 20 puts, and `demo` checked by identity after `kill -9` and after the rebuild.

**The queue: the real one, not a mutex.** `internal/fairq` already existed, and wiring it took no more than a mutex would have. `Admitter` takes a turn with `fairq.Key{tenant identity, actor}`, waiting on the request's context, so a client that leaves while waiting is never proposed. From the turn on, the work runs with `context.WithoutCancel`. Slice 6 still owns the disconnect test (step 4) and the runaway (step 10).

**Departures, and why.**
1. **Codes the plan did not name.** `P0204` no such tenant, `P0205` a delete of an object that is not there, `P0602` more than 1,000 changes, `P0603` an entry over 8 MiB, and `P0703` no such approval or one for another tenant. They are constants in `admission/evaluate.go`.
2. **The change limit is checked in the turn, not before the queue.** The body limit (8 MiB) is checked before the queue, in `api`. Counting changes needs the decoded changeset, which the turn has anyway. A request with too many changes therefore costs one turn.
3. **The queue wait is inside `Admitter`, not `api`.** The plan put it before the turn, in `api`. The key needs the tenant's identity, which needs a read, and the admitter has the store. Nothing else changes: the wait still uses the client's context.
4. **A retirement clears the retiring object's references.** The entry holds an empty `RefSet` for each reference field, so a retiring object stops blocking deletes and is not resolved later.
5. **An outcome row's name is its target's name.** Decision kinds have no name index, so names need not be unique. The row's `changeset` and `target` fields carry the identities.
6. **A kind object put that is identical to the kind is `unchanged`** (`CheckKind` returns `prev`). A put of a new kind checks that every `ref` target kind resolves from the tenant (`P0202`). That is ADR 0001's "reference targets that exist".
7. **A request's content hash is computed from the decoded changeset, re-encoded canonically,** not from the raw bytes. Key order and spacing in the file do not change it.
8. **`P0702` prints a line per differing field or reference** (`front.calls[0] -> back: approved {"id":...}, now {"id":...}`), then both canonical diffs.
9. **`Options.Deadline` is now `Options.CommitDeadline`.** It is set by `--commit-deadline` and shown as `admit_commit_deadline_ms`. It bounds both the seed's commit and every turn's. Past it, `Options.Fatal` prints why and exits 1 (decision 20). "Not handled" says what a disk stall then costs.
10. **The plan's display** escapes nothing. `encoding/json` stores `&` as `&`; the command-line tool prints values without the escapes (`cli.Plain`). The stored bytes and the canonical diff keep them.

**Output.** Built and vetted on the laptop. The sizing study was still running there, so the script ran in the dev pod, from a cross-compiled binary:

```
$ NEXTGEN=$PWD/bin/nextgen TMPDIR=/work/stage1-slice4/tmp STEPS="1 2 5 6 7 8 9" bash scripts/stage1.sh
running on Linux x86_64

== 1. Seed, crash in the seed, log snapshot
(the seven kinds and get kind workload, as in slice 3)
seed: 7 kinds at kind revision 1, generation 1, bootstrap_index 3, schema objects 52
scripts/stage1.sh: line 107:  4163 Killed                  NEXTGEN_CRASH=apply-rows@1 ...
crashed in the seed's apply, restarted: the seed is there once, at index 3, and failed_entries is 0
snapshot at index 4
after the snapshot at 4 the log starts at 5
member 1 leads at term 3; voters [1]; log 5..25; applied 25
rebuilt from snapshot 4, and entries 5..26
after the rebuild the seed and tenant demo 01a25713-16c8-7b4f-8b61-0ac77c5e69b5 are there

== 2. Demonstration steps 1 to 3, and deletion
plan for root/demo, read at index 1.26
+ workload api (new)
    image (field 1) = "docker.io/library/busybox:1.37"
    command (field 2) = ["sh","-c","mkdir -p /www && echo api > /www/index.html && exec httpd -f -p 8080 -h /www"]
    port (field 3) = 8080
    calls (field 4) = []
    isolation (field 5) = "sandbox"
    lifecycle (field 6) = "service"
    memory (field 7) = 268435456
    ready_within (field 8) = 10000
    env (field 9) = {}
    stop_grace (field 10) = 10000
+ workload web (new)
    (web's fields: port 8081, calls ["api"], memory 134217728, env {"LOG_LEVEL":"info"}, the rest as api's)
references
  web.calls[0] -> api (new in this changeset)
diff sha256:16b77ba013485cbe258bb2a336fe19bebb7c0ad6704c85bc5ad7dc6d02336652
committed at index 1.27
changeset 01a25713-1b9b-77df-b3c0-9eeaec362066, 2 outcomes
  insert workload api 01a25713-1b9b-7270-9624-de5a65c7711c rev 1.1
  insert workload web 01a25713-1b9b-7f2b-87cb-17d6a9c33c79 rev 1.1
error[P0301] api: workload web 01a25713-1b9b-7f2b-87cb-17d6a9c33c79 depends on it through calls[0]; change or delete web in the same changeset
worker's reference was unresolved, then resolved to queue 01a25713-1c0c-75aa-8417-c740c0a5a4c8

== 5. One object named twice
error[P0201] twin: named twice in one changeset (changes 1 and 2)

== 6. Request IDs and writers
error[P0701] request ID 01a25713-1c6a-71ad-82b7-f11fd9a70edc was used by owner for other content, at index 1.31
error[P0401] web: its writer is owner
the agent's put committed with writer owner and actor owner via agent-a

== 7. Approvals
A1 committed after an unrelated write
error[P0702] the diff is not the one approved in 01a25713-1d24-7f2d-8b82-1655b661c75c
front.calls[0] -> back: approved {"id":"01a25713-1cea-7b8b-8673-9532eecc9328"}, now {"id":"01a25713-1d4f-71ba-8951-72a21a8ec0c7"}
approved diff: {"checks":"passed","objects":[...]}
current diff:  {"checks":"passed","objects":[...]}
error[P0702] the diff is not the one approved in 01a25713-1d88-7da8-a431-90ade336e20f
front3.calls[0] -> missing: approved "unresolved", now {"id":"01a25713-1d9b-7c34-990c-b9370968f726"}
approved diff: {"checks":"passed","objects":[...]}
current diff:  {"checks":"passed","objects":[...]}
A2 and A3 refused: their diffs changed

== 8. Kinds the release reads
error[P0501] workload.image (field 1): read by this release (runtime spec compare)
error[P0502] outcome: a decision kind changes only with a release
error[P0503] kind: the kind that describes kinds changes only with a release

== 9. Schema budget
error[P0601] thing4: needs 5 schema objects; the file has 67 of a budget of 69
thing1 to thing3 committed, 5 schema objects each; thing4 refused at 67 of 69

PASS
```

The `[...]` stand for the full canonical diffs, which the script prints whole. Checked by hand in the pod, outside the script:
- A retry with the same request ID printed `replayed: the stored reply of index 1.5`, with the same changeset and identities.
- The same file again without an ID printed `unchanged: nothing to propose`.
- `plan` of an update prints each changed field as `old -> new`.
- `delete web` then `delete api` both committed.
- A missing tenant is `P0204`, and a put of an `outcome` is `P0206`, both exit 2.
- `status` ends with `admit_commit_deadline_ms 30000` and the queue's figures. One turn took 3.8 ms at the median and 5.2 ms at most, over 8 turns.

**For slice 6.**
- Steps 3, 4 and 10 are unrun.
- Their commands are still to build: `test crash` with `crashpoint.Arm`, the `reply-before` point in `api`, `--abandon-after`, `load` and `check outcomes`.
- `admit-propose` is declared and hit. `NEXTGEN_CRASH=admit-propose` arms it at start.
- The queue is already the fair queue.

### Slice 6: what was built

**What exists.**
- `internal/crashpoint`: `Arm(name, n)` arms a point at run time and resets its hit count, so "the nth hit" counts from the call. The armed point is now read under the lock, because `Arm` can change it while the store runs.
- `internal/api`:
  - `CrashPoints` is `reply-before`. It is hit after `Admit.Apply` returns and before the reply is written.
  - `POST /v1/test/crash {point, n}` arms one of the server's known points. It is registered only when `NEXTGEN_TEST_HOOKS=1`; otherwise the route does not exist and the server answers 404. It needs the `admin` role, like every other route.
  - `GET /v1/check/outcomes` counts changesets, and changesets with no outcome row.
- `internal/store`: `View.WithoutOutcomes()`, which the route above uses.
- `internal/cli`, in the new file `test.go`:
  - `test crash POINT[@N]` prints "armed POINT at its hit N from now".
  - `check outcomes` prints "changesets: N" and "changesets without outcomes: N", and exits 1 if the second is above 0.
  - `load --tenant T --concurrency N --duration D --prefix P` runs N writers. Each applies a new workload `P-<writer>-<i>` at a time until D has passed. It prints the writers, "committed N", "over-share refusals N", "other errors N", and the first refusal's and the first other error's text.
- `apply`, `delete` and `approve` take `--abandon-after D`. The client gives up after D, which is exit 4 when no reply came, and the server goes on with the turn.
- `cmd/nextgen`: the modes `load`, `test` and `check`. `server` passes the union of the store's, admission's and the API's crash points to `crashpoint.Check` and to the test hook.
- `scripts/stage1.sh`: the header lists `check outcomes`, `test crash` and `--abandon-after`. No step changed.

**Departures, and why.**
1. **`check outcomes` is a GET route, not a status figure.** It reads every changeset and every outcome row in one read, with a budget of 1,000,000 rows and 10 s. A figure in `status` would do that work on every `status`. In stage 1 the count is always 0, since one entry writes a changeset and its outcomes together.
2. **`load` retries a refused write after the time its refusal names,** read from the `Q0101` text ("retry after N ms"), with the same name. A refusal is a 429, which the client treats as over its share, not as an error. Any other failure counts as an "other error" and the writer moves to a new name.
3. **`load` sets its HTTP client to keep twice the writers' number of idle connections.** With Go's default of 2 per host, 32 writers opened and closed a connection for most requests. That measured the kernel, not the queue.
4. **`reply-before` is hit for `apply` only.** `approve` commits through the same turn, but the plan names `Apply`, and step 3 tests `apply`.

**Output.** Built and vetted on the laptop, where the import rule is clean. The sizing study was still running there (`p2-5k-300`), so every run below was in the dev pod, from a cross-compiled binary.

Steps 3, 4 and 10 alone, then the whole script three times in a row. Every run printed `PASS`, and no step failed in any run. A whole run took 18 s.

```
$ for i in 1 2 3; do NEXTGEN=$PWD/bin/nextgen TMPDIR=/work/stage1-slice6/tmp bash scripts/stage1.sh; done
running on Linux x86_64
(steps 1, 2 and 5 to 9 as in slice 4)
== 3. Crash points
crash admit-propose: first retry committed, second replayed; api and web once each; one changeset with 2 of 2 outcomes
crash log-synced: first retry replayed, second replayed; api and web once each; one changeset with 2 of 2 outcomes
crash apply-rows: first retry replayed, second replayed; api and web once each; one changeset with 2 of 2 outcomes
crash reply-before: first retry replayed, second replayed; api and web once each; one changeset with 2 of 2 outcomes

== 4. Disconnects
12 of 12 applied while their client was gone (0 applied only on the retry); twelve objects, once each

== 10. A runaway writer
load in root/loop: 32 writers for 6s
committed 1480
over-share refusals 9556
other errors 0
first refusal: error[Q0101] actor loop in tenant root/loop has 4 writes waiting, its share; retry after 15 ms
(a) load in loop: the second's apply took 6.9 ms; bound 2 x 16.138 + 50 = 82 ms (500 at most); first-in, first-out estimate 32 x 3.786 ms
(and (b) in root/demo)

PASS
```

Step 10, four times (the run of steps 3, 4 and 10, then the three whole runs). "Bound" is 2 × `admit_recent_max_ms` + 50 ms. "First-in, first-out" is 32 × `admit_recent_p50_ms`: what the second would wait behind 32 writers in one line.

| Run | Case | The second's apply | Bound | Over-share refusals | Runaway committed | First-in, first-out estimate |
|---|---|---|---|---|---|---|
| steps 3, 4, 10 | (a) other tenant | 8.6 ms | 2 × 12.582 + 50 = 74 ms | 9,635 | 1,424 | 32 × 3.926 = 126 ms |
| steps 3, 4, 10 | (b) same tenant | 10.3 ms | 2 × 20.225 + 50 = 90 ms | 9,053 | 1,401 | 32 × 3.976 = 127 ms |
| whole, 1 | (a) | 6.9 ms | 2 × 16.138 + 50 = 82 ms | 9,556 | 1,480 | 32 × 3.786 = 121 ms |
| whole, 1 | (b) | 8.1 ms | 2 × 10.418 + 50 = 70 ms | 9,530 | 1,483 | 32 × 3.808 = 122 ms |
| whole, 2 | (a) | 9.0 ms | 2 × 10.967 + 50 = 70 ms | 9,495 | 1,481 | 32 × 3.843 = 123 ms |
| whole, 2 | (b) | 7.3 ms | 2 × 35.056 + 50 = 120 ms | 9,599 | 1,492 | 32 × 3.789 = 121 ms |
| whole, 3 | (a) | 5.7 ms | 2 × 10.565 + 50 = 70 ms | 9,368 | 1,453 | 32 × 3.752 = 120 ms |
| whole, 3 | (b) | 6.4 ms | 2 × 73.329 + 50 = 196 ms | 9,368 | 1,442 | 32 × 3.862 = 124 ms |

Other errors were 0 in every run. The second's apply took 5.7 to 10.3 ms, about two turns, against 120 to 127 ms for a single first-in, first-out line. The runaway committed about 240 changesets a second throughout, one turn at a time. The longest recent turn varies from 10 to 73 ms between runs, so the bound is loose. The apply times themselves were never above 2.7 median turns.

**What the runs show, and what they do not.**
- **Step 4 never tested a client that leaves while waiting.** All twelve applies committed while their client was gone, and none was left to the retry. With an empty queue a turn starts at once, so even a 1 ms client is already in its turn when it leaves. The path where a waiting client leaves the queue and nothing is proposed is in `fairq` and slice 5's simulation, not in the script.
- **`admit-propose` is the only point after which the retry commits.** At the other three the entry was in the log, so the restart applied it and the retry replayed the stored reply. That is the crash points table, row by row.
- **The bound in step 10 rests on the queue's own recent maximum.** A slow turn raises the bound with it. The first-in, first-out estimate is the comparison that shows the queue does something.

**On macOS: owed.** The sizing study was still running on the laptop (`p2-5k-300`) when this slice was done. The plan's "Done when" asks for macOS too. Run it with `scripts/stage1.sh` and no `NEXTGEN` once `pgrep -f 'verify/sizing|storespike'` is empty.

## Stage 1: state at the end

**What the script proves,** on Linux, in the dev pod, three runs in three:
- The seed is written once through the apply path, survives a crash in its own apply, and is rebuilt from a log snapshot (step 1). A database with a page lost while the member was down is found at start and rebuilt, not served (step 1, since "Fixes after verification").
- A changeset of two objects with a reference commits as one entry, with a plan that names every field after defaults and every reference. A delete that would leave a reference dangling is refused, and an unresolved reference resolves in the entry that creates its target (step 2).
- At four crash points, from before the proposal to after the commit and before the reply, a retry with the same request ID applies the changeset exactly once and then replays it (step 3).
- A client that goes away mid-request leaves no changeset without outcomes, and its retry replays (step 4).
- Admission refuses, with its code and without touching `last`: one object named twice, a request ID reused for other content, a write to another person's object, a stale approval, a change to a kind the release reads, and a kind over the schema budget (steps 5 to 9).
- A runaway does not delay a newcomer by more than about two turns, whether it writes with 32 connections and is told it is over its share, or with 2 in a closed loop that never keeps a turn waiting. This holds for a newcomer in another tenant, or as another actor in the runaway's tenant, when the runaway's tenant is the only other one active (step 10). In general the bound is the one in "The fair write queue, and its bound": 1 + (k + 1) × (1 + s₁) × … × (1 + s_d) turns, where s_i is the number of siblings at each level of the request's path that write during its wait. (Since the second fixes after verification. Step 10 was rerun with admission placing tenants in the tree.)
- `failed_entries` is 0 after every step.

**What it does not prove.**
- **Anything with more than one member:** leader changes, followers, the in-flight check, pipelining.
- **macOS:** both stage 1 scripts passed on the laptop after slice 6 (recorded with commit 150c3b6). After the fixes below, one laptop run of `stage1.sh` is owed again.
- **A client that leaves while waiting for its turn** (above).
- **Long runs and load.** The heaviest test is step 10's 6 s. Nothing measures throughput, growth, or checkpoint behaviour under admission's real entries; the sizing study did that for the store alone.
- **Storage faults,** which are the store-faults track's, beyond the one page the script zeroes.
- **Fairness in time.** The bound counts turns; a 1,000-object changeset is one turn of about 0.65 s.
- **Anything stage 2 adds:** decisions, controllers, convergence, retirement completing.

**Decided along the way, for the owner to confirm.** The plan's 22 decisions above stand. These are the departures and choices made while building, from every slice:
1. **Checkpoints (slice 1):** the page size reaches `Checkpoints` through an unexported method; a size or duration of 0 turns its trigger off; the database sync runs outside `ckMu`; on darwin it is `F_FULLFSYNC`.
2. **Kinds (slice 2):** decision kinds list the facts they copy (`KindRev.Copies`); system-column names are reserved for tenant kinds only, so release kinds may name a field `changeset` or `state`; `converges: controller` is refused for tenant kinds.
3. **The entry (slice 2):** hashes encode as `sha256:<hex>`; the canonical diff leaves out decision-kind rows; JSON keeps `encoding/json`'s HTML escaping in stored bytes.
4. **The seed's own values (slice 2):** the workload's optional fields, defaults and ranges, the decision kinds' fields and their one index each.
5. **Tables (slice 3):** `store_info` beside the member's `store_meta`; `store_kind_revs` with tenant and name; `store_objects` from identity to kind revision. Seven system tables, not five.
6. **The bootstrap's changeset** is the zero identity, which the API leaves out.
7. **`Admitter.Run` returns once the seed is there,** and `Run`'s shape stays.
8. **Codes the plan did not name:** `P0204`, `P0205`, `P0602`, `P0603`, `P0703`, and the read side's `A0100`.
9. **Admission's order:** the change limit is checked in the turn; the queue wait is inside the admitter, because the key needs the tenant's identity.
10. **A retirement clears the retiring object's references.**
11. **An outcome row is named after its target.**
12. **A request's content hash** is over the changeset as decoded and re-encoded, so formatting does not change it.
13. **One commit deadline** (`--commit-deadline`, 30 s) for the seed and every turn. Past it the server exits (decision 20), so a disk stall longer than it is an outage.
14. **The fair queue (slice 5, replaced twice after verification):** least recently served first at each level of the tenant tree, a subtree sharing its parent's turn; a node is remembered for at least 65,536 turns after it has nothing waiting; newcomers queue among themselves by arrival; the queue names tenants by identity, and the API formats `Q0101` with the path.
15. **The test surface (slice 6):** `check outcomes` is a route, not a figure; `reply-before` is for `apply` only; `load` retries a refusal after the time it names, and `--pause` makes a closed-loop client.
16. **Request content includes the operation** (apply or approve), so one request ID cannot answer both (after verification).
17. **The engine's limits, checked at admission** (after verification): at most 1,000 fields a kind and field identities up to 1,000,000, both `P0104`.
18. **A read over its budget is `R0101`, HTTP 422 and exit 2,** not 429 and "over its share" (after verification).
19. **`changesets` pages by 1,000** and counts outcomes with one row each (after verification).
20. **Principal names** are lower-case letters, digits, `.`, `_` and `-`, so "person via agent" cannot be a person's name (after verification).
21. **`P0207` looks below as well as above** (after verification).
22. **The member trusts its database at start only after a clean stop it can verify** by the database's SHA-256, and otherwise rebuilds it from the log snapshot and the log (`--db-check rebuild`, the default after the second verification). The page checks `full`, `quick` and `off` remain as flags for measurement.

**What stage 2 can rely on.**
- **The store's interface:** `Commit` with a stored reply, `Read` with a budget, `Subscribe` from a two-part cursor, `History`, `AsOf`, `Snapshot` and `Status`, over one apply loop that is the only writer.
- **The entry format** (`v: 1`), the seed's decision kinds with their fields and indexes, and `store_refs` with room for obligation 2.
- **Admission's turn:** a key of tenant and actor in the fair queue, the writer rule, the request ID and its stored reply, the commit deadline. `Decide` can be a second entry point to the same turn.
- **Exactly once across a crash** at the four points the script tests, and the rule that a proposal whose fate is unknown stops the process.
- **The runaway bound** of two turns for a newcomer tenant, or a newcomer actor when its tenant is the only other one active, against a runaway that writes either way, measured with real turns of about 4 ms. In general, 1 + (k + 1) × (1 + s₁) × … × (1 + s_d) turns, with s_i the siblings at each level of the path that write during the wait. A writer gains nothing against others by spreading over tenants or actors inside its own tenant.
- **A damaged database is not served,** including a table page that reverted to a stale but well-formed copy (the verifier's N1): with the default `--db-check rebuild` the member trusts `state.db` only after a clean stop whose SHA-256 it still has, and rebuilds it otherwise. With `--db-check full` the stale page passes the check and is served. See "Second fixes after verification".
- **The script** as the one test, with `STEPS` to run a subset and the crash and disconnect hooks behind `NEXTGEN_TEST_HOOKS=1`.

## Fixes after verification

An independent verifier attacked stage 1 at `a93f0b6` (`verify/REPORT.md`), and the store fault tests found one more defect. This section takes each finding, says what changed and gives the evidence. The finding numbers are the report's. Every run below was in the dev pod on the cluster node, in a working copy of this tree, unless it names the laptop.

### Finding 1 (high): two closed-loop writers starved every newcomer

**What was wrong.** A newcomer joined right after the one in service. A runaway with two writers that leave and rejoin re-entered ahead of the newcomer every time.

**What changed.**
- **The rule.** `internal/fairq` now serves the least recently served first. Each tenant and each actor keeps the turn it was last served and the time it arrived. Dispatch takes the waiting tenant with the smallest pair (last served, arrived). Within it, dispatch takes the actor the same way. One never served counts as served before everyone else. Ties go by arrival. Leaving and rejoining does not reset the turn last served, because a tenant or actor is remembered for 65,536 turns after it has nothing waiting. The queue sweeps old entries every 4,096 grants. The API is unchanged.
- **The bound** is stated per tenant and per actor in "The fair write queue, and its bound" and in "Stage 1: state at the end". The bound counts the turn in service and the request's own turn. With n tenants active:
  - a request waits at most n + 1 turns for its tenant to come up;
  - an actor among m in its tenant waits at most 1 + (n − 1) + (m − 1)·n + 1;
  - a newcomer tenant alone beside a runaway waits 2;
  - a newcomer actor waits 1 + (n − 1) + 1, behind any newcomers that arrived before it.
- **The script.** `scripts/stage1.sh` step 10 gains cases (c) and (d). In each, a runaway of 2 closed-loop writers runs (`load --pause`, half a turn's round trip). A newcomer then applies 5 times, in another tenant (c) and in the runaway's own tenant (d). The script takes the worst of the 5 times. Refusals are required only above 4 writers.
- **`debug fairq`** runs the same two cases without a disk.
- **The driver.** `verify/attack/fairsim.go` gains case S2b, a fresh actor for each trial after a 40-turn warm-up.

**Evidence.**
- **The new queue, `stage1.sh` step 10, six whole runs.** Every run passed. Run 6 gave (a) 4.8, (b) 6.6, (c) 9.6 and (d) 8.1 ms, against bounds of 72 to 80 ms. The bound is 2 measured turns plus 50 ms.
- **The old queue,** built from this tree with HEAD's `fairq.go`, failed step 10 three times out of three at (c), with 496.8, 1,956.1 and 5,001.4 ms. Case (d) does not run after (c) fails.
- **`debug fairq` on the laptop.** With the old queue, (c) and (d) end with "newcomer: context deadline exceeded". With the new queue, all four cases pass, and (c) and (d) are at most 8.9 and 9.6 ms.
- **`fairsim` on the new queue.**
  - S1 gives 2 turns, and 2 or 3.
  - S3 gives 2 in both cases.
  - S4's shares are 50, 33, 20 and 11 %.
  - S2b gives 4 turns, which is its bound.
  - S2 gives 27 turns and still prints "broke", because S2 holds the newcomer to 2 turns. It reuses one actor name across trials, so after its first trial that actor is no longer new. It then waits a round of its tenant's actors, which is within the per-actor bound of 28 turns. That is finding 8's point, and the bound is now stated that way.
- **The `fair` attack** on a real server: the newcomer's worst was 11.1 and 10.6 ms beside 2 closed-loop writers. Before the fix, 2 of 10 attempts timed out.

### Finding 2 (medium): an apply with an approve's request ID got the approve's reply

**What changed.** The content hash in `internal/admission/admit.go` is now over `{op, tenant, changeset, approval}`, where `op` is `apply` or `approve`. A reuse across operations differs in content and is refused with `P0701`.

**Evidence.** The `fixes` attack approves, then applies with the same request ID, and gets `P0701`.

### Finding 3 (medium): a kind wider than SQLite's column limit committed and then failed to apply

**What changed.** `internal/kinds/kindkind.go` sets `MaxFields = 1000` and `MaxFieldID = 1_000_000`. Compile refuses either with `P0104`, before anything commits.

**The audit of the generated SQL against SQLite's limits.** It covers modernc's SQLite at its compiled defaults:

| Limit | SQLite's value | Most the generated SQL uses | Held by |
|---|---|---|---|
| Columns in a table (`SQLITE_MAX_COLUMN`) | 2,000 | 9 system columns plus 1,000 fields | `MaxFields`, `P0104` |
| Terms in `UPDATE ... SET`, `RETURNING` and a `SELECT` list | 2,000 | about 1,009 | `MaxFields` |
| Host parameters (`SQLITE_MAX_VARIABLE_NUMBER`) | 32,766 | about 1,012 | `MaxFields` |
| Identifier length | none in SQLite | table names are a fixed-length hex identity, columns `f<id>` of at most 8 characters | `MaxFieldID` |
| Statement length (`SQLITE_MAX_SQL_LENGTH`) | 1,000,000,000 bytes | about 30 KB | `MaxFields` |
| A value's size (`SQLITE_MAX_LENGTH`) | 1,000,000,000 bytes | 8 MiB, the entry cap | `P0603` |
| Integers | 64-bit signed | parsed as int64, and quantity arithmetic checks overflow | validation |
| `STRICT` column types | the type must match | a value is checked against the field's type before it is written, and a bool is stored as an integer | `P0102` |
| Live name uniqueness | the unique index | admission checks names first | admission |
| History primary key | unique | the apply loop's tripwire | the tripwire |

Before the fix, 1,991 fields worked and 1,992 failed in `CREATE TABLE` after commit.

**Evidence.** The `fixes` attack shows each of these:
- a kind of 1,000 fields commits, and an object of it commits;
- 1,001, 1,992 and 2,100 fields get `P0104`;
- a field identity of 4294967295 gets `P0104`;
- `failed_entries` stays 0 and the invariants hold.

### Finding 4 (medium, design gap): turns are counted, not timed

There is no change in behaviour. The bound is in turns, and step 10 converts it with measured turn times.

### Finding 5 (medium, design gap): an approval does not bind who applies it

There is no change in behaviour. Today, an approval records its approver, and `apply --approval` re-plans the approved input as the principal who applies it. So any admin can apply another's approval and becomes the writer of the new objects, while the writer rule still refuses changes to objects another writer owns.

### Finding 6 (low): budget refusals looked like "over its share", and `changesets` failed in a busy tenant

**What changed.**
- `store.ErrBudget` is now `R0101`, HTTP 422. The command-line tool maps 422 to exit 2, rejected. Before, it was 429 with the fair queue's wording.
- `GET /v1/changesets` pages with `after` and `limit`, 1,000 to a page. It counts each changeset's outcomes with one `count(*)` row instead of reading them. The client follows the pages.

**Evidence.**
- The `budget` attack holds, and its refusals are 422 `R0101`.
- In the `fixes` attack, 10,001 references get 422 `R0101`.
- Also in `fixes`, a tenant with 11 changesets of 1,000 objects lists all 11, with 11,000 outcomes.

### Finding 7 (low, design gap): another writer's references can pin or resolve your object

There is no change in behaviour.

### Finding 8 (low): the "two turns" bound is per tenant, not per actor

The bound is restated per tenant and per actor. See finding 1.

### Finding 9 (low): request-ID scopes were formatted strings

**What changed.** `internal/authz` accepts principal names matching `^[a-z0-9][a-z0-9._-]{0,62}$`, in `token add` and when it loads the token file. A name like "owner via agent-a" cannot be made, so a person's scope cannot collide with an agent's.

**Evidence.**
- The `fixes` attack: the name is refused.
- The `writers` attack now stops at setup, because it makes exactly that token. Its other checks are not rerun.

### Finding 10 (low): `P0207` held in one direction only

**What changed.** A new kind in a tenant is refused when a child tenant already has a kind of that name. The refusal is `P0207`, "above or below". The new View method `KindTenants` lists the tenants with a kind of that name, and admission walks each one's parents.

**Evidence.**
- The `fixes` attack: defining a kind in the parent after the child has it gets `P0207`.
- The `kinds` attack now stops at `kinds.go:59`. That step makes "kind shadow in k" after the child has it and requires it to commit, and it is now refused. The `kinds` checks before that step held. Its budget checks after it were not rerun.

### Finding 11 (low): field identities wrapped

**What changed.** An identity above `MaxFieldID` is refused. So is a kind that has used every identity up to it. Both are `P0104`, so the next identity cannot wrap to 0.

**Evidence.** The `fixes` attack: identity 4294967295 is refused, and identity 1,000,000 followed by a field without one is refused.

### Finding 12 (high, from the store fault tests): the member trusted a damaged database

**What was wrong.** A member opened an existing `state.db` and served it if `readApplied` worked. A page lost or zeroed while the member was down went unseen.

**What changed.**
- **The check at start.** `internal/store/member` runs `PRAGMA integrity_check(10)` at every start, after `readApplied`, and times it.
- **On damage.** Damage, an error opening the file, or an error in `readApplied` each count as damage. The member then takes the existing rebuild path, the log snapshot plus the log suffix, and the log line names the damage.
- **After a rebuild from a snapshot,** the member checks the snapshot's copy too. If that copy is damaged, the member refuses to start rather than serve it.
- **What the server prints.**
  - On damage: `database check (full) found damage, so the database was rebuilt: <the check's lines>`.
  - Otherwise: `database check (full): ok in N ms`.
- **Status** reports `db_check`, `db_check_ms` and `db_damage`.
- **Flags and tools.**
  - `--db-check full|quick|off` exists for measurement. Full was the default until the second fixes made `rebuild` the default.
  - `nextgen debug dbcheck --db FILE --check full|quick` times a check on a copy.

**Full or quick.** Full checks the B-trees and also that every index matches its table. Pages lost under a lying disk often leave that mismatch, but not always: the verifier put back 35 stale pages one at a time, and 2 table pages passed the full check and were served (finding N1, and "Second fixes after verification"). `quick_check` skips it. The table gives timings in the pod, with a warm page cache. The pod cannot drop caches, because `/proc/sys/vm/drop_caches` is read-only there. The databases are the sizing study's seeds.

| Database | Full | Quick |
|---|---|---|
| homelab, 18 MB, 20,000 objects | 0.72, 0.73 s | 0.04, 0.05 s |
| 1k, 181 MB, 200,000 objects | 9.6, 9.7 s | 0.55, 0.57 s |
| 5k, 907 MB, 1,000,000 objects | 51.0 to 52.6 s, six runs | 1.70, 1.74 s |

The full check runs at about 17 MB a second. It is bound by the CPU in the pure-Go driver. A larger page cache did not help: 52.4, 51.7, 52.2 and 52.6 s with the connection's own cache and with 64, 256 and 1,024 MiB. So the cache setting was taken out again.

**The decision, since replaced.** `rebuild` is now the default; see "Second fixes after verification". This was the decision then: the default is the full check. At the homelab size it adds under a second to a start. At 181 MB it adds about 10 s, and at 900 MB about 52 s. That is a real cost to every restart of a large store, and it is the price of not serving a damaged index. It is listed under "Not handled", and quick, about 30 times faster, is one flag away.

**No skip after a clean shutdown.** The member never skips the check. A clean shutdown proves only that the member wrote everything it meant to write. A disk that lies loses pages after the member is gone, or returns stale ones. A marker of a clean shutdown sits on the same disk, so it can survive while the pages it vouches for do not.

**The script.** At the end of step 1, `scripts/stage1.sh` stops the server and zeroes the middle page of `state.db` with `dd`. It then starts the server again. It requires the "found damage" line, the rebuild from the snapshot, and the seed and demo still there.

**Evidence.**
- Run 6 printed:
  - `database check (full) found damage, so the database was rebuilt: integrity_check: database disk image is malformed (11)`
  - `page 31 of 62 zeroed while down: found at start, rebuilt from snapshot 4, and the seed and demo are there`
- `scripts/stage1a.sh` passes with the member's check in place.

### The runs

- **`scripts/stage1.sh` whole in the pod:** six passes.
  - Runs 1 to 3 used the build before the cache setting was taken out.
  - Runs 4 to 6 used the final build. Each took about 30 s.
- **`scripts/stage1a.sh` in the pod:** passed with the final build.
- **`scripts/stage1.sh` on the laptop:** not run yet. The laptop's benchmark was still running, and this run waits for the owner's go-ahead.
- **The attacks in `verify/attack`,** built against this tree in the pod, before the cache setting was taken out. That change only touches the check's connection.

| Attack | Now |
|---|---|
| `fixes` (new) | holds |
| `fail` | holds: 40 s of random faults, `failed_entries` 0 |
| `kills` | holds |
| `abandon` | holds |
| `hooks` | holds |
| `budget` | holds, with 422 `R0101` |
| `fair` | holds: newcomer at most 11.1 ms |
| `fairsim` | holds on S1, S2b, S3 and S4; S2 prints "broke" by design (see finding 1) |
| `writers` | stops at setup: its token name is now refused (finding 9) |
| `kinds` | stops at its downward shadow, now refused (finding 10); its checks before that held |

**Files added:**
- `verify/attack/fixes.go`, the `fixes` attack;
- the S2b case in `verify/attack/fairsim.go`;
- `cmd/nextgen/debug_dbcheck.go`.

`verify/REPORT.md` is unchanged. No dependency was added.

**Builds outside the repository.** Two builds were made in the session's scratch space and are not part of the tree:
- the old-queue binary used for the comparison;
- a Linux build of the sizing study's seeder with a stub for its macOS-only sync, used to make the 18 MB and 181 MB seeds.

## Second fixes after verification

The verifier's second pass, at bf71134, found N1, N2, N3, N6 and N7 in `verify/REPORT.md`. This section fixes the fair queue (N2, N3, N6, N7) and adds a third database check for N1, `rebuild`, which became the default afterwards (see "The default, and the reruns" at the end of this section).

### A. The fair queue follows the tenant tree

`internal/fairq` is rewritten as a tree, and "The fair write queue, and its bound" above states the new rule, its bound and its proof.
- Each tenant chooses among its children that have turns waiting, and serves the one served least recently. Those children are its child tenants and its own actors. A subtree shares its parent's turn.
- The over-share refusal stays per actor.

**API.**
- `Wait(ctx, Key)` still compiles. It puts the tenant directly under the top, as one path of one tenant.
- New: `WaitIn(ctx, ancestors []ident.ID, Key)`. It takes the tenant's ancestors from the root down. `Key` stays comparable, because the verifier's `fairsim` compares keys with `==`.

**Each finding.**
- **N3.** A tenant never served no longer goes first among siblings that are not waiting. Creating 1,000 tenants under your own tenant then gives one share at your level, not 1,000. In the pod, with `fair2` G2 and the admission change below, 0, 100 and 1,000 fresh tenants under root/fz held the victim to 4.5, 11.6 and 32.0 ms, at 1, 3 and 4 entries ahead. Before the change: 5,018 ms and 997 entries.
- **N2.** The bound is W ≤ 1 + (k+1) × Π(1 + s_i), where s_i counts the distinct siblings at level i given a turn during the wait. It counts siblings that write, level by level, not tenants waiting. At one level it is N + 2 for a writer rotating over N tenants. The verifier's F2 measured exactly that, which now matches the stated bound.
- **N6.** Turns and arrivals now have separate counters. `Forget` is 65,536 turns. F4 shows a tenant still remembered at 66,000 turns and forgotten by 70,000.
- **N7.** A dispatch walks one heap per level, so it costs O(d log w): d is the depth, and w is the number of waiting children at each level. `End` takes 0.4 to 0.8 µs a turn with 1,000 to 20,000 tenants waiting, one or three levels deep. That was 374 µs before. The sweep every 4,096 turns still visits every remembered node: 6.1 to 6.5 ms with 20,000 tenants, about 1.5 µs a turn averaged.

**The limit that remains.** Whoever may create tenants directly under the root adds one top-level share each. T4 shows 1,000 fresh tenants under the root give the victim 0.1 % of turns and a wait of 1,003 turns.

**Cases in `nextgen debug fairq --tree`.** It is in the new file `cmd/nextgen/debug_fairq_tree.go`. It drives the real queue turn by turn with `WaitIn` and checks every request against the bound.

| Case | Result |
|---|---|
| T1 closed-loop runaway of 1 to 8 writers | 3 turns for the victim in another tenant; k + 2 in the same tenant with one actor per writer |
| T2 rotation over 16, 64, 256 sub-tenants of the runaway's tenant | 3 turns, 50 % |
| T3 10, 100, 1,000 fresh tenants under the attacker's tenant | 3 turns, 50 % |
| T4 the same directly under the root (the limit) | 13, 103, 1,003 turns; 8.3, 1.0, 0.1 % |
| T5 random load three levels deep, 20,000 requests, 144 tenants | 0 over the bound |
| T6 cost of `End` | above |

The timed cases in `nextgen debug fairq` still pass: newcomers at most 5.2 ms waiting for their turn, and the 32-writer runaway refused.

**The verifier's attacks on the new queue,** read only:
- `fairsim`: S1, S2b, S3 and S4 unchanged; S2 "broke" by design, as before.
- `fairsim2`: F1 holds; F2 and F2c give N + 2, now the stated bound; F3 0.1 % at the top level, the stated limit; F4 as above; F6 1.0 to 1.1 µs a turn. F5's "broke" is measured against the old, false statement.
- In the pod, `fair` and `fair2` hold, with and without the admission change.

**For the main builder: the admission call site.** I did not edit `internal/admission`. Admission still calls `Wait`, so every tenant sits directly under the top, and N3 is fixed only once this change lands. In `internal/admission/admit.go`:
- Add `"slices"` to the imports.
- In `func (a *Admitter) run`, replace `t, err := a.q.Wait(ctx, key)` with `t, err := a.q.WaitIn(ctx, a.ancestors(ctx, key.Tenant), key)`.
- Add:

```go
// ancestors are a tenant's ancestors from the root down, the root included and the tenant
// left out, for the fair queue. A tenant it cannot read goes directly under the queue's top.
func (a *Admitter) ancestors(ctx context.Context, tenant ident.ID) []ident.ID {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return nil
	}
	defer v.Close()
	var up []ident.ID
	t, err := v.TenantByID(tenant)
	for i := 0; err == nil && t.Parent != t.ID && i < 64; i++ {
		if t, err = v.TenantByID(t.Parent); err == nil {
			up = append(up, t.ID)
		}
	}
	slices.Reverse(up)
	return up
}
```

Both `turn` and `Decide` go through `run`, so both are covered. The root's parent is itself, so the root sits at the top. The change was built and run in the pod as a binary outside the repository (`nextgen-tree`): `stage1.sh` passed with it, step 10 at 6.8, 6.2, 8.3 and 9.6 ms. The cost is one read per changeset before it queues. A cache of each tenant's path, kept fresh by the tenant changes, would remove that read.

### B. A third database check: `--db-check rebuild`

**The problem (N1).** `integrity_check` cannot see table pages that reverted to an older valid copy. No structural check can.

**The rule.**
- With `rebuild`, the member trusts `state.db` only after a clean stop that it can verify.
- Otherwise it rebuilds `state.db` from the newest verified log snapshot plus the log, by the existing rebuild path.

**The marker.** The new file `internal/store/member/clean.go` holds the code. The marker is a file `CLEAN` in the member's directory, holding the applied index and term, the size of `state.db`, and its SHA-256.
- **At a clean stop,** `Close` writes the marker after the database connections close without error:
  - it checks that no non-empty `-wal` is left;
  - syncs `state.db` and hashes it;
  - writes the marker to a temporary file, syncs it, renames it and syncs the directory.
- **At start,** the member takes the marker and removes it, syncing the directory, before `state.db` is opened. So the marker never outlives a run that writes. It trusts `state.db` only if all of these hold:
  - the marker was there;
  - there is no `-wal`;
  - the size and the SHA-256 match;
  - the applied index and term in the database match the marker.

  If any fails, the member rebuilds.
- **After a clean stop,** no page check runs. The hash covers every byte.
- **Status** shows `last_stop`, and the server prints `last stop: clean` or `not clean: <why>`.

**Why the hash.** The verifier's `dbdamage` damages `state.db` after a clean stop. A marker alone would vouch for those pages; the hash catches them.

**What a lying disk can still do:**
- **Lose the marker's removal** after a start, together with every later write to `state.db`. The database is then exactly the clean-stop copy the marker describes, which is correct; the log replays the rest.
- **Lose the marker's removal but keep some later writes.** The hash no longer matches, and the member rebuilds.
- **Lose the marker itself.** The member makes a needless rebuild, which costs time only.
- **Lose or revert log entries or the snapshot.** That is outside the marker's reach. The snapshot's own SHA-256 is checked before a rebuild uses it, and the log's checks are unchanged.

**The `dbdamage` cases.** These were run in the pod in three variants:
- `full`, the default then;
- `rebuild` with the damage done after a clean stop, so the marker is present;
- `rebuild` with the marker removed, as after a crash.

| Case | full (the default then) | rebuild, marker present | rebuild, no marker |
|---|---|---|---|
| stale table pages (pages 81, 82) | **serves wrong state** (58 and 2 lines differ): N1 | rebuilds, correct | rebuilds, correct |
| older copy with `store_meta` edited (N4) | **serves wrong state** (61 lines) | rebuilds, correct | rebuilds, correct |
| older copy, forked | **serves wrong state** (2 lines) | rebuilds, correct | rebuilds, correct |
| stale `store_meta` page (page 2) | serves correct state, but `failed_entries` reads 61 | rebuilds, correct | rebuilds, correct |
| zeroed index page, truncation, stale `-wal`, other pages | rebuilds | rebuilds, correct | rebuilds, correct |
| killed during a write (control) | rebuilds | rebuilds, correct | rebuilds, correct |

None of the cases was refused. Every rebuild came from a snapshot whose SHA-256 checked.

**Start times after an unclean stop.** These were measured in the dev pod with `scripts/dbstart.sh`, which is new.
- **The databases.** `state.db` is inflated with the 18, 181 and 907 MB seeds from "Fixes after verification", copied in under the prefix `spike_`. A log snapshot is taken first.
- **The log suffix.** Updates to 8 workloads, one changeset each, build a suffix of 5,000 entries (the usual size: the mean between snapshots at the default `--snapshot-every` of 10,000) or 10,000 (the largest). Then the server is killed with -9.
- **The two times.** "Ready" is the server answering. "Caught up" is applied reaching the last entry.

| state.db | suffix | full: ready (check) | quick: ready (check) | rebuild: ready | rebuild: clean stop, then start |
|---|---|---|---|---|---|
| 24 MB | 5,000 | 1.15 s (0.87 s) | 1.07 s (0.79 s) | 2.31 s | 0.05 s, 0.28 s |
| 32 MB | 10,000 | 1.41 s (1.13 s) | 1.33 s (1.04 s) | 4.26 s | 0.06 s, 0.28 s |
| 178 MB | 5,000 | 10.7 s (10.4 s) | 11.0 s (10.7 s) | 2.61 s | 0.17 s, 0.35 s |
| 190 MB | 10,000 | 9.5 s (9.2 s) | 9.5 s (9.2 s) | 4.93 s | 0.20 s, 0.39 s |
| 863 MB | 5,000 | 45.0 s (44.7 s) | 46.6 s (46.3 s) | 2.84 s | 0.62 s, 0.71 s |
| 871 MB | 10,000 | 48.1 s (47.8 s) | 45.8 s (45.5 s) | 4.77 s | 0.59 s, 0.73 s |

"Caught up" came within 0.03 s of "ready" in every run.

**What the numbers mean.**
- **The page checks ran over a cold page cache.** Each trial starts from a fresh copy of the directory, and a fresh copy's pages were not in the cache. The same is true after a real crash and reboot. Over a warm cache, the same 181 MB seed took 0.83 s for `full` and 0.37 s for `quick`. Run directly on that seed, the first check after a copy took 8.7 to 9.4 s, whichever kind it was. Cold, `quick` saves nothing, because both checks read every page in tree order. That `cp` leaves the copy out of the cache is an inference from these times; I did not trace it.
- **`rebuild` costs the replay of the suffix,** about 0.45 s per 1,000 entries here. It also costs a sequential read and copy of the snapshot, which grows slowly with size: 2.3, 2.6 and 2.8 s at 5,000 entries.
- **Where the costs cross.** At 18 MB `rebuild` is slower than the checks. From 181 MB it is faster than either check, and at 907 MB about ten times faster. These are small `load`-style changesets; larger entries replay more slowly.
- **The clean path costs a hash of `state.db` twice:** once at the stop and once at the start. At 907 MB that was 0.6 s and 0.7 s, both with a warm cache. A start after a clean shutdown and a reboot reads the file cold, sequentially. I did not measure that case.

**Runs, in the pod at `/work/stage1-fix2`:**
- `stage1a.sh`: PASS.
- `stage1.sh`: PASS, step 10 at 10.0, 9.8, 11.3 and 9.9 ms.
- `stage1.sh` with the admission change: PASS.
- `fair` and `fair2`: hold, as above.
- `dbdamage` in three variants: as above.
- `dbstart.sh`: exit 0.

**Files.**
- New:
  - `internal/store/member/clean.go`;
  - `cmd/nextgen/debug_fairq_tree.go`;
  - `scripts/dbstart.sh`.
- Changed:
  - `internal/fairq/fairq.go`, rewritten;
  - `internal/store/member/member.go`, for the rebuild option, `last_stop` and writing the marker at close;
  - `internal/store/store.go`, for the `last_stop` field;
  - `cmd/nextgen/server.go`, for the flag's help text and the `last stop` line;
  - `cmd/nextgen/debug_fairq.go`, for the `--tree` flag.

**Builds outside the repository,** in the session's scratch space:
- `nextgen-tree`, with the admission change applied to a copy of the tree;
- `nextgen-rebuild`, a wrapper that adds `--db-check rebuild` and can remove the marker first.

No dependency was added.

### The default, and the reruns

**`rebuild` is the default database check** for the member and the server, by the coordinator's decision on the numbers above. It was the only setting that served correct state in every `dbdamage` case.
- **Where it is set:** `member.Options.DBCheck` and `nextgen server --db-check`. `kvmember` has no such flag and takes the member's default.
- **Status:** `status` shows `db_check` and `last_stop`.
- **Damage after a clean stop:** when the hash no longer matches, the member reports it as damage, so the server prints `database check (rebuild) found damage, so the database was rebuilt: state.db changed after the clean stop`.
- **No second check of the snapshot's copy:** under `rebuild`, the page check that the other settings run on the snapshot's copy after a rebuild is skipped. `SnapshotData` checks the snapshot's SHA-256 before the copy, which covers every byte.
  - The first rerun of `stage1.sh` failed without this: the member refused to start with `unknown database check "rebuild"`.
- **Step 1 of `stage1.sh`** now accepts the damage line from any check.
- **The admission call site:** `internal/admission/admit.go` now calls `WaitIn` with the tenant's ancestors. The lines are exactly those given above and nothing else: the `slices` import, the call in `run`, and the method `ancestors`.

**A start after a clean stop, read cold.** `scripts/dbstart.sh` now also copies the cleanly stopped directory and starts from the copy. The hash then reads a file the server has not read; whether the kernel kept the copied pages cached is discussed below the table. `MODES` picks the checks; this run used `MODES=rebuild SUFFIXES=5000`.

| state.db | hash and start, warm | hash and start, fresh copy | rebuild after kill -9, suffix 5,000 |
|---|---|---|---|
| 24 MB | 14 ms, 0.31 s | 16 ms, 0.29 s | 2.20 s |
| 178 MB | 103 ms, 0.43 s | 126 ms, 0.42 s | 2.42 s |
| 864 MB | 482 ms, 0.78 s | 550 ms, 0.82 s | 2.87 s |

**What the cold numbers mean.**
- **The hash reads the file sequentially,** at about 1.6 GB/s here, so a cold read costs little more than a warm one.
- **The fresh copy was cold for the page checks.** They read in tree order and were 10 to 20 times slower on a fresh copy.
- **I could not verify that it was cold for the hash.** The pod cannot drop the page cache, so a sequential read of a fresh copy may still have been served partly from the cache. On a slower disk, the hash costs one sequential read of `state.db`, about its size divided by the disk's read rate.

**The largest log suffix, and the start time it bounds.**
- **What sets the suffix.** The member asks for a log snapshot once the applied index passes the last snapshot by `SnapshotEvery`, which defaults to 10,000. The snapshot runs off the apply loop, so entries keep applying while it is written.
- **The largest suffix** is therefore about 10,000 plus the entries applied while one snapshot is written. Taking a snapshot took 0.2, 0.9 and 4.5 s at 18, 181 and 907 MB. Admission gives one turn at a time, at a p50 of about 3.9 ms in step 10, so about 250 changesets a second. This is an inference from those two measurements: the largest suffix is about 11,200 entries at 907 MB.
- **The start time it bounds.** At the replay rate measured here, about 0.45 s per 1,000 small changesets, plus the copy of the snapshot, that bounds a start after an unclean stop at about 5.5 s at 907 MB. Measured at 10,000 entries: 4.3 to 4.9 s at every size.
  - Larger changesets replay more slowly. The bound scales with the bytes in the suffix, not the count.
  - A snapshot that keeps failing lets the suffix grow without limit. Its failure is logged; nothing caps the suffix.
- **A smaller interval is not worth its copies at these sizes.** Each log snapshot writes a whole copy of `state.db`: 858 MB every 10,000 entries at the largest size, about 86 KB per entry against entries of a few hundred bytes.
  - Halving the interval saves at most about 2.3 s of the worst start, and doubles that writing and its sync.
  - It is worth revisiting only if changesets grow large enough that the replay of 10,000 dominates a start. The interval is unchanged.

**Reruns, in the pod at `/work/stage1-fix3`, with `rebuild` as the default and admission through `WaitIn`:**
- `stage1a.sh`: PASS.
- `stage1.sh`, whole: PASS.
  - **Step 1, the zeroed page:** `database check (rebuild) found damage, so the database was rebuilt: state.db changed after the clean stop ...`, then rebuilt from the snapshot with the seed and demo there.
  - **Step 10:** (a) 7.4, (b) 7.9, (c) 8.0 and (d) 8.2 ms against bounds of 66 to 78 ms.
- **The verifier's `fair2`,** against the tree as it stands: G2 with 0, 100 and 1,000 fresh tenants under the attacker's own tenant held the victim to 4.8, 11.8 and 30.4 ms, at 1, 2 and 4 entries ahead. G1 holds for writers of 1 to 8.
- **The verifier's `dbdamage`,** with the default: "the claim held". Every stale page was rebuilt with correct state, and none was served wrong.

### The log's torn tail (the verifier's stage 2 finding 2)

**The finding.** After a kill, a last log segment damaged in the middle was taken for a torn tail. The member cut it there, rebuilt, and served state that had lost committed entries.

**The rule now, in `internal/store/raftlog`.** A torn tail is only the last, incomplete record of the last segment. `OpenSynced` refuses to start, naming the segment and offset, in two cases:
- **Complete records follow the bad one.** A complete record with a valid checksum follows the first bad record, at any offset after it. The search is bounded at 256 MiB of checksum work; past that bound the log is refused.
- **The cut would lose synced entries.** The log would end below an index the member has other proof was synced. The member passes the applied index of a clean-stop marker, if one is there.

The log's snapshot proves nothing about entries after it, so it is not that proof. A cut is now made only after both checks pass.

**What remains undetectable.** Damage that removes every record after some point looks exactly like a torn tail on one member: `dbdamage2` L2 after a kill, where the segment is cut to 60 %, still rebuilds and serves the shorter log. With three members, the entries are still on a majority. Raft does not let a member that lost them win an election without them, and the leader sends them back. If the damage also removed the member's last vote record, it could vote twice in one term; Raft's own safety assumes that record is durable. (This is inference about the clustered case; only one member was run.)

**`dbdamage2` in the pod,** the verifier's driver built from `verify/attack` against the working tree:

| Case | After a clean stop | After a kill |
|---|---|---|
| L1, one byte flipped at 60 % | refused | refused (was: served wrong state) |
| L2, cut to 60 % | refused: "the log ends at index 75 ... but index 120 is known to have been synced" | serves wrong state, 100 of 251 lines: the stated limit |

- **Why the driver was run directly.** `run.sh` exports a commit with `git archive`, and this fix is not committed.
- **Two other cases still break.** M6 and M7 serve wrong state: there, `CLEAN` itself was rewritten to match a damaged or forked `state.db`. That is a forged marker, which the marker cannot detect. It is outside this fix.

**Reruns.** `stage1a.sh` and `stage1.sh` passed in the pod, once each.


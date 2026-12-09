# Stage 2: sessions and evidence, on the fake node

> **Where the code is.** Under `experiments/first-build/`, beside stage 1. Paths below (`cmd/`, `internal/`, `scripts/`, `examples/`) are relative to that folder.

- **Status:** Plan for implementers, to build after stage 1 passes. The owner confirms the decisions at the end and may overturn the assumed choices.
- **Scope:** [build-plan.md](../../../docs/build-plan.md) stage 2, until `scripts/stage2.sh` runs the stage's eight "Done when" steps and a ninth: the control plane returns from a long pause.
- **Planned against:** [stage1b.md](stage1b.md), its interfaces and its build log, and the code of stage 1a and slices 2 and 5 as they stand.
- **Verified against:**
  - Go 1.26 `net/http` (Context7, pkg.go.dev):
    - `ResponseController.Hijack` returns the `net.Conn` and a `bufio.ReadWriter`. The reader "may contain unprocessed buffered data from the client", and the connection "may have read or write deadlines already set", which the caller must clear. HTTP/2 does not support hijacking.
    - A client's successful "101 Switching Protocols" response has a `Body` that also implements `io.Writer` (Go 1.12 and later). It exposes no deadlines, so the agent writes the request on its own `net.Conn` instead (below).
    - The alternative: unencrypted HTTP/2 through `Protocols.SetUnencryptedHTTP2` (Go 1.24 and later), where "the Go HTTP server always permits concurrent reads and responses", and `ResponseController.EnableFullDuplex` for HTTP/1.
  - `etcd-io/raft` (Context7; current documentation, since v3.7.0 is not indexed on its own) and stage 1a's `member.go`:
    - With `PreVote`, a campaign first sends pre-votes for term + 1 without raising its term. A single voter grants its own pre-vote, then `becomeCandidate` raises the term.
    - The candidate's own vote counts "once the vote has been durably persisted". So the new term is in the saved `HardState` before the member leads.
    - Stage 1a sets `PreVote: true` and calls `Campaign` at start until it leads, and `Status().Term` reads `HardState.Term`.
    - So every start of the control plane leads at a higher term than any earlier start. Session numbers rest on this.
  - `go help build`, Go 1.26.5 on the laptop:
    - `-overlay file` takes a JSON object whose `Replace` field maps a source path to the file that stands in for it.
    - Overlays do not reach binaries run through `go run` or `go test`, and files under `GOMODCACHE` cannot be replaced. Step 8 uses `go build` only, on files in this module.
  - No new dependency. `go.mod` does not change.

## What it is and is not

**What it is:**
- Node agents hold sessions with the control plane over one connection per node, in a protocol defined once as Go types.
- A scheduler and one derivation turn each workload into one instance on a node.
- Every choice a controller makes is a decision, admitted through stage 1's admission and fair queue: placements, instances, outcomes, the start and end of each diagnosis, and the record of which agent holds a node.
- Evidence from nodes is counted only under stated rules. Outcomes converge, fail or are superseded. Seven diagnoses are declared on the workload kind, and five of them show in step 1.
- The view and explain read all of this back. Deletion completes into a tombstone.
- A fake node plays the agent's part from a script.

**What it is not:**
- No real runtime: no images, sandboxes or probes (stage 4).
- No subscriptions for tenants (stage 3).
- No placement across nodes, no moves and no cut-off behaviors. Several node names exist only to test sessions.
- No TLS, no node keys and no compression.

**ADR sentences this code tests.**
- ADR 0003: "Its kind declares which facts it copies."
- ADR 0008: "Deletion is a retirement with an outcome", "A tombstone outlives the object", and the two open items decided by assumed choices 10 and 11.
- ADR 0014: "The control plane orders each node's sessions, and the order survives a control-plane restart", and the open second-agent item (assumed choice 9).
- ADR 0017: diagnoses with "a stable code, typed facts, a root cause followed across objects, and a fix", and the scenario "a process that becomes ready and then crashes, which is not reported as exiting on start".
- ADR 0028: every decision bullet, the scenarios from "a late healthy report" to "a process that crashes a few seconds after each time it becomes ready", and the three open items (assumed choice 8 for the first).

## Stage 1 interfaces this stage depends on

Each is named as stage 1b's plan defines it, with the departures its build log records.

| Package | What stage 2 uses |
|---|---|
| `internal/rev` | `Gen`, `Revision` (with `Next`), `Index`, their text forms and `Compare` |
| `internal/ident` | `ID`, `New`, `Parse`, `Time` (a changeset's commit time for the progress deadline), `Compare`, `MarshalText` |
| `internal/kinds` | `KindRev` (with `Copies`, from slice 2), `Field`, `Type`, `FieldID`, `Value`, `Validate`, `CheckKind`, `Seed`, `SeedSet`, `ReleaseReads`, `Rejection`, `Equal` |
| `internal/entry` | `Entry`, `Type`, `Op`, `Row`, `Ref`, `RefSet`, `Obligation` (2, belongs to), `Request`, `Encode`, `Decode`, `Canonical` (which already leaves out decision rows), `Hash`, `Names` |
| `internal/store` | `Store`: `Commit`, `Read`, `Subscribe`, `History`, `AsOf`, `Status`. `View`: `Index`, `Tenant`, `TenantByID`, `Kind`, `KindRev`, `Object`, `ObjectByID`, `List`, `Referrers`, `Waiting`, `Request`, `Changesets`, `Outcomes`. `Object`, `State`, `Change`, `Filter`, `Budget`, `ErrNotFound`, `Names` |
| `internal/authz` | `Principal` (its `Controller` field), `Writer`, `Actor`, `Tokens`, `LoadTokens`, `AddToken`, `Authorizer`, `AdminOnly`, `Op` |
| `internal/fairq` | `Queue`, `Key`, `Wait`, `Turn.End`, `OverShare`, `Stats` |
| `internal/admission` | `New`, `Run` (the ready signal), `Plan`, `Apply`, `Approve`, `Rejected`, `Result`, and the planned `Decide` |
| `internal/api`, `internal/cli` | the server, bearer authentication, `nextgen.addr`, the test hook, the command table, `--field` output, exit codes 0 to 4 |
| `internal/crashpoint` | `Arm`, `Hit`, `Check`, and the `reply-before` point armed by `test crash` |
| `internal/store/member` | nothing directly. The term reaches stage 2 through `store.Status` (below). |

**What stage 2 adds to them.** Each addition is listed under its package in "Exported interfaces". In short:
- `kinds`: the seed's decision kinds take their stage 2 fields, a new `node_session` kind, and `KindRev.Diagnoses`.
- `entry`: the type `decision`, the op `tombstone`, and a `Decision` record.
- `store`: state `Retired`, `View.Belonging`, `View.ByIndex`, `View.Decisions`, a `store_decisions` table, and `Status.Term`.
- `admission`: `Decide`. `Apply` marks earlier outcomes superseded in the same entry, and `Plan` shows what the derivation makes.
- `authz`: node principals.
- **A seed change.** It needs a fresh store, which is allowed until v0.1.0. `scripts/stage1.sh` step 1 counts seven kinds and must count eight, in the same commit as the seed.

## Package layout

| Package | What it holds |
|---|---|
| `internal/nodeproto` | The protocol's schema (`schema.go`, every message in one file), the frame codec, `Conn`, `Dial`, `Accept`, `SchemaHash` and `Check`. Imports `ident` and `rev` only. |
| `internal/runclock` | The running clock, which stops while the process does not run. Imports nothing of this module. |
| `internal/timing` | Every duration of this stage, real and scaled, in one struct. |
| `internal/session` | The session registry: opening sessions, session numbers, agent incarnations, expiry, the connection loop. |
| `internal/evidence` | The observed store, held in memory on the leader: which reports count, readiness, freshness, late reports, readiness changes, and `Classify`. |
| `internal/derive` | The one derivation, from a workload to its instance, with each field's effect. Pure. |
| `internal/controllers` | The `instances`, `outcomes`, `diagnoses` and `retirement` controllers, the work queue and the damping bucket. They write only through `admission.Decide`. |
| `internal/diag` | Diagnosis declarations: checking facts and rendering messages. Imports `kinds` only. |
| `internal/view` | The view of a workload, and explain. |
| `internal/fakenode` | The fake node: the script, the simulation, the state directory, the agent loop and the one-shot report. |
| `cmd/nextgen` | Adds the mode `fake`, the commands `view`, `explain`, `decisions` and `node`, and `debug protocol` and `debug clock`. |
| `scripts/stage2.sh`, `examples/stage2/` | The demonstration and its changesets. |

**The fake node shares only the schema with the control plane.** `internal/fakenode` may import `nodeproto`, `timing`, `ident` and `rev`, and nothing of `store`, `admission`, `session`, `evidence`, `controllers` or `view`. The script checks this with `go list -deps` when it builds, as stage 1 checks the store's boundary. The stage 4 agent follows the same rule. Step 8 is honest only because of it.

## The node protocol

### The schema, defined once, as shared Go types

The messages are Go structs in `internal/nodeproto/schema.go`. The control plane (`session`, `evidence`), the fake node and the stage 4 agent import that one package. The JSON tag on each field is its name on the wire.

**Why shared Go types.**
- Everything is one module and one binary, so the compiler is the check:
  - A field renamed in Go breaks every reader and writer on both sides until both change.
  - A tag renamed changes the wire name for both sides at once, because both encode the same struct.
- The prototype's failure was a string-keyed map: the agent wrote `ipv4` and the control plane read `ipv4_accepting`, and a diagnosis silently stopped. Typed structs cannot express that.

**Why not generate the code.**
- Protobuf would add a second schema language beside the kinds' own type system, with field numbers to keep in step, as the research note warns ([node-edge-open-questions.md](../../../docs/research/node-edge-open-questions.md), section 1).
- Generating the messages from kinds would need a code generator that nothing else needs yet.
- The format byte on every frame lets a binary encoding generated from kinds replace JSON later, without changing the messages' shape.

**Four rules, checked by `nodeproto.Check` (`nextgen debug protocol --check`, run by step 8):**
1. Every exported field has a JSON tag in lower snake case.
2. No `any`, interface, `json.RawMessage` or `map[string]any`. Maps are keyed by string and hold typed values.
3. No `omitempty` on a scalar that is not a pointer, so `false` and `0` are never confused with "absent".
4. `Msg`, the frame union, has exactly one pointer field per message, and a decoded frame must set exactly one.

**Skew between releases.** Within one build the two ends cannot disagree. Across builds, `SchemaHash` is a SHA-256 over each message's wire names and types, walked by reflection in a fixed order. The agent sends it when a session opens, and the control plane refuses a different hash with `S0105`. Stage 2 accepts only its own hash. The capability table that would accept the previous release comes with upgrades.

### The transport

**Decided: an HTTP/1.1 Upgrade on the server's existing listener, then length-prefixed frames on the raw connection.**
- The agent sends `GET /v1/node/connect` with `Connection: Upgrade`, `Upgrade: nextgen-node/1` and `Authorization: Bearer <node token>`.
- The server checks the token, hijacks the connection, clears its deadlines, writes `101 Switching Protocols`, and reads frames through the hijacked `bufio.Reader`, since the agent may already have sent its first frame.
- The agent dials TCP itself and writes the request with `Request.Write`. It reads the reply with `http.ReadResponse`, then reads frames from the same `bufio.Reader`. This keeps `SetReadDeadline` on its own `net.Conn`, which the standard client's 101 body does not offer.
- **A frame** is one format byte (1 for JSON), a 4-byte big-endian length, then the payload. A frame over 4 MiB closes the connection.
- **One connection per node, always dialled by the agent**, as research recommends.

**Why not HTTP/2 now.**
- One full-duplex stream is all stage 2 needs. HTTP/2 would add flow control and stream management, and on loopback without TLS it would also need unencrypted HTTP/2 on both client and server.
- Requests to the node (logs, exec), which want more streams on one connection, are not built.
- The frames are the same either way, so moving to HTTP/2 over TLS 1.3 later changes only `Dial` and `Accept`.
- **Cost:** some proxies strip `Upgrade`, which research says HTTP/2 passes. It does not matter on loopback, and it is listed under "Not handled".

### Messages

Seven messages, in `schema.go`:

| Message | Direction | Carries |
|---|---|---|
| `Hello` | agent → control plane, first frame | node name, agent incarnation, agent version, capability (1), schema hash, the full inventory |
| `Welcome` | control plane → agent | the session number, keepalive interval, silence timeout, reconnect backoff base and cap, tick 0 |
| `Refused` | control plane → agent, then close | code, message, retry after, and whether to stop every instance |
| `Assign` | control plane → agent | the session, a version that counts up within the session, and every instance the node should run |
| `Report` | agent → control plane | the session, a sequence number, the last keepalive tick received, the assignment version applied, whether the list is full, and one entry per execution |
| `Ack` | control plane → agent | the session, the sequence number, and refusals per instance |
| `Ping` | control plane → agent | a tick that counts up within the session |

- **The whole assignment set goes down on every change.** A node holds tens of instances in stage 2. Deltas against the version and fetching bodies on demand come later. The version is there from the start, so the agent's side will not change when they do.
- **Reports.** The agent sends one in answer to each `Ping` and one on each change of an execution, at most one per 50 ms. Every report carries every execution the agent holds, so each report is a full inventory.
- **A repeated or lower sequence number is a duplicate.** It is acknowledged and ignored. A new session starts at 1, and the agent drops unacknowledged reports from the old one.

### Exported interfaces: `internal/nodeproto`

```go
const Format byte = 1          // JSON
const Capability = 1
const MaxFrame = 4 << 20

type SessionNo struct {        // ordered by Gen, then Term, then N; shown "1.5.3"
	Gen  rev.Gen `json:"gen"`
	Term uint64  `json:"term"`
	N    uint64  `json:"n"`
}
func (a SessionNo) Compare(b SessionNo) int

type Msg struct { // the frame union: exactly one field is set
	Hello   *Hello   `json:"hello,omitempty"`
	Welcome *Welcome `json:"welcome,omitempty"`
	Refused *Refused `json:"refused,omitempty"`
	Assign  *Assign  `json:"assign,omitempty"`
	Report  *Report  `json:"report,omitempty"`
	Ack     *Ack     `json:"ack,omitempty"`
	Ping    *Ping    `json:"ping,omitempty"`
}

type Hello struct {
	Node        string      `json:"node"`
	Incarnation ident.ID    `json:"incarnation"`
	Agent       string      `json:"agent"`      // version
	Capability  int         `json:"capability"`
	Schema      string      `json:"schema"`     // "sha256:..."
	Inventory   []Execution `json:"inventory"`
}
type Welcome struct {
	Session        SessionNo `json:"session"`
	PingMs         int64     `json:"ping_ms"`
	SilenceMs      int64     `json:"silence_ms"`       // the agent reconnects after this long without a frame
	ReconnectMs    int64     `json:"reconnect_ms"`     // backoff base, doubling, full jitter
	ReconnectCapMs int64     `json:"reconnect_cap_ms"`
}
type Refused struct {
	Code         string `json:"code"`           // S0101 to S0105
	Message      string `json:"message"`
	RetryAfterMs int64  `json:"retry_after_ms"`
	StopAll      bool   `json:"stop_all"`       // S0102: stop every instance, then exit
}
type Assign struct {
	Session   SessionNo    `json:"session"`
	Version   uint64       `json:"version"`
	Instances []Assignment `json:"instances"`
}
type Assignment struct {
	Instance      ident.ID          `json:"instance"`
	Name          string            `json:"name"`          // "api/0"
	Workload      ident.ID          `json:"workload"`
	WorkloadName  string            `json:"workload_name"` // the fake node's script is keyed by it
	Generation    int64             `json:"generation"`
	Placement     ident.ID          `json:"placement"`
	Image         string            `json:"image"`
	Command       []string          `json:"command"`
	Port          *int              `json:"port"`
	Memory        int64             `json:"memory"`
	Env           map[string]string `json:"env"`
	Lifecycle     string            `json:"lifecycle"`
	ReadyWithinMs int64             `json:"ready_within_ms"` // live: read from the workload, not the placement
	StopGraceMs   int64             `json:"stop_grace_ms"`
}
type Report struct {
	Session       SessionNo   `json:"session"`
	Seq           uint64      `json:"seq"`
	Echo          uint64      `json:"echo"`           // the last Ping tick received; 0 is the Welcome
	AssignVersion uint64      `json:"assign_version"`
	Executions    []Execution `json:"executions"`
}
type Execution struct {
	Instance       ident.ID     `json:"instance"`
	Generation     int64        `json:"generation"`
	State          string       `json:"state"`           // "pulling" | "running" | "exited" | "failed" | "stopped"
	UpMs           int64        `json:"up_ms"`           // how long the main process has run, on the agent's clock
	Ready          bool         `json:"ready"`           // the agent's judgment: up at least MinUp and every declared port accepting
	ReadyForMs     int64        `json:"ready_for_ms"`    // continuous, on the agent's clock
	EverReady      bool         `json:"ever_ready"`      // in this execution
	MaxReadyForMs  int64        `json:"max_ready_for_ms"`
	PortsAccepting []PortResult `json:"ports_accepting"` // step 8 renames this field
	Listening      []int        `json:"listening"`
	Exit           *Exit        `json:"exit"`
	MemoryLimit    int64        `json:"memory_limit"`
	MemoryPeak     int64        `json:"memory_peak"`
	PullError      string       `json:"pull_error"`
	Output         []string     `json:"output"`          // the last five lines
}
type PortResult struct {
	Port      int    `json:"port"`
	Accepting bool   `json:"accepting"`
	Error     string `json:"error"`
}
type Exit struct {
	Code      int    `json:"code"`
	OOMKilled bool   `json:"oom_killed"`
	Process   string `json:"process"`
	RanMs     int64  `json:"ran_ms"`
}
type Ack struct {
	Session SessionNo     `json:"session"`
	Seq     uint64        `json:"seq"`
	Refused []ItemRefused `json:"refused"`
}
type ItemRefused struct {
	Instance ident.ID `json:"instance"`
	Code     string   `json:"code"`  // E0102 | E0106
	Message  string   `json:"message"`
}
type Ping struct {
	Tick uint64 `json:"tick"`
}

type Conn struct{ /* net.Conn and its bufio.Reader; unexported */ }
func (c *Conn) Send(m Msg) error
func (c *Conn) Recv() (Msg, error)              // decodes, checks the union and the frame size
func (c *Conn) SetReadDeadline(t time.Time) error
func (c *Conn) Close() error
func Dial(ctx context.Context, server, token string) (*Conn, error)           // agent side, the upgrade by hand
func Accept(w http.ResponseWriter, r *http.Request) (*Conn, error)            // server side: hijack, clear deadlines, 101
func SchemaHash() string
func Check() []string // rule violations; empty is ok
```

`Conn` is the only path to the bytes. No other package decodes protocol JSON.

## Sessions

### Session numbers

A session number is `(recovery generation, Raft term, counter)`, compared in that order and shown as `1.5.3`.
- The registry reads the term once, from `store.Status().Term`, when admission is ready. The counter lives in memory and starts at 1.
- Every start of the control plane leads at a higher term (verified above). So every session number issued after a restart sorts after every number issued before it, and nothing is written to get there.
- On one member the term never changes while the process runs. If it ever did, the registry would close every session.

### Agent incarnations, and where the order lives

Numbering sessions by term cannot stop prototype break 11 on its own. After a restart, a replaced agent dials first and gets a new, higher number. Nothing in memory says it was replaced, because the memory is gone.

**An agent incarnation** is an identity the agent makes once and keeps in its state directory. The agent holds a lock on that directory, so two processes cannot share an incarnation. An agent restart keeps its incarnation. A reinstalled machine gets a new one.

**Decided: the order lives in the log, in two parts.**
- Within one incarnation, sessions are ordered by their numbers. The term needs no write, and it is itself durable in the log's saved state.
- Across incarnations, the node's current incarnation is a decision: one `node_session` object per node, written by `controller:sessions` only when it changes. That happens at a node's first join, and when a new incarnation takes the node over after the old session expired (assumed choice 9).
- The record also lists the last eight incarnations it replaced. A Hello from one of them is refused with `S0102 replaced` and told to stop its instances, before or after a restart. That closes step 5. A new incarnation that is not on the list is a second agent, and waits (`S0101`).

**Why the log, and not local state.**
- **The write rate is bounded.** A takeover needs the previous session to expire first, so there is at most one write per node per expiry period. A flapping link reconnects under the same incarnation and writes nothing.
- **It survives what local state does not.** Local durable state on one member survives a restart. It would not survive a restore or a failover, and a new leader would have to learn it from the others or from the nodes.
- **Rejected: writing every session open to the log.** A link that flaps would make the session controller a runaway writer, and the term already orders sessions of one incarnation.

### Opening a session, in order (`session.Registry.Serve`)

1. The API's upgrade route has turned the bearer token into a principal with `Node` set (401 otherwise) and called `nodeproto.Accept`.
2. The first frame must be a `Hello` within 5 s, or the connection closes.
3. `Hello.Node` must be the token's node: otherwise `S0103`.
4. `Hello.Schema` must equal `SchemaHash()`: otherwise `S0105`.
5. Admission must be ready: otherwise `S0104`, retry after 200 ms.
6. A mutex per node, then the recorded incarnation:
   - **None.** `Decide` inserts `node_session` (a first join).
   - **The same incarnation.** No write. An open session of that incarnation is closed and replaced by the new one.
   - **An incarnation the record lists as replaced:** `S0102`, with `stop_all`.
   - **Another incarnation, while the recorded one's session has not expired** (below): `S0101`, with retry after the time left.
   - **Another incarnation, after it has expired:** `Decide` updates `node_session` (a takeover), adding the old incarnation to `replaced`.
7. The registry issues the session number and sends `Welcome`, then `Assign`.
8. The registry hands the Hello's inventory to evidence as the session's first report.

**Refusal codes and their text:**
- `S0101`: `node fake-d has a live session 1.7.1 from another agent (incarnation <id>); a second agent waits until it expires, 2.4 s from now`.
- `S0102`: `this agent (incarnation <id>) was replaced on node fake-c by incarnation <id> at 1.42; stop every instance`.
- `S0103`: the token's node is not the node named.
- `S0104`: not ready, retry after.
- `S0105`: `the agent speaks protocol schema sha256:<a>, the control plane sha256:<b>`.

**The connection loop.**
- A reader passes each report to evidence and sends an `Ack`.
- A writer sends a `Ping` every keepalive interval, and an `Assign` when the node's set changes.
- Every frame read sets `last heard`, on the running clock.
- A connection silent for three keepalives is closed. Its session stays current until it expires or is replaced, waiting for the agent to reconnect.
- The agent's `Dial` gives up after the silence timeout. Connections that queue in the listen backlog while the control plane is paused are served in order once it runs. Each Hello of the same incarnation replaces the one before, so the agent's newest connection wins, with no write.
- **Placeable nodes** are those whose current session has an open connection.

## The long-pause rule

The control plane can stop running while nodes keep running: `SIGSTOP`, a suspended VM, 40 minutes of stolen CPU in the operating note's incident, or a kill and a restart. When it runs again, its own absence must not count against the nodes ([operating-a-small-cluster.md](../../../docs/research/operating-a-small-cluster.md), requirement 4).

### The running clock (`internal/runclock`)

- A goroutine reads the monotonic clock every 100 ms.
- If a tick arrives more than 1 s late, everything beyond 100 ms counts as paused. Running time is monotonic time since start, minus time paused.
- `Now()` first folds in any gap since the last tick, so a reading taken right after a pause never counts the pause, even before the ticker runs.
- A process start counts as a resume.
- The clock keeps `LastResume` (running time and wall time) and a list of pauses for `status`.
- Neither the tick (100 ms) nor the threshold (1 s) is scaled in the script.

```go
type Running time.Duration
func Start() *Clock
func (c *Clock) Now() Running
func (c *Clock) LastResume() (Running, time.Time) // running and wall time of the last resume or the start
func (c *Clock) Pauses() []Pause                   // start (wall), length
```

### The rule, in five parts

1. **Sessions expire on running time.** A session's deadline is the later of `last heard + Expiry` and `last resume + Grace`.
   - At a start, every node with a recorded incarnation begins "awaiting" with the deadline `start + Grace`.
   - `Grace` is `Expiry + the reconnect cap + one keepalive`. The control plane tells agents the cap in `Welcome`, so Grace follows from its own values.
2. **Freshness is real time on the control plane's clock.**
   - A report's age is the monotonic time since the control plane sent the tick it echoes. The registry keeps the last 64 tick times per session.
   - A report delayed in transit, buffered across a pause, or echoing an unknown tick is stale.
   - Stale evidence reads as **unknown**. Unknown never opens a diagnosis, counts a failure or converges an outcome.
3. **Deadlines that must survive a restart are wall time, pushed past the grace.** The progress deadline passes at the later of `commit time + ProgressDeadline` and `last resume (wall) + Grace`. The commit time is the changeset identity's time (`ident.ID.Time`).
4. **Nothing is written when a session expires.** In stage 2, expiry only lets a waiting incarnation take over, and turns its instances' evidence to unknown. Replacing instances elsewhere comes with cut-off behaviors and more than one node.
5. **Decisions rest on reports.** A lost execution, an opening diagnosis, a failure counted or a convergence each needs a counted report, and only fresh ones decide current state. After a pause, that means a report received after the resume.

### What the rule costs

- **A node that dies just before or during a pause** is noticed up to `Grace` (65 s real) after the resume, later than without the pause. In stage 2, only a takeover waits on that.
- **A control plane that pauses at least once per `Grace`, or is starved so every tick is late,** never expires a session and never fails an outcome at its deadline. `status` shows `pauses`, `last_pause_ms` and `running_lag_ms`, so this can be seen. A control plane that cannot run cannot judge.
- **A progress deadline moves later by up to `Grace`** for each resume.
- **A pause under 1 s is not detected** and counts as running time. Expiry is 30 s, so this is harmless.
- **Memory:** a ring of 64 tick times per session.

### Checked against the fencing model's assumptions

[spike-fencing-model.md](../../../docs/research/spike-fencing-model.md):
- **"Untimed proposals."** The model has no clocks and no lease, so it covers Replace now, "and so also Replace after lease, which is the same proposal made later". The long-pause rule only delays expiry and takeover, never hastens them. Delay cannot break a safety property the model proves without time.
- **The one clock assumption** (ADR 0019): "the control plane's own clock runs at close to the right rate while it waits out the lease". The running clock under-counts and never over-counts, so a wait measured on it is never shorter than the lease in real time. The assumption still holds, in the safe direction.
- **G6 (one pending proposal).** Unchanged. Decisions take the same one-at-a-time admission turn as changesets.
- **G5 (after a restore, read the copies before proposing).** The same shape appears here at the control plane's level: after a start or resume, hear the nodes before deciding against them.
- **G2 (a restarted copy resumes only under a granted configuration).** Volumes are not built. Nothing here touches it.
- **Node clocks.** No node clock is used for any judgment. `up_ms` and `ready_for_ms` are durations the agent measures, and the control plane never compares them with its own times.

### Decisions written on return

**The bound:** on its return from a pause or a restart, the control plane writes at most one decision per node, and that only when a different incarnation takes the node over after `Grace`. On top of that, it writes what fresh reports call for, exactly as it would have without the pause.
- In step 9 no node changes agent, so the bound is 0 per node.
- The one workload whose outcome was still progressing may converge: 1 decision.
- The script checks the total is at most 1, and that the 1 is that outcome converging.

## Evidence

### Which reports count

The rules, in one place (`evidence/count.go`), applied in this order:

1. **Session.** The report arrives on the connection of the node's current session and names that session. Otherwise the connection closes (`E0101`).
2. **Sequence.** Its number is above the last acknowledged. Otherwise it is a duplicate, acknowledged and ignored.
3. **Node.** Per execution: the instance is placed on this node. Otherwise it is refused (`E0102 instance <id> is not placed on node fake-b`), and the refusal is listed in the `Ack`. An unknown or retired instance is refused too (`E0106`).
4. **Generation.** The execution is at the instance's current placement generation. Otherwise it counts for nothing (`E0103`) and is kept as a late report.
5. **Live.** The workload is not retiring. Otherwise it counts only toward stopping the instance (`E0105`) and is kept as a late report.
6. **Fresh.** Only a report whose echoed tick is at most `FreshFor` old judges current state, ready or not ready. A stale one counts for nothing toward that (`E0104`), and the instance reads unknown.
7. **Events count once, fresh or not.** An exit, a pull failure, a kill for memory or a stop is a fact once it happened. It counts from any report that passes rules 1 to 4, and rule 5 for a stop.

Late reports (rules 4 and 5) are kept in memory, the last 16 per instance, for explain. Nothing about evidence is written to the log except the decisions below.

### Readiness, freshness and the settle time

- **The agent judges readiness:** the main process has run at least `MinUp` (1 s) and every declared port accepts. The control plane never extrapolates. "Ready for 9 s" comes only from a report's `ready_for_ms`.
- **An outcome converges** on one counted, fresh report showing its instance ready for the **settle time** (10 s real, 1 s in the script), at a placement generation that runs the outcome's revision. This is close to Nomad's `min_healthy_time`, which was not rechecked for this plan.
- **Why a settle time.** Without it, step 4's test has no teeth: a control plane that counted "ready since T" forward on its own clock would converge while the agent was away. With it, convergence needs a report sent after the instance had been ready that long.

### Restarts, backoff and failures in a row

- **The end of an execution** is one decision (`controller:instances`). It records the end's facts and the failures in a row, plus `backoff_ms` and `backoff_until` (wall time, from the leader's clock): the recorded backoff.
- **A restart is a new placement generation**, written once wall time passes `backoff_until`. It is one decision: a new placement row and the instance's new generation.
- **Backoff.** 5 s, doubling, capped at 5 minutes (design.md's runtime defaults). Backoff is `5 s × 2^(failures − 1)`, capped.
- **Failures in a row.** They count up on each failed end: any end of a service, or a job's non-zero exit. A lost execution at a first join or a takeover is not a failure: the node really restarted. It restarts at once, and writes its end and its restart in one entry. An execution lost from an agent that had acknowledged a set carrying it is a failure, with the usual backoff.
- **Decided: the reset rule.** Failures in a row reset to zero only when an execution has been ready continuously for 10 minutes (twice the backoff cap). The proof is a counted fresh report with `ready_for_ms` of at least 10 minutes, and the reset is one decision. A new workload revision that changes a field needing a new generation also resets them, in its restart decision.
  - A workload that fails more often than every ten minutes keeps backing off up to the cap, however briefly it was ready in between.
  - **Cost:** a workload that crashed twice and then recovered waits the full ten minutes before its next crash is treated as a first. The script scales it to 60 s.
- **Exits on start, or after being ready.** This comes from the agent's `ever_ready` for that execution, not from how long it ran. The prototype used "under 10 s", and called a crash 4 s after ready "exits on start".

## Decisions

### Admitted like changesets: `Admitter.Decide`

```go
func (a *Admitter) Decide(ctx context.Context, p authz.Principal, d Decision) (Result, error)

type Decision struct {
	Tenant    ident.ID      // the target's tenant: the fair queue's key, with p.Controller as the actor
	RequestID ident.ID      // made by the controller, time-ordered, kept across its own retries
	Target    ident.ID      // the declared object it is about; zero for node_session
	Reason    string        // one line, kept: "restart after backoff 2 s (failures 3)"
	Rows      []DecisionRow
}
type DecisionRow struct {
	Op     entry.Op                   // "insert" | "update" | "tombstone"
	Kind   string                     // a decision kind; or the target's kind for "tombstone"
	ID     ident.ID                   // update and tombstone
	Name   string                     // insert
	Prev   rev.Revision               // update and tombstone: the revision the controller read
	Fields map[string]json.RawMessage // by field name; admission fills the copied facts itself
}
```

**In the turn**, one at a time with changesets, every read through one `View`:
1. **Request ID.** Scoped to the controller as actor. The same content replays, and other content is `P0701`, as in stage 1.
2. **Kind.** Each row's kind is a decision kind, or the row is a `tombstone` of a retiring declared object by `controller:retirement`.
3. **Writer.** An insert's writer is the controller. An update's object must have the controller as its writer (`D0103`).
4. **Prev.** It must match the stored revision. Otherwise `D0101 stale: placement <id> is at rev 1.9, decided from 1.8`, and the controller reads again and decides again.
5. **Target.** It must be live, or retiring for rows that stop or end something (`D0102`).
6. **Fields.**
   - `kinds.Validate` checks them.
   - A diagnosis's facts are checked against its code's declaration (`D0104`).
   - A placement's generation must be the instance's plus one (`D0105`).
   - A placement's node must have a `node_session` record (`D0106`).
7. **Copies.** Admission fills a placement's copied facts from the target revision in the view: exactly what was read, never what the controller sent. It also records that revision in `workload_rev`.
8. **Build the entry.** Type `decision`, the rows, a `belongs to` reference to the target (obligation 2), the `entry.Decision` record, and the request with its reply. No outcome is opened and no canonical diff is made.
9. **Propose and commit**, as for a changeset.

A rejected decision goes back on the controller's work queue with backoff (100 ms, doubling to 10 s). A breaker and a diagnosis for a decision refused again and again are under "Not handled".

Each controller is an actor: `controller:sessions`, `controller:instances`, `controller:outcomes`, `controller:diagnoses`, `controller:retirement`.
- Each runs a work queue of object identities, deduplicated so the newest wish replaces a queued one, and four workers.
- Four workers is `MaxWaiting`, so a controller never draws `Q0101`. If it does, it waits `RetryAfter`.
- A tenant whose workloads all flap gets its equal share of turns and no more, which is the fair queue's bound applied to controllers.

### The decision kinds and who writes them

The seed's decision kinds take these fields. Changing a decision kind needs a fresh store, which is allowed before v0.1.0. The last field in each row is the kind's one index.

| Kind | Writer | Fields | One per | Written when |
|---|---|---|---|---|
| `node_session` | `controller:sessions` | node, incarnation, since_session, agent, replaced (the last eight incarnations) | node | first join; takeover |
| `placement` | `controller:instances` | instance, node, generation, workload_rev, reason (`first`, `failure`, `lost`, `revision`), backoff_ms waited, copied facts, **workload** | placement generation (insert only) | each new generation |
| `instance` | `controller:instances` | workload (belongs to), generation, placement, state (`placed`, `backoff`, `stopped`, `done`), failures, backoff_ms, backoff_until, last_end (map: reason, code, ran_ms, ever_ready, max_ready_for_ms, oom), **node** | running copy | placed; end; reset; stopped |
| `outcome` | `controller:outcomes` | changeset, target, target_rev, state, superseded_by, reason, evidence (map), **changeset** | changeset target | converged; failed (superseded is in the later changeset's entry) |
| `diagnosis` | `controller:diagnoses` | target (belongs to), target_rev, instance, generation, code, state (`open`, `ended`), facts (map), end_reason (`ready`, `replaced`, `retired`), replaced_by, **target** | opening | open; end |

- **An instance keeps its identity across restarts**, as the glossary says. Its placement generation counts up. Each placement row is one generation, and its copied facts say what that generation ran.
- **Readiness is never written.** There is no `ready` state on the instance. Readiness lives in the observed store and shows in the view. A flapping readiness writes nothing for the instance.
- `diagnosis` loses stage 1's `root_cause` and `fix`. Both are computed when the diagnosis is read, from the declaration and from references.
- **`node_session` is the one decision kind that belongs to no declared object**, until nodes are admitted (ADR 0014). It lives in the root tenant and is named by the node.
- **The tombstone** is written by `controller:retirement` as the op `tombstone` on the declared object. Its state becomes `Retired` (2). The writer column stays the person's.

### The scheduler and the one derivation

**The derivation** (`internal/derive`) is a pure function, used by `Plan` and by `controller:instances` alike:
- `Instances(workload)` gives one desired instance, named `<workload>/0`, with its lifecycle.
- `Effects(kind, prev, next)` gives each changed field's effect, from the seed's `effect`: `live`, `restart` or `replace`.
- `NeedsNewGeneration` is true for `restart` or `replace`.
- `Copies` gives the facts a placement copies.
- `Runs(placement, revision)` says whether a placement's copied facts match a revision's.

`Plan` shows it under each workload:

```
+ workload api (new)
    derives: instance api/0 (service), placed when a node has a session
~ workload api 01a2...
    image: "registry/api:1" -> "registry/api:2"    replace: a new placement generation
    calls: [] -> [db]                               live: applies without a restart
```

**Decided: the facts a placement copies.** The workload revision (`workload_rev`) and every field whose change needs a new generation: `image`, `command`, `port`, `isolation`, `lifecycle`, `memory` and `env`.
- **Why.** The node runs a generation from its placement alone, so a later change to the workload never changes what an existing generation runs. Explain answers "what actually ran" from it. And `Runs` decides whether an outcome's revision is what is running.
- **Live fields are not copied.** `calls`, `ready_within` and `stop_grace` are read from the current workload when used, and a change to one re-sends the node's assignment set.
- **Cost:** a placement entry is about 1 KB with a small `env`. Secrets will be references, not values, when they come.

**The scheduler** (`controller:instances`):
- **First placement.** A desired instance with no instance row is placed on the placeable node with the smallest name. With none, nothing is written, and the view says `waiting for a node with a session`.
- **The same node.** Restarts and new generations stay on the instance's node. Moves are not built.
- **Callers start at once** (assumed choice 11). `placeable` never looks at `calls`.
- **Retiring workloads.** A retiring workload's instances leave its node's assignment set at once. That needs no write, because the set is derived. The instance becomes `stopped` when its node reports the stop, or the execution is gone from a full inventory.
- **Lost executions.** For each instance placed on a node at its current generation, missing from a full inventory (a Hello, or any report after it), the instance records a lost end and a restart in one entry. After an acknowledged set (not a first join or takeover), the loss is a failure in a row with the usual backoff instead.

### The write rate, and its bound

**Per execution:** one entry when it starts, one when it ends, and at most one more if failures in a row reset. An execution starts only after a recorded backoff, unless the previous one was lost.

**Per workload, in any window T,** entries are at most `2·E(T) + R(T) + D(T) + O`:
- `E(T)`: executions started. At most 7 in the first ten minutes of a crash loop (backoffs 5, 10, 20, 40, 80, 160 s, then 300 s), and at most 2 in any ten minutes at the cap.
- `R(T)`: resets, at most one per ten minutes.
- `D(T)`: diagnosis transitions, at most `6 + T / 100 s` (below).
- `O`: outcome writes, one per changeset.

| Workload | First 10 minutes | Any later 10 minutes | Prototype, per 10 minutes |
|---|---|---|---|
| Flaps, ready 4 s and not ready 4 s (no exits) | 1 placement + 12 diagnosis + 1 outcome = **14** | **6** | 150 |
| Crashes 4 s after each ready | 14 + 12 + 1 = **27** | 4 + 6 = **10** | about 240 |

The fair queue then bounds each tenant's share of all decisions together.

## Outcomes

| State | When | Written by | Copies |
|---|---|---|---|
| `progressing` | opened in the changeset's own entry (stage 1) | admission, as `controller:outcomes` | nothing |
| `converged` | a counted fresh report shows the target's instance ready for the settle time, at a generation that `Runs` the target revision. A delete converges when its tombstone is written. | `controller:outcomes` | node, session, sequence, generation, `ready_for_ms` |
| `failed` | the progress deadline passed (assumed choice 8, rule 3 of the long pause) | `controller:outcomes` | the open diagnosis (identity, code, facts) or what is missing ("no counted report since session 1.5.1 seq 7") |
| `superseded` | a later changeset changes or deletes the target before this one is decided | admission, in the later changeset's own entry | `superseded_by`: the first such changeset |

- **Superseding is done at commit.** There is then no window where two outcomes for one target are both progressing, so evidence for the new revision cannot converge the old outcome. This adds to stage 1's `Apply`: it marks earlier progressing outcomes of the same target, on the same exempt path as opening them.
- **An outcome is a verdict at a time.** Once decided, it never changes. A recovery after a failure shows in the view and in the diagnosis ending, never in the old outcome.

## Diagnoses

### Declared on the kind

A kind revision declares its diagnoses (ADR 0017: "A kind that someone adds declares its own diagnoses along with its schema"). `KindRev` gains `Diagnoses`, and the kind that describes kinds gains a `diagnoses` field. A tenant kind that declares any is refused with `P0505`, since tenant controllers do not exist.

```go
type DiagnosisDecl struct {
	Code    string     // "R0105"
	Title   string     // "a declared port does not accept connections"
	Facts   []FactDecl // typed; each fact is stored as its canonical text
	Message string     // the first line, with {fact} placeholders; stored facts only
	Help    string     // the fix, with placeholders
}
type FactDecl struct{ Name string; Type Type; Required bool }
```

**Facts.**
- A diagnosis row stores its facts as a map of strings.
- `Decide` checks them against the declaration (`D0104`): each required fact present, no undeclared one, and each value parsing as its declared type (int, quantity, string, or list of strings as JSON).
- **Why not a typed record per code.** That needs records or tagged unions in the type system, which stage 1 refuses for every kind. Typing at the boundary costs only a cast when stage 3 queries a numeric fact.

**Messages are rendered when read** (`diag.Render`), from the declaration and the stored facts. The first line uses stored facts only, so it does not change while the diagnosis is open. Live facts follow on lines of their own: failures in a row, next retry, the deepest known cause, and whether it is damped.

### The seven declarations on the workload kind

| Code | Opens on (fresh where it judges current state) | First line |
|---|---|---|
| R0101 | a pull failure | `{workload}: image {image} cannot be pulled` |
| R0102 | a service's end, never ready in that execution | `{workload} exits on start: code {code} after {ran}, before it was ever ready` |
| R0103 | a job's non-zero exit | `{workload}: the job exited with code {code} after {ran}` |
| R0104 | a service's end, after it was ready | `{workload} exited with code {code} after it had been ready for {ready_for}` |
| R0105 | running, not ready, up at least `ready_within`, no callee to blame | `{workload} has run {ran} (ready_within {ready_within}); port {ports} does not accept connections` |
| R0106 | an end killed for memory | `{workload} ran out of memory: killed at its limit of {memory} after {ran}` |
| R0107 | as R0105, while a workload it calls has an open diagnosis or a fresh not-ready report | `{workload} has run {ran} and is not ready; it calls {callee}, which is not ready` |

- **Help lines** are as in the prototype's `diag.go`. For R0105, a stored fact gives a second line, `the instance listens on {listening}`, and the help is `declare port {listening}, or make the process listen on {ports}`.
- **The root cause is followed when read.** R0107's stored facts name the callee's identity and its diagnosis code at opening. The view and explain follow `calls` to the callee's current open diagnosis and print `caused by ...` and `deepest known cause: ...`. A repeat ends the walk with `cycle: web calls api calls web`.
- **A callee whose evidence is unknown** opens nothing for its caller yet. Missing news reads as not yet known.

### Opening and ending

- **One diagnosis is open per workload**, keyed by code and revision.
- **It opens** on a counted report that shows its condition: fresh for R0105 and R0107, and any counted event for the rest.
- **A different code, or the same code at a new revision,** replaces it: one entry ends the old one (`replaced`, naming the new) and opens the new one. A replacement waits for the bucket, as an end does.
- **The same code with different facts writes nothing.** The view shows the live facts.
- **It ends** when a fresh counted report shows the instance ready (`ready`), or when retirement starts (`retired`).

### Decided: the damping bound

- **Each workload has a bucket of 6 transitions, refilled by one every 100 s.** Opening and ending each spend one. A replacement spends two.
- **Every diagnosis decision for a workload draws on its one bucket,** whatever the codes. **An end and a replacement each need two in the bucket**, so the opening that may follow an end always has one. So **a failure where none was open always shows at once. Only an end or a replacement waits**, for at most 200 s.
- While an end waits, the view shows the instance ready and the diagnosis `damped: ready now for 3.1 s; ends when the bucket refills, in 42 s`.
- While a replacement waits, the stored diagnosis is stale, and the view shows the live code under it: `damped: now error[R0107] web has run 51.7 s and is not ready; it calls api, which is not ready; it replaces R0105 when the bucket refills, in 42 s`.
- **A new revision of the workload refills the bucket.** That extra rate is bounded by the changesets themselves, which the fair queue bounds.
- **After a restart** the bucket is rebuilt from the workload's diagnosis transitions in the last 600 s, read by identity time through the `target` index. A restart therefore does not refill it.
- **The bound:** at most `6 + ⌊T / 100 s⌋` transitions in any window `T`: 12 in any ten minutes, against the prototype's 150. **Cost:** a workload that really recovered while damped shows its diagnosis open for up to 200 s more. The view says why.

## The view

`GET /v1/view?tenant=&kind=workload&name=`, and `nextgen view workload web --tenant s1 [--field F]`. It is computed on read, with nothing stored (design.md's view rules 1, 3, 4 and 5):
- **The declaration:** identity, revision and state (live, retiring or retired).
- **The latest changeset's outcome**, with what it copied.
- **The instance:**
  - from decisions: node, generation, placement, failures in a row, backoff and next retry;
  - from evidence: `ready`, `not ready` or `unknown`, the report it rests on (session, sequence and age), and readiness changes in the last ten minutes (60 s in the script);
  - the node's session: open, away since a time, or awaiting after a start.
- **The open diagnosis**, rendered, with live facts and the cause chain.

`--field` paths: `ready`, `instance.id`, `instance.generation`, `instance.failures`, `instance.backoff_ms`, `instance.node`, `outcome.state`, `outcome.changeset`, `diagnosis.code`, `diagnosis.line`, `flips`.

```
workload web 01a2... rev 1.1 in root/s1
  outcome   changeset 01a3... failed at 1.80: not converged within 8 s; error[R0107]
  instance  web/0 01a4... on fake-a, generation 1, placed at 1.62; failures in a row 0
  now       running 9.2 s, not ready (report 0.3 s old, session 1.5.1 seq 18)
  error[R0107] web has run 1.0 s and is not ready; it calls api, which is not ready
    caused by error[R0102] api exits on start: code 1 after 0.1 s, before it was ever ready  (api)
    deepest known cause: error[R0102] in api
    help: fix api first; web is not restarted for this, so it becomes ready by itself once api is
```

## Explain, as data

**Decided: what explain returns.** One story per target, every claim naming its source:
- a log index, for declarations, decisions and outcomes;
- node, session and sequence, for reports;
- "observed since <time>", for what is held in memory.

Missing evidence is a list, each item saying what is missing and why. Text is rendered from the data, and `--json` returns the data.

```go
type Explanation struct {
	Subject   string          // "changeset 01a3..." | "request 01a5... by owner" | "workload web"
	Changeset *ChangesetFacts // identity, tenant, writer, actor, approval, request ID, index
	Targets   []Story
}
type Story struct {
	Object    ObjectFacts     // kind, name, identity, state, applied revision, current revision, retired at
	NameNow   *ObjectFacts    // the live object holding the name now, if another
	Outcome   OutcomeFacts    // state, decided at, superseded by, reason, copied evidence
	Decisions []DecisionFacts // log order: index, controller, rows, reason, copied facts
	Ran       []Execution     // per generation: node, counted reports (first, last, longest ready), end facts
	Late      []LateReport    // reports that counted for nothing: node, session, sequence, what it said, the code
	Missing   []Missing       // {What, Why}
	Diagnosis *DiagnosisFacts // open or last: code, rendered line, facts, cause chain
}
```

- **Queries:** `GET /v1/explain?changeset=` | `?request=&actor=` | `?id=` | `?tenant=&kind=&name=`.
- **Commands:** `nextgen explain --changeset C | --request R [--actor A] | --id ID | KIND NAME --tenant T [--json] [--field F]`.
- **The missing list always says which observations are gone.** Observations are not in the log, so explain lists "reports from before the control plane started at <time> are not kept" whenever its answer needs one.

## Retirement and the tombstone

1. A delete commits a retiring row (stage 1). It opens a progressing outcome, and supersedes the target's earlier progressing outcomes in the same entry.
2. `controller:diagnoses` ends the open diagnosis with reason `retired`.
3. The instance leaves its node's set. The node stops the execution, waiting up to `stop_grace`, and reports `stopped`. `controller:instances` writes `stopped`. A node that is away holds the retirement up, and the outcome's reason says so: `instance web/0 still held on fake-e, no session since 12:04:31`.
4. Once every instance is `stopped`, `controller:retirement` writes the tombstone. `controller:outcomes` then converges the delete's outcome.

**Decided: how long a tombstone lives.** As long as the object's history. The row stays, with state `Retired`, until history compaction removes the object's revisions. No timer removes it on its own.
- **Why.** Everything a tombstone is for lives exactly as long as history does: refusing reports and late writes about the identity, answering step 7, and replays that name the object. In the first build that is longer than ADR 0008's floor, the longest lease and credential lifetime. Neither exists yet, and session expiry plus grace is 95 s.
- **Cost:** one row per deleted object in its kind's table until compaction, which stage 2 does not build. The name index skips it.

**Name reuse** (assumed choice 10) is stage 1's partial name index, `WHERE state = 0`. Stage 2 adds state 2 and changes nothing there. `get workload web` finds the new object, and `get --id` and `explain` find the old one.

## The fake node

`nextgen fake run --server URL --node NAME --token T --dir D [--script S] [--time-scale N]` speaks the protocol through `nodeproto.Dial` and simulates instances from a script.

**State directory.**
- `incarnation`: made on first run.
- `lock`: held with `flock` while running. A second `fake run` on the directory fails at once.
- `instances.json`: each instance's assignment, start time (wall), behaviour and events, written by rename after each change.
- `control.log`: lines appended by `fake exit`.

**Instances outlive the fake node.** An execution's state is a pure function of its behaviour, its start time and its control events, evaluated at the current wall time. A fake node restarted on the same directory adopts every instance with the state it would have reached: an instance meant to be ready at 3 s is ready if the agent comes back at 9 s. Stage 4's step 3 needs the same.

**The script.** It is a comma-separated list of `workload=behaviour`, keyed by workload name. A workload not named behaves `ok`. Built-in times are real values divided by `--time-scale`: pull 300 ms, `MinUp` 1 s, exit on start 800 ms.

| Behaviour | What the instance does | Gives |
|---|---|---|
| `ok` | runs, listens on its declared port, ready after `MinUp` | ready |
| `fail` | the pull fails with a registry-style error | R0101 |
| `exit:N` | exits with code N before `MinUp` | R0102, or R0103 for a job |
| `listen:P` | listens on port P only | R0105 if P is not the declared port |
| `oom:M` | uses M MiB; killed for memory (exit 137) if M is above its limit | R0106 |
| `needenv:V` | exits 1 on start unless `env` has V | R0102 until fixed |
| `waitfor:W` | ready only while a local instance of workload W is ready | R0107 while W is not |
| `late:D` | ready D after start | progressing until then |
| `flap:A/B` | after `MinUp`, ready for A, not ready for B, repeating; the process keeps running | step 2 |
| `crashready:D` | exits 1, D after each time it becomes ready | step 3 |
| `…+die:D` | modifier: the fake node process exits with no goodbye D after this instance's first ready report; once per directory | step 4 |

**Messages from the control plane.**
- On `Refused` it waits `retry_after_ms` plus jitter, then dials again.
- On `S0102` with `stop_all` it stops every instance, prints `replaced by another agent; stopped N instances`, and exits with code 3.
- An instance missing from `Assign` is stopped: the simulation's stop is immediate, then reported `stopped`.

**Losing the control plane.** It reconnects with full jitter, from the `Welcome`'s base to its cap, or the scaled built-ins before the first `Welcome`. It dials again after `silence_ms` without a frame. Its instances keep running in every case.

**The other modes.**
- `nextgen fake exit --dir D --workload NAME [--code N]` appends `exit NAME N <wall time>` to `control.log`. A running fake node applies it at its next tick, and a stopped one at its next start, as having happened at that time.
- `nextgen fake report --server URL --node NAME --token T --instance ID --generation G --ready` opens a session, sends one report claiming that execution is ready, prints the `Ack`'s refusals (`refused E0102 ...`, exit 2) or `counted`, and exits.
- `nextgen fake sim --script S --for D` runs the simulation alone and prints reports over time (slice 4).

## Timing, real and in the script

Every duration is in `timing.Settings`. `Real()` gives the real values. `Scaled(n)` divides all of them except the running clock's two and the progress deadline when `--progress-deadline` is given. The server and the fake node take `--time-scale N`, and `status` prints the values in force.

| Setting | Real | Script (scale 10) |
|---|---|---|
| keepalive | 5 s | 500 ms |
| agent silence timeout (3 keepalives) | 15 s | 1.5 s |
| reconnect backoff | 500 ms doubling to 30 s, full jitter | 50 ms to 3 s |
| `FreshFor` | 15 s | 1.5 s |
| `Expiry` | 30 s | 3 s |
| `Grace` = Expiry + reconnect cap + keepalive | 65 s | 6.5 s |
| settle time | 10 s | 1 s |
| progress deadline (assumed choice 8) | 10 min | 8 s, by `--progress-deadline 8s` |
| backoff | 5 s doubling to 5 min | 500 ms to 30 s |
| failures-in-a-row reset | 10 min ready | 60 s |
| damping bucket | 6, one per 100 s | 6, one per 10 s |
| agent `MinUp`; fake pull; fake exit on start | 1 s; 300 ms; 800 ms | 100 ms; 30 ms; 80 ms |
| running clock tick; pause threshold | 100 ms; 1 s | unchanged |

**What is shortened, and why it is still valid.**
- Every rule compares durations with each other, and scaling keeps every ratio:
  - FreshFor is three keepalives;
  - Expiry is six;
  - Grace is Expiry plus the reconnect cap plus one keepalive;
  - a 4 s crash after ready is below the 5 s base backoff and the 10 s settle time;
  - a 4 s flap phase is 1/25 of the 100 s refill.
- Step 2's ten minutes become 60 s, and its 4 s phases 400 ms. The bound `6 + ⌊T / refill⌋` gives the same 12.
- Step 3 reaches the cap after the same seven failures.
- **What scaling cannot keep, and why it does not matter:**
  - **Absolute speed.** A 400 ms phase is about 40 admission turns. The fake node reports every change at once, so every flip still reaches the control plane.
  - **The pause threshold** stays 1 s against a scaled Expiry of 3 s. Stalls under 1 s count as running time. That can only make expiry earlier than in a real run, never later, so nothing the script passes would fail at real timings.
  - **Declared values are not scaled.** `ready_within` keeps the seed's 1 s minimum, so the examples use 1 s.
- **The long form.** `STAGE2_SCALE=1 STEPS="2 3" scripts/stage2.sh` runs the build plan's literal 4 s flap and 4 s crash for ten minutes at real timings. Run it once on each machine before the owner accepts the stage.

## Commands and endpoints

```
GET  /v1/node/connect   (Upgrade: nextgen-node/1, node token)   -> 101, then frames
GET  /v1/view?tenant=&kind=&name=                               -> the view
GET  /v1/explain?changeset= | ?request=&actor= | ?id= | ?tenant=&kind=&name=
GET  /v1/decisions?from=1.40&tenant=&target=&kind=              -> decision records, log order
GET  /v1/node?name=                                             -> incarnation, session, last heard, refusals

nextgen server ... [--time-scale N] [--progress-deadline D]
nextgen token add --file F --node NAME                          (role node; prints the token once)
nextgen fake run|exit|report|sim ...                            (above)
nextgen view KIND NAME --tenant T [--field F]
nextgen explain ... [--json] [--field F]
nextgen decisions --from INDEX [--tenant T] [--workload NAME] [--kind K] [--count]
nextgen node NAME [--field F]
nextgen debug protocol [--check] [--hash] [--sample MSG] [--loopback]
nextgen debug clock [--for D]
```

- **`decisions` prints one line per decision.** For example: `1.57 controller:instances crashy/0: execution 3 ended (exit 1 after ready 0.4 s); failures 3, backoff 2 s`. They come from `store_decisions`: identity, tenant, target, controller, request ID, reason, objects and index.
- **The script counts decisions, not log entries.** A restart's Raft entry and a changeset are not decisions.
- **`status` adds** `term`, `sessions_open`, `pauses`, `last_pause_ms`, `running_lag_ms`, `decisions` and the timing values.
- **Node principals.** `authz.Principal` gains `Node`, whose actor is `node:<name>`. Its role `node` may only open its own node's session. `AdminOnly` refuses it everything else.

## The demonstration: `scripts/stage2.sh`

**How it runs.**
- **Like `stage1.sh`:** macOS and Linux, bash 3.2, no `jq` or `curl`, and `NEXTGEN=<binary>` for a prebuilt binary. Otherwise it builds with `nice -n 19 go build -p 2`, then runs stage 1's import check and the fake node's (above). `STEPS="1 4"` runs only those steps.
- **Its work directory** is `mktemp -d "${TMPDIR:-/tmp}/stage2.XXXXXX"`. On Linux, use `TMPDIR=/var/tmp`.
- **Tokens:** `owner` (admin), and one node token for each of `fake-a` to `fake-f`. A second agent under a node name uses that node's token: the token names the node, not the agent.
- **The server** runs with `NEXTGEN_TEST_HOOKS=1 --time-scale 10 --progress-deadline 8s`. Its first address is kept, and every restart passes `--listen` with it, so agents dial the same port.
- **Helpers,** copied from `stage1.sh`: `start`, `kill9`, `field`, `run`, plus:
  - `fake NAME DIR SCRIPT` (background, logs to `DIR/log`);
  - `waitfor TIMEOUT CMD PATTERN`, which polls every 100 ms;
  - `dec_count FROM [ARGS]`.
- **Every step** ends with `failed_entries` 0, deletes its workloads, and waits for their tombstones before stopping its fake node. Every step therefore also exercises retirement.
- **Each step uses its own tenant and node name**, so placement is never ambiguous. Only one fake node runs at a time, except the second agents and the one-shot report.

**The examples** in `examples/stage2/`: `s1.json`, `s1-fix.json`, `flappy.json`, `crashy.json`, `w4a.json`, `w4b.json`, `z5.json`, `d6.json`, `web7.json`, `web7b.json`, `s9.json`, `p9.json`, `q9.json`. Every workload sets `ready_within: "1s"`.

**The fake nodes' scripts.**
- `fake-a`: `missing=fail,crash=exit:1,listener=listen:9090,hog=oom:200,api=needenv:DB_HOST,web=waitfor:api,flappy=flap:400ms/400ms,crashy=crashready:400ms,w4a=ok,w4b=ok+die:200ms`
- `fake-c`: `z5=ok`
- `fake-d`: `d6=ok`
- `fake-e`: `web=late:3s`
- `fake-f`: `h1=ok,h2=ok,h3=ok,p9=late:3s,q9=late:3s`

| Step | Runs | Checks |
|---|---|---|
| **1. Five diagnoses** (tenant `s1`, `fake-a`) | Apply `s1.json`: `missing` (image `does-not-exist:1`), `crash`, `listener` (port 8080), `hog` (memory 64 MiB), `api`, and `web` calling `api`. Wait up to 15 s for each diagnosis, then up to 12 s for the outcomes. Apply `s1-fix.json` (`api` with `DB_HOST`). Wait for `api` and `web` to be ready. | Each first line, with numbers as `[0-9.]+`: `error[R0101] missing: image does-not-exist:1 cannot be pulled`; `error[R0102] crash exits on start: code 1 after N s, before it was ever ready`; `error[R0105] listener has run N s (ready_within 1 s); port 8080 does not accept connections`, then `the instance listens on 9090` and the help line; `error[R0106] hog ran out of memory: killed at its limit of 64 MiB after N s`; `error[R0102] api exits on start: ...`; `error[R0107] web has run N s and is not ready; it calls api, which is not ready`, then `caused by error[R0102]` and `deepest known cause: error[R0102] in api`. `web` stays at generation 1: a caller is not restarted for its callee. All six outcomes are `failed`, each copying its code. After the fix: `api`'s R0102 ended `ready`, its new outcome converged, and its failures in a row are 0. `web`'s R0107 ended `ready` with `web`'s revision and generation unchanged, and `web`'s first outcome still `failed`. `missing`'s `backoff_ms` doubled at least twice. |
| **2. A flap** (tenant `s2`, `fake-a`), run at the same time as step 3 | Apply `flappy.json` (port 8080, flap 400 ms / 400 ms). Watch for 60 s (ten scaled minutes). | Diagnosis transitions (`dec_count --workload flappy --kind diagnosis`) are at most `6 + ⌊elapsed / 10 s⌋`, which is 12, and at least 3. All of `flappy`'s decisions are those transitions plus 1 placement and 1 outcome: no instance write for readiness. `view --field flips` is at least 100. The outcome `failed`, copying R0105. It prints the count beside the prototype's 150. |
| **3. A crash after each ready** (tenant `s3`, `fake-a`) | Apply `crashy.json` (crash 400 ms after each ready). Watch for 60 s. | `history --id <instance>` shows failures in a row 1, 2, 3, … never falling, reaching at least 7, and `backoff_ms` 500, 1000, 2000, 4000, 8000, 16000, 30000. Every diagnosis decision for `crashy` is R0104, never R0102, with the line `crashy exited with code 1 after it had been ready for N s`. Decisions are at most `2 × executions + transitions + 1`. |
| **4. Wrong node; an exit while the agent is away** (tenant `s4`, `fake-a`, `fake-b`) | (a) Apply `w4a.json`. Wait for it to be ready. Run `fake report --node fake-b` naming its instance at generation 1. (b) Apply `w4b.json`. `fake-a` dies 200 ms after `w4b`'s first ready report. Run `fake exit --dir A --workload w4b --code 1`, then sleep 2 s: past the settle time, before expiry. Check, then restart `fake-a` on the same directory. | (a) It prints `refused E0102 instance <id> is not placed on node fake-b` and exits 2. `w4a`'s generation, readiness and outcome are unchanged. The only decision since is `fake-b`'s first join. (b) Before the restart: `w4b`'s outcome is `progressing`, `view --field ready` is `unknown`, and nothing was written for `w4b` since its placement. After: generation 1's end is recorded (exit 1, ever ready), generation 2 is placed after a 500 ms backoff, and the outcome converges with copied `generation` 2 and a session newer than the one `fake-a` died in. |
| **5. A replaced agent after a restart** (tenant `s5`, `fake-c`) | Start agent C1 and apply `z5.json`. Wait for it to converge. `kill -STOP` C1. Start C2, a new directory under `fake-c`: refused until C1's session expires, then it takes over, and `z5` is restarted on C2 as lost. Then `kill -9` the server, `kill -STOP` C2, `kill -CONT` C1, and restart the server. Wait 2 s, then `kill -CONT` C2. | C2 first logs `S0101`, then is welcomed. After the takeover, `node fake-c --field incarnation` is C2's and `z5` is at generation 2 with failures 0. After the restart, C1 logs `refused S0102 ... replaced`, prints `stopped 1 instances` and exits 3. C1 never opened a session (`node fake-c --field refusals` ≥ 1, `--field session` empty until C2 returns). Once C2 is back: the same incarnation in a new session, `z5` still at generation 2, and no decision for `z5` since the restart. It prints the overlap: C2's generation 2 start to C1's stop. |
| **6. A second agent under one name** (tenant `s6`, `fake-d`) | Start D1 and apply `d6.json`. Start D2, a new directory under `fake-d`, and let it retry for 5 s. `kill -9` D1. | While D1 lives: D2 logs only `refused S0101 node fake-d has a live session ...`, and no decision is written. After D1 dies: D2 takes over 3 to 4.5 s later (Expiry plus at most one retry), with one `node_session` decision. `d6` moves to generation 2 on D2, `lost`, with no backoff and failures 0. It prints the wait. |
| **7. What happened to the change** (tenant `s7`, `fake-e`) | `approve -f web7.json` (A1). `test crash reply-before`, then `apply --approval A1 --request-id R`: exit 4, the reply is lost, the server is dead. Restart the server. Wait for `web/0` to be placed on `fake-e` at generation 1 (`late:3s`, so not yet ready). `kill -9` the server and `kill -STOP` `fake-e`. Restart. Apply again with R. `delete workload web`. Apply `web7b.json`, a new `web`. `kill -CONT` `fake-e`. Wait for the new `web` to converge. Run `explain --changeset C1`. | The retry prints `replayed`, naming changeset C1. Explain's lines: `workload web <W1>: retired`, with `the name is now <W2>`; `applied: rev 1.1`; `outcome: superseded by <C2>`; a `decision` line by `controller:instances` naming generation 1 on `fake-e`; `ran: generation 1 on fake-e: late report ... counted for nothing (E0105`; at least one `missing:` line. `W1`'s outcome is not `converged`. No decision after the reconnect makes `W1`'s instance ready: its only later decision is `stopped`. `W2` converged on `fake-e`. |
| **8. Renaming a protocol field** (needs `go` and the source tree) | `debug protocol --check`. Three overlays of `internal/nodeproto/schema.go`, made with `sed` on the line `PortsAccepting []PortResult \`json:"ports_accepting"\``: (a) the Go name to `PortsOpen`; (b) the type to `[]int`; (c) the tag to `open_ports`. Each built with `go build -overlay` into the work directory. With (c)'s binary, run a server and fake node and apply `listener` and a `good` workload. Then run (c)'s server with the original binary's fake node. | `--check` prints `ok` and the hash. (a) and (b) fail to build, and the compiler's errors name files in both `internal/evidence/` and `internal/fakenode/`. (c) builds, `debug protocol --sample report` shows `"open_ports"`, `listener`'s R0105 still says `the instance listens on 9090`, and `good` converges. The mixed pair is refused with `S0105` naming both hashes. With no `go` it prints `SKIP 8: needs go and the source`. |
| **9. The control plane returns from a long pause** (tenant `s9`, `fake-f`) | Start agent A under `fake-f`, and apply `s9.json` (`h1` to `h3`). Wait for all three to converge. Start F2, a second agent under `fake-f`, retrying. (a) Apply `p9.json` (`late:3s`) and wait until it is placed, not yet ready. Note the log index. `kill -STOP` the server for 12 s, then `kill -CONT`. Wait `Grace` plus 2 s. (b) Apply `q9.json` and wait until it is placed. Note the index. `kill -9` the server. `kill -STOP` A. Wait 12 s, restart the server, wait 2 s, `kill -CONT` A. Wait `Grace` plus 2 s. | In both: `h1` to `h3` keep their generations and outcomes. `p9` (and `q9`) converged, not failed, though the 8 s deadline passed during the pause. No diagnosis opened. `node fake-f --field incarnation` is still A's. F2 logged only `S0101` and never opened a session. `dec_count` from the noted index is at most 1, and the 1 is `p9`'s (or `q9`'s) outcome converging. The bound printed is 0 per node plus 1. In (a), `status --field pauses` rose by 1 and `last_pause_ms` is 11,000 to 13,000. In (b), F2 was refused while A was stopped: it was "awaiting" since the start. |

The script ends with `PASS`, or `PASS except 8 (skipped)`. It takes about five minutes at scale 10, plus step 8's three builds. Before running it while the sizing study may run, check `pgrep -f 'verify/sizing|storespike'`.

**The contract it assumes.** These output lines are fixed here. Implementers print them, or change the plan and the script together:
- `view --field` and `node --field` print the value alone.
- `decisions --count` prints a number.
- `fake run` logs `refused <code> <message>`, `welcomed <session>` and `replaced by another agent; stopped N instances`.
- `fake report` prints `refused E0102 ...` or `counted`.
- `explain` prints lines starting `workload`, `applied:`, `outcome:`, `decision`, `ran:` and `missing:`.
- `apply` prints `replayed` with `changeset <id>`.

## Implementation order

Each slice ends in something runnable.

1. **The protocol schema and frames.** Package `nodeproto`. `cmd/nextgen` gains `debug_protocol.go` and one case in `debug.go`. *Done when* `nextgen debug protocol --check` prints `ok` and the hash, and `--loopback` runs `Hello`, `Welcome`, `Report` and `Ack` through a real upgrade on 127.0.0.1 and prints them.
2. **The running clock and timing.** Packages `runclock` and `timing`. `cmd/nextgen` gains `debug_clock.go` and one case. *Done when* `nextgen debug clock --for 10s`, stopped with `kill -STOP` for 3 s and continued, prints `pause 3.0 s`, and running time excludes it.
3. **The seed, the store and `Decide`.** Packages:
   - `kinds`: the decision kinds' fields, `node_session`, `Diagnoses`, and the seven declarations on `workload`;
   - `entry`: `decision` and `tombstone`;
   - `store`: `store_decisions`, `Retired`, `Belonging`, `ByIndex`, `Decisions`, `Status.Term`, and the applier;
   - `admission`: `Decide`, superseding in `Apply`, and derived lines in `Plan`, through a stub of `derive` that slice 6 completes;
   - `authz`: node principals;
   - `api` and `cli`: `decisions`, `token add --node`, and `debug decide`;
   - `scripts/stage1.sh`: step 1's kind count.

   *Done when* `scripts/stage1.sh` passes on a fresh store, and `nextgen debug decide` (a placement as `controller:instances` for a workload) prints `committed`, then `replayed`, then `D0101` for a stale revision.
4. **The fake node's simulation.** Package `fakenode`: the script, behaviours, state directory, lock and control log. `cmd/nextgen` gains `fake.go` and one line in the mode table, for `fake sim` only. *Done when* `nextgen fake sim --script 'x=flap:400ms/400ms,y=crashready:400ms' --for 3s` prints the expected reports, and a second run on the same directory adopts the first one's instances.
5. **Sessions and evidence on the wire.** Packages:
   - `session`, `evidence`;
   - `controllers`: only `instances.go`, for placement, lost executions and restarts;
   - `api`: the upgrade route, which bypasses any body-size or timeout wrapper;
   - `fakenode`: `fake run`, `fake report`, `fake exit`;
   - `cli`: `node`.

   *Done when* script steps 4(a), 5 and 6 pass.
6. **Derivation, outcomes, diagnoses, retirement and the view.** Packages:
   - `derive`;
   - `controllers`: outcomes, diagnoses with the bucket, retirement, and backoff and failures in `instances`;
   - `diag`;
   - `view`: the view only;
   - `api` and `cli`: `view`.

   *Done when* script steps 1, 2, 3 and 4(b) pass.
7. **Explain.** Package `view`. `api` and `cli` gain `explain`. *Done when* step 7 passes.
8. **The long pause and the whole script.** Packages: `session` and `controllers` (fixes), and `scripts/stage2.sh` steps 8 and 9. *Done when* the whole script prints `PASS` on macOS and on Linux with a prebuilt binary, and step 8 passes on the laptop.

**What can run in parallel.**
- **Slices 1, 2, 3 and 4 share no package.** Each adds one file to `cmd/nextgen` and one line to `debug.go` or the mode table. Merge those lines by hand.
  - Slice 4 builds reports from slice 1's types, so slice 1 lands `schema.go` first. It is one file.
  - Slice 3 touches only stage 1's packages, so it waits for stage 1 to pass, not for slices 1, 2 or 4.
- **`diag` (the seven declarations' rendering) can be written during slice 5.** It imports only `kinds`.
- **`scripts/stage2.sh` and `examples/stage2/`** can be written by a second implementer during slices 5 to 7, against the commands and output lines fixed here. They touch only `scripts/` and `examples/`.
- **These cannot run in parallel:**
  - Slice 5 needs slices 1 to 4.
  - Slice 6 needs slice 5's evidence and shares `controllers` with it.
  - Slice 7 shares `view` with slice 6.
  - Slice 8 is last.

### Exported interfaces of the new packages

```go
// internal/timing
type Settings struct {
	Ping, Silence, Fresh, Expiry, ReconnectBase, ReconnectCap   time.Duration
	Settle, ProgressDeadline, BackoffBase, BackoffCap, ResetAfter time.Duration
	Refill, FlipWindow time.Duration; Bucket int
	MinUp, FakePull, FakeExitOnStart time.Duration
	PauseTick, PauseThreshold time.Duration // never scaled
}
func Real() Settings
func (s Settings) Scaled(n int) Settings
func (s Settings) Grace() time.Duration // Expiry + ReconnectCap + Ping

// internal/session
func New(s store.Store, a *admission.Admitter, ev *evidence.Store, c *runclock.Clock, t timing.Settings) *Registry
func (r *Registry) Start(ctx context.Context) error // after admission is ready: the term and every node_session row
func (r *Registry) Serve(c *nodeproto.Conn, p authz.Principal)
func (r *Registry) Placeable() []string
func (r *Registry) Changed(node string)             // re-send the node's assignment set
func (r *Registry) Node(name string) NodeInfo       // incarnation, recorded at, session, open, last heard, deadline, refusals

// internal/evidence
func New(t timing.Settings, c *runclock.Clock) *Store
func (s *Store) Accept(node string, sess nodeproto.SessionNo, r *nodeproto.Report, full bool, p Placements) []nodeproto.ItemRefused
type Placements interface{ Placement(instance ident.ID) (node string, gen int64, retiring, ok bool) }
func (s *Store) Health(instance ident.ID) Health    // ready | not_ready | unknown, with its source and age
func (s *Store) Events() <-chan Event               // counted events and health changes, once each
func (s *Store) Late(instance ident.ID) []Late
func (s *Store) Flips(instance ident.ID, window time.Duration) int
func (s *Store) Away(node string)                   // at expiry: the node's instances read unknown
func Classify(lifecycle string, e nodeproto.Execution, readyWithin time.Duration, callees []Callee) (code string, facts map[string]string, ok bool)

// internal/controllers
func Run(ctx context.Context, d Deps) error
type Deps struct{ Store store.Store; Admit *admission.Admitter; Evidence *evidence.Store; Sessions *session.Registry; Clock *runclock.Clock; Timing timing.Settings }

// internal/view
func Workload(ctx context.Context, v store.View, ev *evidence.Store, s *session.Registry, tenant, name string) (WorkloadView, error)
func Explain(ctx context.Context, st store.Store, ev *evidence.Store, q Query) (Explanation, error)

// additions to stage 1
// store:    const Retired State = 2; View.Belonging(target, kind ident.ID) ([]Object, error);
//           View.ByIndex(kind ident.ID, v kinds.Value) ([]Object, error);
//           View.Decisions(after rev.Index, f DecisionFilter, limit int) ([]DecisionRecord, error); Status.Term uint64
// entry:    TypeDecision, OpTombstone, Decision{ID, Tenant, Target, Controller, RequestID, Reason}; Entry.Decision
// kinds:    KindRev.Diagnoses []DiagnosisDecl; DiagnosisDecl; FactDecl
// authz:    Principal.Node; tokens with "node"; Op "node"
```

## Decided here, for the owner to confirm

Each is the smallest thing that works.

1. **The protocol's schema** is shared Go types in one package and one file. JSON tags are the wire names. Four rules are checked by reflection, and a schema hash refuses a different build.
2. **The transport** is an HTTP/1.1 Upgrade to `nextgen-node/1` on the server's listener, then frames: a format byte, a length, and JSON.
   - There is one connection per node, dialled by the agent.
   - The whole assignment set is sent on every change, with a version that counts up.
   - No TLS or compression on loopback.
3. **Where session order lives: in the log.**
   - Session numbers are (generation, term, counter): the term is durable, so this needs no write.
   - The node's current agent incarnation is a `node_session` decision, written only at first join and at takeover.
4. **Agent incarnations** live in the agent's state directory, under a lock.
5. **The evidence rules** are the seven in "Which reports count", in one file. Events count once; freshness decides current state.
6. **Freshness** is the age of the keepalive tick a report echoes, on the control plane's clock: at most 15 s.
7. **The long-pause rule:**
   - a running clock that stops while the process does not run;
   - session deadlines of at least last resume plus `Grace`;
   - wall-time deadlines pushed past the same;
   - nothing written at expiry;
   - decisions only on reports.
8. **Session timing:** keepalive 5 s, silence 15 s, FreshFor 15 s, Expiry 30 s, reconnect cap 30 s, Grace 65 s.
9. **Decisions:** an instance per running copy; a placement per generation, insert only; no readiness in the log. An execution costs at most three entries.
10. **The facts a placement copies:** the workload's revision, image, command, port, isolation, lifecycle, memory and env. Live fields are read live.
11. **Backoff:** 5 s, doubling, capped at 5 minutes, recorded as `backoff_until`. A lost execution restarts at once and is not a failure, at a first join or takeover only; after an acknowledged set it is a failure.
12. **The reset rule:** failures in a row reset after 10 minutes of continuous readiness, shown by a counted report, or with a revision that needs a new generation.
13. **The damping bound:** a bucket of 6 transitions per workload, refilled one per 100 s, which every diagnosis decision draws on. An end or a replacement needs two, so openings never wait. A revision refills it. That gives 12 in any ten minutes.
14. **The settle time:** an outcome converges on one counted fresh report showing ready for 10 s.
15. **Exits on start** is decided by whether the execution was ever ready, not by how long it ran.
16. **Diagnoses are declared on the kind revision.** Facts are typed in the declaration and stored as strings. Messages are rendered when read, and the first line uses stored facts only.
17. **Superseding** is written by admission in the later changeset's own entry.
18. **The tombstone** lives as long as the object's history.
19. **Explain** returns a story per target. Each claim names a log index, a report or a time in memory, and missing evidence is listed with its reason.
20. **Decision records** go in a `store_decisions` system table, which `decisions` and explain read.
21. **Controllers are actors** in the fair queue, each the one writer of its kinds, with a deduplicating work queue and four workers.
22. **Scheduling:** the placeable node with the smallest name. Restarts stay on their node.
23. **Time scaling** is one `--time-scale` flag over one `timing.Settings`.
24. **The fake node** simulates from wall time and its state directory, so its instances outlive it.

## Assumed, for the owner to overturn

8. **An outcome fails at a progress deadline,** set short in the script.
   - **Where:** `controllers/outcomes.go`, `deadlinePassed`, and the flag `--progress-deadline` (default 10 minutes).
   - **To overturn** (fail on the first diagnosis for the revision): `deadlinePassed` becomes "a diagnosis opened at this revision".
     - Steps 1 to 3 show `failed` at once, and step 1's fixed `api` would still show its first outcome failed.
     - Step 9's check that `p9` does not fail at the deadline becomes moot. It would check instead that no diagnosis opens during the pause.
     - The settle time still decides convergence.
9. **A second agent under one node name is refused until the first session expires.**
   - **Where:** `session/registry.go`, `admitIncarnation`.
   - **To overturn with Option B** (the newcomer takes over at once): the takeover is written at the second Hello, and the old agent gets `S0102` at its next frame. Two agents fighting over one name would then write on every Hello, so takeovers need their own limit, for example one per Expiry per node. Step 6 would measure the overlap instead of the wait. Step 9's second agent would take the node over, and step 9 would need a different check.
   - **To overturn with Option C** (a node is its admitted key): `Hello` carries a key and `node_session` records it. Step 6's second agent is refused for its key, at once, and step 5 is refused the same way.
10. **A retiring object's name is reused at once; lookups by name skip it.**
    - **Where:** stage 1's name index, `store/schema.go`, `createTable`, `WHERE state = 0`.
    - **To overturn** (kept until retirement completes): the index becomes `WHERE state IN (0, 1)`. In step 7, the new `web` waits for the old one's retirement, which waits for `fake-e` to come back. The step then reconnects the node before the replacement can apply.
11. **A caller whose callee is not up starts at once, and its diagnosis names the callee.**
    - **Where:** `controllers/instances.go`, `placeable`.
    - **To overturn** (wait for callees): `placeable` holds a caller until every callee has a fresh ready report, and the view reports `waiting for api`. A cycle never starts and needs its own diagnosis. In step 1, `web` is not placed until `api` is fixed, so it shows no R0107 and the fifth diagnosis becomes the wait.

## What this means for the ADRs

Not edited here. When the code passes, change these sentences in the same commit as `design.md` and `CONTEXT.md`. Those that rest on an assumed choice wait for the owner to confirm it.

- **ADR 0028, "The control plane orders each node's sessions":** replace "Where the order is kept is open (below)." with "The order is kept in two parts. A session number is the recovery generation, the leader's Raft term and a counter, so sessions after a restart sort after every earlier one with no write. The node's current agent incarnation is a decision in the log, written when a node first joins and when a new agent takes it over, so a replaced agent cannot open a session first after a restart. A session expires on a clock that stops while the control plane does not run, and never sooner than a grace period after the control plane starts or resumes." Delete the Open bullet "Where the order of each node's sessions is kept."
- **ADR 0028, "Only fresh evidence decides":** after "never on one from before an agent was away", add "A report's age is measured on the control plane's clock from the keepalive it answers, and how long an instance has been ready comes only from the report."
- **ADR 0028, "A diagnosis opens and ends as decisions, and is damped":** replace "The bound and the reset rule are open (below)." with "Each workload has six transitions in hand and gains one every 100 s, so its diagnoses open and end at most twelve times in any ten minutes. A failure always shows at once; only an end waits. The failures in a row reset only after ten minutes of continuous readiness." Delete the Open bullet "The damping bound and the reset rule."
- **ADR 0028, Open, "What makes an outcome fail"** (choice 8): becomes the decision "**An outcome fails at a progress deadline.** A target that has not converged ten minutes after its changeset fails, copying its open diagnosis or the evidence it lacks. It converges once a fresh report shows its instance ready for 10 s. No deadline passes until the nodes have had a grace period to report after the control plane starts or resumes."
- **ADR 0028, Consequences:** after "It is defined once, in a typed schema the agent and the control plane are both built from", add ": Go types in one package, whose JSON tags are the wire names, and a hash of that schema that the control plane checks when a session opens".
- **ADR 0014, Consequences:** replace "Where the order is kept is open ([ADR 0028](0028-evidence-outcomes-and-watches.md))." with "The order is kept in the log, as the node's current agent incarnation ([ADR 0028](0028-evidence-outcomes-and-watches.md))."
- **ADR 0014, Open, "What happens when a second agent claims a node's name"** (choice 9): becomes the decision "**A second agent under a node's name waits.** Its session is refused while the node's current session is live; a reinstalled machine with the same name waits until the old session expires. An agent whose incarnation was replaced is told to stop its instances when it next connects."
- **ADR 0008, "A tombstone outlives the object":** after "at least as long as the longest lease and credential lifetime", add ". In the first build it lives as long as the object's history".
- **ADR 0008, Open, "Whether a retiring object's name can be reused before its retirement completes"** (choice 10): becomes "Names are unique among live objects only. A retiring object's name is reused at once, and lookups by name skip the retiring object."
- **ADR 0008, Open, "Whether a workload waits for the workloads it calls"** (choice 11): becomes "A workload starts at once, whatever the state of the workloads it calls. If it is not ready in time, its diagnosis names the callee's."
- **ADR 0003:** after "Its kind declares which facts it copies.", add "A placement copies the workload's revision and every field that needs a new placement generation to change: image, command, port, isolation, lifecycle, memory and environment. Fields that apply live are read when used."
- **ADR 0017, Consequences:** after "A kind that someone adds declares its own diagnoses along with its schema.", add "The kind revision holds them: a code, a title, typed facts, a message and help. Until tenant controllers exist, only the release's kinds declare them. Whether a process exited on start is decided by whether it was ever ready in that execution, as its node reports, not by how long it ran." The Open items stay: the order a chain ends needs a real node, and stage 2 builds "only when the caller itself is not ready" without deciding it.
- **ADR 0019, "The one clock assumption is that the control plane's own clock runs at close to the right rate while it waits out the lease.":** add "The control plane measures the wait on a clock that stops while the control plane does not run, so a pause lengthens the wait and never shortens it." Change it when leases are built. Stage 2 builds the clock.
- **design.md, Open questions:**
  - **"Internal protocol":** record the transport and the schema as above. HTTP/2 over TLS stays the recommendation for nodes beyond loopback.
  - **"What makes an outcome fail"** and **"The damping bound":** follow ADR 0028.
  - **"Runtime defaults":** after "a restart backs off from 5 s, doubling to 5 minutes", add "and failures in a row reset after ten minutes ready".
- **CONTEXT.md:**
  - **Session:** after "The control plane orders each node's sessions durably", add ", by the leader's term and the agent's incarnation".
  - **Add "Agent incarnation":** "The identity a node agent makes once and keeps across its own restarts. The log records which incarnation holds each node. _Avoid_: agent ID, boot ID."
  - **Add "Progress deadline":** "How long a changeset's target has to converge before its outcome fails. _Avoid_: timeout."

## Not handled

- **One node at a time.** Scheduling is "the smallest placeable name". Nothing moves, there are no cut-off behaviors or leases, and the mass-silence rule is meaningless with one node: every silence is total.
- **One instance per workload**, and no rollouts beyond a new generation.
- **No TLS, no node keys, no compression.** A node is whoever holds its bearer token. HTTP/1.1 `Upgrade` may not pass some proxies.
- **Assignments are sent whole.** There are no deltas, no bodies on demand, and no requests to the node (logs, exec).
- **Unknown fields are dropped.** Both ends are one build, and another build is refused by the schema hash. The capability table for overlapping releases comes with upgrades.
- **Observations do not survive a restart,** by design. Explain says so in its missing list.
- **No history compaction or decision retention.** Tombstones, decision history and stored decision request IDs grow without bound, as stage 1's request results do.
- **A decision refused again and again** is retried with backoff only. There is no breaker and no diagnosis naming it.
- **Explain stops at a cycle** and says so. ADR 0017's cycle scenario, where the real fault must still show, is not demonstrated.
- **The order a chain of diagnoses ends** follows each diagnosis's own evidence, on a fake node that reports readiness from a script. It is not decided.
- **No command removes a node's record,** so a reinstalled machine always waits for expiry.
- **An agent's state directory copied to a second machine** gives two agents one incarnation, and nothing detects it.
- **A restart by a node cut off from the control plane** (ADR 0028, Open) is not built. The fake node never restarts an instance on its own.
- **The settle time and the progress deadline are server-wide,** not per workload.
- **False pauses.** Under heavy load, a tick over 1 s late counts as a pause and delays judgments by up to `Grace`. It never hastens one.
- **The real runtime,** readiness probes, kills for memory of a child process, and adopting instances after an agent restart on a real node are stage 4's.
- **Step 8 needs `go` and the source tree.** With a prebuilt binary alone it is skipped.
- **A seed change** needs a fresh store until v0.1.0. Stage 1's script changes with it.

## Build log

### Slice 2: what was built

**What changed.**
- **`internal/runclock/runclock.go` is new.** It has `Running`, `Pause`, `Start`, `Now`, `LastResume` and `Pauses`, as the plan gives them, and imports nothing of this module.
  - A goroutine reads the monotonic clock every 100 ms. A gap over 1 s between two readings counts as a pause of the gap less one tick.
  - `Now`, `LastResume`, `Pauses` and `Paused` fold in any gap themselves first, so a reading right after a pause never counts the pause.
  - The start counts as a resume. The last 64 pauses are kept.
- **Added to `runclock` beyond the plan.**
  - `StartWith(tick, threshold)`, so the server can pass `timing`'s two values.
  - `Paused()` gives the count since the start and the total, for `status`'s `pauses` field, since the list keeps only 64.
  - `Lag()` gives `running_lag_ms`.
  - `Stop()` ends the goroutine.
  - `Pause.Gap` holds the raw gap between the readings either side.
- **`internal/timing/timing.go` is new.** It has `Settings`, `Real()`, `Scaled(n)` and `Grace()` with the table's values.
  - `Scaled` divides every duration except `PauseTick` and `PauseThreshold`, and leaves `Bucket` alone. The server's `--progress-deadline` then overrides the scaled deadline.
  - `Fields()` lists the values in force as `name_ms` pairs, `grace_ms` included, for `status`.
- **`cmd/nextgen/debug_clock.go` is new.** It adds `nextgen debug clock [--for D]` with one `case "clock"` in `debug.go`. It prints running time each second, each pause as it is found, and a closing line with monotonic time, running time and the total paused.

**Departure: what "pause 3.0 s" measures.** The plan's rule counts the gap less one tick, because a reading could have come up to a tick before the stop. In the debug command the readings are 50 ms apart, so a 3 s stop counts as 2.9 or 3.0 s depending on where the stop lands. The command therefore prints the gap as its headline and the counted length beside it: `pause 3.0 s (counted 2.9 s, the gap less one tick; ...)`. The clock itself follows the plan's rule. A counted pause is never longer than the real stop, so running time is at most one tick per pause ahead of real running time. A wait on the running clock is still never shorter than in real time.

**Done-when check.** Each run was `nextgen debug clock --for 10s`, with `kill -STOP` 3.3 s in, `sleep 3`, then `kill -CONT`. There were three runs on each machine.

| Machine | Printed pause (gap) | Counted | Running at the end, of 10.0 s monotonic |
|---|---|---|---|
| The cluster node, dev pod (`/work/stage2-s2`) | 3.0, 3.0, 3.0 s | 2.9 s each | 7.1 s each |
| The laptop (busy with the sizing study) | 3.0, 3.0, 3.1 s | 2.9, 2.9, 3.0 s | 7.1 s each |

Running time excludes the counted pause in every run: 10.0 − 2.9 = 7.1 s. The laptop's 3.1 s gap is `sleep 3` running long under the benchmark's load.

### Slice 1: what was built

**What changed.**
- **`internal/nodeproto` is new**, importing `ident` and `rev` only.
  - `schema.go` holds the seven messages and their parts exactly as the plan gives them, with `SessionNo.Compare`, `String` ("1.5.3") and `IsZero`. The line step 8 edits is `PortsAccepting []PortResult \`json:"ports_accepting"\` // step 8 renames this field`, as gofmt aligns it.
  - `conn.go` has the frame codec, `Conn` (`Send`, `Recv`, `SetReadDeadline`, `Close`), `Dial` and `Accept`, with `Format`, `Capability` and `MaxFrame`.
  - `check.go` has `Check` (the four rules, by reflection from `Msg`) and `SchemaHash`, "sha256:" over a text form of the schema: each struct reached from `Msg`, in field order, with each field's wire name and type. A type that encodes itself as text (an identity) is a leaf named by its Go type. Other named types are named by their encoding, so `rev.Gen` is `uint32`.
- **`cmd/nextgen/debug_protocol.go` is new,** with one `case "protocol"` in `debug.go`: `nextgen debug protocol [--check] [--hash] [--sample MSG] [--loopback]`. `--check` prints each violation and exits 2, or prints `ok <hash>` on one line.
- No new dependency. `go.mod` does not change.

**Added beyond the plan, for slice 5.**
- Constants `Path` (`/v1/node/connect`) and `Upgrade` (`nextgen-node/1`), so the route and the agent cannot disagree.
- `Schema()`, the text the hash is over, to see what a hash names.
- `Msg.Kind()` (`"hello"`, `"report"` and so on) and `Conn.RemoteAddr()`, for logs.
- `UpgradeError{Status, Body}`, returned by `Dial` when the server answers other than 101, so the agent can tell a 401 from a lost connection.

**Departures.**
- **`Send` has a write timeout of 10 s** (`WriteTimeout`), set before each frame. The plan is silent. Without it a peer that stops reading holds the writer, and the write mutex, for ever. `Send` is safe from several goroutines, so the session's reader (acks) and writer (pings, assignments) can share a `Conn`. `Recv` is for one reader.
- **`Accept` checks the upgrade headers and answers 426 itself** when they are missing, returning `ErrNotUpgrade`. The token stays the route's job, as the plan's opening order says: the route checks it, then calls `Accept`.
- **`Dial`'s context bounds only the dial and the upgrade.** It sets a deadline on the connection when the context ends during the handshake, then clears every deadline once the 101 arrives. It speaks `http://` only.
- **`Send` refuses a `Msg` that does not set exactly one field**, as `Recv` does, so a bad frame fails at its sender.
- **Unknown fields are dropped** on decode (`encoding/json`'s default), as "Not handled" says.

**Checked against the documentation** (Context7, pkg.go.dev `net/http`): `Hijack`'s connection "may have read or write deadlines already set", and its reader "may contain unprocessed buffered data", so `Accept` clears the deadlines and reads frames through the hijacked `bufio.Reader`. `ReadResponse` reads the 101 from the agent's own `bufio.Reader`, which then carries the frames. `reflect.Type.Fields()` (Go 1.26) walks the structs.

**The done-when commands,** on the laptop (Go 1.26.5, darwin/arm64), built with `nice -n 19 go build -p 2 -o bin/nextgen ./cmd/nextgen`:

```
$ bin/nextgen debug protocol --check
ok sha256:0c7d86552902030e72d426cb7fa76774adadb85b9cf538d9dbf9bba196634097
$ bin/nextgen debug protocol --loopback
server on http://127.0.0.1:53583, route /v1/node/connect, upgrade nextgen-node/1
agent: a wrong token is refused: upgrade refused: 401 Unauthorized: no such token
agent: upgraded
server: received Hello {"hello":{"node":"fake-a","incarnation":"01a25722-...","agent":"fake/stage2","capability":1,"schema":"sha256:0c7d8655...","inventory":[{"instance":"01a25722-...","generation":1,"state":"running","up_ms":9200,"ready":false,"ready_for_ms":0,"ever_ready":false,"max_ready_for_ms":0,"ports_accepting":[{"port":8080,"accepting":false,"error":"connection refused"}],"listening":[9090],"exit":null,"memory_limit":67108864,"memory_peak":12582912,"pull_error":"","output":["listening on :9090"]}]}}
agent: received Welcome {"welcome":{"session":{"gen":1,"term":1,"n":1},"ping_ms":5000,"silence_ms":15000,"reconnect_ms":500,"reconnect_cap_ms":30000}}
server: received Report {"report":{"session":{"gen":1,"term":1,"n":1},"seq":1,"echo":0,"assign_version":1,"executions":[{...as in the Hello...}]}}
agent: received Ack {"ack":{"session":{"gen":1,"term":1,"n":1},"seq":1,"refused":[]}}
ok: hello, welcome, report and ack passed through nextgen-node/1
```

(Identities and the repeated execution are shortened here.)

**The rules catch what they should.** An overlay of `schema.go` that tagged `Ready` as `json:"Ready,omitempty"`, typed `Echo` as `any`, and renamed the tag `ports_accepting` to `open_ports` built, and `--check` printed, with exit 2:

```
rule 1: Execution.Ready has JSON name "Ready", want lower snake case
rule 3: Execution.Ready is a bool with omitempty; false or 0 would read as absent
rule 2: Report.Echo is an interface (interface {}); every field is typed
```

Its hash was `sha256:5ee82aef...`, not the original's. `GOOS=linux GOARCH=amd64 go vet` passes for both new packages. The loopback was run on the laptop only: it touches no disk, and the cluster node was not needed.

### Slice 4: what was built

**What changed.**
- **`internal/fakenode` is new.** `go list -deps` shows it imports `nodeproto`, `timing`, `ident` and `rev` of this module, and nothing else.
  - `script.go`: `Script`, `Behaviour`, `ParseScript` and `ParseBehaviour`, for every behaviour in the plan's table and the `+die:D` modifier. A workload the script does not name behaves `ok`. Script durations are taken as written; only the built-in times are scaled.
  - `sim.go`: the evaluation. An execution's state is a pure function of its record (assignment, behaviour, start wall time, the built-in times it started with, and a stop time) and the control log's exits, at a wall time.
  - `node.go`: `Node`, on its state directory. `Open` makes the directory and its `incarnation` on first use, holds `lock` with `flock` (`LOCK_EX|LOCK_NB`, so a second node on the directory fails at once), and adopts every instance in `instances.json`. Then `Assign`, `StopAll`, `Inventory`, `Changed`, `Sent`, `DieDue`, `Held`, `Behaviour`, and `AppendExit` for the control log.
- **`cmd/nextgen/fake.go` is new,** with one `"fake"` line in the mode table: `nextgen fake sim --script S --for D [--dir DIR] [--time-scale N] [--json]`, and `nextgen fake exit --dir DIR --workload NAME [--code N]`.

**How the simulation reads.** Times are from the start of the process (after the pull).
- `ok`: the declared port accepts at once; ready from `MinUp`.
- `fail`: `failed` at the pull's end with a registry-style `pull_error`.
- `exit:N`, and `needenv:V` without V: exit N (or 1) at the scaled exit-on-start, never ready.
- `oom:M` over the memory limit: exit 137 with `oom_killed` at exit-on-start, peak at the limit. Under it, it runs as `ok` with peak M MiB.
- `listen:P`: listens on P only. The declared port never accepts unless it is P.
- `late:D`: the port accepts from D; ready from the later of D and `MinUp`.
- `flap:A/B`: ready from `MinUp` for A, not ready for B, repeating. `ready_for_ms` is the time into the current ready phase, and `max_ready_for_ms` is at most A.
- `crashready:D`: ready at `MinUp`, exits 1 D later, `ever_ready` true.
- `waitfor:W`: ready while the node's live instance of W is ready (evaluated at the same time, eight levels deep at most).
- An exit in `control.log` ends the execution of that workload that was running at its time, as having happened then, if it comes before the behaviour's own end. An exit from before the execution's process started is ignored, so it never reaches a later generation.

**Departures.**
- **The built-in times come from `timing.Settings`** (`FakePull`, `MinUp`, `FakeExitOnStart`, through `TimesOf`), and **each record keeps the times it started with.** So an instance adopted by a node started with another `--time-scale` evaluates as it began. The plan is silent on that case.
- **`fake sim` takes `--dir`.** The done-when's second run needs a directory to adopt from. Without `--dir` it uses a temporary directory and removes it.
- **`fake sim` assigns for itself.** With no control plane, each workload the script names gets one instance, `<workload>/0` at generation 1, port 8080, memory 64 MiB, `service`, unless the directory already holds that workload's instance, which it adopts. Its reports carry no session.
- **`fake exit` is built now, not in slice 5.** It is a dozen lines, and without it the control log could not be tried. Its line is `exit WORKLOAD CODE TIME`, the time in RFC 3339 with nanoseconds, UTC.
- **Control events are not copied into `instances.json`.** `control.log` is append-only and is read again whenever it grows, so the events are in one place. The evaluation is pure either way.
- **A stopped execution stays in the inventory, reported `stopped`, until the next `Assign`,** which drops it. The plan says only that it is "then reported `stopped`". A stopped execution keeps the facts it had at the stop, its exit included if it had already exited.
- **A held instance at a new generation in `Assign` starts a new execution then.** The old one is replaced at once, with no stop of its own. The same generation keeps its execution and takes the new live fields.
- **`instances.json` is written by rename without a sync.** It must survive the fake node's process, not the machine.
- **When a report counts as a change:** state, readiness, `ever_ready`, the exit, the pull error, listening ports, port results, and the set of executions. `up_ms`, `ready_for_ms`, `max_ready_for_ms` and output, which count up or only describe, do not.
- **`+die`:** `Sent(inv, now)` arms the death the first time a sent report shows that instance ready; `DieDue(now)` then fires D later, after recording `died` in `instances.json`, so a node restarted on the directory does not die again. `fake sim` honours it too, exiting 1 with no cleanup.
- **Limit:** `waitfor`'s `ever_ready` and `max_ready_for_ms` cover only the current ready period, since W's history is not kept. Step 1 does not read them, because `web` never exits.

**The done-when commands,** on the laptop:

```
$ bin/nextgen fake sim --script 'x=flap:400ms/400ms,y=crashready:400ms' --for 3s --dir $S/sim1
fake node in .../sim1, incarnation 01a25725-3495-747f-a368-bd1ed8902524; pull 300ms, min up 1s, exit on start 800ms
assigned x/0 01a25725-3495-7ee0-9e57-ecb1210cba9c generation 1 (flap:400ms/400ms)
assigned y/0 01a25725-3495-72e9-8827-7fab64d1ad2f generation 1 (crashready:400ms)
+0.000 s report 1: x/0 g1 pulling; y/0 g1 pulling
+0.300 s report 2: x/0 g1 running not ready (up 0 ms); y/0 g1 running not ready (up 0 ms)
+1.300 s report 3: x/0 g1 running ready for 0 ms (up 1000 ms); y/0 g1 running ready for 0 ms (up 1000 ms)
+1.700 s report 4: x/0 g1 running not ready (up 1400 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+2.100 s report 5: x/0 g1 running ready for 0 ms (up 1800 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+2.500 s report 6: x/0 g1 running not ready (up 2200 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+2.900 s report 7: x/0 g1 running ready for 0 ms (up 2600 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+3.000 s end: x/0 g1 running ready for 100 ms (up 2700 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
kept 2 instances in .../sim1
$ bin/nextgen fake sim --script 'x=flap:400ms/400ms,y=crashready:400ms' --for 3s --dir $S/sim1
fake node in .../sim1, incarnation 01a25725-3495-747f-a368-bd1ed8902524; pull 300ms, min up 1s, exit on start 800ms
adopted x/0 01a25725-3495-7ee0-9e57-ecb1210cba9c generation 1 (flap:400ms/400ms), assigned 3.0 s ago
adopted y/0 01a25725-3495-72e9-8827-7fab64d1ad2f generation 1 (crashready:400ms), assigned 3.0 s ago
+0.000 s report 1: x/0 g1 running ready for 134 ms (up 2734 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+0.301 s report 2: x/0 g1 running not ready (up 3034 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
+0.701 s report 3: x/0 g1 running ready for 34 ms (up 3434 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
...
+3.001 s end: x/0 g1 running not ready (up 5734 ms); y/0 g1 exited code 1 after 1400 ms, ever ready (longest 400 ms)
```

The second run keeps the incarnation and both identities. `x` picks up its flap where the wall clock puts it (up 2734 ms, 134 ms into a ready phase), and `y`'s exit is the same fact with the same numbers.

**The other behaviours, the lock, `+die` and the control log,** at `--time-scale 10` (pull 30 ms, `MinUp` 100 ms, exit on start 80 ms), with the script `missing=fail,crash=exit:1,listener=listen:9090,hog=oom:200,api=needenv:DB_HOST,web=waitfor:ok1,ok1=late:300ms,w4b=ok+die:200ms`:
- At 0.15 s: `api` and `crash` exited code 1 after 80 ms, never ready; `hog` exited code 137 after 80 ms (out of memory); `missing` failed with its pull error; `listener` running, not ready; `w4b` ready.
- At 0.35 s: `ok1` and `web` ready, and `the fake node exits with no goodbye (die)`, exit 1: 200 ms after `w4b`'s first ready report.
- A second `fake sim` on the directory while another held it: `state directory ... is held by another fake node`, exit 1. The node that held it did not die again.
- `fake exit --workload ok1 --code 3`, then `fake sim` on the directory: `ok1/0 g1 exited code 3 after 678 ms, ever ready (longest 378 ms)`.

**For slice 5.** `fake run` should: build the Hello's inventory from `Inventory`; send a report on each `Ping` and whenever `Changed` says so, checking every 50 ms; call `Sent` after each report and exit with no goodbye when `DieDue`; pass each `Assign`'s set to `Assign`; and on `S0102` call `StopAll` and print `replaced by another agent; stopped N instances`. The `Hello.Agent` version string is not fixed by the plan; `debug protocol`'s sample uses `fake/stage2`.

### The script: `scripts/stage2.sh` and `examples/stage2/`

**What was written.** All nine steps of the demonstration, in the style of `scripts/stage1.sh`.
- **The header** lists every command line and output line the script relies on beyond the plan's fixed lines, each marked with the slice that prints it. Change the list and the script together.
- **Settings.** `NEXTGEN=` takes a prebuilt binary; otherwise the script runs a niced `go vet` and build. `STEPS=` runs a subset. `STAGE2_SCALE` is the time scale, default 10; scales other than 10 are refused except for steps 2 and 3.
- **The build checks** are stage 1's import rule, plus the fake node's: `go list -deps ./internal/fakenode` must name none of `store`, `admission`, `session`, `evidence`, `controllers` or `view`.
- **Server.** It runs with `NEXTGEN_TEST_HOOKS=1 --time-scale 10 --progress-deadline 8s`, and on every restart reuses its first address with `--listen`, so agents redial the same port.
- **Helpers.** `fake`, `waitfor` (polls every 100 ms against an extended regular expression), `dec_count`, `vf`, `nodef` and `retire`. `retire` deletes a workload and waits for its tombstone.
- **Step endings.** Every step ends with `failed_entries` 0 and retires its workloads.
- **Step 8** builds the three overlays with `go build -overlay`. It runs (c)'s binary on a store of its own and pairs (c)'s server with the original fake node for `S0105`. It prints `SKIP 8: needs go and the source` when `go` or `internal/nodeproto/schema.go` is missing. The script then ends `PASS except 8 (skipped)`. With `NEXTGEN=` set and `go` present, step 8 still runs, against the source tree.
- **`examples/stage2/`** holds the plan's 13 files, each with `ready_within: "1s"`, plus two more:
  - `p8.json`, for step 8's `listener` and `good`;
  - `tenant.json`, the template the script fills for each tenant.
  - The workload files validate with stage 1's `debug validate` against the current seed. The new fields the plan adds (`ready_within`, `calls`, `env`, `memory`) are not in the seed yet, so this check proves only the file shape.

**What was checked.**
- `bash -n` passes.
- shellcheck at warning level gives one false positive: `TOKEN_fake_b` is set through `eval`.

**Unrun.** No step has run. They need slices 3 to 7 (tokens for nodes, `decisions`, `node`, `view`, `explain` and the fake node's agent). The lines below are guesses about output the plan leaves open; check them first when the script first runs.
- **Step 1.** The view's first line carries `rev R`.
- **Step 3.** `history --id` prints `failures` and `backoff_ms` as `name=value` or `name: value`.
- **Step 4.** `w4b` is still `progressing` and `unknown` 2 s after fake-a dies. That holds only while the agent's session is in grace (6.5 s at scale 10).
- **Step 5.** C2's takeover is awaited for up to 3 × expiry plus 5 s.
- **Step 7.** `decisions --target`: the plan does not list this flag, and step 7 needs it to show that no decision for W1 follows the reconnect.
- **Step 9.** The one allowed decision is recognised by naming the workload and `converged`.

### The macOS runs owed from stage 1

The sizing study had finished, with no `verify/sizing` or `storespike` process left. Each script then ran once on the laptop:

| Script | Result | Time |
|---|---|---|
| `scripts/stage1a.sh` | PASS | 37 s |
| `scripts/stage1.sh` | PASS, all ten steps | 20 s |

In `stage1a.sh`'s step 7 smoke load, 3,000 puts at 300 a second gave p50 7.5 ms, p99 20.6 ms and max 37.1 ms under `F_FULLFSYNC`, with none lost.

### Slice 3: what was built

**Done when, met.** In the dev pod, on a fresh store each time:
- `scripts/stage1.sh` passed twice, all ten steps, including the fixes' cases. The second run took 31 s. Step 1 now reads `seed: 8 kinds at kind revision 1, generation 1, bootstrap_index 3, schema objects 61`.
- `nextgen debug decide` prints `committed`, then `replayed`, then the stale update's refusal:

```
committed decision 01a25751-967a-... at index 1.7: insert instance api/0 rev 1.1, insert placement api/0.1 rev 1.1
  placement api/0.1 image = "docker.io/library/busybox:1.37"
  placement api/0.1 port = 8080
  placement api/0.1 workload_rev = "1.1"
replayed decision 01a25751-967a-... from index 1.7
committed update of api/0 from rev 1.1 to 1.2
error[D0101] api/0: stale: instance api/0 is at rev 1.2, decided from 1.1
```

It goes on to show each other refusal once (D0103, D0105, D0106, D0104 twice, D0102), a diagnosis that commits, the owner's delete, and `controller:retirement`'s tombstone: `workload api is retired, writer owner`. A server started on the same directory then lists the five decisions with `decisions`.

**What was built.**
- **`kinds`.**
  - The stage 2 fields of `placement`, `instance`, `outcome` and `diagnosis`, and the new kind `node_session`, as the plan's table gives them. The seed has eight kinds.
  - `KindRev.Diagnoses`, `DiagnosisDecl` and `FactDecl`. The kind that describes kinds gains field 6, `diagnoses`. A tenant kind that declares any is refused with P0505. A release kind's declarations are checked: unique codes, fact types (int, quantity, string, list of strings), placeholders that name declared facts, and a first message line that names required facts only.
  - The seven declarations on `workload`, R0101 to R0107. Messages and help use `{fact}` placeholders; slice 6's renderer fills them.
  - `CheckFacts(decl, facts)`, for D0104, and `ValidateSome`, which checks only the fields an update gives.
  - `seedDefs` panics if a copied field is not an optional field with the same name and type as its source.
- **`entry`.** Type `decision`, op `tombstone`, and `Entry.Decision{ID, Tenant, Target, Controller, RequestID, Reason, Notes}`.
- **`store`.**
  - The table `store_decisions`, indexed by log index and by target.
  - State `Retired = 2`. The applier writes a tombstone only over a retiring row at the matching revision; its tripwire checks both.
  - A decision's rows carry the decision's identity in the changeset column.
  - The view gains `Belonging`, `ByIndex` and `Decisions`. `Decisions` filters tenant, target and controller in SQL and the kind in Go, 500 records at a time.
  - `Status.Term` and the figure `decisions`.
- **`admission`.**
  - `Decide` (in `decide.go`), with D0101 to D0106.
  - Superseding in `Apply`: an update or retirement of a kind that converges by controller marks the object's progressing outcome `superseded`, with `superseded_by` the new changeset. It reads the outcomes of the changeset that wrote the current revision. The canonical diff leaves decision-kind rows out, so approvals still match.
  - `Plan` prints derived lines through `internal/derive`: `derives: instance api/0 (service), placed when a node has a session` under a new workload, `stops: ...` under a deleted one, and each changed field's effect after its line (`replace: a new placement generation`). `internal/derive` is a stub of `Instances`, `NeedsNewGeneration`, `Effect` and `Lines`; slice 6 adds `Copies` and `Runs`.
- **`authz`.** `Principal.Node`, whose actor is `node:<name>`; op `node`. `AdminOnly` grants op `node` only to a node principal with role `node`, and refuses a node principal everything else. A token line has a person or a node, never both; a node's role is `node` alone; no token stands for a controller.
- **`api` and `cli`.**
  - `GET /v1/decisions`, and `decisions --from INDEX [--tenant T] [--workload NAME | --target ID] [--kind K] [--controller C] [--count]`.
  - `token add --file F --node NAME`.
  - `get --id ID --field state` prints `retired` for a tombstone.
- **`debug decide [--dir D]`.**

**The queue key, and its bound.** A decision's turn is keyed `fairq.Key{Tenant: the target's tenant, Actor: the controller}`. A `node_session` decision has no target and uses the root tenant.
- **One actor among the tenant's writers.** Each controller is one actor of its own in the tenant: `controller:instances` and `controller:diagnoses` are two actors, apart from the people and agents who write there. The queue's rule then gives the bounds in `internal/fairq`'s package comment. With n tenants waiting and m actors waiting in the request's tenant, the controllers counted among the m:
  - **The tenant's own writers.** A person or agent in the tenant is served within 1 + (n−1) + (m−1)·n + 1 turns, however many decisions a controller has queued.
  - **Other tenants.** Another tenant is served within 1 + (n−1) + 1 = n + 1 turns, whatever the controllers write.
  - **The cost.** Every controller active in a tenant adds one to m. In a tenant where all five controllers are waiting alongside one person, m = 6, and the person waits up to 2 + (n−1) + 5n turns.
- **No collisions.** `controller:x` cannot collide with a person, agent or node name, because a token's names may not contain a colon, and a node's actor is `node:<name>`.
- **Waiting turns.** A controller may have at most `MaxWaiting` (4) turns waiting. One more is refused with Q0101, and slices 5 and 6 must retry after `RetryAfter`.

**Request IDs.** A decision's content hash covers the operation `decide` and the decision as received, so one ID cannot answer an apply, an approval and a decision. It is scoped to the controller as actor. The same ID with the same content replays, as `debug decide` shows; with other content it is P0701.

**Engine limits for decision rows.** A decision admission accepts always applies:
- **Size.** At most `MaxChanges` (1,000) rows, a reason of 1 to 1,024 bytes, and an entry within `entry.MaxBytes`, which the turn checks as before.
- **Kinds.** Every row's kind is a release decision kind, whose field counts and identities the seed fixes. The only exception is the tombstone, which takes the declared object's own kind revision.
- **Values.** Each value is converted by the kind's type: integers fit SQLite's INTEGER, and strings are within `max_len`.
- **Identities.** An insert's identity is unused in `store_objects`, and no identity appears twice in one decision. Either would otherwise break a primary key at apply.
- **Updates and tombstones.**
  - An update names an object of the row's kind and writes to that object's own kind revision table.
  - Its Prev is the stored revision, so the tripwire matches.
  - A tombstone's target is retiring at that revision.
- **References.** At most one belongs-to reference per row and field, so `store_refs`' key holds.

**Departures from the plan.**
- **Identities, not references by name.** A decision row holds the identity of the declared object it is about (and of instances and placements) as a string field (`max_len` 36), not a `ref` by name. Names are reused while a retiring object still holds one (assumed choice 10), so a name could point at the wrong workload. The belongs-to reference (obligation 2) is still written in `store_refs`, by admission, on the field that holds the target's identity, so `Belonging` and dependency checks work as planned. `placement` therefore gains a field `workload`, which is its index.
- **Identities on insert.** A controller may give an insert's identity, so an instance and its placement in one decision can name each other. Admission checks the identity is not zero and not used. Without one, admission makes one.
- **Row names.** A decision row's name matches `^[a-z0-9][a-z0-9./_-]{0,252}$`, so `api/0` and `api/0.1` are names.
- **Updates give only what changes.** Updates are validated by `ValidateSome`. Null makes an optional field absent and is refused for a required one. An update may not set the target's field or a copied fact.
- **Copies.**
  - Copied facts on an insert are overwritten with the target revision's values, whatever the controller sent; `debug decide` sends a wrong `image` to show it.
  - `workload_rev` is set by admission.
  - A copied field and its source must have the same name and type, and the seed checks this.
- **The target's state (D0102).**
  - A live target takes any row but a tombstone.
  - A retiring target takes updates, outcome inserts and the tombstone. It refuses placement, instance and diagnosis inserts: nothing new is placed or opened.
  - A retired target takes outcome updates only.
  - A target in another tenant than the decision's is also D0102. So is a row of a kind that belongs to a declared object in a decision with no target.
- **D0105.** The placement's generation must be the stored instance's plus one, or 1 when the instance is inserted in the same decision. When the same decision also writes the instance's generation, the two must match.
- **D0106** looks up `node_session` by its `node` index, or a session inserted in the same decision.
- **Notes.** `entry.Decision.Notes` holds one short line per row, which admission writes, for the `decisions` line: `R0104 open`, `R0102 ended ready`, `lost node fake-a generation 3`, `converged`, `retired`. The plan has no such field. Without it, the line would need each row's history read back.
- **Not over HTTP.** `Decide` needs a controller principal. It is called in-process, as the controllers will be, and no endpoint takes a decision.
- **Extra flags.** `decisions` also takes `--controller`. `--workload` resolves a live workload by name; for a retiring or retired one, use `--target`.

**`stage2.sh`.**
- **Step 7's `--target`** is built as the step uses it; the step is unchanged.
- **The header's `[3]` entry** now gives the line's form. It also says what each row's note holds, and that an execution's end (`ended (exit 1 after ready ...)`) is in the decision's reason, which the controller of slices 5 and 6 writes.
- **Other lines.** The script's other uses of `decisions` (steps 2, 3, 4, 6 and 9) match the notes as built.

**For slices 5 and 6.**
- Controllers call `admission.Decide` with `authz.Principal{Controller: admission.Instances}` and the other names in `decide.go`.
- Give `Tenant` (the target's tenant identity), `Target` and a fresh `RequestID` per decision. Keep the same ID when retrying after an unknown result.
- A refusal comes back as `*admission.Rejected`; D0101 means re-read and decide again.
- **Retirement** is a decision by `controller:retirement` with one `tombstone` row of the target, at its retiring revision.
- **Superseding** is done by `Apply`. `controller:outcomes` only moves progressing outcomes to `converged` or `failed`.

**Evidence.** `go vet ./...` is clean and `gofmt` is clean. These results are in the pod, from `/work/stage2-s3`:
- **`stage1.sh`.** Two PASS runs; the second took 31 s.
- **`debug decide`.** Its output is as above.
- **`decisions` through a server** on `debug decide`'s directory:

```
1.6 controller:sessions the cluster: fake-a joined [insert node_session fake-a node fake-a incarnation 01a25753-...]
1.7 controller:instances workload api: first placement of api/0 on fake-a [insert instance api/0 placed generation 1 node fake-a, insert placement api/0.1 first node fake-a generation 1]
1.8 controller:instances workload api: api/0 is stopped [update instance api/0 stopped generation 1 node fake-a]
1.9 controller:diagnoses workload api: api exited after ready [insert diagnosis api/0 R0104 open]
1.11 controller:retirement workload api: api/0 stopped [tombstone workload api retired]
```

On the laptop, outside the scripts, a plan of an image change printed `image (field 1): "...:1.37" -> "...:1.36"    replace: a new placement generation`. The outcome of the earlier changeset then read `state superseded`, with `superseded_by` the new changeset. The laptop run of `stage1.sh` stays owed.

### Slice 5: what was built

**What changed.**
- **`internal/evidence`.** `Store` keeps, per instance, the last counted report at its current generation and the first counted end. `count.go` applies the seven counting rules in order; the registry applies rules 1 and 2 before it calls `Accept`. `Health` reads `unknown` once the echoed tick is older than `Fresh`, measured on the monotonic clock. `Ended`, `Late` (the last 16) and `Flips` complete it. `OnChange` names each instance whose evidence changed.
- **`internal/session`.** The registry:
  - opens sessions in the plan's order: token, Hello within 5 s, node name (S0103), schema (S0105), ready (S0104), then the per-node mutex and the recorded incarnation;
  - writes `node_session` as `controller:sessions` at a first join and at a takeover, adding the old incarnation to `replaced` (the last 8);
  - refuses S0101 while the recorded incarnation's session is live, with retry after the time left, and S0102 with `stop_all` for a replaced incarnation;
  - numbers sessions `(generation, term, N)`, with the generation and term read once at start and N counted in memory;
  - runs each connection: a reader that counts reports and acks them, and a writer that pings every keepalive and sends the assignment set when it changes.
- **The long-pause rule.**
  - A session's deadline is the later of last heard plus `Expiry` and the last resume plus `Grace`, both on the running clock. Every recorded node starts awaiting with the start plus `Grace`.
  - Nothing is written at expiry. Expiry only lets another incarnation take over.
  - A report's age is the monotonic time since the tick it echoes was sent. The last 64 ticks are kept per session; an unknown echo is stale.
- **`internal/controllers`.**
  - `controller:instances`: first placement, ends, restarts and the stop of a retiring workload's instance.
  - `controller:outcomes`: convergence.
  - `controller:retirement`: the tombstone.
  - Each runs a deduplicated work queue of workload identities with four workers. The store's changes, evidence changes, session openings and closings, and a resync every keepalive queue workloads.
- **`internal/decider`.** One function, `Do`, which sends a decision until admission answers it (below).
- **`internal/view`.** Reads shared by the session registry, the controllers and the API: the kinds, field values by name, every tenant and workload, a workload's instance and current outcome, a node's recorded session, a node's assignment set, and the workload view.
- **`api`.**
  - `GET /v1/node/connect`, the upgrade route. It checks the token itself: a principal with no node gets 401. It has no body limit or timeout wrapper.
  - `GET /v1/node?name=`.
  - `GET /v1/view?tenant=&kind=workload&name=`.
  - `status` adds `sessions_open`, `pauses`, `last_pause_ms`, `running_lag_ms` and every timing value.
- **`cli`.** `node NAME [--field F]` and `view workload NAME --tenant T [--field F]`.
- **`server`.** `--time-scale N` and `--progress-deadline D`. It starts the running clock, evidence, the registry and the controllers after the seed. It logs sessions and decisions to stdout, one timestamped line each.
- **`fake run` and `fake report`,** in `cmd/nextgen/fake_run.go`.

**Departures.**
- **Parts of slice 6, built minimally,** because steps 4, 5 and 6 read them. Slice 6 replaces or extends each.
  - The view: no diagnosis lines, and `diagnosis.code` and `diagnosis.line` print empty.
  - Outcomes converge, but none fails at the progress deadline yet.
  - Ends, failures in a row, backoff and restarts follow "Restarts, backoff and failures in a row", without the reset rule.
  - Retirement.
- **A connection the agent closes counts as heard at its close.** A connection the control plane closes for silence does not. Without this, a `kill -9` of an agent that last reported up to one keepalive earlier expires its session 2.5 to 3 s later at scale 10, and step 6's window of 3 to 4.5 s fails at its low end. The cost: a closed connection extends the session by at most one keepalive.
- **What "missing from a full inventory" means.** An instance placed on the node and absent from a report is gone only if the agent had applied an assignment set carrying that generation (the report's `assign_version`). The exception is the Hello of a first join or a takeover, where the new incarnation cannot hold the old one's executions, so every placed instance it lacks is gone. What an incarnation has acknowledged is kept in memory across its sessions, not across a restart.
- **A Hello's inventory counts as a fresh report,** aged from the moment the Hello arrived. Tick 0 is the Welcome.
- **The S0101 text for a node with no session since the start** reads `node fake-d has a live session from before the control plane started from another agent ...`. It keeps the prefix step 6 checks.
- **A placement runs a revision when its copied facts equal the revision's.** Slice 6 may want `derive` here instead.
- **`Away` was not built.** Health reads unknown by age alone, and nothing read it.
- **`fake run`** logs an Ack's refusals as `report N: CODE message`, not `refused ...`, which the script reserves for session refusals. After a refusal with a retry time it waits that time plus 20 ms; otherwise it waits full jitter.
- **`fake report`** uses a fresh incarnation each run, with the agent string `fake/stage2 report`. Its first run under a node name is that node's first join; a second run within the expiry is refused S0101. It sends one report echoing tick 0 and waits for its Ack.
- **`GET /v1/node` for an unknown node** answers 404 with no code.

**Slice 4's list, decided.**
- **Stopped executions.** The node keeps a stopped execution until the next `Assign`, as built. For a retiring workload, a counted `stopped` report, or the execution's absence after an acknowledged set, is the end, and the instance becomes `stopped`.
- **A new generation in `Assign`** starts a new execution at once, as built. Evidence is keyed by instance and generation, so the old generation's reports become late (E0103).
- **What counts as a change:** as built. `fake run` also sends a full report on every Ping, whether or not it changed.
- **Wiring `fake run`:** as slice 4 advised. The agent string is `fake/stage2`.

**Q0101 and a controller that stays refused.** `decider.Do` handles every decision, the session registry's included.
- **Q0101:** nothing was proposed. It waits the `RetryAfter` named, at least 10 ms, and sends the same decision with the same request ID. It never drops the decision.
- **An unknown result** (the commit deadline, a lost turn): it sends the same decision with the same request ID after 100 ms, doubling to 10 s. If the first commit landed, admission replays it.
- **A rejection** (D0101 and the rest): `Do` returns it. The work queue retries the workload after 100 ms, doubling to 10 s per workload. That run reads again and decides again, with a new request ID.
- **A controller refused Q0101 again and again** keeps one decision per worker waiting. Each resends no faster than `RetryAfter`, and its other workloads wait in the queue, deduplicated, so nothing is lost and nothing spins. There is no breaker and no diagnosis, as "Not handled" says.
- **A `node_session` write** that stays unanswered for 10 s refuses the agent with S0104, and the agent retries.

**`internal/diag`** is not written. Nothing in this slice renders a diagnosis. It fits better alongside the diagnoses controller in slice 6.

**What this means for the ADRs.** Nothing new. The closed-connection rule is a detail of how "last heard" is measured.

**Dependencies.** None added.

**Evidence.** `go vet ./...` and `gofmt` are clean. These results are in the pod, from `/work/stage2-s5`:
- **`STEPS="4 5 6" scripts/stage2.sh`.** PASS on all 5 runs, step 4(b) included; the last used the final binary. One run printed:

```
refused E0102 instance 01a25763-0fc6-79f3-a7be-330ae54f11a8 is not placed on node fake-b
(a) fake-b's report was refused; the only decision since is fake-b's first join
(b) while fake-a is away: w4b progressing, unknown, nothing written
after the restart: generation 1's exit recorded, generation 2 placed after 500 ms, converged in session 1.2.3 (fake-a died in 1.2.1)
C2 refused with S0101, then welcomed; z5 restarted on C2 at generation 2 as lost
after the restart: C1 refused S0102, stopped 1 instance, exited 3; C2 back in session 1.3.1, z5 still at generation 2
overlap: C2's generation 2 started 2.4 s before C1 stopped (C1 was stopped by SIGSTOP all that time)
D2 took over 3.1 s after D1 died, with one node_session decision; d6 at generation 2 as lost, no backoff
```

- **`scripts/stage1.sh`.** PASS three times, the last with the final binary. A run takes about 31 s.

The laptop run of `stage1.sh` stays owed.

### Slice 6: what was built

**What changed.**
- **`internal/derive`.** `Copies` (image, command, port, isolation, lifecycle, memory, env) and `Runs(placement, revision)`, which compares those facts by name. `controller:instances` and `controller:outcomes` both use `Runs`; the slice 5 copy in `outcomes.go` is gone.
- **`controller:instances`.**
  - A revision that needs a new generation (`Runs` false) restarts the instance at once on the same node, with reason `revision`, from `placed` or `backoff`. The same decision resets failures in a row and `backoff_ms` to 0.
  - The reset rule: a counted fresh report showing the instance ready for at least `ResetAfter` resets failures in a row and `backoff_ms` to 0, in one decision.
- **`controller:outcomes`.** A progressing outcome not converged by the progress deadline fails. Its reason is `not converged within 8 s; error[CODE]`, and its evidence copies the open diagnosis's identity, code and facts. With no diagnosis open, it says what is missing, such as `no counted report since session 1.2.4 seq 15`. Only a progressing outcome is ever written, so a decided one never changes.
- **`controller:diagnoses`,** in `internal/controllers/diagnoses.go`. It runs its own queue with four workers, like the other three.
  - It reads the instance's current generation in the evidence. A counted end gives R0101, R0102, R0103, R0104 or R0106. A lost end, a stop and a job's exit 0 give nothing.
  - A running, not-ready execution, fresh and up at least `ready_within`, gives R0107 if a callee has an open diagnosis or a fresh not-ready report, and R0105 otherwise. A callee whose evidence is unknown blames nothing.
  - One diagnosis is open per workload. A different code, or the same code at a new revision, replaces it in one decision (two rows). The same code with other facts writes nothing.
  - It ends `ready` on a fresh ready report, if the bucket holds two. It ends `retired` when the workload starts retiring, whatever the bucket.
  - A diagnosis row's change queues every workload's diagnoses (for R0107's callers) and the target's outcome.
- **`internal/diag`.**
  - `Render` gives a diagnosis's first line from its stored facts, its further lines and its help. A line or help naming a missing fact is dropped. Durations render in seconds to a tenth, bytes in the largest binary unit that divides them, and lists joined with commas.
  - `Buckets` is the damping bucket: 6 transitions, one more every `Refill`. An opening spends one, an end one, a replacement two. An end waits until two are in hand. A new revision refills it.
  - After a start, a workload's bucket is rebuilt from its `controller:diagnoses` decisions in the last 6 × `Refill`, each costing its row count. So a restart does not refill it.
- **The view.**
  - The outcome line names its changeset, the log index of its decision, and its reason.
  - A `now` line gives the last counted report: `running 9.2 s, not ready (report 0.3 s old, session 1.5.1 seq 18)`. With no instance it says `waiting for a node with a session`.
  - The open diagnosis follows: its first line, its further lines, then the live facts (failures in a row, next retry, R0107's cause chain and deepest known cause), its help, and `damped: ...` while an end waits for the bucket.
  - `--field diagnosis.code` and `diagnosis.line` print their values.
- **The cause chain** is followed when read. Each callee's open diagnosis adds `caused by error[CODE] ...  (name)`. It stops at the first code that is not R0107, which is the deepest known cause. A callee seen twice prints `cycle:`. A callee with no diagnosis prints its last report. A gone callee says so.
- **The decision counters.** `decider.Do` counts Q0101 refusals, resends after an unknown result, and the longest a decision waited from first send to answer. `status` shows them as `decision_refusals`, `decision_resends` and `decision_longest_wait_ms`. The server logs them once a minute when they change, and at shutdown.
- **`history --id`** already printed every field as `name = value`, so step 3 reads `failures` and `backoff_ms` from it unchanged.

**Where the progress deadline sits (assumed choice 8).** Its value is in one place: `ProgressDeadline` in `timing.Real()` (`internal/timing/timing.go`), 10 minutes, scaled with the rest. `server --progress-deadline` overrides it. The rule that applies it is in one place too: `reconcileOutcome` in `internal/controllers/outcomes.go`. The deadline runs from the outcome's creation, which is its identity's time. Following rule 3 of the long pause, it never passes within `Grace` of the control plane's start.

**Departures.**
- **Controllers close their store view before deciding.** The store has four read connections. In slice 5 every worker held its view open while `decider.Do` waited for the commit, and admission needs a read of its own. With a fourth queue, sixteen workers held all four connections until the 2 s read budget freed them. The session writer could not read the assignment set, so agents timed out every 2 s and every decision was late. Step 1's first run failed this way. `decide` now closes the view first; a second close is a no-op. The cost: a decision is made from a view that is closed by the time it commits. That was already so in effect, since admission checks each row's previous revision.
- **The fake node keeps a stopped execution until a report has shown it stopped.** Slice 4 dropped it at the next `Assign`. When a retiring workload's instance left the set and a new one joined within milliseconds, as in step 7, the stop was never reported. The instance was never `stopped`, and retirement hung. A record now carries `stop_sent`.
- **Two script changes.**
  - Step 1 retired `api` before `web`. The store refuses that with P0301, since `web` calls `api`, so step 1 now retires `web` first.
  - Step 7 allowed at most one decision about W1 after the reconnect, containing `stopped`. But the plan's retirement order puts three there: the instance stopped, the tombstone, then the delete's outcome converged. Explain must then show W1 retired. The step now allows exactly those three kinds, and at most one instance decision. This keeps the plan's claim that no later decision makes W1's instance ready.
- **The view's outcome line** now begins `outcome   changeset C <state> at <index> for rev R`, adding the word `changeset` and the decision's index, as the plan's sample shows.
- **R0105 with no declared port** has an empty `ports` fact, so its first line shows `?` there. The plan does not say what it should say.

**What this means for the ADRs.** Nothing new. The read-connection lesson belongs to the build: a controller must not hold a read while its decision waits.

**Dependencies.** None added.

**Evidence.** `go vet` and `gofmt` are clean on `internal/...` and `cmd/...`. These results are in the pod, from `/work/stage2-s6`:
- **`STEPS="1 2 3 4 5 6 7"` at scale 10: PASS.** flappy flipped 150 times, with 11 diagnosis transitions against a bound of 12, and 13 decisions in all. crashy reached 7 failures in a row, with backoffs `500 1000 2000 4000 8000 16000 30000`, every opening R0104, and 24 decisions for 7 executions and 9 transitions.
- **`STEPS="2 3"` unscaled (`STAGE2_SCALE=1`), watched for 600 s: PASS.**

| Workload | Decisions in its first ten minutes | Plan's bound |
|---|---|---|
| flappy | 13 (1 placement, 11 diagnosis transitions, 1 outcome) | 14 |
| crashy | 24 (7 executions, 9 diagnosis transitions, 1 outcome) | 27 |

  - flappy flipped 1497 times. crashy's backoffs went `5000 10000 20000 40000 80000 160000 300000`.
  - The controllers met 0 Q0101 refusals and 0 unknown results. The longest any decision waited was 17 ms.
  - At scale 1 the fake's behaviours are not scaled. flappy flipped every 0.4 s, not the table's 4 s, and crashy crashed 0.4 s after each ready, so the load was ten times the table's.
  - The run covered the first ten minutes only. The "any later ten minutes" bound (6 and 10) was not measured.
- **`scripts/stage1.sh`: PASS.**

### Slice 7: what was built

**What changed.**
- **`internal/view/explain.go`.** Explain returns data, `Explanation{Subject, Changeset, Targets}`, with one `Story` per target.
  - A story holds: the object now (kind, name, identity, state), the identity its name resolves to now if another, the revision the changeset applied and its index, the outcome, the decisions about that revision, what each generation ran, the diagnoses of that revision, and what is missing.
  - A story covers the log from the changeset's revision up to the next changeset that wrote the target.
  - **Decisions** are those targeting the object in that range, each with its index, controller, reason and rows, as `decisions` prints them.
  - **Ran** lists, per generation placed in range: the counted end, the last counted report, and each late report with its code and why it counted for nothing.
  - **Missing** always says that reports from before this control plane started are not kept, with the start time. It adds any generation with no counted report.
  - `ByChangeset`, `ByRequest` (actor and request ID, the caller's actor by default) and `ByObject`.
- **`store.View.Changeset(id)`** reads one changeset's record by identity.
- **`GET /v1/explain?changeset= | request=&actor= | id= | tenant=&kind=&name=`.**
- **`nextgen explain --changeset C | --request R [--actor A] | --id ID | KIND NAME --tenant T [--json] [--field outcome|name_now|state]`.** It prints the changeset's line, then each story: `workload web W1: retired; the name is now W2`, `applied:`, `outcome:`, `decision`, `ran:`, `diagnosis:` and `missing:` lines.

**Departures.**
- **Evidence is in memory,** so `ran:` covers this control plane's run only. The `missing:` line says so every time.
- **`--field`** reads the first target only.

**What this means for the ADRs.** Nothing new.

**Dependencies.** None added.

**Evidence.** Step 7, at scale 10 in the pod: PASS on 5 runs of 5, with the final binary. Every run printed the same story: the first-placement decision at 1.9, the stop counted from report 5 or 6 of session 1.4.1, and two E0105 late reports. One run's explain:

```
changeset 01a25776-c953-... in root/s7 at index 1.7, 1 changes, by owner, request 01a25776-c945-..., approval 01a25776-c924-...
  workload web 01a25776-c953-7baa-...: retired; the name is now 01a25776-cec9-...
    applied: rev 1.1 at index 1.7
    outcome: superseded by 01a25776-ceb1-...
    decision 1.9 controller:instances: web/0: first placement on fake-e [insert instance web/0 placed generation 1 node fake-e, insert placement web/0.1 first node fake-e generation 1]
    ran: generation 1 on fake-e: ended, stopped (session 1.4.1, report 6)
    ran: generation 1 on fake-e: late report (session 1.4.1, report 0, running, at 21:02:13.736) counted for nothing (E0105: the workload was retiring; a report counts only toward stopping)
    missing: reports from before this control plane started (at 21:02:13.482) are not kept
```

The laptop run of `stage1.sh` stays owed.

### Slice 8: what was built

**What changed.**
- **Rule 3 of the long pause, for a pause as well as a start.** An outcome's progress deadline is the later of its creation plus `ProgressDeadline` and the control plane's last resume plus `Grace`. Slices 6 and 7 pushed it only past the start, so a SIGSTOP longer than the deadline failed `p9` on return (step 9's first run). The controllers now take the running clock (`controllers.Options.Clock`) and read `LastResume`, which folds in a pause that has just ended, before the ticker sees it.
- **R0105 names the ports the node reported as not accepting** (`evidence.NotAccepting`, read from `PortsAccepting`). It falls back to the declared port when the report names none. The diagnosis now depends on the protocol field step 8 renames, as the plan says, so overlays (a) and (b) fail in `internal/evidence/` as well as `internal/fakenode/`. Before this, only the fake node used the field, and step 8 failed.
- **`debug protocol` accepts `--dir` and ignores it,** as every client command does, because the script's `nx` adds it.
- **`scripts/stage2.sh`** gains three settings, none in the default run:
  - `STAGE2_LITERAL=1` gives the write-rate table's own workloads: `flappy=flap:4s/4s` and `crashy=crashready:4s`, not 0.4 s.
  - `STAGE2_WATCH_S` sets steps 2 and 3's watch. When it is longer than ten scaled minutes, the script marks the log at ten minutes and counts each workload's decisions in each window. At scale 1 with `STAGE2_LITERAL=1`, it checks them against the table: flappy 14 then 6, crashy 27 then 10.
  - **Step 9L**, at scale 1 only: the owner's incident unscaled. Five fake nodes start from `fake-e` down to `fake-a`, and each gets four `ok` workloads once its session opens, so each node holds four instances (placement takes the smallest name). Once all 20 have converged, the server gets SIGSTOP for `STAGE2_PAUSE_S` (default 2,400 s), then SIGCONT, then ten minutes are watched. It checks that `pauses` rose by 1, that every instance's node, identity, generation, state and outcome changeset are unchanged, that all 20 outcomes are still `converged`, that no diagnosis opened, and that there are at most 5 decisions (1 per node). It prints every decision written from the pause to the end of the watch.
- **The verifier's second pass on stage 1, the small items.**
  - **N5.** `entry.Encode` wraps a new `entry.ErrTooBig`, and admission turns it into `P0603` (HTTP 409), not a 500. The real limit is on the encoded entry, 8 MiB (`entry.MaxBytes`). That counts the JSON of every row, its references and the request. An update row carries each changed field's old value as well as its new one, so an object above about 4 MiB can be updated only by shrinking it a long way, or by deleting it. The refusal of an update says so.
  - **N8.** Admission refuses a tenant deeper than `store.MaxTenantDepth` (64) below the root, with the new code `P0208`: `tenant root/... would be 65 deep below the root; tenants nest at most 64 deep`. The view's two walks use the same constant, so every tenant that exists can be used.
  - **Text that is not UTF-8.** The API checks every request body before decoding it. It refuses invalid bytes, overlong encodings and `\u` escapes of a lone surrogate with HTTP 400 and the new code `P0107`, naming the byte offset (`kinds.CheckText`). Go's decoder would otherwise store U+FFFD in their place, silently. A valid surrogate pair and an escaped backslash before `u` pass.
  - **Request-ID scopes.** `Principal.Actor()` now returns `controller:` plus the controller's name, whatever name the principal was built with. Every controller in the release is already named with that prefix (`admission.Sessions` and the rest). Person, agent and node names match `^[a-z0-9][a-z0-9._-]{0,62}$`, with no colon or space, so a person's scope cannot begin `controller:` or `node:`, and `p via a` can only be an agent. The four forms cannot collide.

**Departures.**
- **R0105's `ports` fact** comes from the report, not the declaration, when the report names a port that does not accept. The first line is the same for one declared port.
- **Step 9L is not in the default run.** It takes about 55 minutes.
- **`P0107` and `P0208`** are codes the plan did not name.

**The other implementer's change** (commit 1145634 and the "rebuild" default after it) landed during this slice. Since then the member rebuilds its database from the log snapshot and the log after every unclean stop. Steps 5, 7 and 9(b) kill the server and restart it. All three passed with no change to the script, and no output line it checks moved.

**What this means for the ADRs.** Nothing beyond the list above. The long-pause rule is already there: ADR 0028's "No deadline passes until the nodes have had a grace period to report after the control plane starts or resumes" is what is now built.

**Dependencies.** None added.

**Evidence.** All runs were in the dev pod on the cluster node, with a prebuilt binary and the source tree, under `/work/stage2-s8`.
- **The whole script, before the stage 1 leftovers:** PASS 3 times in 3. The runs differed only in times, log indices, report numbers in step 7's explain (report 5 or 6 of session 1.5.1) and step 6's takeover wait (3.0 or 3.1 s).
- **The whole script, final code, with the other implementer's change in the tree:** PASS 3 times in 3. Steps 2 and 3 printed the same counts in every run: flappy 150 flips, 11 transitions (bound 12), 13 decisions; crashy 7 failures in a row, backoffs `500 … 30000`, 24 decisions for 7 executions and 9 transitions. D2 took over after 3.2, 3.1 and 3.0 s. Step 9(a) counted the 12 s stop as 11.9 s each time.
- **Step 9 at scale 10:** `p9` and `q9` converged after the 8 s deadline had passed during the stop, with 1 decision each since the noted index: their own outcome converging. `h1` to `h3` kept their generations and outcome changesets. F2 logged only `S0101`.
- **Step 8:** `ok` and the hash. Overlays (a) and (b) fail with errors in `internal/evidence/evidence.go` and `internal/fakenode/sim.go`. (c) builds, shows `open_ports`, keeps `the instance listens on 9090`, and converges `good`. The mixed pair is refused `S0105` with both hashes.
- **Steps 2 and 3, literal, unscaled, 20 minutes** (`STAGE2_SCALE=1 STAGE2_LITERAL=1 STAGE2_WATCH_S=1200`): PASS.

  | Workload | First 10 minutes | Table | Next 10 minutes | Table |
  |---|---|---|---|---|
  | flappy (ready 4 s, not ready 4 s) | 13 | 14 | 6 | 6 |
  | crashy (crash 4 s after each ready) | 24 | 27 | 8 | 10 |

  flappy flipped 150 times and made 17 diagnosis transitions in 20 minutes (bound `6 + 1200/100` = 18). crashy reached 9 failures in a row, with backoffs `5000 10000 20000 40000 80000 160000 300000`, and had 32 decisions for 9 executions and 13 transitions. The second window shows the steady state: flappy's bucket refills one transition per 100 s, and crashy runs two executions per 10 minutes at the 5-minute cap.
- **Step 9L, unscaled, a 40-minute SIGSTOP** (`STAGE2_SCALE=1 STEPS=9L`, Grace 65 s, Expiry 30 s): PASS, twice, run side by side.
  - **Five nodes with four instances each:** the server was stopped from 21:29:54 to 22:09:54 UTC and watched to 22:19:54. `last_pause_ms` was 2,399,903.
  - **The first version of the step,** before the nodes were started in reverse order: all 20 instances on `fake-a`, and four nodes holding sessions with nothing placed. Stopped from 21:27:21 to 22:07:21; `last_pause_ms` 2,399,905.
  - **Every decision written from the stop to ten minutes after the resume: none, in both runs.** Every session's expiry passed 80 times over during the stop. On the resume every session was still within Grace, the agents' next reports arrived, and nothing was due. No instance moved or restarted (node, identity, generation and state unchanged), all 20 outcomes stayed `converged`, and no diagnosis opened. The decider counted 0 refusals and 0 resends; the longest wait was 19 and 25 ms, from the setup.
  - The plan's bound on return is 1 decision per node, for a takeover after Grace. Here it is 0, because every agent was healthy and reported within Grace. In Kubernetes the same stop lapses every lease at once.
  - Both runs used a binary built before the last two changes in this slice (the wording of `P0603` for updates, and the other implementer's rebuild default). Neither touches a session, an outcome or the clock.
- **The verifier's `limits` attack,** rebuilt from `verify/attack` and run against the final binary: "the claim held".
  - An update of an 8,385,024-byte command to another of the same length: `P0603 the entry is 16771254 bytes, over the limit of 8388608; an update counts each changed field's old value as well as its new one`, HTTP 409. Half the length: 12,578,742 bytes, `P0603`. 1,000 workloads of 7,600 bytes: `P0603`.
  - The deepest tenant the attack can make is now usable: a workload and a kind in it commit, and its workload reads back. The next tenant down is refused `P0208`.
  - Invalid UTF-8, a lone surrogate escape and an overlong encoding: HTTP 400 `P0107`, and nothing is stored.
  - `failed_entries` stayed 0.

The laptop run of `stage1.sh` stays owed.

## Stage 2: state at the end

**What the script proves,** on Linux, in the dev pod, with a prebuilt binary and the source tree: three runs in three, twice (before and after the stage 1 leftovers and the other implementer's rebuild default).
- **Diagnoses** (step 1). Five failures each show their own code and first line from the node's evidence: a pull that fails (R0101), an exit on start (R0102), a port nobody listens on, naming the port the process does listen on (R0105), memory (R0106), and a caller whose callee is down (R0107, with the callee's cause as the deepest known). Each outcome fails at the progress deadline, copying the code. After a fix, the diagnosis ends `ready`, the fixed workload's new outcome converges, and the caller is not restarted for its callee. Backoff doubles.
- **The write rate is bounded** (steps 2 and 3). A flapping workload writes no instance row for readiness, and its diagnosis transitions stay within `6 + T/100 s`. A crash loop's failures in a row never fall, its backoff doubles to the cap, and every diagnosis is R0104, never R0102. Unscaled, with the table's own 4 s workloads over 20 minutes: flappy 13 then 6 decisions (table 14, 6), crashy 24 then 8 (table 27, 10).
- **Only counted evidence decides** (step 4). A report from the wrong node is refused `E0102` and changes nothing. An exit while the agent is away writes nothing until the agent returns. Then the end is recorded from the agent's report, the next generation starts after backoff, and the outcome converges in a newer session.
- **Session order survives a restart** (step 5). A replaced agent that reaches the restarted control plane first is refused `S0102`, stops its instances and exits. It never opens a session.
- **A second agent under one name waits** (step 6). It is refused `S0101` while the first lives, and takes over after expiry, 3.0 to 3.2 s at scale 10, with one `node_session` decision. The instance restarts as lost, with no backoff.
- **Explain tells what happened to a change** (step 7), across a lost reply, two control-plane restarts and a replaced workload: the decision, what ran, the late reports that counted for nothing and why, and what is missing.
- **The protocol schema is one set of types** (step 8). Renaming a field's Go name or type breaks the build in both the control plane's evidence and the fake node. Renaming its wire name changes nothing visible. Two builds with different schemas refuse each other with `S0105`, naming both hashes.
- **A long pause decides nothing** (step 9, and 9L unscaled). After a 12 s SIGSTOP at scale 10, or a kill and restart while the agent is stopped, no instance is replaced or restarted, no outcome fails, no diagnosis opens, and the only decision is the outcome still progressing converging. A second agent never takes the node over. Unscaled, a 40-minute SIGSTOP over 5 nodes and 20 healthy instances wrote no decision at all in the ten minutes after the resume.
- `failed_entries` is 0 after every step, every step retires its workloads, and every step therefore exercises retirement and the tombstone.

**What it does not prove.**
- **Anything with more than one member,** as for stage 1.
- **More than one instance per workload, moves, or a real scheduler.** Placement is the smallest placeable name. Step 9L places its 20 instances by starting nodes in reverse order.
- **A real node.** The fake node's behaviours come from a script, and its readiness is a schedule. Readiness probes, adopting real processes, and memory kills of a child are stage 4's.
- **Evidence across a control-plane restart.** It is in memory by design. Explain says so.
- **macOS.** `scripts/stage1.sh` and `scripts/stage2.sh` each passed once on an Apple laptop at `c4c0ea8`, from a clean export of the commit, at the script's default scale. The unscaled steps (2 and 3 for twenty minutes, and 9L) ran on Linux only.
- **Long runs and load.** The longest run is 9L's 55 minutes with 20 instances. Nothing measures many nodes, many workloads, or the fair queue under controllers' load beyond a handful of workloads.
- **Loss and reordering on the wire.** Connections are loopback. A half-open connection that is neither closed nor silent is not tested.
- **A false pause under load** (a tick over 1 s late) is not provoked. By design it only delays judgments.
- **Storage faults** beyond what stage 1 and the member's start check cover.

**Decided along the way, for the owner to confirm.** The plan's 24 decisions and its four assumed choices (8 to 11, above) stand. These are the departures and choices made while building, from every slice, merged:
1. **The running clock's pause** is the gap less one tick; `debug clock` prints both (slice 2). `runclock` also has `StartWith`, `Paused`, `Lag` and `Stop`.
2. **`Send` has a 10 s write timeout.** `Accept` answers 426 itself without the upgrade headers. `Dial`'s context bounds only the dial and upgrade. `Send` refuses a message that sets no field or two. Unknown fields are dropped (slice 1).
3. **The fake node:** built-in times from `timing.Settings`, kept per record; `fake sim --dir` and its own assignments; `fake exit` with a control log; `instances.json` written by rename without a sync; what counts as a change; `+die` armed at the first ready report; a stopped execution kept until a report has shown it stopped (slices 4 and 6).
4. **Decision rows hold identities, not references by name,** and a controller may give an insert's identity. Row names allow `/` and `.`. Updates carry only what changes. Copied facts are overwritten by admission. The rules for a live, retiring and retired target (D0102), D0105 on generations, D0106 on sessions. `entry.Decision.Notes` holds one line per row. `Decide` is in-process only. `decisions` takes `--controller` and `--target` (slice 3).
5. **A connection the agent closes counts as heard at its close** (slice 5). The cost is at most one keepalive more before expiry.
6. **"Missing from a full inventory"** counts only generations the agent acknowledged, except at a first join or takeover (slice 5).
7. **A Hello's inventory is a fresh report,** aged from its arrival (slice 5).
8. **A placement runs a revision when its copied facts equal the revision's** (slice 5).
9. **`decider.Do`** waits out `Q0101` and resends after an unknown result with the same request ID. A rejection goes back to the work queue, which reads again with a new request ID. A `node_session` write unanswered for 10 s refuses the agent `S0104` (slice 5).
10. **Controllers close their view before deciding,** because the store has four read connections (slice 6).
11. **Step 1 retires `web` before `api`,** and step 7 allows the three decisions the retirement order puts after the reconnect (slice 6).
12. **The view's outcome line** reads `outcome   changeset C <state> at <index> for rev R` (slice 6).
13. **Explain's `ran:` covers this control plane's run only,** and `--field` reads the first target (slice 7).
14. **Rule 3 is measured from the last resume as well as the start** (slice 8). The plan said so; slices 6 and 7 had built only the start.
15. **R0105 names the ports the node reported as not accepting,** and falls back to the declared port (slice 8).
16. **New codes:** `P0107` for text that is not UTF-8, refused before decoding; `P0208` for a tenant deeper than 64 (slice 8).
17. **An entry over the cap is `P0603`, HTTP 409,** and an update's refusal says that old values count (slice 8).
18. **A controller's request-ID scope always begins `controller:`** (slice 8).

**What this means for the ADRs.** The list under "What this means for the ADRs" above stands, with the items that rest on assumed choices 8 to 11 waiting for the owner. Slice 8 adds nothing to it.

**What stage 3 can rely on.**
- **The protocol:** `nextgen-node/1` over an HTTP/1.1 upgrade, Go types in `internal/nodeproto` checked by four rules, and a schema hash both ends compare. Hello, Welcome, Assign, Report, Ack and Ping, with sessions numbered (generation, term, counter).
- **Session order in the log:** a `node_session` decision at first join and at takeover only. A replaced agent is told to stop. A second agent waits for expiry.
- **The long-pause rule,** built in all five parts: a running clock, session deadlines at least last resume plus Grace, freshness on the control plane's clock, wall-time deadlines pushed past the last resume or start, nothing written at expiry, and decisions only on reports received after the resume.
- **Decisions admitted like changesets:** `admission.Decide` in the fair queue, one writer per kind, stored replies by request ID, and `decider.Do` for retries.
- **The write-rate bound,** measured unscaled: at most 14 and 27 decisions in a workload's first ten minutes, and 6 and 10 in a later ten, for a flap and a crash loop.
- **Diagnoses declared on the kind revision,** damped by a bucket of 6 refilled every 100 s, with messages rendered on read.
- **Outcomes** that converge on one counted fresh report ready for the settle time, fail at the progress deadline, and are superseded by admission.
- **Retirement and the tombstone,** and name reuse at once (assumed choice 10).
- **The view and explain,** as data, with what is missing stated.
- **The fake node,** which survives its own restart on the same directory, and the script, with `STEPS`, the scale, and the long forms (`STAGE2_LITERAL`, `STAGE2_WATCH_S`, step 9L).
- **What stage 3 must not assume:** evidence surviving a restart; more than one instance or node per workload; any node but the fake one.

## Fixes after verification

An independent verifier attacked stage 2 at `e2db63d` (`verify/REPORT-stage2.md`). This section takes findings 1, 3 and 5. Finding 2 (the log's torn tail) is the other implementer's. Findings 4, 6, 7 and 8 stay open. Each fix was checked with the verifier's own reproducing case, built from this tree and run in the dev pod under `/work/stage2-s8/v`. The verifier's `run.sh` archives a commit, so a scratch copy of its steps was used.

### Finding 1 (high): the damping bound was false when the code alternates

**What was wrong.** A caller of a flapping callee swings between R0105 and R0107. Only an end checked the bucket. A replacement spent two and was never refused, so the caller wrote 106 decisions in ten scaled minutes against the table's 14.

**What changed.** Every diagnosis decision for a workload draws on its one bucket (`internal/diag/bucket.go`, `internal/controllers/diagnoses.go`). A replacement needs two in the bucket, as an end does. When the bucket is short, nothing is written: the stored diagnosis goes stale, and the controller looks again when the bucket refills. The view shows the live code under the stored one, as `damped: now <line>; it replaces <code> when the bucket refills, in N s` (`internal/view/workload.go`). An opening where none is open still never waits. "Decided: the damping bound" and "Opening and ending" now say this. The bound's formula and the write-rate table are unchanged: they now hold whatever the codes do.

**Cost.** While a code alternates faster than the bucket refills, the stored diagnosis can name the code before last for up to 200 s. The view shows the current one.

**Evidence.** `rate`, case `alt`: three callers of callees flapping at 0.4/0.4 s, 1.3/0.7 s and 4/4 s. Each caller now wrote 8 decisions in the first ten scaled minutes and 3 in the next (table: 14 and 6), with 9 diagnosis decisions in twenty scaled minutes (bound 18). Before: 106 and 90.

### Finding 3 (medium): a lost execution restarted at once, with no backoff

**What was wrong.** An agent that acknowledged its set but left an execution out of its reports caused a restart at once, every time: 60 to 80 decisions for one workload in a scaled minute.

**What changed.** `evidence.End` gains `Dropped`: lost from an agent that had acknowledged a set carrying the generation, not at a first join or takeover. The instances controller treats a dropped execution as a failed end: failures in a row rise by one, with the usual backoff. A loss at a first join or a takeover is unchanged: the node really restarted, so it restarts at once and is not a failure. The end's description names the node and session.

**Evidence.** `proto`, case T11: 4 decisions for the workload in one scaled minute, generation 3 to 5. Before: generation 6 to 86. Every other `proto` case held, except T8, which is finding 4 and still open.

### Finding 5 (medium): a writer to a missing tenant took half the turns

**What was wrong.** A request whose tenant did not resolve was keyed to the zero tenant, which ranks beside every real tenant at the top of the queue's tree. Every such request was refused with P0204 inside its turn, but the writer still took half of all turns. A failed ancestry read flattened the tree the same way.

**What changed** (`internal/admission/admit.go`).
- **The key.** `key` refuses a tenant that does not resolve with `P0204`, before any turn.
- **A failed read.** A failed read in `key` or `ancestors` is returned as an error, not a zero or empty key.
- **Ancestry.** `ancestors` refuses a tenant whose ancestry does not resolve with `P0204`.

The fair queue is unchanged.

**Cost.**
- **A write that races its tenant's creation is refused `P0204`,** and the client retries. The verifier's R3b (create `root/a/n<i>`, then write into it 200 µs later in parallel) now refuses all 50 writes. Before, 38 committed, because they queued under the zero tenant.
- **A retry with a request ID** whose tenant has since been deleted gets `P0204`, not its stored reply.

**Evidence.** `fairtree`, case R3: with the missing-tenant writer running, the 8 honest tenants took 100 % of turns (1,441 in 6 s), against 50 % before. All 70,210 of the writer's requests were refused, and none took a turn. R1 and R2 held as before.

**The whole script after the three fixes:** `scripts/stage2.sh` PASS once, with the same counts as before.

## After the review

An independent review of the first build (`docs/first-build-review.md`, finding 2) and the stage 2 verifier (`verify/REPORT-stage2.md`, "Weak checks" and finding 8) found three faults this section fixes.

### The release's reads list was wrong, and could drift

**What was wrong.** `kinds.ReleaseReads` listed workload fields 1 to 7 and 9. The server also read `ready_within` (field 8) and `stop_grace` (field 10) by name, in `internal/view/read.go` and `internal/controllers/diagnoses.go`. Only the temporary refusal, "kind changes come in stage 3", stopped a tenant renaming them.

**What changed.**
- **One declaration.** `internal/kinds/reads.go` declares each declared-kind field the release reads as a `kinds.ReadField` (`kinds.WorkloadReadyWithin` and so on). Each declaration adds itself to the list, and `init` takes its field identity from the seed. All ten workload fields are now declared, each with its reader.
- **The only way to read one.** The view's by-name helpers (`Str`, `Int`, `Has`, `JSON`) panic on a declared kind. A workload field is read with `view.FInt`, `FHas` or `FJSON`, which take a `ReadField`. So a read the list lacks cannot be written. `derive.Copies` and admission's `lifecycle` read use the same declarations.
- **Copies.** `init` panics if a decision kind copies a field that is not declared.

**Evidence.** In a scratch copy with the stage 3 refusal lifted, renaming `ready_within` was refused `P0501 workload.ready_within (field 8): read by this release (R0105 and R0107; the node's assignment)`, and renaming `stop_grace` was refused `P0501 workload.stop_grace (field 10)`. The same scratch build of the previous commit accepted both.

**Limit.** The guard is at run time: a by-name read of a declared kind panics on first use, not at build. Code that calls `KindRev.FieldByName` directly bypasses it; admission does so only for decision kinds and the declared `lifecycle`.

### Two checks in `scripts/stage2.sh` passed on a wrong result

- **Step 7's `missing:` check** matched any `missing:` line, and explain printed one in every story. It now requires the line the scenario produces, `reports from before this control plane started at T (index I) are not kept: generation 1 on fake-e`, and that explain says it once.
- **Step 2 had no caller.** `flapcall` now calls `flappy` and listens on the wrong port, so its diagnosis swings between R0107 and R0105, the case behind the verifier's finding 1. The step checks it had R0107, its transitions against the bound, its decisions as transitions plus placement plus outcome, and at most the table's 14 in the watch. It adds no time: both run in the same watch.

### Explain contradicted itself after a restart (finding 8)

**What was wrong.** After a restart, explain printed `converged ... session S, report N` from the outcome's decision and also `missing: no counted report about generation 1`, because counted reports live in memory.

**What changed** (`internal/view/explain.go`).
- **A recorded report stands in.** When no report about a generation has been counted this run and the outcome's decision names the report that converged it, `ran:` says so, `ready for N ms (session S, report N), as the outcome's decision records it`. That generation is not called missing.
- **Once, and precisely.** The server records the log index when it started (`internal/api/server.go`, `cmd/nextgen/server.go`). Explain says once which generations were placed before then: `reports from before this control plane started at T (index I) are not kept: generation 1 on fake-e`, adding `(none counted since)` where that is so. The line is gone from stories with nothing placed before the start. `no counted report about generation G` now appears only for a generation placed since the start.
- **Step 7 checks it.** After W2 converges, fake-e is stopped and the control plane restarted, and explain for W2's changeset must show the converged outcome, the recorded `ran:` line and the one `missing:` line, and no `no counted report`.

**Departure.** The start index needed a field in `internal/api/server.go` and one read in `cmd/nextgen/server.go`, outside the files named for this fix.

**Evidence.**
`scripts/stage1.sh` PASS once and `scripts/stage2.sh` PASS once, at scale 10 in the dev pod under `/work/found-a`. In step 2, `flapcall` wrote 6 diagnosis transitions and 8 decisions in the 60 s watch (table: 14); `flappy` wrote 11 and 13.

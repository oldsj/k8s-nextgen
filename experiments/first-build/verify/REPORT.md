# Stage 1: independent verification

- **Code verified:** commit `a93f0b6`, exported with `git archive` outside the repository. The working tree was not used.
- **Where it ran:** the dev pod on the cluster node (a 24-vCPU amd64 VM with NVMe, Linux). Binaries were cross-compiled on the laptop.
- **Who:** an agent that did not build stage 1. Nothing was fixed during verification. The fixes that followed are listed at the end.

## Part A: the demonstration, rerun

`scripts/stage1.sh` ran whole 3 times with a build of the exported commit. All ten steps passed in all three runs, and each run ended with `PASS`.

Seen in every run:

- Step 1 printed `rebuilt from snapshot 4, and entries 5..26` and 52 schema objects.
- Step 3: each of the 4 crash points gave "first retry committed" (`admit-propose`) or "replayed" (the other three), then "replayed".
- Step 4: 12 of 12 applied while their client was gone.
- Step 9: refused at 67 of 69.

Step 10 in each run: the newcomer's apply time, the bound (2 × `admit_recent_max_ms` + 50 ms), the first-in, first-out estimate, and the runaway's `load` counts.

| Run | (a) load in `loop` | (b) load in `demo` |
|---|---|---|
| 1 | 9.9 ms; bound 70 ms; FIFO 32 × 3.93 ms; committed 1,415, refused 9,017, other errors 0 | 8.1 ms; bound 86 ms; FIFO 32 × 3.94 ms; committed 1,468, refused 9,480, other errors 0 |
| 2 | 7.4 ms; bound 70 ms; FIFO 32 × 3.88 ms; committed 1,453, refused 9,479, other errors 0 | 8.7 ms; bound 72 ms; FIFO 32 × 3.90 ms; committed 1,409, refused 9,221, other errors 0 |
| 3 | 20.5 ms; bound 76 ms; FIFO 32 × 3.80 ms; committed 1,446, refused 9,435, other errors 0 | 7.2 ms; bound 74 ms; FIFO 32 × 3.97 ms; committed 1,441, refused 9,493, other errors 0 |

The macOS run was not part of this verification. The builders ran both stage 1 scripts on macOS afterwards and both passed.

Rerun: `STAGE1=3 experiments/first-build/verify/run.sh`

## Part B: the attacks

`run.sh` exports a commit (`COMMIT`, default `a93f0b6`), builds the server and the attack driver for linux/amd64, copies them into the pod and runs them there. Rerun each attack with `experiments/first-build/verify/run.sh <name>`, or `all`. Each prints `RESULT: the claim held` or `RESULT: the claim broke` with `BROKE:` lines.

### 1. A committed entry always applies: broke (`fail`)

**Tried:**

- Kinds of 1,990, 1,991, 1,992 and 2,100 fields.
- A field with identity 4294967295.
- 40 s of random concurrent changesets from 12 goroutines in 3 actors (two writers). They mixed puts with references, deletes racing puts, new kinds racing objects of those kinds, approvals applied after related changes, and same-ID retries. In all, 3,946 applies and 340 approval applies committed; every other request was refused with a code.

**Result:**

- A kind of 1,992 or more fields commits and then fails in the applier: HTTP 500 `too many columns on k_…`, and `failed_entries` goes 0 → 1, then → 2 at 2,100 fields. 1,990 and 1,991 fields commit fine.
- The random run added no failed entry.

### 2. Exactly once: held (`kills`)

**Tried:** 30 SIGKILLs at random uptimes of 150 to 1,050 ms, each followed by a restart. Meanwhile 8 writers in 3 actors applied two-object changesets, each with a request ID, and retried every lost or refused request with the same ID.

**Result:**

- 2,931 requests made 5,862 objects and 2,931 changesets. Each request has one changeset with 2 outcomes, and every reply matches the stored changeset and identities.
- 116 requests lost a reply at least once. On retry, 25 replayed and 91 committed for the first time.
- `failed_entries` 0; `check outcomes` clean.

### 3. A client that leaves while waiting is never proposed: held (`abandon`)

**Tried:**

- (a) Two writers in the same actor and tenant kept 1,000-object changesets going; each such turn takes about 0.65 s. Behind them, 40 clients sent a small apply and closed the connection after 15 ms.
- (b) With the queue idle, 10 clients sent a 1,000-object changeset and left 40 ms into their own turn.

**Result:**

- (a) None of the 40 was proposed, and all 40 retries committed for the first time.
- (b) All 10 committed with 1,000 outcomes each, and their retries replayed.

### 4. One writer per object, and request IDs: broke (`writers`)

Held:

- Put, delete, a mixed changeset, and an approval of a change to the owner's object applied by another actor: all P0401.
- Another writer approving a change to the owner's object: P0401.
- Another writer putting the owner's tenant: P0401.
- Another writer putting the owner's kind: `unchanged` if identical, P0504 if changed (no write either way).
- A request ID reused across actors: allowed, as designed.
- The same ID and content in another tenant: P0701.
- A retry after a restart: replayed.

Broke, or showed a gap:

- An apply that reuses an approve's request ID gets back the approve's reply, and nothing applies.
- An approval made by `owner` and applied by `second` commits, and the new object's writer becomes `second`.
- Another writer's reference blocks the owner from deleting their own object (P0301).
- Another writer creating a name that the owner's unresolved reference waits on resolves that reference to their object.
- A person literally named `owner via agent-a` shares the agent's request-ID scope.

### 5. The fair queue's bound: broke (`fairsim` drives the real `fairq.Queue` turn by turn; `fair` runs on a real server)

| Case | Exact turns (`fairsim`) | Real server (`fair`) |
|---|---|---|
| 64 runaway writers in 8 actors of tenant L; newcomer in A | 2 | p50 8.9 ms, max 14.4 ms |
| The same; newcomers in A and B together | B at 2, A at 3 | B: max 10.8 ms |
| The same; a newcomer actor in L | — | max 18.1 ms (L alone active) |
| A newcomer actor in L while A and B also write | **up to 4** | not measured |
| A runaway of only **2 closed-loop writers**; newcomer in another tenant | **never served in 10,000 turns** | **2 of 10 timed out at 5 s** |
| The same, runaway in the newcomer's own tenant | **never served in 10,000 turns** | 10 of 10 served |

What more tenants buy a writer: spread over n tenants, it gets n shares, and the honest tenant gets 50%, 33%, 20% and 11% for n = 1, 2, 4, 8. Each new tenant costs it one write. Actors need a token from the token file, so a client cannot mint them.

### 6. Refusals of kind changes and the schema budget: held, with one gap (`kinds`)

Held:

- Creating a kind and an object of it in one changeset: P0202.
- The same kind twice in one changeset: P0201.
- Removing fields from, or renaming a field of, a kind the release reads: P0501.
- A tenant shadowing a release kind: P0207.
- Deleting a kind: P0504.
- Putting an outcome object: P0206.
- Every tenant kind adds exactly 5 schema objects, including one with 200 reference fields. Budget refusals are exact, and the budget was never exceeded.

The gap: P0207 is checked in one direction only. A kind in `k/sub` followed by the same name in `k` both commit.

### 7. The test hook: held (`hooks`)

- The crash route is 404 unless `NEXTGEN_TEST_HOOKS` is exactly `1`; `0`, `true`, `yes` and ` 1` all give 404.
- No pprof or debug route exists.
- No token gives 401. A `reader`-role token gets 403 on every route, reads included.
- A 9 MiB body (400), 1,001 changes (P0602) and malformed IDs, paths and names were all refused cleanly.
- 200 stalled subscribers did not slow writes.

Two routes can stop or load the server: the crash hook when enabled, and `POST /v1/snapshot`, which any admin can call repeatedly. Every principal in stage 1 is an admin.

### 8. Chosen by the verifier: admission's read budget (`budget`)

Chosen because lists of references are unbounded while admission reads through a 10,000-row, 2 s view.

- A changeset with roughly 2,000 or more references is refused with HTTP 429 and a store message, after holding the turn about 410 ms. The cause is one kind lookup per reference (`evaluate.go:223`).
- Because such objects cannot be admitted, they cannot be used to stop another writer creating or deleting a name.
- `GET /v1/changesets` returns 429 permanently once a tenant has more than 10,000 outcome rows. It did so for a tenant of about 25 changesets.

## Findings, by severity

File and line numbers are in commit `a93f0b6`.

### 1. High: two closed-loop writers starve every newcomer (code defect; the plan's bound)

- **Reproduce:** `run.sh fairsim` (case S3) or `run.sh fair`.
- **Cause:** `internal/fairq/fairq.go:129` and `:134` insert a tenant or actor that has nothing waiting at `cur+1`, ahead of newcomers already waiting. When the runaway's only waiting turn is dispatched, `removeLocked` (`:180`) takes the runaway out of the ring and moves `cur` back. Its next write, sent during its own turn, rejoins ahead of the newcomer.
- **Design reference:** ADR 0022, "a simple fair write queue", "orders writes by rate". The plan's bound, "waits for at most the turn in service", is false as written.
- **Why step 10 passes:** its runaway uses 32 connections and always has turns waiting.

### 2. Medium: an apply with an approve's request ID returns the approve's reply, and nothing applies (code defect)

- **Reproduce:** `approve -f X --request-id R`, then `apply -f X --request-id R`. The apply answers HTTP 200 "replayed" with the approval's identity, and no objects exist.
- **Cause:** `contentHash` (`internal/admission/admit.go:223`) leaves out the operation, and Approve and Apply share one ID scope (`:49`, `:105`).
- **Design reference:** ADR 0027, "rejects the same ID with different content".

### 3. Medium: a kind wider than SQLite's column limit commits and fails to apply (code defect)

- **Reproduce:** put a tenant kind with 1,992 `int` fields. The reply is HTTP 500 and `failed_entries` rises by 1.
- **Cause:** `kinds.compile` (`internal/kinds/kindkind.go:215`) sets no limit on fields. `CREATE TABLE` in `internal/store/apply.go:51` then fails, because the table has 9 system columns plus the fields, over 2,000.
- **Design reference:** ADR 0009 and ADR 0027, "A committed entry always applies… The leader checks every constraint the apply loop enforces".

### 4. Medium (design gap): turns are counted, not timed

- A 1,000-object changeset is one turn of about 0.65 s; a normal turn is about 4 ms. So the bound in time grows with whoever sends the largest changesets.
- **Design reference:** ADR 0022, "orders writes by rate", does not say what the unit of rate is.

### 5. Medium (design gap): an approval does not bind who applies it

- **Reproduce:** `owner` approves a new object; `second` applies the approval. It commits with `second` as the writer.
- **Cause:** `admit.go:72` re-evaluates the approved input as the applier.
- **Design reference:** ADR 0027 says an approval "records the actor" but not who may apply it.

### 6. Low: budget refusals look like "over its share", and `changesets` stops working in a busy tenant (code defects)

- **Budget refusals:** `internal/api/server.go:93` maps `store.ErrBudget` to 429, so the command-line tool exits 3 ("over its share"), and there is no rejection code.
- **`changesets`:** the handler reads every changeset's outcomes in one budgeted view (`server.go:277` and `:293`), so it fails once a tenant has more than 10,000 outcome rows.

### 7. Low (design gap): another writer's references can pin your object or resolve your reference

- **Design reference:** ADR 0004's writer rule covers puts and deletes, not references. ADR 0008's deletion rule does not say whose reference.

### 8. Low: the "two turns" bound is per tenant, not per actor

- A newcomer actor in a tenant that is already active waits up to 4 turns when other tenants are active (`fairq.go:171`).
- The end-state claim "in another tenant or its own" holds only when that tenant is the only one active.

### 9. Low: request-ID scopes are formatted strings

- `Principal.Actor()` (`internal/authz/authz.go:45`) formats `person via agent`, and `AddToken` does not validate names, so a person named `owner via agent-a` shares the agent's scope.
- **Impact:** needs access to the token file.

### 10. Low: P0207 holds in one direction only

- `kindChange` (`evaluate.go:402`) looks only upward, so a parent can take a name a child tenant's kind already uses.
- A code defect, or a gap in ADR 0001.

### 11. Low: field identities wrap (code defect)

- `"id": 4294967295` is accepted, and `next = *fi.ID + 1` (`kindkind.go:210`) wraps to 0. The next field without an identity therefore gets identity 0 (`:229`), which is refused when given explicitly.
- The kind and its object applied. That identity 0 was assigned is inferred from the code, not observed.

## What could not be tested

- **Anything with more than one member:** followers, leader changes, the in-flight request check, pipelining.
- **A client leaving at the exact instant its turn is granted:** the code path that passes the turn on unused was read, not provoked.
- **The 30 s commit-deadline exit:** no client request was found that triggers it, and no slow disk was emulated.
- **Kills at known code points under load:** the 30 kills were at random times. The four named crash points were covered only by the script's step 3.
- **Same-tenant starvation (finding 1):** it appeared in the exact model but not in 10 samples on the real server.

## What this means for the ADRs

- **ADR 0022:** require the fair queue's bound to hold against a writer that keeps nothing waiting (finding 1), and say whether a turn is counted or timed (finding 4).
- **ADR 0027:**
  - Make the operation (apply, approve, decide) part of the request content, or give each its own ID scope (finding 2).
  - Say who may apply an approval (finding 5).
- **ADR 0009 and ADR 0027:** "checks every constraint the apply loop enforces" must include the store engine's own limits, such as SQLite's column limit (finding 3).
- **ADR 0004:** say whether another writer's references may pin an object or resolve an object's reference (finding 7).
- **`plans/stage1b.md`:** the bound sentence and the "Stage 1: state at the end" runaway claim need correcting (findings 1 and 8).

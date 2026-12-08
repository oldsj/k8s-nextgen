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

## Second pass, at bf71134

- **Code verified:** commit `bf71134`, exported with `git archive` outside the repository, with this folder (`verify/`) from the working tree added. The working tree's product code was not used.
- **Where it ran:** the same dev pod. Nothing was fixed in the product code.
- **What it checks:** the fixes in `plans/stage1b.md`, "Fixes after verification": findings 1, 2, 3, 6, 9, 10 and 11, and the builder's finding 12, the database check at start. Findings 4, 5 and 7 were left open on purpose and were only rerun.
- **Rerun:** `COMMIT=bf71134 STAGE1=3 experiments/first-build/verify/run.sh all`. The new attacks are `fairsim2`, `fair2`, `limits`, `dbdamage` and `reqid`.

### The demonstration, rerun

`scripts/stage1.sh` ran whole 3 times. All ten steps passed in all three runs, and each run ended with `PASS`.

Seen in every run:

- Step 1 printed `rebuilt from snapshot 4, and entries 5..26`. Its new damaged-page case printed `database check (full) found damage, so the database was rebuilt: integrity_check: database disk image is malformed (11)` and `page 31 of 62 zeroed while down: found at start, rebuilt from snapshot 4, and the seed and demo are there`.
- Step 4: 12 of 12 applied while their client was gone.
- Step 9: refused at 67 of 69.

Step 10, the newcomer's apply time against its bound (2 × `admit_recent_max_ms` + 50 ms). Cases (c) and (d) give the worst of 5 applies.

| Run | (a) 32 writers in `loop` | (b) 32 writers in `demo` | (c) 2 closed-loop writers in `loop` | (d) 2 closed-loop writers in `demo` |
|---|---|---|---|---|
| 1 | 8.1 ms; bound 70 ms | 9.3 ms; bound 76 ms | 12.6 ms; bound 72 ms | 11.6 ms; bound 78 ms |
| 2 | 7.8 ms; bound 78 ms | 7.4 ms; bound 70 ms | 8.6 ms; bound 80 ms | 7.3 ms; bound 78 ms |
| 3 | 7.5 ms; bound 72 ms | 5.6 ms; bound 82 ms | 9.7 ms; bound 70 ms | 9.1 ms; bound 82 ms |

The macOS run is still owed: the laptop's store-sizing benchmark was still running when this pass ended.

### The attacks, rerun

| Attack | Result | Notes |
|---|---|---|
| `fairsim` | broke, S2 only | S1 2 turns, and 3 and 2. S2b 4. S3 2 and 2. S4 50, 33, 20 and 11 %. S2's 27 turns is within the per-actor bound of 28; see finding 8. |
| `fairsim2` (new) | broke | F2, F2c and F5 exceed the stated bound; see new finding N2. |
| `fair` | held | |
| `fair2` (new) | held | Its checks are time bounds against 2 closed-loop writers. G2's fresh tenants are reported, not judged; see new finding N3. |
| `fixes` (the builder's) | held | |
| `reqid` (new) | held | |
| `writers` | held | Updated: the refused name is now a check of its own. |
| `kinds` | held | Updated: the refused order is now a check of its own. |
| `limits` (new) | held | No accepted input failed to apply. Two smaller defects: N5 and N8. |
| `hooks` | held | |
| `budget` | held | Refusals are 422 `R0101`. |
| `dbdamage` (new) | broke | Two stale pages served wrong state; see new finding N1. |
| `abandon` | held | Case (b): `GET /v1/changesets` now answers HTTP 200 in the busy tenant. |
| `fail` | held | 40 s of random faults; `failed_entries` 0. |
| `kills` | held | 30 kills, 3,062 requests; 111 replies lost, and their retries replayed 26 and committed 85. |

### The two attacks the fixes stopped

- **`writers`** no longer makes a token for the person `owner via agent-a`. Instead it checks that the name stays refused:
  - `token add` refuses `owner via agent-a`, an agent `agent-a via x`, `Owner`, a name with a tab, and a 64-character name, each with exit status 1.
  - A token file with a hand-written line for `owner via agent-a` stops the server at start: `line 4: person "owner via agent-a" is not a name`.
  - Its other checks ran and held. The person `owner` and the agent `owner via agent-a` using one request ID get separate scopes: the second apply is `unchanged`, not `replayed`.
- **`kinds`** now makes the child's kind first, in `k/sub/deep`, and requires the refusal above it.
  - `k/sub`, `k` and `root` each get `P0207` "tenant root/k/sub/deep below uses the kind name shadow".
  - A sibling, `k/sib`, may still use the name.
  - A tenant and a kind made in one changeset in `k`, then the same kind name in the new child, gets `P0207` from above.
  - The schema budget checks after it ran and held: 2 kinds committed at 10 of 12 left; 200 reference fields and a kind in `k/sub` were each refused `P0601` with 2 left.

### Each earlier finding

| # | Finding | Now | Evidence |
|---|---|---|---|
| 1 | Two closed-loop writers starve every newcomer | **fixed** | `fairsim` S3: turn 2 in both cases. `fairsim2` F1: closed-loop runaways of 1 to 8 writers, as one actor and as one actor each, with the victim in another tenant or the same: every worst wait equals its bound (3, or 1 + k + 1 with k runaway actors). `fair2` G1: worst 27.7 ms of 5 applies at every count from 1 to 8. `stage1.sh` (c) and (d): at most 12.6 ms. The bound as now stated is not right; see N2. |
| 2 | An apply with an approve's request ID got the approve's reply | **fixed** | `reqid`: every reuse across apply, approve, apply of an approval and delete gets 409 `P0701` and changes nothing, before and after a restart. The same request again replays. `writers` gets `P0701` for the old case. |
| 3 | A kind wider than SQLite's column limit committed, then failed to apply | **fixed** | `fixes`: 1,000 fields commit; 1,001, 1,992 and 2,100 get `P0104`. `limits` found no other accepted input that fails in the applier; see below. |
| 4 | Turns are counted, not timed | open, as intended | `fair2` G3: beside 2 writers of 1,000-object changesets, a small apply took p50 597 ms and at most 666 ms, against 5.0 ms alone. |
| 5 | An approval does not bind who applies it | open, as intended | `writers`: owner approves `fresh`, second applies it, and `fresh`'s writer is `second`. |
| 6 | Budget refusals looked like "over its share"; `changesets` failed in a busy tenant | **fixed** | `budget` and `fixes`: 422 `R0101`. `fixes`: 11 changesets with 11,000 outcomes listed. `abandon` (b): HTTP 200. |
| 7 | Another writer's references can pin or resolve your object | open, as intended | `writers`: `P0301` on owner's delete because of second's `pin`; owner's `worker` resolved to second's `q2`. |
| 8 | The 2-turn bound is per tenant, not per actor | **restated** | S2 waits 27 turns. With 3 tenants and 9 actors in L, the stated per-actor bound is 1 + 2 + 8 × 3 + 1 = 28. So S2's "broke" is against the old 2-turn figure only, not a break of the new bound. S2b, a never-served actor, gets 4. The restated bound has its own problem; see N2. |
| 9 | Request-ID scopes were formatted strings | **fixed** | `writers` and `fixes`: the names are refused by `token add` and in a hand-written token file. Still open by reading the code: `Actor()` returns a controller's bare name, so a controller with a person's name would share that person's scope. Controllers are stage 2, so this was not tested. |
| 10 | `P0207` held in one direction only | **fixed** | `kinds` and `fixes`: refused from the parent, the grandparent and the root; allowed in a sibling. |
| 11 | Field identities wrapped | **fixed** | `fixes`: 4294967295 is refused, and so is 1,000,000 followed by a field without an identity. |
| 12 | The member trusted a damaged database (the builder's) | **partly fixed** | `dbdamage`: zeroed index pages, truncation and a stale `-wal` are all caught and rebuilt. A stale table page is not; see N1. |

### The fixes, attacked

**The fair queue** (`fairsim2`, driving the real `fairq.Queue` turn by turn, and `fair2` on a real server):

- **Closed-loop writers, 1 to 8:** no starvation in any arrangement. The model sends each next write just before the last turn ends, the most eager timing. See finding 1.
- **A writer rotating over actors:** a writer keeps 2 requests out, each from the next of N actors in the victim's tenant, so at most 3 actors are ever waiting. The victim actor waits N + 2 turns: 18, 66 and 258 for N = 16, 64 and 256. That is round-robin over every actor the tenant has used, not the stated bound of 4 for 3 actors waiting. F2b: 64 never-served actors arriving just after the victim give 66, which matches the bound with m = 65.
- **The same over tenants (F2c):** the writer rotates over N tenants it has used before, with at most 3 tenants waiting. The victim tenant waits 6, 18 and 66 turns for N = 4, 16 and 64, against a stated n + 1 = 4.
- **Fresh tenants (F3, G2):** a writer makes B tenants in one changeset and writes once into each. In the sim, the victim gets 50 %, 8.3 %, 1.0 % and 0.1 % of turns for B = 0, 10, 100 and 1,000. On the real server, after 1,000 fresh tenants each sent one write, the victim's one apply took 5,018 ms, with 997 entries committed ahead of it. Alone it takes 5.4 ms.
- **Waiting out the record (F4):** a tenant served once is still remembered after 34,000 turns of other traffic, and forgotten by 40,000. The record is kept on a sequence that counts both arrivals and grants (`fairq.go:154` and `:214`), so under load it lasts about 32,768 turns, plus up to 4,096 until the next sweep. That is not the 65,536 turns stated. Once forgotten, a tenant only ties with never-served tenants, which it would already be ahead of or level with. So waiting it out gains nearly nothing.
- **Large and small (G3):** a small write beside 1,000-object changesets waits at most 2 entries, but 597 ms at p50. See finding 4.
- **The stated bounds under random load (F5):** 20,000 turns, with 626 tenants seen and fresh tenants and actors appearing. The tenant bound n + 1 was exceeded 116 times in 2,459 checks, worst by 25 turns. The actor bound was exceeded 279 times in 7,984, worst by 795. Here n and m were the most tenants and actors waiting during each request's wait.
- **The bounds `fairsim` reports:** S1, S2b and S3 hold. S2 holds against the per-actor bound.
- **What spreading over tenants gains now:** the same as before. A writer in n tenants that keep turns waiting gets n of every n + 1 turns (S4: the honest tenant gets 50, 33, 20 and 11 % for n = 1, 2, 4 and 8). What is new is that a tenant need not keep turns waiting to count (F2c), and a never-served tenant goes first (F3, G2).
- **Cost (F6):** dispatch scans every remembered tenant under the queue's lock (`fairq.go:229`). The sim measured 18.9 µs a turn with 1,000 tenants waiting and 374 µs with 20,000. These figures include the sim's own channel overhead. A normal turn is about 4 ms.

**Engine limits at admission** (`limits`). Every case below either committed and read back, or was refused, and `failed_entries` stayed 0.

- **Names:**
  - Object, tenant, kind and field names of 63 characters commit; 64 get `P0106`.
  - An env key of 253 characters commits; 254 gets `P0106`.
- **Big and deep JSON:**
  - A command string of 2 MiB, a list of 100,000 strings and an env map of 50,000 keys all commit.
  - A body nested 20,000 deep gets 400.
  - An unknown field nested 9,000 deep gets `P0103`.
- **References:**
  - A kind of 1,000 reference fields commits, and so does an object setting all 1,000 to one name.
  - 9,900 references from one object get 422 `R0101`.
  - `indexed` fields are refused outside decision kinds (`P0102`).
- **Integers:**
  - 2^63 − 1 and −2^63 commit and read back.
  - 2^63 and `1e3` get `P0102`; `-0` is stored as 0.
  - Byte quantities: `8388607Ti` commits; `8388608Ti` (2^63) is refused.
  - Durations: `2562047h` commits; `2562048h`, `-1s` and `1ns` are refused.
  - A kind with min −2^63 and max 2^63 − 1 commits; a max of 2^63 is refused.
- **Text:**
  - NULs commit and read back exactly.
  - Invalid UTF-8, a lone surrogate escape and an overlong encoding commit with each bad sequence replaced by U+FFFD. The same request again replays. So the value stored is not the value sent, silently.
- **The 8 MiB cap:**
  - A new object with an 8,385,024-byte string commits, three in a row. After kill -9 and a restart all three read back.
  - A command of 1.3 million `<` commits, though each is 6 bytes once escaped.
  - 1,000 changes of 7,400 bytes each commit and read back after a restart; 7,600 bytes each is over.
  - Updating a near-cap object to a value of the same or half the length is refused; see N5.
- **Tenants deeper than 64:** creatable to depth 66 but unusable; see N8.

**The database check at start** (`dbdamage`). Damage was done to `state.db` while the server was down, with a log snapshot at 8 and 100 entries applied.

| Damage | Result |
|---|---|
| A leaf page of each of 6 indexes zeroed | rebuilt from the snapshot; state correct, each time |
| Truncated to half, by its last page, mid-page, or to 0 bytes | rebuilt; state correct |
| A stale `-wal`: the WAL from a kill -9 at T1, beside the database killed at T2, with and without `-shm`, and beside a cleanly stopped one | rebuilt: `wrong # of entries in index`; state correct |
| The whole file replaced by an older copy, with its own applied index | served, state correct: the member replays the log from the older copy's applied index |
| One page as it was in the older copy, for each of the 35 pages that differ | 31 rebuilt; 1 served correctly; **2 served wrong state**; 1 served correctly but with `failed_entries` 41 |
| The older copy with `store_meta` edited to the current applied index and term | **served wrong state**: 61 of 251 lines differ |
| A fork: two copies run on and take one different changeset each, so both end at index 102, term 4. One fork's `state.db` put in the other's place. | **served wrong state**: 2 of 251 lines differ |

The "restore nobody announced" case: an older copy is harmless while the log still holds what came after it, because the member replays from the copy's own applied index. Nothing catches a copy whose applied index and term match the log but whose content does not. That copy can be edited by hand, or come from another member or a fork that took a different entry at the same index and term. The check at start looks at the pages, not at what they hold.

### New findings, by severity

File and line numbers are in commit `bf71134`.

#### N1. High: the start's check passes a stale table page, and the member serves wrong state

- **Reproduce:** `run.sh dbdamage`.
  - Copy a stopped member's data directory (c1). Update 30 objects in place and stop again (c2).
  - Put c1's version of page 67 or 68 (leaf pages of the workload kind's table) into c2's `state.db`, then start.
  - `database check (full): ok`, and the member serves objects with their old values: 58 of 251 state lines differ with page 67, and 2 with page 68. `applied` is the new index.
- **Cause:** an update in place changes only the table row when no indexed column changes. An old copy of that leaf page is a well-formed B-tree whose index entries still match. `PRAGMA integrity_check` (`member.go:296`) checks structure and index agreement, not content.
- **Against the builder's claim:** "Pages lost under a lying disk leave exactly that mismatch" holds for 31 of the 35 stale pages tried, not all.
- **Also not caught:** a copy whose `store_meta` matches the log but whose content does not.
- **Design reference:** ADR 0009 assumes the database is what the log made it. Catching this needs a check of content against the log, such as a checksum of the applied state that each entry or snapshot carries. That is inference; it was not tried.

#### N2. Medium: the fair queue's bound, as now stated, does not hold

- **Reproduce:** `run.sh fairsim2`, cases F2, F2c and F5.
- **The stated bound (`fairq.go` package comment, and `plans/stage1b.md`):** n tenants waiting gives n + 1 turns. F2c keeps at most 3 tenants waiting, yet the victim waits N + 2 turns, where N is the number of tenants the writer rotates over. The same holds for actors (F2).
- **Cause:** a tenant served before the victim's last turn goes ahead of it when it writes again, even if it had nothing waiting when the victim arrived. The true bound counts every tenant (or actor) last served before the request's own tenant (or actor), that writes during the wait. That is every tenant active since its last turn.
- **What the queue does:** round-robin over recently active tenants. A writer's share is the number of tenants it writes to, over that number plus one.
- **Design reference:** ADR 0022, "orders writes by rate". The bound needs restating in those terms. It is not a starvation of the old kind: each victim is served once per round.

#### N3. Medium: never-served tenants jump the queue in bulk

- **Reproduce:** `run.sh fair2` (G2) or `fairsim2` (F3).
- **What happens:** one changeset makes 1,000 tenants (a single turn), then one write into each goes ahead of every tenant that has been served. A victim's apply took 5.0 s, against 5.4 ms alone. A writer that repeats this holds the victim to 0.1 % of turns.
- **Who can do it:** any principal that may create tenants. That is every admin token in stage 1.
- **Cause:** a tenant never served sorts first (`fairq.go:229` takes the smallest last-served turn, and a new tenant's is 0).
- **Design reference:** ADR 0022. A limit on tenant creation, or giving a new tenant the current turn rather than 0, are two ways out. That is inference.

#### N4. Low: a stale `store_meta` page makes the member record entries that did apply as failed

- **Reproduce:** `dbdamage`, page 2 (the `store_meta` leaf) as it was in c1.
- **What happens:** the applied index goes back to c1's, so the member replays 41 entries over pages that already hold them. The tripwire refuses each one, and `failed_entries` becomes 41. The state served is correct.
- **Impact:** a member reports failures that are not real, which hides a real one among them.

#### N5. Low: an entry over the cap answers HTTP 500, not `P0603`; and an update counts the old value and the new

- **Reproduce:** `limits`.
  - Commit a workload with an 8,385,024-byte string, then update it to another string of the same length. The reply is HTTP 500, `encode: 16770903 bytes is over the entry cap of 8388608`.
  - Updating it to half the length is also refused, at 12,578,391 bytes; updating it to 10 bytes commits.
  - 1,000 changes 426 bytes over the cap also answer HTTP 500.
- **Cause:** `entry.Encode` (`internal/entry/entry.go:162`) returns an error over the cap, so admission's `P0603` check (`internal/admission/admit.go:155`) is never reached, and the error becomes a 500.
- **Note:** an update's entry evidently holds the old value as well as the new one. So the largest update of an object is about half the largest insert.

#### N6. Low: the queue's record lasts about half the turns stated

- F4: a tenant is still remembered after 34,000 turns and forgotten by 40,000, not 65,536.
- `forget` (`fairq.go:75`) is compared with a sequence that advances on every arrival and every grant.
- The effect on fairness is small.

#### N7. Low: dispatch scans every remembered tenant under the queue's lock

- F6: 374 µs a turn with 20,000 tenants waiting, against a 4 ms turn.
- Tenants are remembered for about 32,768 turns after their last write, so the scan grows with how many tenants wrote recently, not only with how many are waiting.

#### N8. Low: tenants nest past the depth the view can resolve

- `limits` made tenants to depth 66 below the root. A tenant at depth 67 was refused, and so was a workload or kind in the deepest tenant, each with `P0202` "there is no kind ... in tenant root/lm/d/...".
- **Cause:** the view's walks stop at 64 (`internal/store/view.go:245` and `:270`). So the tenant exists but cannot be used, and the code names the wrong cause. No entry failed.

### What could not be tested in this pass

- **The macOS run:** owed, as above.
- **More than one member:** a stale page on one member against a healthy leader, for example.
- **A stale table page on a large database:** the full check's cost was not remeasured.
- **Controllers sharing a person's request-ID scope:** stage 2.

### What this means for the ADRs, second pass

- **ADR 0009:** say what a member checks at start beyond the pages: that the applied state matches the log, not only that it is well-formed (N1).
- **ADR 0022:** state the bound in terms of tenants active since the request's tenant last had a turn, and say how a never-served tenant is ordered (N2, N3).
- **`plans/stage1b.md`:** the per-tenant and per-actor bounds, the 65,536-turn record, and the claim that the full check catches pages lost under a lying disk need correcting (N1, N2, N6).

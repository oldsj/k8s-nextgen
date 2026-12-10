# The controller model

This piece builds [ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md) in the first build. When it is done:

- A deleted object of any kind finishes retiring, and keeps its references until it does ([ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md)).
- A controller declares what it reads, writes and waits for. It is invoked for one object by one of five triggers. Nothing in `internal/controllers` runs on a ticker or a timed pass.
- Every decision records its trigger, the log index it was read at and the revision of its controller's declaration.
- "Why has this controller not acted on this object" is answered at a stated log index, for a controller that has written nothing.
- A controller that loops through the store is held to a stated number of decisions per object.
- The four timed loops (certificates, DNS records, sign-in, secrets) keep their waits and what they know in step records.

It is planned at commit `d7331b4`. It is a prototype of the design, and the owner leans toward a clean rewrite afterwards. So each slice names the invariants its script steps prove, in sentences that do not depend on this code.

Left out, with the reasons under "Limits left short of the design":

- extensions as WASM modules, and a declaration that turns on at the finalized cluster version;
- `controller:sessions` and each node session's rebuild of its assignment set every keepalive (both in `internal/session`);
- references from decisions to nodes, which the scheduler's plan decides;
- carrying a release 3 store forward.

The scheduler is the next piece and has its own plan. "What the scheduler will need from this piece" says what this one hands it.

## What the first build does today, checked against the code

1. **A retiring object's references are cleared when its retirement begins.** `internal/admission/evaluate.go` writes an empty reference set for every reference field of a `retire` row. `refResolver.of` in `refs.go` returns none for a retiring object.
2. **Only a workload is ever retired.** `decideTombstone` in `decide.go` admits a tombstone from `controller:retirement` only, and `reconcileRetirement` in `internal/controllers/outcomes.go` runs for workloads only. A deleted volume, route, domain, gateway, node, actor, grant or object of a tenant's kind stays retiring for good.
3. **A check written for volumes stands in for kept references.** R0303 in `admission/volumes.go` reads a retiring workload's mounts from the reference history at the index before its retirement began (`retiringSince`). Independent checks found it defective twice.
4. **A delete of a kind that converges at commit opens its outcome as `converged`,** while the object stays retiring. A retiring workload's outcome has no deadline: `reconcileOutcome` returns when the workload is not live.
5. **A deleted volume is set aside as soon as it is not live.** `view.NodeVolumes` gives a node the state `aside` when `vol.State != store.Live`. An instance that still has it mounted keeps the mount busy, and the agent tries again at the next set.
6. **Four controllers are work queues fed by a ticker.** `Controllers.Start` runs `Poke` every keepalive, and `Poke` queues every workload with all four. `evidence` reports a change on every fresh ready report. Any change to a diagnosis queues every workload with the diagnoses controller.
7. **Four controllers are timed passes.** Certificates, records and sign-in pass every 2 s, and secrets every 10 s. In memory only: each one's failure count and next attempt; a certificate issued and not yet recorded; which DNS set-up passed its self-check; when each record was last checked at the zone.
8. **A decision records a reason.** `entry.Decision` holds the controller, target, request ID, reason and a note per row. `store_decisions` has no column for a cause.
9. **The node protocol already carries what slice 1 needs.** A node reports a volume as `made`, `attached`, `missing` or `aside`. No slice changes the protocol.

## ADR 0030's "Path from the first build", corrected

The ADR's path was written before stage 3. Three of its statements are now wrong.

- **"Stage 3 changes the store, the kinds and admission, so the first steps stay inside `internal/controllers`."** Stage 3 has landed. Nothing holds this piece inside one package, and it cannot stay there: causes are fields of the entry, declared writes are checked by admission, and report triggers come from `internal/evidence`.
- **"Causes and declarations, after stage 3's entry format lands."** It landed as format 2 with optional fields. The cause goes in as optional fields of the decision record, with no format bump.
- **"That changes seed kinds, so it waits for stage 3's migrations."** Stage 3 built no migration of the release's own kinds. A release brings a store forward only by compatible changes (a new kind, a new field with a default, a new index), in one finalize entry. Anything else needs a fresh store. So the step-record fields arrive with release 4 on a fresh store, and wait for nothing.

The ADR's order also changes. It moved retirement off the ticker first, alone, because that needed one function. The path this plan takes, and what the ADR should now say:

1. **Every kind's retirement completes, and a retiring object keeps its references** (ADR 0008). It comes first because it is the one part that guards data: a volume must not be set aside under a running instance.
2. **The runtime, with declarations, the derived order, causes and the audit scan together.** They are one mechanism: the map from a changed field to a controller is the declaration, and the audit scan is what tests the map. The four workload controllers move onto it one at a time (retirement, outcomes, instances, diagnoses), and the ticker goes with the last.
3. **Explain per controller.**
4. **The damping rule**, which the ADR does not have.
5. **The four timed loops as step records**, on the eight rules of [research/long-jobs.md](../../../docs/research/long-jobs.md), section 5.

One release carries all five, release 4, on a fresh store.

## Constraints

- **One release for the whole piece: release 4.** Every seed change needs a fresh store today. Only the supervisor raises `release.Version`, writes the seed pin and the protocol pin, and allocates diagnosis codes. "Codes asked for" and "Seed and store changes by slice" list what each slice needs. `SeedPins[4]` is rewritten at each slice and settles when the last one lands.
- **A second code track runs beside this one.** It builds stage 5, authoring in TypeScript, mostly in `cmd/nextgen` and a new evaluator package, and then per-tenant write budgets in `internal/admission` and `internal/fairq`. "Files outside `internal/controllers`" names every file this piece changes there.
- **The gate.** Stages 1 to 4, `typed-refs.sh` and `debug seed --check` for every slice. Also `cp-shown.sh` and `sign-in-cp.sh` for a slice that touches `certificates.go`, `records.go`, `signin.go`, `signin_fetch.go` or `secrets.go`. A passing check is never weakened. "Existing checks that change" lists each one that must change, and why.
- **Tests stay minimal.** One new script, `scripts/controllers.sh`, with numbered steps, one step per slice. A new invariant of the store goes into the store's conformance check, in Go.
- **Machines.** Steps 1 to 4 of `controllers.sh`, and the secrets and sign-in parts of step 5, run on the laptop with a fake node. The certificates and records parts of step 5 need the test bed, in a Linux container on the test VM, as `cp-shown.sh` does.

## Order of the slices, and why

1. **Slice 1: retirement for every kind.** It needs nothing from the runtime, and it guards data.
2. **Slice 2: the runtime.** Everything later rests on it.
3. **Slice 3: why a controller has not acted.** It needs slice 2's result of an invocation.
4. **Slice 4: damping.** It needs slice 2's causes, to tell which decisions to count.
5. **Slice 5: the four timed loops.** Last, because it rewrites the code that orders certificates and writes DNS records, and the two test-bed scripts guard it.

If a slice stops:

- If slice 1 stops, slices 2 to 5 still go. ADR 0008's first-build limit and R0303 stay.
- If slice 2 stops, nothing later starts.
- If slice 3 or slice 4 stops, slice 5 still goes.
- Slice 5 can stop after any one loop. The order inside it is secrets, sign-in, records, certificates, from the least risk to the most. A loop left behind stays a timed pass, and `nextgen controllers` lists it as not on the runtime.

## Decisions for the owner

Each is recommended by the planner and taken for the build unless the owner overturns it.

### 1. What a delete sees while its target's only referrers are retiring

- **Scope:** ADR 0008's open item.
- **Options:**
  - (a) Accepted. The target begins retiring, and its teardown starts when the last referrer has retired.
  - (b) Refused, naming each retiring referrer and what it waits for.
- **Recommended:** (a), as the ADR recommends.
- **Why:** one changeset that deletes a referrer and its target is accepted today. Once references are kept, that case already needs a retiring target that waits for a retiring referrer. Option (a) is the same mechanism with no second rule. Option (b) makes a second changeset fail for a reason that goes away by itself, and a source would have to retry it.
- **What a person sees:** the plan and the apply print `db waits for workload pg <identity> (retiring), through mounts[0].volume`. A retiring referrer is always shown by identity with the word retiring, because its name may already belong to a new object.
- **A live referrer still refuses the delete** (P0301), unless the same changeset deletes it or rewrites the field.
- **Cost:** a delete can be accepted and then wait a long time, while a node is away. The delete's outcome says what it waits for (decision 4).

### 2. When a retirement completes, and who writes the tombstone

- **Options:**
  - (a) In the delete's own entry when nothing holds the object. Otherwise `controller:retirement` writes it, for any kind, once nothing holds the object.
  - (b) Always by `controller:retirement`, in a later entry.
- **Recommended:** (a).
- **Why:** most deletes hold nothing: an object of a tenant's kind, a grant, a route with no open diagnosis. With (b) each would add a second log entry, written a moment later, and every script that compares the last index around a delete would race it. With (a) the outcome a commit-converging kind already opens as `converged` becomes true.
- **How:** the changeset's entry carries two rows for the object, `retire` then `tombstone`, so every retired object has a retiring revision. The tombstone's writer stays the person's.
- **Cost:** admission must work out "nothing holds it" for the whole changeset, dependents first. A tombstone is no longer written by one controller only.

### 3. What holds a retiring object

- **The rule:** an object is held while a reference of the dependency obligation resolves to it, or while a decision that belongs to it still holds something.
- **Which decisions hold** is a table in the release's code, beside `targetField` in `admission/decide.go`:

  | Decision kind | Holds its target while |
  |---|---|
  | `instance` | `state` is not `stopped` or `done` |
  | `diagnosis` | `state` is `open` |
  | `volume_node` | `state` is `fixed` (a new field, below) |
  | `certificate` | `chain` is not empty |
  | `dns_record` | `status` is `kept` |
  | `outcome`, `placement`, `provider_metadata`, `node_session` | never |

- **A retirement reads only the store.** A node's report that a volume is set aside becomes a decision by `controller:instances`, the writer of `volume_node`: `state` goes from `fixed` to `aside`, or to `lost` when the volume's node was removed. So `volume_node` gains a field.
- **Options for where the table lives:** (a) in the release's code; (b) declared on the decision kind, which changes the kind that describes kinds.
- **Recommended:** (a) now. The design should say (b): a decision kind declares, as data, which of its states hold its target. An extension's kind could then take part with no hook.
- **Cost of (a):** a kind a tenant declares cannot hold anything. Track B generates types from the kind that describes kinds, and (b) would change it under that track.

### 4. A delete's outcome

- **Recommended:** a delete's outcome converges when the tombstone is written, for every kind. It is opened `converged` when the delete's own entry retires the object, and `progressing` otherwise. At the progress deadline a progressing one fails, and copies what holds the object. The retirement goes on and completes later; the outcome stays failed.
- **Why:** ADR 0008 says the outcome "reports what is still held and by whom". [ADR 0028](../../../docs/adr/0028-evidence-outcomes-and-watches.md) says an outcome is a verdict at a time.
- **Cost:** `apply` waits for convergence by default, so a delete of a domain now waits until its records are removed and its certificate is ended, a few seconds on the test bed. A delete while a node is away fails at the deadline; before, it stayed progressing for ever.

### 5. Where a controller declaration lives

- **Options:**
  - (a) Go values in the binary, hashed into the seed pin. A decision records the release as the declaration's revision.
  - (b) Objects of a new seed kind, `controller`, in the root tenant, one per controller, written with the seed in the bootstrap entry. A decision records the object's revision.
- **Recommended:** (b).
- **Why:** the ADR has an extension register "the same declaration in a changeset", and a decision record "the revision of the controller's declaration". With (b) registration is a changeset that admission checks, so the cycle refusal is a plan an outsider can run. The declaration's format is then one of the formats a rewrite carries over, with the log entry, the seed and the node protocol.
- **A person's declaration:** admission checks it (a cycle, a name that does not exist) and then refuses it, because extensions are not built.
- **Cost:** one more seed kind, and admission gains a check for it. Changing to (a) later removes the kind and makes the cycle check a start-up check only.

### 6. The shape of a controller

- **Recommended:** a controller is a function from one object's state at one log index, and the current observations, to one of three results:
  - a decision;
  - nothing to do;
  - a wait, which names the declared read or the due time that ends it, and says why.

  The runtime applies the result. A step outside the store is taken by the runtime's caller after the function names it, never inside the function.
- **Why:** three things then need no code of their own. Explain evaluates the function without applying it (slice 3). The audit scan is the same function with nothing pending. A step record's "one next step from current state" is the function's result.
- **Cost:** each `return nil` in the four workload controllers becomes a named wait or "nothing to do", about forty of them. That list is the content of "why has this not run".

### 7. The forms a due time takes

ADR 0030 gives two forms. Building needs four, and this plan asks the ADR to say so.

1. **A field of a decision**, where a controller begins the wait: a restart's backoff (`instance.due_ms`), a step record's next attempt, a certificate's renewal. The field holds running time in milliseconds, or wall time for a date the outside world sets.
2. **The running time of the entry that began the wait, plus a declared duration**, where admission begins the wait: an outcome's progress deadline.
3. **The running time of the entry that last wrote the record, plus a whole number of a declared check period**, for an outside system with no change feed. A check that finds nothing writes nothing, and the next check is one period later. The anchor is the step record's last entry, or the declared object's when there is no record.
4. **A time computed from a report**, such as "ready for 10 s". It is kept in memory with the report, and is computed again when the node reports again. It is the one wait not in the store, because the fact it is computed from is not in the store either.

- **Cost of form 3:** the phase of each object's check is fixed by when its record was last written, so checks spread out by themselves, and a quiet check costs no write. A person cannot read the next check from a field; `nextgen waits` computes it.
- **Cost of form 4:** after a restart of the control plane the wait starts again from the node's next report.

### 8. What the cause of a decision records

- **Recommended:** `entry.Decision` gains three optional fields: the trigger, the log index read at, and the declaration's revision. The entry format stays 2. `store_decisions` gains a column for each.
- **A trigger is one of:** a change (the log index and the row); a report (the node, the session and the sequence number); a due time (the kind and field that held it, and the time); the start; a feed reset; the audit scan.
- **A report is a change to a declared read**, the first of the ADR's five triggers. The ADR's list of what a decision records does not name it, and should.
- **Admission requires a cause from a controller that has a declaration.** `controller:sessions`, and each timed loop until slice 5 moves it, have none and record none.

### 9. The audit scan at the end of every test run

- **Recommended:** a client command, `nextgen audit`. It waits until no invocation is pending or running, scans, prints one line per controller, and exits non-zero if the scan made a decision. Each gate script that runs a node calls it before it stops a server that was not killed on purpose: in the `stop` helper of `stage2.sh`, `typed-refs.sh` and `cp-shown.sh`, and on a line of its own in `stage4.sh` and `sign-in-cp.sh`, which have no such helper. That adds a check to those scripts and changes none.
- **What counts as a decision by the audit scan:** one made when the runtime knew of no pending trigger and no passed due time for that controller and object. A due time that passes during the scan fires as a due time.
- **Cost:** a missed trigger in an existing scenario now fails that script. That is what the scan is for, and it may find one on its first run.

### 10. The damping rule

Slice 4 gives the rule, its numbers, limits and costs. The choices in it: the budget is per controller and object; it is 20 decisions in hand and one more every 30 s; it is computed from stored decisions, so nothing is written to damp; a held decision is made later from current state; no diagnosis is opened.

### 11. A controller's decisions and a tenant's write budget

See "A controller's decisions and a tenant's write budget" below. Recommended: decisions are charged to the tenant of the object they are about, from a share of their own.

### 12. Step records for the four loops

Slice 5 gives each loop's fields. The choices in it: the certificate decision is the order's step record, and exists before the first order; a certificate's new key is written as the secret's next version before the order, not after the issue; the records half of a domain gets a decision kind of its own, `domain_records`; the secrets check moves from every 10 s to a declared period of 10 minutes.

### 13. Release 4 and a fresh store

- **Recommended:** release 4 starts only on a fresh store. Slice 1 removes the diagnosis R0303 from the seed, which the finalize plan refuses (P0514), so a release 4 binary refuses a release 3 store at start and writes nothing.
- **Why the refusal is wanted:** with compatible changes only, a release 3 store would be brought forward with retiring objects whose references were already cleared, and with no `controller` objects.
- **Cost:** the trial machine's store is rebuilt once, after the last slice, as the owner has allowed. `store_decisions` gains columns, which is a change to the store's layout and rides on the same fresh store.

### 14. Tests

- The store's conformance check gains one check, `retirement` (slice 1), and its digest gains each decision's cause (slice 2), so the replay and rebuild checks cover it.
- Everything else is `controllers.sh`.
- One test hook, `NEXTGEN_TEST_CONTROLLER_FAULT`, makes one named controller do one of four wrong things: read a field it did not declare, write a kind it did not declare, drop its change triggers, or write a decision that invokes it again without end. It works only with `NEXTGEN_TEST_HOOKS=1`.

## Slices

### Slice 1: a retirement that completes for every kind

- **Built:**
  - A `retire` row leaves the object's reference sets alone. The entry that carries its `tombstone` row empties them, so the reference history shows the references until that index.
  - A delete is refused only by a live referrer. A retiring referrer does not refuse it (decision 1). The plan lists each one under "waits for".
  - The holds table of decision 3, and `volume_node.state`.
  - A delete's own entry retires the object when nothing holds it. Otherwise `controller:retirement` writes the tombstone, for any kind (decision 2). Admission checks the tombstone in commit order: one for an object something still holds is refused.
  - The applier's own check: a tombstone of an object that a dependency reference resolves to fails with a verdict of its own.
  - A node is told `aside` for a retiring volume only when no reference resolves to the volume any more. Until then it is told `active`.
  - A delete's outcome, as decision 4 has it. The outcomes controller converges it at the tombstone for any kind, and fails it at the deadline with what holds the object.
  - `explain` and `get` show, for a retiring object, what holds it: each referrer by identity, and each decision that holds.
  - R0303, its check and `retiringSince` go.
  - `controller:retirement` still runs from the work queue and the ticker. Its queue takes any retiring object, not only workloads. Slice 2 moves it.
- **Left out:**
  - A deletion's plan does not list "everything the retirement will tear down" (ADR 0008).
  - No command abandons a teardown that cannot finish. The way out is per kind: `node remove` releases a removed node's instances and volumes.
  - A route's retirement does not wait for its DNS record to be removed, and a gateway's does not wait for its node to stop serving it. A DNS record belongs to its domain, so the domain's retirement waits for it.
  - A node's retirement does not wait for the instances placed on it, because decisions name nodes as text.
  - A secret is still not deleted by `apply` or `delete`.
  - Tombstones still grow without bound.
- **Files in `internal/controllers`:** `outcomes.go` (retirement for any kind; a delete's outcome), `instances.go` (`volume_node.state`), `controllers.go` (the queue's keys).
- **Files outside it:**
  - `internal/admission/evaluate.go`, `decide.go`, `volumes.go`, `types.go`, and a new `holds.go`;
  - `internal/store/apply.go`, `store.go`, `view.go`, `conformance/conformance.go`;
  - `internal/entry/entry.go` (a comment only: a changeset's entry may carry a tombstone);
  - `internal/kinds/seed.go`;
  - `internal/view/read.go`, `explain.go`, `workload.go`;
  - `internal/api/server.go`, `history.go`; `internal/cli/cli.go`, `write.go`, `explain.go`;
  - `scripts/controllers.sh` (new), `scripts/typed-refs.sh`, `examples/controllers/` (new).
- **Seed and code changes:** the volume kind loses the diagnosis R0303. `volume_node` gains `state`, an enum of `fixed`, `aside` and `lost`, default `fixed`. One new refusal code and one new verdict.
- **Done when (`controllers.sh` step 1),** on a fresh store with a fake node, at `--time-scale 10`:
  1. **Nothing holds it.** A person deletes an object of a kind their tenant declared, a route with no open diagnosis and a gateway nothing names. Each apply prints the object as retired. `get --id` reads `retired`, the delete's outcome is `converged`, and no decision names the object. `node remove` of a node nothing names leaves its node object `retired`.
  2. **References are kept.** Workload `pg` mounts volume `db` and runs on the fake node. The fake node is stopped with `kill -STOP`, as stage 2's step 7 does. `delete workload pg` commits. `pg` reads `retiring`, and `get --id` still lists `mounts[0].volume -> db <identity>`.
  3. **The open item.** `delete volume db` is accepted. The apply prints `db waits for workload pg <identity> (retiring), through mounts[0].volume`. `db` reads `retiring` and its outcome `progressing`. The fake node was last given `db` as `active`, and its log has no line that sets `db` aside.
  4. **No new reference resolves to a retiring object, and its name is free.** A new workload that mounts `db` is refused R0304. A new volume named `db` is created at once, with another identity. `explain --id` of the old `db` names it by identity, as retiring, apart from the new one.
  5. **What holds what.** `explain --id` of the old `db` says it is held by `workload pg <identity> (retiring)`. `explain --id` of `pg` says it is held by `instance pg/0`, placed on the fake node, which has not reported it stopped.
  6. **Dependents first.** The fake node continues. Its log shows the instance stopped before the volume set aside. The decisions come in this order: the instance stopped; `pg`'s tombstone; `db`'s `volume_node` set to `aside`; `db`'s tombstone. Both outcomes converge. `get --id` of `pg` lists no reference, and `get --id --at` the index before its tombstone lists both as they were.
  7. **One changeset.** A second pair, `pg2` and `db2`, is deleted in one changeset while the node is stopped. The same order follows when it continues.
  8. **A node that stays away.** On a server started with `--progress-deadline 6s`, a workload is deleted while its node is stopped. Past the deadline its outcome reads `failed`, and the reason names the instance and the node. The workload still reads `retiring`. `node remove` then stops the instance by decision, and the workload reads `retired`. The outcome still reads `failed`.
  9. The conformance check prints `ok retirement`. `debug seed --check` prints `ok`.
- **The invariants these steps prove:**
  - A deleted object's references stay resolved, and stay in the reference history, until the entry that retires it. That entry removes them.
  - No entry retires an object while a dependency reference resolves to it, or while a decision that belongs to it still holds something.
  - An object that something refers to can be deleted only when every referrer is retiring or is deleted in the same changeset. Its teardown does not begin until the last referrer is retired. So a node is never told to set a volume aside while an instance that may have it mounted has not been reported stopped.
  - A delete of an object that nothing holds retires it in the entry that deletes it. No object stays retiring for want of a controller.
  - A new reference to a retiring object never resolves. Its name is free at once. Whatever names a retiring object to a person gives its identity and says it is retiring.
  - A delete's outcome converges only when the object is retired. Past the progress deadline it fails and names what holds the object, and the retirement still completes later.
- **The conformance check `retirement`:** a `retire` entry leaves the object's reference sets as they were, and `Referrers` of its target still lists it; a tombstone of an object a dependency reference resolves to fails with its own verdict and changes nothing; a tombstone entry empties the object's sets, after which the newest reference history equals the current references and the index before shows them; an entry with a `retire` and a `tombstone` row for one object applies, and replays to the same digest.
- **Existing script steps that change:** `typed-refs.sh` step 4, sub-steps 6 and 7 (see "Existing checks that change", items 1 and 2).
- **What could go wrong:**
  - A path still treats "retiring" as "holds no reference", and a retiring object's kept reference is counted twice or not at all. `admission/volumes.go`, `secrets.go` and `routes.go` each read live and retiring objects apart.
  - Two rows for one object in one entry meet a key that allows one. The object's history is keyed by identity and revision, and the reference history by index, so the tombstone must be the only row of the two that writes a reference set.
  - A step of stage 2 or stage 3 reads a deleted object of a commit-converging kind and expects `retiring`. A search of the gate's scripts found only the two checks listed, but it was a search, not a run.
  - The node's volume set is not sent again when `pg`'s tombstone clears its references. Today a change to a workload already tells the sessions to look again.
- **Fallback:** decision 2's option (b), with a wait for `retired` added to the script steps that race the second entry.
- **What this means for the ADRs:**
  - **ADR 0008, tested:** "a retiring object keeps its references until its retirement completes"; "every kind must be able to complete its retirement, since a referrer that never completes would hold its targets for good"; "The retirement completes when nothing holds the object, or reports what is unreachable, such as an instance on a node that is away."
  - **ADR 0008, changed:** "so a volume cannot be deleted while a retiring workload's instance may still have it mounted" becomes: so a volume's teardown cannot begin while a retiring workload's instance may still have it mounted; its delete is accepted and waits.
  - **ADR 0008, changed:** the Open item "What a delete sees while its target's only referrers are retiring" moves into the decision, as accepted, with decision 1's line for a retiring referrer.
  - **ADR 0008, changed:** the paragraph "First-build limits of the reference rule" loses "Only a workload finishes retiring" to "Keeping the references waits for controllers that complete every kind's retirement". It gains this slice's limits: the holds table is in the release's code; a route's and a gateway's retirement do not wait for the node or the zone; a node's does not wait for its instances.
  - **ADR 0008, changed:** under Considered Options, "as the first build does" becomes "as the first build did until release 4". In Consequences, "A volume that a retiring workload may still have mounted is refused by a check written for volumes (R0303; see Open below)" goes.
  - **ADR 0008, still short:** "A deletion's plan lists every dependent that blocks it and everything the retirement will tear down." The plan lists the first and the retiring referrers it waits for, not the second.
  - **ADR 0028, changed:** "A target that has not converged within ten minutes of running time after its changeset fails, copying its open diagnosis or the evidence it lacks" gains: a delete's outcome converges at the tombstone, and fails at the deadline copying what holds the object.
  - **`docs/build-plan.md`:** the sentence that begins "Still checks written for one kind: R0303, for a volume a retiring workload may still have mounted" loses R0303 and keeps R0206. "Still name strings: every decision's node" stays.

### Slice 2: the runtime

- **Built:**
  - **The declaration.** A seed kind `controller`, one object per controller (decision 5). It states:
    - the kinds the controller acts on;
    - each kind and field it reads, with the path from a changed row to the object it acts on, and whether it reads only rows it wrote;
    - the observations it reads: an instance's readiness, state or execution, a volume's state on a node, a node's session;
    - the decision kinds it writes;
    - its due times, each with its form and clock (decision 7);
    - the outside systems it checks, each with a period;
    - the diagnoses it opens;
    - its decision budget (slice 4).
  - **A path is one of:** the row itself; a field of the row that holds the object's identity, such as an instance's `workload`; a reference walked backwards, such as from a callee's diagnosis to the workloads whose `calls` name the callee; a named function of the release, such as the domain that covers a route's host; or every object the controller acts on, for a read that rarely changes, such as a tenant's default gateway.
  - **The order.** A controller that writes a kind runs before one that reads it. A read of rows the controller itself wrote is not an edge. The order is the topological order of that graph, ties broken by name. Nothing else can add to it. `nextgen controllers` prints it.
  - **Registration.** Admission checks a put of a `controller` object: a cycle is refused and names every edge of it; a kind, field, path, due field or diagnosis that does not exist is refused; a declaration from anyone but the release is refused as not built. The same check runs on the seed in `debug seed --check` and at start.
  - **The triggers.** One subscriber follows the change feed from the last index the runtime handled. For each row it looks up kind and changed fields in a map built from the declarations, follows the path, and marks the controller pending for that object. A row whose changed fields include none a controller reads marks nothing. `internal/evidence` reports an instance only when its readiness, state or execution changes, and reports a volume's change of state and a node's session opening or ending. A due-time index in memory, rebuilt at start, fires each time once. The start marks every controller pending for every object it acts on that is not retired. A feed that closes is resumed from the last handled index, and a full scan happens only when the log no longer holds that index, or when a restored control plane is told it is the live one.
  - **Invocations.** For one object the pending controllers run in the derived order, one at a time. Each reads a new view after the one before it has committed. Different objects run in parallel. Several triggers for one object before a controller runs make one invocation. A change at index I invokes no controller that has already read that object at or after I.
  - **Enforcement.** A controller reads through a view that gives it only the kinds and fields it declared. Any other read fails the invocation, is counted, and shows in explain. Admission refuses a decision row of a kind its controller did not declare.
  - **Causes** (decision 8). `decisions --cause` prints one more line per decision: the trigger, the index read at, the declaration's revision. The lines it prints today do not change.
  - **Due times as data.** `instance` gains `due_ms`, the running time its backoff ends. The settle time, the reset after ten minutes ready, a diagnosis's `ready_within` and the damping bucket's refill become due times in their forms. `nextgen waits` lists every wait in the store, with its controller, object, time, clock and reason.
  - **The audit scan** (decision 9), every hour of running time and by `nextgen audit`. A decision it makes is logged with a code, counted in `status`, and recorded with the audit scan as its trigger.
  - **The four workload controllers move**, in this order: retirement, outcomes, instances, diagnoses. The ticker, `Poke`, the per-controller queues and the rule that every fresh ready report is a change go with the last.
  - **Figures in `status`:** invocations by trigger, store reads by controllers, feed resumes, feed scans, audit decisions.
- **Left out:**
  - `controller:sessions`, and each node session's rebuild of its assignment set every keepalive. Both stay in `internal/session` as they are. The second still reads the store once per node per keepalive.
  - The four timed loops stay timed passes until slice 5. The records pass still skips an unchanged read by a count of changes, which the runtime's subscriber now feeds.
  - Extensions, and a declaration that turns on at the finalized cluster version.
  - "The release's reads become the union of its controllers' declarations and its other readers." `kinds.ReleaseReads` stays as written. A start-up check refuses a declaration that names a declared kind's field the list lacks.
  - A measurement at 5,000 and 20,000 tenants. This slice measures one small case (step 2.3).
- **Files in `internal/controllers`:** `controllers.go` and `queue.go` (rewritten), `instances.go`, `outcomes.go`, `diagnoses.go`, and new files for the runtime, the declarations and the due-time index.
- **Files outside it:**
  - `internal/entry/entry.go`;
  - `internal/admission/decide.go`, `evaluate.go` (one call), and a new `controllers.go`;
  - `internal/kinds/seed.go`, `reads.go` (the start-up check only);
  - `internal/store/schema.go`, `apply.go`, `view.go`, `conformance/conformance.go`;
  - `internal/evidence/evidence.go`, `count.go`; `internal/session/session.go` (a session's opening and ending become observations);
  - `internal/view` (a new file for a controller's view), `internal/timing` (the audit scan's period);
  - `internal/api/server.go`, `wire.go`; `internal/cli/cli.go` and a new file for `controllers`, `audit` and `waits`;
  - `cmd/nextgen/server.go` (wiring, figures, the hourly scan);
  - `scripts/controllers.sh`; one line in the `stop` helper of `stage2.sh` and `typed-refs.sh`; one line before `stage4.sh` ends each step's server.
- **Seed and code changes:** the seed kind `controller` and its nine objects; `instance.due_ms`; the seed's hash covers the declarations. `store_decisions` gains three columns and an index by controller and target. Five codes.
- **Done when (`controllers.sh` step 2),** with 20 workloads ready on a fake node:
  1. `nextgen controllers` prints each controller with what it reads, writes and waits for, its declaration's revision, and its place in the order. The script checks the edges it relies on: instances and diagnoses before outcomes, and every controller that writes before retirement.
  2. **A cycle is refused.** A plan of a `controller` object that reads `outcome.state` and writes `instance` is refused, and the refusal names both edges. A declaration that names a field that does not exist is refused. One with no fault, from a person, is refused as not built. The last index does not move.
  3. **At rest nothing runs.** With every workload converged, `status` is read, 30 s pass, and it is read again. Invocations and store reads by controllers are the same, and the last index has not moved. The fake node reported every keepalive throughout. The script prints the same two figures for a binary built at commit `d7331b4`, where they grow with every keepalive.
  4. **A change invokes only its readers.** One workload's `env` changes. Its restart decision's cause reads: a change at that index to that workload; read at that index or later; the instances declaration's revision. No decision names another workload. A person adds a field to the workload kind and sets it on one workload: no invocation is counted.
  5. **A due time.** A workload that exits on start is in backoff. `nextgen waits` shows its instance, the due time and the reason. The server is killed with `kill -9` during the backoff and started. The restart decision comes no earlier than the due time, and its cause is the due time, or the start if the time passed while the server was down.
  6. **A report that repeats invokes nothing; a duration is a due time.** A new workload's outcome converges about one settle time after its first ready report, and the cause names the report.
  7. **A feed that falls behind.** The fault hook stalls the subscriber past 1,024 entries while ten workloads change. `status` shows one feed resume and no feed scan, and all ten reach their new placement generation.
  8. **The audit scan.** `nextgen audit` prints each controller with the number of objects scanned and no decision, and exits 0. With the fault hook dropping the instances controller's change triggers, a workload's `env` changes and nothing follows. `nextgen audit` then exits non-zero and names the controller and the workload. The decision's cause reads audit scan, and `status` counts one.
  9. **Enforcement.** With the fault hook, a read of an undeclared field fails the invocation with its code and writes nothing, and a row of an undeclared kind is refused by admission.
  10. Stage 2 passes with no ticker.
- **The invariants these steps prove:**
  - A controller is invoked for one object, and only by: a committed change to a field it declared, on a row that leads to that object; a report that changes a state it declared; a due time that has passed; the start; a feed reset; the audit scan.
  - With no change, no due time and no report that changes a state, no controller is invoked and the store is not read. Work at rest does not grow with the number of objects.
  - A controller cannot read a kind or field it did not declare, and cannot write a kind it did not declare.
  - The order between controllers is a function of their declarations and of nothing else. A set of declarations whose reads and writes form a cycle is never registered.
  - Every decision names what invoked it, the log index it was read at, and the revision of its controller's declaration.
  - Every wait is a time that can be computed from the store, or is kept with the report it was computed from. A restart of the control plane loses none.
  - An audit scan of a system at rest decides nothing. A decision it makes is recorded as such and fails the run.
- **Existing script steps that change:** none. Three scripts gain the audit before a server stops (an addition).
- **What could go wrong:**
  - **A time-dependent read with no due time.** The four controllers read time in at least nine places: the backoff's end, the progress deadline and its grace after a resume, the settle time, the reset after ten minutes ready, `ready_within`, the child-out-of-memory window, the damping bucket's refill, a report's freshness, and a session's expiry. The ticker hides any that is missed. The audit scan is the check, and stage 2 is where it will fail.
  - A path that does not lead from a changed row to every object that depends on it. The diagnoses controller's read of a callee's diagnosis is the known hard one.
  - The order holds work back. A controller invoked for an object waits for the one before it, and a slow decision delays the round.
  - The start scan is slow with many objects: one invocation per controller and object, through the same queue as everything else.
  - A decision's rows arrive from the feed after the next controller has already read them, and invoke it a second time for nothing. The rule on index I prevents it, if the runtime records the index each invocation read at.
- **Fallback:** if the declared view proves too invasive in the time, keep the check on writes and the map from fields to controllers, and report undeclared reads as a count, not a refusal. The ADR's sentence on the view is then not shown.
- **What this means for the ADRs:**
  - **ADR 0030, tested:** "A controller declares what it reads, what it writes and what it waits for"; "A controller reads the store only through a view that refuses a field outside its declaration"; "Admission refuses a decision row of a kind the controller did not declare"; "Five things invoke a controller, and nothing else does"; "A row whose changed fields include none the controller reads invokes nothing"; "A report invokes a controller when an instance's readiness, state or execution changes, not when it repeats what the last report said"; "a cycle is refused then, naming its edges"; "A decision the audit scan makes means a trigger was missed: it records the audit as its trigger, is counted and shown, and fails any test that sees it".
  - **ADR 0030, changed:** "A due time is recorded in the store: a field of a decision, or the running time of the entry that started a wait plus a declared duration" gains the third and fourth forms of decision 7. "Nothing a controller waits for is held only in memory" gains the exception for a wait computed from a report.
  - **ADR 0030, changed:** "every decision records its trigger (the log index and row of the change, the due time and the field that held it, start, feed reset or audit scan)" gains: or the report that showed a change of state, by node, session and sequence number.
  - **ADR 0030, changed:** "A report invokes a controller when an instance's readiness, state or execution changes" gains a volume's state on a node and a node's session.
  - **ADR 0030, changed:** the declaration's list gains the kinds a controller acts on, the forms a path takes, and the mark for a read of the controller's own rows, which is what makes "A controller that reads its own decisions is not an edge" checkable.
  - **ADR 0030, not built:** "The release's reads become the union of its controllers' declarations and its other readers"; "A new declaration is behavior and turns on at the finalized cluster version".
  - **ADR 0030 and `docs/design.md`:** "This is a decision not yet built: the first build's controllers run on timers, a 5 s ticker and loops every 2 s and 10 s" becomes: built for the four workload controllers; the four loops follow in slice 5; the sessions controller and the assignment sets are not on it. The design sketch's "First-build limit: the controllers poll" is rewritten to match.
  - **ADR 0030, "Path from the first build":** replaced as the section above says.

### Slice 3: why a controller has not acted

- **Built:** `explain --id` gains a section, "controllers". For each controller that acts on the object's kind, in the derived order, it prints:
  - **from the store:** the controller's last decision about the object, with its cause;
  - **evaluated now:** the controller's function run on the object at the read point, not applied. The answer is one of: it would decide, with the reason; nothing to do; waiting, with the declared read or the due time it waits on, the time, and why. For a step outside the store it names the step and takes none;
  - **from the runtime's memory, and marked as such:** a pending trigger, a failed last invocation with its error, a decision held by damping.

  The section names the read point. An object with nothing pending, and every controller at "nothing to do" or waiting on a future due time, is printed as at rest.
- **Why evaluated, not remembered:** ADR 0030 keeps the last invocation in memory. A controller that has written nothing has left nothing in the store to read back, and memory is empty after a restart. Evaluating the function gives the same answer before and after a restart, and it is the answer that the run's feature table asks for in row F4 and in feature 2: from the store, for a controller that has not acted.
- **Left out:** a history of invocations; a query over many objects ("everything waiting on this node"), beyond `nextgen waits`; the same answer across tenants a token cannot read.
- **Files in `internal/controllers`:** each controller's waits get their reasons (begun in slice 2), and one function that evaluates without applying.
- **Files outside it:** `internal/view/explain.go`, `internal/cli/explain.go`, `internal/api/server.go`, `wire.go`.
- **Seed and code changes:** none.
- **Done when (`controllers.sh` step 3):**
  1. **No node.** A workload is applied with no node enrolled. `explain --id` prints: instances, waiting for a node with a session that offers its isolation class; diagnoses, nothing to do, no instance; outcomes, waiting until the progress deadline, with the time; retirement, nothing to do, the workload is live.
  2. **A backoff.** A workload that exits on start: instances, waiting until `instance.due_ms`, with the time and the number of failures in a row.
  3. **A held retirement.** Slice 1's `db` and `pg`, with the node stopped: for `db`, retirement waits on `workload pg <identity> (retiring)`; for `pg`, retirement waits on `instance pg/0`, and instances waits for the node to report the stop.
  4. **After a restart.** The server is killed with `kill -9` and started. Each of the three answers is the same but for the read point.
  5. **At rest.** A converged workload prints as at rest, and each controller's last decision with its cause.
  6. **A failed invocation.** With the fault hook's undeclared read, explain shows the instances controller as failed, with the code, marked as from this run's memory.
  7. Stage 2's step 7 and stage 4's last step, which read explain, pass unchanged.
- **The invariant these steps prove:** for any object, and any controller that acts on its kind, the system can say whether that controller would decide, has nothing to do, or is waiting, and on which declared read or which time. The answer is computed from the store at a stated index and the current reports, needs no record of past invocations, and is the same after a restart of the control plane.
- **Existing script steps that change:** none. The new section follows the lines explain prints today.
- **What could go wrong:** a controller's function still acts inside itself, so evaluating it takes a step outside the store. Decision 6's shape must hold for all four before this slice starts; the timed loops join in slice 5.
- **Fallback:** print only what the store and memory hold, as the ADR words it. The answer for a controller that has not acted is then empty after a restart until the start scan reaches the object, and the feature table's sentence is narrowed.
- **What this means for the ADRs:**
  - **ADR 0030, changed:** "The last invocation is kept in memory per controller and object, and a start invokes every controller anyway" becomes: explain evaluates each controller's function at the read point without applying it; only a pending trigger, a failure and a damped decision come from memory, and are marked.
  - **ADR 0030, added to the decision:** a controller is a function from an object's state to a decision, nothing, or a wait that names what ends it (decision 6).
  - **ADR 0030, tested:** "A controller that is waiting names the declared read or the due time it waits on"; "An object is quiescent when no controller has an invocation pending or running for it".

### Slice 4: the damping rule

- **The loop it guards against.** A controller writes a decision. The decision changes something the controller reads, and invokes it again. Registration cannot refuse it, for three reasons: a read of the controller's own rows is not an edge; a path can lead from one object to another and back, as two workloads that call each other do through their diagnoses; and a loop can pass through a node or an outside system. Without a bound, such a loop writes to the log as fast as the store commits.
- **The rule proposed.** Each controller has a decision budget for each object: B decisions in hand, and one more every R of running time. The runtime counts the controller's decisions about the object from the store. An invocation always runs, because reading is free. If it returns a decision and the budget is empty, the decision is not proposed. The runtime sets a due time at the moment the budget next holds one, and invokes the controller again then, from current state.
- **Numbers.** B is 20 and R is 30 s, for every controller, declared in its declaration. So one controller writes at most 20 + T/30 s decisions about one object in T seconds: 140 in a first hour, 120 in any later hour.
- **What is recorded.** Nothing is written to damp. The count is over stored decisions, and the due time follows from their entries' running times, so a restart neither forgets the hold nor gives a new burst. `status` counts the objects held, per controller. `explain` prints the hold, its end and the reason of the decision held. The server's log has one line with a code when a hold begins.
- **Limits and costs:**
  - It bounds a loop and does not find its cause. A person learns of it from `status` and `explain`. No diagnosis is opened: the fault is the control plane's, and the object's tenant cannot fix it.
  - A burst the system meant is delayed too. Twenty-one revisions of one workload inside ten minutes need twenty-one restart decisions, and the last waits up to 30 s. Because the held decision is made from current state, the ones between are skipped, not queued.
  - The bound is per object. A controller that loops on 5,000 objects still writes up to two entries a minute for each, 167 a second. The bound across objects is the tenant's share of decisions (see below), which track B builds.
  - The numbers are a first guess. A restart loop with the first build's backoff makes about 14 decisions in ten minutes, and the diagnosis bucket allows 12, so 20 + T/30 s is above both. Nothing was measured.
  - The diagnosis bucket of ADR 0028 stays as it is. It shapes what a flapping workload's diagnosis says; this rule only stops a runaway.
- **Options weighed:**
  - **Detect a flip**, a decision that restores what the same controller's last one replaced, and refuse it at once. Exact for one kind of loop, blind to a loop through a node or an outside system.
  - **A budget per controller**, not per object. One looping object would then hold up every other object's decisions.
  - **Open a diagnosis** when a hold begins. It adds a write to stop writes, and needs a code declared on every kind.
- **Left out:** a bound per tenant; a flip detector; tuning from measurements.
- **Files in `internal/controllers`:** the runtime, and each declaration's budget.
- **Files outside it:** `internal/store/view.go` (a count of decisions by controller and target since an index), `internal/view/explain.go`, `cmd/nextgen/server.go` (the figure).
- **Seed and code changes:** the `controller` kind's budget fields. They can land with slice 2 and be enforced here. One code.
- **Done when (`controllers.sh` step 4),** at `--time-scale 10`:
  1. The fault hook makes the instances controller write a decision about one workload, `loop`, that invokes it again each time. After 10 s the store holds at most 20 + 10 s / R of its decisions about `loop`, with R as scaled.
  2. `status` counts one object held. `explain --id` of `loop` prints the hold, its end, and the reason of the decision held. The log has the code once.
  3. Another workload is changed during the loop. Its restart decision comes, and the script prints the time from its apply to its convergence, before the loop and during it.
  4. The server is killed with `kill -9` and started. No burst follows: over the next 5 s the count grows by no more than 5 s / R.
  5. The hook is turned off by a restart without it. The held decision is made once from current state, and `explain` prints `loop` as at rest.
- **The invariants these steps prove:**
  - The number of decisions one controller writes about one object in any T seconds is at most B + T/R, whatever invokes it.
  - A held decision is not lost and not queued: when the budget allows, the controller decides once from current state.
  - The hold is computed from stored decisions. A restart neither forgets it nor grants a new burst.
  - One object's loop does not stop another object's decisions.
- **Existing script steps that change:** none.
- **What could go wrong:** a scenario in stage 2 writes more than 20 decisions about one workload from one controller inside its scaled window, and is damped. The verifier's flapping workloads are the likely ones. If so, the numbers move; no check does.
- **Fallback:** keep the count and the figure, and do not hold. The rule is then measured and not enforced.
- **What this means for the ADRs:**
  - **ADR 0030, added:** a bullet for the rule, after the order. "A controller that reads its own decisions is not an edge" gains: so a loop through a controller's own rows, through another object or through the outside world is not refused at registration, and is bounded by a decision budget per controller and object.
  - **ADR 0030, added to Considered Options:** the three options above.
  - **ADR 0003, changed:** "How much each controller damps is part of its kind" becomes: part of its declaration, as a decision budget per object; a controller's own hysteresis, such as the diagnosis bucket, sits inside it.
  - **`CONTEXT.md`:** "Controller declaration" gains the decision budget.

### Slice 5: the four timed loops as step records

- **Built.** Each loop becomes a declared controller on the runtime, written as decision 6's function. Its waits and what it knows move from memory into a decision. The eight rules of `long-jobs.md`, section 5, are applied to each. In the order built:

  | | Secrets | Sign-in | DNS records | Certificates |
  |---|---|---|---|---|
  | Acts on | a secret | an identity provider; a route, for R0212 | a domain | a domain |
  | The target (rule 1) | the provider holds every version the store names | the recorded description and keys are what the issuer serves; the sign-in key has one version per rotation | every wanted host has its address record, and no other record of this cluster's is in the zone | a certificate for the domain's names, from its directory, not yet due for renewal |
  | The record | none: an open R0501 is all there is to know | `provider_metadata`, one per provider | a new kind, `domain_records`, one per domain, and a `dns_record` per host (rule 7) | `certificate`, one per domain |
  | Recorded because it cannot be observed afterwards (rule 2) | nothing | the last error and the failures in a row | which DNS set-up passed its self-check; the last error and the failures in a row | the order's address at the authority; which key version the order's request used; which DNS set-up passed its self-check; the last error and the failures in a row |
  | Read again, never recorded | what the provider holds | what the issuer serves | what the zone holds | the order's state and its challenges at the authority; what the zone holds |
  | Named before the step (rule 3) | nothing to name | nothing: a read | the `dns_record` row is decided before the record is written, as today | the key is written as the secret's next version, and that version recorded, before the order is placed. The authority takes no name for a new order, so its address is recorded after the call |
  | No failed state (rule 4) | R0501 stays open until the value is held | the last decision is kept and the check is tried again | nothing is written or removed until the self-check passes, and it is tried again | an order the authority refuses is dropped and another is placed after the backoff. An answer the authority gives as permanent ends the attempts until the domain changes |
  | What ends each wait (rule 5) | a change to the secret; the provider's check period | a change to the provider; the next refresh or the backoff, as `due_ms` | a change to a route, a gateway or the domain; the zone's check period; the backoff, as `due_ms` | a change to the domain or its credential; `renew_at`, on wall time; the backoff or the next look at an order in flight, as `due_ms` |

- **Rule 6** holds for all four: the fields are a kind's fields, in the seed, and no order is drained before a restart or an upgrade. **Rule 8:** each record has `waiting_on`, one sentence that says what the job waits for and why, and `last_error`.
- **The fields added.** `certificate`: `order`, `order_key_version`, `checked`, `attempt_rev`, `failures`, `last_error`, `due_ms`, `waiting_on`. `provider_metadata`: `attempt_rev`, `failures`, `last_error`, `due_ms`, `waiting_on`. `domain_records`: `domain`, `checked`, `removing`, `attempt_rev`, `failures`, `last_error`, `due_ms`, `waiting_on`. `attempt_rev` is the revision of the declared object the last error was about: a change to that object ends the backoff at once, as today.
- **A certificate order becomes several invocations,** each taking one step from what the store and the authority show: self-check the DNS set-up; write the key's next version and record it; place the order and record its address; present each challenge and look again after a declared period; tell the authority; finalize; fetch the chain and record the certificate; clear the challenge records. Between steps nothing is held in memory. Today one library call does all of it and blocks for up to five minutes.
- **The window rule 3 asks to be stated.** A control plane that stops after the authority answers a new order and before the order's address is recorded places a second order at its next invocation. The first is left at the authority, and costs one order against its rate limit. The certificate kind's comment in the seed says so.
- **A record exists before there is anything to serve.** A `certificate` with no chain and a `provider_metadata` with no issuer are step records for a first attempt. What a node is sent must skip both.
- **Outside checks on a declared period** (decision 7, form 3): a kept record at the zone, every 2 minutes; the secret provider, every 10 minutes; an order in flight, every few seconds. A check that finds nothing writes nothing.
- **A held control plane** (one restored from a backup) returns a wait from each of these controllers, "until a person says this control plane is the live one". The lift invokes them as a feed reset does.
- **The server's log lines stay** as they read today, where a script reads them: the hold logged once per controller, "next attempt in", "next check in", and the self-check lines.
- **Left out:**
  - A parent's limit on how many records proceed at once. A domain's records are written one after another, as today.
  - Reading an issuer's renewal information again during a certificate's life. It is read once, at issue, as today.
  - A hosted DNS provider, AAAA beyond what `cp-shown.sh` shows, and a per-host split of the records controller: one invocation for a domain still reads every route under it.
  - `cp-scale.sh`, which is outside the gate and reads "a pass took" lines that no longer exist. It needs rewriting to read the figures at rest.
- **Files in `internal/controllers`:** `secrets.go`, `signin.go`, `signin_fetch.go`, `records.go`, `certificates.go`, and `controllers.go` (the four `go run…` lines and the records change count go).
- **Files outside it:**
  - `internal/kinds/seed.go`;
  - `internal/admission/decide.go` (`targetField` and the display note for `domain_records`), `holds.go`;
  - `internal/view/read.go`, `signin.go` (a record with nothing to serve; the new fields' display);
  - `internal/session/signin.go`, `serve.go` (what a node is sent skips such a record);
  - `internal/secrets` (a check of one secret's versions against the provider);
  - `internal/dnswrite` (a look at the authoritative servers that returns at once, beside the one that waits);
  - `internal/restore` (the lift as a trigger);
  - `internal/crashpoint` (a point between the issue and its record);
  - `cmd/nextgen/server.go` (the loops' options; test settings for the periods);
  - `scripts/controllers.sh`, `scripts/cp-shown.sh` (one printed sentence).
- **Seed and code changes:** the fields above, the new decision kind `domain_records`, and the four controllers' declarations filled in. No new code. No change to the node protocol.
- **Done when (`controllers.sh` step 5).** Parts 1 and 2 run on the laptop; parts 3 to 6 need the test bed.
  1. **Secrets.** A version's value is removed from the provider by hand. R0501 opens at the next check, with the check period shortened by a test setting, and its cause is that due time. Between checks no secret is read: the figure is flat. `secret set` ends R0501 at once, and its cause is the change.
  2. **Sign-in.** With the test provider down, R0601 opens. `get provider_metadata` shows the failures in a row, the last error, the due time and `waiting_on`. The server is killed with `kill -9` during the backoff and started. The next check comes at the stored due time, not at once, and the failures in a row go on from where they were. With the provider up again, the description is recorded, R0601 ends and the failures read 0. Raising `key_rotations` writes one new key version, and the cause is that change.
  3. **A certificate, in steps.** During an order `get certificate` shows the order's address and `waiting_on`. Each decision of the order has its own cause. `nextgen waits` shows the next look at the order.
  4. **A restart between the issue and its record.** A crash point stops the server after the authority has issued and before the certificate is recorded. After a start the certificate is recorded from the order at its recorded address. The test authority's log shows one order. The gateway serves the chain with the key of the recorded version.
  5. **DNS records.** `get domain_records` shows the set-up that passed its self-check. A record removed at the zone by hand is written again at the next check, and the cause is that due time. A write the zone refuses leaves failures, a last error and a due time that a restart keeps, as in part 2.
  6. **A domain's retirement.** `delete domain` leaves the domain retiring, with its reference to its credential kept, until its records are gone from the zone and its certificate is ended. Then it reads retired and the delete's outcome converges.
  7. `nextgen audit` exits 0. `cp-shown.sh` and `sign-in-cp.sh` pass.
- **The invariants these steps prove:**
  - A job with steps outside the store holds what it wants and what it knows in one stored record, and each invocation takes one step that follows from that record and from what the outside system shows now.
  - Whatever such a job waits for, a failed call's backoff included, is a time that can be computed from the store. A restart of the control plane neither loses the wait nor shortens it, and does not reset the count of failures.
  - A restart between an outside system's answer and its record repeats no step whose handle was recorded. Where the outside system takes no name, the window in which a step can be repeated is stated.
  - A transient error never ends a job. It leaves the last error and the next due time.
  - An outside system with no change feed is checked on a declared period, and a check that finds nothing writes nothing.
  - A record says what the job is waiting on and why.
- **Existing script steps that change:** `cp-shown.sh` step 4's printed sentence (see "Existing checks that change", item 5). No check changes.
- **What could go wrong:**
  - **The acmez library's lower-level client** does not give each step as a call of its own, or the test authority answers a second new order differently from the first. The implementer reads the library's current documentation first. See the fallback.
  - **Each failure now writes a decision.** A script that counts decisions, or compares the last index, around a failing outside call sees one more entry per failure. `cp-shown.sh` step 9 checks that a held control plane writes none, and it must still write none.
  - **A check period is missed.** A record that is gone from the zone is never written again, and nothing shows it. Part 5 is the check, and the audit scan does not cover it: the scan finds a missed trigger in the store, not in a zone.
  - A key version is written for an order that then fails. The secret gains a version that nothing names.
  - The timings the two test-bed scripts wait for (10 s to 200 s) were set against a 2 s pass. An order in flight looked at every few seconds should fit; the scaled check periods must be set so the rest do.
- **Fallback for certificates:** keep the one library call as one step. Before it, record that an attempt began, and write the key's version. A restart during the call drops that order and places another. "A certificate issued and not yet recorded is found by its order's recorded handle" is then not shown, and the window is the whole order, minutes long. The backoff, the self-check and the renewal still move into the record.
- **What this means for the ADRs:**
  - **ADR 0030, tested:** "records the job as one decision that holds what is wanted and what is known"; "The record keeps only what cannot be observed afterwards"; "its handle is recorded after the call and an earlier attempt is looked for before the step is repeated; the kind's documentation states that window"; "An unfinished job has no failed state: it carries its last error and its next due time"; "Every wait has a due time or a declared read that ends it"; "A certificate issued and not yet recorded is found by its order's recorded handle, so a restart no longer loses it".
  - **ADR 0030, still short:** "A job over many objects is a parent that holds the target and how many may proceed at once, and a record per object." A domain's records have the parent and the record per host; nothing limits how many proceed at once.
  - **ADR 0030, added:** a certificate's key is named and kept before its order, by the rule for a step that takes a name; the cost is a key version left unused when an order fails.
  - **ADR 0030, Consequences:** "A controller that retries an outside system often writes a decision each time it backs off" gains: and a periodic check that finds nothing writes none, because its due time follows from the record's last entry.
  - **`docs/design.md`, Build path:** "Limit: a pass reads the store only when its watch counts a change, so a stalled watch would leave it acting on an old reading with no bound" goes, with the pass. The pass times it gives become figures from before this piece.
  - **`docs/design.md`, Controllers:** "First-build limit: the controllers poll" shrinks to the sessions controller and the assignment sets.

## Codes asked for

Proposed numbers; the supervisor allocates. Family C is new, for the controller runtime. If a new family is not wanted, the next free numbers in E serve.

| Code | Slice | Meaning |
|---|---|---|
| D0107 | 1 | A tombstone is refused: something still holds the target. It names what. |
| P0801 | 2 | A controller declaration closes a cycle. It names every edge. |
| P0802 | 2 | A controller declaration names a kind, field, path, due field or diagnosis that does not exist. |
| P0803 | 2 | A controller declaration from anyone but the release: extensions are not built. |
| D0108 | 2 | A decision writes a row of a kind its controller did not declare. |
| D0109 | 2 | A decision from a declared controller has no cause, or one that cannot be: a read index above the store's, a declaration revision that is not current. |
| C0101 | 2 | A controller read a kind or field it did not declare. The invocation fails. |
| C0102 | 2 | The audit scan made a decision: a trigger was missed. |
| C0103 | 4 | A controller's decisions about one object passed its budget. The next is held until a stated time. |

R0303 leaves the seed in slice 1. Its number is not used again. The applier gains one verdict, for a tombstone of an object a reference still resolves to; a verdict is not a diagnosis code.

## Seed and store changes by slice

| Slice | Seed | Store layout and entry |
|---|---|---|
| 1 | The volume kind loses R0303. `volume_node` gains `state` (`fixed`, `aside`, `lost`; default `fixed`). | A tombstone entry empties the object's reference sets. One new verdict. A changeset's entry may carry a tombstone row. |
| 2 | A new declared kind, `controller`, and one object per controller, written with the seed. `instance` gains `due_ms`. The seed's hash covers the declarations. | `entry.Decision` gains the trigger, the index read at and the declaration's revision, all optional; the format stays 2. `store_decisions` gains a column for each, and an index by controller and target. |
| 3 | None. | None. |
| 4 | The `controller` kind's budget fields, if they did not land with slice 2. | None. |
| 5 | `certificate` gains eight fields and `provider_metadata` five. A new decision kind, `domain_records`. The four controllers' declarations are filled in. | None. |

No slice changes the node protocol, so the protocol pin does not move. `release.Version` becomes 4 with slice 1.

## Files outside `internal/controllers`

Track B works mostly in `cmd/nextgen` and a new evaluator package, then in `internal/admission` and `internal/fairq` for write budgets. Where the two tracks meet:

| File | Slices | What this piece changes there | Likely to meet track B |
|---|---|---|---|
| `internal/admission/evaluate.go` | 1, 2 | a `retire` row keeps its references; retiring referrers; a delete retired in its own entry; the outcome's first state; one call to the declaration check | low: B's budget belongs in `admit.go` |
| `internal/admission/decide.go` | 1, 2, 5 | the tombstone check; declared writes; the cause; `targetField` | medium, if B charges decisions inside `Decide` |
| `internal/admission/volumes.go` | 1 | R0303 and `retiringSince` go | none |
| `internal/admission/holds.go`, `controllers.go` | 1, 2 | new files | none |
| `internal/admission/types.go` | 1 | the plan's "waits for" lines | low |
| `internal/admission/admit.go`, `internal/fairq` | none | not touched | B's |
| `internal/entry/entry.go` | 1, 2 | the decision's cause | low |
| `internal/kinds/seed.go` | 1, 2, 4, 5 | as the table above | medium: B generates types from the seed's kinds, and sees a new kind and new fields |
| `internal/kinds/reads.go` | 2 | a start-up check | none |
| `internal/kinds/kindkind.go` | none | not touched (decision 3) | B's types read it |
| `internal/store/apply.go`, `store.go`, `schema.go`, `view.go` | 1, 2, 4 | tombstones and references; decision columns; reads by controller and target | none |
| `internal/store/conformance/conformance.go` | 1, 2 | the `retirement` check; the cause in the digest | none |
| `internal/evidence`, `internal/session` | 2, 5 | changes of state as triggers; what a node is sent | none |
| `internal/view/read.go`, `explain.go`, `workload.go`, `signin.go` | 1, 3, 5 | the volume's state for a node; the controllers section; records with nothing to serve | none |
| `internal/api/server.go`, `wire.go`, `history.go` | 1, 2, 3 | new routes for controllers, audit and waits; the cause; held-by lines | medium: B adds its own routes and wire types |
| `internal/cli/cli.go`, `write.go`, `explain.go` | 1, 2, 3 | three commands; the plan's "waits for" lines; the explain section | high: B changes how `plan` and `apply` read a source |
| `cmd/nextgen/server.go` | 2, 4, 5 | wiring, figures, the hourly scan, the loops' options | high: B works in this folder |
| `internal/secrets`, `internal/dnswrite`, `internal/restore`, `internal/crashpoint`, `internal/timing` | 2, 5 | small additions | none |

To keep the meetings small: the three new client commands go in a file of their own under `internal/cli`, with one line each in the command table; and the server's new wiring goes in a function of its own, called from `server.go`.

## Existing checks that change

1. **`typed-refs.sh`, step 4, sub-step 6:** the actor that enrolment retired reads `retired`, not `retiring`. Why: nothing holds an actor, so its retirement completes in the entry that begins it. The check still shows the actor is not live and its grant is gone.
2. **`typed-refs.sh`, step 4, sub-step 7:** the node object reads `retired` after `node remove`, not `retiring`. Why: the same. The lines the script prints for sub-steps 6 and 7, the line "beside the retiring" after them, and the header comment follow.
3. **`typed-refs.sh`, step 2, sub-step 8:** the expected line "release 3 refuses this store at cluster version 2" names release 4. It follows `release.Version`, in the supervisor's commit that raises it.
4. **`stage2.sh`, step 8:** the overlay that builds release 5 matches `const Version = 3`, and three lines expect "release 3". All four name release 4. The same commit.
5. **`cp-shown.sh`, step 4:** the printed sentence ends "with nothing changed in the store". After slice 5 a failure's backoff is in the store, so it ends "with no change by a person". No check in the step changes.

Added, and changing nothing: the audit before a server stops, in the `stop` helper of `stage2.sh` and `typed-refs.sh` and on a line of its own in `stage4.sh` (slice 2), then in the `stop` helper of `cp-shown.sh` and on a line of its own in `sign-in-cp.sh` (slice 5). A server a step kills on purpose is not audited.

Outside the gate: the verifier's attack `verify/attack/typed-refs-slice3-retiring.sh` expects R0303 and fails by design after slice 1; attack 1 below replaces it. `cp-scale.sh` breaks in slice 5.

## A controller's decisions and a tenant's write budget

[ADR 0003](../../../docs/adr/0003-declared-decisions-and-observed.md) says decisions pass "the same fair write queue and control-plane quota" as changesets. Today a decision waits in the fair queue under the target's tenant and the controller's own actor. Track B decides the budget. This plan's recommendation:

- **Yes: a decision is charged to the tenant of the object it is about.** A tenant's writes cause decisions: a workload that is deleted and made again costs placements, outcomes, stops and a tombstone. If those were free, a tenant would multiply its writes through the controllers. Charging them also puts a bound across objects on a controller that loops, which the damping rule alone does not give.
- **But from a share of their own.** A tenant's people and sources must not be able to spend what the controllers need, and the reverse. If one share served both, a tenant that spent it on applies would leave its instances' ends unrecorded and its retirements unfinished, and the view would say less than the nodes had reported.
- **A decision over its share waits; it is never dropped.** Admission answers as it does for Q0101 today, with a time to try again, so `internal/decider` needs no change, and the runtime shows the wait in explain with its time.
- **Cost:** two numbers per tenant where one would do. A tenant whose decision share is spent converges late, and its teardown is late with it.

Where the code meets: this piece changes what a decision carries and what admission checks about it, in `decide.go`. The budget belongs where a turn is taken, in `admit.go` and `internal/fairq`. The damping rule sits in the runtime, before a decision is proposed, and shares no code with either.

## What the scheduler will need from this piece

The scheduler is planned next, by its own planner. From this piece it will need:

- **A wait that many objects share.** "No node fits" is a wait on a condition, not on a row. The runtime wakes the objects waiting on a condition when a report changes it. The scheduler will want that keyed more finely than "a node's session opened", such as by capacity freed, so that one node's change does not invoke every unplaced workload.
- **An answer to conflicts between objects.** Invocations for different objects run in parallel, and two placements can be decided from the same free capacity. Either admission checks capacity in commit order, as it checks a placement generation today, or the scheduler's declaration asks for one invocation at a time. The runtime does not offer the second yet.
- **Throughput.** Each controller has four workers, the fair queue's limit on turns waiting for one actor. Placements a second are bounded by that and by one store read per invocation. The scheduler's demonstration reports the rate, so its plan must say what it changes here.
- **An index rebuilt at start.** The start trigger invokes the scheduler for every instance once. A packed placement index in memory is rebuilt then; the runtime needs a hook that runs before the first invocation.
- **Whether an invocation may name a set.** The ADR says one object. A gang is placed whole or not at all.
- **References from decisions to nodes.** Once a placement refers to its node, slice 1's holds table gains a row, and a node's retirement waits until its instances have moved. The table and the retirement controller are ready for that row.
- **The decision budget.** Placing an instance again after each of many node losses draws on it; the scheduler's plan checks its numbers against a drain.
- **More than one instance of a workload.** The retirement, the outcomes controller and explain read "the workload's instance" in places. The holds rule already reads every instance.

## What an independent verifier should attack

About an hour each. Each names the command that shows a defect.

1. **A volume set aside under a running instance.** Delete a workload and its volume in every order and grouping, with the node stopped, restarted, and removed. The node's log never shows the volume set aside before the instance stopped. Then the same after a migration rewrites the retiring workload.
2. **Stuck retirements.** For each kind that can be deleted, find a state from which it never reads `retired`: an open diagnosis nothing ends, a `dns_record` whose domain's credential is gone, a certificate that cannot be ended.
3. **A tombstone that should have been refused.** Race a tombstone with a new reference, a new instance, and a put under the retiring object's name. `debug conformance` and a read of `store_refs` show any reference left on a retired object.
4. **Missed triggers.** Run stage 2's scenarios, then `nextgen audit` at each stop. Then: 1,000 changes to one workload; a subscriber more than 1,024 entries behind; a log compacted past the runtime's last index; a restore.
5. **A wait with no end.** For each controller, list its waits from `nextgen waits` and from explain, and find one that names neither a declared read nor a time.
6. **A cycle that registers.** Declarations that form a cycle through three controllers, through a read marked as the controller's own that is not, and through two kinds.
7. **A read that is not declared but works.** A by-name read of a decision kind's field, a read through `ByIndex` or `Belonging`, a read of history.
8. **The cause.** A decision whose read index is below the change that invoked it; a replayed request with another cause; a cause after a restore.
9. **Damping.** A loop through two objects; a loop through a node's reports; a loop that alternates two controllers. Each stays under its bound. A restart in the middle grants no burst.
10. **Step records under a crash.** `kill -9` at each step of an order, of a record's write and of a provider's read. No second order where a handle was recorded, no record the store has no row for, no backoff lost or restarted, no key the recorded version does not match.
11. **Explain after a restart.** Each answer of slice 3 before and after `kill -9`, and on a restored control plane that is still held.
12. **A held control plane.** Nothing outside the machine is written, and no failure is counted, while it is held; the lift starts each job with no restart.

## Limits left short of the design

- **Controllers are Go in the binary.** Extensions as sandboxed WASM modules are not built, and nothing registers a declaration but the release.
- **Two parts of the control plane still run on time.** `controller:sessions` decides from inside each node's session, and each session rebuilds its assignment set on a ticker every keepalive, one store read per node each time.
- **The holds table is code**, not part of a kind (decision 3).
- **A node's retirement does not wait for its instances**, and decisions name nodes as text.
- **A route's and a gateway's retirement do not wait for the zone or the node.**
- **A deletion's plan does not list what the retirement will tear down.**
- **No command abandons a teardown.**
- **The release's reads are not derived from the declarations.**
- **A declaration takes effect at start,** not at the finalized cluster version. There is one member and a fresh store.
- **A wait computed from a report is in memory** (decision 7, form 4).
- **The damping rule's numbers are not measured,** and there is no bound across objects until track B's budget.
- **A domain's records proceed one at a time,** and one invocation for a domain reads every route under it.
- **Fresh store only.** Release 4 refuses a release 3 store.
- **Nothing was measured at 5,000 or 20,000 tenants.** ADR 0030's list of what must be measured stands, but for one small figure at rest.

## Not determined

- Whether any step of stages 1 to 4 reads a deleted object of a commit-converging kind and expects `retiring`, beyond the two checks listed. The scripts were searched, not run against the change.
- Whether stage 2's step 7 ever has its silent node away for longer than the scaled progress deadline. If it does, the delete's outcome there fails under decision 4 where today it stays progressing.
- Whether `secret destroy` refuses a version that a retiring domain's credential still needs. By reading `admission/secrets.go`, a retiring workload's version is protected; a domain's was not read.
- Whether the acmez library's lower-level client gives each step of an order as its own call, and what the test authority answers to a second new order for the same names. Neither was looked up; nothing was sent to an outside service for this plan.
- Whether the test authority can be made to refuse an order for good, so that a permanent answer can be shown. If not, that half of rule 4 is built and not shown.
- How the two test-bed scripts shorten the certificates and records backoff today, where `cp-shown.sh` step 4 recovers within its waits.
- The cost of the start scan and of the hourly audit scan with thousands of objects. Neither was estimated from a run.
- How long a records invocation for one domain takes at 5,000 tenants. The pass it replaces took 336 ms.
- Whether the scheduler wants `controller` declarations to take a third kind of path. Its plan says.

## Assumed, for the owner to overturn

Each is a choice the documents do not decide. Each has what it costs to overturn. Three depart from `docs/origin.md` and are marked.

1. **A delete is accepted while its target's only referrers are retiring** (decision 1). ADR 0008 recommends it and leaves it open. To overturn: one refusal in `evaluate.go`, sub-steps 3 and 7 of step 1 rewritten, and a second changeset that must be retried.
2. **A retirement that nothing holds completes in the delete's own entry** (decision 2). To overturn: every delete gains a second entry, and the scripts that compare the last index around a delete gain a wait.
3. **A delete's outcome converges at the tombstone and fails at the progress deadline** (decision 4). To overturn: one branch in admission and one in the outcomes controller; a delete of a commit-converging kind reads converged at once again, whatever is still held.
4. **The holds table is in the release's code, and `volume_node` records a node's report as a state** (decision 3). To overturn toward the design: a change to the kind that describes kinds, under track B's generated types.
5. **Declarations are objects of a seed kind, and a person's is checked and then refused** (decision 5). To overturn: the kind goes, the cycle refusal becomes a start-up check, and a decision's declaration revision becomes the release number.
6. **A controller is a function to a decision, nothing or a wait, and explain evaluates it without applying it** (decision 6, slice 3). This goes beyond ADR 0030, which keeps the last invocation in memory. To overturn: slice 3 prints only what is stored and remembered, and says nothing for a controller that has not acted until the start scan reaches the object.
7. **A due time has four forms** (decision 7), one of them in memory with the report it comes from, and one that writes nothing for a quiet periodic check. To overturn the last: each check writes its time, one decision per object per period.
8. **A report is recorded as a decision's cause** (decision 8). To overturn: such a decision records the change trigger with no row.
9. **The audit runs before a server stops in five existing scripts** (decision 9). To overturn: it runs at the end of `controllers.sh` only, and a missed trigger in an older scenario goes unseen.
10. **The damping rule: 20 decisions per controller and object, one more every 30 s, computed from stored decisions, no diagnosis, no exemption** (slice 4). The design has no rule. To overturn: the numbers are two fields; a different rule replaces one function in the runtime and step 4.
11. **A controller's decisions are charged to the target's tenant, from a share of their own.** Track B's plan decides; this is the recommendation given to it. To overturn: nothing in this piece changes.
12. **Step-record fields, a certificate's key written before its order, a kind `domain_records`, and a secrets check every 10 minutes where it was every 10 s** (decision 12). To overturn the key: it is written after the issue, as today, and a restart between issue and record loses the certificate. To overturn the period: one number, at the cost of a pass over every secret that often.
13. **No workflow engine; step records.** **Departs from the origin**, which runs controllers "on a durable workflow engine (Temporal-style)". The owner has agreed ("yes to step records"), and ADR 0030 gives the reasons. To overturn: slice 5 is rebuilt on an engine, with the costs `long-jobs.md` lists.
14. **Controllers are Go inside the binary; no WASM module is built or sandboxed.** **Departs from the origin**, whose controllers are "sandboxed modules inside the control plane", "WASM plugins". It is the first build's standing limit, and where tenant code runs is still open. So row F4 of the run's feature table can be shown for declared reads and writes, triggers and "why", and stays narrowed for "an extension does the same as a sandboxed WASM module".
15. **The runtime orders and invokes the controllers from one place.** **Departs from the origin** only in emphasis: the origin replaces "hand-rolled reconcile loops", and does not ask for an order. ADR 0030 decided the order. Noted because the evidence against it, in the ADR, is from the builders of Kubernetes.
16. **`controller:sessions` and the assignment sets stay as they are.** So "nothing polls" is true of `internal/controllers`, not of the whole control plane. To overturn: a sixth slice in `internal/session`, which the scheduler's piece may want anyway.
17. **Release 4 on a fresh store, and the trial machine's store rebuilt once after the last slice** (decision 13). To overturn: a release migration of seed kinds, which stage 3 left out.
18. **`kinds.ReleaseReads` stays as written.** To overturn: the list is derived from the declarations, and the reader named in a P0501 refusal changes, with the script lines that expect it.
19. **A new code family, C, and one test hook with four faults.** To overturn: numbers in E, and four hooks.
20. **The four workload controllers move in one slice, in a fixed order, and the ticker goes with the last.** To overturn: two slices, with the ticker kept between them for the controllers not yet moved.

## Build log: slice 1

### What was built

- **The store** (`internal/store/apply.go`, `view.go`):
  - A `retire` row writes no reference set. The object's references stay as they were.
  - At the end of an entry, for each `tombstone` row, the applier removes every reference the object held and writes a reference history row for each. Then it fails the entry if a dependency reference still resolves to the object. The failure has a verdict of its own, `held`, which `status` lists as `failed_held`.
  - Both steps come after every row, reference set and resolve of the entry. So one entry may retire a referrer and its target in either row order.
  - `View.Retiring()` lists every retiring object of every declared kind.
- **The entry** (`internal/entry`): a changeset's entry may carry a `tombstone` row after an object's `retire` row. `Canonical` leaves tombstone rows out, as it leaves outcomes out.
- **Admission** (`internal/admission`):
  - `holds.go`: the holds table of decision 3 and `Holds(v, id)`, which lists the referrers and the decisions that hold an object, each as a line for a person.
  - `evaluate.go`: a retiring referrer no longer refuses a delete. The plan and the result carry one line per referrer the delete waits for (`Plan.Waits`, `Result.Waits`). A delete of an object nothing holds gets a tombstone row in its own entry and prints as `retired`. Its outcome is opened `converged`; a held delete's is opened `progressing`, for every kind. A referrer deleted in the same changeset holds its target exactly when it is held itself. A retiring object's unresolved reference is not resolved by a later create.
  - `decide.go`: a tombstone is refused D0107 while anything holds its object, naming what does. A `volume_node` row's note shows its state.
  - `volumes.go`: R0303 and the lookup of a retiring workload's past references are gone. R0302 reads a retiring workload's kept references.
  - `migrate.go`: a migration that drops a reference field clears it on a retiring object too.
- **The seed** (`internal/kinds`): the volume kind loses R0303. `volume_node` gains `state`, an enum of `fixed`, `aside` and `lost`, default `fixed`. `release.Version` is 4, with a new pin.
- **The controllers** (`internal/controllers`):
  - `controller:retirement` writes the tombstone of any retiring object once `Holds` is empty.
  - `controller:outcomes` converges a delete's outcome at the tombstone for every kind, and fails it at the progress deadline with what holds the object.
  - `controller:instances` writes a deleted volume's `volume_node` state: `aside` once no reference resolves to the volume and its node reports it set aside, `lost` once its node was removed. It also stops, by decision, the instance of a retiring workload whose node was removed.
  - The queues hold every retiring object of a kind other than workload, read at start and from the store's changes. A tombstone queues them again and tells the sessions to resend their sets.
- **The node's set** (`internal/view/read.go`, `NodeVolumes`): a retiring volume is `active` while a dependency reference resolves to it, and `aside` after. Before, it was `aside` from the delete.
- **Reads** (`internal/view/explain.go`, `internal/api`, `internal/cli`): `explain` and `get --id` print a `held by` line for each thing that holds a retiring object. `plan`, `apply` and `delete` print the waits lines.
- **The conformance check** gains an eleventh case, `retirement`.
- `scripts/controllers.sh` step 1 and `examples/controllers/`.

### Differences from the plan, and why

1. **The applier removes a tombstoned object's references and checks its referrers.** The plan has admission write the empty sets in the tombstone's entry. In the applier, every writer of a tombstone gets it right, and the invariant can be checked through the store alone.
2. **`Canonical` leaves tombstone rows out** (`internal/entry/canonical.go`, a file the plan does not list). Whether a delete also retires its object depends on what holds it when it commits. An approval of a delete would otherwise go stale whenever that changed.
3. **Files.** Changed beyond the plan's list: `admission/admit.go` (one line), `admission/refs.go` (a comment), `admission/migrate.go`, `entry/canonical.go`, `api/nodes.go` (the explain handler is there) and `api/wire.go`. Listed and not changed: `store/store.go` (the view's interface is in `view.go`), `api/history.go` (it already lists a retiring object's references) and `view/workload.go`.
4. **A certificate holds its domain while its chain or its names are not empty**, not its chain alone. That is what the certificates loop ends for a deleted domain. With the chain alone, a domain deleted during an order would retire while the loop still had a write to make.
5. **`stage2.sh`, step 8.** The plan's change cannot pass: release 4 is not below cluster version 5 minus one, so a release 4 agent is not refused S0107. The overlay now matches `const Version = 4`, and the fake node names release 3 with its `--release` flag. The three lines that expect "release 3" are unchanged.
6. **`typed-refs.sh`, step 2, sub-step 8,** a change the plan does not list. A cluster at version 2 gives no work to an agent above release 3. The fake node, run against the release 2 server, names release 3 with the same flag.
7. **Sub-step 3, "the fake node was last given `db` as `active`".** A process stopped with SIGSTOP receives nothing, so its log cannot show what it was given. The script checks that no decision and no line of the log sets `db` aside while `pg` is retiring. After the node continues, it checks that the log reads attached, made, set aside, in that order, with one set aside.
8. **Sub-step 1's route** needs a domain that obtains certificates (R0208 otherwise). The example's domain names a DNS server and a certificate directory at loopback addresses nothing listens on.
9. **Sub-step 8** removes the node's token before `node remove`, which A0102 requires.
10. **`get --id` prints the `held by` lines too**, not only `explain`.

### Shortcuts

- **The holds table is the release's code,** as decision 3 says. An extension's decision kind cannot hold an object.
- **The queues still poll.** Every retiring object of any kind is queued with three controllers at every keepalive. Slice 2 replaces this.
- **A failed delete's reason lists at most four holders** and at most 700 bytes of them.
- **`Retiring()` reads one table per kind,** with no index on state. It runs at start and when the feed is opened again.
- **The plan prints nothing for a delete that will retire at once.** Only the result says `retired`.

### Found wrong

- **Plan.** Two checks that follow the release number could not pass as the plan lists them (differences 5 and 6).
- **Code, not fixed.** If the control plane restarts between an object's tombstone and the decision that converges its delete's outcome, the outcome stays `progressing`. At start the controllers read workloads that are not retired and retiring objects, and a retired object is in neither list. This was true of workloads before the slice and is now true of every kind.
- **Code, not fixed.** The real agent sets a volume aside only when it has a volume group. On a node without one, a deleted pinned volume stays retiring until `node remove`. No script in this slice's gate deletes a volume on a real node.
- **Design, for the owner.** A deleted volume whose node is away has no bound on its retirement. Its outcome fails at the progress deadline, and `node remove` completes it. Nothing asks whether a volume the node reports missing still needs setting aside.
- **Design, for the owner.** A `held by` line names a referrer by identity to any token that can read the held object. In the first build a reference crosses tenants only into the root, so the reader of a root object sees the identity of an object in a child tenant, as a P0301 refusal already shows it.

### Pins

- Release 4's seed pin: `sha256:6cb99cbff9fe8ebff1f5e56a42ce2c1db3186245e1b4ff2aa8437b4b0c01fcd1`. The supervisor computes it again after the merge.
- The node protocol and its pin are unchanged.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), one run each unless said:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean.
- `debug seed --check`: `ok sha256:6cb99cbf...`.
- `scripts/controllers.sh`: PASS on its last two runs, one with a prebuilt binary and one with its own build. It prints `PASS 1.1` to `PASS 1.9`. The decisions of sub-step 6, in order: instance `pg/0` stopped, tombstone of `pg`, `volume_node db` aside, tombstone of `db`.
- `scripts/stage1.sh`, `scripts/stage2.sh` and `scripts/stage3.sh`: PASS.
- `scripts/typed-refs.sh`, with a prebuilt release 2 binary: PASS on the second run. The first run failed at step 2, sub-step 8, for the reason in difference 6.
- A store made by a binary built from the base commit (release 3), then started with this build: it exits 1 before serving and writes no entry. It prints "release 4 refuses this store at cluster version 3" and one refused change, `error[P0514] - diagnosis R0303: a release does not remove a diagnosis code`.
- No nested read was reported by any script.
- Not run: `stage4.sh`, `cp-shown.sh`, `sign-in-cp.sh`, and every script that reaches another machine or a container.

### What this means for the ADRs

**[ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md)**

- **Considered options, "Clearing a retiring object's references when its retirement begins, as the first build does."** Change "as the first build does" to "as the first build did before release 4".
- **Consequences, "First-build limits of the reference rule."** Replace the sentences from "Only a workload finishes retiring" to "that complete every kind's retirement (ADR 0030)." with:
  > Every kind finishes retiring. A delete of an object that nothing holds writes its tombstone in the delete's own entry; otherwise `controller:retirement` writes it once nothing holds the object. A retiring object keeps its references until the entry that writes its tombstone, and that entry removes them. The store fails a tombstone of an object that a dependency reference still resolves to. What holds a retiring object is a dependency reference from any object, live or retiring, and a decision that belongs to it and is in a holding state. The holding states are a table in the release's code, so a decision kind an extension declares cannot hold an object yet.
- **Open, "What a delete sees while its target's only referrers are retiring."** Move it to the decision, as:
  > A delete whose target's only referrers are retiring is accepted. It commits a retirement that completes after theirs. Its plan and its result name each retiring referrer by identity and state, with the field: `db waits for workload pg <identity> (retiring), through mounts[0].volume`. A live referrer still refuses the delete.
- **Decision, "Deletion is a retirement with an outcome."** Add:
  > The outcome converges when the tombstone is written. It fails at the progress deadline, copying what still holds the object. The retirement is not given up: the object retires when nothing holds it, and the failed outcome stays failed. Cost: a delete of an object whose node is away fails, and the object stays retiring until the node returns or is removed.
- **Consequences, a new limit:**
  > A retiring object's unresolved reference never resolves: a later object under the name it waits for is not held by an object on its way out.
- **"An as-of read shows each reference as it was."** Add:
  > A tombstone's entry writes a reference history row for each reference it removes, so an as-of read at any index before the tombstone shows the references the retiring object kept.

**[ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md)**

- **Context, "Four controllers (instances, outcomes, retirement, diagnoses) are work queues of workloads".** Add: "and, since release 4, of every retiring object of another kind".
- **Path from the first build, item 1, "Retirement leaves the ticker."** Replace "reads a workload's state and its instances' states" with:
  > reads a retiring object's state, the dependency references that resolve to it, and the states of the decisions that belong to it
- **A new consequence:**
  > A node's report takes part in a retirement only once a controller has written it as a decision. A volume's node record carries a state (fixed, aside, lost) that `controller:instances` writes from the node's report, or from the node's removal, so that `controller:retirement` reads the store alone.

**`docs/design.md`**

- **Identity and references.** Replace "First-build limit: they are cleared when the retirement begins, and a check written for volumes stands in." with:
  > First-build limit: what a decision holds for its object is a table in the release's code, not data the decision's kind declares.
- **The first-build limit "the controllers poll".** After "are work queues of workloads" add "and of every retiring object".

**`CONTEXT.md`**

- **Retirement.** After "Its own references hold until it completes." add:
  > It completes when nothing holds the object: no dependency reference resolves to it, and no decision that belongs to it still holds something. The tombstone is then written, and the object's references go with it.

### The invariants slice 1's steps prove

Each is a sentence about the system, not about this code.

1. A delete of a declared object that nothing holds retires it at once. No controller takes part, and the delete's outcome is converged when it commits.
2. A retiring object keeps every reference it held when its delete committed, to the same targets, until the entry that retires it.
3. No object is retired while a dependency reference resolves to it, whether the referrer is live or retiring.
4. Only a live referrer outside the changeset refuses a delete. A retiring referrer makes the delete wait, and the answer names that referrer by identity and state.
5. A retiring object takes no new referrer, and its name is free. A new object under the name has another identity, and every answer tells the two apart.
6. A node is told to set a volume aside only after every instance that could have it mounted is recorded stopped. This holds whether the workload and the volume are deleted apart or in one changeset, and in either order within it.
7. Why a retirement has not completed can be read from the store alone: each referrer and each decision that holds the object.
8. A delete's outcome converges when the object retires. It fails at the progress deadline, naming what holds the object. A failed outcome never changes, and the retirement still completes.
9. At any index before an object's tombstone, its references read as they were.
10. An entry whose tombstone would leave a dependency reference resolving to a retired object fails as a whole and changes nothing.

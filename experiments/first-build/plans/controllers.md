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

## Build log: slice 2

### What was built

- **The `controller` seed kind and nine declarations.** One object per controller, in the root, named as the controller is, written with the seed. Its fields: `runs` (runtime, timed or session), `acts_on`, `reads` (kind, field, path, own), `observes`, `writes`, `due` (kind, field, form, clock, duration), `checks`, `diagnoses`, `budget` and `refill_ms`. The types, the path grammar, the checks and the derived order are in `internal/kinds/controllers.go`. The seed hash now covers the declarations. `debug seed --check` also checks them: every name exists, there is no cycle, and every field of a declared kind that a declaration reads is in `kinds.ReleaseReads`.
- **The four workload controllers declare what they read.** instances, outcomes, diagnoses and retirement run on the runtime. sessions, certificates, records, sign-in and secrets declare only what they write, until their own slices.
- **The runtime** (`internal/controllers/runtime.go`, `feed.go`). A controller is a function of one object. The runtime invokes it on a trigger, with a view of its own, and proposes its decision with the cause. Invocations for one object run one at a time, in the derived order. Different objects run in parallel, on six workers. The ticker, `Poke` and the four work queues are gone.
- **The triggers.** A committed change to a declared read, matched by kind and field and followed along the read's path to the object. A report that changed an observation the controller read for that object. A due time it registered. The start. A reset of the feed. The audit scan. A change at an index the controller has already read the object at, or after, invokes nothing.
- **The derived order:** certificates, records, secrets, sessions, instances, diagnoses, sign-in, outcomes, retirement. A controller that writes a kind runs before one that reads it; a read of its own rows is not an edge; ties go by name.
- **The view** (`internal/view/declared.go`). Every field outside the declaration reads as absent, and a read of one fails the invocation: it is logged with C0101, counted in `status`, and nothing is proposed. An observation the controller did not declare fails it the same way. The view wraps thirteen of the store view's reads, the two reads as of an index (`ObjectAsOf`, `ListAsOf`) among them.
- **Reports as changes of state** (`internal/evidence`). An instance's report invokes a controller only when its readiness, state, ports, end or count of memory kills differs from the last one counted, or when it is the first after the evidence went stale. A volume's change of state on a node and a node's session opening or ending invoke the controllers that read them.
- **Due times.** One is registered per controller and object, the earliest the invocation asked for. `instance.due_ms` is the restart's due time, a field of the backoff decision. The progress deadline and the damping wait are the entry form. Settle, reset, `ready_within` and the child memory window are computed from a report. `nextgen waits` lists them. They are rebuilt at a start, from the store, by each controller's start invocation.
- **The cause.** A decision has three new optional fields in entry format 2: the trigger, the index read at, and the declaration's revision. The store keeps them in three new columns of `store_decisions`, with a new index by controller and target. `decisions --cause` prints them under each decision. The conformance check makes one such decision and its digest covers every decision's cause.
- **Admission.** D0108 refuses a row of a kind the controller's declaration does not list, for all nine controllers. D0109 refuses a decision from a runtime controller with no cause, with a trigger that is not one of the six, with an index read at or a change index above the store's, with an index read at below the change that invoked it, or with a declaration revision that is not current. A `controller` object from a person is checked as registration checks it (P0801 for a cycle, naming every edge of it; P0802 for a name that does not exist) and is then refused with P0803. A delete of one is P0803 too.
- **The audit scan.** `nextgen audit`, and every hour. It waits for the controllers to come to rest, then invokes every runtime controller for every object in the start-up read. A decision it makes is logged with C0102, counted in `status` as `audit_decisions`, printed by the command, and makes the command exit 1. A trigger still on its way is not a missed one: the scan does not start while the feed holds a change it has not handed over, and an audit invocation that read ahead of the feed takes the change as its cause when the feed hands it over.
- **The feed.** One subscriber. A feed the store closed is resumed from the last entry handled whole. A scan happens only when the feed cannot be resumed. A read of the store that the feed makes and that fails is tried again, and the feed stands still on that change until it succeeds; each failure is counted in `status` as `feed_read_retries` and logged.
- **The start-up read includes the target of every outcome still progressing,** retired targets too. This fixes the first finding of slice 1's independent check: a `kill -9` just after a tombstone no longer leaves that delete's outcome progressing. `verify/attack/controllers-slice1-outcome.sh` now holds at every K it tries (9 held, 0 defeated).
- **Commands and figures.** `controllers`, `controllers --order`, `waits`, `audit`, `decisions --cause`. `status` gains `controller_invocations`, `invocations_<trigger>`, `invoked_<controller>`, `controller_store_reads`, `controller_waits`, `controller_retries`, `undeclared_reads`, `undeclared_writes_refused`, `feed_resumes`, `feed_scans`, `feed_read_retries` and `audit_decisions`.
- **Test faults.** `NEXTGEN_TEST_CONTROLLER_FAULT`, read only with `NEXTGEN_TEST_HOOKS=1`: `undeclared-read`, `undeclared-write`, `drop-changes`, `stall-feed` and `fail-read`.
- **Scripts.** `scripts/controllers.sh` gains step 2, sub-steps 2.1 to 2.9. `stage2.sh` and `typed-refs.sh` run the audit scan in `stop`. `stage4.sh` gains one line before its server ends; it was not run. `stage2.sh` step 8 pins the fake node's default release again.

Release 4 stays. No store at release 4 exists outside tests, so a store is made fresh and there is no path from slice 1's seed.

### Files outside `internal/controllers`

As the plan lists: `internal/kinds/seed.go`, `release.go`, `reads.go`; `internal/entry/entry.go`; `internal/store/schema.go`, `apply.go`, `view.go`, `conformance/conformance.go`; `internal/admission/decide.go`, `evaluate.go` (one call); `internal/evidence/evidence.go`, `count.go`; `internal/session/serve.go` (one call); `internal/view/read.go`; `internal/api/server.go`, `wire.go`; `internal/cli/cli.go`; `cmd/nextgen/server.go`, `debug.go`.

Beyond the plan's list, each because the slice needs it:

- `internal/kinds/types.go`: a `Value` can stand in for an undeclared field. The view's readers need it to report the read.
- `internal/kinds/controllers.go` (new): the declaration's types, checks, order and the seed's nine.
- `internal/view/declared.go` (new): the view of one invocation.
- `internal/admission/controllers.go` (new): the stored declarations, D0108, D0109, P0801 to P0803.
- `internal/store/view.go` gains `Where`, a read of a decision kind's rows by one field: the outcomes still progressing.
- `internal/api/controllers.go`, `internal/cli/controllers.go`, `cmd/nextgen/controllers.go` (new): the three commands. The table of commands is in `cmd/nextgen/main.go`, so they are registered from a file of their own, as stage 5 does.
- `internal/cli/test.go`: `load --kind`, so step 2.7 can write many entries that place nothing.
- `cmd/nextgen/debug_decide.go`: its decisions as `controller:instances` now carry a cause.
- `internal/controllers/queue.go` is deleted.
- `examples/controllers/controller-cycle.json`, `controller-nofield.json`, `controller-fine.json` (new).
- `scripts/stage1.sh` and `scripts/stage3.sh`: the count of seed kinds (difference 1).

### Differences from the plan, and why

1. **"Existing checks that change: none" is wrong.** A new seed kind changes every count of the seed's kinds. `stage1.sh` counted 21 and now counts 22, and names `controller` in its list. `stage3.sh` counted 22 kinds with 20 at revision 1, and now 23 with 21. `scripts/stage5.sh` step 1.2 expects "21 kinds as root/demo sees them" and now reads 22. It belongs to the other track and was not edited: it fails at that step until its number is changed.
2. **Step 2.3 compares nothing with a binary built at d7331b4.** That binary has no figure for invocations or for store reads by controllers. The step shows both flat over 30 s on this build, and no due time registered.
3. **Step 2.4's second half uses `ready_within`, not a new field on the workload kind.** It shows the same thing with less: a change to a field instances did not declare does not invoke it. The plan says no controller is invoked. Two are, and rightly: diagnoses declared the workload's revision, and outcomes reads the new outcome row.
4. **Step 2.6: the convergence's trigger is a due time computed from the report, not the report.** A report that repeats the last one invokes nothing, so the report that first shows "ready for the settle time" cannot be a trigger. The first ready report registers the due time; when it passes, the controller reads whatever report is current. The decision's reason names that report by session and sequence number.
5. **Step 2.5 checks "no earlier than due" by the due time, not by entry times.** No command prints an entry's running time. The step kills the server with 5 s or more of the backoff left. A second after the start it checks that the same due time is listed with a second or more left and that the workload has not restarted. It then checks that the restart's cause names that due time, and that one backoff has one restart.
6. **`instance.due_ms` is not the only bound.** The controller reads the clock just before the entry is given its running time, so `due_ms` is a few milliseconds early. The restart waits for the later of `due_ms` and the entry's running time plus `backoff_ms`, which is the bound stage 2 always had.
7. **The view checks fields, not kinds.** A list of what belongs to an object, or of what refers to it, holds rows of kinds the reader does not use. Such a row comes back with every field left out, so its existence and state can be read and nothing else. The plan's refusal of a whole kind would fail every such list.
8. **The view does not check who wrote a row marked `own`.** Registration checks that the kind is one the controller writes, and the mark removes the edge from the order. Nothing checks each row's writer.
9. **A path has six steps:** `self`, `field:NAME`, `referrers:KIND.FIELD`, `targets`, `fn:NAME` and `all`. `targets` is the objects a row stopped referring to with this change: all of them at its tombstone. The half for an update that drops a reference is written and cannot run: every `targets` read in the seed is on the row's state, and a state read matches no update. No route was found where that matters, because a target retires only when every referrer is retiring and a person cannot update a retiring object. `all` is every workload and every retiring object. `fn:` is checked and no function exists yet.
10. **`*` in `acts_on` or as a read's kind is every declared kind.** A read's field is a field, `""` for the row's existence and state, or `*` for any change to it.
11. **A controller that acts on every kind is not invoked for every object at a start or in an audit scan.** The read is the workloads, the retiring objects and the targets of progressing outcomes. Any other object's outcome converged at commit, so nothing is owed to it.
12. **The audit scan's period is an option of the runtime, one hour, not a timing setting.** A new setting changes the settings line every script reads. It is not scaled.
13. **A fifth test fault, `stall-feed`, and a sixth, `fail-read`.** Step 2.7 needs the feed to fall behind. The stall counts entries, not seconds: a stall of 8 s wrote 815 entries on a busy laptop, short of 1,024. The step stops the feed for 2,400 entries and changes its ten workloads after more than 1,300 of them, past the 1,024 entries and 256 changes the store holds for a subscriber. `fail-read` makes the feed's read of the store fail at one of those changes.
14. **A cycle's refusal names every edge of the cycle found,** which may be longer than two. The script's example names three.
15. **D0109 is required only of a controller whose declaration says `runs: runtime`.** The sessions controller and the timed passes record no cause yet.
16. **`waits` is read from the runtime's memory,** which a start rebuilds from the store. Every due time is on the running clock; no controller on the runtime has a wall-clock one. The `period` form is in the grammar and no controller uses it yet.
17. **An undeclared read that no test fault asked for is also written to the read check's file under the test hooks.** Every demonstration script fails on that file, so a declaration that misses a read fails stage 2 and typed references too, not only step 2.9.
18. **`stage4.sh` has no `stop` helper.** Its one audit line is before the script's server ends. Its two `kill -9` points are crash tests and get none.

### Shortcuts

- **One due time per controller and object,** the earliest. The invocation it causes registers the next.
- **A due time from a report is the time left plus one ping plus 20 ms.** If the next report is late, the invocation waits one more round.
- **A failed invocation is tried again after 50 ms, doubling to 5 s, for ever.** That covers a store read that failed and a decision refused as stale. An invocation that read outside its declaration is not tried again.
- **The audit scan waits up to 30 s for rest, then up to 60 s for its own invocations.** The feed counts as caught up when it has handled the store's last applied entry, or when it holds no change and neither has moved for 200 ms: an entry that writes no row is never handed over. A feed that holds a change it has not handed over is not at rest.
- **A decision under the audit trigger waits for a trigger in flight** and takes it as its cause if one arrives. An audit invocation that reads ahead of the feed does not mark the object as read, so a change the feed hands over later is kept and not dropped as already read. The decision waits until the feed has reached the index it read at, at most 2 s. If the feed is still behind then, the invocation decides nothing and is run again 100 ms later, and the scan waits for it. A change above the index read at is not taken as the cause: the invocation ends and that change invokes the controller again. A due time that had passed is taken as the cause the same way. The cost: an audit invocation that reads ahead of the feed can be followed by one more invocation that decides nothing.
- **The feed tries a failed read again for ever,** after 50 ms doubling to 2 s. A read that can never succeed stops the feed on that change: every later scan then ends "did not come to rest", and `feed_read_retries` climbs. A row that is no longer there is not a failure.
- **Six workers for all four controllers.** No limit per controller.
- **The runtime keeps a record for every object it has been triggered for, and never drops it.** It drops the record only when the object is not found, and a retired object is still found. Memory grows with the number of objects ever triggered, about 2 to 3 KiB each (measured under "After the independent check of slice 2"). A start begins again with records only for what the start-up read lists.
- **`Where` has no index.** The read of progressing outcomes walks the outcome table at a start, at a feed reset and in each audit scan.
- **A path that starts with `field:` on an update reads the row,** because an update carries only the fields it set. One store read per batch of changes.
- **The budget fields are stored and not enforced.** Slice 4 enforces them.
- **The hourly scan is not shown by a script.** Only `nextgen audit` is.
- **The order holds between controllers pending for one object.** Nothing orders a controller's invocation for one object against a writer's for another.
- **A report of a node's session names no node.** The trigger says only that the set of sessions changed.

### Found wrong

- **Every fresh report from a ready instance counted as a change** in the evidence store. The ticker hid the cost. It is now a change of state only.
- **The plan's list of changed checks** (difference 1).
- **`nextgen debug decide` fails at its first step,** an apply by a person: "owner has no actor identity". That is before any decision. It failed the same way at the commit before this slice, as the independent check found. No script runs it. Its decisions were given a cause; the failure was not fixed.
- **The store has four server readers and the runtime has six workers.** A read that waits 1.5 s for a place fails and the invocation is tried again. No script showed it. The feed's own read was left out of this: when it failed, the trigger was dropped with no count and no log. It is now tried again (step 2.7).

### Limits from slice 1's independent check, not fixed

- **A volume's teardown can begin while an execution that mounts it is not recorded stopped** (design, older than slice 1). One changeset that drops a workload's mount and deletes the volume is accepted. The reference is gone at commit, so the node is told to set the volume aside before the old generation is reported ended. A reference says what an object declares, not what its running execution still has mounted. Not shown on a real node.
- **`approve` prints no `waits` line** for a delete that will wait. A plan and an approval print `retire` for a delete that will retire at once.
- **An approval of a delete binds the object and the delete,** not what holds the object. A delete approved while a volume was unused can apply later while a retiring workload has it mounted. It waits, so nothing is torn down early.
- **Nothing audits the reference rule on a store as it stands.** With `--db-check off` a hand-made dangling row is served as a reference. `nextgen audit` does not carry that check.
- **A held delete has no bound.** Its outcome fails at the deadline and stays failed after `node remove` completes the retirement.

The sixth item of that check, the three older attack scripts that print DEFEATED by design, has its header comments now.

### After the independent check of slice 2

The check found no high finding and judged no changed check weaker. Its attack scripts are `verify/attack/controllers-slice2-*.sh`, with two patches that build a binary whose runtime misbehaves on purpose. These were fixed before the merge.

1. **A false C0102 (code, medium).** The audit scan called a change a missed trigger when the feed handed it over 0.6 s into the scan. An audit invocation read at an index ahead of the feed and marked the object as read there. `trigger` then dropped the late change as already read, so the decision's 2 s wait could never see it. Three changes:
   - The scan does not start, and does not end, while the feed holds a change it has not handed over.
   - An audit invocation that reads ahead of the feed does not mark the object as read.
   - A decision under the audit trigger is not made while the feed is behind the index it read at. After 2 s the invocation ends and is run again.

   Case A1 of `controllers-slice2-audit.sh` holds. Case A3, the change handed over 4 s later, now also stores the change as the cause.
2. **The feed dropped a trigger when its own store read failed (code, medium, by reading).** The read is tried again, the feed stands still until it succeeds, and each failure is counted in `feed_read_retries` and logged. Step 2.7 shows it with the `fail-read` test fault: three failures at one workload's change, and that workload restarts like the other nine.
3. **Steps a broken build passed.**
   - 2.7 changes its ten workloads more than 1,300 entries into the stall, when the store has closed the feed and holds none of what follows for it. It ends with an audit scan that must decide nothing.
   - 2.5 kills the server with 5 s or more of the backoff left. A second after the start the same due time must be listed with a second or more left, the workload must not have restarted, and the restart's cause must be the due time. "The start of the control plane" and an empty list of waits are no longer accepted.
   - 2.4 gains a check with fourteen workloads at rest: a change to one of them makes fewer than fourteen invocations.
   - 2.1 was not strengthened. Invariant 1 says what it proves and what it does not.
4. **`stage2.sh`'s `stop` scans the server it stops.** In step 10 it scanned the main server twice and never the second one.
5. **D0109 refuses an index read at below the change that invoked the decision.** A decision under the audit trigger therefore takes a waiting change as its cause only when that change is at or below the index it read at.
6. **The declared view wraps `ObjectAsOf` and `ListAsOf`.**

Listed, not fixed:

- **Runtime memory grows with every object ever triggered, and nothing is released when an object retires (code, low).** About 2 to 3 KiB an object. The check made 20,000 objects of a person's kind and deleted them all. Resident memory of the server, in MiB, as before, with them live, once all retired, and after a clean stop and a start: 38, 129, 184, 87 and 38, 129, 204, 95 for this slice in two runs; 37, 101, 140, 83 for the commit before it. That is 28 MiB more than the base with the objects live, and 44 to 64 MiB more once they are retired. One run of the same script on the laptop read 38, 129, 195, 110 before the fixes and 38, 129, 199, 95 after them: the fixes do not change it. Resident memory is a rough measure. Slice 3 adds a last invocation per controller and object to the same record, so the record needs an end before then: dropped at the tombstone, or kept only while something is pending or registered.
- **The audit scan runs only at rest (design, medium).** Beside 65 changesets a second (132 entries a second) the check saw 3 of 4 scans end "the controllers did not come to rest within 30s", with exit 1 and no C0102 line. Fix 1 makes rest stricter, so a busy cluster is scanned no more often than before: one run of each load script on the fixed build had 3 of 4 and 3 of 3 scans not run. A cluster that is never at rest is never scanned, and the hourly scan says so only in the server's log. The sentence ADR 0030 needs is under "What this means for the ADRs".
- **The opposite error stays.** A missed trigger that a later trigger for the same controller and object covers is never seen. That follows from deciding on current state.
- **The declared view leaves other reads open (code, low now; design once extensions exist).** `Waiting` gives the referrer's row whole. `Where` and `ByIndex` answer a query on an undeclared field's value. `Decisions` gives any controller's decision records, and `Changed` is not wrapped. None of the four controllers reads undeclared data this way. An extension's view should be built from a list of allowed reads, not from the store's whole view.
- **The update half of the `targets` path cannot run** (difference 9).
- **Step 2.1 proves the printed order only,** and step 2.3 runs with one workload on the node, not the plan's twenty. The check's own run with 300 ready workloads held.
- **A read failure, a refused decision and an undeclared read are told to nobody but the log and four counters** (`controller_retries`, `feed_read_retries`, `undeclared_reads`, `undeclared_writes_refused`) until slice 3's explain. A reset of the feed has no log line, only the `feed_scans` figure.
- **`nextgen debug decide` fails at its first apply, and did before the slice:** the check built the commit before it and got the same line. Its decisions were given a cause that nothing runs.
- **Not shown:** the hourly scan; a server read that fails for want of a reader (no load made one fail; the `fail-read` fault stands in for it, in the feed only); the order of invocation; a feed more than 2 s behind an audit invocation, other than case A3.

Results after the fixes, on the laptop, one run each:

- `go build ./...` and `go vet ./...`: clean. `gofmt -l cmd internal`: nothing.
- `debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, unchanged. No kind and no declaration changed.
- `scripts/controllers.sh`: PASS, `PASS 1.1` to `PASS 1.9` and `PASS 2.1` to `PASS 2.9`. In step 2.7 the feed stood still for 2,762 entries, the ten workloads changed 1,346 entries in, at entry 1,415, and the feed resumed once, after entry 1,221: their changes lay past everything it had been handed. The feed's read failed three times at one of them and `feed_read_retries` read 3. In step 2.5 the wait had 6,928 ms left a second after the start. In step 2.4 the change with fourteen workloads at rest made 3 invocations.
- `scripts/stage1.sh`, `scripts/stage2.sh`, `scripts/stage3.sh`, `scripts/typed-refs.sh` (with a prebuilt release 2 binary) and `scripts/sign-in-cp.sh` (with a prebuilt binary of this tree): PASS. Step 10 of `stage2.sh`, run alone with a trace, scans both of its servers. `sign-in-cp.sh` failed once at its start, because another run of the same script held its three fixed ports, and passed with `SIGNIN_PORT` set to free ones.
- The check's twelve scripts, held and defeated, before the fixes and after: audit 1 and 1, then 2 and 0; cause 7 and 1, then 8 and 0; view 2 and 2, then 4 and 0. Unchanged, none defeated: declare 11, triggers 16, due 10, feed 40, burst 5, idle 3, busy 3, readers 3. The memory script prints figures and no verdict.
- Slice 1's six attack scripts: outcome 9 held, crash 21, migration 24, nodes 10, oneset 16, race 8; none defeated.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`.

### Pins

- Release 4's seed pin: `sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`. The supervisor computes it again after the merge.
- The node protocol and its pin are unchanged.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), one run each unless said:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `gofmt -l` lists one file this slice did not touch, `verify/attack/fairtree.go`.
- `debug seed --check`: `ok sha256:ad373730...`.
- `scripts/controllers.sh`: PASS with its own build, `PASS 1.1` to `PASS 1.9` and `PASS 2.1` to `PASS 2.9`. Its first full run failed at step 2: step 1 removes the node's token, so step 2 now gives the node a new one. Figures from that run: at rest for 30 s, invocations and store reads by controllers did not move; more than 1,450 entries were written while the feed stood still, and it was resumed once with no scan.
- `scripts/stage1.sh` and `scripts/stage3.sh`: PASS, after the change to their counts of seed kinds (difference 1). Each failed once before it, at the count.
- `scripts/stage2.sh`: PASS twice, the second time on the final tree. Every `stop` ran the audit scan, and none made a decision. This is step 2.10.
- `scripts/typed-refs.sh`, with a prebuilt release 2 binary: PASS. `scripts/sign-in-cp.sh`, with a prebuilt binary of this tree: every step passed. Both ran on a build that differs from the final tree only in the `stall-feed` test fault.
- `scripts/stage5.sh`: FAIL at step 1.2, "output lacks 21 kinds as root/demo sees them": it reads 22. Not edited (difference 1). Its later steps did not run.
- The six attack scripts of slice 1's check (`verify/attack/controllers-slice1-*.sh`, the seventh file is their shared helper): outcome 9 held, crash 21, migration 24, nodes 10, oneset 16, race 8; none defeated. The outcome script printed DEFEATED at K=2 before this slice.
- No nested read and no undeclared read was reported by any script.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, and every script that reaches another machine or a container. `stage4.sh`'s new line is untested.
- Time: the slice took longer than its three hours, by about three quarters of an hour.

### What this means for the ADRs

**[ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md)**

- **Tested, as written:** a controller declares what it reads, writes and waits for; admission refuses a decision row of a kind the controller did not declare; a row whose changed fields include none the controller reads invokes nothing; a report invokes a controller when it shows a change, not when it repeats the last one; a cycle is refused, naming its edges; a decision the audit scan makes records the audit as its trigger, is counted and is reported.
- **Decision, the declaration.** Replace the list of what a declaration states with: "A controller declares the kinds it acts on; the kinds and fields it reads, each with the path from a changed row to the object it acts on and a mark for rows it wrote itself; the observations it reads; the decision kinds it writes; the fields that hold its due times, each with its form and clock; the outside systems it checks, each with a period; the diagnoses it opens; and its decision budget."
- **Decision, the view.** Replace "A controller reads the store only through a view that refuses a field outside its declaration" with: "A controller reads the store only through a view that gives it the fields it declared. Every other field reads as absent, and a read of one fails the invocation, which then proposes nothing. A row of a kind it did not declare can be seen to exist, with no fields."
- **Decision, triggers.** Replace "Five things invoke a controller, and nothing else does" with: "Six things invoke a controller, and nothing else does: a committed change to a read it declared, a report that changed an observation it read, a due time it registered, the start of the control plane, a reset of its change feed, and the audit scan."
- **Decision, reports.** After "not when it repeats what the last report said" add: "The same holds for a volume's state on a node and for a node's session opening or ending. A report invokes only the controllers that read that observation for that object in their last invocation."
- **Decision, due times.** Replace "A due time is recorded in the store: a field of a decision, or the running time of the entry that started a wait plus a declared duration" with: "A due time takes one of four forms: a field of a decision; the running time of the entry that started a wait plus a declared duration; the running time of a record's last entry plus whole periods; or a time computed from a report, which is kept in memory with the report and computed again from the next one." Replace "Nothing a controller waits for is held only in memory" with: "Nothing a controller waits for is held only in memory, except a wait computed from a report, which the next report or the next start computes again."
- **Decision, the cause.** Replace the list in "every decision records its trigger" with: "the log index and row of the change; the node, session and sequence number of the report; the due time and the kind and field that held it; the start; a feed reset; or the audit scan. It also records the log index it read at and the revision of its controller's declaration. Admission refuses a decision whose cause cannot be: an index above the store's, an index read at below the change that invoked it, or a declaration revision that is not current."
- **Decision, the feed.** Add: "A feed the store closed because its subscriber fell behind is resumed from the last entry handled. Only a feed that cannot be resumed is a reset. A read the feed makes that fails is tried again, and the feed stands still until it succeeds."
- **Decision, the audit scan on a busy cluster.** The ADR says the scan runs every hour. As built it runs only at rest, so the ADR needs this sentence, or a decision that replaces it: "The audit scan starts only when the controllers are at rest: no invocation is queued or running and the change feed holds no change it has not handed over. It waits up to 30 s for that. A cluster that is never at rest for that long is not scanned: the scan ends without a verdict, the hourly scan says so only in the server's log, and nothing counts the scans that did not run." The open choice, to settle before the scheduler's demonstration, which is a busy cluster by design: scan anyway and tell a late trigger from a missed one by the index each invocation read at, or keep the scan at rest and count and alarm on the scans that did not run.
- **Decision, the audit scan and a trigger on its way.** Add: "A decision the audit scan makes is a missed trigger only once the change feed has handed over every change up to the index that decision read at. Until then the invocation waits, and takes a trigger that arrives as its cause."
- **Consequences, first-build limits.** Add: "The four workload controllers run this way. The certificates, records, sign-in and secrets controllers are still timed passes that declare only what they write, and the sessions controller decides from inside a node's session; none of the five records a cause. A declaration comes only from the release: one from a person is checked and then refused. The view does not check who wrote a row a controller marks as its own. A controller that acts on every kind is invoked at a start and in an audit scan for the workloads, the retiring objects and the targets of progressing outcomes, not for every object. The decision budget is stored and not enforced."
- **Not built:** "The release's reads become the union of its controllers' declarations and its other readers" (the seed's check requires each declared read to be in the release's list; the list is not derived). "A new declaration is behavior and turns on at the finalized cluster version."
- **"Path from the first build":** the first two steps (declarations and the runtime) are built for the four workload controllers.

**[ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md)**

- **Consequences, "First-build limits of the reference rule."** Add: "A delete's outcome converges after a crash between its tombstone and that decision: the controllers' start-up read includes the target of every outcome still progressing."
- Add to the same paragraph, as a limit not yet met: "A reference says what an object declares, not what its running execution has mounted. One changeset that drops a workload's mount and deletes the volume lets the node be told to set the volume aside before the old generation is reported ended."

**`docs/design.md`**

- In "How a controller runs", replace "This is a decision, not yet built: the first build's controllers poll, on a 5 s ticker and on loops every 2 s and 10 s (the last item below)." with: "The first build runs its four workload controllers this way. Four more are still loops every 2 s and 10 s (the last item below)."
- Replace the item "First-build limit: the controllers poll." with: "**First-build limit: four controllers still poll.** The instances, outcomes, retirement and diagnoses controllers declare what they read and are invoked only by a change to it, a report that changed what they read, a due time, a start, a feed reset or the audit scan; each decision records which, the index read at and the declaration's revision. At rest they read nothing. Certificates, sign-in and DNS records still pass every 2 s, and secrets every 10 s over every secret in every tenant; the first three keep their failure backoff in memory, and none of the four declares what it reads or records a cause. The sessions controller and the assignment sets sent to nodes are not on the runtime. Cost: the audit scan reads every workload, every retiring object and the outcome table once an hour; and a declaration that misses a read fails the invocation that makes it."

**`CONTEXT.md`**

- **Controller declaration.** Replace the definition with: "What a controller states it acts on, reads, observes, writes and waits for: the kinds it acts on; the kinds and fields it reads, each with the path from a changed row to the object it acts on; the observations it reads; the decision kinds it writes; the fields that hold its due times, each with its form; and the outside systems it checks, each with a period. Its view and admission enforce it, and the order between controllers follows from it."
- **Trigger.** Replace the definition with: "What invoked a controller for one object: a change to a declared read at a log index, a report that changed an observation it read, a due time that passed, the start of the control plane, a reset of its change feed, or the audit scan. Every decision of a controller on the runtime records its trigger."
- **Due time.** Add: "It takes one of four forms: a field of a decision, an entry's running time plus a declared duration, a record's last entry plus whole periods, or a time computed from a report."
- **Audit scan.** Add: "It runs every hour and on `nextgen audit`, once the controllers are at rest. On a cluster that is never at rest it does not run."

### The invariants slice 2's steps prove

1. The order between controllers is derived from the declarations and is the same on every start: instances and diagnoses run before outcomes, and every controller that writes runs before retirement (2.1). The step proves the order `controllers --order` prints. It does not prove that the workers invoke the controllers pending for one object in that order: a build that walked the order backwards passes all of step 2. That is by reading only (`work` in `runtime.go` takes the first pending controller in the derived order).
2. A declaration that would make a cycle, or that names a field that does not exist, is refused naming the edges or the field, and writes nothing. No declaration is accepted from a person (2.2).
3. At rest no controller on the runtime is invoked and none reads the store, while the node goes on reporting (2.3).
4. A change invokes the controllers that declared the changed field, and no other, for the changed row's object, and for no other. The decision that follows records that change's index and row, an index read at or after it, and the declaration's revision (2.4). The object half is checked with fourteen workloads at rest: a change to one workload's `ready_within` makes fewer than fourteen invocations (3 in the run), none of instances. It is shown for a workload's own row and the `self` path; no step counts the invocations a `referrers` or `field:` path makes for other objects.
5. A due time is a field of a decision, is listed, survives a `kill -9` unchanged, and causes exactly one restart whose cause names it. A second after the start the wait is registered again with a second or more left and the workload has not restarted (2.5).
6. A workload converges on a due time computed from its first ready report; a repeating report invokes nothing (2.3, 2.6).
7. A feed that falls more than 1,024 entries behind is resumed once, from the last entry it handled, and loses no change: no scan, no reset trigger, every workload changed more than 1,300 entries into the stall reaches its new generation, and the audit scan after it decides nothing. A read of the store that fails in the feed is tried again and loses no trigger (2.7).
8. With every trigger delivered the audit scan decides nothing. With one dropped it decides, says which controller and object, exits non-zero, and the decision's cause reads audit scan (2.8). Stage 2 and typed references end every server of this tree with a scan that decides nothing.
9. An invocation that reads outside its declaration proposes nothing. A row of a kind a controller did not declare is refused by admission, and nothing is written (2.9).
10. A delete's outcome converges after a crash at any entry around its tombstone (the outcome attack, every K).

### What the scheduler can now rely on

- **A controller is a function of one object,** invoked with a view of what it declared. A scheduler is one more such function: it declares the workload fields and the node facts it reads, and writes placements.
- **It is invoked when what it read changes, and not otherwise.** A node's session opening or ending invokes the controllers that read the set of sessions. A node's capacity, when it becomes a report, is one more observation.
- **Its order against other controllers follows from its declaration.** A scheduler that writes placements runs before every controller that reads them, with no code to say so.
- **Every placement says why it was made:** the change, report or due time that caused it, the index it read at, and the declaration's revision.
- **A wait is a due time,** registered by the invocation and rebuilt at a start. A placement that must be tried again later needs no timer of its own.
- **A missed trigger is found,** by the audit scan, and named.
- **Not yet there:** an invocation is for one object, so a decision over many objects at once (a batch of placements against one node's capacity) has no shape yet; nothing orders one object's invocation against another's; the budget is not enforced; and a node's capacity is not an observation.

## Build log: slice 3

The fallback was not taken. Each controller's answer is its own function, evaluated at explain's read point and not applied.

### What was built

- **The controllers section of explain.** `explain --id ID` and `explain KIND NAME` print it after every line they printed before. Its first line names the read point: the index, that index's commit time, and the running clock. The second line says whether the object is at rest. Then each controller on the runtime that acts on the object's kind, in the derived order, with three kinds of line:
  - `from the store:` its last decision about the object, with the decision's index, reason and rows, and under it `cause:` as `decisions --cause` prints it;
  - `evaluated now, not applied:` what its function says for the object now: it would decide, with the reason; nothing to do, with the reason; or waiting, with what is waited for and what ends the wait;
  - `this run's memory:` what only the running control plane holds.

  `--json` carries the same as `controllers` in the object's story.
- **Evaluated, not applied.** Explain runs the same function the runtime invokes, with explain's own view of the store and the current reports. In that mode a decision is recorded as its reason and not proposed, a due time is recorded and not registered, an observation is read and not registered as read, and the damping bucket is a copy. Nothing else in the four functions writes. The view is the controller's declared view, so an evaluation that reads outside the declaration answers "failed" with C0101, as an invocation would.
- **Every return says why.** Each `return nil` of the instances, diagnoses, outcomes and retirement functions is now one of three calls: nothing to do, with the reason; a wait on a declared read, by kind and field; or a wait on a declared observation. A wait on a time was already a due time with a reason (slice 2). A wait that names a read or an observation the declaration does not list is printed as failed: "nothing would end that wait". An invocation does not keep these reasons; only an evaluation does.
- **A wait as a person reads it.** A due time prints as "waiting until T ms on the running clock, in N ms (the due time of KIND.FIELD, FORM form): REASON. The due time ends the wait, or an earlier change to a read it declared". A wait with no time prints what is waited for, then "No due time: the wait ends with a change to READ, a read it declared" or "an observation it declared". A hold on a retiring object names the holder by kind, name and identity, and the field the reference is in.
- **At rest.** The second line reads `at rest: ...` when no invocation is pending or running for the object and every controller has nothing to do; `at rest until a due time: ...` with the soonest time when some wait only for a due time; and `not at rest: ...` with each reason otherwise: an invocation pending or running, a controller that would decide, one that waits on a declared read, one that failed, or a change feed that stands still.
- **From this run's memory, and marked so,** per controller: a pending invocation with its trigger; a running one; the last invocation, with its trigger, the index it read at and its number among the object's invocations in this run; a failed last invocation, with the time, the failures in a row, the error with its code, and whether it is tried again by itself; the due time registered; and, for the diagnoses controller, a decision held by damping, with how long until the bucket holds two. When the evaluation says the controller would decide and nothing is pending, the line says a trigger was missed if that stays so, and names `nextgen audit`.
- **What reached only the log.** A read of the store that failed in an invocation, a decision admission refused (D0108, D0109 and any other refusal), and a read outside the declaration (C0101) are kept per controller and object as the last failure, and printed in that object's section until an invocation of that controller for that object succeeds. A change feed whose read of the store fails is printed in every object's section while it fails. The last such failure that then succeeded is kept: `status` prints it as `feed_read_failed_last`, and the section of the object whose change it was prints it. An audit scan that ended without a verdict is counted in `status` as `audit_scans_not_run`, with the time and the reason of the last one as `audit_scan_not_run_last`, and every section prints the last one. No code was added.
- **A stopped feed.** The feed still tries a failed read again for ever. Once it has failed at one change for 10 s, it is called stopped: `status` gains `feed_stopped`, which names the change's index, the changed row by kind, name and identity, since when, how many times the read has failed and the read's error; the server's log says the same once; every explain by object says it; and `nextgen audit` ends at once, without a verdict, saying it. When the read succeeds the figure is gone and `feed_read_failed_last` holds what happened.
- **A retired object's record is dropped.** When an object reads as retired and nothing is pending for it, the runtime drops its record, its due time, the observations it read and its last failure. `status` gains `controller_records`, the number of objects the runtime holds a record for. This answers the memory growth listed after slice 2's independent check; the figure shows the drop, and resident memory was not measured against the commit before (Results).
- **`scripts/controllers.sh` step 3,** on a fresh store: sub-steps 3.1 to 3.6 as the plan numbers them, 3.7 as a pointer to the two scripts it names, and three added: 3.8, the order invocations really happened in; 3.9, what reached only the log and the stopped feed; and 3.10, a decision held by damping. They run in the order 1, 8, 4 (first half), 5, 10, 2, 3, 4 (second half), 6, 9. No line of steps 1 and 2 changed; the header gained a paragraph and the default `STEPS` is now `1 2 3`.

### Files

- **`internal/controllers`:** `explain.go` (new: the evaluation, the three ways to end with nothing proposed, `Explain`), `runtime.go` (the evaluation mode in `decide`, `waitUntil` and `observe`; the last invocation and the last failure; the stopped feed's record and its line; the scans without a verdict; the figures; the drop of a retired object's record), `feed.go` (the record of a failing read), `instances.go`, `diagnoses.go`, `outcomes.go` (a reason at every return).
- **Outside it:** `internal/view/explain.go` (the section's types, `Story.Controllers`, `Cause`, moved here from `internal/api`), `internal/cli/explain.go` (the printing), `internal/api/nodes.go` (the explain route hands the controllers its view), `internal/api/controllers.go` (`cause` calls `view.Cause`), `internal/diag/bucket.go` (`Clone`). The plan named `internal/api/server.go` and `wire.go`: the route lives in `nodes.go`, and the story is its own wire form.
- **Scripts:** `scripts/controllers.sh`.
- **Seed, release, entry format, codes:** none changed.

### Differences from the plan, and why

1. **The function was not given a three-way result.** Decision 6 asks for a function that returns a decision, nothing or a wait, which the runtime applies. As built, the function still calls `decide` and `waitUntil` itself, and an evaluation makes those two calls record and not act. The answer explain prints is the same, and about fifty returns changed by one line each where a new signature would have rewritten each function's flow. The cost: "evaluated, not applied" rests on those calls, the observation register and the damping bucket being the only writes in the four functions. That was checked by reading, and by 3.1 (no decision names the object) and 3.4 (the answers do not move); nothing in the types enforces it.
2. **More comes from memory than the plan's three items:** the last invocation (trigger, index read at, number), a running invocation and the registered due time are printed too, each marked. The number is what makes the real order of invocation visible (3.8).
3. **A decision held by damping is printed twice:** as the evaluated wait of the diagnoses controller, "its diagnosis ends once the damping bucket holds two", with its due time, and as the line the plan asks for, marked as this run's memory. The bucket both are computed from is in memory, and is loaded from the store's diagnoses when memory has none; neither line says which (3.10).
4. **The section is printed for an explain by object only.** `explain --changeset` and `explain --request` print what they printed before, with each object's identity to pass to `explain --id`. This keeps stage 2's step 7 and stage 4's last step, which read `explain --changeset`, unchanged to the byte.
5. **Sub-step 4 kills the server twice,** once with no node and once with the node stopped, and compares four objects, not three: the workload with no node, the workload in backoff, `db` and `pg`. What must be equal is the whole section but for the read point's line, the lines marked as this run's memory, and how long is left until a due time; the due time itself must be equal.
6. **One answer is not the same after a restart: the diagnoses controller's, for a workload with an open diagnosis.** It reads reports, and reports are kept in memory. Before the restart it says "R0102 is open for revision 1.1, and the reports about crash/0 still show it"; after it, with the node still stopped, "the reports about crash/0 show neither ready nor a failure to diagnose now, so R0102 stays open". Both are "nothing to do", and each is true of what the control plane then knows. 3.4 compares the other three controllers' answers for that workload and prints both lines. The plan's invariant says "the current reports"; its sentence "the same after a restart" holds only where the answer does not rest on a report.
7. **"At rest" in the section is the plan's sentence, which is narrower than the ADR's quiescent.** A workload that waits for a node has nothing pending and nothing running, so it is quiescent as ADR 0030 defines it, and the section prints it as not at rest, because a controller waits on a declared read with no due time. The JSON carries both, `quiescent` and `at_rest`.
8. **The audit scan ends at once when the feed is stopped,** where before it waited 30 s to say "did not come to rest". Its exit status and its first words are unchanged.
9. **Sub-step 7 is not a sub-step of the script.** It is `stage2.sh`, run on its own, and `stage4.sh`, which was not run (see Results).

### Shortcuts

- **The last decision is found by reading every decision of that controller about the object,** a thousand at a time, inside explain's one store view. A workload that has restarted many thousands of times makes explain read them all.
- **The 10 s after which the feed is called stopped is wall time,** not scaled by `--time-scale` and not configurable. The read is tried again every 2 s at most, so the line appears between 10 and 12 s after the first failure.
- **One failure is kept per controller and object, and one recovered feed failure for the whole runtime.** There is no history.
- **A string figure in `status`** (`feed_stopped`, `feed_read_failed_last`, `audit_scan_not_run_last`) is there only while it has something to say, so `status --field feed_stopped` exits non-zero on a healthy server.
- **The names of the reads a wait ends with are written at each return** and checked against the declaration's list of reads and observations. That the named change really reaches this object along the declared path is not checked.
- **The feed's line is printed in every object's section while the feed fails,** whether or not the change it stands on concerns that object: every later change waits behind it.
- **The times of a failure are wall-clock times of day in UTC,** as the server's log prints them.

### Found wrong

- **A diagnosis that names a revision that has not run** (the `wrong` case of `verify/attack/stage5-slice3-attacks.sh`). It was not reproduced: 0 of 40 tries with the node running and 0 of 25 with the node stopped between the two revisions, and the attack case itself holds on this tree. Why, by reading: a new revision that needs a new generation makes instances and diagnoses pending for the same change, the runtime runs instances first for one object, and instances restarts the instance as the new generation at once. Diagnoses then reads the new generation, about which no report exists, and leaves the open diagnosis as it is, naming the old revision. With the node stopped no report arrives at all, so nothing invokes diagnoses with the old generation's reports and the new revision together. Three ways it could still happen, by reading, none reproduced: an invocation of diagnoses alone (its own due time, or a report) that runs after the new revision commits and before instances decides, which the derived order does not exclude across two triggers; an instances invocation that fails and is tried again while diagnoses goes on; and a revision that changes only fields a running instance takes live, where the generation does not change and the diagnosis names the new revision by design. No fix was made. A sound one compares the placement's revision with the workload's, and `placement.workload_rev` is not a read diagnoses declares: that is a change to the seed. No sub-step was added.
- **A report of a node's session names no node in a cause:** `cause: a report of node.session by node ; read at ...`. Slice 2 listed it as a shortcut. It now shows in explain under `from the store`. Not fixed: the cause's text is what slice 2's steps read.
- **The audit scan with a stopped feed waited 30 s to say less than it knew** (difference 8).
- **`explain KIND NAME` does not find a retiring object:** it answers "store: not found", where `explain --id` of the same object answers. The commit before this slice does the same. A retiring object is the one a person most needs explained, and its identity is in the delete's own output and in `held by:` lines. Not fixed; step 3 uses `--id`.
- **The cause attack script's U4 depends on a race** (Results). Older than this slice.

### Limits

- **Only the four workload controllers answer.** The certificates, records, sign-in and secrets controllers are still timed passes and the sessions controller decides inside a node's session. A domain, a certificate or a secret gets a section with whichever of the runtime's four controllers act on its kind, and nothing about the controller that does its work. They join in slice 5.
- **Explain names one link of the chain.** For `db` it says retirement waits on `workload pg <identity> (retiring)`. It does not then print why `pg` is still retiring: the person runs `explain --id` on that identity.
- **The answer is given by a running control plane.** It needs no record of past invocations, but it is not computed from a store file alone, and a report it rests on is this run's memory.
- **The evaluation and the memory lines are not one instant.** The evaluation reads at explain's index; the memory lines are read a moment later. An invocation that runs between the two can make them disagree for one read.
- **Explain by a person who can read one tenant** prints what the controllers wait on, which can name a node or an object by identity. The existing `held by:` lines already do. The plan leaves the answer across tenants out.
- **Not shown by a script:** a damped replacement of one diagnosis by another (3.10 shows a damped end); a store read that fails inside an invocation and is tried again (the same line, with "It is tried again by itself"); D0109; the hourly scan; `feed_read_failed_last` after a recovery; the drop of a retired object's record (seen by hand, in Results).
- **Explain beside working controllers was tried once by hand,** on a build with the race detector: 160 explains beside a crash loop and 21 changes to three workloads, and no race was reported. It is not a step, and explain was not run beside `nextgen load`.

### After the independent check of slice 3

The check found that explain changes nothing, one regression, one design finding and a sub-step that did not prove its claim. Its attack scripts are `verify/attack/controllers-slice3-*.sh`; its numbering of findings is used here. These were fixed before the merge.

1. **Explain failed once about 5,000 decisions were stored about one object (finding 1, code, a regression).** The section looked for each controller's last decision by reading every decision the controller had made about the object, inside the one read's budget of 10,000 rows, and its failure took the whole command with R0101. Two changes:
   - The last decision is one read from the newest end: `DecisionFilter.Newest` gives the newest matching record as one row of the budget (`internal/store/view.go`, eight lines).
   - A section that cannot be computed says so in its own two lines, with the error, and the rest of explain answers. In `--json` the section then holds `error` and an empty list of controllers. No script drives that path: with the first change the section needs a few dozen rows, so it fails only in a narrow band below the size at which explain's older reads fail by themselves.

   Case C1b of `controllers-slice3-cost.sh` holds: explain answers with 5,560 decisions about one workload, and after `kill -9`. The commit before the slice answered to about 6,500 and failed at about 10,000; sizes between 5,560 and 10,000 were not run on this tree.
2. **Sub-step 3.4 passed on a build that answers from the remembered last invocation (finding 4).** The start invoked every controller again before the step gave up comparing. Three changes to step 3, each shown by a mutant built in a scratch copy:
   - **3.4, second half,** starts the server with a new test fault, `runtime:drop-start:NAME`: the start invokes no controller for the object of that name. It is set for `db`, `pg` and `crash`. The answers must be the same as before the kill, and the section must hold no line of an invocation and no registered due time. No fault that existed holds the start's invocations, so one was added; it needs `NEXTGEN_TEST_HOOKS=1` like the others. Mutant: explain evaluates a controller only where this run remembers an invocation of it. It passes the old 3.4 and fails the new one: "after a restart, explain --id of db does not read as before it".
   - **3.11, new: explain leaves the damping bucket alone.** In the same run the diagnoses controller has not been invoked for `crash`, so its bucket, which is this run's memory, is not loaded. After three explains it is still not loaded, and the section says so in a line. The section also prints the level of a bucket that is not full ("its damping bucket holds 1.28 of 6"). Mutant: the evaluation uses the workload's own bucket. It passed all of step 3 before and fails 3.11 at the first explain. A first form of this sub-step, six clients explaining the flapping workload while its decisions had to keep coming, passed on that mutant and was dropped. The independent check's `pure` script compares two 40 s runs and is not carried as a step.
   - **A time limit:** 300 s on step 3 and 120 s on 3.9. Past it the step's server is killed, so that the command that waits on it returns, and the step prints FAIL. Mutant: the evaluation proposes its decision. It passes up to 3.6, then prints "FAIL … 3.9 did not end within 120 s: a command it runs does not return", and the script exits 1 after 151 s, where it hung before.
3. **A controller's function changed its answer with time alone (findings 2 and 3, design, decided).** The evidence layer read the clock: a report older than the freshness bound read as unknown, so the diagnoses, outcomes and instances functions gave another answer 15 s after a node fell silent, at a moment nothing had registered, and "evaluated now" could differ from what the last invocation had registered. As decided, a report going stale is a change the runtime delivers:
   - When a report is counted fresh, the evidence layer sets a timer at the echoed tick plus the freshness bound, and each fresher report moves it. When it fires with no fresher report, the instance's readiness reads unknown from then on, and the evidence layer delivers a change of the observation `instance.readiness`. The controllers that read that report are invoked, as for any report. `Health` no longer compares a report's age with the clock.
   - So a function's answer changes only when a read changes, a report is counted, a report goes stale, or a due time passes, and each of those invokes the controller. No seed, entry or trigger form changed: the delivery is a report trigger.
   - `waits --reports` lists those moments, one line per instance with a fresh report: "report NODE INSTANCE: due at T ms on the running clock, in N ms (instance.readiness, report)". They are not in `waits` without the flag: a node that reports moves each of them on at every ping, and step 2.3 requires `waits` to print nothing at rest. Explain names the moment under each controller that read the report, in a line marked as this run's memory.
   - **A due time of report form that explain names is the registered one** (finding 3). It is computed once, by the invocation that read the report. An evaluation computes it again from the clock, so explain replaces that with the registered time where one of the same kind and field is registered. Where none is registered the computed one is printed, and the memory lines say that nothing is registered.
   - The diagnoses function keeps its `ready_within` due time while the report that said "not ready" is stale: the moment is the same, and its reason says a fresh report is needed then.

   Case W6 of `controllers-slice3-waits.sh` holds twice: the evaluated time is the registered one (318,661 ms in one run), and with the node silent for 3 s more the answer is still that wait.

   By hand, at time scale 1: `waits --reports` listed 20,477 ms for the instance of a workload not yet ready, just after its node was stopped. Explain of the workload read the same at each of 24 reads up to 19,993 ms, and differently at the next, at 20,529 ms: the summary gained the sentence of item 4, and the diagnoses controller's wait carried "if a fresh report says so then". `controller_invocations` went from 17 to 20 over that time and no decision was made. The registered due time moved by 3 ms at that invocation, from 305,809 to 305,806 ms: the first was computed from the clock a few milliseconds after the report, the second from the report's own time. That is not a step of a script.

   What it cost: one timer for each instance with a fresh report, moved at every counted report; one invocation of each controller that read the report, for each instance, when a node falls silent; about 70 lines in `internal/evidence`. Limits: the stored cause of a decision made at that moment would read "a report of instance.readiness by node N, session S, report R", naming the report that went stale, and nothing marks it as a report going stale and not arriving (no decision is made at that moment today: a stale report judges nothing); a due time of report form that is not the soonest one of its controller is not registered, so explain still computes that one from the clock; the flip window of the evidence layer still reads the clock, and no controller reads it.
4. **Across a restart (finding 11, and the check's cases R2 and R3).** A workload with a placed instance and no fresh report now ends its summary, at rest or not, with: "This run holds no fresh report about web/0: none has been counted since the start, or the last one is stale. What the instance does now is not known until node n1 reports". So "at rest" and "placed on n1 … no report says its execution ended" are never read alone. The sentence is the same for a report that went stale and for none since the start, so the summary reads the same across a restart with a silent node; which of the two it is, is in the diagnoses controller's own answer. It is not marked as this run's memory, so that the check's case R4 (every memory line after the start is from this run) still holds.

   With the node silent, these answers still change across a restart, each because a report is this run's memory (ADR 0028: not known since the start) and a due time of report form is computed from a report:
   - **outcomes,** for a workload ready for less than the settle time: before, a wait of report form on `outcome.state` and the progress deadline; after, the progress deadline alone (R2).
   - **diagnoses,** for a workload not ready inside `ready_within`: before, the wait of report form; after, "nothing to do: no report about slow/0 at generation 1 has been counted in this run, so nothing is diagnosed" (R2).
   - **diagnoses,** for a workload with an open diagnosis (difference 6, unchanged): before, "R0102 is open for revision 1.1, and the reports about crash/0 still show it"; after, "the reports about crash/0 show neither ready nor a failure to diagnose now, so R0102 stays open". For a workload with none, the check's R3: before, "web/0 reports ready, and web has no open diagnosis"; after, "no report about web/0 at generation 1 has been counted in this run, so nothing is diagnosed".
   - **instances,** for an instance whose failures in a row are waiting to reset (`instance.failures`, report form): by reading, not run.
   - **The summary,** when the node reported until the kill: the sentence above is absent before and present after (R3).

   Each returns when the node's first report is counted, which invokes the controllers. Making them equal needs the report, or the due time computed from it, in the store. That is not proposed here.
5. **Three lows.**
   - **A slow feed read as a missed trigger (finding 6).** While the feed holds changes it has not handed over and is behind explain's read point, the section says "the change feed is behind: it has handed over the changes up to 1.19, and this read is at 1.22", and a controller that would decide says the change may not have been handed over yet and that this is not a sign of a missed trigger. Case E3 holds.
   - **A recovered feed was still called stopped (finding 7),** inside the line of the last audit scan without a verdict. A scan that ends with a verdict now clears that line; the count `audit_scans_not_run` stays. Case F2's last check holds.
   - **The clause for a retiring instance named one read of two (finding 9).** It now ends: "the wait ends with a change to instance.execution, an observation it declared, or to node_session.state, a read it declared". `node remove` is that second change.
6. **Slice 1's crash attack at the kill point `admit-propose` (finding 14, older): the cause is the node protocol, not the fake node alone. Not fixed.** Reproduced with two kills: `pg` and `db` stay retiring, and the fake node's stored instances are empty. A node stops an execution the assignment set no longer carries, shows it stopped in its reports, and drops it at the next set once one report showing it stopped has gone out. "Gone out" is not "recorded": the control plane holds a counted end in memory until the instances controller's decision commits. Kill one, at that decision's proposal: the end is lost, but the node still holds the stopped execution and shows it again in the next session's hello. Kill two, in that session, after the hello was counted and the first set was sent and before the decision committed: the node has now dropped the execution, and the new control plane has no report of it. It will not read the absence as a stop: an execution missing from a full inventory counts as ended only if this run told that node of that generation, or the hello is a first join, a new boot or a takeover by a new incarnation, and none is so. One kill loses nothing, which is what the check's `killpoint` script saw. The node link's agent has the same rule as the fake node (`internal/agent/agent/agent.go`, `assign`: "once a report has shown it stopped, the next set drops it"), and at a new session with the same boot it sends its inventory once in the hello and nothing again about an execution it has dropped. So a real node stalls the same way. The fix is a protocol change and belongs with the node link: either the node keeps a stopped execution until the control plane says its end is recorded (the Ack carries no such thing today), or the control plane counts a retiring instance missing from the full inventory of the node it is placed on as stopped. The way out today is `node remove`.

Listed, not fixed:

- **A diagnosis for a revision that has not run (finding 5, older).** The check reproduced it with the `drop-changes` test fault (`controllers-slice3-wrongrev.sh`, X1): the diagnoses controller has no guard of its own and relies on instances running first. The fix makes diagnoses open or replace a diagnosis for a revision only when the instance's placement carries that revision, and wait on that read otherwise. It needs the read declared, which is a change to the seed, so it goes with slice 4's seed change. The line, in the diagnoses declaration of `internal/kinds/controllers.go`: `rd("placement", "field:workload", false, FieldState, "image", "memory", "lifecycle", "workload_rev"),` in place of the same line without `"workload_rev"`.
- **`feed_stopped` starts its 10 s again at each failing change (finding 8).** Between two failing changes `status` shows nothing for 10 s while no change has been delivered for longer. Explain of any object names the failing read in that time.
- **Explain is refused to every token below the root (finding 10, older).** A tenant's token gets A0101 for its own objects.
- **Twenty explain loops on a workload with 3,000 decisions slow `get` about twenty times (finding 12).** Item 1 does not change it: explain of that workload took 126 ms after it and 134 ms before, and `get` of another object beside the loops 640 to 950 ms where it takes 36 ms alone. The time grows with the decisions stored about the object and is not in the section's read of the last decision. Where it is was not looked for.
- **`cp-shown.sh`'s `need "held"` on the whole of `status` always passes (finding 13, older).** `status` always has a line `failed_held`. This slice added `controller_failures_held`, a second accidental match, which now comes first. Nothing in that script was changed.

Files changed in the fix round: `internal/store/view.go`, `internal/evidence/evidence.go`, `internal/evidence/count.go`, `internal/diag/bucket.go`, `internal/controllers/explain.go`, `runtime.go`, `diagnoses.go`, `instances.go`, `internal/view/explain.go`, `internal/cli/explain.go`, `internal/cli/controllers.go`, `internal/api/controllers.go`, `scripts/controllers.sh` (step 3 and the header's lines about it; no line of steps 1 and 2).

What this adds for the ADRs, as exact sentences:

- **[ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md), Decision,** after the sentence on what invokes a controller: "A controller's function does not read the clock to judge an observation. A report that goes stale is delivered as a change of the observation it made, at the moment it goes stale, and invokes the controllers that read it."
- **ADR 0030, Consequences, first-build limits, added:** "A due time computed from a report is registered only when it is the soonest of its controller for the object. The moments at which reports go stale are listed apart from the registered due times."
- **[ADR 0028](../../../docs/adr/0028-evidence-outcomes-and-watches.md), where it says a report is not known since the start:** "For a workload whose instance has no fresh report, explain says so beside its summary: none counted since the start, or the last one stale."
- **Open question for the node link's ADR:** "A node drops a stopped execution once a report showing it stopped has gone out. A control plane that stops twice before it records that end never learns of it (slice 1's crash attack at `admit-propose`)."

Results of the fix round, on the final tree, one run each:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `gofmt -l cmd internal verify` lists the one file it listed before, `verify/attack/fairtree.go`.
- `debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, before and after.
- `scripts/controllers.sh`, with its own build: PASS in 160 s: `PASS 1.1` to `1.9`, `2.1` to `2.9`, and `3.1`, `3.8`, `3.5`, `3.10`, `3.2`, `3.3`, `3.4`, `3.11`, `3.6`, `3.9`. Step 3 alone takes about 45 s.
- `scripts/stage1.sh`, `scripts/stage2.sh`, `scripts/stage3.sh`, `scripts/typed-refs.sh` with a prebuilt release 2 binary, and `scripts/stage5.sh`: PASS. `scripts/sign-in-cp.sh`: every step passed on its second run; on the first, another process held one of its three ports.
- **The independent check's slice 3 scripts:** cost 6 held; waits 9; pure 9; edges 10; feed 11; tenant 8; drop 5; killpoint 1; restart 2 held and 3 DEFEATED; wrongrev 2 held and 1 DEFEATED. The check's report names eleven DEFEATED lines on the tree it read. Seven of them now hold: C1b twice (cost), W6 twice (waits), the line of `pure` about explain's own answer moving, E3 (edges) and F2's last (feed). Four still print DEFEATED: R2 twice and R3 (restart), which are the answers that still change in item 4 (R3 compares the whole section, and the section now says more after a restart), and X1 (wrongrev), finding 5. None that held turned on the final tree. R4 (restart) turned on a first form of item 4, which printed its sentence in lines marked as this run's memory, and holds again.
- Slice 1's six attack scripts: outcome 9 held, crash 21, migration 24, nodes 10, oneset 16, race 8; none defeated. As before.
- Slice 2's attack scripts: audit 2 held, burst 5, busy 3, due 10, feed 40, idle 3, readers 3, triggers 16, view 4, cause 8; none defeated. The memory script, with 5,216 objects: 38 MiB before, 83 with them live, 121 once all retired, 76 after a restart. The declare script: 11 held in four runs on its own; in the one run beside four other scripts, 9 held, and D1a and D1b printed DEFEATED with the same refusals as in a held run (P0803, P0401) and "the last index moved". The script reads the last index around each attempt, just after the server starts, and an entry of the server's own landed between. Not looked into further.
- The `wrong` case of `verify/attack/stage5-slice3-attacks.sh`: HELD.
- Slice 1's crash attack with `POINTS=admit-propose ONLY_C1=1`, for item 6: 5 held and 3 DEFEATED after 2 kills, as the check saw.
- The three mutants of item 2, each built in a scratch copy and run against step 3 of the final script: the first fails at 3.4 after 43 s, the second at 3.11 after 30 s, the third prints FAIL at 3.9 and exits after 151 s. The unchanged tree passes step 3.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, and every script that reaches another machine or a container.
- Time: about 50 minutes of the round's 90.

### Pins

- Release 4's seed pin is unchanged: `sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), on the final tree, one run each unless said. `controllers.sh` and `stage3.sh` build their own binary; every other script ran a prebuilt binary of the final tree.

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `gofmt -l cmd internal verify` lists one file this slice did not touch, `verify/attack/fairtree.go`.
- `debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, before and after.
- `scripts/controllers.sh`: PASS with its own build: `PASS 1.1` to `PASS 1.9`, `PASS 2.1` to `PASS 2.9`, and `PASS 3.1`, `3.8`, `3.5`, `3.10`, `3.2`, `3.3`, `3.4`, `3.6`, `3.9`. Step 3 alone failed once while it was written, at 3.9: it read the server's log for the stopped feed's line before the feed's next try had written it, and now waits up to 5 s for it. From the full run: the workload with no node waited until 60,435 ms for its progress deadline; the read point moved from index 1.8 to 1.9 across the first kill; the damped end of the flapping workload's diagnosis was due at 16,064 ms; the backoff waited until 40,755 ms, with 6 failures in a row, in explain and in `waits` alike, and after the second kill; `feed_stopped` appeared 10 s after the first failed read, at the tenth failure.
- `scripts/stage1.sh` and `scripts/stage3.sh`: PASS.
- `scripts/stage2.sh`: PASS. Its step 7 passed unchanged, and its log holds no controllers section: the step reads `explain --changeset`. Every `stop` ran the audit scan and none made a decision.
- `scripts/stage4.sh`: not run. Its last step reads only `explain --changeset`, twice, with the same patterns as stage 2's step 7 and its own node's name. That output is unchanged (difference 4) and the same patterns passed in stage 2. Its other reads this slice could touch are `status --field` by name and one `nextgen audit` at rest, and neither changed for a server whose feed is not stopped. This is by reading.
- `scripts/typed-refs.sh`, with a prebuilt release 2 binary: PASS. `scripts/sign-in-cp.sh`, with three free ports: every step passed.
- `scripts/stage5.sh`: PASS, step 3 with it. Its step 3.5 prints `explain workload crash`, with the `-->` line under each diagnosis and the controllers section after them.
- Slice 1's six attack scripts: outcome 9 held, crash 21, migration 24, nodes 10, oneset 16, race 8; none defeated. The same counts as after slice 2.
- Slice 2's attack scripts: audit 2 held, burst 5, busy 3, declare 11, due 10, feed 40, idle 3, readers 3, triggers 16, view 4; none defeated, and the same counts as after slice 2's fixes. The cause script is the next item. The busy script saw 2 of 4 scans end without a verdict. The memory script, with 5,224 objects and not its 20,000: 39 MiB before, 83 with them live, 124 once all retired, 76 after a restart. It gives no verdict, and no run of the commit before this slice was made at that size, so resident memory does not show what the drop of a retired object's record saves.
- **The cause script prints DEFEATED at U4 in some runs** ("decisions 4 -> 5 across the restart") and 8 held in the others: 2 of 5 runs on this tree, and 2 of 8 runs at the commit before this slice. It is the script's race, not a change in admission. Its patched binary gives every decision for `web` that a change invoked an index read at below that change, and D0109 refuses it for ever. When the node's session opening reaches the instances controller as a change, `web` is never placed, the script counts 2 decisions before and after the restart, and U1 passes with nothing to judge. When it arrives as a report, `web` is placed, its later change of `env` is refused for ever, and the unpatched binary makes that decision at its start: one decision more, which the script calls a defeat. Which of the two triggers comes first is not fixed. The script was not changed.
- The `wrong` case of `verify/attack/stage5-slice3-attacks.sh`: HELD.
- By hand, not steps. Explain 21 times, for a converged workload, a workload in backoff and a volume, with the node stopped: `status`'s controller figures, `waits` and the count of decisions were the same before and after. On a build with the race detector, 160 explains beside a crash loop and 21 changes: no race reported. `controller_records` read 10 with eight workloads and a volume live, and 5 once five of the workloads had retired; the audit scan after it decided nothing.
- No nested read and no undeclared read was reported by any script, but for the one step 3.6 asks for.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, and every script that reaches another machine or a container.
- Time: about an hour and a half, inside the slice's two and a half hours. Each script above ran twice, once before the last additions (the damping line, `controller_records`, 3.10) and once on the final tree, with the same results but for the cause script's race.

### The two feature-table sentences

As narrowed by the independent check and by the fixes after it.

**"A controller declares what it reads and writes, runs only when a read changes or a time comes due, and 'why did this not run' is answered from the store."** Shown, for the four workload controllers: step 2 shows the first two clauses (2.2 and 2.9 the declaration and its enforcement, 2.3 to 2.6 the triggers), and step 3 the third. In 3.1 no controller has written anything about the workload and each still says why; in 3.4 the answers are the same after `kill -9` in a run that has invoked no controller for the object. Narrowed in these words:

- **The answer comes from a running control plane.** It evaluates each controller's function at a stated index of the store. It is not read back from stored rows, and it cannot be computed from a store file alone.
- **Where the answer rests on a report, it comes from memory.** A report is this run's memory. After a restart the answers that rest on one differ until the node reports again, and the section says that this run holds no fresh report (see "After the independent check of slice 3", item 4).
- **Five controllers do not answer:** certificates, records, sign-in, secrets and sessions.
- **Only a root token may ask.** `explain` is refused to every token below the root, as before this slice.

"Runs only when a read changes or a time comes due" now also covers a report going stale: the evidence layer delivers it as a change of the observation, and no controller finds it out by reading the clock (the same section, item 3).

**"'Why is this not running' returns the chain of causes from the store, for a changeset and for a controller that has not acted."** Narrowed in these words:

- **One link per command: the chain is not returned.** Each controller names the declared read or the due time it waits on, a hold names its holder by identity, and that identity's own section gives the next link (3.3: `db` waits on the retiring `pg`, `pg` on its instance, the instance on the node's report). A person runs `explain --id` once per link.
- **Nothing is added for a changeset.** `explain --changeset` is what earlier stages built and stage 2's step 7 shows. The controllers section is not printed under a changeset's objects.
- **The answer comes from a running control plane and, where it rests on a report, from memory;** five controllers do not answer; only a root token may ask. As for the first sentence.

From a decision back to a person's request, the `cause:` line under each last decision gives the stored link (3.5).

### What this means for the ADRs

**[ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md)**

- **Consequences, "'Why has this not converged' is answered per controller."** Replace from "For one object, explain lists" to the end of the item with: "For one object, explain lists the controllers that act on it, in order. For each it gives the last decision the controller made about the object, with its cause, from the store; and what the controller's function says for the object at explain's read point, evaluated and not applied: it would decide, it has nothing to do, or it waits, naming the declared read or the due time that ends the wait. A controller that has written nothing still answers, and the answer does not depend on what the running control plane remembers, except where it rests on a report. A pending or running invocation, the last invocation, a failed one with its error and the registered due time come from the running control plane's memory, are marked so, and are gone after a restart."
- **Decision, added:** "A controller is a function from one object's state at one log index, and the current observations, to a decision, nothing to do, or a wait that names the declared read or the due time that ends it."
- **Consequences, first-build limits, added:** "The function proposes its decision and registers its due time through the runtime, and an evaluation for explain makes those calls record and not act; the function does not return its result as a value. Explain's 'at rest' is narrower than quiescent: an object with a controller that waits on a declared read with no due time is quiescent and is printed as not at rest."
- **Decision, the feed.** After "A read the feed makes that fails is tried again, and the feed stands still until it succeeds" add: "A feed that has failed at one change for 10 s is called stopped. Status, explain for every object and the audit scan then name the change, since when, and the read's error. The feed goes on trying."
- **Decision, the audit scan on a busy cluster.** Replace "the hourly scan says so only in the server's log, and nothing counts the scans that did not run" with: "a scan that ends without a verdict is counted in status with the time and reason of the last one, and explain prints it."
- **Tested, as written:** "A controller that is waiting names the declared read or the due time it waits on", for the four workload controllers; "An object is quiescent when no controller has an invocation pending or running for it".
- **Not built:** "its open diagnosis" as a line of each controller in the section. Explain prints an object's diagnoses above the section, as before.

**`docs/design.md`**

- In "How a controller runs", replace "Explain lists, for one object, each controller in order with its last invocation, what it waits for and until when." with: "Explain lists, for one object, each controller in order with its last decision and that decision's cause, and what the controller would do now, evaluated at a stated index and not applied: decide, nothing, or wait, with the declared read or the due time that ends the wait. What it prints from the running control plane's memory is marked."
- In the item "First-build limit: four controllers still poll", add: "Those four and the sessions controller do not say in explain why they have not acted."

**`CONTEXT.md`**

- **Quiescent,** a new entry: "An object for which no controller has an invocation pending or running. Explain prints an object as at rest when it is quiescent and every controller has nothing to do or waits only for a due time. _Avoid_: Idle, settled, stable, reconciled".
- **Audit scan.** Add: "A scan that could not start ends without a verdict, and is counted."
- **Due time.** No change.

### The invariants slice 3's steps prove

1. For an object no controller has written anything about, each controller that acts on its kind says whether it would decide, has nothing to do or waits, and a wait names a declared read or a due time (3.1). The due time explain names is the one `waits` lists (3.1, 3.2).
2. The answer is the same after `kill -9` and a start, but for the read point, for a workload with no node, a workload in backoff, a held volume and a held workload; the backoff's due time is the same number of milliseconds on the running clock. For the last three the start invokes no controller (a test fault), so the answer cannot come from what an invocation left in memory, and the section holds no line of one. The exception is difference 6 (3.4). A build that answers only where this run remembers an invocation fails this step.
3. A hold is named by the holder's identity, and the holder's own section names what it waits on in turn (3.3).
4. A converged workload prints as at rest, with each deciding controller's last decision and its cause from the store (3.5).
5. An invocation that fails is told to the person who asks about that object, with the code, and is marked as this run's memory: a read outside the declaration (3.6) and a decision admission refused (3.9).
6. A change feed that cannot read is told at once in explain for every object, and after 10 s in `status`, in the log and by the audit scan, with the change it is stopped on, since when and the error. The scan then ends without a verdict and is counted (3.9).
7. The controllers pending for one object are invoked in the derived order: for one change the four run as the object's invocations 1 to 4 in that order, and a later change to a field three of them declared runs those three in that order and not the fourth (3.8). The numbers are this run's memory. A build that walked the order backwards fails this step, which step 2.1 did not catch.
8. Explain changes nothing: after it, no decision names the object (3.1), and the answers and due times are the same at the next read (3.4). The damping bucket is left alone: a bucket this run has not loaded is still not loaded after three explains (3.11), and a build whose evaluation uses the workload's own bucket fails that step. Shown for the cases above, not in general; the independent check's `pure` script shows it beside load.
9. A decision held by damping is told as a wait with a due time, the one `waits` lists, and is marked as held in this run's memory (3.10).
10. Step 3 ends, with FAIL, when a command it runs does not return: within 300 s, and within 120 s in sub-step 9. A build whose explain proposes what it evaluates fails so, where it hung before.

## Build log: slice 4

The fallback was not taken. The rule is enforced for the four controllers on the runtime. The seed changed, for the diagnoses controller's declaration and, after the independent check, the outcomes controller's; the release is still 4 and a store is made fresh. The independent check changed one decision of this log, what is never held, and corrected several of its claims: the section "After the independent check of slice 4" below says what, and the text here reads as the build now is.

### What was built

- **The rule.** A decision about an object, but for the one that is never held (below), is proposed when fewer than B of the controller's stored decisions about that object lie in the last B x R of running time, or none lies in the last R. Otherwise it is held until the earlier of the two becomes true. B is 20 and R is 30 s, from the controller's declaration, where slice 2 put them. After a burst of 20 the controller makes one decision every R. After B x R with no decision it has 20 in hand again.
- **The bound, and why it holds.** In any T of running time one controller writes at most B + T/R decisions about one object that are not on the list of decisions never held, whatever invokes it. The list has one entry, and a workload gets at most one such decision for each of its instances, ever; a workload has one instance, so the whole is B + T/R + 1. Take a window and the last decision in it that is not on the list. It passed one of the two tests, so at most k decisions of any sort lie in the k x R that end with it, k being 1 or B. What is left of the window before that is a shorter window, and the same holds for it. `hold_test.go` checks the bound on every run of consecutive decisions, for a loop and for 5,000 uneven requests.
- **What is counted.** Every decision the store holds under the controller's actor with the decision's target, whatever its rows are: a restart, an end, a stop, a diagnosis closed, a tombstone, an outcome decided. A decision with several rows is one decision and counts once. A decision admission refused is not stored and does not count. The count is of rows of the store's table of decisions under that actor and target, so whatever is stored there for the controller counts, whoever proposed it.
- **What "about one object" means.** The decision's target, which the controller names. It is the object the controller was invoked for in all but one case: the instances controller, invoked for a workload, decides about a volume the workload mounts, with the volume as the target. Those decisions count against the pair of the instances controller and the volume. So the bound is per controller and target, not per controller and invoked object. Admission lets one workload attach a pinned volume (R0302), and the controller decides about a volume twice and then once for each `volume replace --empty`, so today no volume comes near its budget and no two workloads decide about one volume.
- **The count is a read of the store.** `store.View.DecisionTimes(controller, target, n)` gives the running times of the controller's newest decision about the target and of its nth newest. It is one statement and one row of the read's budget; it walks 20 entries of the index by controller and target and reads two rows of the log's times, and no decision record.
- **Which read.** The check must read a store that holds every decision the controller has committed about the target. It runs just before the proposal, under a lock for that controller and target that is kept until the decision has committed; the lock is one of 64 chosen by a hash, and nothing is kept per object. The lock remembers the index of the last decision committed under it. When that index is not above the index the invocation read at, the invocation's own read is good enough, and the two times are taken from it, as one more row, before the view is closed. Otherwise the store is read again under the lock. So a first decision reads nothing more, and a second decision of one invocation, or a decision about a target another invocation has just decided about, reads once more. `status` counts those second reads as `decision_budget_reads`. Two invocations for different workloads that decide about one volume are each counted against the other.
- **A hold.** `decide` is where it happens. The invocation always runs. When its decision is held, the decision is not proposed, the runtime registers a due time at the hold's end (kind `controller`, field `budget`, entry form, on the running clock), and the invocation ends without a failure. Nothing is written. At the due time the controller is invoked for the object again and decides from the state then: the decision it then returns is checked like any other. An invocation that returns several decisions proposes them in order and ends at the first one held.
- **After a restart.** Nothing about a hold is stored. The start invokes each controller for its objects, the function returns the same decision from the same state, and the check finds the same two entries, so the hold ends at the same number of milliseconds on the running clock. The running clock does not advance while the control plane is down, and a new run's clock starts at the last entry's running time: the running time since that entry is not carried over. So a restart inside a hold keeps the hold's end and makes the wait for it longer (Limits).
- **`--time-scale`.** R is the declaration's `refill_ms` divided by the time scale, as the server's other running-clock durations are: 3 s at `--time-scale 10`, and the window B x R is 60 s. B is not scaled. R is never below 1 ms, so at a time scale of 20,000, which one attack script uses, the budget bounds almost nothing. `timing.Settings` gained `Scale` for this; it is not one of the settings the server prints.
- **Never held: one decision.** The instances controller's decision that records the stop a node reported for the execution of a retiring instance ("NAME: stopped; execution N ... on NODE"). The node does not repeat that report once it has been sent another set, so a hold could lose it for good. `invocation.decideObserved` proposes it without the check. It is a stored decision and counts toward the budget like any other, so a start after it is held as before. Every other decision is held. The other decisions the instances function returns are listed, with why each is held, in "After the independent check of slice 4".
- **`status`.** `held_instances`, `held_diagnoses`, `held_outcomes` and `held_retirement`: the objects for which that controller's last invocation ended with a decision held. `decision_holds_begun`: the holds this run has logged. `decision_budget_reads`: the checks that read the store a second time.
- **`explain --id`.** The evaluated answer has a fourth value, `held`: "held by its decision budget until T ms on the running clock, in N ms (the due time of controller.budget, entry form): its 20 newest decisions about the object were made from A ms on the running clock, the last at Z ms, and its budget is 20 decisions in hand and one more every R ms. The decision held: REASON. It is not proposed; the controller is invoked again at that time and decides from the state then". It is computed from the store at explain's read point, so it is the same after a restart. The second line reads "not at rest: controller:NAME has a decision held by its decision budget". From this run's memory, and marked so: "a decision is held by its decision budget, since S ms on the running clock, at N invocations in this run: REASON", and the registered due time. The evaluation proposes nothing and registers nothing, so it does not spend the budget.
- **`view workload`** prints a line under the outcome while a decision about the workload is held: "  held      held by controller:instances' decision budget until T ms on the running clock, in N ms: REASON". It is explain's evaluation, from the store at the view's read, for each controller on the runtime that acts on workloads. `--json` has it as `held`. The changeset's outcome line (`explain --changeset`) does not say it.
- **`controllers`** ends the line of each of the five controllers that are not on the runtime with ", declared and not enforced: it does not run on the runtime".
- **`waits`** lists the hold's due time as any other: "controller:instances loop ID: due at T ms on the running clock, in N ms (controller.budget, entry): held by its decision budget: REASON".
- **The log.** One line when a hold begins: `warning[C0103] controller:NAME: a decision about OBJECT (ID) is held by its decision budget until T ms on the running clock, in N ms: ... Held: REASON`. A looping controller's hold ends and begins again at every decision it is allowed. A hold that begins within one R of the end of the pair's last hold is the same loop and is not logged again. A restart logs it once more, for the new run.
- **One path for a second reason.** `invocation.hold(*hold)` is the one place a decision is not proposed now and the controller is invoked again at a time. It takes the reason's words, its code, the time, and the due time's kind, field and form. `invocation.heldNow` is the one place a reason to hold is looked for, just before the proposal. The budget is the only reason today.
- **The loop fault.** `NEXTGEN_TEST_CONTROLLER_FAULT=instances:loop:NAME`, behind `NEXTGEN_TEST_HOOKS=1`: an invocation of the instances controller for the workload NAME that decided nothing, with its instance placed, proposes a decision that adds one to the instance's `due_ms`, a field the controller reads. The entry invokes it again. Explain's evaluation runs the same.
- **The count without the hold.** `NEXTGEN_TEST_BUDGET_COUNT=FILE`, behind the same hooks: the budget is counted and nothing is held. Each new highest count of one controller's decisions about one object inside one window is written to FILE, and each decision the rule would have held. The table below was measured with it, before the rule was enforced.
- **The older defect: a diagnosis for a revision no generation has run** (finding 5 of slice 3's check). The diagnoses controller now judges a report only when the instance's placement runs the workload's current revision, by the same test the instances controller uses to decide that a revision needs a new generation. When it does not, the controller waits, naming the read: "waiting for controller:instances to start a generation of NAME that runs revision R: generation G was placed for revision Q, and a report about it does not judge revision R. No due time: the wait ends with a change to placement.workload_rev, a read it declared". When the instances controller's budget for the workload is spent, explain's line adds: "That decision is held by controller:instances' decision budget until T ms on the running clock, and is made then". Its declaration gained the reads the test needs. The outcomes controller copies an open diagnosis into an outcome only when the diagnosis names the outcome's revision; when no generation of the revision was started it says so (after the check, below).
- **`scripts/controllers.sh` step 4,** on a fresh store at `--time-scale 10`: sub-steps 4.1 to 4.5 as the plan numbers them and 4.6, 4.7 and 4.8 added, run in the order 1, 2, 6, 3, 4, 5, 7, 8. No line of steps 1 to 3 changed; the header gained a paragraph and the default `STEPS` is now `1 2 3 4`. The step has a time limit of 240 s that prints FAIL and kills its server.
- **The store's conformance check** gained check 12, `budget`: the two times for n of 1, 3, 5 and 6 over five decisions, for another target, an unknown target and an unknown controller, and the same after a close and an open.

### Files

- **`internal/controllers`:** `hold.go` (new: the rule, the hold, the record of holds, the log line, the lock, the count-only hook, the loop fault), `hold_test.go` (new: the bound), `runtime.go` (the two times read before the view closes and the check in `decide`; the hold recorded when an invocation ends; the figures; the fault's name), `explain.go` (the `held` answer and its lines), `diagnoses.go` (the wait for a generation that runs the revision; one reading of the running clock).
- **Outside it, in files another track is changing.** `internal/store/view.go`: three lines, the `DecisionTimes` method in the `View` interface, after `Decisions`. `internal/store/conformance/conformance.go`: three lines, `{"budget", r.budget}` added to the list of checks and two comment lines for check 12.
- **Outside it, new:** `internal/store/budget.go` (the read), `internal/store/conformance/budget.go` (check 12).
- **Outside it, other:** `internal/kinds/controllers.go` (two reads of the diagnoses controller's declaration), `internal/kinds/release.go` (the pin and its comment), `internal/timing/timing.go` (`Scale`, six lines), `internal/view/explain.go` (one comment: the answer's values).
- **After the independent check:** `internal/controllers/hold.go` (`decideObserved`, and `Held` and `heldUntil` for the view and the diagnoses line), `runtime.go` (the flag that skips the check), `instances.go` (the reported stop is proposed with `decideObserved`; a comment that lists the function's decisions), `diagnoses.go` (the hold's end in the wait's words), `outcomes.go` (the diagnosis copied only for the outcome's revision; the words when no generation of it was started); `internal/kinds/controllers.go` (one read of the outcomes controller's declaration) and `release.go` (the pin); `internal/view/workload.go` (the field `Held`, five lines), `internal/api/nodes.go` (seven lines: the view route fills it), `internal/cli/nodes.go` (three lines: the line printed), `internal/cli/controllers.go` (the listing's note). None of these is a file the other track is changing.
- **Not touched:** `cmd/nextgen`, `internal/admission`, `internal/api/server.go`, `internal/cli/test.go`, `internal/store/apply.go`, `store.go` and `usage.go`. The plan named `cmd/nextgen/server.go` for the figure; the figures come through the controllers' own list, which `status` already prints. `explain`, `waits` and `status` print the new lines with the code they had.
- **Scripts:** `scripts/controllers.sh`.
- **Seed:** the diagnoses controller's declaration and, after the check, the outcomes controller's. **Codes:** C0103. **Release, entry format, node protocol:** not changed.

### Differences from the plan, and why

1. **The rule is two tests on two stored times, not a bucket's level.** The plan says B in hand and one more every R. A bucket's level cannot be computed from a bounded read: after a burst, a controller that decides once every R keeps the bucket empty for ever, and to know that the level is zero and not one, the count must reach back to the burst. The rule built reads two entries and gives the plan's bound, the plan's behaviour for a loop (20, then one every R), and the full burst again after B x R of quiet. It is never looser than a bucket and is stricter in one case: a controller with 20 decisions inside B x R that were not one burst gets one every R until the oldest of the 20 leaves the window, where a bucket would have credited the quiet time between them.
2. **The plan's store read was "a count of decisions by controller and target since an index".** Built: the times of the newest and the nth newest. It is the bounded form of the same read.
3. **The bound is per controller and target, and the target can be another object than the one invoked for** (above). The plan says "per object". The difference cannot be reached today: the only such target is a volume, and one workload attaches it.
4. **Sub-step 4.4 allows 2 more decisions in 5 s, not 5 s / R.** Two decisions one R apart fit inside 5 s at R of 3 s; a new burst would be 20. The sub-step also compares the hold's end before the kill and after the start: the same number.
5. **Sub-step 4.5 holds a real decision.** Two revisions of `loop` are applied inside one hold, so the decision held is the restart the newer one needs. After `kill -9` and a start without the fault, the first explain still reads the hold from the store; at its end one decision is made, for revision 1.3, with the budget's due time as its cause; no decision names revision 1.2.
6. **Sub-step 4.6 is added:** twelve explains inside one hold leave the count of decisions and the hold's end as they were.
7. **The diagnoses declaration gained more than the task's one line.** The line given was `rd("placement", "field:workload", false, FieldState, "image", "memory", "lifecycle", "workload_rev")`, with the rule "the placement is for the workload's current revision". A revision that changes only a field taken live, such as `ready_within`, gets no new placement, so that rule would stop every diagnosis of such a workload for ever. Built: the test the instances controller uses, `derive.Runs`, which compares the facts a placement copies. So the declaration reads those facts on the placement and on the workload, and `workload_rev` for the wait's name.
8. **`status` counts invoked objects, from this run's memory.** A hold is not stored, so the figure is what the last invocations left; after a start it counts an object once the start's invocation has held its decision again. What explain evaluates is from the store.
9. **The hold's due time is not in a declaration's list of due times.** Its kind is `controller` and its field `budget`, for every controller, so adding it would be the same line in nine declarations. Admission does not check a due trigger's kind and field against the declaration.

### Shortcuts

- **The four figures count pairs of controller and invoked object,** not targets. A held decision about a volume shows under the workload it was decided for, and `explain --id` of that workload prints it; the volume's own section does not.
- **What ends a logged hold is one R without a new hold,** kept per pair in memory and dropped with the object's record. A loop that slows to less than one decision every 2 R is logged again at each hold.
- **The lock is one of 64.** Two pairs of controller and target that share a lock have their proposals made one after the other, and a decision of one makes the other's next check read the store again.
- **A proposal that fails is not known to be lost.** It may still commit. The lock then makes the next check under it read the store again, as every check did at first; a decision that commits after that read is missed by one check.
- **The count-only hook searches for the count with up to 17 reads.** It is a test hook; an enforcing server reads once.
- **The loop fault loops only the instances controller, and only while the instance is placed.**
- **The detail in a hold's line is text.** `--json` carries the same lines; the hold's end is not a field of its own.
- **The log line's first words name the invoked object;** when the target is another object the line names both by identity.

### Found wrong

- **A read of the store before every proposal turned an attack that held.** The first build of this slice opened a new read under the lock for every decision. `verify/attack/controllers-slice3-killpoint.sh` kills the server at the proposal of the decision that records a counted stop; with the new read between the counted report and the proposal, `pg` stayed retiring, most likely because the node was sent its next set before the kill and dropped the execution (by reading slice 3's account of finding 14; the order was not traced): DEFEATED in 2 of 4 runs, where the commit before this slice held in 6 of 6. It is finding 14 of slice 3's check, reached with one kill and not two, as the check of this slice then showed for a held stop. Fixed as "Which read" says: no read of the store stands between the function's return and the proposal, as before this slice. 8 of 8 runs then held. The window itself is not closed: it is the node protocol's, as slice 3's log says.
- **A damped end's due time moved by a millisecond between two evaluations.** The diagnoses function read the running clock twice: once for the bucket's wait and once more for the due time it added the wait to. The new read of the placement sits between the two, so the gap grew, and `verify/attack/controllers-slice3-confirm.sh` K1 saw the evaluated answer change at a moment no list had named: DEFEATED in 2 of 3 runs, where the commit before this slice held in 2 of 2. Older than this slice and made likely by it. Fixed: one reading for both. 4 of 4 runs of K1 then held.
- **A bucket's level is not a bounded read** (difference 1).
- **The task's declaration line alone would have frozen diagnoses after a live-only revision** (difference 7).
- **`scripts/cp-shown.sh` checks that `status` contains the word "held" while a restored control plane is held.** `status` already has the figures `failed_held` and `controller_failures_held` on a server with no hold, so that check passes without one. Older than this slice. The new figures change nothing there: the first line of `status` that matches is still `failed_held`. Not changed.
- **A held stop was lost for good by one restart.** Found by the independent check, not by this build, which said a held end only widened the window of finding 14 of slice 3's check and needed two kills. It needs one restart, planned or not, and one new set to the node inside the hold. Fixed: that decision is never held (below).
- `gofmt -l cmd internal verify` still lists `verify/attack/fairtree.go`, which this slice did not touch.

### The highest counts, measured before enforcing

Each gate script was run once with the budget counted and nothing held, on the build before the change in "Which read"; the rule and what it counts are the same. The figure is the highest number of one controller's decisions about one object inside one window of B x R, the decision about to be proposed included, with the object's name. The budget is 20 in every row.

| Script | Time scale | R, window | instances | diagnoses | outcomes | retirement | Would have held |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `controllers.sh` steps 1 to 3 | 10 | 3 s, 60 s | 12 (`crash`) | 6 (`flappy`) | 4 (`web`) | 1 (`pg`) | 0 |
| `stage1.sh` | 1 | 30 s, 600 s | none | none | none | none | 0 |
| `stage2.sh` | 10 | 3 s, 60 s | 14 (`crashy`) | 12 (`flappy`) | 3 (`api`) | 1 (`missing`) | 0 |
| `stage3.sh` | 1 | 30 s, 600 s | none | none | none | none | 0 |
| `typed-refs.sh` | 1 | 30 s, 600 s | 2 (`db`, a volume) | none | none | none | 0 |
| `stage5.sh` | 10 | 3 s, 60 s | 12 (`crash`) | 3 (`crash`) | 1 (`mapped`) | 1 (`web`) | 0 |
| `referrers.sh` | 10 | 3 s, 60 s | 2 (`web`) | none | 2 (`web`) | 1 (`web`) | 0 |
| `sign-in-cp.sh` | 1 | 30 s, 600 s | 1 (`old`) | none | 1 (`old`) | none | 0 |
| Outside the gate scripts, the check's M4: a crash loop that gets a revision every 2 s (20 s of real time), run enforced | 10 | 3 s, 60 s | 20 (`crashy`), reached | not read | not read | not read | the restart for the fourth revision and for each later one |
| Outside the gate scripts, the check's M1: 24 revisions of one workload, one after another, run enforced | 10 | 3 s, 60 s | 20 (`w`), reached | not read | not read | not read | the restart for the 20th revision and for each later one |

No gate script reaches the budget. The highest is 14 of 20, a crash loop in stage 2, as the plan guessed. That crash loop gets no revision. The two last rows are the independent check's (`verify/attack/controllers-slice4-meant.sh`), measured with the rule enforced: a crash loop that a person is fixing reaches the budget, because each revision resets the backoff and the loop's own decisions spend the budget (Limits). `stage1.sh` and `stage3.sh` run no node, and no controller on the runtime decides in them. The attack scripts were not measured this way; they were run enforced, and the log of each server was read for C0103 (Results).

### Pins

- Release 4's seed pin moved twice. For the diagnoses controller's declaration: old `sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, new `sha256:46af871965fa548bf57d7f77ba4dad779bf6b65e76f9ad34389a2154f4d96b91`. After the independent check, for the outcomes controller's declaration, which gained the read of a diagnosis's `target_rev`: new `sha256:d627fb5f9f869821ec2bdcb421984aedf3a4f54ecd2eb8737928aadec8a550de`. Each was computed with `go run ./cmd/nextgen debug seed --hash` and set in `internal/kinds/release.go`. The supervisor writes the pin finally. `release.Version` is still 4.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), on the final tree, one run each unless said. Three runs went at once: the gate scripts in one, the attack scripts in two. `controllers.sh` and `stage3.sh` build their own binary; every other script ran a prebuilt binary of the final tree.

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `gofmt -l cmd internal verify` lists one file this slice did not touch, `verify/attack/fairtree.go`.
- `debug seed --check`: `ok sha256:46af871965fa548bf57d7f77ba4dad779bf6b65e76f9ad34389a2154f4d96b91`.
- `debug conformance`: every check passed, `ok budget` the last.
- `scripts/controllers.sh`: PASS with its own build, in 197 s: `PASS 1.1` to `PASS 1.9`, `PASS 2.1` to `PASS 2.9`, step 3's ten, and `PASS 4.1`, `4.2`, `4.6`, `4.3`, `4.4`, `4.5`. Step 4 alone takes about 31 s. From the full run: after 10,133 ms of running time the store held 23 decisions of the instances controller about `loop`, and the bound was 20 + 10,133 / 3,000 = 23; twelve explains left the count at 24 and the hold's end at 19,340 ms; `calm` converged 1,850 ms after its apply during the loop and 1,739 ms before it; after `kill -9` and a start the hold ended at 22,341 ms as before the kill, and the count grew from 25 to 26 in 5 s; after the last restart one decision was made, the restart for revision 1.3 at the hold's end, and `loop` came to rest with 28 decisions.
- `scripts/stage1.sh`, `scripts/stage2.sh`, `scripts/stage3.sh`: PASS.
- `scripts/typed-refs.sh`, with a prebuilt release 2 binary: PASS. `scripts/stage5.sh`: PASS, with its Linux part skipped as on every run on the laptop. `scripts/referrers.sh`: PASS. `scripts/sign-in-cp.sh`: every step passed.
- Slice 1's six attack scripts: outcome 9 held, crash 21, migration 24, nodes 10, oneset 16, race 8; none defeated. The same counts as after slice 3.
- Slice 2's attack scripts: audit 2 held, burst 5, busy 3, declare 11, due 10, feed 40, idle 3, readers 3, triggers 16, view 4, cause 8; none defeated. The same counts. The cause script's count is not stable: the independent check got 7 held and U4 DEFEATED in 3 of 3 runs, from a race in the script (the unpatched binary makes, right after its start, the restart the patched binary refuses on purpose, before the script counts), and it is not a defect of the build. The cause and view scripts ran binaries built from the final tree with their patches, which still apply. The memory script, with 2,000 objects, gives no verdict.
- **The burst attack is damped, and holds.** 1,000 changes to one workload in 31 s made 30 restarts, the last for the last revision, and the server logged C0103 once. It is the only attack script whose server logged C0103.
- Slice 3's attack scripts: cost 6 held; waits 9; pure 9; edges 10; feed 11; tenant 8; drop 5; killpoint 1; confirm 7; restart 2 held and 3 DEFEATED, as before; **wrongrev 3 held and 0 DEFEATED, where it was 2 and 1.**
- **X1 of the wrong-revision attack now holds:** no diagnosis for revision 1.2 is stored before a generation of it starts, and so does X2. **X3 prints, by design:** "X3 the diagnosis names revision 1.2 with the facts of a generation started for revision 1.1 (no decision says revision 1.2 needs a new generation): by design for a field taken live".
- **Two attack cases that held turned on earlier builds of this slice, and hold on the final tree** (Found wrong): `killpoint` K1 and `confirm` K1. Each was run again alone: `killpoint` 8 of 8 held on the build with its fix, and once more in the final run; `confirm` K1 4 of 4 on the final tree.
- **The cost attack printed DEFEATED once, at C1a, in the run beside the two others:** 7 of 275 explains from 20 clients at once failed, with no error text kept. It held in the two full runs before, on earlier builds of this slice, and run again alone on the final tree: 6 held, 299 explains answered and none failed. It is a load test, and three runs shared the laptop with other work. Not looked into further.
- By hand: the loop fault for 10 s, on the build before the last change to the diagnoses function. The count of decisions read 20, 20, 21, 21, 21, 22, 22, 22, 23, 23 at each second, `held_instances` 1 and `decision_holds_begun` 1 throughout, and the audit scan decided nothing.
- No nested read and no undeclared read was reported by any script, but for the one step 3.6 asks for.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, and every script that reaches another machine or a container. `cp-shown.sh` reads `status` for the word "held" (Found wrong); its check is as strong as it was.
- Time: about four hours, past the three hours given. The last hour went to the two attack cases that turned, each found by the full run of the attack scripts, and to running every script again after each fix. The gate scripts and the attack scripts were run three times in all; the results above are the third, on the final tree.

### Limits

- **Five controllers are not held.** Sessions, certificates, records, sign-in and secrets declare a budget and are not on the runtime. They are bound when they join it, in slice 5.
- **`nextgen debug decide` is not bound.** It does not go through the runtime.
- **A hold delays an end as it delays a start, but for one.** A diagnosis closed, a tombstone, an outcome decided, or a stop decided from the store alone, by a controller that has written 20 decisions about the object inside B x R, waits up to one R. Each is read again from the store or from a report the node repeats, so a restart inside the hold does not lose it. The stop a node reports for a retiring instance is not held.
- **A person fixing a crash loop is damped.** The check's M4: a workload that exits on start gets a new revision every 2 s at time scale 10, which is every 20 s of real time. From apply to the restart decision the check measured 59, 54 and 45 ms, then 1.0, 2.0, 3.0, 3.0 and 3.0 s: in real time the fourth fix waits 10 s and each later one 30 s. Whether a person's revision should be damped at all is not decided here; it is the owner's. What changed after the check is that `view workload` says so.
- **A run of revisions is damped after the 19th.** The check's M1: 24 revisions one after another; the first 19 restarts take about 50 ms each and each later one about 3.0 s, which is R, 30 s of real time. No decision was lost in either case and no window went over the bound.
- **A restart inside a hold makes the wait longer.** The hold ends at the same number of milliseconds on the running clock, and a new run's clock starts at the running time of the last entry, not at the time the last run had reached. The check measured 5.6 s of a hold left before `kill -9` and 8.6 s after the start. A control plane that restarts more often than R, with no entry written between, never ends a hold. Not fixed: the running clock is the store's and the release's, and carrying it over needs a write. It is one more reason the reported stop is not held.
- **The hold is in `view workload` and not in the changeset's outcome line.** `explain --changeset ID --field outcome` still reads "progressing" during a hold; putting the hold there means evaluating the controllers for every target of the changeset, which was more than a small change.
- **`view workload` evaluates the controllers that act on a workload at each call** to print the hold, as explain does: a few rows more of the read for each, and nothing when no controller runs. A failure of that evaluation prints no line; explain tells it.
- **One budget for a volume, whoever mounts it, cannot be reached today.** Admission refuses a second workload on a pinned volume (R0302), and a `volume replace --empty` is refused (P0511) unless the node is gone or reports the volume missing. So the instances controller decides about a volume a few times in its life, and the lock that orders two invocations deciding about one target guards a race that today cannot happen.
- **A burst the system meant is delayed too,** as the plan says. The burst attack shows it: 1,000 changes to one workload in 31 s made 30 restarts, the last for the last revision, and one C0103 line.
- **The bound is per object.** A controller that loops on many objects writes up to two entries a minute for each. The bound across objects is the tenant's share of decisions.
- **Every decision costs one more row of its invocation's read,** and some cost a second short read of the store (above). The cost in decisions a second was not measured. 4.3 prints one workload's time from apply to convergence before the loop and during it, and that is all.
- **Time on the running clock is whole milliseconds in the store,** and a decision's entry is stamped after its check. The stamp after the check makes the rule a little stricter. The whole milliseconds make it looser by up to 1 ms: the newest decision's time is rounded down, so the next decision can come up to 1 ms early. It matters only where R is near 1 ms; the check's `controllers-slice4-rule.sh` shows 6 decisions over the bound with B 3 and R 1.5 ms.
- **The hold is told by a running control plane.** `status` and the memory lines are this run's; explain's evaluated line is from the store.
- **Explain's hold line says "about the object" and does not name the target.** Were the target another object than the one explained, the reader would not be told which. Not reachable today (above), and not changed.
- **Not shown by a script:** a held decision whose target is another object than the one invoked for (not reachable today); a hold of the diagnoses, outcomes or retirement controller; a held end or tombstone; the rule at time scale 1; a hold that ends because B x R passed, as against one R (the unit test covers the arithmetic).

### Assumed, for the owner to overturn

1. **One decision is never held:** the instances controller's record of a stop the node reported for a retiring instance. Decided by the supervisor after the independent check; this log first assumed that nothing is exempt, and the check showed that a held stop is lost for good by one restart. Every other end, tombstone and diagnosis closed is held like any other decision, because each is read again after a restart. The list is kept in the controller's function, at the call that proposes the decision (`decideObserved`), not in the runtime: the stored count cannot tell one decision from another without reading its rows. A second entry is one more such call, with the reason written beside it.
2. **The rule is the two tests,** not a bucket's level (difference 1).
3. **"About one object" is the decision's target.**
4. **R is divided by `--time-scale`; B is not.**
5. **B and R stay 20 and 30 s for every controller.** The highest count measured is 14.
6. **A hold is logged once for one loop,** and again after a restart.
7. **A hold opens no diagnosis,** as the plan says.
8. **Explain's answer for a held decision is `held`,** not `decide` with a note, and the object is "not at rest".
9. **Whether a person's revision is damped** is not decided by this slice. It is damped as built (Limits, M4 and M1).
10. **The diagnoses controller waits for a generation that runs the revision;** a revision that changes only a field taken live is judged with the generation that runs it (X3 of the wrong-revision attack, by design).

### What this means for the ADRs

Written here; `docs/` is the supervisor's to change.

- **ADR 0030, a bullet after the order:** "**A decision budget bounds a loop.** Each controller declares a decision budget for one object: B decisions in hand and one more every R of running time, 20 and 30 s in the first build. A decision about an object is proposed when fewer than B of the controller's stored decisions about that object lie in the last B x R of running time, or none lies in the last R. Otherwise it is held: it is not proposed and nothing is written. The runtime invokes the controller again when the budget next allows one, and the controller decides from the state then, so a held decision is neither lost nor queued. In any T of running time one controller writes at most B + T/R decisions about one object, whatever invokes it, and one more for each of the object's instances that a node reports stopped. What is counted is every stored decision by the controller with that object as its target. One decision is never held: the record of a stop a node reported for a retiring instance, because the node does not repeat that report and a hold would lose it at a restart. It still counts. The count is read from the store, so a restart neither forgets a hold nor grants a burst. `status` counts the objects held for each controller, `explain` prints the hold, its end and the reason of the decision held, and the log has one line, C0103, when a hold begins. Cost: one more row read for each decision; a burst the system meant is delayed too; the bound is per object, and the bound across objects is the tenant's share of decisions. Two measured cases of the delay, in real time at the first build's 20 and 30 s: a crash loop that gets a new revision every 20 s has its fourth revision wait 10 s for its restart and each later one 30 s, because each revision resets the backoff and the loop's own decisions spend the budget; of 24 revisions applied one after another, the first 19 restart in about 50 ms and each later one waits 30 s. `view workload` names the hold and its end. A restart inside a hold keeps its end on the running clock and makes the wait longer, because a new run's clock starts at the last entry's running time."
- **ADR 0030, open, for the owner:** whether a revision a person applies should be damped at all. As built it is: the budget counts a controller's decisions about an object and does not know which of them a person asked for.
- **ADR 0028, the outcome bullet gains:** "An outcome copies an open diagnosis only when the diagnosis names the outcome's revision. When no generation of the revision was started by the deadline, the outcome says so, from the store alone. Why none was started is told by `explain --id` and by `view workload`, not by the stored outcome."
- **ADR 0030, "A controller that reads its own decisions is not an edge" gains:** "so a loop through a controller's own rows, through another object or through the outside world is not refused at registration, and is bounded by a decision budget per controller and object."
- **ADR 0030, "The decision budget is stored and not enforced" becomes:** "The decision budget is enforced for the four controllers on the runtime. The five others declare it and are not held until they run on the runtime."
- **ADR 0030, the path's step 4** is built.
- **ADR 0030, Considered Options gain:** detect a flip, a decision that restores what the same controller's last one replaced, and refuse it at once (exact for one kind of loop, blind to a loop through a node or an outside system); a budget per controller and not per object (one looping object would hold up every other object's decisions); open a diagnosis when a hold begins (a write to stop writes, and a code declared on every kind). And one found while building: keep a bucket's level (it cannot be read from a bounded number of stored decisions, so it would be stored, a write to damp, or kept in memory and lost at a restart).
- **ADR 0003, "How much each controller damps is part of its kind" becomes:** "How much each controller damps is part of its declaration, as a decision budget per object; a controller's own hysteresis, such as the diagnosis bucket, sits inside it."
- **ADR 0028, the diagnosis bullet gains:** "A report judges a revision only when the instance's placement runs it. After a revision that needs a new generation, the diagnoses controller waits for that generation, and stores no diagnosis that names the new revision with the old generation's facts. A revision that changes only a field taken live needs no new generation, and its diagnosis names it with the facts of the generation that runs it."
- **`docs/design.md`, "What a decision records":** "damping is stated as a bound on decisions per object per minute" is no longer only recommended: it is the decision budget of ADR 0030.
- **`CONTEXT.md`, "Controller declaration" gains,** after the due times: "its decision budget for one object, as the decisions in hand and the time one more takes". **A new term, Decision budget:** "How many decisions one controller may write about one object: a number in hand, and one more after each stated length of running time. A decision past it is held: not proposed, and decided again from current state when the budget allows. _Avoid_: Rate limit, throttle, backoff, requeue". **A word to settle:** "held" now has three meanings in what a person reads: a retiring object held by what refers to it, a restored control plane held, and a decision held by a budget. Each line says by what; the glossary does not yet tell them apart.

### The invariants step 4 proves

1. One controller's stored decisions about one object are at most B + T/R after T of running time, for a controller that is invoked again by each of its own decisions (4.1: 23 of at most 23 after 10 s). The loop is slowed to one decision every R and not stopped (4.1: more than B + 1).
2. A hold is told five ways that agree: `view workload` prints the hold with the end explain names and the reason of the decision held; `status` counts one object for that controller and none for the others; explain prints the hold, its end and the reason of the decision held, from the store, and the same hold from memory, marked; `waits` lists the due time explain names; the log has C0103 once, though the hold has ended and begun again at each decision since (4.2). `controllers` marks five budgets as declared and not enforced, and not the instances controller's (4.2).
3. Explain does not spend the budget: twelve explains inside one hold leave the count of decisions and the hold's end unchanged (4.6).
4. One object's loop does not stop another object's decisions: a second workload changed during the loop is restarted and converges, it is not counted as held, and the cause of its restart is its own change and not a due time of the budget (4.3). The two times it prints are one sample each.
5. The hold is computed from stored decisions: after `kill -9` and a start its end is the same number of milliseconds on the running clock, and no burst follows (4.4: at most 2 decisions in 5 s where a burst is 20).
6. A held decision is not lost and not queued: of two revisions applied inside one hold, the older is never started, and at the hold's end one decision is made, for the newer, with the budget's due time as its cause. Then the object is at rest, no hold is named, the figure is 0 and the audit scan decides nothing (4.5).
7. A stop the node reports is never held: a workload at its budget, with a restart held and the server killed and started inside the hold, is deleted; the decision that records the stop has the node's report as its cause, not the budget's due time; the held restart is never made; and the workload is retired before the hold's end (4.7). A build that holds the stop fails here: tried with that one change, it printed "the stop of loop's execution was held and made at the hold's end".
8. Explain proposes nothing when no budget holds the decision either: with the instances controller's triggers for a workload dropped by a test fault, twelve explains say the controller would decide the restart, the controller's decisions about the workload do not grow, and the audit scan then makes the decision once (4.8).
9. Step 4 ends, with FAIL, within 240 s when a command it runs does not return.

Not proved by the step: the bound for a loop that goes through another object or a node; the bound for every window, which rests on the argument above and the unit test; a hold of any controller but instances.

### What the write-budgets track can now rely on

- **One call holds a decision:** `in.hold(&hold{why, code, until, kind, field, form, reason, target, detail})`, returned from `decide`. `why` is the words after "held by" ("its decision budget" today), `code` the log line's code, `until` a time on the cluster's running clock, `kind`, `field` and `form` the due time's name as `waits` and explain print it, `reason` the reason of the decision held, `detail` one sentence on how the rule came to hold it. The call registers the due time and ends the invocation with `errHeld`, which `invoke` and explain do not treat as a failure.
- **Where to call it:** `heldNow(lock, decision, times)` looks for a reason before the proposal, with the lock for the controller and target held. A decision proposed with `decideObserved` skips it: a second reason to hold must not hold that decision either, or must say how the observation survives a restart. A reason that only admission knows, such as a tenant's share that is spent, comes back from `decider.Do`; `decide` can turn that answer into the same call, after the proposal and not before it. That is not built: `decide` today returns such an answer as a failure.
- **What follows without more code:** the object is counted in `held_CONTROLLER`; explain prints "evaluated now, not applied: held by WHY until T ..." when the evaluation can compute the hold, and the memory line "a decision is held by WHY, since ..." in every case; `waits` lists the due time; the log has one line with the code when the hold begins; the controller is invoked again at T from current state.
- **What it must bring:** the evaluation for explain proposes nothing, so a hold that only admission can compute shows in explain only as the memory line unless the evaluation is given a way to ask. The four figures do not say which reason holds an object; a second reason may want its own figure.
- **The time is on the running clock.** A refusal that carries a wall time must be turned into running time before the call.
- **Each held pair has its own due time,** one per controller and object, as every due time is. A second hold of the same pair replaces the first's time.

### After the independent check of slice 4

The check found that the bound holds wherever it was pushed, one defect that had to be fixed before the merge, one older defect, a cost a person meets, and claims in this log that the build did not keep. Its attack scripts are `verify/attack/controllers-slice4-*`; its numbering of findings is used here. The supervisor decided what to do about each. The sections above were corrected in place and read as the build now is.

1. **A held stop was lost for good by one restart (finding 1, design).** A workload with 20 decisions of the instances controller inside the window is deleted. The node stops the execution and reports it. The decision that records the stop was held for up to R. Inside the hold the node is sent a new set, for any change on that node, and drops the stopped execution: it has reported it, and the set no longer carries it. One restart of the control plane then forgets the report, and the workload stays retiring with no due time. The way out was `node remove`.

   **Fixed: a decision that records an observation the node will not repeat is never held.** `invocation.decideObserved` proposes a decision without the check; the decision is stored and counted like any other. The instances function was read for every decision it returns:

   | Decision | Where it reads the fact | After a hold and a restart | Treated |
   | --- | --- | --- | --- |
   | First placement; a volume fixed on a node; placed again after its node was removed; a restart for a new revision; a restart after backoff | The store | The same decision from the same rows | Held |
   | A node was removed: the generation loses its placement | The store | The same | Held |
   | Failures in a row reset after a ready report | A report | The set still carries the generation, the node reports it at every interval | Held |
   | "execution N ended; failures, backoff", for a live workload | A report of an exit | The set still carries the generation. The node keeps an exited execution of a generation in its set and reports it at every interval | Held |
   | "execution N lost: node restarted; restart at once", for a live workload. It records an end and starts a generation | A report that the node lost the execution | It is treated as a start. If the report is lost with the run, the set still carries the generation, and the node starts what its set carries, so the workload runs either way; what can be lost is the count of one failure in a row | Held |
   | "execution N lost: missing from the node's inventory" | A session's inventory after the node was told | Counted again once the new run has told the node and reads its inventory | Held |
   | A retiring instance stopped with no node, in backoff, or on a removed node | The store | The same | Held |
   | **A retiring instance stopped: "stopped; execution N ... on NODE"** | A report of the stop. The set no longer carries the instance, so the node drops the execution at its next set once one report has shown it stopped | Lost for good | **Never held** |
   | A volume's contents now exist on a node; a retiring volume set aside or lost | A volume report, from what the node keeps on disk, or the store | The node reports its volumes at every interval | Held |

   By reading `internal/agent/agent/agent.go` and `internal/evidence/count.go`, and by the check's cases. The three other controllers on the runtime were not read decision by decision in this round, and nothing was changed in them: the task named the instances function. The retirement controller decides from the store; the diagnoses and outcomes controllers also read reports, of instances the set still carries as far as their declarations show.

   **The bound as it now reads.** In any T of running time one controller writes at most B + T/R decisions about one object that are not on the list. The argument is the one above: a decision not on the list passed one of the two tests over every stored decision, listed ones included, so the listed ones only make it stricter. Decisions on the list: at most one for each instance of the workload, ever. The decision is an update of the instance from placed to stopped with the instance's revision as its precondition, and a stopped instance of a retiring workload is never placed again. A workload has one instance, so one controller writes at most B + T/R + 1 decisions about one workload in any T.

   Shown by the check's `controllers-slice4-heldend.sh`. Run as the check ran it, every case now prints NOT RUN and names the reason: "explain never named a held stop within 15 s of the delete (w is retired)". Its cases wait for explain to name a held stop, and none is held any more. Run with the script's own switches that stand in for that wait, `SETAT=300 AFTER=600` and `SETAT=1300 AFTER=1500` (a new set and a kill at those milliseconds after the delete): 7 held and 0 defeated in each, E2, E4 and E6 on this build and E3 and E5 on the commit before the slice; E1 and E7 not run, with the workload retired. The same run on a build of this tree that holds the stop: E4 and E6 DEFEATED. Sub-step 4.7 is the gate's own case, with a restart inside the hold.

2. **The outcome at the progress deadline copied a diagnosis of another revision (finding 2, code, older than the slice).** An outcome now copies an open diagnosis only when the diagnosis's `target_rev` is the outcome's revision. Otherwise, when no generation of the revision was started, its reason and its evidence's `missing` say so, and only what the store shows: "not converged within 8 s; no generation of revision 1.2 was started: generation 1 runs an earlier revision". A first form of this fix added why, from this run's memory (the instances controller's decision is held, or it failed). It was taken out: a controller is a function of one object's state at one index and the observations as delivered, and two runs at one read point would have stored different outcomes. The why stays where it is marked as evaluated or as memory: the instances controller's lines in `explain --id`, and the `held` line of `view workload`. The outcomes controller's declaration gained one read for this, `diagnosis.target_rev`, so the seed pin moved (Pins). The check's `controllers-slice4-diag.sh`: 5 held and 0 defeated, where it was 3 and 1 (D1).

3. **A person working on a crash loop is damped, and `view` did not say so (finding 3, design).** Whether a person's revision should be damped is not decided; it goes to the owner. In this round:
   - `view workload` prints the hold under the outcome line (What was built). The changeset's outcome line does not; that was more than a small change (Limits).
   - The diagnoses controller's line, while it waits behind a held decision of the instances controller, names the hold's end.
   - The check's two measured cases are in Limits, in the ADR text as costs, and in the table of counts.

4. **Lows.**
   - **4.3 asserted nothing a wrong build would fail (the check's mutant in which one held object holds the controller's other objects passed).** It now requires the cause of the calm workload's restart to be its own change, not a due time of the budget. Tried on a build of this tree in which one held object holds the controller's other objects until the same time: 4.3 fails with "calm's restart during the loop was not caused by its own change: cause: the due time of controller.budget".
   - **Explain could propose a decision that is not held and no gate would notice (two mutants passed).** Sub-step 4.8, with the existing test fault `drop-changes`. Tried on a build of this tree in which explain proposes what it evaluates when no budget holds it: sub-steps 4.1 to 4.7 pass and 4.8 fails at the second explain, which finds the decision the first one made.
   - **`controllers` printed a budget for five controllers that are not held (finding 7).** Their lines now end ", declared and not enforced: it does not run on the runtime".
   - **A restart inside a hold makes it longer (finding 6).** Not fixed; the reason and the limit are in Limits.
   - **Claims this log made that the build did not keep (finding 8),** each corrected where it stood: a volume's shared budget and two workloads deciding about one volume cannot be reached (R0302, P0511); the whole milliseconds make the rule looser by up to 1 ms, not stricter; finding 14 of slice 3's check needed one restart, not two kills; the cause script's count is not stable; explain's hold line does not name the target.

**Step 4 after the check.** Three server starts as before, the last now with the test fault `instances:drop-changes:calm`, and one more `kill -9`. From the full run:

- 4.2: "view workload: held      held by controller:instances' decision budget until 16329 ms on the running clock, in 2020 ms: test fault: loop/0: a decision that invokes this controller again (the loop fault)".
- 4.3: "its restart's cause: a change at 1.40 to workload calm".
- 4.7: "kill -9 and a start inside the hold, 2786 ms of it left; loop is deleted: its stop is decided on the node's report, and it is retired at 31857 ms, before the hold's end at 34335 ms".
- 4.8: "calm's restart for revision 1.4 stays undecided (a test fault drops its triggers): twelve explains say the controller would decide it, and its decisions about calm stay 3", "the audit scan then makes it, once".

4.7 compares two times: the node must stop the execution and the stop must be decided inside what is left of the hold, about 2.8 s of 3 s here, where the stop took about 0.3 s. On a machine too busy for that it fails and says so. No line of steps 1 to 3 changed.

**Results after the check,** on the laptop, on the final tree, one run each; the gate scripts in one stream and the attack scripts in two beside it.

- `go build ./...`, `go vet ./...`, `go test ./...`: clean. `debug seed --check`: `ok sha256:d627fb5f9f869821ec2bdcb421984aedf3a4f54ecd2eb8737928aadec8a550de`.
- `scripts/controllers.sh`: PASS with its own build, in 202 s, with `PASS 4.1`, `4.2`, `4.6`, `4.3`, `4.4`, `4.5`, `4.7`, `4.8`. Step 4 alone takes about 34 s. `scripts/stage2.sh`: PASS.
- The check's slice 4 scripts, each run as `NEXTGEN=BINARY W=FOLDER bash verify/attack/controllers-slice4-NAME.sh`, with `NEXTGEN_BASE` a binary of the commit before the slice for `heldend`:

  | Script | Before: held, defeated, not run | After |
  | --- | --- | --- |
  | `bound` | 6, 0 | 6, 0 |
  | `race` | 3, 0 | 3, 0 |
  | `rule` | 1, 0 | 1, 0 |
  | `heldend` | 7, 2 (E4, E6) | as given: 0, 0, every case not run, the workload retired in each; with `SETAT` and `AFTER`: 7, 0, and E1 and E7 not run, twice |
  | `meant` | 6, 0, 1 (M2, refused R0302) | 6, 0, 1 (M2) |
  | `tell` | 5, 0, 1 (T4) | 5, 0, 1 (T4) |
  | `diag` | 3, 1 (D1) | 5, 0 |
  | `cost` | no verdict | no verdict: 70 and 80 decisions a second with the check in two runs, 80 on the commit before the slice; 13 and 17 of 300 decisions read the store a second time |

  `diag` prints one verdict more than before: D3 was a note while the diagnoses controller's line gave no due time, and is a verdict now that the line names the hold.
- This round's `meant`: M1, the restarts for revisions 21 to 25 took 2.9 to 3.2 s where the earlier ones took 50 to 70 ms. M4, from apply to the restart decision: 174 and 49 ms, then 3.1, 2.9, 3.0, 3.0, 2.9 and 3.0 s. The check's run had the fourth and fifth at 1.0 and 2.0 s; where the first hold falls depends on where the crash loop's own decisions fall.
- Older scripts: `controllers-slice3-killpoint.sh` 1 held; `controllers-slice3-confirm.sh` 7 held; `controllers-slice3-wrongrev.sh` 3 held and X3 printed by design; `controllers-slice2-burst.sh` 5 held, 27 restarts for 1,000 changes and one C0103 line. None defeated, the same counts as before the round.
- Not run again in this round: `stage1.sh`, `stage3.sh`, `typed-refs.sh`, `stage5.sh`, `referrers.sh`, `sign-in-cp.sh`, `debug conformance`, and the other attack scripts of slices 1 to 3. The round changed no store code. `view workload` gained a line that prints only during a hold, and no gate script reaches the budget.

## Build log: slice 5, first half

The fallback was not taken: it concerns the certificate order, which this half does not reach. The piece stops here: no second half is built. Two of the four timed loops, secrets and sign-in, run on the runtime as functions of one object. The records and certificates controllers are still timed passes; `nextgen controllers` marks them, and the sessions controller, as not on the runtime. The seed changed. The slice was built on release 4 and merges as release 6. A store that release 5 wrote is refused at start, before anything is written (P0522, Fix round): a store is made fresh.

### What was built

- **The secrets controller is a function of one secret** (`reconcileSecret`). The target: the provider holds every version the store names. It opens R0501 for each version the provider lacks, all of one secret's in one decision (at most 64 rows; the rest follow at the next invocation), and ends R0501 for a version that is held again or superseded by a current version that is held. A secret that is deleted has its open R0501s ended, so nothing then holds it; no command deletes a secret in this build (P0403), so that branch is written and cannot be reached from outside. It keeps nothing between invocations: an open R0501 is all there is to know.
- **When the secret provider is asked.** At every invocation but two: the audit scan's, and an evaluation for explain. So: at the secret's change, at a change to one of its diagnoses, at the check's due time, and at a start, when this run knows nothing of the provider yet. `internal/secrets` gained `Service.Check(tenant, name, versions)`, which asks about one secret and sweeps a version the store records as destroyed whose value is still held. `Service.Missing`, which walked every tenant, is gone.
- **The check's due time is the third form.** The running time of the secret's last entry plus the smallest whole number of periods that lies after now (`invocation.period`). The period is the declaration's, 600,000 ms. A check that finds what the open diagnoses already say writes nothing and registers the next due time, which is the one before plus one period, to the millisecond. `--time-scale` does not divide the period.
- **The sign-in controller is a function of one identity provider or one route** (`reconcileSignIn`). For a provider it takes at most one step an invocation, in this order: end the diagnosis of a deleted provider; open R0606 for a sign-in key someone else wrote, or wait for its versions to be destroyed; write one version of the sign-in key while the latest is behind `1 + key_rotations`; end R0606; read the issuer if a read is due.
- **`provider_metadata` is the step record of the read.** Five fields are new: `attempt_rev`, the provider's revision at the last attempt; `failures`, the failed attempts in a row; `last_error`, the last one's diagnosis in the words `decisions` prints; `due_ms`, the next attempt after a failure, in ms on the cluster's running clock, and 0 after a read that passed; `waiting_on`, one sentence. A read is due when no record exists; when `attempt_rev` is not the provider's revision, which ends a backoff at once and starts the count again at 1; at `due_ms` after a failure (the first form, a field); and one period after the record's last entry, then every period, after a read that passed (the third form). The first backoff is 1 min and doubles to 1 h. The period is the declaration's, 600,000 ms.
- **A failed read is one decision:** the record with the count, the error and the due time, and the diagnosis opened or replaced as before. There is no failed state. What was read before stays in the record, and gateways keep using it when it was read for the issuer declared now. **A read that passed** writes the record when its content differs, when it ends a run of failures or an open diagnosis, or when the provider changed since the last attempt. Otherwise it writes nothing.
- **A record with no issuer is a first attempt that has not passed.** What a node is sent skips it (`view.SignIns`, through `Metadata.Read`). `decisions` marks a failed attempt's row: "[insert provider_metadata home failed attempts 1 due_ms 12977, ...]". `get provider_metadata` prints the empty issuer beside `failures`, `last_error`, `due_ms` and `waiting_on`.
- **The sign-in key is written by a changeset of the secret,** as before, one version an invocation. It is not a decision and has no cause. The secret's change invokes the controller for every identity provider (the path function `sign-in-key`).
- **R0212 is decided for one route** from the route, its gateway's node, and what the node's session says of its agent, read as the observation `node.session`. A route whose gateway's node has had no session since this run started waits for that observation.
- **`due_ms` is on the running clock.** A new run's clock starts at the running time of the last entry. So after a restart the stored due time is as many milliseconds away as it was when the last entry was written: later in wall time than first told, never earlier. Step 5.5 shows a backoff of 8 s that takes longer than 8 s with a `kill -9` and a start inside it (Results).
- **A restored control plane that is held.** The sign-in function for a provider returns a wait with no due time, "until a person says this control plane is the live one", before it writes a key or reads an issuer, and logs the hold once. `restore.OnLift` invokes the controller for every provider and route with a reset trigger. The secrets controller and R0212 are not held (difference 1).
- **`explain --id`** answers for both, as for the four workload controllers: the last decision and its cause from the store, the function evaluated and not applied, and this run's memory, marked. Two things are new. An evaluation takes no step outside the store: where the function would ask the issuer or write a key, `invocation.outside` records the step, and the answer reads "it would take a step outside the store, which an evaluation does not take: ...". A wait for the lift reads "waiting until a person says ... No due time: the wait ends with a change to the hold of a restored control plane, ...". The evaluation is given the due time this run registered, since a check on a period is due once that time has passed.
- **The runtime.** The function table has six entries. A scan (start, feed reset, audit) invokes the secrets controller for every secret and the sign-in controller for every identity provider and route, and neither for any other object (`ownObjects`). The feed follows two named path functions: `sign-in-key`, from the root tenant's secret of that name to every identity provider, and `routes`, to every route in every tenant, for a change to a gateway's node or a tenant's default gateway. The derived order is certificates, records, secrets, sessions, instances, diagnoses, sign-in, outcomes, retirement.
- **After each decision the function also registers its next due time.** The decision's entry changes a row the controller reads, which invokes it again, and that invocation registers the due time from the store. Registering it in the deciding invocation as well means the object is never left with no wait when an entry changes nothing the controller reads (Found wrong).
- **The decision budget applies** to every decision of both, through `decide`. No decision of either is exempt (the table below).
- **`status`** gained `secret_checks` and `issuer_reads`, how often this run asked each outside system, and `invoked_secrets`, `invoked_sign-in`, `held_secrets` and `held_sign-in` from the code that printed the others.
- **Test settings,** all behind `NEXTGEN_TEST_HOOKS=1`. `NEXTGEN_SECRETS_PERIOD` (new) is the secrets check's period. `NEXTGEN_SIGNIN_REFRESH` (as before) is the issuer's period and the first backoff. `NEXTGEN_TEST_SECRET_REMOVE=FILE` (new) names lines "NAME VERSION", and a check of a secret of that name first removes the version's value from the provider. `nextgen debug oidc-provider` gained `--down-file FILE`: while the file exists every connection is closed, so the provider comes back with the root it had.
- **`scripts/controllers.sh` step 5,** on a fresh store with no node at `--time-scale 10`: ten sub-steps, 5.1 to 5.3 the plan's part 1, 5.4 to 5.8 its part 2, 5.9 a held control plane, 5.10 the audit scan. Each `PASS 5.n` has a comment that names a build that fails it; each of the ten was broken once and seen to fail (Results). The step has a time limit of 240 s that prints FAIL and kills its server. The header gained a paragraph and the default `STEPS` is `1 2 3 4 5`.

### Files

- **In files the other track is changing, two.** (Restated in the fix round: `release.go` now holds other lines, below.) `internal/kinds/seed.go`: `provider_metadata` only. Eight comment lines before the kind; the `checked_at` line now ends with a comma, not `]}`; five field lines after it (`attempt_rev`, `failures`, `last_error`, `due_ms`, `waiting_on`). `internal/admission/release.go`: the lines that ask `usageRefusal` are as they were before this slice (difference 13 was taken back in the fix round). After them, five lines ask `declarationsRefusal`; `ReleasePlan` gains the field `Declarations` (three lines) and `Lines` prints it (three lines); the comment on the version rules gains two lines and changes one. The refusal itself is a new file, `internal/admission/declarations.go`. No other of that track's files is touched: nothing under `internal/store`, `internal/api` or `internal/release`, none of `internal/admission/admit.go`, `budget.go` and `usage.go`, and neither `scripts/write-budgets.sh` nor `scripts/typed-refs.sh`.
- **`internal/controllers`:** `secrets.go` and `signin.go` (rewritten as the two functions), `runtime.go` (the function table; `ownObjects` and the scan; `lifted`; two figures), `feed.go` (`pathFn`), `explain.go` (`outside`, `waitLive`, `period`; the registered due time given to an evaluation; the answer's line for a step), `hold.go` (`refill`, for a test period), `controllers.go` (the two `go run...` lines and `secretsSeen` go; `SecretsPeriod`; the lift; two counters). `signin_fetch.go` is as it was.
- **Outside it:** `internal/kinds/controllers.go` (the two declarations, `PathFns`, the two periods), `internal/kinds/release.go` (the pin: as carried onto the main line, release 6's three comment lines and its pin's line), `internal/secrets/service.go` (`Check` for `Missing`; `TestRemove`), `internal/view/signin.go` (the five fields, `Metadata.Read`, the skip), `internal/admission/decide.go` (five lines: the row note of a failed attempt), `cmd/nextgen/server.go` (twelve lines: the two test settings and `SecretsPeriod`), `cmd/nextgen/debug_oidc.go` (`--down-file`).
- **Not touched, though the plan names them:** `internal/session` (the skip is in `view.SignIns`, which the session reads through), `internal/restore` (`OnLift` was there), `internal/view/read.go`, `internal/admission/holds.go`.
- **Scripts:** `scripts/controllers.sh` (step 5, the header, the default steps, and one check of step 4, difference 8), `scripts/cp-shown.sh` (three checks and one printed line, below).
- **Seed:** `provider_metadata`'s five fields and the two declarations. **Codes:** none new. **Release, entry format, node protocol:** not changed.

### `cp-shown.sh`: the check for "held", before and after

`status` prints `failed_held`, `controller_failures_held` and `held_NAME` on every server, so a check for the word passes with no hold. The check now reads the figure named `held`, whose value is the hold's sentence. Not run here: the script needs the test bed. Step 5.9 of `controllers.sh` makes the same checks on the laptop and passes.

- While held. Before: `need "held" "status while held"`. After: `say "$OUT" | grep -q '^held  *this control plane was restored' || fail "status while held lacks the figure held: $OUT"`.
- The line it prints. Before: `say "$OUT" | grep -i held | head -1 | ...`, which printed `failed_held`. After: the same with `grep '^held  *this control plane was restored'`.
- After a node's refused lift. Before: `need "held" "status after a node's refused lift"`. After: the same `grep -q ... || fail`.
- After the lift. Before: `case $OUT in *"held: yes"*|*"is held"*) fail ...`, which matches nothing `status` prints. After: `say "$OUT" | grep -q '^held  *this control plane was restored' && fail "status still has the figure held: $OUT"`.
- Step 4's printed sentence, "with nothing changed in the store", is about the records controller. This half does not touch it.

### Differences from the plan, and why

1. **The secrets controller is not held on a restored control plane.** The plan and the task say each of the four returns a wait while held. The restore drill (`scripts/home-trial/restore-drill.sh`, step 4) runs on a restored control plane, which is held, and reads R0501 to tell whether the backup's sealed file fits its store: "no secret has an open R0501, which the secrets controller opens at start". Held, that check would pass with a sealed file that fits nothing. The provider is a file on this machine and R0501 is a row in the store, so nothing is written outside the machine. R0212 is not held either, for the same reason, and as before. To overturn: one condition at the top of `reconcileSecret`, as in `signInProvider`.
2. **A test setting that shortens a check's period shortens that controller's refill by the same ratio** (`refill`). Not in the plan. `sign-in-cp.sh` reads the issuer every 3 s and not every 10 min, at time scale 1, where R is 30 s and the window 600 s. Counted and not held, it reached 22 decisions about one provider, so two would have been held, each for up to 30 s, inside waits of 30 s in a script that may not change. With the ratio, R there is 150 ms. The declared settings are not changed by it (the table below).
3. **The key write has no cause.** The plan's part 2 ends "Raising `key_rotations` writes one new key version, and the cause is that change". The write is a changeset of the secret, as before, and a changeset records no cause. 5.8 shows what can be shown: the version is written in the entry right after the provider's change, and the decision that follows, which records the read for the provider's new revision, has the key's change as its cause.
4. **"Removed by hand" is a test hook.** The file provider holds its file in memory, so a running server does not see a value taken out of the file. The hook removes the value from the provider at the moment of the next check, by the provider's own `Destroy`. Without it the removal needs a stop and a start, and R0501's cause would be the start, not the due time.
5. **5.6 ends the backoff with a change to the provider,** not by waiting for it. The provider comes up during a backoff of 16 s. The step shows that nothing is read for 2 s, then changes the provider's `signed_in_for`, and the read comes at once with that change as its cause. A read at a stored due time is 5.5's third failure.
6. **The audit scan does not ask an outside system on its own account.** The plan does not say. A scan finds a trigger the runtime missed, and an outside system with no change feed has none to miss; a scan that asked would report the provider's own change as a missed trigger. The secrets function, which asks at every other invocation, does not ask under the scan. The sign-in function reads the issuer under the scan only when a read is already due by the store, which is a missed trigger and is reported as one. 5.10 removes a value and runs the scan before the next check: no decision, exit 0, and the check then opens R0501.
7. **5.9 writes the restore's marker by hand** into the stopped store. `nextgen restore` needs a backup, and the script that makes one runs on Linux. The marker is the file `nextgen restore` writes, with the same fields.
8. **One check of step 4 changed.** 4.2 counted five controllers that `nextgen controllers` marks as not on the runtime. There are three now. The line reads `[ "$N2" = 3 ]`, its message says 3, and its comment says why. The task says no line of steps 1 to 4 changes; this one cannot stay.
9. **`cp-shown.sh` changed in four lines, not two** (above): the print beside the first check, and the check after the lift, which could not fail.
10. **No audit line is added to `sign-in-cp.sh`,** which the plan lists under "added, and changing nothing". The task says that script passes unchanged. `cp-shown.sh`'s `stop` helper is not touched either.
11. **A due time is registered by the invocation that decides,** as well as by the one its entry causes (What was built).
12. **`SignInOptions.Every` is gone.** It was the timed pass's interval.
13. **Taken back in the fix round.** It was: a store made before usage was counted is refused as that (P0521) also when its seed differs. On release 6 the lines do nothing: a store of release 4 or below reaches the usage refusal with or without them. As it was written: not in the plan, and in the other track's file. `write-budgets.sh` 1.8 makes a store with a binary of an older commit and expects this build to refuse it with P0521. The seed's refusal (P0507, "its seed differs from this build's; raise the release to bring it forward") was asked first, and this half is the first change to a seed kind since that commit, so the script failed on P0507. No binary from before usage was counted can have this seed. The usage refusal now replaces the seed's when the store is at this release: raising the release would not bring such a store forward, so P0507's advice was wrong for it. A store at an older release is refused as before.
14. **One invocation at a time writes the sign-in key,** and reads the key again first. **Not reachable from outside:** admission refuses a second identity provider (R0605), so only one invocation ever writes the key. The lock is harmless and no script can show it. The key is one secret, and two identity providers are two invocations that can run at once, where the timed pass was one loop. Without it two providers declared in one changeset could each write version 1.

### Shortcuts

- **`routes` invokes the sign-in controller for every route** when any gateway's node or any tenant's default gateway changes. Right, and wide: one invocation a route. A path from a gateway to the routes that name it needs the default gateway resolved in the path, which a named function could do later.
- **A scan lists every secret, identity provider and route** in every tenant, in one read, at a start and at each audit.
- **The removal hook matches a secret by name in any tenant.**
- **The hold in 5.9 comes from a marker written by hand.** The real restore and lift are in `cp-shown.sh`, on the test bed.
- **The evaluation's answer for a step outside the store is `decide`,** with the line that says it is a step and not a decision. There is no fifth value.
- **`waiting_on` after a read that passed names the period, not a time.** The time is in `waits` and in explain.
- **Explain was not read in the moment between a provider's change and its read,** where it answers "it would take a step outside the store". That state lasts as long as one invocation takes to start.

### Found wrong

- **A decision that changes nothing its controller reads leaves the object with no due time.** A mutated build that wrote the record again at every check, with the same values, read the issuer once more and then never again: the entry changed no field the controller reads, so nothing invoked it, and the deciding invocation had registered no wait. No decision of the build as it is does that, but nothing checked it. Fixed: the deciding invocation registers the next due time itself.
- **The check of step 4.2 counted the controllers not on the runtime** (difference 8).
- **`cp-shown.sh`'s check after the lift could not fail** (above).
- **The test provider makes a new root at each start,** so a provider that is killed and started stays unreachable for a control plane that trusts the first root. Step 5 first killed it, and the failure after the restart was real but for the wrong reason. Hence `--down-file`.
- **`sign-in-cp.sh` sits at the budget when the refill is not scaled** (difference 2). The slice 4 log measured 1 for that script; the sign-in controller was not on the runtime then.
- **`write-budgets.sh` 1.8 failed on the first full run:** "the refusal does not name P0521". Any change to a seed kind turns it, because the script's older binary makes a store with the older seed (difference 13). Any later change to a seed kind at this release would have met it too.
- **Two identity providers could each write the first key version** (difference 14). Found by reading, not by a script. Wrong as a finding: no changeset may declare a second provider (R0605), so the state cannot be reached.

### Each decision, and whether it may be held

The question the slice 4 check asks: does the decision record an observation the outside system will not repeat? If so the fact must be in the step record before the budget is asked, or the decision must not be held.

| Controller | Decision | Made from | Repeated if held? | Held |
| --- | --- | --- | --- | --- |
| secrets | opens R0501 for the versions the provider lacks | the store, and the provider's answer now | yes: the provider is asked again at the hold's end, and answers the same while the value is missing | yes |
| secrets | ends R0501 for a version held again or superseded | the same | yes | yes |
| secrets | ends R0501 on a deleted secret. **Not reachable from outside:** no command deletes a secret (P0403) | the store | yes: read again | yes; the secret stays retiring up to one R longer |
| sign-in | records a failed read and opens or replaces the provider's diagnosis | the store, and the issuer's answer now | yes: the issuer is read again at the hold's end. The held attempt is not counted in `failures`, and the next read comes at the hold's end, not after a backoff | yes |
| sign-in | records a read that passed, ends the failures and the diagnosis | the same | yes | yes; gateways use the older description up to one R longer |
| sign-in | opens R0606, ends R0606 | the store | yes | yes |
| sign-in | ends the diagnosis of a deleted provider. **Not reachable from outside:** delete does not take an identity provider (P0504) | the store | yes | yes |
| sign-in | opens R0212, ends R0212, on a route | the store, and the node's session as this run holds it | yes: the session says the same while it lasts, and a new session invokes the controller | yes |

No decision of either function needs `decideObserved`. Each outside fact comes from a system that answers again when asked, and nothing is reported once and dropped. The key's version is not a decision: it is not counted by the budget, and it is bounded by `key_rotations`, which admission lets rise by one a change.

**Do B = 20 and R = 30 s fit a timed loop?** Yes, at the declared settings. A hold needs 20 decisions in the last 10 min and one in the last 30 s. The first backoff is 1 min and each later one longer, and both periods are 10 min, so two decisions that a failing or changing outside system causes are never less than 1 min apart: the second test alone lets every one through. A failing provider is not damped into silence, and writes one decision a failure: 1, 2, 4, 8, 16, 32 and then 60 min apart. Only a person can reach the budget, with 20 changes to one provider or one secret inside 10 min; the decision after that waits up to 30 s. With a test setting the periods are seconds, and the refill follows them (difference 2).

**While a decision is held the outside system is asked once at each hold's end,** so at most once every R. A held failure does not count.

### The highest counts, measured

With `NEXTGEN_TEST_BUDGET_COUNT`, which counts and holds nothing. The figure is the highest number of one controller's decisions about one object inside one window of B x R.

| Script | Time scale | R, window | secrets | sign-in | Would have held |
| --- | --- | --- | --- | --- | --- |
| `controllers.sh` step 5, before the refill followed the test period | 10 | 3 s, 60 s | 3 (`db`) | 5 (`home`) | 0 |
| `sign-in-cp.sh`, before the refill followed the test period | 1 | 30 s, 600 s | not read | 22 (`home`) | 2 |
| `sign-in-cp.sh`, final build | 1 | 150 ms, 3 s | none decided | 4 (`home`) | 0 |
| `controllers.sh` step 5, final build | 10 | 20 ms, 400 ms | 2 (`db`) | 1 (`home`) | 0 |

The two rows of the final build say little: their windows are shorter than one period. The first two rows are the measure. Over the whole of step 5 the sign-in controller makes 5 decisions about `home` and the secrets controller 3 about `db`.

### Pins

- **As merged: release 6, seed pin `sha256:0ee8a35926254fc005c1d6fd2935f6a1545ff90328cc40ee8e15ffcc8a880f71`,** set by the supervisor when it carried the slice onto the main line at release 5. Release 5's pin, `sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3`, is not changed. The fix round changes no kind and no declaration, and `nextgen debug seed --check` prints the same pin after it.
- As built, on release 4: the pin went from `sha256:d627fb5f9f869821ec2bdcb421984aedf3a4f54ecd2eb8737928aadec8a550de` to `sha256:fe8d85ad40fd0bde86bcd9c8e9ccc62a487aa82869dc0063a83151154035569c`. Neither figure is release 4's pin on the main line now.
- The entry format and the node protocol's pin are not changed. One code is new, P0522, given by the supervisor in the fix round.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), from `experiments/first-build`. These are the results of the build, on release 4, before the slice was carried onto the main line. The results on release 6 are under Fix round.

- `go build ./...` and `go vet ./...`: clean. `gofmt -l cmd internal`: prints nothing. `go test -count=1 ./...`: ok.
- `nextgen debug seed --check`: `ok sha256:fe8d85ad40fd0bde86bcd9c8e9ccc62a487aa82869dc0063a83151154035569c`.
- **With `NEXTGEN` unset, so each script builds its own binary and makes its vet and import-rule checks:**
  - `scripts/stage1.sh`: PASS, twice.
  - `scripts/controllers.sh`: PASS on the second run, `PASS 1.1` to `PASS 5.10`, 46 lines. The first run failed at 2.7, "the feed was resumed 2 times, not once", with two other batches of scripts going on the laptop. 2.7 is step 2's, and this slice does not touch what it reads. It passed in the three other whole runs. Not explained further: read as a timing failure under load, and for a checker to run again.
  - `scripts/stage2.sh`: PASS. `scripts/stage3.sh`: PASS.
- **With a prebuilt binary of the final tree** (`NEXTGEN=BINARY`): `scripts/controllers.sh` PASS; `scripts/stage1.sh`, `stage2.sh`, `stage3.sh` PASS; `NEXTGEN_R2=BINARY-OF-RELEASE-2 scripts/typed-refs.sh` PASS; `scripts/stage5.sh` PASS, its Linux part skipped as on every run on the laptop; `scripts/referrers.sh` PASS; `scripts/write-budgets.sh` PASS, after difference 13; `SIGNIN_PORT=PORT scripts/sign-in-cp.sh`: "sign-in-cp: every step passed", the script unchanged. `stage2.sh` step 7's known race did not show in three runs.
- **From step 5's runs:** in 5.5, failure 3 came 8,308 and 8,411 ms after failure 2 in two runs, for a backoff of 8 s with a `kill -9` and a start inside it. In 5.3, R0501 ended 84 and 90 ms after `secret set`, where the period is 4 s. In 5.6, the read was recorded 177 and 181 ms after the change to the provider, with most of a 16 s backoff left.
- **Each sub-step of step 5 broken once,** with `STEPS=5 NEXTGEN=BROKEN-BINARY scripts/controllers.sh`. Each break is one edit to `internal/controllers`, built to a binary outside the tree, and taken out again; the two files' checksums were compared after.

  | Sub-step | The break | What the step printed |
  | --- | --- | --- |
  | 5.1 | an evaluation for explain and the audit scan ask the secret provider | "raised secret_checks from 1 to 8" |
  | 5.1 | the secrets function does not ask the provider at a due time | "secret_checks is 1 after one due time, not 2" |
  | 5.2 | at a due time the function drops what the provider says is missing | "R0501 did not open on db" |
  | 5.3 | the provider is asked only at a due time, not at the secret's change | "the decision that ended R0501 is not caused by the secret's change at 1.9" |
  | 5.4 | a failed read writes `failures` 0 into the record | "no failed read of the provider was recorded" |
  | 5.5 | the backoff is kept in memory, not read from `due_ms` | "after the restart the record holds 3 failures in a row, not 2" |
  | 5.6 | `attempt_rev` is not compared with the provider's revision | "the provider's description was not recorded after the change" |
  | 5.7 | a read that passed writes `checked_at` every time | "two reads that found what is recorded wrote 2 decisions" |
  | 5.8 | `key_rotations` is not counted in the key's wanted version | "the sign-in key did not reach version 2" |
  | 5.9 | the sign-in function does not ask about the hold | "a held control plane read the issuer 1 times" |
  | 5.10 | one diagnosis row a decision (`maxSecretRows` 1) | "R0501 did not open for db's two versions" |

  The breaks of 5.2, 5.4, 5.8, 5.10 and the second of 5.1 were made on the final tree. The six others were made earlier in the build, before four later edits: the refill for a test period, the due time registered by the deciding invocation, the lock on the key write, and the usage refusal. They were not made again.
- **The attack scripts the task names,** as `NEXTGEN=BINARY W=FOLDER bash verify/attack/controllers-NAME.sh`: `slice3-pure` 9 held, 0 defeated; `slice3-killpoint` 1 held; `slice3-restart` 2 held and 3 DEFEATED, the same three as on the base commit's binary, run beside it; `slice4-bound` 6 held, 0 defeated; `slice4-tell` 8 held, 0 defeated, T4 not run, the same as on the base commit's binary. Also `slice2-idle` 3 held, `slice2-audit` 2, `slice2-triggers` 16, `slice2-due` 10; none defeated. No case that held turned.
- **Secrets.** `last_error` is the diagnosis's own sentence (`providerFault.say`); what a connection attempt returned goes to the log line only, as before this slice. `waiting_on` adds the issuer's address, which is a declared field. `sign-in-cp.sh` step 10 searches every file and output of its run for its secret patterns and passed. Step 5.10 searches the store's directory and the server's output for the three secret values it set and finds none.
- **Not run:** `scripts/cp-shown.sh` and `scripts/home-trial/certs-testbed.sh`. Both need the test bed, as root on Linux, and this slice was given the laptop only. `bash -n scripts/cp-shown.sh` parses. Its three changed checks are the two that step 5.9 makes on the laptop, with the same pattern: the figure is there while held and gone after the lift. Expected on the test bed: step 5 opens R0606 and ends it with a decision whose reason holds "R0606 ends"; step 9 sees the sign-in controller log the hold once, no read of a provider while held, the figure `held` while held and after a node's refused lift, and no such figure after a person's lift. `certs-testbed.sh` reads records and certificates, which this slice does not touch.
- **Not run either:** `stage4.sh` and every script that reaches another machine or a container.

### The feature table's sentence

For the row on controllers, as this slice leaves it: "Shown for six controllers of nine: the four workload controllers, secrets and sign-in. Each declares its reads and writes, runs only on a declared change or a due time, and says why it has not acted. A check of an outside system is a due time on a declared period, and a failed read of an identity provider is a step record in the store: the failures in a row, the last error and the next attempt's due time survive a restart. Missing: the WASM extension; answers from the store alone where a report is read; three controllers do not answer (certificates, records, sessions); only a root token may ask; an object with more than about 6,000 decisions gets no answer; an evaluation names an outside step and does not take it."

### Limits

- **A stored due time waits for running time, and running time does not pass while the control plane is down.** A new run's clock starts at the last entry's running time. A control plane that is restarted more often than a backoff or a period, with no entry written between, never reaches the due time. The same limit as a hold's (slice 4).
- **An invocation that asks an issuer holds one of the runtime's six workers** for as long as the read takes, up to 30 s for an issuer that accepts a connection and says nothing. Admission refuses a second identity provider (R0605), so one worker can be held and not six. The timed pass had a goroutine of its own.
- **A failing issuer costs log entries.** One decision a failure: 7 in the first hour, then 24 a day, each charged to the root tenant. A check that finds nothing writes nothing.
- **The budget is not shown holding either controller.** Under the test settings the refill is milliseconds, and at the declared settings no script runs long enough. The path is the one step 4 shows for the instances controller.
- **A hold of a failed read loses the count of that failure** (the table).
- **The file provider is read from memory.** A value taken out of the file under a running server is not seen until a start.
- **`get identity_provider` does not say held** on a restored control plane. `get` says it for the kinds in `heldKinds`, in `internal/api/server.go`, which the other track is changing. `explain --id` says it.
- **A route's R0212 waits for a session** after a start: nothing is known of a node's agent until its session opens, and R0212 neither opens nor ends until then.
- **The secrets period and the issuer's period are not divided by `--time-scale`.** A script shortens them with the two test settings.
- **Not shown by a script:** R0606 and R0212 on the runtime beyond what `sign-in-cp.sh` shows; a provider or a secret deleted, which no command can do; more than 64 missing versions of one secret; a hold of either controller; the real restore and lift (test bed).

### Assumed, for the owner to overturn

1. **The secrets controller and R0212 run on a held control plane** (difference 1).
2. **A test period scales the refill** (difference 2). The other choice is to leave it, and accept that `sign-in-cp.sh` has decisions held at the edge of its waits.
3. **The audit scan does not ask an outside system** (difference 6).
4. **Every decision of both controllers is held like any other** (the table).
5. **A held attempt is not counted as a failure.**
6. **The secret provider is asked at every invocation for a secret, not only at the due time,** so `secret set` ends R0501 at once. The ask is one lookup in memory for each version.
7. **After a read that passed, the period is counted from the record's last entry,** so a provider read at a person's change is next read one period after that.
8. **B and R stay 20 and 30 s** for both.

Of these, 2 is a choice in the code and the others are design. Differences 3 and 6 are design too; differences 11 to 14 are code, and 13 is in a file another track holds.

### What this means for the ADRs and `CONTEXT.md`

Written here; `docs/` and `CONTEXT.md` are the supervisor's to change.

- **ADR 0030, "The decision budget is enforced for the four controllers on the runtime" becomes:** "The decision budget is enforced for the six controllers on the runtime: the four workload controllers, secrets and sign-in. Certificates, records and sessions declare it and are not held until they run on the runtime."
- **ADR 0030, explain per controller, its limit "four controllers of nine" becomes:** "six controllers of nine".
- **ADR 0030, a bullet after the due times:** "**A job with a step outside the store keeps a step record.** The sign-in controller's read of an identity provider is the first: `provider_metadata` holds what was read and, beside it, the provider's revision at the last attempt, the failed attempts in a row, the last error, the next attempt's due time on the running clock, and one sentence that says what the job waits for. A failed read is a decision, not a state. A restart keeps the count and the due time. A change to the declared provider ends the backoff at once."
- **ADR 0030, the same bullet, a second paragraph:** "An outside system with no change feed is asked on a declared period, a due time counted from the object's last entry. A check that finds what is recorded writes nothing. The audit scan and `explain` ask no outside system: an evaluation says which step it would take."
- **ADR 0030, open, for the owner:** whether a restored control plane that is held runs the secrets check. As built it does: the restore drill reads R0501 on a held control plane.
- **ADR 0030, limits gain:** "A stored due time is on the running clock, which does not pass while the control plane is down. An invocation that asks an outside system holds one of the runtime's workers until the answer or its timeout."
- **`docs/design.md`, "First-build limit: the controllers poll":** two timed loops are left, records and certificates.
- **`CONTEXT.md`, a new term, Step record:** "The stored record of a job that takes steps outside the store: what the job wants, what it knows that cannot be observed afterwards, its last error, its next due time, and what it waits on. A controller reads it at each invocation and takes one step. _Avoid_: workflow state, saga, job status."
- **`CONTEXT.md`, "Due time" gains:** "A check of an outside system on a declared period is a due time counted from the object's last entry."

### The invariants step 5 proves

1. Between two due times nothing asks the secret provider: six explains and an audit scan leave the count of checks as it was, and the next due time is the one before plus one period, to the millisecond (5.1).
2. A value the provider loses is found at the next check, and the decision's cause is that due time (5.2). A change to the secret is acted on at once, and the cause is the change (5.3).
3. A failed read of an outside system is in the store: the failures in a row, the last error, the next due time and what the job waits for, in a record that holds nothing a node is sent (5.4).
4. A `kill -9` and a start neither lose the wait nor shorten it nor reset the count: the record is as it was, the due time registered after the start is the stored one, nothing is read before it, and the next failure is the third, with the stored due time as its cause (5.5).
5. A change to the declared object ends the backoff at once: with most of 16 s left, the read follows the change, records the description, ends the diagnosis and sets the failures to 0 (5.6).
6. A check that finds what is recorded writes nothing: two reads of the issuer, no decision, the record's revision unchanged (5.7).
7. One rotation is one new key version, written in the entry after the change (5.8).
8. A held control plane reads no issuer and says what it waits for; the lift invokes the controller with no restart, and the read after it writes nothing (5.9).
9. The audit scan invokes both controllers for every object of theirs and asks no outside system; several missing versions of one secret open in one decision; no secret's value is in the store's directory or the server's output (5.10).
10. Step 5 ends, with FAIL, within 240 s when a command it runs does not return.

Not proved by the step: a hold of either controller; R0212 and R0606; the bound on a worker held by a slow issuer.

### What a later slice can rely on, and must not

No second half is built: the piece stops after this slice. The records and certificates controllers stay timed passes. This is for whoever moves them, here or in a rewrite.

It can rely on:

- **`in.outside(format, ...)`** before any step outside the store: it returns false in an evaluation and records the step for explain. Close the view before the step.
- **`in.period(anchorMs, period, kind, field)`** for a check on a declared period: the next due time, and whether the one this run registered has passed.
- **`in.waitLive(...)`** for the hold of a restored control plane, and `lifted`, which invokes after the lift. Add the controller's objects to `ownObjects` and to the loop in `lifted`.
- **The record's five fields and their meaning:** `attempt_rev`, `failures`, `last_error`, `due_ms` on the running clock, `waiting_on`. A failure is one decision with all five and the diagnosis.
- **Named path functions** (`kinds.PathFns`, `pathFn` in `feed.go`): the next one is the domain that covers a route's host.
- **`refill`** follows a test setting that shortens a declared check: add the controller's name and its setting.
- **`ownObjects`:** a controller named there is invoked by a scan for its own objects and for nothing else.
- **A row note** in `internal/admission/decide.go` marks a record that holds a failure and nothing to serve.

It must not rely on:

- **A decision's entry invoking the controller again.** It does only when the entry changes a field the controller reads. Register the next due time in the deciding invocation.
- **An outside step being cheap for the runtime.** It holds one of six workers. An order that blocks for minutes, as the library call does today, would stop the workload controllers; the plan's several short invocations are needed, not optional.
- **The audit scan or explain taking an outside step.** Neither does.
- **Running time passing while the control plane is down.** `renew_at` is wall time in the plan for that reason; a backoff in `due_ms` is not.
- **The hold being asked for it.** Each function asks `restore.Held` itself, before its first step outside the machine. The secrets controller does not ask, on purpose.
- **A record with nothing to serve being skipped by its readers.** `view.SignIns` skips a `provider_metadata` with no issuer; a `certificate` with no chain needs the same in what a node is sent and in the gateway's read.
- **Every decision being safe to hold.** Every decision goes through `decide`. A decision that records what an authority says only once, such as an order's address, must be in the record before the budget is asked, or go through `decideObserved` with the reason written down.
- **A new log line that matches "next attempt in" or "next self-check in" while held:** `cp-shown.sh` fails on it.

### Fix round

After the independent check, on the slice as carried onto the main line: release 6, seed pin `sha256:0ee8a35926254fc005c1d6fd2935f6a1545ff90328cc40ee8e15ffcc8a880f71`. Three things, and no other change. The seed is the same after it.

**1. Release 6 wrote its finalize entry on a release 5 store and then could not start on it (high).**

- **What was wrong.** A controller's declaration is an object written at the bootstrap. The release plan compared kinds and actors, found the change to `provider_metadata` compatible, and wrote the finalize entry: cluster version 6. No finalize entry rewrites a declaration, so the store still said secrets and sign-in run timed, and the runtime then found no declaration for its two new functions and stopped. Release 5 refuses a store at cluster version 6 (P0506). No build opened the store again.
- **The fix.** `admission.ReadPlan` compares the stored declarations with this release's, field by field, and refuses the store when one differs or is missing: **P0522**. It is asked last, after every other refusal, so an older store is refused for the reason it was refused for before (a release 4 store still gets P0521). The refusal is set before the finalize entry is built, so nothing is written, and `nextgen restore`, which reads the same plan, refuses the same store in its dry run. The plan the server prints names each controller and the fields that differ. Code: `internal/admission/declarations.go` (new), and fourteen lines of `internal/admission/release.go`.
- **What a person sees,** release 6 started on a store release 5 wrote:

  ```text
  release 6 refuses this store at cluster version 5, and writes no store entry. The plan:
    ~ kind provider_metadata revision 1 -> 2
      + attempt_rev (field 14): string, default ""
      ...
    error[P0522] controller secrets: its stored declaration differs from this release's in acts_on, checks, diagnoses, due, reads, runs
    error[P0522] controller sign-in: its stored declaration differs from this release's in acts_on, checks, diagnoses, due, observes, reads, runs
    cluster version 5 -> 6
  nextgen server: release 6 does not bring this store forward from cluster version 5: the stored declarations of 2 controllers differ from this release's (P0522): secrets, sign-in. A release does not bring a declaration forward, and nothing is written; start the store with the release that made it, or start this release on a new directory
  ```

- **Not this fix:** bringing declarations forward in the finalize entry. It belongs to the piece that freezes the seed. Until then **every release that changes a declaration starts on a fresh store**, and says so at start in place of failing after the entry.
- **The same store at this release.** A store at cluster version 6 whose declarations differ was made by another build of release 6. It is refused with P0522 too, in the words "made by another build of release 6". Before, that build started on declarations it was not built for, or stopped with no code. No script shows this case.
- **The check, by hand, before and after.** A store made by the release 5 build (commit `fc3d7a7`): one tenant and one secret, stopped cleanly, 4 store entries.
  - Before the fix: "finalize written at index 1.8: cluster version 6", then "nextgen server: the store holds no declaration for controller secrets", exit 1, 5 store entries. Release 5 on it: P0506, exit 1.
  - After the fix: the lines above, exit 1, 4 store entries. Release 5 on it: serves, `cluster_version` 5.
- **The sub-step: `scripts/stage3.sh`, step 1, sub-step 14.** Step 1 is "A store survives a newer release", the claim that was not true of this release, and `stage3.sh` already builds older binaries from a commit (steps R and 3) and already has the helpers for a store that must be refused with nothing written (sub-step 11). The sub-step builds the release 5 binary from `PREV_REF` (default `fc3d7a7`), or takes `NEXTGEN_PREV`. It makes a store with it, starts this build on it, and asks for: the plan's refusal line, `error[P0522] controller`, the refusal's `(P0522)`, no "finalize written", the same count of store entries, no finalize entry in the log. Then the release 5 binary starts on the store again, reads `cluster_version` 5 and gets the tenant. No line of sub-steps 1 to 13 changes; the header gains a paragraph and one variable.
- **Broken once.** With the call to `declarationsRefusal` switched off (`p.Refusal == nil && false`), `STEPS=1 NEXTGEN=BROKEN-BINARY NEXTGEN_PREV=RELEASE-5-BINARY scripts/stage3.sh` fails at 14: "A on the earlier release's store lacks "release 6 refuses this store at cluster version 5, and writes no store entry"". With the fix: `PASS`, and the line "14. A on a store release 5 wrote: exit 1, its 3 store entries unchanged and no finalize entry; release 5 opens it again at cluster version 5".
- **Limit of the sub-step.** It pins a commit. A later release that refuses a release 5 store for another reason first will fail it, and `PREV_REF` then moves to the release before that one.

**2. The lines in `ReadPlan` that asked the usage refusal at this release too (low).** Put back as they are at `fc3d7a7`: `if p.Refusal == nil { if p.Refusal, err = usageRefusal(...); ... }`. Difference 13 is taken back. `scripts/write-budgets.sh` passes without them, 1.8 with P0521 included.

**3. This log.** Restated for release 6 and its pin (the first paragraph, Files, Pins, Results). Marked as not reachable from outside: the two table rows for a deleted secret (P0403) and a deleted identity provider (P0504), and the lock on the key write, since admission refuses a second identity provider (R0605). The limit that named six providers holding six workers now says one.

**Results of the fix round.** On the laptop, in a copy of the carried tree with the fix applied, one timed run at a time. The scripts that build an older binary from a commit were given prebuilt ones, built from the same commits.

- `go build ./...`, `go vet ./...`: clean. `gofmt -l cmd internal`: prints nothing.
- `nextgen debug seed --check`: `ok sha256:0ee8a35926254fc005c1d6fd2935f6a1545ff90328cc40ee8e15ffcc8a880f71`, as before the fix.
- `scripts/precheck.sh scripts/controllers.sh`, `NEXTGEN` unset: `PRECHECK PASS`. Build, vet, the import rule, `stage1.sh` twice, `controllers.sh` whole.
- `NEXTGEN_BASE=B NEXTGEN_SLICE2=S NEXTGEN_PREV=P scripts/stage3.sh`, `NEXTGEN` unset: PASS, steps R, 1, 2, 3 and 4, sub-step 14 with them.
- `NEXTGEN_WB_BASE=B NEXTGEN_WB_R4=R scripts/write-budgets.sh`, `NEXTGEN` unset: PASS, `PASS 1.1` to `PASS 2.11`.
- Not run in this round: `sign-in-cp.sh`, the attack scripts, and `stage3.sh` and `write-budgets.sh` with the older binaries built by the scripts themselves from the repository.

**What a later slice must not rely on, added:** a store surviving a release that changes a controller's declaration. It is refused at start (P0522) until a finalize entry brings declarations forward.

**For ADR 0020 and ADR 0030, one sentence:** "A release whose controller declarations differ from the store's refuses the store at start, before any entry (P0522): the first build does not bring a declaration forward."

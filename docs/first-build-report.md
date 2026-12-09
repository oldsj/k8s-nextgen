# First build report: the store verdict, and stages 1 and 2

This report follows [overnight-report.md](overnight-report.md). It covers one day of work: a verdict on the store, and the first two stages of [build-plan.md](build-plan.md) built to their demonstrations. All code is under `experiments/`.

**The short version.** The store is a go for the first build. Stages 1 and 2 pass their demonstrations on Linux and macOS. Independent verification found real defects in both stages after their scripts passed; the serious ones are fixed, and the rest are listed below as open. Testing was stopped early on purpose, so several planned runs were not done, and this report says which.

## Try it

In `experiments/first-build`, with Go installed:

| Command | What it shows | Time |
|---|---|---|
| `scripts/stage1.sh` | The store with kinds, changesets, admission, request IDs, approvals, references, the fair write queue, and kills at every crash point | about 30 s |
| `scripts/stage2.sh` | Sessions, evidence, outcomes, five diagnoses with damping, the view, explain, retirement, and a control plane that stops and returns, on a fake node at ten times real speed | about 3 min |
| `STAGE2_SCALE=1 STEPS=9L scripts/stage2.sh` | A 40-minute stop of the control plane over 5 nodes and 20 instances, unscaled | about 55 min |

Both scripts passed on Linux and on macOS at commit `89f23c6`, each run from a clean export of that commit.

## The store: go

The store is SQLite under an `etcd-io/raft` log ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)). Two studies looked at it. Both were cut short, and both mark figures that rest on one run.

**Sizing** ([research/store-sizing.md](research/store-sizing.md)), one member on a laptop's NVMe drive with full flushes:

- The slow tail seen overnight came from SQLite's checkpoints. Copying the log in 1 MiB steps on a background connection, with a sync after each, cut the p99 on a 1,000,000-object database at 300 decisions a second from 104–116 ms to 35–51 ms.
- With that fix, the p99 stays at or under 51 ms at 300 decisions a second on databases up to 3,000,000 objects, which is about 15,000 nodes. It fails at 1,000 a second on 200,000 objects and more.
- These figures come from the spike's member with a synthetic applier, batched applies and no admission. The first build admits one changeset at a time, about 185 writes a second on an empty database in one run, and its entries write more per decision. The real stack has not been measured under load.
- The smallest machine for 5, 20 or 100 nodes is 1 core, 512 MB for the store (1 GB at 100 nodes) and an SSD with a durable flush.
- Each decision costs about 100 KB of drive writes. At 300 a second that is 3.4 TB a day.

**Incident replays** ([research/store-incident-replay.md](research/store-incident-replay.md)), one member on an emulated disk with the sync latencies measured on the owner's NAS, at about 12 decisions a second:

| Scenario | Result |
|---|---|
| Steady state | p99 34 ms at homelab size and 37 ms at 1,000-node size, against a limit of 50 ms |
| Power cuts, honest and torn, and a kill at each crash point | No acknowledged decision lost; recovery in 3 to 6 s |
| A 20-second disk stall | The member stays up and nothing fails |
| Flushes acknowledged and lost, in order | A whole earlier state; the decisions in the lost window are gone |
| Flushes acknowledged and lost, out of order | Failed 2 runs of 30, then passed 30 of 30 after the fix |
| CPU steal; a runaway writer | Not run |

By the fault plan's own rule the result is "not a no-go, and not yet a go", because two scenarios did not run and the power cuts were not repeated with the member's new start-up rule. On the data in hand the verdict is go: nothing measured argues for a different store, and every failure was a defect in how the member starts, now fixed.

**What changed in the store because of this.** A member trusts its database at start only after a clean stop it can verify with a marker and a SHA-256. After any other stop it rebuilds the database from the newest log snapshot and the log, in 2.3 to 4.9 s at 18 to 907 MB. SQLite's own integrity check took up to 48 s and passed pages that had reverted to an older copy. A log damaged in the middle is refused.

**What the go does not cover.** Three members. Linux for the sizing numbers. The NAS's write bandwidth, assumed at 100 MiB/s, and whether its flushes reach the drives. A single member cannot detect a log or snapshot that reverts to an older valid copy, or a log cut short after a kill, and adding members does not cover that by itself: a member that lost committed entries can vote in a leader without them, so a rule for such a member must be model-checked before a second member exists ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md#open)).

## Stage 1: built

`scripts/stage1.sh` passes on Linux and macOS. An independent verifier attacked it twice ([REPORT.md](../experiments/first-build/verify/REPORT.md)). The script had passed while these were true, and each is now fixed:

- Two writers in a closed loop starved every newcomer. The fair write queue now follows the tenant tree, so a subtree shares its parent's turn.
- A kind with about 2,000 fields committed and then could not apply. A kind is now limited to 1,000 fields at admission.
- One request ID could answer both an apply and an approve.
- The member trusted a damaged database.

## Stage 2: built

`scripts/stage2.sh` passes on Linux and macOS. The results that matter:

- **A control plane that stops and returns writes nothing.** After a 40-minute stop with 5 nodes and 20 healthy instances, it wrote 0 decisions in the ten minutes after it resumed. No instance moved and no outcome failed. This was run twice, unscaled.
- **A flapping workload stays inside a write budget.** A workload ready for 4 s and not ready for 4 s wrote 13 log entries in its first ten minutes and 6 in the next ten. A crash loop wrote 24 and 8. The overnight prototype wrote about 150.
- **The hardest scenario of the build plan passes**, with a kill at each of five crash points: approve, lose the reply, kill the control plane, replace the workload under the same name, and reconnect the old node with a late healthy report.

A time-limited independent verification ([REPORT-stage2.md](../experiments/first-build/verify/REPORT-stage2.md)) confirmed the long pause and found five defects. Four are fixed: the write budget failed when a diagnosis alternated between two codes (106 entries against a bound of 14, now 8); a lost execution restarted with no backoff; a writer to a tenant that does not exist took half the queue's turns; and a damaged log was cut short. Each fix was checked by its builder with the verifier's own case, not by a second independent pass.

## The foundation pass

Before stage 3, a pass changed the stored formats once, while stores are disposable ([plans/foundation.md](../experiments/first-build/plans/foundation.md)). Both stage scripts pass on it. It built:

- **Entry format 2.** Writers, actors and controllers are stored as identities, never names. Each entry carries a commit time that never decreases and the cluster's running time. A store in the old format is refused at start in one line and left unchanged.
- **Actors and grants as objects,** written only by enrolment from the token file. A person removed and added again is a new actor and inherits nothing. Two roles, admin and node.
- **Approvals for a named proposer.** Only the proposer applies an approval and writes what it creates; anyone else is refused, naming the proposer ([ADR 0027](adr/0027-admission-and-idempotent-requests.md)).
- **A kept, chained log.** Segments below a snapshot are sealed, not deleted, and kept for 7 days or 8 GB by default; each record is chained by hash, and `nextgen log verify` checks the chain. Entries took 1.3 to 1.4 KB each ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Deadlines and backoff on running time,** so a wall-clock step does not move them, and a pause found by the wall clock running ahead of the monotonic clock ([ADR 0028](adr/0028-evidence-outcomes-and-watches.md)).
- **A protocol version range** in the node handshake, with the agent's release and the cluster version ([ADR 0020](adr/0020-upgrades-expand-finalize-contract.md)).
- **Four verdicts for a failed entry,** counted in status, the first three decided from data the applier reads, not from the engine's error text. Whether the fourth, other, should halt the member is open ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md#open)).
- **The review's small fixes.** Declared-kind fields are read only through the release's list; the two weak checks in `stage2.sh` now check the exact result; explain says once which reports came before the control plane started.

All five slices are built and pushed, with conformance checks on the store's interface (`nextgen debug conformance`). What remains is one independent verification pass, which is running, and the owner's laptop sleep test, which shows whether a real suspend is seen.

## Open findings

Not fixed. Each is under an `## Open` heading in its ADR, or in the plan or report named.

**Design questions**

- Fairness counts turns, not time. One 1,000-object changeset is one turn of about 0.65 s, and a small write beside such writers waited 0.6 to 1.4 s ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).
- Whoever may create tenants directly under the root adds one share of the write queue per tenant ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).
- Another writer's reference can pin an object, or resolve a reference that was waiting ([ADR 0004](adr/0004-one-writer-per-object.md)).
- Request results never expire. A retry whose tenant has since been deleted gets a refusal, not its stored reply ([ADR 0027](adr/0027-admission-and-idempotent-requests.md)).
- A second agent that copies a node's identity, as a cloned VM would, is accepted, and the two replace each other's session in a loop.
- An object above about 4 MiB can only be shrunk a lot or deleted, because an update carries the old and the new value.

**Store limits**

- A disk stall longer than the commit deadline of 30 s ends the server.
- A snapshot that keeps failing lets the log grow, and with it the time to start, without limit.
- A damaged newest snapshot refuses the start; the member does not fall back to an older one.
- A forged clean-stop marker is trusted. A disk cannot produce one.

**The prototype**

- Under 32 clients listing 2,000 workloads there were 24 read errors, and a write took 1.3 s at the median.

**Not tested**

- The store: CPU steal, a runaway writer, the NAS's bandwidth and flushes, three members.
- Stage 2: everything the time limit cut, listed at the end of [REPORT-stage2.md](../experiments/first-build/verify/REPORT-stage2.md).

## Choices made for you

The build made eleven choices so it could proceed, and all eleven are now confirmed. Each is written into its ADR as the current decision, with its cost.

| Choice | ADR |
|---|---|
| Revisions carry a recovery generation | 0009 |
| Fields have an identity apart from their name | 0002 |
| The person is the writer; the agent is recorded as the actor | 0004, 0022 |
| Lists and maps replicate as whole values | 0009 |
| The first entry writes the whole seed on one path | 0001 |
| No tenant-leading keys | 0012 |
| The pure-Go SQLite driver | 0009 |
| An outcome fails on a progress deadline | 0028 |
| A second agent under one node name is refused until the first session expires | 0014 |
| A retiring object's name is reused at once | 0008 |
| A caller whose callee is not up starts at once, and its diagnosis names the callee | 0008, 0017 |

Smaller decisions made while building are listed for confirmation in [stage1b.md](../experiments/first-build/plans/stage1b.md) (37) and [stage2.md](../experiments/first-build/plans/stage2.md) (18).

## An independent review

A reviewer who had not seen the work read the design, the plans and the code, and ran both scripts. Its verdict is to keep building, on conditions, and to change the order of what remains. The review is in [first-build-review.md](first-build-review.md).

## Housekeeping

- The work is pushed to the public repository.
- The cluster namespace used for the tests still holds three pods and their claims. They can be deleted.
- The per-run files of the incident replays, about 58 MB, are on disk and not in the repository.

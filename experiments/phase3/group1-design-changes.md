# Group 1: changes docs/design.md and CONTEXT.md need

These follow the edits to ADRs 0004, 0008, 0017, 0020, 0027 and 0028. Each item gives the file, the existing sentence quoted exactly (each occurs once), and the replacement. Owner choices left open in those ADRs are in [group1-open-choices.md](group1-open-choices.md); the last section lists open questions design.md should gain for them.

## docs/design.md

### Admission paragraph (ADR 0027)

1. Existing: "Proposals are checked in commit order, against every proposal accepted before them, so two plans cannot each take the last unit of a quota."
   Replacement: "Proposals, controller decisions included, are checked in commit order, against every proposal accepted before them, so two plans cannot each take the last unit of a quota."

2. Existing: "An approval binds to what was approved (the actor, the tenant, the evaluated input, the policies and the exact diff), not to a store revision: at apply the server plans again, and if anything that was approved has changed, apply fails and shows the new plan."
   Replacement: "An approval binds to what was approved (the actor, the tenant, the evaluated input, the policies and the exact diff, which names each reference by identity), not to a store revision: at apply the server plans again, and if the diff or any rejection-tier check comes out differently, including whether the approvals still satisfy current policy, apply fails and shows the new plan."
   Why: design.md's "if anything that was approved has changed" reads as voiding an approval on any policy change, which differs from ADR 0027.

3. Existing: "A client names each apply with a request ID, and a retry after a lost reply returns the original result."
   Replacement: "A client names each apply with a request ID, and a retry after a lost reply returns the original result if the request applied. A rejection is not stored, so a retry is a new attempt."

### Rule 2, "The system stamps everything" (ADR 0028)

4. Existing: "Only evidence from the current placement counts toward current health."
   Replacement: "Only evidence from the current placement, sent by the node it is placed on in that node's current session, counts toward current health, and only a recent report can show an instance ready."

### Identity and references (ADR 0008)

5. Existing: "A reference may be unresolved when it is created: the plan flags it, and whatever depends on it waits."
   Replacement: "A reference may be unresolved when it is created: the plan flags it, and the object that holds it waits, so a workload is not placed until its references resolve."

6. Existing: "Deleting is a retirement with an outcome: controllers tear down what they made, dependents first, and the outcome reports anything still held, such as an instance on a node that is away."
   Replacement: "Deleting is a retirement with an outcome: a new reference to the object stays unresolved, controllers tear down what they made, dependents first, and the outcome reports anything still held, such as an instance on a node that is away."

### One writer per object (ADR 0004)

7. Existing: "Nodes write observations."
   Replacement: "Nodes write observations. The leader rejects a put or delete by any actor other than an object's writer, kinds included; a kind migration rewrites objects of every writer but keeps each one's writer."

### A changeset has an outcome (ADR 0028)

8. Existing: "The outcome keeps the evidence that decided it, so a later failure changes today's view but never whether yesterday's change worked."
   Replacement: "The outcome is opened in the same log entry as the changeset and keeps the evidence that decided it, so a later failure or recovery changes today's view but never whether yesterday's change worked."

### Readiness (ADR 0028)

9. Existing: "The default needs no configuration: the main process is running and the ports the workload declared accept connections."
   Replacement: "The default needs no configuration: the main process is running and every port the workload declared accepts connections at the instance's address, judged by a probe taken after the process has run for a moment and reported within the last few seconds."
   Why: the readiness rule with a minimum time up and a fresh report was built and confirmed on a real node ([spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md)); without freshness an outcome converged on a report from before the agent went down.

### The control plane itself (ADR 0020)

10. Existing: "A release makes only expanding changes to the core kinds and the store's own layout."
    Replacement: "A release makes only expanding changes to the core kinds and the store's own layout, in a form every binary still allowed to run can run on."

11. Existing: "Once every member runs it, an explicit finalize records the new cluster version at one point in the log, and rollback to the previous release is refused from then on."
    Replacement: "Once every member runs it, an explicit finalize records the new cluster version at one point in the log, and rollback to the previous release is refused from then on. Each member records the cluster version as it applies finalize, refuses to start a release the cluster version does not allow, halts at any entry it cannot read, and leads only once it has applied the whole log."

12. Existing: "A control plane supports nodes one version behind, so finalizing a release is refused while any reachable node's agent is two versions behind it."
    Replacement: "A control plane supports nodes one version behind the cluster version, so finalizing a release is refused while any reachable node's agent is two versions behind it."

13. Existing: "A node that is away does not block finalize; it upgrades its agent when it rejoins, before it receives work."
    Replacement: "A node that is away does not block finalize; when it rejoins, its agent checks its release against the cluster version before it takes any work, including work queued before it left, and upgrades first. A control-plane member halted on an older release does block finalize until it is reinstalled or removed."

## CONTEXT.md

14. Retirement. Existing: "What deleting a declared object starts: no new decisions, its controllers tear down what they made, and its outcome reports anything still held."
    Replacement: "What deleting a declared object starts: no new decisions, no new reference resolves to it, its controllers tear down what they made, and its outcome reports anything still held."

15. Writer. Existing: "The one actor allowed to change a given object."
    Replacement: "The one actor allowed to change a given object. A kind migration rewrites an object's shape without changing its writer."

## Open questions for design.md

Each matches an `## Open` bullet in an ADR; options and evidence are in [group1-open-choices.md](group1-open-choices.md).

- **Quota and decisions** ([ADR 0027](../../docs/adr/0027-admission-and-idempotent-requests.md)). Whether quota is charged when declared objects are admitted, so decisions only allocate within it.
- **Name reuse during a retirement** ([ADR 0008](../../docs/adr/0008-identity-references-and-deletion.md)). Whether a retiring object's name can be reused before its retirement completes.
- **Start order** ([ADR 0008](../../docs/adr/0008-identity-references-and-deletion.md)). Whether a workload waits for the workloads it calls to be ready before it starts.
- **Kind migrations across tenants** ([ADR 0004](../../docs/adr/0004-one-writer-per-object.md)). Whether tenants approve a kind migration that rewrites their objects, or are only told.
- **When an outcome fails** ([ADR 0028](../../docs/adr/0028-evidence-outcomes-and-watches.md)). On the first diagnosis for its revision, or at a progress deadline.
- **Callers of a failing workload** ([ADR 0017](../../docs/adr/0017-diagnoses-are-declared.md)). Whether a caller that is still ready is told when a workload it calls stops being ready.
- **How an expansion reaches the layout** ([ADR 0020](../../docs/adr/0020-upgrades-expand-finalize-contract.md)). Limited forms N keeps blindly, applied before finalize, or applied by the finalize entry itself. Settled by benchmark B3.

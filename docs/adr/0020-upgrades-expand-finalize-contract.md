---
status: proposed
---

# The system upgrades itself by expanding first, finalizing, then contracting

The built-in kinds ship as a seed changeset ([ADR 0001](0001-kinds-are-objects.md)), the control plane's code depends on their shapes, and the store holds one revision of each kind ([ADR 0002](0002-one-revision-per-kind.md)). A rolling control-plane upgrade puts binaries N and N+1 on one kind revision at the same time; an automatic rollback after a seed migration leaves binary N on shapes it does not know; and if replicas re-execute changesets, two versions of the code can compute different results from the same log.

## Decision

**The system upgrades itself the way CockroachDB does.**

1. **Expand.** Release N+1 makes only expanding changes to the core kinds and the store's own layout, and only in a form that every binary still allowed to run can run on.
2. **Finalize.** Once every control-plane member runs N+1, an explicit finalize records the new cluster version at one point in the log, and from then on rolling back to N is refused.
3. **Contract.** Changes that remove what N needed wait for release N+2.

Replicas replicate the results of a changeset, the revisions it produced, never the changeset to be run again.

### What each member enforces

- Until finalize, an upgrade can be rolled back automatically. After finalize it cannot, so finalize is a deliberate step, a changeset with a plan, that policy can hold for approval. With one member it runs at the start (below). Until then each member keeps the newest snapshot the earlier release can start from and the log after it, and its status says how much disk that takes: it grows with every write until the finalize. A member that joined through a snapshot of the later release cannot go back in place.
- **From the first release that is installed anywhere, every later one carries its store.** A kind's shape may still be wrong and be changed by a migration, but a store is never thrown away. What holds it: the seed states every field's identity, so a new store and a carried one agree; a release brings its kinds and its controllers' declarations in one finalize entry, all or nothing, judged first on a read-only copy; the tables derived from entries carry a version and are rebuilt when it is old; and a small store of every shipped release is kept in the repository, which each later release's gate opens, finalizes, rebuilds from its log and compares.
- **A release halts before an entry above it, wherever it meets one.** Each entry names the release that wrote it before anything else in it, so a member can judge an entry it could not decode. The rule holds while a member rebuilds as well as while it runs, and is applied before the member writes anything.
- The leader writes the expansion and the finalize once every control-plane member runs N+1. That check is advisory, since a member can roll back just after it; each member enforces the rule as it applies the entry.
- Every member records the cluster version durably as it applies a finalize entry. A binary refuses to start if that version is above its release or more than one release below it; it halts at any log entry it cannot decode, at any expansion it cannot apply and keep, and at a finalize entry whose version is above its release; and it becomes leader only once it has applied the whole log. Version entries use an encoding every release can decode ([ADR 0009](0009-sqlite-under-raft-in-process.md)). So a node that boots its fallback image after finalize stops, even if it had not yet applied the finalize entry.
- Safety rests on those rules (refusing to start, halting, and leading only once caught up) and on the agent's own check below, not on anything the leader checks. The leader's checks before finalize and before it places work on a node keep plans honest and upgrades moving.
- Rollback until finalize and expansion before finalize hold together only if N can run on whatever expansion it may meet. An expansion N cannot apply and keep, written in any entry before the finalize entry, even the one just before it, lets a member that applied it roll back onto a layout its binary does not know ([spike-upgrade-model.md](../research/spike-upgrade-model.md)). How the expansion is applied is open (see Open). Contracting changes are applied at or after the finalize entry. The model that checked these rules had three members, one release step in most runs, and at most 14 log entries; at two release steps with lagging members, the runs for both open options stopped after 10 minutes without finishing or finding a violation ([spike-upgrade-model.md](../research/spike-upgrade-model.md)).
- Every change to a core kind is written twice, as an expansion in one release and a contraction in a later one. A release that needs a contraction cannot skip the release before it. The start check below enforces this, and the rollout offers a member only the release after the cluster version.

### Behavior and mixed versions

- Behavior is gated like shape. New scheduler, autoscaler or derivation behavior, and reads of new fields, turn on only at the finalized cluster version, so leadership moving between N and N+1 members during an upgrade does not flip what the controllers decide.
- Code that reads a core kind must work at both the previous and the current cluster version until finalize, and an N leader preserves kind fields it does not understand, by field identity, when it writes results. A field of the entry format itself is written only after finalize, so a member that meets one it does not know halts. Mixed-version tests elect an old leader mid-upgrade.
- **A release may let a decision's copies grow.** The list of fields a decision kind copies may gain, at its end, fields that the same release adds to the kind they come from, and changes in no other way (P0512). Without this no release could add a field that a node must act on. A decision made before holds no such copy, and it is compared as the default the field came with, so that an upgrade starts no instance again. That default stays the one compared if a later release changes the field's default.
- A control-plane member halted on an older release is not away: it blocks finalize until an operator reinstalls it on the current release or removes it from the control plane, and the finalize plan names it.

### One member: the release finalizes at its start

After the log is applied and before admission opens, the server judges the store at one read point, whole, before anything is written. It compares the store's kinds and its controllers' declarations ([ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md)) with its own and prints a plan.

- **Refused, with nothing of a seed written:** a store at a newer cluster version (P0506); one more than one release behind (P0527); one at this release's version whose seed differs, since another build of the same release made it (P0507); one whose changes are not all compatible ([ADR 0002](0002-one-revision-per-kind.md)); and one where a controller that the release retires, or whose new declaration no longer writes a kind, left rows of that kind, which no controller could then change or end (P0522). An older store is judged on a copy, so a refusal leaves every byte of its folder.
- **Bringing it forward is one finalize entry,** written by the release's actor and made only of row-level parts: the new kind revisions and kinds, the updated kind objects, an actor for each new controller, the declarations that differ, a retire and tombstone for one the release no longer seeds, and the new cluster version. After it every kind and declaration of the release is stored, or nothing is. An entry that does not apply is a fault of the release: the start is refused (P0517), and nothing of the entry is written. It runs before any controller, so no controller of the new release decides under an old declaration.
- **The bootstrap entry records the cluster version the store starts at,** so a database rebuilt from the log by a newer release starts from the right one.
- **A person's added field on a seed kind survives,** the only change a person may make to it (P0519, [ADR 0001](0001-kinds-are-objects.md)). The release keeps every field and migration step added since its own last revision, and plans no finalize when nothing else differs.
- **What a release may change in place:** a new kind, a new field with a default, a wider enum, a new diagnosis or its words, a declaration, a budget. A list of records may gain sub-fields that come after the stored ones, are not required and have no default; a record stored before holds no key for them and reads as it did. A change of a field's type (P0508), a field or a diagnosis taken away (P0509, P0514) need migration steps, or are refused.
- **A release may change the default of a field** that is required in neither revision and has a default in both, because a default is filled when an object is written and a stored object holds its own value ([ADR 0002](0002-one-revision-per-kind.md)). The plan says `its default changes from A to B; objects keep their values`. A default added or taken away is refused (P0516).
- **A crash in the finalize entry's apply leaves the store at the old version or the new one,** never a mix.
- **The applier halts at a finalize entry whose cluster version is above its release,** before it applies anything of it, and says to start that release or later.
- **A start after a finalize may use the snapshot from before it.** It trusts the earlier release's stamp, up to its own release, and applies the log after it, the finalize included ([ADR 0009](0009-sqlite-under-raft-in-process.md)). Cost: a newer release applies the older release's entries after the snapshot with its own applier, and only a comparison from outside of the two databases shows that it applies them as the older release did.
- Before a raise, a command given a copy of the store prints the plan this release's server would print, or its refusal, and writes no store entry. Restore runs the same plan on its copy.

### Nodes

- **The node protocol follows the same rule** ([ADR 0033](0033-the-node-link.md)). A control plane speaks its own release's version and the one before, so nodes are raised after it, one at a time. A shipped version's messages are frozen in the code, pinned by a hash over every message, field, refusal code and reason, and decoded from recorded frames by every later gate.
- Node agents follow the same rule from the other side. The control plane supports agents one version behind the cluster version, so until finalize a binary serves agents two releases below itself; an agent, like a member, runs at most one release above the cluster version.
  - The plan for finalizing N+2 lists every node whose agent is still on N, and refuses while any reachable node is on that list. A node that is away, such as a powered-off machine or an Intermittent laptop, does not block finalize: it is listed, and when it rejoins its agent upgrades before it receives work.
  - The agent itself checks its release against the cluster version, through a handshake that is never contracted, before it takes any work, including work queued before it left; the finalize check reads observed reachability, which the log cannot order against placements.
  - The hello carries the agent's release and the one protocol version it is written in. The control plane refuses an agent whose version it does not speak, and one with a release below the cluster version minus one. An agent whose release is above the cluster version plus one takes no work. A control plane sends an older agent nothing it cannot read or would act on wrongly ([ADR 0033](0033-the-node-link.md)). A node that cannot upgrade is retired and joins again.
- Managed nodes get new agents with their image. Self-managed nodes need their own upgrade path for the agent binary, with a rollback. It is designed before the first release, because it is the first upgrade that will ever run.

## Considered Options

- **Each binary migrates the seed on start.** Rejected: the first upgraded member changes shapes the others still depend on, and a rollback cannot undo it.
- **Incompatible seed changes with a stop-the-world upgrade.** Rejected: every upgrade becomes an outage of the control plane, and its rollback is a restore from backup.
- **Replicas re-run changesets.** Rejected: identical results then depend on every replica running identical code, which a rolling upgrade breaks by design.
- **Refusing to start N once N+1's expansion is in the log.** Rejected: the point of no return moves from finalize to the expansion, and an N+1 that fails its health checks after expanding halts every member until an operator boots a fixed N+1 ([spike-upgrade-model.md](../research/spike-upgrade-model.md)).

## Consequences

- What a restore to before a finalize does is open (below). A member restored with an old image halts as it catches up, by the rules above.
- An upgrade can be rehearsed in a nested cluster forked from real state ([ADR 0021](0021-nested-clusters.md)), running the new build against a copy of the cluster's history.
- A store of a small size for each shipped release is kept in `rewrite/golden`, so the repository grows with each release.
- What an earlier install left behind can be taken over by a fresh store, a volume by its label ([ADR 0006](0006-volume-classes.md)) and secrets under the kept root key ([ADR 0029](0029-secrets.md)). That brings back a lost machine and is no way to upgrade.

## Open

- **How an expansion reaches the layout before the point of no return.** Limited forms: expansions are only forms every N binary applies and keeps without understanding them, such as a new table or a new nullable column, applied by their own entry before finalize. Rollback keeps working and a large backfill can run in chunks before finalize, but renames, type changes and new constraints cannot be expansions, the preserve clause above carries weight, and finalize must recompute N+1's derived fields on rows N wrote after the expansion. In the finalize entry: the finalize entry itself applies the expansion, so no N binary meets it and the preserve clause is not needed, but nothing uses the new layout before the point of no return, and a backfill too large for one entry cannot be split after finalize without a second switch; it fits only if benchmark B3 shows realistic backfills fit in one entry ([spike-upgrade-model.md](../research/spike-upgrade-model.md)). On one test node, a migration of 150,000 objects as one log entry stalled decisions for almost 7 seconds, while the same migration in chunks behind one switch took about 8 seconds with decisions still flowing ([spike-store.md](../research/spike-store.md)). That measurement favors limited forms, since a large backfill does not fit in the finalize entry without a long stall. With one member and compatible changes only, the platform takes "in the finalize entry": a compatible change rewrites no row, so its entry stays small. It is recommended for one member and not yet confirmed; it says nothing about several members or a backfill.
- **What a restore to before a finalize does.** Forced: a restored store can carry a cluster version below the one the members' binaries were finalized at, so without a rule the cluster version moves back ([spike-upgrade-model.md](../research/spike-upgrade-model.md)). Option A: the restore re-applies that finalize on top of the backup. Cost: the restored store is not the state that was backed up, and anything the finalize changed is in it. Option B: every member boots a binary that supports the restored cluster version. Cost: where the restored version is more than one release behind, an operator reinstalls members before the restored control plane runs; and nodes must learn that the cluster went back, which the recovery generation tells them ([ADR 0009](0009-sqlite-under-raft-in-process.md)). Either way, the restore's plan says what it will do. Option A is recommended and not yet confirmed: a restored store at an older cluster version is brought forward at the next start, and restore's plan says so; a backup of a store at a newer cluster version than the restoring release is refused with the server's reason.
- **What a release compares, for the owner to confirm.** The release's own needs, one way: its kinds and declarations against the stored ones. The other option, the stored seed kinds equal to the compiled seed, would refuse a store whose root had changed a seed field the release does not read.

## Not built yet

One release exists, so no store has been carried between two shipped ones. The start above is built and is tested against a stand-in for the release before the first ([rewrite/golden](../../rewrite/golden/README.md)). Not built:

- **Finalize as a step a person approves,** and everything that needs more than one member: the check that all run N+1, a leader of the old release elected mid-upgrade ([rewrite/PLAN.md](../../rewrite/PLAN.md), M3).
- **A release that carries migration steps,** a contraction, and an expansion too large for one entry.
- **The raise of an install by one command,** with signed bundles and a rollback (M2), and the command that prints a release's plan for a copy.
- **A node's own check of the cluster version,** the finalize plan's list of nodes, and a control plane that speaks two protocol versions: there is one.

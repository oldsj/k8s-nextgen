# Three pieces on the store alone: rollback, a write token for an agent, and a bundle

This plan covers the three pieces the build plan lists next for the store alone, which need no node ([build-plan.md](../../../docs/build-plan.md), "What comes after"):

1. Rolling a tenant back to an earlier time in one apply.
2. A token scoped to one tenant that may write, for an agent ([ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)).
3. A bundle exported from one store as one hash and imported into another with no registry reachable.

When it is done:

- `nextgen rollback --tenant T --to POINT` plans and applies one changeset that makes T's declared objects what they were at a read point. It is admitted like any other changeset, it is in history, and it can itself be rolled back.
- `nextgen token add ... --agent A --tenant T --write` makes a token that plans and applies in T and the tenants below it and nowhere else. It never approves, never makes a token and never reads above T. Its writes are charged to the agent and belong to its person. By default each of its changesets needs a person's approval.
- `nextgen bundle export` writes a folder named by one hash. `nextgen bundle import` checks the hash and every file before it writes anything, then applies the objects and stores the artifacts. The same hash exported again from the importing store shows the same objects and artifacts arrived.

**A word about a word.** The build plan's sentence for the third piece is the origin's: "A release is exported from one store as one hash and imported into another with no registry reachable; the same hash gives the same objects and images." In the glossary a release is a version of the system's own binaries, and Release is on the Avoid list of both Bundle and Changeset. This plan says bundle. An image is an artifact in the glossary; this plan says artifact, and `image` only for the workload's field of that name.

It is planned at commit `8a4ac8f`. It is a prototype of the design, and the owner leans toward a clean rewrite afterwards. So each slice names the invariants its script steps prove, in sentences that do not depend on this code.

## What the origin asks of each piece

From [origin.md](../../../docs/origin.md), word for word:

- **Rollback.** "**Time travel.** You can query the cluster as it was at 03:00 and diff it against now, or roll the whole tenant back." And: "**Real plan and apply.** The server computes the exact diff and blast radius before committing, and applies a multi-resource change atomically, so a release is never half-applied."
- **The token.** "**An API safe for agents to operate.** Typed diffs, blast-radius estimates and capability-scoped credentials come from the same plan and identity machinery."
- **The bundle.** "**Content-addressed everything.** Images, config and controller modules are hashes, and the cluster is its own registry. A release is one hash, which makes air-gapped transfer and attestation nearly trivial."

Three places where this plan stops short of those sentences are marked "departs from the origin" below: a rollback covers one tenant's own objects and not its children's; the token is scoped by tenant and a fixed list of kinds, not by a capability per operation; and after an import the control plane holds the artifacts but no node can fetch them from it yet.

## What exists today, checked against the code

Read at commit `8a4ac8f`. Nothing was run for this plan.

### For rollback

1. **History can be asked.** `internal/store/history.go` has `AsOf`, `ObjectAsOf`, `ListAsOf` (a tenant's objects of a kind as they were at an index, by the names they had then), `RefsFromAt`, `IndexAt` (a commit time to the last entry at or before it), `CommitTimeAt` and `Changed` (every object of a tenant's declared kinds written between two indexes, read as of both). `readPoint` in `internal/api/history.go` takes `GENERATION.COUNTER`, a bare counter or an RFC 3339 commit time. A person can run `get --at`, `list --at`, `history --id` and `diff --from A --to B --tenant T`.
2. **An as-of read is not converted.** Each object is shown in the kind revision it was written under, not the one current at the read point or now ([ADR 0002](../../../docs/adr/0002-one-revision-per-kind.md)). `kinds.Change.Migrate` (`internal/kinds/migrate.go`) converts one object through one kind change, and admission's `scan` (`internal/admission/migrate.go`) uses it for a live migration. Nothing replays the changes of a span.
3. **A changeset writes one tenant.** `admission.Changeset` is puts and deletes by kind and name; `evaluate` (`internal/admission/evaluate.go`) checks them against one view and one tenant. At most 1,000 changes (P0602) and 8 MiB an entry (P0603). An object's kind is resolved in the view from before the changeset, so a new kind and its first object cannot share one (P0202).
4. **Delete is built for some kinds only:** workloads, volumes, routes, domains, gateways and the kinds a tenant below the root declares whose objects nothing converges. A delete of a tenant, a kind, a secret or an identity provider is refused (`CodeKindChange`).
5. **The writer rule holds for every put and delete.** A change to an object whose writer is someone else is refused P0401 ([ADR 0004](../../../docs/adr/0004-one-writer-per-object.md)).
6. **Some fields and kinds are not an author's to write.** `secret_versions` is recorded by the store (P0505). Secret objects are written by `secret set` only (P0403), and their values are in the secret provider, never in history. Actors, grants and nodes are written by enrolment only (P0402). Controller declarations are the release's (P0803).
7. **A name is reused at once, with a new identity.** `Object(tenant, kind, name)` reads live objects only, so a put under the name of a retired or retiring object inserts a new object ([ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md)).
8. **Approvals bind to the canonical diff.** `Approve` stores the changeset's input and the canonical diff's hash; `Apply` with an approval evaluates the stored input again in its turn and refuses P0702 when the canonical diff differs ([ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md)).
9. **Each row can say where it came from.** `Change.Source` is kept on the row and shown by `get` as `source`. The request's content covers it; the canonical diff does not.
10. **There is no rollback.** [design.md](../../../docs/design.md) (State store) says so.

### For the token

11. **A token is a line in a file, not an object and not a signed credential.** `authz.AddToken` (`internal/authz/authz.go`) appends a line with the token's SHA-256, the actor's identity, type and name, an agent's person, the roles and the tenant. The token is random and shown once. `token add` and `token remove` edit the file on the control-plane machine; no API makes a token. The server looks at the file once a second and at each request (`tokensNow` in `internal/api/nodes.go`), and enrolment (`Admitter.Enrol`, `internal/admission/actors.go`) makes actor and grant objects match it.
12. **Agent tokens exist.** `token add --person P --agent A --role admin` makes an agent's token on the root. The person is the writer, the agent is the actor (`Principal.Writer`, `AgentID`), the changeset's entry carries both, and request IDs and fair-queue turns are keyed to the agent. `stage1.sh` shows "owner via agent-a" in `changesets`.
13. **Usage is charged to the agent.** `store.Charge` (`internal/store/usage.go`) charges a changeset or approval to its tenant under its agent if it has one, else its writer. `nextgen usage --tenant T` prints it by actor.
14. **A token below the root reads only.** `token add --tenant T` writes an admin grant on T, and `Grants.Authorize` refuses a token whose line holds below the root every operation (A0101). It reads through `Scope` on the routes wrapped by `authAs(..., true, ...)`: object, objects, kinds, history, referrers, usage and diff. A missing object and one it may not read get one answer (H0101). The bound is on the token's line, not in the grant: the grant says admin.
15. **Plan and apply take the tenant from the request's body,** and the hook sees only the query's `tenant`. A refused plan's hint lines can name an object in a tenant above (`refResolver.hints`, `internal/admission/refs.go`); ADR 0022 says that is safe only because a token below the root cannot plan.
16. **No token expires, and no command lists tokens.** A line carries when it was added and nothing else about time.
17. **Nothing can require an approval.** ADR 0027: "the first build has no policy that can require one". An agent's token on the root may approve today: `Approve` records `Agent` on the approval (read in the code, not run).
18. **One surface is already refused to agents:** `secret reveal` ([ADR 0015](../../../docs/adr/0015-agent-native.md)).

### For the bundle

19. **The control plane holds no artifact.** A workload's `image` is a string of at most 512 characters. The node agent pulls it from a registry with skopeo into one OCI layout on the node (`internal/agent/image/image.go`, `Cache.Pull`), keyed by a tag made from the qualified name, and reports the manifest's digest as `image_digest`. `Cache.check` compares a manifest by its hash and its config and layers by size only. The fake node reports the SHA-256 of the image's name.
20. **Backup and restore copy one whole store.** A backup is the store's snapshot, log segments, sealed secrets and token file, listed in a MANIFEST with a SHA-256 each and a MAC under a key derived from the secrets root key (`internal/restore`, `nextgen backup mac`, `nextgen restore`). It restores that store. It is not addressed by one hash, carries no artifact, and cannot be brought into a store with state of its own. The logical export [ADR 0009](../../../docs/adr/0009-sqlite-under-raft-in-process.md) asks for is not built, and is not this piece.
21. **A canonical encoding and a pin exist.** `kinds.Canonical` re-encodes JSON with sorted keys, no spaces and exact numbers. `kinds.SeedHash` hashes the seed without identities, and `SeedPins` holds one hash a release, checked by `debug seed --check`.
22. **Identities are per store.** `kinds.Seed` makes new identities for every seed kind, field space and actor at each bootstrap, so nothing carried between stores can name a thing by identity. The changeset's wire form names kinds, objects and fields by name.
23. **The word bundle is taken twice in the code,** for other things: the OCI runtime bundle umoci unpacks (`internal/agent/image`) and the script esbuild makes from a source file (`internal/authoring/bundle.go`).

## Decisions

Each is taken for the build unless the owner overturns it. Each is marked "follows from" an ADR, or "new: for the owner to overturn" with what overturning costs.

### Rollback

**1. What "an earlier time" names.** *Follows from [ADR 0002](../../../docs/adr/0002-one-revision-per-kind.md) and the read point as built.*
- **Options:** a log index; a commit time; a changeset.
- **Recommended:** a read point, in the forms `--at` already takes: a log index or a commit time, which resolves to the last entry at or before it. `--before-changeset C` names the index before C's entry, and comes in slice 5. The plan prints the index and its commit time.
- **Refused (P1001):** a point before the bootstrap, after the last entry, or in an earlier recovery generation. The store's index compares counters without the generation, so a read across a restore can resolve wrongly.
- **Cost:** a person who knows "about 03:00" gets the last entry at or before 03:00, which may be hours earlier on a quiet store. The plan shows that entry's time.

**2. What one apply contains, and where it is computed.** *The content follows from ADR 0002 and design.md: "a changeset generated from the tenant's declared state at a past revision, shown as a plan like any other". Where it is computed is new: for the owner to overturn.*
- **Options:**
  - **A. The tool computes it.** It reads the tenant then and now, writes a changeset file and applies it. No server change. A write that lands between the reads and the apply survives the rollback, and the plan a person read is not what applied.
  - **B. The server computes it inside the turn.** The changeset on the wire is `{"rollback": {"to": POINT}}`, with no changes of its own. At the top of `evaluate` the server reads the tenant's content at the point and now, in the turn's own view, and turns the difference into puts and deletes. Everything after that is the ordinary evaluation.
- **Recommended: B.** Admission is in commit order, so after the rollback's entry the tenant's content is the content of the read point, exactly. References, the writer rule, retirement, holds, the 1,000-change and 8 MiB limits, the request ID and approvals apply with no code of their own. An approval of a rollback stores the same small input; at apply the server computes it again and refuses P0702 if the canonical diff moved.
- **It is itself in history.** It is a changeset with an actor. A later rollback to the index before it undoes it.
- **Cost:** the turn reads history while it holds the one write turn, under the scan budget, so a rollback of a large tenant delays every tenant's writes for its read. Slice 4 prints the turn's time for 1,000 objects. A rollback of more than 1,000 changes is refused, and is not split, because two changesets are not one apply. To overturn toward A: delete the server's expansion and keep the tool's command; one apply is then no longer exact.

**3. Which objects: one tenant's own, by name.** *New: for the owner to overturn. Departs from the origin.*
- **Recommended:** the tenant's own declared objects, as `diff --tenant` reads them. For each kind and name, the live object at the read point is compared with the live object now. A tenant below it is another changeset.
- **Cost:** the origin says "roll the whole tenant back". A team with `payments/prod` and `payments/staging` runs two rollbacks, and they are not atomic together. To overturn: a changeset that writes several tenants, which admission, the fair queue's key, the usage charge and the canonical diff all assume it does not.

**4. Objects created since: deleted, as a retirement.** *Follows from [ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md).*
- A delete in the rollback is a delete: refused while a live referrer outside the changeset depends on the object (P0301), accepted and waiting while a decision or a retiring referrer holds it, with the plan's `waits` lines.
- An object created since of a kind delete is not built for (an identity provider) stays, and the plan lists it under "not rolled back".

**5. Objects deleted since: put again, with a new identity.** *Follows from ADR 0008: "Deleting an object and creating another with the same name gives the new one a new identity".*
- **Options:** put again as a new object; or bring the old identity back from its tombstone.
- **Recommended: a new object.** The plan line names the old one: `+ workload api (a new object; api <identity> was retired at index N)`.
- **What that does to what named the old one.** A reference names its target by name and binds by identity. One still waiting for the name resolves to the new object in the rollback's entry. Decisions, outcomes and history about the old identity stay with it as evidence: `history --id OLD` ends at its retirement, and the new object's history starts at the rollback. A late report about the old instance cannot attach to the new object.
- **A name that was deleted and made again since** is one live object under the name then and one now. The rollback updates the one that is live now to the old fields; it keeps its identity.
- **Cost:** a rollback restores content, not identity. Anything outside the store that kept an identity, such as a dashboard link, points at the retired object. Bringing an identity back would need a tombstone that can be lifted, against ADR 0008's reason for tombstones, and a change to `internal/store`.

**6. Kind revisions changed since.** *Follows from ADR 0002: "a new changeset of current shapes ... converted forward through the migrations since ... Kinds are not rolled back with it."*
- Kind objects are never rolled back. A kind created since stays.
- Slice 4 refuses (P1003) a rollback that would put back an object written under a kind revision that an incompatible change has since replaced, naming the kind and both revisions. A compatible change is no obstacle: the put carries the old fields by name and the new field takes its default, which the plan shows.
- Slice 5 converts forward: it replays each kind change's declared steps with `Change.Migrate`, and lists each value a step dropped as not restorable (W0901).

**7. What a rollback never touches.** *The secret and volume rows follow from design.md (State store) and [ADR 0029](../../../docs/adr/0029-secrets.md). The list of kinds is new: for the owner to overturn.*

| Left alone | Why | What the plan prints |
|---|---|---|
| Kind objects | ADR 0002 | `kind ticket: revision 3 now, 2 then; not rolled back` |
| Secret objects, their values, and `secret_versions` | Values are not in history; `secret set` and `secret roll` decide versions (P0403, P0505) | `workload api keeps secret db at version 3; it ran version 2 then` |
| Actors, grants, nodes, controller declarations | Enrolment's and the release's (P0402, P0803) | nothing: no tenant below the root holds them |
| Child tenant objects | Their fields are the parent's settings for the child: its gateway and, once write budgets land, its budgets. Delete is not built for them | `tenant dev: created at index N; not rolled back` |
| Decisions and observations | Controllers converge the declared state again; the plan's change effects say what restarts | the ordinary effect lines |
| Volume data | A volume put again is a new, empty volume | `volume db is new and empty; the data of db <identity> is not restored` |
| Usage, write budgets' levels, tokens, stored request replies | They record what happened; a rollback is one more thing that happened, and is charged | nothing |

- **Cost of the kinds list:** a child tenant's changed gateway or budget is not put back by its parent's rollback. To overturn for one kind: remove it from one list in `rollback.go`.

**8. Who may roll back.** *Follows from [ADR 0004](../../../docs/adr/0004-one-writer-per-object.md): "A rollback applied by someone other than the writer is rejected like any other write".*
- A rollback that would change or delete another writer's object is refused P0401, naming each object and its writer. Nothing is applied. A tenant with two writers is rolled back by neither alone; a recorded transfer of writer is not built.

**9. A rollback and a spent write budget.** *New: for the owner to overturn.*
- **Options:** refused like any changeset (Q0102, once write budgets' slice 2 lands); or never refused, as a delete is.
- **Recommended: refused.** A rollback writes puts, which grow the log. If it were never refused, alternating between two read points would be a writer no budget bounds. The way out of a spent budget stays the parent's: a change to a child's budget is never refused.
- **Cost:** a tenant in debt because of a runaway writer cannot roll that writer's work back until its budget refills or its parent raises it. To overturn: one line in write budgets' `alwaysAdmitted`.

**10. How history shows a rollback.** *New: for the owner to overturn.*
- **Recommended:** each row a rollback writes carries its origin, `rollback to INDEX`, in the row's existing source field. `get` and `history` show it. No entry-format change.
- **Cost:** `changesets` does not mark the changeset as a rollback; only its rows do. To overturn: an optional field on the entry's changeset record, at the cost every entry-format change has (an older binary halts on it, the second store must decode it, and the log keeps it for good).

**11. What a plan of it prints.** The read point with its commit time and the index read at; then the ordinary plan (objects, fields with old and new values, defaults, change effects, references, waits, warnings); then "not rolled back", one line per row of decision 7 that applies and per kind change of decision 6; then counts of puts, deletes and unchanged. A rollback with nothing to change answers unchanged and writes nothing.

### The write token

**12. What the token is.** *Follows from ADR 0022 as built.*
- **Recommended:** what tokens are today: a random bearer token whose SHA-256 is a line in the token file. Its actor and grant are objects, written by enrolment. Two optional fields are added to the line: `write` and `expires`.
- **Rejected for now: a signed credential, or a delegation object in the store** ([research/access-and-delegation.md](../../../docs/research/access-and-delegation.md), section 2). Both need sign-in for agents and a way for a person to create one with a passkey, which are not built.
- **Cost:** the token is a bearer token: whoever holds it can use it from anywhere that reaches the API until it expires or is removed. What bounds it is on the line, so the store's grant still says admin on the tenant, and history does not show the bound.

**13. What it may write.** *New: for the owner to overturn. Departs from the origin.*
- **Options:** the tenant only; the tenant and those below it; a role with a list of operations per kind.
- **Recommended:** plan and apply, rollback included, in the token's tenant and the tenants below it, as its reads already reach. It writes objects of every declared kind that tenant sees except `tenant` and `kind`, beside the kinds no person writes (decision 7).
- **Why not tenants and kinds:** a tenant object in T holds a child's gateway and, with write budgets, the child's budgets; a kind change runs a migration over every tenant below. Both widen what the token can reach, and each needs its own bound.
- **Cost:** an agent cannot make a tenant for a pull request or declare a kind. The scope is a tenant subtree and a fixed list, not the origin's "capability-scoped credentials". To overturn for one kind: one entry in one list in `writescope.go`. What a role contains stays open in ADR 0022.

**14. What it may never do.** *Follows from ADR 0022, [ADR 0015](../../../docs/adr/0015-agent-native.md) and the research note's recommendation that a delegation "never includes `approve` or `grant`".*
- **Make or change tokens, actors or grants.** No API does, and it holds no file on the control-plane machine.
- **Change a budget or its own tenant's limits.** Its tenant's object lives in the parent, outside its scope, and it writes no tenant object.
- **Approve,** its own changeset or anyone's.
- **Read above itself.** Reads stay as slice 2 of stage 3 built them. A plan shown to it withholds the identity of a reference's target in a tenant it may not read, as reads do, and a refused plan carries no hint line from a tenant above.
- **Set, stage, roll, reveal or destroy a secret; take a snapshot; remove a node; say a restored control plane is live.** Those routes stay refused (A0101).
- **Tell a sibling tenant from a missing one.** A write to either gets one answer (A0107), decided before any read whose cost depends on the tenant.

**15. How it is made, listed, expired and removed.** *New: for the owner to overturn.*
- **Made:** `token add --file F --person P --agent A --role admin --tenant T --write [--unapproved] [--expires 24h]`, on the control-plane machine. `--write` is refused without `--agent` and a tenant below the root. `--expires` defaults to 24 hours for a write token and has a maximum of 30 days.
- **Listed:** `token list --file F` prints each line's actor, tenant, what it may do, when it was added and when it expires. The file holds no token, so none is shown.
- **Expired:** `Tokens.Find` treats a line past its time as no line, and the request is refused A0106, with no restart. The once-a-second look ends its open requests, as a removed line's are ended.
- **Removed:** `token remove --person P --agent A`, as today: refused at the next request.
- **Cost:** making a token needs a shell on the control-plane machine. An expired line's actor and grant stay in the store until the line is removed. To overturn the default expiry: one constant.

**16. Whose writes they are.** *Follows from ADR 0004 and write budgets' slice 1.*
- The person is the writer and the agent is the actor. The person, with a token of their own, can change what the agent wrote. The agent can change only what its person wrote (P0401 otherwise).
- Usage is charged to the tenant under the agent, and the fair queue gives the agent turns of its own. A write budget, once enforced, refuses the agent's changeset with Q0102 like a person's.

**17. How it meets approvals.** *New: for the owner to overturn. ADR 0027 says no policy can require an approval yet; this is the first rule that does.*
- **Options:** the token applies directly; the token only plans, and a person applies; the token's apply must name an approval.
- **Recommended: the line says which, and the default needs an approval.** The agent plans and hands the changeset file to a person. The person runs `approve -f FILE --tenant T --for P`, where P is the agent's person, and may be P. The agent runs `apply --approval A`. ADR 0027 already allows this: an approval is applied by its proposer "directly or through an agent acting for them". An apply with no approval is refused A0108. `--unapproved` makes a token that applies directly, and `changesets` shows such a changeset with the agent and no approval.
- **The approver is a person with a token on the root,** because nothing else may approve in the first build. The approval is evaluated as the person P; the agent's apply is then checked against the token's tenant and kinds as well, so an approval never widens the token.
- **Cost:** the file travels outside the store, since no proposal object exists. One person can approve their own agent's change, so this is a person's consent, not a second person's. To overturn the default: flip one flag's meaning.

### The bundle

**18. What a bundle is here.** *New: for the owner to overturn. [ADR 0005](../../../docs/adr/0005-no-hub-above-clusters.md) and design.md say only that a change travels as a bundle and that a bundle is one hash.*
- **Options:** the kinds and the seed; a changeset as a person wrote it, plus the artifacts it names; a tenant's content at a read point, plus the artifacts it names.
- **Recommended: a tenant's content at a read point.** It is the puts that make the tenant's declared objects on an empty tenant: workloads, volumes, routes, the kinds the tenant declared and their objects. It is what "exported from one store" can mean, and ADR 0016 already calls a bundle "a finished change".
- **Left out of every bundle:** tenant objects, secrets, actors, grants, nodes, controller declarations, and the kinds that live only in the root (gateways, domains, identity providers). The bundle lists under `needs` what its objects refer to and it does not carry: each secret by name and field, each gateway by name.
- **Secrets are references, never values.** *Follows from design.md: "Bundles carry references, never values."*
- **Cost:** a bundle is a whole tenant, not a chosen set of workloads. To overturn toward a chosen set: a filter on export; the hash and the import do not change.

**19. What the one hash covers, and how it is computed.** *New: for the owner to overturn.*
- **Covered:** one document, `bundle.json`: the format number; each kind the objects use, by name, with the hash of its shape, or its whole definition if the tenant declared it; each object by kind and name with every field by name after defaults, in kind and name order; each artifact by the `image` string that names it, its manifest's digest, size and platform; and `needs`. The hash is the SHA-256 of that document's canonical bytes.
- **Each artifact's bytes are covered through its digest:** the manifest's digest covers the digests of its config and layers. So the one hash fixes every byte, provided import checks every file against its digest (decision 22).
- **Not covered:** identities, revisions, writers, log indexes, commit times, the tenant's path, the store, who exported it. Those go in `provenance.json`, which the hash does not cover. So two stores that hold the same content give the same hash, which is what the demonstration's sentence asks.
- **The canonical encoding:** `kinds.Canonical`, as the seed's pin uses: sorted keys, no spaces, numbers as written. Values are written from stored values by `kinds.Display`, the function plans use.
- **How it stays stable across builds:** a pin. One fixed tenant in `examples/store-pieces` has its hash written in the script and in a Go test, as `SeedPins` does for the seed. A build that changes the encoding fails both.
- **Cost:** the encoding inherits Go's JSON escaping, which a rewrite in another language must match byte for byte; the pin is what catches a miss. To overturn toward RFC 8785: a new format number and new pins.

**20. The file format.** *New: for the owner to overturn.*
- **Options:** one file (a tar); or a folder.
- **Recommended: a folder that is an OCI image layout with two more files.** `bundle.json`, `provenance.json`, `oci-layout`, `index.json`, and `blobs/sha256/HEX` for each manifest, config and layer. skopeo reads it as it is. To carry it, a person makes a tar; the hash is of the content, so it does not depend on the tar.
- **Cost:** "one file" needs one more command from the person. To overturn: read a tar stream in import and write one in export.

**21. How artifacts get in, and where they go.** *New: for the owner to overturn. Departs from the origin.*
- **Export takes artifacts from a local OCI layout** (`--artifacts DIR`), found by the tag the node agent's cache already uses for an `image` string. That layout can be a node's cache, or one a person filled with skopeo. The bundle commands hold no registry client, so "no registry reachable" is a property of the code.
- **Import puts them in an artifact store on the control plane:** an OCI layout in the store's directory, written through the API. Each file is hashed as it is received and refused unless it matches its name.
- **One platform a bundle,** named in `bundle.json`. A tag that names several platforms is exported for one.
- **Cost, and the departure:** nodes do not fetch from the artifact store. The node agent still pulls from a registry, so after an import a real node cannot run the workloads without one. "The cluster is its own registry" needs the node link to carry artifacts, which needs a node and is outside these pieces. The demonstration shows the artifacts arrive, whole, by digest; it does not show one run.

**22. What import checks, refuses and does.** *Identities follow from ADR 0008: the store assigns an identity at creation. The rest is new: for the owner to overturn.*
- **Before anything is written,** in this order: `bundle.json` hashes to the hash asked for, or to the folder's name (B0101); the format is known and the folder holds no file `bundle.json` does not account for (B0105); every file under `blobs/sha256` hashes to its name, and every artifact's manifest, config and layers are there (B0102); each kind's shape is the importing store's, by hash (B0103, naming the kind and the first field that differs); no `image` string is already held in the artifact store with another digest (B0104).
- **Then** the artifacts are stored, each skipped if present; then the objects are applied as one changeset in the tenant the importer names, by the importer, under the importing store's own admission. The importer is the writer. Each row's origin is `bundle sha256:HEX`.
- **A kind the bundle's tenant declared and the importing tenant lacks goes first, in a changeset of its own,** because a kind and its first object cannot share one. So an import is one changeset for a bundle of seed kinds, and two otherwise. A stop between them leaves the kinds and no objects, and the same import run again finishes it.
- **Identities are made new.** References inside the bundle are names, and resolve on import. "The same objects" means the same kind, name and fields after defaults, and the same references by name. The check is mechanical: exporting the importing tenant gives the same hash.
- **A second import of the same hash does nothing:** no file is stored and no entry is written; the answer is unchanged. Both of an import's changesets answer unchanged.
- **Import never deletes.** An object the tenant holds and the bundle does not is left alone.
- **Cost:** artifacts stored before a changeset that is then refused stay, unreferenced; nothing removes them. A kind whose shape differs between two releases refuses the bundle, so a bundle crosses releases only for kinds that did not change. Nothing signs a bundle: the hash proves the bytes are the ones the hash names, and says nothing of who made them. Endorsements are the design's answer and are not built.

### 23. Tests

- One Go test: the pinned hash of the fixed tenant, and the canonical form of one object with every base type.
- Everything else is `scripts/store-pieces.sh`: one script, one step per slice, `STEPS="1 3"` to pick, in the form of `scripts/referrers.sh`. It needs no node, except the fake node for sub-step 4.8.

## Slices

Seven, each about three hours to build and check. The order is the recommended one.

### Slice 1: a tenant's content at a read point, as one hash

- **Built:** one function gives a tenant's content at a read point: for each declared kind the tenant sees, less decision 18's left-out kinds, each live object by kind and name with its fields by name after defaults, less the fields the store records. `GET /v1/content?tenant=T[&at=POINT]` answers it in one read, behind the read scope tokens below the root already have. `nextgen content --tenant T [--at POINT] [--hash]`. The canonical form, its hash, and the pin. The function takes the kinds to leave out, because a rollback's list (decision 7) and a bundle's (decision 18) differ in the root tenant, and a kind's definition is listed apart from the objects, so a rollback compares objects only.
- **Files:**
  - new: `internal/content/content.go` (the form and its hash; imports no store), `internal/admission/content.go` (reads a view), `internal/api/content.go`, `internal/cli/content.go`, `scripts/store-pieces.sh`, `examples/store-pieces/`
  - changed: `internal/api/server.go` (one route), `cmd/nextgen/main.go` (one line)
  - `internal/store`: none. It reads through `List`, `ListAsOf`, `Kind` and `KindRevAt`.
- **Done when (step 1),** on two fresh stores:
  1. The fixed tenant is applied to store A as `shop` by one person and to store B as `market` by another. `content --hash` prints the same hash on both, and it is the hash written in the script. `PASS 1.1`
  2. One workload's `command` changes on A: the hash differs. Changed back: the hash is 1.1's. `PASS 1.2`
  3. A workload is deleted and put again with the same fields: the hash is 1.1's, and its identity is new. `PASS 1.3`
  4. `content --at I --hash`, with I the index before 1.2's change, prints 1.1's hash and names its read point with its commit time. `PASS 1.4`
  5. An object written without an optional field, and one written with that field at its default, give the same hash. `PASS 1.5`
  6. A read-only token for `shop` reads its content. Asked for `market`, and for a tenant that does not exist, it gets the same H0101 line. `PASS 1.6`
- **Invariants:** content is kind, name and fields after defaults, and nothing else: not identity, writer, revision, index, tenant path or time. Equal content gives an equal hash on any store. Content at a read point is what was live at that point.
- **A mutated build fails:** hashing an identity or a tenant path fails 1.1 and 1.3; reading now instead of the point fails 1.4; dropping defaults fails 1.5.
- **Existing script steps that change:** none.
- **What could go wrong:** an as-of read shows each object in the kind revision it was written under, so content at a point before a kind change is in the old shape; the answer names the kind's two revisions and the hash is of what it shows. A tenant with more objects than a person's read budget (10,000 rows) is refused R0101 for a token below the root.
- **Fallback:** no route; the tool pages `list --at` at one named index and hashes what it reads.

### Slice 2: a bundle of objects, exported and imported

- **Built:** `bundle export --tenant T [--at POINT] --out DIR` writes `bundle.json` and `provenance.json`, names the folder by the hash and prints it. `bundle show DIR`, `bundle verify DIR`. `bundle import DIR --tenant T [--hash H] [--plan]` runs decision 22's checks, less the artifact ones, and applies. All of it is the tool, over slice 1's route and the plan and apply routes.
- **Files:** new: `internal/bundle/bundle.go` (the document, its checks), `internal/cli/bundle.go`. Changed: `cmd/nextgen/main.go` (one line). No server file, nothing in `internal/store`.
- **Done when (step 2):**
  1. Export `shop` from A: hash H. Import into B's empty tenant `shop2`, by another person. `content --hash` on B equals A's, and `bundle export` from B names its folder H. `PASS 2.1`
  2. One byte of `bundle.json` flipped: import is refused B0101, and B's last index has not moved. `PASS 2.2`
  3. The same bundle imported again: "unchanged", and B's last index has not moved. `PASS 2.3`
  4. On a store whose tenant already declares the kind `ticket` with another field: refused B0103, naming `ticket` and the field; nothing written. `PASS 2.4`
  5. A workload that names secret `db`: `bundle show` lists it under `needs`; no file in the folder holds the secret's value; import into a store without `db` is refused by the existing rule (P0501), and applies once `secret set` has made it. `PASS 2.5`
  6. On B, `get` shows each object's origin as `bundle sha256:H`, and no identity equals A's. `PASS 2.6`
  7. An object added to `shop2` by hand survives a third import. `PASS 2.7`
- **Invariants:** one hash names one set of objects. An import checks the hash before it writes. The same hash gives the same objects, shown by exporting again. A second import changes nothing. A bundle holds no secret value.
- **A mutated build fails:** skipping the hash check fails 2.2; importing by identity fails 2.6 or is refused; writing on a second import fails 2.3.
- **Existing script steps that change:** none.
- **What could go wrong:** a kind's shape hash must leave out identities, or no two stores agree; the route `GET /v1/kinds` returns them, so the tool strips them. An import that declares kinds is two changesets (decision 22), so it is not one apply; sub-step 2.1 uses a tenant that declares a kind, so both paths run.
- **Fallback:** seed kinds only; a tenant that declares a kind is refused at export, saying so.

### Slice 3: artifacts ride in the bundle

- **Built:** `bundle export --artifacts LAYOUT` copies, for each distinct `image` of the bundle's workloads, its manifest, config and layers into the folder, and lists it in `bundle.json`; an `image` the layout lacks refuses the export (B0106) unless `--objects-only`. The artifact store: an OCI layout under the store's directory, with `PUT` and `HEAD /v1/artifact/sha256/HEX` (admin on the root; hashed while received, renamed into place, synced) and a call that records an `image` string's digest. `nextgen artifacts list`. Import runs every check of decision 22. `nextgen debug oci-make` writes a small valid layout with one layer, so the script reaches no registry.
- **Files:** new: `internal/artifact/store.go`, `internal/api/artifacts.go`, `internal/bundle/oci.go`, `cmd/nextgen/debug_oci.go`. Changed: `internal/api/server.go` (three routes), `internal/cli/bundle.go`, `cmd/nextgen/debug.go` (one line). It reuses `Qualify` and the tag rule of `internal/agent/image`, moved to a file both import. Nothing in `internal/store`.
- **Done when (step 3),** with every proxy variable set to a closed port and the artifact named under a registry name that does not resolve:
  1. Export from A with the layout: hash H2; `bundle.json` lists digest D for the workload's `image`. `PASS 3.1`
  2. Import into a fresh B. `artifacts list` shows D and each layer; every file in B's artifact store hashes to its name; `bundle export` from B, with B's artifact store as the layout, names its folder H2. `PASS 3.2`
  3. One byte of a layer flipped: refused B0102, naming the digest; B's artifact store and last index are as before. `PASS 3.3`
  4. A layer removed: B0102. A stray file added: B0105. `PASS 3.4`
  5. A second import: no file is stored (the server's count does not move) and no entry is written. `PASS 3.5`
  6. Another bundle that names the same `image` with another digest: refused B0104. `PASS 3.6`
- **Invariants:** the one hash fixes every byte of every artifact. Nothing is written until every file has been checked. The same hash gives the same artifacts, shown by their digests and by exporting again. No step reaches a registry.
- **A mutated build fails:** checking layers by size, as the node's cache does, fails 3.3; uploading before checking fails 3.3's "as before"; a registry lookup fails every sub-step.
- **Existing script steps that change:** none.
- **What could go wrong:** the artifact store is beside the store and outside backup's list of files, so a restore loses it; the limits say so. A layer of hundreds of megabytes makes the upload the first long request body on the API, against the TLS listener's 30 s bound on a body.
- **Fallback:** artifacts are carried and checked in the folder (`bundle verify`), and the control plane keeps none. The sentence then narrows to "the same objects, and artifacts checked on the importing machine".

### Slice 4: rollback in one apply

- **Built:** the changeset's wire form gains `rollback`; `evaluate` expands it at its top from two calls of slice 1's function; the plan gains the rollback section; `nextgen rollback --tenant T --to POINT [--plan] [--request-id ID]`; `approve -f` takes a file that holds a rollback. P1001, P1002 (a rollback beside other changes), P1003.
- **Files:** new: `internal/admission/rollback.go`, `internal/cli/rollback.go`. Changed: `internal/admission/types.go` (two fields), `internal/admission/evaluate.go` (one call), `internal/admission/admit.go` (`budget`: one case), `internal/cli/write.go` (the plan's new lines), `cmd/nextgen/main.go` (one line). Nothing in `internal/store`.
- **Done when (step 4),** in tenant `shop`, written by one person: workloads `a` and `b`, volume `v` that `b` mounts, and two objects of a kind the tenant declared. Index I0 and hash H0 are recorded. Then `a`'s command changes, `b` and `v` are deleted, `c` is created, and one declared object is deleted and made again with other fields.
  1. `rollback --to I0 --plan` prints I0 and its commit time; `~ a`; `+ b` and `+ v` as new objects naming the retired identities; `v` as new and empty; `- c`; `~` for the object made again, with its present identity. The last index has not moved. `PASS 4.1`
  2. `rollback --to I0`: `changesets` shows one more changeset; `content --hash` is H0. `PASS 4.2`
  3. `b`'s identity is new; `history --id` of the old `b` ends at its retirement; `get b` shows the origin `rollback to I0`. `PASS 4.3`
  4. A rollback to the index before 4.2's entry: `content --hash` is the hash recorded just before 4.2. `PASS 4.4`
  5. `--to` a commit time resolves to the index the plan prints. A time before the bootstrap and an index after the last are refused P1001. `PASS 4.5`
  6. With the setup made again, a second person with a token on the root runs the rollback: refused P0401, naming each object and the first person; nothing written. `PASS 4.6`
  7. The first person's rollback is approved; then one more object changes; `apply --approval` is refused P0702. Approved again, it applies. `PASS 4.7`
  8. With a fake node, `c` has a running instance: the rollback is accepted, its result says what `c` waits for, and `c` reads retired within the progress deadline. `PASS 4.8`
  9. After an incompatible change to the tenant's kind: refused P1003, naming the kind and both revisions. With 1,001 changed objects: refused P0602. Neither writes. `PASS 4.9`
  10. The script prints the turn's time for a rollback of 1,000 objects. Not a pass condition.
- **Invariants:** after a rollback's entry the tenant's content is its content at the read point. A rollback applies whole or not at all. It is a changeset: the writer rule, references, retirement and approvals hold for it. It is in history and can be rolled back. It restores content, not identity.
- **A mutated build fails:** leaving out deletes fails 4.2; bringing back the old identity fails 4.3; expanding outside the turn fails 4.7; skipping the writer rule fails 4.6.
- **Existing script steps that change:** none. A changeset without `rollback` is evaluated as today.
- **What could go wrong:** the two content reads in the turn read every object of the tenant, not only the changed ones; `Changed` narrows it to the changed set if the time is too long. A rollback that deletes a volume and its workload in one changeset meets ADR 0008's open case of a mount dropped in the changeset that deletes its volume.
- **Fallback:** decision 2's option A: the tool computes the changeset from two `content` reads and applies it. A write between the reads and the apply survives, and the plan says so; the approval path still refuses a canonical diff that moved.

### Slice 5: rollback across kind changes, and what is not restored

- **Built:** conversion forward through each kind change since the read point, by replaying its declared steps; W0901 for each value a step dropped; the secret-version and volume lines of decision 7; `--before-changeset C`.
- **Files:** `internal/admission/rollback.go`, `internal/kinds/migrate.go` (one exported function that rebuilds a `Change` from two stored kind revisions), `internal/cli/rollback.go`.
- **Done when (step 5):**
  1. Kind `ticket` gains a migration after I0 that renames one field and drops another; then tickets change. `rollback --to I0 --plan` shows each ticket put in the current revision, the renamed field holding its value at I0, and one W0901 line per dropped value. Applied: each surviving field equals its value at I0, and the kind is still at its new revision. `PASS 5.1`
  2. After a compatible change that added a field: the rollback puts the default, and the plan marks it as a default. `PASS 5.2`
  3. A secret gets a new version after I0 and the workload moves to it. The rollback puts the workload's other fields back, leaves `secret_versions`, and the plan names both versions. `PASS 5.3`
  4. `--before-changeset C` plans what `--to` the index before C plans. `PASS 5.4`
- **Invariants:** a rollback writes current shapes. What a migration dropped is named, never invented. A kind is never rolled back. A rollback never moves a secret's version.
- **A mutated build fails:** putting old-shaped fields fails 5.1 at validation; restoring a dropped value from history fails 5.1's W0901 count.
- **Existing script steps that change:** none.
- **What could go wrong:** a convert step maps values through a table with a fallback, so the old value is not always recoverable in the new shape; the plan shows the converted value. Rebuilding a `Change` from stored revisions must give the steps the live migration ran, or the two disagree.
- **Fallback:** P1003 stays for every incompatible change, and ADR 0002's "converted forward" stays unbuilt and said so.

### Slice 6: a token that writes in one tenant

- **Built:** the line's `write` and `expires`; `token add --write`, `--unapproved`, `--expires`; `token list`; A0106 in `Tokens.Find`; plan and apply opened to a write token through one check on the request's tenant and kinds (A0107); the plan shown to it without identities and hints from above. This slice ships the `--unapproved` mode; slice 7 adds the default.
- **Files:** new: `internal/api/writescope.go`. Changed: `internal/authz/authz.go` (two line fields, `check`, `Find`, one case in `Authorize`), `internal/api/server.go` (the plan and apply routes), `internal/admission/refs.go` (`hints`: one condition), `internal/cli/cli.go` (flags, `token list`), `cmd/nextgen/main.go` (the usage line). Nothing in `internal/store`.
- **Done when (step 6),** with tenants `shop`, `shop/dev` and `other`, person `owner`, agent `bot`:
  1. `token add ... --agent bot --tenant shop --write --unapproved --expires 1h` prints a token; `token list` shows the actor, `shop`, write, and the expiry, and no token. `PASS 6.1`
  2. `bot` applies a workload in `shop` and one in `shop/dev`. `changesets` shows "owner via bot"; `usage --tenant shop` lists `bot` with its entries and bytes. `PASS 6.2`
  3. `bot` applies in `other`, in a tenant that does not exist, and in the root: the same A0107 line each time; the last index has not moved. `PASS 6.3`
  4. `bot` is refused: approve (A0101), `secret set` (A0101), snapshot (A0101), a put of a tenant and of a kind (A0107). `PASS 6.4`
  5. `bot` plans a route that names the root's gateway: the plan shows the gateway's name and no identity. A refused plan for a name that exists only in the root carries no hint line. `PASS 6.5`
  6. A token made with `--expires 2s` is refused A0106 three seconds later, with no restart; `token list` says expired. `PASS 6.6`
  7. `token remove --person owner --agent bot`: the next request is refused A0100. `PASS 6.7`
  8. `bot` changes an object another person wrote in `shop`: P0401. `owner`, with a token on the root, changes what `bot` wrote. `PASS 6.8`
  9. `bot` rolls `shop` back to an earlier index: applied, as "owner via bot". `PASS 6.9`
- **Invariants:** the token writes in its tenant and below, and nowhere else. It cannot tell a tenant it may not write from one that does not exist. It cannot widen itself: no approval, no token, no grant, no tenant, no kind. Every write names the agent, belongs to the person and is charged to the agent. Expiry and removal take effect at the next request.
- **A mutated build fails:** checking the query's tenant instead of the body's fails 6.3; inheriting the actor's root grant fails 6.3 and 6.4; reading the expiry only at load fails 6.6.
- **Existing script steps that change:** none. A line without `write` is read as today; `stage3.sh`'s read-only token keeps A0101 for plan and apply.
- **What could go wrong:** the canonical diff names resolved references by identity and the plan carries it; for this token the plan omits it and keeps its hash. An older build reading a token file with these fields ignores them: it treats the token as read only, which fails closed, and ignores the expiry, which does not.
- **Fallback:** the tenant itself and not those below; or no expiry, with the limit said.

### Slice 7: an agent's changeset that needs a person's approval

- **Built:** the default mode. An apply by a write token without `--unapproved` must name an approval (A0108, with the command a person runs). The plan it gets prints the canonical diff's hash and that command. The approval is applied within the token's tenant and kinds.
- **Files:** `internal/api/writescope.go`, `internal/authz/authz.go` (the default), `internal/cli/write.go` (two lines).
- **Done when (step 7):**
  1. `bot`, made without `--unapproved`, applies a file: refused A0108; nothing written. `PASS 7.1`
  2. `owner` approves the same file `--for owner`; `bot` applies the approval: committed, with writer `owner`, agent `bot` and the approval's identity on the changeset. `PASS 7.2`
  3. The object the approval creates is made by hand first: `bot`'s apply is refused P0702. `PASS 7.3`
  4. An approval made for `other`: `bot` is refused A0107, the line 6.3 printed. `PASS 7.4`
  5. An agent of another person applies `owner`'s approval: P0704. `PASS 7.5`
  6. `bot` plans a rollback, `owner` approves the rollback file, `bot` applies it. `PASS 7.6`
- **Invariants:** a token that needs an approval writes nothing a person did not approve, and what is applied is what was approved. An approval never widens a token. An agent never approves.
- **A mutated build fails:** treating the approval's tenant as the scope fails 7.4; skipping the mode check fails 7.1.
- **Existing script steps that change:** none.
- **What could go wrong:** the approval is evaluated as the person on the root and the apply as the token; a check that differs between the two would make an approved plan refuse for a reason the approver never saw. The step's 7.2 is the case where they agree.
- **Fallback:** only `--unapproved` tokens exist, named so, and ADR 0027's sentence that nothing can require an approval stays true.

## Seed, release and entry-format changes

| Slice | Seed | Release | Store layout | Entry format | Other formats |
|---|---|---|---|---|---|
| 1 content | None | None | None | None | None |
| 2 bundle, objects | None | None | None | None | `bundle.json`, format 1 |
| 3 artifacts | None | None | A folder of files beside the store, outside SQLite and outside backup | None | The folder is an OCI layout |
| 4 rollback | None | None | None | None | The changeset's wire form gains `rollback` |
| 5 rollback, kinds | None | None | None | None | None |
| 6 write token | None | None | None | None | The token line gains `write` and `expires` |
| 7 approval | None | None | None | None | None |

- **No slice needs a seed change or a release,** under the recommendations. Each builds on whichever release is current: release 4, or release 5 once the two tenant fields land. No pin moves.
- **The two tracks changing the seed now do not meet these pieces.** The `controller` kind's budget fields are the release's and are left alone by rollback and by bundles. The tenant kind's two fields are left alone too, because tenant objects are in neither (decisions 7, 13 and 18).
- **What would need a seed change, if a decision is overturned:** a role of its own for the write token (one more value in the grant kind's `role`); a `bundle` kind that records each import, which endorsements will want; a rollback that puts child tenants' fields back (none, but it then meets the tenant fields in flight).
- **What an entry-format change would buy:** a mark on the changeset record that it was a rollback or an import (decision 10). Not asked for.
- **No protocol change.** The node protocol is untouched.

## Codes asked for

Proposed families and numbers; the numbers are allocated when each slice is merged. Read from the code: A is authorization and tokens (A0100 to A0105), P09 is the next free family of plan-time refusals, W is warnings (W0801), H is the hidden answer (H0101). No family covers bundles, so B is proposed. T is the authoring tool's and D is decisions'; neither is used here.

| Code | Slice | Meaning |
|---|---|---|
| B0101 | 2 | The bundle's document does not hash to the hash asked for, or to its folder's name. Nothing was sent to the server. |
| B0102 | 3 | A file of an artifact is missing, or does not hash to its name. It names the digest. |
| B0103 | 2 | A kind the bundle uses is missing from the importing store, or has another shape. It names the kind and the first field that differs. |
| B0104 | 3 | An `image` string is already held in the artifact store with another digest. It names both. |
| B0105 | 2 | A format number this build does not read, or a file in the folder the document does not account for. |
| B0106 | 3 | At export: the layout holds no artifact for a workload's `image`. |
| P1001 | 4 | A rollback's read point is before the store's first entry, after its last, or in an earlier recovery generation. |
| P1002 | 4 | A changeset that holds a rollback and other changes. |
| P1003 | 4 | An object to put back was written under a kind revision the rollback cannot convert to the current one. It names the kind and both revisions. Slice 5 narrows it to a step that cannot be replayed. |
| W0901 | 5 | A value the rollback does not restore: a field a migration dropped. One line per object and field. |
| A0106 | 6 | The token has expired. HTTP 401, with when. |
| A0107 | 6 | A write token's request is outside what it may write: another tenant, a tenant that does not exist, or a kind it does not write. One line for the first two. HTTP 403. |
| A0108 | 7 | A write token that needs an approval applied without one. It gives the command a person runs. |

Existing codes these pieces rely on, unchanged: P0401, P0301, P0602, P0603, P0702, P0703, P0704, P0501 (a missing secret), H0101, A0100, A0101, R0101.

## What this plan does not cover, and why

- **A rollback of a subtree in one apply.** A changeset writes one tenant (decision 3).
- **Volume data, secret values and identities.** A rollback restores declared content. The plan says which of these apply.
- **Retention.** A rollback reaches as far back as history is kept, which today is for ever. When retention lands, P1001 gains "before the kept history".
- **Delegation as an object, roles per kind and operation, and sign-in for agents.** ADR 0022 leaves them open. The write token is a stand-in on the token line.
- **A token made through the API.** A token is still made on the control-plane machine.
- **A proposal kept in the store.** An agent hands its changeset file to a person outside the store.
- **Nodes fetching artifacts from the control plane.** It needs a node and the node link. Until it is built, a bundle's artifacts arrive and cannot be run without a registry.
- **Signing and endorsements.** The hash names bytes; it does not name a maker ([ADR 0005](../../../docs/adr/0005-no-hub-above-clusters.md)).
- **Controller modules and configuration as artifacts.** Controllers are Go inside the binary; a workload's files are fields and ride in the objects.
- **More than one platform a bundle, removing unreferenced artifacts, and artifacts in a backup.**
- **A bundle of secret values sealed to the receiving cluster's key** (design.md, Secrets).
- **An import that deletes what the bundle does not hold.**
- **The logical export and import of a whole store** that ADR 0009 asks for, for restore and an engine change. A bundle is one tenant's content, not a store.

## What would change the ADRs

No ADR is edited by this plan. If the slices are built as recommended:

- **[ADR 0002](../../../docs/adr/0002-one-revision-per-kind.md).** After "Rolling a tenant back is a new changeset of current shapes", a first-build sentence: computed by the server in the apply's turn from the tenant's own objects by name; kinds, secrets, child tenants and what enrolment writes left alone; an object deleted since put again as a new object. In Consequences, "In the first build an as-of read exists ..." gains the rollback and its limits.
- **[ADR 0004](../../../docs/adr/0004-one-writer-per-object.md).** "A rollback applied by someone other than the writer is rejected like any other write" becomes shown, with the script step.
- **[ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md).** A consequence: a rollback restores content, not identity. Its open case of a mount dropped in the changeset that deletes its volume is one a rollback can produce.
- **[ADR 0015](../../../docs/adr/0015-agent-native.md).** A consequence: an agent's token can be bound to one tenant and write there, and by default needs a person's approval.
- **[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md).** "Such a token is read only and bound to its own line" gains the write token. "A refused plan's hint lines can name an object in a tenant above the referrer; that is safe only because such a token cannot plan" is replaced: such a token can plan, and gets no hint from above. "Not built below the root: writes, other roles ..." loses "writes". Under Open, Delegation notes the stand-in. The sentence "It meters nothing" is already out of date since usage is charged.
- **[ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md).** "the first build has no policy that can require one" becomes: one rule can, a write token's line. Open: whether an agent's token on the root may approve, which the code allows today and the research note advises against.
- **[ADR 0005](../../../docs/adr/0005-no-hub-above-clusters.md),** or a new ADR. What a bundle is, what its hash covers, its folder and what import checks are decided nowhere. Decisions 18 to 22 are the text.
- **[ADR 0009](../../../docs/adr/0009-sqlite-under-raft-in-process.md).** One sentence: the artifact store is state outside the store and outside a backup.
- **`CONTEXT.md`.** Bundle gains what it holds and what its hash covers. Artifact gains the artifact store. Two terms may be wanted: a tenant's content, and the write token. `design.md` (State store) loses "no rollback"; (Access) gains the token; (Artifacts) gains what is built and that nodes do not fetch yet.
- **`build-plan.md`.** Its entry for this piece says "a release exported"; the glossary's word is bundle. Its entry for write budgets says "not built", and slice 1 is.

## Order against the other work

These come after per-tenant write budgets on the same track and before the second store.

- **Can start first: slice 1,** then slices 2 and 3. They add new files, one route and one command line. They touch no file write budgets' slices 2 to 4 or the controller model's slices 4 and 5 change, beyond one line each in `internal/api/server.go` and `cmd/nextgen/main.go`. They need no seed, so the two seed changes in flight cannot collide with them.
- **Can run beside them: slices 6 and 7.** They change `internal/authz` and the API's plan and apply routes, which no slice in flight plans to touch. The charge by actor they show exists since write budgets' slice 1. One sub-step waits: a write token refused Q0102 by a spent budget can be shown only after write budgets' slice 2, and is added to step 6 then.
- **Must wait: slices 4 and 5.** They change `internal/admission/evaluate.go` and `admit.go`, where write budgets' slices 2 and 3 each add calls, so they are merged after those. Decision 9, that a spent budget refuses a rollback, is true by default once slice 2 lands, because a rollback is a changeset and is not on the never-refused list; a sub-step is added to step 4 then: with the budget spent, a rollback is refused Q0102, and after the parent raises the budget it applies.
- **Before the second store,** so that the in-memory store is built against a view interface these pieces did not have to change. None of the seven slices adds a method to `store.View`.
- **The controller model's slices 4 and 5** do not meet these pieces. A rollback's deletes are retirements that `controller:retirement` completes, as it does today.

## Not determined

- How long a rollback's turn holds the write turn for a tenant of 1,000 objects. Slice 4 prints it.
- Whether an import's two changesets can become one. It needs admission to resolve an object's kind among the kinds its own changeset creates.
- Whether the row's origin field prints cleanly for a value that is not a file and a line.
- How large a layer the API's body bound allows in one upload. Slice 3 finds out with a layer of 64 MiB.
- Whether rebuilding a kind change from two stored kind revisions gives the steps the live migration ran.

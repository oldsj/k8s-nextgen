# Typed references inside records

This piece turns five name strings into references that the store checks. The owner approved it ahead of ADR 0030 and ahead of a scheduler that chooses between nodes. The five are:
- a workload's `secrets[].secret`;
- a workload's `mounts[].volume`;
- a route's `gateway`;
- a tenant's `gateway`;
- a gateway's `node`.

The first two sit inside records. The fifth needs nodes to be objects, because today a node is only an actor whose name is its identity.

When the piece is done, each reference is stored with its target's identity, beside the name, under ADR 0008's rule:
- A delete of a secret, volume, gateway or node that a declared object still refers to is refused. The refusal names the referrer and the field, as `delete workload api` is refused today.
- Each reference shows in `plan`, in `get`, and in `get --at` as it was at that index.
- Nothing about how a node runs a workload changes. Things are still wired by name (decision 8).

Left out, with the reasons under "Limits left short of the design":
- references from decision kinds to nodes (placement, instance, volume_node, node_session);
- wiring by identity;
- offers, so a reference to a gateway in another tenant still rests on the rule that gateways live in the root;
- carrying a release-2 store forward.

## Decision 18, checked against the code as it is now

Stage 3's decision 18 gave three reasons to wait. Each is checked here against the tree at commit `1f7aa12`.

1. **"These are fields the release reads, so a changeset may not change them, and a release migration of seed kinds is not built."**
   - **Still true.** All five are in `internal/kinds/reads.go` (`WorkloadMounts`, `WorkloadSecrets`, `TenantGateway`, `GatewayNode`, `RouteGateway`), so a changeset is refused with P0501, naming the reader.
   - A newer release that changes them meets the finalize entry's check (`internal/kinds/release.go`):
     - `gateway` and `node` changing from string to `ref` is a type change, P0508;
     - a record's sub-field changing type is P0516.
   - Both are refused, so this is a seed change on a fresh store (decision 12).
2. **"A reference inside a record is refused."**
   - **Still true.** `checkRecord` in `internal/kinds/record.go` (about line 212) refuses a `ref` sub-field with P0505, "a reference inside a record is not built yet".
   - `kinds.Refs` and `kinds.HoldsRefs` (`internal/kinds/refs.go`) see only a top-level `ref`, a list of `ref` and a map of `ref`.
3. **"The `store_refs` key `(src, field, pos)` cannot name a sub-field."**
   - **No longer true, because of stage 3 itself.** Since stage 3's decision 4, a record's sub-fields take their identities from the kind's own field counter (`compile` in `internal/kinds/kindkind.go`, about lines 388 to 421). One `used` set covers fields and sub-fields, so no sub-field shares an identity with a field or with another sub-field of the same kind.
   - A sub-field reference can therefore be stored as `(src, field = the sub-field's identity, pos = the record's index in the list)`. That needs no change to the table, the reference history, the entry format or the as-of reads (decision 1).
   - The work is in the code that decides which fields hold references, not in the store.
4. **"A gateway's node needs nodes as objects named by node name."**
   - **Still true.** A node is an actor (`type: node`) whose object name is its identity as text. Its node name is the actor's `display`.
   - `node_session`, `placement`, `instance` and `volume_node` hold the node name as a string.
   - Decision 10 settles this.

**What stage 3 gave this piece, plainly:**
- **Shared identities for fields and sub-fields (stage 3 decision 4): helps.** It removes obstacle 3. This is the largest help.
- **Reference history and the as-of reads (slice 2): help.** They are keyed `(src, field, pos)` and work unchanged for a sub-field reference. Only the display of a field name needs to learn sub-fields.
- **`extends` revisions with a finalize entry: do not help with the five fields.** They accept only compatible changes, and a string becoming a reference is not one.
  - They would carry the new `node` kind alone (a new kind is compatible), but this piece ships the five fields with it, so they do not apply.
  - They do give the refusal: a release-3 binary started on a release-2 store prints a plan naming P0508 and P0516 and writes nothing.
- **The one declared migration: does not help.** It changes a tenant's kind, not a seed kind. It has no step on references, it changes top-level fields only, never a record's sub-fields, and it is bounded at 4 MiB.
  - It must, though, learn that a record field can hold references. See the drop step in slice 1.
- **P0519: does not help.** A person may only add a field to a seed kind. That is right, and it stays: the five fields change only with a release.
- **The seed pin and `release.Version`: help.** They make the seed change a release (3), so a mixed build cannot open the store silently.

## Order of the slices, and why

1. **Slice 1: references inside records, for any kind.** The store, the kinds code and admission learn sub-field references, demonstrated on a kind a person declares. No seed change and no release bump. Everything later rests on it, and it is the one slice that touches the store's invariants.
2. **Slice 2: a workload's secrets and volumes.** This is the first seed change: release 3, a new pin, a fresh store. It carries most of the value, because a secret and a volume are what a running workload loses if they are deleted under it.
3. **Slice 3: a route's and a tenant's gateway.** These are top-level fields, so this is mostly the cross-tenant rule (decision 5). It is separate from slice 2 so that a failure in the cross-tenant rule does not hold back secrets and volumes.
4. **Slice 4: nodes as objects, and a gateway's node.** Last, because it touches enrolment and `node remove`, which stage 4 depends on. It can be cut without harm to slices 1 to 3 (see its fallback).

If a slice stops:
- If slice 1 stops, nothing else starts. The piece falls back to decision 1's option (b), and a new plan is needed.
- If slice 3 stops, slice 4 still starts. A gateway's node does not depend on a route's gateway.
- If slice 4 stops, slices 1 to 3 ship as release 3. A gateway's `node` stays a name string, recorded as a limit.

Slices 2 to 4 are one release, 3 (decision 13). The trial store is rebuilt once, after the last slice that lands.

## Decisions for the owner

Each decision is recommended by the planner and taken for the build unless the owner overturns it.

### 1. How a reference inside a record is stored

- **Scope:** `store_refs`, `store_ref_history`, `entry.RefSet`, `entry.Ref`, `entry.Resolve`, and every read of them.
- **Options:**
  - (a) Store it under the sub-field's identity. The `field` column holds the sub-field's identity, and `pos` holds the record's index in the list. The table, the history table, their indexes and the entry format are unchanged.
  - (b) Add a `sub` column to the primary key, `(src, field, pos, sub)`, and a `sub` to `entry.Ref` and `entry.Resolve`. This changes the store's format, the history table and the entry.
  - (c) Encode the sub-field into `pos`, for example `index * 1000 + n`. No schema change, but `pos` stops meaning one thing.
- **Recommended:** (a).
- **Why:**
  - It works today: identities are unique across a kind's fields and sub-fields (obstacle 3 above).
  - Reference history and as-of reads need no change.
  - A record list with two reference sub-fields gets two independent sets, one per sub-field, each replaced whole when the list changes.
- **Cost:**
  - A row alone does not say whether `field` is a field or a sub-field; the reader needs the referring object's kind revision. Every reader already has it.
  - A record inside a map, or a record inside a record, would need a second position. Neither is built, and either would bring option (b) back.
  - Changing to (b) later is a store format change: an item on the v0.1.0 freeze list, as decision 18 already said.

### 2. The entry format

- **Scope:** `internal/entry/entry.go`.
- **Options:**
  - (a) Keep format 2. `RefSet.Field` and `Resolve.Field` may now name a sub-field.
  - (b) Bump the format.
- **Recommended:** (a). The applier never interprets `field`: it replaces a set and writes history.
- **Cost:** a reader of the log must use the kind revision to tell a field from a sub-field. A bump would also make the new binary unable to replay an older log (stage 3 decision 8), for nothing.

### 3. Which records may hold references

- **Scope:** `checkRecord`; kinds a person declares; the seed.
- **Options:**
  - (a) Any record sub-field may be a `ref`, in any kind.
  - (b) Seed kinds only.
- **Recommended:** (a). The refusal is lifted for everyone. Slice 1 demonstrates it on a person's kind, which tests the general path before the seed relies on it.
- **Limits that stay:**
  - A migration still has no step on references. A `convert` or `default` step on a record field that holds references is refused, as it is for a top-level reference.
  - A record's sub-fields still cannot change (P0516).
  - A `drop` step on such a field clears its references in the same entry. Slice 1 fixes `admission/migrate.go` so it clears the sub-field sets, not the field's own.
- **Cost:** a person's kind can now hold references the release does not read. Those follow ADR 0008's default: an unresolved one waits (decision 4).

### 4. A reference whose target does not exist

- **Scope:** the five fields, and references in a person's kind.
- **ADR 0008's default:** a reference may be unresolved. The plan flags it, and the object waits. Policy decides where an unresolved reference is refused. Policy is not built.
- **Options:**
  - (a) Keep today's refusals for the fields admission must resolve to plan anything:
    - a workload's secret: the existing secret-reference refusal;
    - a workload's volume: R0304;
    - a route's gateway, named or the tenant's default: R0206.
    
    These now read the reference's state rather than look up a name of their own. Everything else waits as ADR 0008 says, including a gateway's `node` and every reference in a person's kind.
  - (b) Let every reference wait, including secrets and volumes.
  - (c) Refuse every unresolved reference.
- **Recommended:** (a).
- **Why:**
  - A secret's version, a pinned volume's node and a route's address all come from the target, so a plan without it cannot say what it will do.
  - A gateway's node may enrol after the gateway is declared. Letting it wait shows ADR 0008's "resolves in the entry that creates the target" on a real field (slice 4).
- **Cost:** these refusals are release rules standing in for policy. When policy is built, they become policy defaults that a tenant could relax. The stored reference does not change.

### 5. In which tenant a reference resolves

- **Scope:** every reference; `entry.Ref.Tenant`.
- **Today:** every reference resolves in the referring object's tenant. Gateways, domains and identity providers live only in the root (P0209), because offers are not built (ADR 0026).
- **Options:**
  - (a) Resolve in the referrer's tenant, except a reference to a kind that lives only in the root: gateway, domain, identity_provider, and the new node. That one resolves in the root. The rule is one list in the release.
  - (b) Add an attribute to the `ref` type that names where the target lives. That is a change to the kind that describes kinds.
  - (c) Build offers first.
- **Recommended:** (a).
- **Why:**
  - It is exactly what `routes.go`'s `lookup` and `tenantGateway` do today, moved into the reference.
  - The stored row already carries the target's tenant, so the store needs nothing new.
- **Not allowed:** any other reference across tenants. A workload in `root/demo` naming a secret that exists only in `root` is unresolved, and refused under decision 4 with a hint (decision 7).
- **Cost:** when offers come, the rule becomes "own tenant, then what is offered to it". Stored rows stay valid. The list in the release goes away.

### 6. Deleting an object something refers to

- **Scope:** secrets, volumes, gateways and nodes.
- **Today:**
  - a volume in use is refused by R0303, a check written for volumes;
  - deleting a secret that a workload names is, by my reading of `admission/secrets.go`, not refused at all (not run);
  - deleting a gateway a route names is not refused either, as far as I read `admission/routes.go`.
- **Options:**
  - (a) The one rule ADR 0008 states: P0301, refused while a declared object refers to it, unless the same changeset deletes the referrer or rewrites the field without it. R0303 is retired.
  - (b) Keep R0303 and add bespoke checks for secrets and gateways.
- **Recommended:** (a).
  - The refusal reads, for example: `error[P0301] db: workload pg 0197… depends on it through mounts[0].volume; change or delete pg in the same changeset`.
  - A referrer in another tenant is named with its tenant.
  - `scripts/stage2.sh`'s one R0303 line changes to P0301, and the seed's R0303 diagnosis goes.
- **Cost:**
  - A reference from a tenant below the root to a root gateway blocks the gateway's delete. ADR 0008 says withdrawing an offer is always possible, and a cross-tenant referrer does not block it. This is short of that, because there is no offer to withdraw. When offers come, such a reference stops blocking.
  - The refusal names an object in another tenant to the root's admin, who can read that tenant anyway.

### 7. The refusal's hints: wrong kind, wrong tenant

- **Scope:** only the refusal path of decision 4.
- **Background:** a reference is written as a name, and its kind comes from the field's type, so an author cannot name the wrong kind directly. They can name something that exists as another kind, or in another tenant.
- **Options:**
  - (a) On the refusal path only, look up the same name:
    - in the few kinds the release's references point to (secret, volume, gateway, workload, node) in the same tenant;
    - as the same kind in the tenants above, up to the root.

    Each match adds one line, for example `db is a volume, not a secret`, or `secret db is in root; a reference does not reach another tenant (offers are not built)`.
  - (b) No hints: "there is no secret db in root/demo".
  - (c) Look in every kind the tenant can see.
- **Recommended:** (a).
- **Why:** these are the two mistakes a person actually makes, and each costs at most a few indexed reads, paid only when a plan is already refused.
- **Cost:** a name held by a person's kind is not hinted. The tenant walk is bounded by the tenant depth, inside the plan's read budget.

### 8. Wiring stays by name

- **Scope:** the node's assignment, `view.FMounts`, `view.FSecretRefs`, the secret provider and `secret_versions`.
- **Options:**
  - (a) Keep wiring by name. A reference's stored value is still the name, in the same form as a string (`validate.go` treats `ref` as a string), so every reader keeps working unchanged.
  - (b) Wire by identity: the controllers and the assignment read `store_refs` for the target.
- **Recommended:** (a).
- **Why:**
  - Object rename is not built: admission accepts only `put` and `delete`.
  - With decision 6, a name a reference holds cannot be deleted and made again while the reference holds. So the name and the identity agree for these five fields, which is the gap design.md's limit names.
  - A volume on its node is already found by identity (`agent/volume`, `volume_node`).
- **Cost:**
  - When rename is built, wiring must read identities first.
  - A secret's values stay under its name in the provider, and `secret_versions` stays a map by secret name.

### 9. Copied fields in decision kinds

- **Scope:** `placement`, which copies `workload.mounts` and `workload.secrets` and so must have the same type (the seed check in `seed.go`).
- **Options:**
  - (a) The copies take the `ref` sub-field type, and a decision writes no reference sets for them. A decision writes only its belongs-to reference, as `decide.go` does today. The copy is a record of what was placed, by name.
  - (b) Decisions write sets for copied references too, with belongs-to.
- **Recommended:** (a).
- **Why:** (b) would retire a placement when a secret it names is deleted. That is a change to placement that belongs with ADR 0030's controllers, not here.
- **Cost:** a placement's copied names are not in `store_refs`, so `get placement --at` shows them as values, not as references.

### 10. Whether nodes become objects

- **Scope:** a gateway's `node`. Later, the scheduler across nodes.
- **Options:**
  - (a) A gateway's `node` becomes a reference to the `actor` kind. Its value would be the node actor's identity as text, since that is the actor's name. No new kind, but a person writes an identity where they wrote a node name today.
  - (b) A new seed kind `node`:
    - declared, root only, named by the node name, with one field, `actor`, the node actor's identity as text (as `grant.actor` holds it);
    - only enrolment writes it, as only enrolment writes actors and grants;
    - a gateway's `node` becomes `ref node`.
  - (c) Leave a gateway's `node` a name string until the scheduler piece decides what a node object holds.
- **Recommended:** (b), as its own slice (slice 4).
- **Why:**
  - It is the smallest object a reference can name by the name people already use.
  - The scheduler piece needs node objects anyway, and it can add fields to this kind compatibly, which a finalize entry carries forward.
  - It is its own slice because it touches enrolment and `node remove`, which stage 4 rests on.
- **Cost:** if the scheduler piece wants a different shape (a node as a kind of its own with capacity, or nodes merged into actors), this kind changes with a fresh store again, unless it changes only by added fields.

### 11. A node object's lifecycle

- **Scope:** `admission/actors.go` (`Enrol`), `api/nodes.go` (`nodeRemove`), `session/serve.go` (`Remove`).
- **Options:**
  - (a) Enrolment, on finding a node token line:
    - puts the node object in the same changeset as the node's actor;
    - updates `actor` if a new token made a new actor;
    - never retires a node object.

    `node remove` first reads the node object's referrers. While a gateway names the node, it refuses with a new A01 code (A0105, the next free one) and changes nothing. Otherwise it enrols as now, retires the node object in a changeset of the release's actor, and ends the session record as now.
  - (b) Enrolment retires the node object with the actor when the token line goes.
- **Recommended:** (a).
- **Why:** under (b), a gateway naming the node would make enrolment's changeset fail with P0301. Enrolment runs at start, before the API serves, so a server could fail to start because of a gateway. (a) keeps enrolment unable to fail on a reference.
- **Cost:** a node whose token is gone but which `node remove` refused stays a live node object with a retired actor, until the gateway is changed and `node remove` runs again. `get node` shows that.

### 12. A fresh store, or the trial store brought forward

- **Options:**
  - (a) A fresh store. A release-3 binary started on a release-2 store refuses it with the finalize plan (P0508 for `route.gateway`, `tenant.gateway` and `gateway.node`; P0516 for the two record sub-fields) and writes nothing. The test machine's trial store is rebuilt.
  - (b) A release migration of seed kinds: a finalize entry that changes the five types, writes a reference set for every existing referrer, resolved by name, and refuses if any name does not resolve.
- **Recommended:** (a).
- **Why:** (b) is the mechanism stage 3 left out: a release migration that rewrites objects and writes references in one entry, with crash and replay checks. It is larger than this piece. The home trial's decision 15 already accepts a rebuild after an incompatible release.
- **Cost of (a)**, as `plans/home-trial.md` decision 15 states it:
  - the store's history is lost;
  - the household app is down for the length of the restore drill;
  - a pinned volume's data survives only through its dump, because the new store gives the volume a new identity and the node keeps data under the old one;
  - secret values are entered again unless the provider's files are kept.
- **Cost of (b):** the release migration mechanism, its crash points and its verification. That is worth building once, before v0.1.0, not for one set of fields.

### 13. Release number and seed pin

- **Options:**
  - (a) One release, 3, for slices 2 to 4. `SeedPins[3]` is rewritten at each slice and settles when the last slice lands.
  - (b) A release per slice.
- **Recommended:** (a).
- **Why:** each seed change makes older stores refuse to open, so one release means one rebuild.
- **Cost:** a test store made under one slice's release 3 is refused P0507 by the next slice's build. Test stores are disposable, and the scripts make a fresh store each run.

### 14. Tests

- **Scope:** AGENTS.md's minimal set.
- **Recommended:**
  - The store conformance check (`internal/store/conformance`) gains one case: a record list holding references, changed and reordered. After each change, `RefsFromAt` at the newest index equals `RefsFrom`, and an earlier index shows the earlier set.
  - Everything else is the demonstration scripts.
- **Cost:** no property tests over random record edits until v0.1.0.

## Slices

### Slice 1: references inside records, for any kind

- **Built:**
  - `checkRecord` accepts a `ref` sub-field.
  - `kinds.Refs` returns, for a record list, one `RefUse` per element and per reference sub-field: `Field` is the sub-field's identity, `Pos` the element's index.
  - `kinds.HoldsRefs` is true for a record list with a reference sub-field.
  - A new `kinds.RefFieldIDs(f)` gives the identities whose sets a field owns: the field itself, or its reference sub-fields. Every place that today clears or rewrites a field's set uses it:
    - `admission/evaluate.go`, for a retiring object and for the `byField` and `rewritten` maps;
    - `admission/migrate.go`, for a dropped field's references;
    - `kinds/migrate.go`, whose `default` and `convert` refusals now cover a record holding references.
  - A helper names a reference's field for people: `mounts[0].volume` for a sub-field, `calls[1]` as now for a list.
    - It is used in `plan`'s references, the P0301 refusal, `get`'s references and `get --at`.
    - The API's `Ref` keeps `field` and `pos`. `field` reads `mounts.volume` for a sub-field.
  - The conformance case of decision 14.
- **Files:**
  - `internal/kinds/record.go`, `internal/kinds/refs.go`, `internal/kinds/migrate.go`
  - `internal/admission/evaluate.go`, `internal/admission/migrate.go`
  - `internal/api/history.go`, `internal/cli` (the references' display)
  - `internal/store/conformance/conformance.go`
  - a new example under `examples/typed-refs/`
  - a new script, `scripts/typed-refs.sh`, step 1
- **Done when (`typed-refs.sh` step 1).** On a fresh store, in tenant `root/demo`, a person declares kind `backup` with `sources`, a list of records `{volume: ref volume, path: string}`.
  1. `plan` of a `backup` naming volume `db`, which does not exist yet, shows `sources[0].volume -> volume db: unresolved`. Apply succeeds, because a person's reference waits (decision 4).
  2. `apply` of volume `db` shows the backup's reference resolving in the same changeset's entry. `get backup nightly` shows `sources[0].volume` with `db`'s identity.
  3. `delete volume db` is refused: `error[P0301] db: backup nightly <id> depends on it through sources[0].volume; …`. The last index does not move.
  4. A put of `nightly` with the two sources reordered, then `get backup nightly --at <the index before>`, shows the old order's references and targets. `diff --id` between the two indexes shows the change.
  5. A changeset that deletes `db` and rewrites `nightly` without it applies.
  6. A tenant migration that drops `sources`, followed by `delete volume db2` (which `sources` named), applies. No reference set is left behind: `get backup nightly` lists no reference, and the conformance check passes.
  7. A `convert` step on `sources` is refused P0518, naming references.
  8. The conformance check passes. Stages 1 to 4 and `stage3.sh` pass unchanged.
- **What could go wrong:**
  - A path still uses the field's own identity for a record and clears nothing (step 6 catches it), or clears another field's set.
  - Elements reordered by a put whose other fields are unchanged write no new set, because `Set` holds only changed fields. Correct, but step 4 must change the order to see history.
  - The field-name helper is given a sub-field identity and prints `field 23`.
- **Fallback:** decision 1's option (b). That is a format change and a new plan.

### Slice 2: a workload's secrets and volumes

- **Built:**
  - The seed:
    - `workload.mounts[].volume` becomes `ref volume`;
    - `workload.secrets[].secret` becomes `ref secret`;
    - `placement`'s copies follow (decision 9);
    - `release.Version` becomes 3, with a new `SeedPins[3]`;
    - the seed's R0303 diagnosis goes.
  - `admission/volumes.go` and `admission/secrets.go` read whether each reference resolved, from the references admission builds, rather than look the name up again for existence. They keep their own checks of the target's content: versions, fields, pinned node, attach once, the control plane's own secrets.
  - R0304 and the secret-reference refusal fire on an unresolved reference, with decision 7's hints.
  - The R0303 loop goes. Decision 6's P0301 covers secrets and volumes.
  - `scripts/stage2.sh`'s R0303 line expects P0301.
- **Files:**
  - `internal/kinds/seed.go`, `internal/kinds/release.go` (pin), `internal/release` (version)
  - `internal/admission/volumes.go`, `internal/admission/secrets.go`, `internal/admission/evaluate.go` (hints)
  - `scripts/stage2.sh`, `scripts/typed-refs.sh` step 2
- **Done when (`typed-refs.sh` step 2),** on a fresh store with the fake node:
  1. A workload `pg` in `root/demo` with `mounts: [{volume: db, path: /data}]` and `secrets: [{secret: pgpass, …}]`, applied with volume `db` and secret `pgpass`. `plan` lists both references as `new`. `get workload pg` shows both with identities. The fake node runs `pg` exactly as before.
  2. **Missing:** a workload naming volume `nope` is refused R0304 at `mounts[0].volume`. One naming secret `nope` is refused with the secret-reference code at `secrets[0].secret`.
  3. **Wrong kind:** a workload whose `secrets[0].secret` is `db` is refused, with the line `db is a volume, not a secret`.
  4. **Across tenants:** secret `rootonly` is set in `root`. A workload in `root/demo` naming it is refused, with the line `secret rootonly is in root; a reference does not reach another tenant (offers are not built)`.
  5. **Deleting a referred-to secret:** `delete secret pgpass --tenant root/demo` is refused `error[P0301] pgpass: workload pg <id> depends on it through secrets[0].secret; …`. The same for `delete volume db`, through `mounts[0].volume`.
  6. Deleting `pg` and `db` in one changeset applies.
  7. `get workload pg --at <index>` from before step 6 shows both references and their targets.
  8. **An older store:** a store made by the release-2 binary of commit `1f7aa12`, started under this build, is refused before admission opens. Its plan names `workload.mounts`' and `workload.secrets`' sub-field changes (P0516). The store's last index is unchanged.
  9. `debug seed --check` prints `ok`. Stages 1, 2 (with P0301 in place of R0303), 3 and 4 pass.
- **What could go wrong:**
  - A secret check still resolves by name and disagrees with the reference after a same-changeset delete and put.
  - `placement`'s copy check fails because the copy's type differs.
  - A home script greps for R0303.
- **Fallback:** none needed past slice 1. If the hints prove costly, decision 7's option (b).

### Slice 3: a route's and a tenant's gateway

- **Built:**
  - The seed: `route.gateway` and `tenant.gateway` become `ref gateway`.
  - Decision 5's root-only list makes a reference to a gateway resolve in the root.
  - `admission/routes.go`'s `lookup` and `tenantGateway` use the reference's target for existence. R0206 fires on an unresolved reference, or on an empty one with no tenant default.
  - Deleting a gateway named by a route, or by a tenant object in any tenant, is refused P0301, naming the referrer and its tenant.
- **Files:**
  - `internal/kinds/seed.go`, the pin
  - `internal/admission/evaluate.go` (the resolving tenant), `internal/admission/routes.go`
  - `scripts/typed-refs.sh` step 3
- **Done when (`typed-refs.sh` step 3):**
  1. Gateway `edge` in `root`. Tenant `demo`'s object in `root` names `gateway: edge`. A route `page` in `root/demo` with no gateway applies and serves through `edge`. A route `api` naming `edge` applies.
     - `get route api` shows the gateway reference with `edge`'s identity and tenant `root`.
     - `get tenant demo --tenant root` shows the same.
  2. **Missing:** a route naming gateway `nope` is refused R0206, as in `stage2.sh` today.
  3. **Wrong kind:** a route whose `gateway` is `db` (a volume in `root`) is refused R0206, with `db is a volume, not a gateway`.
  4. **Not allowed across tenants:** the hint line of step 4 of slice 2 shows for a secret but never for a gateway, because a gateway reference reaches the root by rule.
  5. **Delete:**
     - `delete gateway edge` in `root` is refused P0301, naming `route api in root/demo through gateway` and `tenant demo through gateway`.
     - A changeset that points `demo` and `api` at gateway `edge2` and deletes `edge` applies.
  6. A tenant two deep, `root/demo/x`, whose object lives in `root/demo` and names `edge2`, resolves to the root's `edge2`.
  7. Stages 1 to 4 pass. `stage2.sh`'s R0206 lines hold word for word.
- **What could go wrong:**
  - The tenant default is read from the parent's tenant object by name. A changeset that changes both the tenant object and a route sees the pending reference, not the stored one.
  - A nested tenant's reference resolves in its own parent rather than the root.
- **Fallback:** keep these two fields as strings and record the limit. Slice 4 does not depend on this slice.

### Slice 4: nodes as objects, and a gateway's node

- **Built:**
  - A seed kind `node` (decision 10): declared, root only, one field `actor`. It joins evaluate.go's "only the release's enrolment writes it" rule with `actor` and `grant`.
  - `Enrol` puts it, under decision 11.
  - `nodeRemove` refuses A0105 while a gateway names the node, then retires the node object after enrolment.
  - `gateway.node` becomes `ref node`. It may wait (decision 4).
  - The node's gateways (`view/read.go`) still match by name.
  - `node_session`, `placement`, `instance` and `volume_node` keep their node names as strings.
- **Files:**
  - `internal/kinds/seed.go`, the pin
  - `internal/admission/actors.go`, `internal/admission/evaluate.go`, `internal/admission/routes.go` (the root-only list)
  - `internal/api/nodes.go`
  - `internal/cli` (`node remove`'s refusal)
  - `scripts/stage4.sh` (one line that reads a node object), `scripts/typed-refs.sh` step 4
- **Done when (`typed-refs.sh` step 4),** with the fake node `n1` enrolled:
  1. `get node n1 --tenant root` shows the object with the node actor's identity. `list node` shows one.
  2. A person's `put node n9` is refused: only enrolment writes nodes.
  3. **Waiting:** gateway `edge3` naming node `n2`, which has no token yet, applies. `plan` shows `node -> node n2: unresolved`. `token add --node n2` and a restart, or the next enrolment, resolve it in enrolment's own entry. `get gateway edge3` shows `n2`'s identity, and `get gateway edge3 --at <before>` shows it unresolved.
  4. **Wrong kind:** a gateway whose `node` is `edge` is applied as waiting, and its plan carries the hint `edge is a gateway, not a node`.
  5. **Delete:** `token remove --node n2`, then `node remove n2`, is refused `error[A0105] node n2 is named by gateway edge3; change it first`. The node's session record is unchanged.
  6. A restart while the gateway still names `n2` starts cleanly. Enrolment retires `n2`'s actor and grant and leaves the node object.
  7. After `edge3` names `n1`, `node remove n2` succeeds, and `get node n2` reads retired.
  8. `stage4.sh` and `node-link.sh` pass: enrolment, sessions ordered by agent incarnation, S0110 on removal.
- **What could go wrong:**
  - Enrolment's per-actor changeset now writes a second kind, and a retired node object with a re-added token under the same name is put while still retiring. That is a P0301 or name-reuse case to check.
  - The resolve in enrolment's entry is skipped, because enrolment's changesets are written by the release's actor.
  - A0105's check reads referrers in one view and enrols in another, so a gateway put between the two is missed. The enrolment lock (`enrolMu`) does not cover changesets. That is acceptable for one admin, and a verifier should check it.
- **Fallback:** decision 10's option (c). A gateway's `node` stays a string, recorded as a limit. Slices 1 to 3 ship as release 3.

## What an independent verifier should attack

Give each about an hour, by AGENTS.md. Each attack names the command that shows a defect.

1. **Sets left behind.**
   - A tenant migration that drops, renames or keeps a record field holding references.
   - Retiring a referrer.
   - A put that empties `mounts`.

   After each, the target is deletable exactly when nothing live refers to it. Check with `delete` and with the conformance check.
2. **Same-changeset cases:**
   - delete the target and the referrer;
   - delete the target and rewrite the referrer without it;
   - delete the target and rewrite the referrer still naming it (for a workload's secret or volume, slice 2, this must be refused on the referrer; for a person's kind the reference waits, unresolved, by decision 4);
   - two records naming one secret;
   - two record sub-fields naming one volume.
3. **History and as-of.** Reorder, add and remove records across several indexes. `get --at` and `list --at` at each index match what `get` printed then. A read before the store's history began still answers `refs unknown`.
4. **Crash.** The crash point `apply-rows` inside a changeset that writes a record's references. On restart, rows and references are both there or both absent.
5. **Across tenants:**
   - a token scoped to `root/demo` naming a root secret;
   - a nested tenant's gateway;
   - the root admin deleting a gateway that a tenant two deep uses;
   - whether a refusal's hint ever names an object to a token that could not read it. A scoped token sees only its subtree, and the hint walks up. This must be checked, and the hint dropped for scoped tokens if it leaks.
6. **Hints under load.** A refused plan in a tenant 8 deep with many kinds stays inside the plan's read budget.
7. **Enrolment cannot fail on a reference.** Restart with a removed token and a gateway still naming that node. Restart with a re-added token for a removed node.
8. **A0105 race.** A gateway put naming the node between `node remove`'s check and its retire.
9. **Older store.** Release 2's store under release 3: refused, unchanged, and the plan names every field. A backup of it restored by release 3: refused the same way.
10. **Decisions write no new sets.** After a placement, `store_refs` holds no row from the placement except its belongs-to.
11. **Nothing wired changes.** The fake node and the node agent's assignment for `pg`, before and after the slice, are byte for byte the same.

## Limits left short of the design

- **Decision kinds name nodes by string.** `placement`, `instance`, `volume_node` and `node_session` hold a node name. A removed node does not retire its instances by the reference rule, so ADR 0008's belongs-to does not reach nodes yet. That waits for the scheduler piece, which decides what a node object holds.
- **Wiring is by name.** Discovery and the delete check rest on two facts that agree only while names do (decision 8). With no rename built and decision 6 in force, they agree for these five fields. A secret's values stay under its name, and `secret_versions` stays a map by secret name.
- **A missing secret, volume or gateway is refused by release rules,** not by policy (decision 4).
- **Gateways are root only,** in place of offers. A reference from a tenant to a root gateway blocks the gateway's delete, which ADR 0008 does not want for an offer (decision 6).
- **A reference may sit in a top-level field or a record in a list, nowhere else.** A reference in a record in a map, in a record outside a list, or in a nested record is not built.
- **Migrations still have no step on references,** and a record's sub-fields still cannot change.
- **Hints are bounded.** A name held only by a person's kind is not hinted.
- **Fresh store only.** No release migration of seed kinds is built. The trial store is rebuilt, at the costs of decision 12.
- **A node object holds one field.** Capacity, labels and attributes come with the scheduler piece.

## Assumed, for the owner to overturn

- Object rename stays unbuilt through this piece. Decision 8 rests on it.
- The root's admin may see the names of referrers in every tenant below the root in a P0301 refusal.
- A gateway may be declared before its node enrols.
- Node names are unique among token lines. I assume `authz` refuses two node lines with one name; I did not check it.

## Document changes this implies

- **`docs/design.md`:**
  - **Data model, "First-build limit: few links are typed references yet":**
    - say which links are now references: a workload's calls, secrets and volumes, a route's target and gateway, a tenant's gateway, a gateway's node, and the domain's and identity provider's credentials;
    - say which stay strings: every decision's node;
    - say that wiring stays by name, with decision 8's reason;
    - replace "deleting a volume in use is refused by a check written for that kind" with the one rule;
    - remove the reference to stage 3's decision 18 being unconfirmed.
  - **The gateway passage:** a route's and a tenant's gateway are references that resolve in the root, and they block a gateway's delete until offers exist.
  - **The node link passage:** a node is an object of kind `node`, written by enrolment. `node remove` is refused while a gateway names the node.
  - **The upgrade paragraph:** release 3 refuses a release-2 store. There is no release migration of seed kinds.
- **`CONTEXT.md`:**
  - **Node:** add that a node is an object named by its node name, besides its actor. The entry stays a definition, not a first-build note.
  - **Reference:** no change. "Stored under a sub-field's identity" is an implementation fact for the ADR, not the glossary.
- **ADR 0008:**
  - **Consequences:** rewrite the first-build paragraph to match design.md. Add decision 6's cross-tenant cost: a referrer below the root blocks a root gateway's delete until offers exist, short of "withdrawing an offer is always possible".
  - **Reference history:** say a reference inside a record is kept under the sub-field's identity and the record's index, with no change to the history.
- **ADR 0001 (kinds are objects):**
  - the first-build list of what a type may hold gains references inside records;
  - field and sub-field identities share one space, which `store_refs` relies on.
- **ADR 0014 (node lifecycles):** the removal paragraph gains A0105, and a node object that outlives its actor until `node remove` succeeds.
- **ADR 0020 (expand, finalize, contract):** release 3 is the first release a store cannot be brought forward to. Its finalize plan refuses with P0508 and P0516. Cite decision 12's costs.
- **ADR 0026 (gateway classes):** "a route or tenant names its gateway as text" becomes a reference resolving in the root.
- **`docs/build-plan.md`:**
  - **"What comes after":** mark typed references inside records done, naming what stays a string (every decision's node). Leave ADR 0030's controllers and the scheduler next.
  - The scheduler entry notes that node objects exist with one field.
- **`plans/stage3.md`:** decision 18's "Why" and the v0.1.0 freeze list item 4. The `store_refs` key does not need to change for one level of records; it needs to change only for a record inside a map, or nested records.

## Not determined

- Whether deleting a secret that a workload names is refused today by some path I did not read. By my reading of `admission/secrets.go` and `evaluate.go`, it is not. It was not run.
- The same for deleting a gateway that a route names.
- What the trial store holds beyond what its files, its token file and its secret provider recreate. I did not look at the machine.
- Whether any home-trial script depends on R0303's wording beyond `stage2.sh`. I grepped `scripts/` only for the codes.
- **P0504 and P0505 each have two meanings in the code:**
  - `kinds.CodeKindChange` and `admission.CodeSecretRef` are both P0504;
  - `kinds.CodeNotBuilt` and `admission.CodeRecorded` are both P0505.

  This piece's new refusals should not reuse either. The clash predates it and is the owner's to settle.

## Build log: slice 1

### The plan's central claim, checked

- **It holds.** `compile` in `internal/kinds/kindkind.go` gives a record's sub-fields their identities after every top-level field has its own, from the same `next` counter, and checks both against one `used` set. `next` starts at the previous revision's `NextField` and only grows, so no identity is reused across revisions either.
- The store needed no change. `setRefs` and `Resolve` in `internal/store/apply.go` key on `(src, field, pos)` and never read the kind, and positions may have gaps (a record whose reference sub-field is absent holds no row at its index).
- The conformance case below checks the claim on a kind the kinds package compiles: no identity is held twice across its fields and sub-fields.

### What was built

- `checkRecord` (`internal/kinds/record.go`) accepts a `ref` sub-field. P0505's "a reference inside a record is not built yet" is gone.
- `internal/kinds/refs.go`:
  - `Refs` gives, for a list of records, one `RefUse` per record and per reference sub-field: `Field` is the sub-field's identity, `Pos` the record's index. Sub-fields come in identity order, each by index.
  - `HoldsRefs` is true for a list of records with a reference sub-field.
  - `RefFieldIDs(f)` gives the identities whose sets a field owns: its own, or each reference sub-field's.
  - `RefFieldName(kr, id)` names a field, or a sub-field as `sources.volume`.
  - `RefAt(name, pos)` gives `sources[0].volume` for a sub-field and `calls[1]` for anything else, as before.
- `RefFieldIDs` is used where a field's sets are written or cleared:
  - `admission/evaluate.go`: the sets an insert, an update or a retire writes, and the `byField`, `rewritten` and `newRefs` maps the delete check reads;
  - `admission/migrate.go`: a dropped field's sets, now each sub-field's for a list of records.
- `kinds/migrate.go` needed no edit. Its `default` and `convert` refusals call `HoldsRefs`, which now covers a list of records holding references. So does its refusal of a new reference field with a default, which calls `Refs`.
- The display:
  - `plan`'s references: `nightly.sources[0].volume -> db (unresolved)`.
  - The P0301 refusal: `error[P0301] db: backup nightly <id> depends on it through sources[0].volume; change or delete nightly in the same changeset`.
  - `get` and `get --at`: `sources[0].volume -> db <id>`.
  - An approval's drift lines.
  - The API's `Ref` keeps `field` and `pos`; `field` reads `sources.volume`. `get --field sources.volume.resolved` prints the sub-field's targets in position order.
- The conformance check gains a tenth case, `records` (`internal/store/conformance/conformance.go`). A kind compiled by the kinds package has a list of records with two reference sub-fields. One object's records are written, reordered, changed and emptied, its sets made by `Refs` and `RefFieldIDs` as admission makes them. After each write, `RefsFromAt` at the newest index equals `RefsFrom` and equals the expected set; at the end each earlier index still shows its write's set.
- `examples/typed-refs/` and `scripts/typed-refs.sh` step 1.

### Differences from the plan, and why

- **The plan's line reads `sources[0].volume -> db (unresolved)`, not `-> volume db: unresolved`.** It keeps the format `plan` already prints for every reference, which `stage1.sh` greps. Only the place changes.
- **Done when, point 2:** `apply` prints no resolves, so the script shows the resolve in the volume's own entry by reading the backup as of two indexes: unresolved at the backup's index, resolved to `db` at the volume's.
- **Done when, point 7 runs before point 6** in the script, because point 6 drops the field point 7 converts.
- **Done when, point 6's "the conformance check passes"** is the conformance run of point 8, on a fresh store, as for every other case. The script shows no set is left behind on the demonstration's store by `get backup nightly` listing no reference and by `delete volume db2` applying. A run of step 1 with the drop step clearing only the field's own identity (the defect "What could go wrong" names) failed at point 6, as it should.
- **The convert step** in `kind-backup-convert.json` turns `sources` into a list of strings. P0518's "holds references" refusal comes before the type checks, so the target type does not matter.

### Shortcuts

None against the plan's "Built" list. The limits the plan names stand: a reference sits in a top-level field or in a record in a list, nowhere else; a migration has no step on references; a record's sub-fields cannot change (P0516).

### Results

All on the laptop (Darwin arm64, Go 1.26.5), on 9 December, one run each:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean.
- `debug seed --check`: `ok sha256:3f99d6e0...`, the pin unchanged. No seed change, no release bump.
- `scripts/typed-refs.sh` (step 1): PASS, 7 s with a cached build. Points 1 to 8 as above; `debug conformance` prints `ok records` after the nine checks it printed before.
- `scripts/stage1.sh`: PASS, 47 s. `scripts/stage2.sh`: PASS, 198 s (R0303 unchanged; slice 2 retires it). `scripts/stage3.sh`: PASS, 46 s. Each with the same prebuilt binary.
- `scripts/stage4.sh` with `STAGE4_REQUIRE=1`, on the laptop's test VM: PASS, 115 s.
- No nested read was reported by any script.

### Document changes this implies

- **`docs/design.md`, Data model, the typed references limit (line 102):** "because a reference inside a record is not built" is no longer the reason. A reference may now sit inside a list of records, in any kind, stored under the sub-field's identity and the record's index. The five seed fields are still name strings until slices 2 to 4 land; the reason becomes "the seed change is not made yet".
- **`docs/adr/0008-identity-references-and-deletion.md`:**
  - Consequences, the first-build paragraph (line 37): drop "because the store's key for a reference cannot name a sub-field". The key names one: a sub-field's identity is unique in its kind.
  - Reference history (line 38): add that a reference inside a record is kept under the sub-field's identity and the record's index, with no change to the history.
- **`docs/adr/0011-type-system-and-expression-language.md`** (records): a record's sub-field may be a reference, in a list of records only; one level of records; a record in a map or a record in a record is not built.
- **ADR 0001:** the first-build list of what a type may hold gains references inside records; field and sub-field identities share one space, which `store_refs` relies on.
- **`plans/stage3.md`:** decision 18's reason 3 and the "A reference inside a record is refused today (`record.go:212`)" line (about line 260) are no longer true. The v0.1.0 freeze list's `store_refs` key item: the key need change only for a record inside a map or a nested record.
- **`plans/stage4.md`** (about line 627): "Its sub-fields are scalars (no references)" becomes "scalars, a reference among them (plans/typed-references.md, slice 1)".
- **`CONTEXT.md`:** no change.

## Verification: slice 1

An independent verifier attacked commit `0d9a0cd` for about fifteen minutes of machine time, on the laptop. Its scripts are `verify/attack/typed-refs-slice1-*.sh`, each run as `NEXTGEN=<binary> W=<empty directory> bash <script>`.

**Held:** reference sets after a drop, a rename, a retire, an emptied list, a record removed from the middle and a cleared sub-field (56 cases); the same-changeset cases; history and as-of reads across reorders (25); kills inside apply for a mixed changeset and for a migration that drops a record field, with the store checked as left and rebuilt (25); a token scoped below the root learns nothing outside its scope (37).

**Found,** all in what a kind declaration accepts, and fixed at the start of slice 2:

1. **Medium.** A record's reference sub-field may name a kind that does not exist; the same reference as a top-level field is refused P0202. Every plan of an object with a value there then fails with an error, not a refusal. The check of reference targets in `kindChange` (`internal/admission/evaluate.go`) reads only a field's own and its element's reference.
2. **Low.** A list of records whose sub-field is itself a record is accepted at declaration, and every put with a value is then refused P0102. It should be refused at declaration as not built (P0505).
3. **Low.** A sub-field's given identity is not capped; a field's is capped at 1,000,000 (P0104). A sub-field given 4,000,000,000 was accepted and its reference stored.
4. **Low, the claim only.** A given identity can be reused after a migration drops the field that held it. No harm followed: the drop clears that identity's set in the same entry, and history names each reference by its own kind revision. "Never reused" holds for identities the server gives, not for given ones.

**Not run:** stages 2 and 4; crash points outside apply; a read before reference history began; a referrer still retiring when a migration drops its record field.

## Build log: slice 2

### Slice 1's findings, fixed first

Each is shown by `verify/attack/typed-refs-slice1-identity.sh`, which now prints HELD for it.

1. **A record's reference sub-field naming a kind that does not exist** is refused P0202 at declaration, naming the sub-field: `error[P0202] ik6.s.t: refers to the kind "nosuchkind", which tenant root/demo cannot see`. `kindChange` (`internal/admission/evaluate.go`) now checks each reference sub-field's target with the field's own.
2. **A record inside a record** is refused at declaration: `error[P0505] shnested.fields[0].type.elem.fields[0].type: a record inside a record is not built yet` (`checkRecord`, `internal/kinds/record.go`).
3. **A sub-field's given identity** is capped as a field's is: `error[P0104] ik7.s.type.elem.fields[0].id: the store's engine allows a field identity at most 1000000` (`compile`, `internal/kinds/kindkind.go`).
4. **A given identity reused after a drop** is refused, the plan's preferred fix. A given identity below the previous revision's `next_field` must be one that revision holds as the same field, or as a sub-field of the same field. Anything else is refused P0102: "the field identity N is not a field of the kind's previous revision; an identity a field or sub-field has held is never given to another". The rename step gives no identity, and no stage script gives one, so nothing else changed.

The other four attack scripts (`-sets`, `-history`, `-crash`, `-scope`) printed no DEFEATED: 56, 25, 25 and 37 HELD.

### What was built

- **The seed** (`internal/kinds/seed.go`):
  - `workload.mounts[].volume` is `ref volume`, and `workload.secrets[].secret` (the shared `secretRefRecord`) is `ref secret`, both required;
  - `placement`'s copies take the same types. A decision writes only its belongs-to reference (`admission/decide.go`), so a copy writes no reference set (decision 9);
  - the volume kind's R0303 diagnosis is gone;
  - `release.Version` is 3, with `SeedPins[3]`. Release 2's pin stays.
- **One resolution, read by every check** (`internal/admission/refs.go`, new). `newRefResolver` is built once per changeset, once the changeset's own objects are known. `of(pending)` resolves every reference the object's values hold, by the rule the reference sets already used: a target created in the changeset is `new`; a live target not deleted in it is `resolved`; anything else is unresolved. The answer is kept, so each name is looked up once. Three readers use it:
  - the reference sets and `plan`'s reference lines (`evaluate.go`), as before, now through the resolver;
  - `checkVolumes` (`volumes.go`) reads each mount's resolution by the sub-field's identity and the record's index. An unresolved one is R0304 at `mounts[i].volume`. A resolved one is read by identity (the changeset's own put, or the store's object) for its content checks: its class, its pinned node and its state. R0302 (attached read-write twice) still scans the tenant's workloads by name, as a check of content, not of existence;
  - `checkSecrets` (`secrets.go`) reads each secret reference's resolution the same way. An unresolved one is P0501 at `secrets[i].secret`. A resolved one is read by identity for its versions and fields, and for the control plane's own secrets (P0507, now at `secrets[i].secret`).
- **Hints** (decision 7). Under an unresolved secret or volume reference, `hints(kind, name)` adds `NAME is a K, not a KIND` for each live object of that name among secret, volume, gateway, workload and node in the referrer's tenant. Failing that, it walks the tenants above and adds `KIND NAME is in PATH; a reference does not reach another tenant (offers are not built)` for the first one that holds the name. A token scoped below the root cannot plan in this build (A0101), so a hint names nothing the caller could not read.
- **Deletes.** The R0303 loop is gone. Decision 6's P0301 refuses deleting a volume or a secret that a live workload refers to, naming the workload and the sub-field.
- **The release plan names the sub-field.** A list of records whose sub-fields keep their identities and names but change type gets one P0508 line per changed sub-field: `~ mounts (field 11): its sub-field volume (field 18) changes type from string to ref to volume`. Before, the line was the field's own, `its type changes from list of record {volume, path} to list of record {volume, path}`, which named no change.
- **Scripts:**
  - `scripts/typed-refs.sh` step 2, the nine points below, with `examples/typed-refs/pg.json` and `drop-pg.json`. Its release-2 binary is `NEXTGEN_R2`, or one built from `R2_REF` (default `1f7aa12`) by `git archive`, as `stage3.sh` builds its older binaries.
  - `scripts/stage2.sh`: the delete of an attached volume expects `error[P0301] db: workload pg <id> depends on it through mounts[0].volume; …` in place of R0303. Its release overlay was release 3 over a tree at 2. It is now release 5 over a tree at 3, since stage 2's release check needs a release two above the tree's; release 7 is the one past it.
  - `scripts/stage3.sh`: step 1's overlays read the tree's release from `release.go` (RA) and build B and C at RA plus one (RB). Every assertion that said release 2 or 3, or cluster version 2 or 3, reads RA or RB. Steps R and 3 are rebuilt for decision 12 (below).
  - `scripts/cp-shown.sh` and `scripts/sign-in-cp.sh`: P0507's place is `keythief.secrets[0].secret`, not `keythief.secrets`.
  - `verify/attack/slice3_release.sh` and `verify/attack/stage3-slice1.sh`: their release overlay is one above the tree's release, read from `release.go`, not 2 to 3.

### Differences from the plan, and why

- **Point 8's code is P0508, not P0516.** The kinds package already classed the change this way: a field whose type is not the same kind is P0508, and a record sub-field going from string to ref makes the field's type differ. P0516 applies only when the types are the same kind and only constraints change. The line now names the sub-field (above). Decision 12 and the ADR 0020 item under "Document changes this implies" should say P0508.
- **Point 8 also shows P0514.** Removing R0303 from the volume kind is a release change the rules refuse: "a release does not remove a diagnosis code". On a fresh store it does not arise, and a later release that brings a release-3 store forward is not affected, since neither side holds R0303.
- **Deleting a secret was refused before, not "not refused at all"** (the plan's "Not determined"). A person's delete of a secret was refused P0403, since secret objects are written only by `secret set`, and admission's delete list left secrets out. Now a secret's delete is planned, so P0301 names the workload that refers to it. With nothing referring to it, the delete is still refused P0403: "a secret object is not deleted by apply or delete in this stage: its values would stay in the provider; destroy each version with nextgen secret destroy NAME --version N --tenant T". It keeps the existing P0403; there is no new code, and neither P0504 nor P0505 is used.
- **An update's references are resolved from its whole value**, unchanged sub-fields too. In any changeset that can be admitted this equals the stored reference, because P0301 refuses deleting the old target without changing the referrer.
- **`stage3.sh` step R** compared, on one store the older binary wrote, the reads of a binary from before stage 3's slice R with this build's. Release 3 refuses that store (decision 12). So this build now starts on it and must refuse it, with no API opened and no entry written; then it writes the same changesets to a store of its own. The reads of both stores must hold the same facts: two revisions with their images, three as-of reads, and the one not-found answer before the object existed. The line-for-line comparison of the two binaries is gone: it held at slice R and cannot be made on one store again. The check that an as-of read of an older binary's write says "references not known" is gone too, since no release-3 store holds such a write.
- **`stage3.sh` step 3, point 1** showed slice 3's release 2 bringing a release-1 store forward with one finalize entry. This build now refuses that store and writes nothing; its refused plan still names the kind that describes kinds gaining `migration` (field 7).
- **`stage2.sh`'s overlay releases** moved from 3 over 2 to 5 over 3, as above. The plan did not name this.
- **The resolver is a new file**, `internal/admission/refs.go`, so that `volumes.go` and `secrets.go` read one answer with the reference sets.

### Shortcuts

- **Deleting a secret that nothing refers to is not built.** It stays refused (P0403), because the provider would keep its values. `secret destroy` per version remains the way to remove them.
- **R0302's attach check still scans the tenant's workloads by name.** The reference sets hold the same facts; a scan of `store_refs` by target would replace it.
- **The hints walk only the tenants above the referrer**, not those below or beside it, and name the first match.

### Pins

- Seed: release 3, `sha256:fc4da98746d3d1caa5bcb2392be925cfe6638c165ded43e80b1abef7fb2f722a`.
- Protocol: unchanged, `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`, the same for the release-2 binary and this build. `debug protocol --check` prints ok; newest 10. `internal/nodeproto` was not touched.

### Results

All on the laptop (Darwin arm64) unless named, on 9 December, one run each, with one prebuilt binary:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean.
- `debug seed --check`: `ok sha256:fc4da987...`.
- `scripts/typed-refs.sh` (steps 1 and 2): PASS, 7 s. Step 2's lines:
  1. `plan`: `pg.mounts[0].volume -> db (new in this changeset)` and `pg.secrets[0].secret -> pgpass <id>` (the secret was set first, so it resolves); `get workload pg` shows both with their targets; the fake node prints `volume demo/db made`, `volume demo/db attached` and `secret pg/0 generation 1: pgpass version 1 (value 11 bytes) as file /run/secrets/pgpass mode 0400`, the same lines as under the release-2 binary.
  2. `error[R0304] w2.mounts[0].volume: w2 attaches volume nope, which tenant root/demo does not have`; `error[P0501] w3.secrets[0].secret: there is no secret nope in tenant root/demo`.
  3. The same P0501 for `db`, with `  db is a volume, not a secret`.
  4. The same P0501 for `rootonly`, with `  secret rootonly is in root; a reference does not reach another tenant (offers are not built)`.
  5. `error[P0301] pgpass: workload pg <id> depends on it through secrets[0].secret; change or delete pg in the same changeset`, and the same for `db` through `mounts[0].volume`; the last index unchanged.
  6. The delete of `pg` and `db` in one changeset commits; `db` is retiring. A delete of `pgpass` afterwards is refused P0403 (the shortcut above).
  7. `get workload pg --at <index before 6>` shows `mounts[0].volume -> db <id>` and `secrets[0].secret -> pgpass <id>`.
  8. On a store the release-2 binary of `1f7aa12` made (the same workload on the same fake node), this build exits 1 before serving, its plan naming the four sub-field changes (P0508) and R0303 (P0514); 10 store entries before and after; the release-2 binary still serves the store.
  9. `debug seed --check` prints ok.
- `scripts/stage1.sh`: PASS, 46 s. `scripts/stage2.sh`: PASS, 198 s. `scripts/stage3.sh`: PASS, 46 s.
- `scripts/stage4.sh` with `STAGE4_REQUIRE=1`, on the laptop's test VM: PASS, 108 s. The VM's `/var/tmp`, processes, network namespaces and links were the same before and after.
- `verify/attack/typed-refs-slice1-*.sh` on the final binary: identity 19, sets 56, history 25, crash 25 and scope 37 HELD; no DEFEATED.
- `scripts/sign-in-cp.sh`, for its changed P0507 line: every step passed, 101 s.
- `verify/attack/slice3_release.sh` and `verify/attack/stage3-slice1.sh`, for their changed overlays: release 4 brings each release-3 store forward; stage3-slice1 prints HELD for its three cases.
- **Not run:** `scripts/cp-shown.sh` (its P0507 line changed the same way; it needs the root test bed) and every home-only script. No home-only script needed a change: none greps R0303, a secret's or volume's refusal, or a release number.
- No nested read was reported. (Stage 1's conformance check prints its own `nested` case, a nested read refused on purpose.)

### Document changes this implies

Beyond the list in "Document changes this implies" above:

- **ADR 0020 and decision 12:** release 3's finalize plan refuses a release-2 store with P0508 for each changed record sub-field and P0514 for the removed diagnosis R0303, not P0516.
- **`docs/design.md`, Data model:** a workload's secrets and volumes are references. Deleting a volume a workload mounts, or a secret it names, is refused by the one rule (P0301), not by a check written for each kind; R0303 is gone. Deleting a secret nothing refers to is still refused, since `secret destroy` removes its values.
- **ADR 0008, the first-build paragraph:** a workload's calls, secrets and volumes are references. A route's and a tenant's gateway, and a gateway's node, are names until slices 3 and 4.
- **`plans/home-trial.md` decision 15:** a release-3 binary refuses the trial store, which is at release 2. Moving the trial to release 3 is the rebuild decision 12 accepts, not an upgrade.
- **`CONTEXT.md`:** no change.

## Verification: slice 2

An independent verifier attacked commit `3d95307` on the laptop. Its scripts are `verify/attack/typed-refs-slice2-*.sh`, run as the slice 1 scripts are.

**Held:** the resolver and the stored reference agree for every admitted workload across the same-changeset cases (21), a delete and recreate under one name, a kill at every apply crash point and a rebuild from the log (16), as-of reads and reference history (10), the identity rules of slice 1's fixes (11, and slice 1's own 19), decisions writing no reference sets, and the fake node being given the same lines as under release 2.

**Found,** to be fixed at the start of slice 3:

1. **Medium: a hint's cost in a deep tenant.** Each missing name in a tenant 64 deep costs about 300 ms, and the cost grows faster than the depth, because each level's lookup walks to the root again for each hinted kind. A plan naming 40 missing secrets took 11.9 s there, against 104 ms at depth 8. An apply naming 200 ran 60 s, failed with R0101 (the read passed its budget) naming none of them, and a one-volume apply in another tenant waited 57 s behind it. Only the root's admin can plan or apply.
2. **Medium: a volume's delete while its workload is retiring commits.** With the workload deleted and its instance still placed (its node away), `delete volume` commits; release 2 refused it with R0303. A retiring object's reference sets are cleared when the retirement starts, so the one rule no longer covers a volume a retiring instance may still have mounted. The node sets such a volume aside and does not purge it.
3. **Low:** R0302, the attach-once check, matches by name and counts a retiring workload's old volume against a new volume of the same name. Release 2 did the same.
4. **Low:** a refused start prints "writes nothing", but the log elects a leader first, so the term, the log and the clean-stop marker change. No store entry changes. Release 2 did the same.
5. **Low, wording:** R0304 says the tenant "does not have" a volume that the same changeset deletes.

**Not run:** stage 4; the real node agent; a newer release extending a seed kind against the identity rule; hint cost between depths 8 and 64; a crash during a seed-kind migration.

## Build log: slice 3

### Slice 2's findings, fixed first

1. **A hint's cost.** The resolver (`internal/admission/refs.go`) now bounds the work a changeset's hints can do:
   - A kind is looked up in the root first, then in the referrer's tenant only if the root does not have it. A seed kind lives in the root, and P0207 keeps a tenant from declaring a name a tenant above or below declares, so a kind found in the root is the one every tenant sees. Before, each lookup walked from the referrer's tenant to the root, once per hinted kind and per level.
   - The chain of tenants above the referrer is read once per changeset, and each (kind, name) pair's hints are kept, so a name is hinted once.
   - **The bound:** hints are given for the first 8 missing names of a changeset (`MaxHinted`). The ninth adds one line, "hints are given for the first 8 missing names of a changeset; the hints for the rest were left out", and the rest get none. Every refusal line (R0304, P0501, R0206) is still given, one per missing name.
   - **Timings,** laptop, one run each, `verify/attack/typed-refs-slice2-hints.sh` case K and a copy of its 200-name apply. Before is this tree's slice-2 binary, after is this build.

     | case | before | after |
     | --- | --- | --- |
     | depth 8, 1 missing secret (plan) | not run | 39 ms |
     | depth 8, 40 missing | not run | 44 ms |
     | depth 64, no missing (baseline) | 99 ms | 91 ms |
     | depth 64, 1 missing | 418 ms | 90 ms |
     | depth 64, 40 missing | 12,087 ms | 191 ms |
     | depth 64, apply naming 200 missing | not run (the verification's 60 s, R0101) | 202 ms, refused, 200 P0501 lines |
     | a one-volume apply in another tenant during it | (the verification's 57 s) | 53 ms |

2. **A volume's delete while its workload is retiring** is refused again, R0303, back in the seed: `error[R0303] db: db is attached by pg, which is retiring and may still have it mounted`, with the help "delete db once pg has retired: its node stops it and reports it stopped". A retiring workload's reference sets are cleared when its retirement begins, as before. Its mounts are read from the reference history at the index before its current revision, which is its retirement, and matched by the volume's identity (`checkVolumes`, `internal/admission/volumes.go`). Where the store kept no history at that index (`ErrRefsUnknown`), they are matched by name, as release 2 did. Deleting the workload and the volume in one changeset still applies, since the workload is then not left behind. With R0303 back, the refused start on a release-2 store no longer names R0303's removal (P0514): `typed-refs.sh` step 2 point 8 and `verify/attack/typed-refs-slice2-older.sh` case O5 now expect no such line. `verify/attack/typed-refs-slice2-delete.sh` case R1 prints HELD.
3. **R0302 counted a retiring workload's old volume** against a new volume of the same name. The identity from fix 2 came at no extra cost, so this is fixed too: a retiring workload's mounts are matched by identity, a live workload's by name (its reference holds the live volume of that name). `typed-refs-slice2-delete.sh` case R2, and a new case R3 (pg and db deleted with the node away, then a new db, and pg2 or a new pg mounting it), print HELD; the slice-2 binary fails R1, R2 and R3b.
4. **A refused start** now says it "writes no store entry", not "writes nothing": `release 3 refuses this store at cluster version 2, and writes no store entry. The plan:`. The log still elects a leader first, so its term, the log file and the clean-stop marker change. `typed-refs.sh` and `stage3.sh` expect the new words.
5. **R0304** reads `w2 attaches volume nope, which tenant root/demo does not have after this changeset`, and a volume the same changeset deletes adds the hint `this changeset deletes volume db`.

### What was built

- **The seed** (`internal/kinds/seed.go`): `route.gateway` and `tenant.gateway` are `ref gateway`. R0303 is back (above); R0304 is reworded. `SeedPins[3]` is rewritten.
- **Decision 5's list** (`refs.go`, `rootOnly`): gateway, domain and identity_provider. A reference to one of them resolves in the root; a reference to any other kind resolves in the referrer's tenant. The stored reference's `Tenant` is the root for these. A changeset's own creations count only when the changeset is in the tenant the reference resolves in, so a gateway reference from `root/demo` never takes a pending object of `root/demo` with the name.
- **Routes** (`internal/admission/routes.go`): `lookup` is gone. A route naming a gateway reads the reference's resolution from the resolver; with no gateway named, `tenantGateway` reads the tenant object's stored reference (its target, from `RefsFrom`), or, in the root's own changeset, the pending tenant object's reference. An unresolved reference, or none with no tenant default, is R0206 with its existing facts, so `stage2.sh`'s R0206 lines hold word for word. A wrong-kind name gets a hint line (decision 7) under R0206, as a secret or volume reference does.
- **A gateway's delete** (`evaluate.go`, `edgedelete.go`): a gateway was not deletable before (P0504). It is now planned, so a route or tenant object naming it refuses it by the one rule. A referrer in another tenant is named with its tenant: `error[P0301] edge: route api <id> in root/demo depends on it through gateway[0]; change or delete api in root/demo first`. A referrer in the gateway's own tenant keeps the slice-1 line (`… change or delete demo in the same changeset`). A delete that applies plans `serving stops: node n1 is no longer given gateway edge (192.0.2.10) from its next assignment`.
- **`get` names the target's tenant** where it differs from the referrer's: `gateway[0] -> edge <id> in root`. The API's reference gains `tenant`, set in the same case (`internal/api/wire.go`, `history.go`, `cli.go`).
- **Scripts:** `scripts/typed-refs.sh` step 3 (the default steps are now 1 2 3); the stale lines in `typed-refs.sh` step 2, `stage3.sh`, `typed-refs-slice2-older.sh`; case R3 in `typed-refs-slice2-delete.sh`.

### Differences from the plan, and why

- **Point 3's line names the tenant:** `db is a volume in root, not a gateway`, not `db is a volume, not a gateway`. A gateway reference from `root/demo` is hinted in both places it could mean: the referrer's tenant and the root. A volume `db` in `root/demo` gets `db is a volume, not a gateway`; one in the root gets the line with `in root`, so the two are told apart.
- **Point 5 is two changesets, not one.** A changeset writes one tenant. Tenant `demo`'s object lives in the root and route `api` in `root/demo`, so `api` moves to `edge2` first, in `root/demo`, and then one root changeset points `demo` at `edge2` and deletes `edge`. The P0301 help says so for a referrer in another tenant ("change or delete api in root/demo first").
- **The first trap ("a changeset that changes both the tenant object and a route") cannot be reached by a person.** A route's default is its tenant's object, which lives in the parent tenant, so the two are in one changeset only in the root, and the root's own tenant object is the release's to write (P0401). The code reads the pending reference in that case. The demonstration shows the case a person can reach: in one `root/demo` changeset, tenant `root/demo/demo`'s object naming `edge` (deleted, so unresolved) beside a route of `root/demo`; the route's plan says `gateway: edge2, the tenant's default`, from `root/demo`'s own object, not the pending one of the same name.
- **A tenant object may name a gateway that does not exist yet.** It waits, unresolved (decision 4), and resolves in the root changeset that makes the gateway; until then a route relying on it is refused R0206. Before, the name was text and the route check was the only one. Step 3 point 6 shows it with `edge3`.
- **`get tenant demo --tenant root` shows no `in root`,** since the tenant object and the gateway are both in the root; only the identity is shown. `get route api` shows `in root`.
- **The plan's file list** missed `internal/admission/edgedelete.go` (the delete's plan line), the delete list in `evaluate.go`, and the API and CLI files for the target's tenant.

### Shortcuts

- **The view and the node's assignment still read a gateway by name** (`internal/view`), as decision 8 allows; only admission reads the reference.
- **R0303 for a retiring workload is matched at the index before its current revision.** That is its retirement only if nothing writes the retiring workload again before it retires; nothing does in this build. On a store without that history it falls back to the name.
- **P0301 names every referrer.** A gateway named by 5,000 tenant objects (`scripts/cp-scale.sh`) would print 5,000 lines on a refused delete, and reads each referrer's tenant path.
- **The hint bound is a count of names, not of time:** a changeset naming 8 missing names in a tenant 64 deep still does 8 walks of 64 levels (about 100 ms above the baseline at depth 64).

### Pins

- Seed: release 3, `sha256:e9380bea5b3acd9c3b0fb87d9cc26eb85911d5688731ec57ab7450063877abe4`.
- Protocol: unchanged, `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`. `internal/nodeproto` was not touched.

### Results

All on the laptop (Darwin arm64) unless named, on 9 December, one run each:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `debug seed --check`: `ok sha256:e9380bea...`. `debug protocol --check`: ok, unchanged.
- `scripts/typed-refs.sh` (steps 1, 2 and 3): PASS, 13 s. Step 3's lines:
  1. `get route api`: `gateway[0] -> edge <id> in root`; `get tenant demo --tenant root`: `gateway[0] -> edge <id>`, the same identity. The fake node prints `gateway edge built-in at 192.0.2.10 (private), 2 routes`, with `route demo/page` (no gateway named, the tenant's default) and `route demo/api`.
  2. `error[R0206] nope.gateway: no gateway serves it in tenant root/demo`, with `it names nope, which is not a gateway in the root tenant`, and no line about other tenants.
  3. The same R0206 for `db`, with `db is a volume in root, not a gateway`.
  4. A secret in the root, named from `root/demo`: P0501 with `secret rootonly is in root; a reference does not reach another tenant (offers are not built)`. Points 1 to 3 carry no such line for a gateway.
  5. `delete gateway edge` in the root: `error[P0301] edge: route api <id> in root/demo depends on it through gateway[0]; change or delete api in root/demo first` and `error[P0301] edge: tenant demo <id> depends on it through gateway[0]; change or delete demo in the same changeset`; the last index unchanged. Then `api` to `edge2` in `root/demo`, and one root changeset pointing `demo` at `edge2` and deleting `edge`: both apply, `edge` is retiring, and the fake node prints `gateway edge2 built-in at 192.0.2.11 (private), 2 routes`. The first trap: tenant `root/demo/demo`'s object naming `edge` beside a route of `root/demo`, in one changeset: the route plans with `gateway: edge2, the tenant's default`.
  6. `get tenant x --tenant root/demo`: `gateway[0] -> edge2 <id> in root`, the root's `edge2`; a route in `root/demo/x` plans with `edge2`. Tenant `y` named `edge3` before it existed (`edge3 unresolved in root`), and resolved when the root made it. `delete gateway edge2` is refused naming `tenant x <id> in root/demo`.
- `scripts/stage1.sh`: PASS, 49 s. `scripts/stage2.sh`: PASS, 201 s, its R0206 lines unchanged. `scripts/stage3.sh`: PASS, 47 s.
- `scripts/stage4.sh` with `STAGE4_REQUIRE=1`, on the laptop's test VM: PASS, 115 s. The VM's `/var/tmp`, processes, network namespaces and links were the same before and after.
- `scripts/sign-in-cp.sh` (three gateways, routes naming them from other tenants): every step passed, 101 s.
- `verify/attack/typed-refs-slice1-*.sh`: crash 25, history 25, identity 19, scope 37, sets 56 HELD; no DEFEATED.
- `verify/attack/typed-refs-slice2-*.sh`: crash 16, delete 8, hints 15, history 10, identity 11, same 21 HELD, no DEFEATED; older 10 HELD and 2 DEFEATED, O3 and N2. Both are finding 4: a refused start elects a leader, so the log, its term and the clean-stop marker change; no store entry does. The fix was to the words, as asked.
- **Not run:** `scripts/cp-shown.sh` and `scripts/cp-scale.sh` (they need the test bed; both name a gateway from tenant objects, which now resolves in the root as before by name), `scripts/certs-testbed.sh`, and every home-only script. Read for this slice, none needed a change: `home1.sh` (through `examples/home1/edge.json`), `home3.sh`, `home-sign-in.sh`, `home-restore-drill.sh` and `scripts/home-trial/` put gateways and routes in the root or name a gateway from a tenant object, and none deletes a gateway or greps a changed line.
- No nested read was reported.

### Document changes this implies

- **ADR 0008, the first-build paragraph:** a route's and a tenant's gateway are references, resolving in the root. A gateway's node is a name until slice 4.
- **ADR 0008, "dependents first" (open point):** for volumes, a retiring workload's hold on its volume is kept by R0303, a check written for the volume kind, not by the reference rule, because a retiring object's references are cleared when its retirement begins. Whether a retiring object should keep its references until it has retired, so that the one rule covers this, is not decided here.
- **`docs/design.md`, Data model:** a route's and a tenant's gateway are references. Deleting a gateway that a route or tenant names is refused by the one rule, naming the referrer's tenant. Deleting a volume that a retiring workload may still have mounted is refused R0303.
- **Decision 7:** the hints have a bound, 8 names a changeset.
- **`CONTEXT.md`:** no change.

## Verification: slice 3

An independent verifier attacked commit `029e125` on the laptop. Its scripts are `verify/attack/typed-refs-slice3-*.sh`.

**Held:** the cross-tenant rule (26 cases: only a reference to a root-only kind resolves in the root, and none reaches a sibling tenant); a gateway's delete against every way it is used (17 of 18: P0301 names each referrer and its tenant, no reference row is left after a delete, a recreate under the same name is a new identity); what a token scoped below the root can read (27); the hint bound and its cache; R0303 and R0302 while the workload retires untouched, the fall-back by name, and the volume deletable once the workload has retired; a kill at four apply crash points in a changeset that deletes a gateway (20); every slice 1 and slice 2 attack, but for the two known cases of a refused start that still elects a leader.

**Found,** to be fixed at the start of slice 4:

1. **Medium: R0303 and R0302 miss a retiring workload's volume after a migration of its kind.** Adding a field to the workload kind in the root rewrites the retiring workload one revision up. The checks read the reference history at the index before the workload's current revision, which is then after its references were cleared. The volume's delete commits, and a new workload mounting it plans with no error. Slice 3's build log said nothing writes a retiring workload; a migration does.
2. **Medium: a route stops being served and no plan line names it.** One changeset in the root moves a tenant's default to a gateway that does not exist and deletes the old gateway. It applies. A route that relied on the default is served by nothing, and neither R0206 nor a diagnosis names it; a new route on that default would be refused R0206. Moving the default alone did this in release 2; the delete in the same changeset is new.
3. **Low:** a token scoped to a tenant sees the identity of the root gateway its tenant refers to (`get tenant` prints `gateway[0] -> edge <id> in root`), though it cannot read the gateway.
4. **Low, not new:** the route check of 200 routes in a tenant 64 deep takes about 2.8 s a changeset, and an unrelated apply waits that long. Release 2 took 5.3 s.

**Not run:** stage 4; sign-in and certificates together with a gateway delete; P0301 with 5,000 referrers; the real node agent; a crash during finding 1's migration.

## Build log: slice 4

### Slice 3's findings, fixed first

1. **R0303 and R0302 after a migration of the workload kind.** A retiring workload's mounts are now read from the reference history at the index just before its retirement began, not before its current revision. `retiringSince` (`internal/admission/volumes.go`) walks the object's own history: the first revision of its last run of `retiring` revisions is where the retirement began, so a migration that rewrites the retiring workload one revision up, or any later write, does not move it. Nothing is added to the store's tables. Where the store kept no reference history at that index (`ErrRefsUnknown`), the mounts are matched by name, as before. Cost: one read of the workload's history for each retiring workload the check meets, a check that already read its references. `verify/attack/typed-refs-slice3-retiring.sh`: 6 HELD, no DEFEATED (T2 and T2b, the migration cases, hold).
2. **A tenant's default changed under its routes.** A change to a tenant object's `gateway` that leaves the default with no live gateway (cleared, unresolved, or naming a gateway the same changeset deletes) is refused R0206 for each live route of that tenant that names no gateway: `error[R0206] page.gateway: no gateway serves it in tenant root/demo`, with `route page in root/demo names no gateway and relies on tenant demo's default; this changeset sets it to nope, which is not a gateway in the root tenant` (`checkTenantDefault`, `internal/admission/routes.go`). The first 8 routes are named; the 8th adds `and N more routes in PATH rely on that default; the first 8 are named`. A change that leaves the default on a live gateway reads nothing more. Otherwise it lists that one tenant's routes, a page at a time, through the plan's view and so under its read budget. A tenant with no route on its default may still name a gateway not made yet, and wait (slice 3's point 6).
   - **Cost with 200 routes,** laptop, one run each of `plan` in the root, 200 routes in `root/demo` relying on the default: a move to a live gateway, which lists nothing, 35 to 38 ms; a move to `nope` or a clear, which lists the 200 and is refused with 8 R0206 lines and the count of 192 more, 36 to 37 ms. The listing is within the noise of one plan.
   - `verify/attack/typed-refs-slice3-gwdelete.sh` now expects case G2's changeset to be refused, R0206 naming route `page`, with the last index unchanged; then `page` names `edge2` and the root changeset applies, and the later cases follow as before. 19 HELD, no DEFEATED.
3. **A scoped token saw a root gateway's identity.** For a token scoped below the root, a reference whose target is in a tenant the token may not read is shown by name and tenant, without the identity, on every read path that shows references: `get`, `list` and `history` (`scopeRefs`, `internal/api/history.go`, called from `server.go`). The wire's reference gains `withheld`. The command line prints `gateway[0] -> edge resolved (its identity is outside this token's scope) in root`, and `--field gateway.resolved` prints `withheld`. `diff` shows no references, and `plan` is refused to such a token (A0101), so neither needed a change. A reference to a target the token may read is shown as before. `verify/attack/typed-refs-slice3-scope.sh` cases S3e, S3f and S5b now expect this: 30 HELD, no DEFEATED.
4. **The route check's cost in a tenant 64 deep** (about 2.8 s for 200 routes) is not new and is left, as asked. It stays listed.

### What was built

- **The seed kind `node`** (`internal/kinds/seed.go`): declared, converges at commit, one field `actor` (the node actor's identity as text, at most 36 characters). It is root only: `rootOnly` in `internal/admission/refs.go`, so a reference to a node resolves in the root. Only the release's enrolment writes or deletes one: P0402 in `evaluate.go` now covers `node` with `actor` and `grant` (`error[P0402] n9: node objects are written by enrolment only, from the token file at start`).
- **`gateway.node` is `ref node`.** It may wait, unresolved, until the node enrols; the plan says so under the gateway: `node n2 has not enrolled: the gateway waits, and its reference resolves when a token for node n2 enrols it`, with the wrong-kind hints of decision 7 (`edge is a gateway, not a node`). The waiting reference resolves in enrolment's own entry, as any waiting reference resolves in the entry that inserts its target. The view and the node's assignment still read a gateway's node by name (`view/read.go`), as decision 8 allows.
- **Enrolment** (`Enrol`, `internal/admission/actors.go`) puts node `NAME` in the same changeset as the node's actor, and updates its `actor` when a new token made a new actor. It never retires a node object. A node name that is not an object name (a principal's node name may hold `.` and `_`, and up to 253 characters) gets no node object, and enrolment logs `enrolment: node X gets no node object: its name is not an object name ..., so no gateway can refer to it`, so enrolment cannot fail on a name.
- **`node remove NAME`** (`internal/api/nodes.go`):
  - First it reads the node object's live referrers. While any refers to it, it answers 409 `error[A0105] node n2 is named by gateway edge3; change it first`, and does nothing else: no enrolment, no retire, no change to the session record.
  - Otherwise it enrols as before, then retires the node object in a changeset of the release's actor, through admission (`RetireNode`), and ends the session record as before. Its output gains `retired node object NAME (changeset C at index I)`.
  - The third trap (a gateway put between the check and the retire) is closed rather than left: the retire goes through the one reference rule, so a gateway made in between refuses it with P0301, and `node remove` answers `error[A0105] node NAME is named by an object made since node remove looked; change it first, and run node remove again. Its actor was retired; its node object and session record are as they were:` followed by the P0301 line. The actor is retired by then, as a token removal retires it anyway.
  - It answers 404 only when there was neither a session record nor a node object: `no node NAME has a session record or a node object to remove`.
- **Unchanged:** `node_session`, `placement`, `instance` and `volume_node` keep node names as strings. The node's view of its gateways still matches by name. The protocol pin did not change; `internal/nodeproto` was not touched.
- **Scripts:** `scripts/typed-refs.sh` step 4 (the default steps are now 1 2 3 4); `scripts/stage4.sh` reads the node object after the agent is welcomed and checks `node remove`'s `retired node object` line; the slice 3 attack scripts above.

### Differences from the plan, and why

- **Point 7: a removed node's object reads `retiring`, not `retired`.** Nothing tombstones a declared kind that converges at commit; an actor and a deleted gateway read `retiring` the same way. `get node n2` by name finds nothing, and `get --id` reads `retiring`.
- **Point 3's plan line** reads `edge3.node[0] -> n2 (unresolved)`, the form every reference takes, not `node -> node n2: unresolved`.
- **A gateway's node must now be an object name** (63 characters, lower case, digits and `-`). It was a string of up to 253 characters. Every node name in the scripts is an object name; the trial machine's node name is in a git-ignored file and was not checked.
- **The A0105 race is closed by P0301,** not left for one admin (above).
- **`internal/cli` needed no change for `node remove`:** the refusal is the server's error, printed as it comes. The CLI change in this slice is finding 3's.
- **The plan's file list** puts the root-only list in `routes.go`; it is in `refs.go`. It missed `internal/kinds/reads.go` (`NodeActor`) and, for the fixes, `internal/api/wire.go`, `history.go`, `server.go` and `internal/cli/cli.go`.
- **The plan's assumption that node names are unique among token lines** was checked as far as enrolment needs it: a second `token add --node n1` while a line for `n1` remains reuses that line's actor, so one node name has one actor and enrolment does not move the node object between two.
- **A node lost at a restore** (`restore --node-lost NAME`) keeps its node object: the restore ends its token and session record, not the object, and a later token for the name updates the object's `actor`, keeping its identity, so gateways naming it stay resolved. Only `node remove` retires a node object, and a token added after it makes a new one under the name with a new identity.

### Shortcuts

- **`node remove`'s first check and the retire read different views.** The retire's P0301 makes the result right; the cost is that the node's actor is already retired when the late refusal comes, which a token removal does anyway.
- **The tenant default check lists all of a tenant's routes** when the default is lost, bounded by the plan's read budget, not by a count of its own. A tenant with more routes than a person's read budget allows gets the budget's refusal for that change.
- **Step 4 cannot reach the third trap's window** from a script: the build has no hook that pauses `node remove` between its check and its retire. The late refusal was checked by reading the code, not run. It is the one reference rule (P0301) that slice 3's step shows refusing a gateway's delete.
- **A store made by a slice 1 to 3 build** carries release 3 with the earlier seed pin. This build rewrites `SeedPins[3]` rather than raising the release, as asked, so what it does with such a store was not run. Only fresh stores were used.

### Pins

- Seed: release 3, `sha256:6d3591c4d151c7540139674ec968893065561d0b6e7eb0bbc231608aba0d8ea0`.
- Protocol: unchanged, `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`.

### Results

All on the laptop (Darwin arm64) unless named, on 9 December, one run each:

- `go build ./...`, `go vet ./...` and `go test ./...`: clean. `debug seed --check`: `ok sha256:6d3591c4...`. `debug protocol --check`: ok, unchanged.
- `scripts/typed-refs.sh` (steps 1 to 4): PASS, 19 s. Step 4's lines:
  1. `get node n1 --tenant root`: the actor is `n1`'s identity from the token file, written by the release; `list node` shows `n1 <id> rev 1.1 release live`, once.
  2. `error[P0402] n9: node objects are written by enrolment only, from the token file at start`; a person's delete of node `n1` the same.
  3. Gateway `edge3` naming `n2` before any token for `n2`: the plan shows `edge3.node[0] -> n2 (unresolved)` and `node n2 has not enrolled: the gateway waits, and its reference resolves when a token for node n2 enrols it`. It applies at 1.7. `token add --node n2`, seen by the running server's file watch, makes node `n2` at 1.8. `get gateway edge3` shows `node[0] -> n2 <id>`; `--at 1.7`, the index before enrolment's, shows it unresolved; `--at 1.8` resolved, in enrolment's own entry. Enrolment's grant for `n2` is live.
  4. Gateway `wk` naming node `edge` applies, waiting; its plan carries `edge is a gateway, not a node`.
  5. With `n2` having run (a fake node, so it has a session record), `token remove --node n2`, then `node remove n2`: `error[A0105] node n2 is named by gateway edge3; change it first`. The last index, the node object and the session record (`incarnation ... recorded at 1.10`, `session none open`) are unchanged.
  6. A restart while `edge3` names `n2` starts cleanly: `n2`'s actor reads `retiring`, its grant is gone, and node `n2` is live with its `actor` field unchanged.
  7. After `edge3` names `n1`, `node remove n2` prints `retired node object n2 (...)` and `removed n2`; node `n2`'s object reads `retiring` by identity, and `get node n2` finds nothing.
  - The first trap: a token for `n2` added again makes node `n2` anew, a new identity with the new actor, beside the retiring one, and a restart starts. The second trap is point 3: the waiting reference resolves in enrolment's own entry, written by the release. The third is under Shortcuts.
- `scripts/stage1.sh`: PASS, 48 s, `seed: 21 kinds at kind revision 1`. `scripts/stage2.sh`: PASS, 196 s. `scripts/stage3.sh`: PASS, 47 s.
- `scripts/stage4.sh` with `STAGE4_REQUIRE=1`, on the laptop's test VM: PASS, 114 s, with `node object node-a in root, actor <id>` after the welcome and `retired node object node-a` in the removal. The VM's `/var/tmp`, processes, network namespaces, links, nft tables and `/run/nextgen` were the same before and after.
- `scripts/sign-in-cp.sh` (three gateways on three fake nodes): every step passed, 101 s.
- `verify/attack/typed-refs-slice1-*.sh`: crash 25, history 25, identity 19, scope 37, sets 56 HELD; no DEFEATED.
- `verify/attack/typed-refs-slice2-*.sh`: crash 16, delete 8, hints 15, history 10, identity 11, same 21 HELD, no DEFEATED; older 10 HELD and 2 DEFEATED, O3 and N2, the known case of a refused start that elects a leader (its case B needs GNU `stat`, given through its `SHIM`).
- `verify/attack/typed-refs-slice3-*.sh`: crash 20, gwdelete 19, hints 8, retiring 6, scope 30, xtenant 26 HELD; no DEFEATED.
- Only the conformance check's own nested read was reported.
- **Stale lines fixed:** `stage1.sh` and `stage3.sh` count the seed's kinds (21, and 22 with `release_note`), and `stage1.sh` lists `node` among them. `typed-refs.sh` step 2 point 8 and `typed-refs-slice2-older.sh` needed no change: the refused start now prints 7 P0508 lines, one more for `gateway.node`, and neither counts them.
- **Read, not run:** `scripts/node-link.sh`, `home-*.sh` and `scripts/home-trial/`. None needed a change. `node-link.sh` names no gateway; its `node remove` steps (2.5 and 5.5) check only the exit code and the agent's S0110, and now print one more line, `retired node object NAME (...)`, before `removed NAME`; step 2.7's restore with `--node-lost` keeps the node object, and the new token updates its actor; step 2.8 matches any protocol pin. `home-restore-drill.sh` names node `node-1` from gateway `side`, which waits until `node-1` enrols and resolves then; it removes no node. `scripts/home-trial/restore-drill.sh` counts a fixed list of kinds that does not include `node`.
- **Not run:** `node-link.sh` and every home script (as asked); `scripts/cp-shown.sh`, `cp-scale.sh`, `sign-in-cp.sh` and `certs-testbed.sh`; the third trap's window; this build on a store made by a slice 1 to 3 build.

### Document changes this implies

- **ADR 0014 (node lifecycles), the removal paragraph:** `node remove` is refused A0105 while a gateway names the node, and changes nothing then. A node object outlives its actor from the token's removal until `node remove` succeeds. A node removed and given a token again is a new node object under the same name; a node lost at a restore keeps its object.
- **ADR 0008, the first-build paragraph:** a gateway's node is a reference (slice 3's text said a name until slice 4). Every decision's node stays a string.
- **ADR 0022 (authorization):** actors, grants and nodes are objects of three seed kinds that only enrolment writes. A token below the root sees a reference to an object outside its scope by name and tenant, not by identity.
- **`docs/design.md`, the node link passage:** a node is an object of kind `node` that enrolment writes, and `node remove` is refused while a gateway names the node. Data model: a tenant's default change that leaves a route unserved is refused R0206.
- **`CONTEXT.md`, Node:** a node is an object named by its node name, besides its actor, as the plan's document changes already say.
- **`docs/build-plan.md`:** the scheduler entry notes that node objects exist with one field, as the plan's document changes already say.

## Verification: slice 4

An independent verifier attacked commit `d6d735e` on the laptop. Its scripts are `verify/attack/typed-refs-slice4-*.sh`.

**Held:** enrolment against a removed token with a gateway still referring to the node, a re-added token, a new key for a known node, a name that is not an object name, and a few hundred nodes, each followed by a second restart that writes nothing (51 of 52); `node remove` and A0105, early and late, including 30 races between a gateway put and the remove, each ending right (20 of 21); a person's put, delete and field change on a node object and on the node kind's `actor` field; a gateway's waiting reference across enrol, remove and re-enrol (13); the three slice 3 fixes (15); the withheld identity on every read a scoped token has (25); every earlier slice's attack, but for the known case of a refused start that still elects a leader.

**Found:**

1. **High, fixed.** A person at the root could add a required field with a default step to the seed kind `node`; P0519 allows an added field, and only the kind's `actor` field was the release's. After that, enrolment of any new node, or of a new actor for a known node, failed (P0101, the field is required): a token added afterwards did not work, and a server start exited. The kinds `actor` and `grant` were already the release's as a whole. The kind `node` is now too (`internal/kinds/reads.go`), so the change is refused P0501. `typed-refs-slice4-writers.sh` prints 14 HELD and no DEFEATED on the fixed build.
2. **Low, fixed (wording).** A store made by an earlier build of the same release, with changes no release brings forward, was told to "raise the release to bring it forward". The refusal now says no release brings it forward and names the codes.
3. **Low.** A token added again inside `node remove`'s window (reached only with a binary widened by a sleep) leaves the node with a token, a live actor and a working session but a retired node object, until the next restart.
4. **Low.** A token file edited by hand to hold two lines for one node name, with two actor identities, makes every restart write an update that moves the node's actor between them. `token add` cannot make such a file.
5. **Low.** A route through a gateway whose node never enrolled plans as served, with no line saying the node has not enrolled. It applies, and nothing serves it.
6. **Note.** A node name was already at most 63 characters at `token add`, so narrowing a gateway's `node` to an object name refuses nothing a node could have been called.

**Not run by the verifier:** stage 4 and `node-link.sh` (the supervisor ran both: stage 4 on the test VM, and `node-link.sh` steps 0 to 5 on the trial machine, each passing); sign-in; a store whose history starts after a workload began retiring; finding 3 without the widened binary.


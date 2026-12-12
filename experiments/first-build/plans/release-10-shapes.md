# Release 10's shapes

One slice stands in for three: [first-fifteen-minutes.md](first-fifteen-minutes.md) slice 2 (with its decision 20), [two-tenants.md](two-tenants.md) slice T0 (with its decision 15) and [lose-the-machine.md](lose-the-machine.md) slice L0 ("The shape"). It declares, as one release (10) and one node protocol version (14), the kinds, fields, enum values, diagnoses, codes and node protocol messages the three plans name. It runs and enforces none of them. Where a shape is declared and not built, plan refuses it, so nothing half-built can be applied.

It was written on 12 December 2026 on top of release 9 (a route narrowed to groups, node protocol 13), which was built and in its check, not merged. Sections 1 to 5 were written before the code and corrected after it; the build log is at the end. Release 10 stays open after it merges: its shapes may be amended in place, pins and all, until the standing install takes it.

## 1. Every shape

Field numbers are the compiled seed's. A store carried forward gives each new field the same number.

| Shape | Asked by | Kind | Field | Type | Default | What plan does in release 10 | Built by |
|---|---|---|---|---|---|---|---|
| `certificates` gains `cluster` | first 2 (decision 1) | `domain` | 6 | enum `dns-challenge`, `none`, `cluster` | `dns-challenge` | refuses `cluster`, R0403 | first 5 |
| kind `sign_in` | first 2 (decisions 4, 6) | new declared kind, root | `person` 1, `code` 2, `made` 3, `ends` 4 | string ≤ 36 (an actor's identity as text, as a grant's `actor`), ≤ 16, ≤ 40 (RFC 3339), ≤ 40; all required | - | refuses every write, P0408 | first 7 |
| `who` gains `members` | first 2 (decision 5) | `route` | 5 | in the enum since release 1 | `members` | refuses it, R0205, as before | first 7 |
| `role` gains `reader` | two-tenants T0 (decision 1) | `grant` | 3 | enum `admin`, `node`, `reader` | required | accepted: `token add --role reader --tenant a` enrols a grant of reader on a | G1 (what it allows) |
| `hostnames` | two-tenants T0 (decision 11) | `tenant` | 5 | list of string ≤ 253 | `[]` | accepted; at most 16, each a DNS name, none twice, else P0104 | G3 |
| `memory` | two-tenants T0 (decision 12) | `tenant` | 6 | quantity, bytes, 0 to 16 TiB | `0` | accepted | G4 |
| `backup` | lose L0 | `volume` | 4 | enum `on`, `off` | `on` | accepted | L1, L2 |
| `backup_every` | lose L0 | `volume` | 5 | quantity, duration, 1 minute to 30 days | `24h` | accepted; under a minute is the type's P0104 | L1 |
| `backup_keep` | lose L0 | `volume` | 6 | int, 1 to 10000 | `14` | accepted | L2, L7 |
| `from_backup` | lose L0 | `volume` | 7 | string ≤ 128 (a backup's identifier, or `newest`) | `""` | refuses any value, P0525 | L6 |
| kind `backup_target` | lose L0 | new declared kind, root | `protocol` 1, `address` 2, `credential` 3, `ca` 4, `continues` 5 | enum `restic-rest`; string ≤ 2048, required; ref to `secret`, required; string ≤ 16384; string ≤ 36 | `restic-rest`, -, -, `""`, `""` | outside the root P0209; not named `default` R0902; not `https://` R0903; one that passes all three P0525 | L1 lifts P0525 |
| kind `volume_backup` (the plan's `backup`) | lose L0 | new decision kind | `volume` 1 (indexed), `newest` 2, `newest_at` 3, `newest_bytes` 4, `listed` 5, `run` 6, `run_at` 7, `failures` 8, `last_error` 9, `due_ms` 10 (wall clock, Unix ms), `made_from` 11, `made_from_at` 12, `made_from_store` 13 | strings and ints | `""`, `0` | no controller declares it writes it, so no row can be written | L1, L6 |
| observations `volume.backup`, `store.backup` | lose L0 | `kinds.Observations` (not in the seed hash) | - | - | - | a declaration may name them | L1 |
| `controller:backups`'s declaration | lose L0 | `kinds.BackupsDeclaration()`, checked against this seed by `debug seed --check`, **not seeded** (section 3) | - | runtime; acts on `volume`, `backup_target`; reads the volume's four fields, the target, `volume_node`, its own `volume_backup` rows and diagnoses; observes the two above; writes `volume_backup`, `diagnosis`; due on `volume_backup.due_ms`, wall clock; diagnoses R0307, R0308, R0901 | - | - | L1 seeds it |
| `controller:sign-in` reads the sign-in key when a gateway has a sign-in host | first 2 | the seed declaration | - | - | - | **not built** (section 3) | first 7 |
| protocol 14: `SignIn.built_in` | first 2 | `nodeproto.SignIn` | - | pointer to `BuiltInSignIn{live: []LiveSignIn}`; absent is mode `provider`, present is `built-in` | absent | nothing fills it | first 6, 7 |
| protocol 14: `LiveSignIn` | first 2 | `nodeproto` | - | `id`, `person` (identities), `person_name`, `ends` | - | - | first 6, 7 |
| protocol 14: `Route.members`; `who` may be `members` | first 2 (decision 5) | `nodeproto.Route` | - | list of persons' identities, omitted when empty | absent | nothing fills it | first 6, 7 |
| protocol 14: `Assignment.tenant` | two-tenants N2 (decision 13) | `nodeproto.Assignment` | - | the tenant path's names below the root, omitted for the root | absent | nothing fills it | N2 |
| protocol 14: `Volume.backup`, `Volume.restore` | lose L0 | `nodeproto.Volume` | - | pointers to `BackupOrder{run, repository, store, key_id, continues}` and `RestoreOrder{run, repository, backup}`; `Repository{address, username, password, ca_pem, key}`, held in memory only | absent | nothing fills them | L1, L3, L5, L6 |
| protocol 14: `Report.backups` | lose L0 | `nodeproto.Report` | - | list of `BackupRun{volume, run, order, state, backup, taken_at, size_bytes, listed, store, error}` | absent | the control plane reads none | L1, L3, L5 |
| the fake node notes any order it is sent in `DIR/orders` | lose L0 | `internal/fakenode` | - | - | - | - | L1 acts on them |
| `Unserved` moves to `internal/derive/signin.go`, unchanged | first 2 | - | - | - | - | - | first 7 |

Where two plans meet: first-fifteen-minutes decision 5 counts a grant "of any role but `node`" as membership, and two-tenants adds `reader`, so a reader on a route's tenant is a member of its `members` routes.

## 2. Codes given out

Next free at release 9 were P0525, R0116 and Q0105. R codes are numbered by their kind's family (R02 route, R03 volume, R07 gateway), so a new one takes its family's next number; R08 is `scheduler.md`'s, so the backup target's family is R09. A0102 to A0105 and P0403 to P0406 are left alone. W0301 is used in a research note, so the warning is W0302. Every R code below is declared on its kind now, with facts, message and help, so the slice that raises it changes no seed.

| Plan | Placeholder | Code | What | Declared on | Raised by |
|---|---|---|---|---|---|
| first-fifteen-minutes | `R02XA` | **R0215** | `certificate: cluster` outside the cluster's own domain | `route` | slice 5 |
| first-fifteen-minutes | `R02XB` | **R0216** | `certificate: shared` under the cluster's own domain | `route` | slice 5 |
| first-fifteen-minutes | `R02XC` | **R0704** | the gateway's address is not on its node (decision 18) | `gateway` | slice 5 |
| first-fifteen-minutes | - | **P0408** | a `sign_in` is written only by `sign-in admit`; admit also refuses a code a live sign-in already holds | Go | this slice |
| first-fifteen-minutes | `Q01XX` | **Q0105** | the 65th live sign-in of one person | Go | slice 7 |
| two-tenants | `P04xx` (G2) | **P0407** | an object refers to a secret another actor wrote | Go | G2 |
| two-tenants | `R02xx` (G3) | **R0217** | a host under a name given to another tenant | `route` | G3 |
| two-tenants | `R02xx` (G3) | **R0218** | a tenant given names routes a host outside them | `route` | G3 |
| two-tenants | `R02xx` (G3) | **R0219** | a tenant's name is not inside one given to its parent | `tenant` | G3 |
| two-tenants | `R02xx` (G3) | **R0220** | a name is given while another tenant's live route sits under it | `tenant` | G3 |
| two-tenants | `Q02xx` (G4) | **Q0201** | the plan passes the tenant's memory quota | Go | G4 |
| two-tenants | `Q02xx` (G4) | **Q0202** | a child's memory quota is more than its parent has left | Go | G4 |
| two-tenants | `A01xx` | none | G1 refuses with A0101 | - | - |
| lose-the-machine | [stale] | **R0307** | no good backup newer than one period | `volume` | L1 |
| lose-the-machine | [other-writer] | **R0308** | the newest backup at the target is another store's | `volume` | L6 |
| lose-the-machine | [made] | **R0309** | `from_backup` on a volume a node has already made | `volume` | L6 |
| lose-the-machine | [store-stale] | **R0901** | the store's own backup is older than its hour | `backup_target` | L1 |
| lose-the-machine | (L0.3) | **R0902** | one backup target, named `default` | `backup_target` | this slice |
| lose-the-machine | (L0.3) | **R0903** | the target's address is not https | `backup_target` | this slice |
| lose-the-machine | (L2.4) | **R0904** | the target is deleted while volumes are backed up to it | `backup_target` | L2 |
| lose-the-machine | [no-backup] | **W0302** | a volume with no target is on one disk only | Go | L2 |
| all three | - | **P0525** | a value declared and not built in this release | Go | this slice |

L0 asks for four diagnoses (R0307, R0308, R0901, and R0309, a refusal declared like one), one warning (W0302) and three refusals (P0209 reused, R0902, R0903; a period under a minute is the type's P0104). Each plan's "Numbers given out" paragraph now lists its codes.

## 3. A release 9 store under release 10: carried forward

A finalize entry carries a new kind, a new field with a default, a widened enum and a new diagnosis. It does not carry a controller declaration: a changed one, or a seed controller the store has none for, refuses the store (P0522). Two of the plans' shapes are declarations: `controller:backups` (new) and `controller:sign-in` reading the sign-in key for a gateway. Neither can be built without its controller's function in `internal/controllers`, which this slice does not hold: a seeded runtime controller with no function stops the server at start, and `reconcileSignIn` reads every non-route object it is sent as an identity provider. So both move to the slices that build their controllers (L1 and first-fifteen-minutes slice 7), and **release 10 carries a release 9 store, and a release 8 store, forward in one finalize entry**. The release that seeds those two refuses older stores. Decision 20 counts three declarations; the plans name only these two.

**Recommended (new: for the owner to overturn).** Do not raise the standing install to release 10 for its own sake: it serves nothing new (code). Before the release that seeds the two declarations, decide whether a finalize entry may write a new controller's declaration and rewrite a changed one, so that adding a controller stops costing every standing install a fresh store (design).

## 4. A protocol 13 agent

It holds a session at 13, as before, and versions 10 to 12 are still spoken. Every new field is a pointer or a list left out when empty. Release 10 as declared filled none; since two tenants' slice N2 the tenant path is filled, for a session at 14 and above only, so a session below 14 is still sent what release 9 sent it. The slice that fills one gates it in `internal/session` beside `GroupsSince` (`BuiltInSince`, `TenantSince`, `BackupSince`, all 14). If a 13 agent were sent each new field anyway:

- `built_in`: ignored, so the sign-in host sends browsers nowhere. This fails closed, but by accident.
- A `members` route: not served, so it fails closed.
- `tenant`: ignored. The cgroup layout stays as it is. This is harmless, so it may be sent.
- A backup order: ignored, so no backup is taken. L1's R0307 opens.
- A restore order: ignored, and the agent **makes an empty volume**. L6 must withhold the volume and its instances from a session below 14, not just the order.

## 5. The three shapes trusted least

1. **The restore and the run report.** L5 wants a volume reported "made from" a backup; here that is a `BackupRun` with `order: restore` beside the volume's report, not a field of `VolumeReport`, so a volume can read as made without it.
2. **`sign_in` has no gateway.** A code is derived under one gateway's key, so slice 7 may need `gateway` on the sign-in, to send it only to that gateway's node.
3. **`backup_target` refused while valid (P0525),** so no target can be declared before L1. A target accepted and silent was the other choice; the refusal is one branch in `admission/shapes10.go`.

## Build log: release 10's shapes

### What was built

- **The seed** (`internal/kinds/seed.go`):
  - `domain.certificates` and `grant.role` widened;
  - `tenant` gains `hostnames` and `memory`; `volume` gains `backup`, `backup_every`, `backup_keep` and `from_backup`;
  - three kinds appended: `sign_in`, `backup_target` and `volume_backup`;
  - the diagnoses: R0215 to R0218 on `route`, R0219 and R0220 on `tenant` (its first), R0307 to R0309 on `volume`, R0704 on `gateway`, and R0901 to R0904 on `backup_target`, each with facts, message and help.
- **Reads** (`internal/kinds/reads.go`): `sign_in` and `backup_target` are the release's as a whole, as `actor` and `grant` are, so no person changes their kinds. The volume's four fields, the target's address and the tenant's hostnames are declared reads.
- **The declaration written ahead** (`internal/kinds/controllers.go`): `BackupsDeclaration()`. `CheckSeedDeclarations` checks it against this seed (names, paths, the read list) beside the nine seeded ones. `volume.backup` and `store.backup` join `Observations`.
- **Release 10 and its pin** (`internal/release/release.go`, `internal/kinds/release.go`).
- **Node protocol 14** (`internal/nodeproto`): the six fields and their five types; `ProtocolMax` 14 and `Pinned[14]`; `BuiltInSince`, `TenantSince` and `BackupSince`.
- **Plan's refusals** (`internal/admission/shapes10.go`, new; called from the first line of `checkControllers` in `internal/admission/controllers.go`):
  - R0403 for `certificates: cluster`;
  - P0408 for any write of a `sign_in`;
  - P0525 for `from_backup`;
  - P0209, R0902, R0903 and then P0525 for a backup target;
  - P0104 for a tenant's names.

  The later slices' Go codes are named there as constants.
- **The fake node** (`internal/fakenode/shapes10.go`): notes each backup or restore order it is sent in `DIR/orders`. It decodes every field this binary knows, whatever version its session speaks, so the file's absence shows that no order was sent.
- **`Unserved`** moved from `internal/derive/routes.go` to `internal/derive/signin.go`, unchanged.
- **Scripts:**
  - `scripts/release-10-shapes.sh`, new;
  - `scripts/stage1.sh` counts 25 seed kinds;
  - `scripts/groups.sh` names this tree's release, not 9, in its release 8 step.

### Differences from the plan, and why

- **The store is carried forward, not refused.** 2.2 and L0.1 said refused. Section 3 says why.
- **Two declarations are not built.** `controller:backups` is written and checked, not seeded. The sign-in declaration's change is left to slice 7. Section 3 says why.
- **The decision kind is `volume_backup`, not `backup`.** `examples/typed-refs` declares a kind `backup` in a tenant, and a seed kind whose name a tenant holds refuses that store at the raise. The standing install's store was not read for one.
- **The fake node speaks 14,** with versions 10 to 13 still spoken. The plan said 13, which is one version behind since release 9 took 13.
- **The mode is a pointer, not a string.** `built_in` present means `built-in` and absent means `provider`, so a version 13 frame is byte for byte release 9's.
- **The proof is lighter than the three plans' lists,** at the owner's word of 12 December ("dont over test, we are going to rewrite this anyways"). It covers:
  - the pins;
  - a release 9 store;
  - every refusal;
  - one fake node at 13;
  - `stage1.sh` and `groups.sh` fake.

  The other scripts were not run here; the gate runs them.

### Shortcuts

- **The hook is outside this slice's files.** `checkShapes10` is called from one added line in `internal/admission/controllers.go`, in a package another builder holds. Every other place to call it is in `evaluate.go`, which is the authorization builder's.
- **Plan prints nothing for what is accepted and inert.** A tenant's names and memory, and a volume's backup fields, show in `get`, and nothing says that nothing reads them yet. Plan's lines go through `evaluate.go`.
- **The session's version is not printed** by the server, the fake node or `node`. That a fake node offering 10 to 13 speaks at most 13 rests on its hello.
- **`stage1.sh` and `groups.sh` were edited** for release 10: a kind count and a release number. Both are passing checks. Each changed only where release 10 changes what it reads, as release 8 did.

### Pins

- Release 10's seed: `sha256:53280be29448d421cf770f5d3a6ca0809bddc671fba73009b45cd513ae618cf5`.
- Node protocol 14's schema: `sha256:6bba94f7c0bf0003d6877cad522bb487ffc1a509331b886cd459e59c45f508aa`.
- Unmoved, as checked by step 1:

  | Pin | Value |
  |---|---|
  | release 8 | `sha256:76eb7574…ac299d22` |
  | release 9 | `sha256:fa29b3f3…c0b7ef6` |
  | protocol 10 | `sha256:7fa0c5f3…8779ae28` |
  | protocol 11 | `sha256:a9a7ea71…fe58150679` |
  | protocol 12 | `sha256:c565300c…f79ff26b` |
  | protocol 13 | `sha256:3094d3c3…35ef6fa7e6` |

### Results

`scripts/release-10-shapes.sh`, with the binary built by the script and release 9 built from this repository's history, on a laptop:

```text
PASS pins: release 10's seed and protocol 14's schema are their pins; the release 8 and 9 seeds and protocol versions 10, 11, 12 and 13 are what they were
PASS 2.1 a release 10 server starts on a fresh store and its seed is the pin (cluster version 10, sha256:53280be2…ae618cf5)
PASS 2.2 T0.1 L0.1 a release 9 store is carried forward by release 10 in one finalize entry (tenant +2 fields, volume +4, grant's role and domain's certificates widened, three new kinds, the new diagnoses; cluster version 10, no failed entry, volume data keeps its identity and reads backup on); release 9 then refuses the raised store by name and writes nothing (the plans expected a refusal: plans/release-10-shapes.md, section 3)
PASS 2.3 L0.3 declared and not built, each refused at plan and by apply by name, the index staying 9: domain certificates cluster (R0403), route who members (R0205), a person's sign_in (P0408), volume from_backup (P0525), a backup_target outside the root (P0209), a second one (R0902), one not https (R0903), one that passes every check (P0525), a volume backed up every 30 s (P0104), and a tenant's names: 17 of them, not a DNS name, twice (P0104)
PASS T0.2 a tenant is declared with hostnames and memory, and get shows both (hostnames ["a.example.com","apps.a.example.com"], memory 2147483648)
PASS L0.2 a volume put with nothing set reads backup on, every 24h (86400000 ms), keep 14, and nothing more had to be written (its changeset: class and size)
PASS T0.3 token add --role reader --tenant a is enrolled: the store holds a grant of reader on a (…)
PASS 2.4 L0.4 a fake node held to version 13 holds a session against release 10 and is sent nothing version 14 adds: no instance's tenant, no backup or restore order (the pins of versions 10 to 13 are unmoved, step 1)
PASS 2.5 T0.4 scripts/stage1.sh and the fake node steps of scripts/groups.sh pass on release 10 (the gate runs the rest)
PASS all steps
```

The raise's plan gives each new field the compiled seed's number (tenant 5 and 6, volume 4 to 7) and adds 16 schema objects. A release 8 store is carried forward the same way, in `groups.sh`'s release 8 step. `scripts/precheck.sh scripts/release-10-shapes.sh` printed PRECHECK PASS; `gofmt -l cmd internal` printed nothing.

**The break.** The R0903 refusal was turned off in `admission/shapes10.go` (`!httpsAddress(addr) && false`). The script then failed at step 4: `plan of a backup_target whose address is not https lacks "error[R0903] default.address:"`. The plan fell through to P0525, the next check. The file was restored and the script passed.

**Not run here:** the fake node offering 10 to 12 or 14 (the pins of 10 to 13 are checked in step 1), a release 8 store in this script, every other script, a real node.

### Limits

- Nothing new is served. A tenant can be given names and a memory quota that nothing checks (two-tenants decision 15, kept). A volume reads `backup: on` while nothing backs it up; L2's W0302 is the warning for that, and it is not built.
- A protocol 13 agent would make an empty volume under a restore order. Nothing sends one; L6 must withhold the volume from a session below 14.
- A diagnosis's facts are fixed once a store holds one (P0514). None is opened yet, so a slice that needs other facts changes them in place while release 10 is open.

### Assumptions, each new: for the owner to overturn

1. Release 10 carries stores forward; the two controller declarations wait for the slices that build their controllers (code).
2. Whether a finalize entry may write controller declarations is worth deciding before the standing install's next raise (design).
3. The decision kind is `volume_backup` (code).
4. A valid backup target is refused (P0525) until L1, so none is accepted and left silent (design).
5. A reader is a member of a `members` route (design: where two plans meet).
6. A gateway's sign-in mode is the presence of `built_in`, not a string (code).
7. A tenant's names are checked for form now (at most 16, DNS names, none twice) and the rest at G3 (code).
8. `Assignment.tenant` may be sent to an older agent, which ignores it; the other new fields may not (design).
9. The volume's run report is a list beside the volumes, not a field of each volume's report (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0028: "Protocol version 14 adds a gateway's built-in sign-in, a route's members, an instance's tenant path, a volume's backup and restore orders, and the node's backup runs. Each is left out when empty. Versions 10 to 13 are still spoken, and a field an older agent would act on wrongly is not sent to it."
- ADR 0020: "Release 10 brings a release 9 or release 8 store forward in one finalize entry. The release that seeds `controller:backups` refuses an older store (P0522), since a release does not carry a controller's declaration."
- ADR 0017: "R0215 to R0220, R0307 to R0309, R0704 and R0901 to R0904 are declared in release 10 and raised by later slices. P0525 refuses a value that a release declares and does not build."
- CONTEXT.md:
  - **Backup target**: where the cluster sends volumes' backups. A cluster has one, named default, in the root tenant. Avoid: backup location, and repository (the restic word for what is at the target).
  - **Sign-in** (the object): a person's admitted browser at a gateway with no identity provider. It ends at its end time.
  - **Declared, not built**: a value a release's seed holds and plan refuses, with P0525 or the kind's own code.

### Invariants

- Every shape release 10 declares and does not build is refused at plan by name. Nothing half-built is applied.
- Release 10 as declared filled no field of protocol 14, so every session was sent what release 9 sent it. Since two tenants' slice N2 it fills the tenant path for a session at 14 and above, and a session below 14 is still sent what release 9 sent it.
- A release 9 store and a release 8 store are each carried forward in one finalize entry. Release 9 then refuses the raised store (P0506) and writes nothing.
- `BackupsDeclaration` is checked against the seed on every `debug seed --check`, so its names cannot drift before L1 seeds it.

### The feature-table sentence

Release 10 (node protocol 14) declares the shapes of three plans and refuses at plan each one it does not build: a cluster's own certificates, a built-in sign-in, a reader role, a tenant's names and memory quota, and volume backups to one target. It carries a release 9 store forward in one finalize entry.

# Carry forward: a standing check that a release opens the store the one before made

A change to the seed went to an independent check that mostly proved one thing again by hand:
that a store made by the release before reads back the same under the new one, or is refused
cleanly by name. `scripts/carry-forward.sh` makes that a script, general over releases. Scope
cut by the owner ("dont over test, we are going to rewrite this anyways"): the simple version.

## Build log: the script

**Built.** `scripts/carry-forward.sh [--from COMMIT] [--expect carried|refused]`. It builds the
binary of an earlier commit (git archive into a temporary folder) and the tree's; with the old
one and a fake node it makes a store: tenants a and b under the root, a write budget, a secret
with two versions, a domain and a gateway, a pinned volume, a service with a secret and a mount,
one that calls it, a job that exits 0, a workload with declared files, a held workload, a public
route, a second changeset to the service, a workload made and deleted, a token with a grant on
a. A piece the old release refuses at plan is said and skipped (release 7 has no files). It stops
the server, keeps the fake node running, starts the tree's binary on the store, and reports:

- CARRIED: one finalize entry; the store entries before it unchanged, byte for byte (`log read`,
  the raft term taken out); every object, secret description, decision and history read through
  the API as of the old store's last index is the same JSON; every declared object and secret
  read now is the same but for the fields the new release added, each printed with its value;
  the instance list is the same; the fake node stayed up; the old binary refuses the carried
  store (P0506) and writes no store entry.
- REFUSED: the codes and words; the store entries unchanged, byte for byte; no finalize entry.

`--expect` makes the other outcome a failure. Exit 0 when the outcome's checks hold.

**Files.** `scripts/carry-forward.sh`, this file. No Go change.

**How the earlier commit is found.** The commits on `main` (CARRY_BASE) that changed
`internal/release/release.go`, newest first; the first naming a release below the tree's marks
where the lower release ended, and the parent of the next newer change is the newest commit of
that release (or `main` itself when `main` is still below the tree). Today: 9c57f46, release 7.
`--from` overrides it. When the commit names the tree's own release the script prints `SAME:`
and exits 0, since the seed pin holds a release's seed fixed. Prebuilt binaries: `OLD_BIN`,
`OLD_RELEASE`, `NEW_BIN`, `NEW_RELEASE`.

**"The same but for added fields", precisely.** Each read is the API's JSON (`/v1/objects`,
`/v1/secret/show`, `/v1/decisions`, `/v1/history`), keyed by tenant, kind and name. Two reads are
the same when they are equal after taking out of the new one: a field whose identity the old
object did not have, a key inside a record the old record did not have, and `kind_rev` and
`describes` (the kind revision an object reads as). Every such field is printed with the values
it read. An as-of read renders an object at its old kind revision, so the added field shows
only in the read made now; that one is held to declared kinds and secrets, because runtime kinds
(node sessions, instances' reports) move on after a restart.

**Results.**

- `scripts/carry-forward.sh --expect refused` (8 over 7, about 17 s):
  `REFUSED: release 8 on a store of release 7`; `PASS refused by name: error[P0512]`;
  `PASS the store's entries are unchanged, byte for byte (32 entries)`; `PASS no finalize entry`;
  `PASS carry-forward: REFUSED, release 8 on a store of release 7, in 17 s`.
- `scripts/carry-forward.sh --expect carried`: the same run, `FAIL the outcome is REFUSED,
  --expect carried`, exit 1.
- `scripts/carry-forward.sh --from HEAD` on main as it is: `SAME: commit aec3aea58f1a and this
  tree are both release 8 ...; nothing run`, exit 0.
- The CARRIED path, with an overlay build of this tree as release 9 with one added workload field
  (`note`, default ""), never in the tree: `OLD_BIN=<release 8> OLD_RELEASE=8 NEW_BIN=<overlay>
  NEW_RELEASE=9 scripts/carry-forward.sh`: the plan printed, eight PASS lines,
  `ADDED workload field note (id 38) = ""`, `PASS carry-forward: CARRIED ..., in 13 s`. With the
  default "x", the line reads `= "x"` and the run passes: an added field is printed, not judged.
- `scripts/precheck.sh scripts/carry-forward.sh`: `PRECHECK PASS`.

**Found on the way.** The first comparison of an as-of read failed on the kind object's history
because the index compare mixed "G.I" with "I"; fixed in the script. The refusal's words were
first taken from the old server's output too (R0113, R0401); now only from the new server's.

**Limits.**

- Not covered: a finalize interrupted by kills, two starts at once, a pending changeset awaiting
  approval, every kind the old release knows (a handful from the examples).
- It cannot see a change that alters behaviour and not reads: a controller's declaration or code
  that decides differently later on the same objects. Catching that needs the decisions of a
  carried store compared with those of the old release over a run after the raise.
- An added field with a meaningful default (one that changes what old objects do) is printed and
  passes; a person reads the ADDED lines.

## Build log: controller declarations

Built on `382d8f2`, release 10, node protocol 14. One builder, in its own worktree, on the laptop with fake nodes; nothing committed. No seed, declaration, kind, release or protocol change and no diagnosis code allocated: `debug seed --check` prints `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20` and `debug protocol --check` prints `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`, the pins as they were. This is option A of ADR 0020's open question "Whether a finalize entry may carry controller declarations", with one member: the finalize runs at start, before any controller runs, so no controller of the new release ever decides under an old declaration.

### What was built

- `internal/kinds/release_declarations.go` (new). `PlanDeclarations(stored)` compares each live stored declaration with this release's seed, field by field on the JSON of its fields, and gives one step per controller that differs, in seed order. A step either adds the declaration, or changes it, naming the fields that differ. After those, by name, comes one step for each stored declaration the seed no longer has, which retires it. Each step also lists the kinds the stored declaration writes and the new one does not. Its plan lines are:
  - `+ controller backups: declared (runs runtime; acts on volume, backup_target; writes volume_backup, diagnosis)`.
  - `~ controller sign-in: its declaration changes in acts_on, due, reads`, then one line for each field, giving what is taken out and what is put in.
  - `- controller NAME: retired, since this release no longer seeds it`.
- `internal/admission/declarations.go`. `declarationsRefusal` becomes `planDeclarations`. On a store an older release made, its steps go into the plan and into the finalize entry. Three cases are still refused with P0522, before the entry is built (below).
- `internal/admission/release.go`.
  - `ReadPlan` reads the controller kind as stored and the controllers' actors. It asks `planDeclarations` last, with the root tenant's kinds as they will be after the entry.
  - `entry()` appends `declarationRows`, each in the controller kind's revision after the entry and written by the release's actor:
    - an insert for a declaration the store does not hold;
    - for a declaration that changed, an update of only the fields that differ, with their old values;
    - for one the release no longer seeds, a retire and a tombstone.
  - The entry is checked by `store.CheckEntry` with the controller kind among the known revisions, so the applier's checks see the declaration rows before anything is written. It is one entry in one transaction, as before.
  - The plan prints the declaration lines after the actors.
- `cmd/nextgen/server.go`: no change. The store-open path already prints the plan and writes the one entry.
- Two comments said that a new declaration refuses older stores: release 10's pin comment in `internal/kinds/release.go`, and controller:backups' comment in `internal/kinds/controllers.go`. They now say the finalize entry writes it. Only the comments changed.
- `scripts/carry-forward.sh`: the CARRIED checks are F.1 to F.7.
  - **F.1** One finalize entry. The entries before it are unchanged, byte for byte. Cluster version, and no failed entry.
  - **F.2** The as-of and the read-now comparisons as before. The read-now one leaves out the controller kind, whose objects F.3 holds to a fresh store's.
  - **F.3** A fresh store of the new release is started beside the carried one. On both:
    - `controllers` is compared, with each declaration's revision line taken out;
    - `controllers --order` is compared as it is;
    - each controller's declaration fields are compared from both stores' dumps (`decls.py`).
  - **F.4** Runs when the new release has controller:sign-in, controller:backups and the kind `backup_target`. It takes these steps:
    1. A gateway with a sign-in host is put, and controller:sign-in makes `root/sign-in-key`.
    2. A backup target and its secret are put, and controller:backups decides to order a run of the volume release 9 made.
    3. Release 9's fake node is swapped for this tree's on the same directory, and the order reaches its orders file. Release 9's node speaks protocol 13, and backup orders go only to protocol 14.
    4. `status` reads `undeclared_reads` 0.
  - **F.5** The fake node's running instances keep their identities, generations and start times. This holds through the raise and through the swap of the node.
  - **F.6** The old release refuses the carried store (P0506) and writes nothing.
  - **F.7** A second store made under the old release, in which a person added a field to a root kind that the new release also adds, with another type. The new release refuses it by name, the entries are unchanged, there is no finalize entry, and the old release still opens it.
  - The CARRIED path needs `--secret-key` per store, because two stores now run.
- `scripts/release-10-shapes.sh` step 3: a release 9 store and a release 8 store, each made with tenant `a` and volume `data`, are carried. For each it checks:
  - the plan's lines;
  - one finalize entry, cluster version 10, no failed entry;
  - the volume keeps its identity and reads `backup` on;
  - sign-in's declaration acts on `gateway` and `sign_in`;
  - 10 controllers with backups among them, and no undeclared read;
  - the older release then refuses the raised store (P0506) and writes nothing.

  PASS 2.2 says this.
- `scripts/groups.sh` step R8: the release 8 store with a signed-in route is now carried. The plan names `+ groups`, sign-in's change and backups' declaration. The steps after R8 run on the carried store. `GROUPS_NO_R8` and `R8_REF` are kept.

### What is still refused (P0522), before any entry, with nothing written

1. **The store is at this release's version.** Another build of the release made it, and a finalize entry only raises the cluster version. The words are as before, for example `this store was made by another build of release 10: the stored declarations of 1 controllers differ from this build's (P0522): diagnoses; start it with the build that made it, or start this build on a new directory`, and per controller `error[P0522] controller diagnoses: its stored declaration differs from this release's in diagnoses`. A declaration this build does not seed now has its own line: `the store holds a declaration for it, and this build does not seed it`.
2. **A retired or narrowed controller wrote rows the release would strand.** This is a controller the release retires, or one whose new declaration no longer writes a kind, that made a decision in the store writing a row of that kind. Such rows would be left with no controller that may change or end them, and no fresh store holds that. The line names the controller, the kind and the decision's index.
3. **This release's declarations do not check against the store.** They are checked (`kinds.CheckDeclarations`) against the root tenant's kinds as they will be after the entry. The controllers make the same check at their start and would stop there. There is one line for each finding, with its code.

Cases 2 and 3 end in one sentence: `release 10 does not bring this store forward from cluster version N: the stored declarations of K controllers differ from this release's (P0522): NAMES. A release brings a declaration forward only when the store holds nothing that depends on the one it replaces, and here WHY; nothing is written: start the store with the release that made it, or start this release on a new directory`.

P0522 is still asked last, so a store refused for another reason is refused for that one: a release 5 store still gets P0512 alone (stage3.sh sub-step 14).

**Release 8 to 10 is taken directly**, not only through 9. The step compares what is stored with this release's declarations, whichever release wrote them. The kind steps already compose in the same way (decision 6 (b), in `internal/admission/release.go`). release-10-shapes.sh step 3 and groups.sh R8 show it.

**A real release 9 or 8 store cannot reach P0522 under release 10.** Release 10 retires no controller and drops no written kind, so case 2 cannot arise. The kinds release 10's declarations add (`sign_in`, `backup_target`, `volume_backup`) cannot be declared by a person under 9, because a name with an underscore is refused (P0106). A person's field on a root kind that release 10 also adds is refused first by the kind steps (P0508). So F.7 shows that refusal: a store the release cannot bring forward is refused by name with nothing written. It is not a P0522 case. The same-release P0522 case is stage3.sh sub-step 15, run below.

### Results

From `experiments/first-build`:

- `scripts/carry-forward.sh --expect carried` builds the earlier commit and this tree itself: `the earlier commit: ad90aba Release 9 and node protocol version 13 ...`. The plan names `~ controller sign-in: its declaration changes in acts_on, due, reads`, then its three field lines and `+ controller backups: declared (runs runtime; acts on volume, backup_target; writes volume_backup, diagnosis)`, then `finalize written at index 1.38: cluster version 10`. Its PASS lines:
  - `PASS F.1 one finalize entry in the log`
  - `PASS F.1 the 34 store entries before it are unchanged, byte for byte`
  - `PASS F.1 cluster version 10 (got 10)`
  - `PASS F.1 no failed entry (got 0)`
  - `PASS F.2 every object, secret description, decision and history read as of index 36 is the same as under release 9 but for added fields (compared 216 differing 0)`
  - `PASS F.2 every declared object and secret description read now is the same as under release 9 but for the added fields above, the controllers' declarations aside (F.3) (compared 33 differing 0)`
  - `PASS F.5 the instances in a are the same after the raise, none started again (4 lines)`
  - `PASS F.5 the fake node's running instances keep their identities, generations and start times through the raise (3: api/0 filed/0 web/0 )`
  - `PASS F.5 the fake node of release 9 stayed up and reconnected`
  - `PASS F.3 controllers --order is a fresh release 10 store's (10: certificates records secrets sessions instances backups diagnoses sign-in outcomes retirement )`
  - `PASS F.3 controllers prints what it prints on a fresh release 10 store, each declaration's revision aside (107 lines)`
  - `PASS F.3 each controller's declaration holds the same fields, byte for byte, as on a fresh release 10 store (compared 10 differing 0)`
  - `PASS F.4 controller:sign-in acts on gateway si's sign-in host: it makes the sign-in key root/sign-in-key within 10 s`
  - `PASS F.4 controller:backups orders a run of volume a/data, which release 9 made, within 10 s of the target`
  - `PASS F.4 the fake node of release 10, on the same directory, is sent that order`
  - `PASS F.5 the fake node of release 10 adopts the same instances, with the same identities, generations and start times`
  - `PASS F.4 no controller read anything its declaration does not name (undeclared_reads 0)`
  - `PASS F.5 the instances in a are still the same, none started again`
  - `PASS F.6 release 9 refuses the carried store: nextgen server: this store is at cluster version 10, above release 9: a release does not open a store that a newer release brought forward (P0506); start it with release 10 or later`
  - `PASS F.6 and writes no store entry to it`
  - `PASS F.7 release 10 refuses a store whose kind volume holds a person's field backup, by name: error[P0508]`. The plan line is `error[P0508] ~ backup (field 4): its type changes from string to enum`.
  - `PASS F.7 and writes nothing: its 5 store entries are unchanged, byte for byte, and no finalize entry is written`
  - `PASS F.7 release 9 still opens it`
  - `PASS carry-forward: CARRIED, release 10 on a store of release 9, in 22 s`
- `NEXTGEN=<this tree> NEXTGEN_R9=<ad90aba> NEXTGEN_R8=<f20e0f5> SHAPES_SCRIPTS=0 scripts/release-10-shapes.sh`: `PASS all steps`. Among them:
  - `PASS pins: release 10's seed and protocol 14's schema are their pins; the release 8 and 9 seeds and protocol versions 10, 11, 12 and 13 are what they were`
  - `PASS 2.2 T0.1 L0.1 release 10 carries a release 9 store and a release 8 store forward, each in one finalize entry that writes the kinds and the controllers' declarations together (sign-in's changed, backups' added; cluster version 10, no failed entry, volume data keeps its identity and reads backup on, 10 controllers run with no undeclared read); the older release then refuses the raised store by name (P0506) and writes nothing`
- `NEXTGEN=<this tree> NEXTGEN_R8=<f20e0f5> scripts/groups.sh fake`: `PASS the fake node steps`. R8 prints `PASS release 8 store: release 10 carries it forward in one finalize entry that adds route.groups with its default [] and writes the sign-in controller's changed declaration and controller:backups' new one; cluster version 10, no failed entry; route old, signed-in, reads groups []; the steps below run on it`.
- `STEPS=1 NEXTGEN=<this tree> scripts/stage3.sh`: `PASS`.
  - Sub-step 15, a store made by another build of release 10 whose diagnoses declaration differs, is refused with the words as they were: `error[P0522] controller diagnoses: its stored declaration differs from this release's in diagnoses`.
  - Sub-step 14, a release 5 store, still gets P0512 alone.
- `scripts/precheck.sh scripts/carry-forward.sh`, with NEXTGEN unset: `carry-forward passed in 21 s`, `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal`: nothing.

### Break

**The main break: the declarations left out of the finalize entry.** `declarationRows` is not called in `entry()`. The break was built into a separate binary with `go build -overlay`, and the tree was not touched. `carry-forward.sh --expect carried` from release 9 then fails:
- `FAIL the outcome is REFUSED, --expect carried` / `it said: nextgen server: the store holds no declaration for controller backups`.
- The release wrote its finalize entry, with cluster version 10, and then died at the controllers' load. This is the old death P0522 was made for.
- The store is now stranded:
  - The right build refuses it: `this store was made by another build of release 10: the stored declarations of 2 controllers differ from this build's (P0522): sign-in, backups`.
  - Release 9 refuses it too (P0506).

The passing runs above are of the code as restored.

**Each new sub-step, broken once:**
- **A changed declaration left out of the entry** (only the change rows skipped, in an overlay binary). F.1, F.2, F.5, F.6 and F.7 pass, and these fail:
  - `FAIL F.3 controllers prints what it prints on a fresh release 10 store, ...` (sign-in's acts on, reads and waits lines differ);
  - `FAIL F.3 each controller's declaration holds the same fields, ... (compared 10 differing 1)` (`DIFFERS sign-in`);
  - `FAIL F.4 controller:sign-in acts on gateway si's sign-in host: it makes the sign-in key root/sign-in-key within 10 s`.

  F.3's `--order` check still passes: a changed declaration that adds no write edge does not move the order.
- **Three breaks in a scratch copy of the script, run against the restored binary:**
  - No backup target put: both of F.4's backup checks fail.
  - This tree's fake node started on another directory: `FAIL F.5 the fake node of release 10 adopts the same instances ...`.
  - F.7's person's field given a name release 10 does not add, so release 10 carries the store: F.7's four checks fail, starting `FAIL F.7 release 10 serves a store whose kind volume holds a person's field backup`.
- F.1, F.2 and F.6 are the script's earlier CARRIED checks, renamed. Only F.2's read-now comparison changed, by leaving out the controller kind. They were not broken again.

### Differs from the brief

- **The comparison and the rows live in `internal/admission`** (`release.go` and `declarations.go`, by leave), where P0522's check already was. The comparison and the plan lines are in `internal/kinds`. `internal/release` and `cmd/nextgen/server.go` are unchanged.
- **F.3 takes out each declaration's revision line from `controllers`.** A carried declaration's revision is the finalize entry's, a fresh one's is the bootstrap's. `controllers --order` and each declaration's fields are compared byte for byte.
- **F.4 swaps the fake node.** Release 9's fake node speaks protocol 13 and is never sent a backup order, so this tree's fake node takes over its directory. F.5 checks that the swap keeps the instances.
- **F.7 is a P0508 refusal, not P0522**, since no real release 9 store reaches P0522 under release 10 (above). The same-release P0522 case is stage3.sh's sub-step 15.

### Shortcuts

- Case 2 asks whether the controller ever made a decision writing that kind (one `Decisions` read with a limit of 1), not whether such a row is live. A row since ended still refuses. This is cautious.
- In cases 2 and 3 the sentence keeps the old form "the stored declarations of K controllers differ", even where what fails is the store's kinds. It also keeps "1 controllers".

### Not verified

- **Cases 2 and 3, and the retire rows.** No real release 8 or 9 store reaches them, and no overlay was built to make one. They are read, not run.
- **A finalize killed part way** now that it carries declaration rows. It is one transaction, as before; not killed here.
- **`carry-forward.sh` from release 8.** Release 8 to 10 is shown only on the small stores of release-10-shapes.sh step 3 and groups.sh R8.
- **Other script steps:**
  - release-10-shapes.sh step 7 (SHAPES_SCRIPTS=0). Its two scripts were run apart: stage1.sh by the pre-check, groups.sh fake as above.
  - groups.sh's node steps.
  - stage3.sh steps R, 2, 3 and 4.
  - The gate.
- **The independent check** that the brief gives this slice after merge.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** Release 10 takes a release 8 store directly, not only through release 9. The declaration step compares with whatever is stored, as the kind steps compose.
2. **New: for the owner to overturn (design).** What is not brought forward is the three cases above. Case 2 is the new rule: a declaration is brought forward only when no stored row depends on a write the new declaration drops.
3. **New: for the owner to overturn (code).** A retired controller's declaration is retired and tombstoned in the entry. Its actor stays live, since its decisions name it.
4. **New: for the owner to overturn (code).** A changed declaration is an update of the stored object, so it keeps its identity, and only the fields that differ are set, with their old values. It uses the controller kind's revision after the entry.
5. **New: for the owner to overturn (code).** Case 3 is checked at plan time, against the kinds after the entry, rather than left to the controllers' start, where it would come after the entry is written.
6. **New: for the owner to overturn (code).** A declaration of this release that fails the controller kind's own validation fails the entry. It is refused as a defect of the release (P0517), not with P0522.
7. **New: for the owner to overturn (code).** In the same-release case (1), a declaration this build does not seed now refuses the store with its own line. Before, it was not compared, and the controllers' load died on it after start.
8. **New: for the owner to overturn (code).** carry-forward.sh: F.3 takes out the revision line, F.4 swaps the node, and F.7 uses P0508.
9. **New: for the owner to overturn (code).** The comments on release 10's pin (`internal/kinds/release.go`) and on controller:backups (`internal/kinds/controllers.go`) are corrected. Both files are otherwise unchanged.

### For the ADRs and `CONTEXT.md`

- **ADR 0020, the first-build bullet.** In place of "Two controller declarations ... refuses an older store (P0522). Whether a finalize entry may write ... is open (below).":

  "The finalize entry also writes the controllers' declarations: this release's for each seeded controller whose stored declaration differs or is missing, as an update of the fields that differ or an insert, and a retire and tombstone for one the release no longer seeds. The plan names each controller and what changes, and the entry is still one, so after it every kind and declaration of the release is stored, or nothing is. Release 10 brings a release 9 or release 8 store forward this way, with the sign-in controller's changed declaration and `controller:backups`' new one. A release still refuses the store before any entry (P0522) when another build of the same release made it, when a controller it retires or narrows wrote rows no controller of the release could then change or end, or when its declarations do not check against the store's kinds."

  The open question "Whether a finalize entry may carry controller declarations" is answered with option A. Its cost, decisions changing at the finalize about objects decided under the old declaration, does not arise with one member, because the finalize runs at start before any controller.
- **ADR 0030, first-build limits.** In place of "A release whose controller declarations differ from the store's refuses the store at start, before any entry (P0522): the first build does not bring a declaration forward.":

  "A release brings its controllers' declarations forward in its finalize entry; it refuses the store (P0522) only in the three cases ADR 0020 names."
- `CONTEXT.md`: no new term.

### Invariants the steps prove

1. **One entry.** After a raise, every kind and declaration of the release is stored, or nothing is. Shown by F.1 and by the break: without the declaration rows, the entry is written and the release dies.
2. **A carried store's controllers run on a fresh store's declarations,** byte for byte and in the same order (F.3), and they act on the carried store (F.4).
3. **A raise starts no instance again** (F.5).
4. **The older release refuses the raised store and writes nothing** (F.6).
5. **A store the release cannot bring forward is left unchanged,** and the release that made it opens it (F.7; for P0522, stage3.sh sub-step 15).

### The feature-table sentence

"A release brings the controllers' declarations forward in its one finalize entry with the kinds: release 10 opens a release 8 or 9 store with the sign-in controller's changed declaration and controller:backups' new one, and its controllers run as on a fresh store; a store it cannot bring forward is refused by name with nothing written."

## Build log: release-plan

Built on `6f49871`, release 10, node protocol 14. One builder, in its own worktree, on the laptop with fake nodes; nothing committed. No seed, kind, release or protocol change and no diagnosis code: `debug seed --check` prints `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20` and `debug protocol --check` prints `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`, the pins as they were.

Why: an install that holds real data at release 9 is to be raised to release 10 with its store kept. Until now the only way to learn whether release 10 carries a store, and what its one finalize entry would write, was to start the server on it. That writes the entry, or refuses and leaves the service down under the new binary.

### What was built

- `nextgen debug release-plan --dir D` (`cmd/nextgen/debug_release_plan.go`, new; one dispatch line and the usage in `cmd/nextgen/debug.go`). D is a copy of a store's directory that no server is using. It:
  1. refuses a directory that holds no store (no `raft/*.seg`) before anything is opened, since opening an empty directory would make a store there;
  2. refuses a directory a server is using, by the store's own lock (`D/LOCK`, the flock the member takes at start, read with `restore.InUse`, and the member's own refusal should a server start in between): `a server is using D (it holds D/LOCK): copy the directory first, with the server stopped, and give the copy`, exit 1;
  3. opens the store with `store.Options{}`, as `restore` opens its throwaway copy, waits for the log to be applied, and calls `admission.ReadPlan` with `store.ScanBudget`, the call and budget the server's `Finalize` uses;
  4. prints what `Finalize` prints before it writes. For a store it would bring forward: `release 10 would bring this store forward from cluster version 9, in one finalize entry that adds 16 schema objects; nothing is written here. The plan:`, then `Lines()`, exit 0. For a refused store: `release 10 refuses this store at cluster version 9, and writes no store entry. The plan:`, the lines, and the refusal's sentence with its code, exit 2. For a store at this release: `release 10 opens this store as it is: nothing to write`, exit 0. A store a newer release raised is refused by `store.Open` before the member opens, with the server's P0506 sentence, exit 2;
  5. says in its last line what opening changed in D: `no store entry was written to D; opening it took and wrote again its clean-stop marker and added Raft's election entry, with no payload, at a new term, which state.db applied under release 10's stamp`.
- It writes no store entry and no finalize entry, needs no secret key, starts no controller, opens no port and reaches no network. It does not call `admission.New`, so nothing it holds can commit.
- `scripts/carry-forward.sh`: new steps F.0, and new checks in F.7. No earlier PASS line was reworded.
  - **F.0, before the old server stops.** release-plan on the directory release 9's server is using exits 1 and says to copy it.
  - **F.0, after it stops.** The directory is copied and release-plan runs on the copy. The copy's store entries (`log read`, the raft term taken out) are byte for byte what they were, and it holds no finalize entry. Every file of the store's own directory has the SHA-256 it had.
  - **F.0, after the raise.** release-plan exited 0 and printed, line for line, the plan the server then printed (its first line put in the server's words, its last line left out).
  - **F.7.** The same copy checks on the second store, then: release-plan exited 2 with P0508 and printed, line for line, what the server then refused the store with (the plan on its output, and its refusal's sentence on its errors after `nextgen server: `).
  - In the REFUSED outcome, F.0 holds release-plan's exit 2 and lines to the server's refusal in the same way. That path was not run here: no pair of real releases is refused today.

### What opening the store changes in D

The store package has no open that writes nothing. Opening is a server's open (`member.Open`):
- the member takes the clean-stop marker (`CLEAN`) and writes a new one at close;
- Raft is elected at a new term and appends its election entry, an empty entry with no payload, to the live segment;
- `state.db` applies that entry, so its applied index and its stamp move (on a release 9 store, `store_stamp` read release 9 at index 5 before and release 10 at index 6 after);
- a database that does not show a clean stop is rebuilt from the log.

No store entry is written, which F.0 and F.7 check, and the original directory, given as a copy, is untouched. In one manual run, release 9 started afterwards on a copy that release-plan had opened, and served it.

A read-only open would have to take the lock without the clean-stop marker, open `state.db` read-only and refuse (not rebuild) one that does not show a clean stop, start no Raft node, checkpointer or snapshotter, serve `Status` and `Read` from the database alone, refuse `Commit`, and write nothing at `Close`. That touches `member.Open`, `Close`, the background loops and `store.Open`: more than a few lines, so it was not added. A copy is what `restore` already uses for its own dry run.

### Results

From `experiments/first-build`:

- `OLD_BIN=<release 9, ad90aba> OLD_RELEASE=9 NEW_BIN=<this tree> NEW_RELEASE=10 scripts/carry-forward.sh`, exit 0. The new lines:
  - `PASS F.0 release-plan refuses the directory release 9's server is using, and says to copy it (exit 1)`
  - `PASS F.0 the copy's 34 store entries are unchanged, byte for byte, and it holds no finalize entry`
  - `PASS F.0 the store's own directory was not touched (every file's SHA-256 the same)`
  - `PASS F.0 release-plan on the copy exited 0 (got 0) and printed the 35 lines of the plan the raise then printed, line for line`
  - `PASS F.7 the copy's 5 store entries are unchanged, byte for byte, and it holds no finalize entry`
  - `PASS F.7 the store's own directory was not touched (every file's SHA-256 the same)`
  - `PASS F.7 release-plan on a copy, before, exited 2 (got 2) with error[P0508] and the 31 lines the server then refused the store with, line for line`
  - Every earlier F.1 to F.7 line passed as before, and `PASS carry-forward: CARRIED, release 10 on a store of release 9, in 17 s`.
- release-plan on a copy of a fresh release 10 store: `release 10 opens this store as it is: nothing to write`, exit 0. With no `--dir`: the usage, exit 1. On a directory with no store: `... holds no store (no raft/*.seg)`, exit 1, and nothing made.
- `scripts/precheck.sh scripts/carry-forward.sh`, with NEXTGEN unset: `carry-forward passed in 23 s`, `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal`: nothing.

### Break

Each break was built into a separate binary with `go build -overlay`, with the tree untouched, and run as `NEW_BIN` with the release 9 binary as `OLD_BIN`:

- **The main break: release-plan commits the finalize entry.** Before `ReadPlan`, the command runs `admission.New(...).Finalize`, as the server does. These fail: `FAIL F.0 the copy's 34 store entries are unchanged, byte for byte, and it holds no finalize entry`, and both line-for-line checks (F.0's, since the plan then reads the raised copy as needing nothing, and F.7's).
- **The lock check skipped.** `restore.InUse` and the in-use case are taken out. The member's own lock still keeps the command out, so nothing is opened twice, but the words are lost: `FAIL F.0 release-plan refuses the directory release 9's server is using, and says to copy it (exit 1)`.
- **One plan line not printed** (`cluster version 9 -> 10`): `FAIL F.0 release-plan on the copy exited 0 (got 0) and printed the 35 lines of the plan the raise then printed, line for line`.
- **A refusal exits 0:** `FAIL F.7 release-plan on a copy, before, exited 2 (got 0) ...`.
- **The original, not a copy, given to release-plan** (in a scratch copy of the script): `FAIL F.0 the store's own directory was not touched ...`, and the same for F.7.

The passing runs above are of the code as restored.

### Differs from the brief

- **The first line says "would bring" and "nothing is written here"**, where the server says "brings". Every plan line after it is the server's, byte for byte. The script compares the first line after putting it in the server's words.
- **The refusal's sentence is printed on the output.** The server prints it on its errors after `nextgen server: `. The script compares them after taking that prefix off.
- **A directory in use, or holding no store, exits 1**, an error, not 2: no plan was read.

### Shortcuts

- The lock is read before the store opens, and the member takes it again at open. A server could start between the two; the member's refusal is then given the same words.
- The F.0 lock step runs release-plan against release 9's server, not this release's.

### Not verified

- The P0506 path (a store a newer release raised). No release above 10 exists. It is the server's own `store.Open` refusal, read, not run.
- A store whose last stop was not clean, as a copy of a running server's directory would be. Opening it rebuilds `state.db` from the log in the copy. Not run.
- A large store: the time and disk a copy takes. The home store was not copied or read.
- The REFUSED outcome's new check, and release 8 to 10.
- The independent check, if one is given.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** release-plan opens D in place and asks for a copy. It does not copy D into a scratch directory itself. A copy made by the command would leave D untouched in every byte, at the cost of the disk for a second copy on the machine that holds the store.
2. **New: for the owner to overturn (code).** `--dir` has no default (the server's is `nextgen-data`), so leaving the flag out never runs it on a live directory.
3. **New: for the owner to overturn (code).** Exit codes: 0 carried or nothing to write; 2 refused, P0506 included; 1 for a directory in use, one holding no store, or a store that does not open.
4. **New: for the owner to overturn (code).** The first line's words, and the refusal on the output (above).

### For the ADRs and `CONTEXT.md`

- **ADR 0020, the first-build bullet**, a sentence after the finalize entry's: "Before a raise, `nextgen debug release-plan --dir D`, given a copy of the store's directory, prints the plan this release's server would print, or its refusal with its codes, and writes no store entry; it refuses a directory a server is using."
- `CONTEXT.md`: no new term.

### Invariants the steps prove

1. **The plan read before the raise is the plan the raise prints** (F.0, F.7). The same function, run on a copy, prints the same lines and the same refusal.
2. **Reading the plan writes no store entry and no finalize entry** (F.0, F.7, and the main break), and leaves the store's own directory untouched when given a copy.
3. **It does not open a directory a server is using** (F.0).

### The feature-table sentence

"Before a raise, `nextgen debug release-plan` reads a copy of the store's directory and prints the plan the new release's server would print, or its refusal by code, writing no store entry: release 10's plan for a release 9 store, and its P0508 refusal, are the lines the server then prints."

## Build log: the rehearsal of release 10 under data

Built on `7b5a5d5`, release 10. One builder, in its own worktree; nothing committed. No Go change. No seed, kind, release or protocol change, and no diagnosis code. The standing install holds real data at release 9 (`ad90aba`). This rehearses its raise on a fresh test VM. `scripts/home-stand.sh` runs exactly as the standing install runs it, but is given the VM and a folder of the run's own in place of the standing install's.

**No manual step was needed at any point** of the passing run: not after the raise, not after the reboot, not after the agent's restart. The builder stopped run 1 part way (below), and that is the only hand on the machine in either run.

### What was built

`scripts/raise-rehearsal.sh` takes two settings:
- `REHEARSAL_SSH="ssh [OPTIONS] HOST"`;
- `REHEARSAL_OLD_TREE`, the earlier release's `experiments/first-build`, made with `git archive`.

With no `REHEARSAL_SSH`, every part prints SKIP and the script exits 0, so the pre-check runs it as a no-op. Before anything else it refuses:
- a host that is the `TRIAL_SSH` of `experiments/local.env`, or that resolves to the same name. In a worktree, local.env is read from the main checkout;
- a machine marked live (`/etc/nextgen/live`);
- a machine that is not clean: any of `/etc/nextgen`, `/var/lib/nextgen`, `/var/lib/nextgen-stand`, a raise record, `/usr/local/bin/nextgen`, a dated store set aside, a `nextgen-*` or `ng-testbed-*` unit, or an `ngv-` logical volume in the group;
- a machine without runsc or the volume group.

home-stand.sh runs with two settings, and both are checked before each run of it:
- `TRIAL_SSH` is HOST, reached through an `ssh` of the run's own that adds the OPTIONS;
- `HOME_STAND_DIR` is a folder under the run's work folder.

Then:
- **H.1** `home-stand.sh up` from the old tree, then `check`. It records the count, the cluster version, and for each instance its execution (identity and generation), sandbox pid and creation time (`runsc list`).
- **H.2** `home-stand.sh up` from this tree. It shows:
  - what up printed about the store;
  - the server's plan from its journal, and that there is one finalize entry;
  - `check` passes and the count goes on;
  - each instance kept or started again; for one started again, the instances controller's last decision for it;
  - cluster version 10, ten controllers in `controllers --order`, and `undeclared_reads` 0.
- **H.3** `systemctl reboot`. The laptop polls the page until it goes down, then until its first 200. Once ssh answers, only reads follow:
  - every instance runs;
  - `check --wait 600` passes and the count goes on;
  - the agent's log lines about images since the boot;
  - the seconds from the kernel's start to the page's first 200. The start is `btime`, corrected by the clock offset between the machine and the laptop.
- **H.4** `systemctl restart nextgen-agent`. Each instance keeps its execution, pid and creation time; `check` passes, and the count goes on.
- **H.5** The standing install's control-plane drill. `/usr/local/lib/nextgen/backup.sh --target` writes a folder on the machine. Then `scripts/home-trial/restore-drill.sh --from` that folder `--into` a scratch folder `--node-kept node-1`. Both folders are removed after.
- Then `home-stand.sh down --yes --volumes`, and the clean check again.

If the raise is refused, or an instance does not come back in H.2 to H.4, the script stops there. It prints the server's and the agent's last journal lines and leaves the machine as it is.

**Files.** `scripts/raise-rehearsal.sh` (new), this log.

### Results

The machine:
- a fresh `nextgen-` VM, amd64, Ubuntu 24.04;
- 2 CPUs and 2 GiB (the standing install has 4 GiB);
- the volume group `nextgen` on a second 10 GiB disk;
- prerequisites from `scripts/stage4-vm.sh install`.

From `experiments/first-build`, run 2 was `REHEARSAL_SSH="ssh -F CONFIG HOST" REHEARSAL_OLD_TREE=<ad90aba's experiments/first-build> scripts/raise-rehearsal.sh`. It exited 0:
- `PASS H.1 release 9's stand is up and its check passes: count 2, cluster version 9, 4 of 4 instances running`
- `PASS H.2 up from release 10 brought the store forward in 1 finalize entry, and check passes with the count gone on: 2 -> 4`
- `PASS H.2 the cluster version is 10 (got 10); controllers lists 10; undeclared reads 0; every instance runs (4 kept, 0 started again)`
- `PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 4 -> 6; the page answered 14 s after the kernel's start; images pulled again: 0`
- `PASS H.4 after the agent's restart every instance runs (4 kept their execution and start, 0 started again), check passes and the count goes on: 6 -> 8`
- `PASS H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 0`
- `the machine is clean again`, `PASS raise-rehearsal: release 9 to 10 under data, a reboot, an agent restart and a drill, with no manual step`

What up printed about the store, word for word: `the new build opens the stand's store: no raise`. That line is home-stand.sh's trial on a copy of the store. Release 10 opens the copy, so there is no `install.sh fresh` and no adoption. The install replaces the binary and the units, and the server brings the store forward at its first start. Its plan, from the server's journal:

```text
release 10 brings this store forward from cluster version 9, in one finalize entry that adds 16 schema objects. The plan:
  ~ kind tenant revision 1 -> 2
    + hostnames (field 5): list of string, default []
    + memory (field 6): quantity (bytes), default 0
    + diagnosis R0219
    + diagnosis R0220
  ~ kind grant revision 1 -> 2
    ~ role (field 3): widened (values add reader)
  ~ kind volume revision 1 -> 2
    + backup (field 4): enum, default "on"
    + backup_every (field 5): quantity (duration), default 86400000
    + backup_keep (field 6): int, default 14
    + from_backup (field 7): string, default ""
    + diagnosis R0307
    + diagnosis R0308
    + diagnosis R0309
  ~ kind gateway revision 1 -> 2
    + diagnosis R0704
  ~ kind route revision 1 -> 2
    + diagnosis R0215
    + diagnosis R0216
    + diagnosis R0217
    + diagnosis R0218
  ~ kind domain revision 1 -> 2
    ~ certificates (field 6): widened (values add cluster)
  + kind sign_in: declared, 4 fields
  + kind backup_target: declared, 5 fields
  + kind volume_backup: decision, 13 fields
  + actor controller:backups
  ~ controller sign-in: its declaration changes in acts_on, due, reads
      acts_on: + gateway; + sign_in
      due: + sign_in.ends (field, wall clock)
      reads: + gateway [(exists) sign_in_host] by self; + sign_in [(exists) ends] by self
  + controller backups: declared (runs runtime; acts on volume, backup_target; writes volume_backup, diagnosis)
  cluster version 9 -> 10
finalize written at index 1.43: cluster version 10
```

- **The instances through the raise.** All four (page, pg, pg-backup, app) kept their execution (generation 1), sandbox pid and creation time. The install restarts the agent, and release 10's agent took back release 9's running sandboxes. No workload's declaration differs between the two trees, so nothing was started again.
- **After the reboot.** The agent logged `new boot: dropped 4 executions from the previous boot (node restarted)`, then `started` for each at generation 2. The instances controller's decision reads `execution 1 lost: node node-1 restarted ...; restart at once as generation 2`. No agent line names an image, a pull or the cache. Release 10's agent started all four from the cache that release 9's agent filled, with no pull again and no refusal.
- **The drill.** `backup ... snapshot at index 53, log indexes 1..53 in 2 segments, 1.6M`, then `RESTORED: index 55, 16 objects, 0 secret versions open, 6 not shown by rule; the root key opened the sealed file at start`. The backup did not leave the machine, because the stand sets no repository.
- **Run 1** was the same script before two fixes (below):
  - It printed the same H.1 and H.2 lines and the same plan. Its second H.2 line printed FAIL although every value was right; that was the script's own defect.
  - It then rebooted the machine, and the builder stopped it during H.3.
  - With no command on the machine, all four workloads read `ready` within a minute of boot. `home-stand.sh check --wait 120` from run 1's folder passed: count 5 then 6, from 4.
  - The machine was then taken down with `down --yes --volumes`, and run 2 started from clean.
- `scripts/precheck.sh scripts/raise-rehearsal.sh`, with NEXTGEN unset: `raise-rehearsal passed in 0 s` (SKIP, no machine), `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal`: nothing. `shellcheck -S warning`: nothing.

### The digest case (H.1d and H.3d), run 3

The stand's own images are declared by tag (`postgres:17.12-alpine3.25`, `busybox:1.37`), but the standing install's household apps are declared by index digest, and that was the path of the last raise's incident. So the script gained two lines:
- **H.1d.** Before the raise it applies one more workload in the stand's tenant: `digest`, with image `docker.io/library/busybox@sha256:a7dbc319...` (busybox 1.37's index, as `scripts/unpack-digest.sh` declares it), user 1000, `sleep`. It waits for it to run under release 9, and says whether release 9's cache holds the index blob.
- **H.3d.** After the reboot it prints, word for word, the release 10 agent's lines about that image and that workload. A refusal stops the script there.

`digest` is also among the instances that H.2 and H.4 compare.

Run 3 was on a VM deleted and made again as before, with the same command. It exited 0:
- `PASS H.1 release 9's stand is up and its check passes: count 2, cluster version 9, 5 of 5 instances running`
- `PASS H.1d release 9 runs the workload digest, declared by index digest, as execution 01a26b91-4364-7f67-836f-b7e6535c5074-0000000001; release 9's image cache holds the index blob`
- `PASS H.2 up from release 10 brought the store forward in 1 finalize entry, and check passes with the count gone on: 2 -> 4`
- `PASS H.2 the cluster version is 10 (got 10); controllers lists 10; undeclared reads 0; every instance runs (5 kept, 0 started again)`
- `PASS H.3d after the reboot the workload digest runs again as 01a26b91-4364-7f67-836f-b7e6535c5074-0000000002 (it was 01a26b91-4364-7f67-836f-b7e6535c5074-0000000001), from the cache release 9's agent filled; pulled again: 0`
- `PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 4 -> 6; the page answered 16 s after the kernel's start; images pulled again: 0`
- `PASS H.4 after the agent's restart every instance runs (5 kept their execution and start, 0 started again), check passes and the count goes on: 6 -> 8`
- `PASS H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 0` (17 objects)
- `the machine is clean again`, `PASS raise-rehearsal: ...`

After the boot, the release 10 agent's only line about the digest image or its workload is `started 01a26b91-4364-7f67-836f-b7e6535c5074-0000000002`. There is no pull, no "pulled it again" and no refusal. Under release 9 the agent's only line was `started 01a26b91-4364-7f67-836f-b7e6535c5074-0000000001`. No manual step was needed.

### Breaks

No break in code, as the brief says. Each of the script's refusals was shown once:
- A copy of the script beside a `local.env` whose `TRIAL_SSH` names the test VM: `FAIL refusing: REHEARSAL_SSH reaches the machine TRIAL_SSH names, the standing install`, exit 1, before any connection.
- `/etc/nextgen/live` put on the clean VM: `FAIL refusing: /etc/nextgen/live marks the machine live`, exit 1. The marker was removed after.
- One `ngv-test` logical volume made in the group: `FAIL the machine is not clean or not ready: volume ngv-test`, exit 1. The volume was removed after.

### Found on the way (the script's own defects, fixed before run 2)

- `runsc state` gives no creation time, so the time now comes from `runsc list`. Run 1 compared executions only, with the time read as `-`.
- The result helper read `$?` after its message's own `$(grep -c ...)`. That exits 1 on a count of 0, so a true condition printed FAIL. The status is now passed as the helper's first word.
- Run 1's script was edited while it ran, and bash reads a script as it goes. The edits did not change what it ran. Every later run was made with the file left alone.

### Differs from the brief

- **"Record word for word what it prints about the store":** up prints one line, `the new build opens the stand's store: no raise`. The plan and the finalize line come from the server's journal at the install's restart. Both are above.
- **The recovery drill** is `backup.sh` to a folder, then `restore-drill.sh`: the control-plane drill of the standing install's units. `scripts/home-restore-drill.sh`, the lost-machine drill that wipes and rebuilds, was not run.
- **The prerequisites** (runsc, skopeo, umoci, the volume group) belong to the machine, as for the stand. The script checks for them and does not install them.

### Limits

- **The digest case is shown only from a release 9 cache.** The last raise's incident was a release 8 agent's cache that held the manifest without the index. Release 9's agent keeps the index (H.1d says so), so on a release 9 to 10 raise the digest image is a plain cache hit. The miss path of `530b0c9` is not reached here; it is shown only by `scripts/unpack-digest.sh` on a simulated old cache.
- The VM has 2 GiB, not the standing install's 4 GiB. One run passed. amd64 only. No household app beyond the stand's own, and no backup off the machine.
- The seconds to the page come from the laptop polling once a second, with the clock offset read once.
- home-stand.sh's down prints `File descriptor 9 (/run/nextgen-stand.lock) leaked on lvremove invocation` for each volume. The line is noise from lvm and was not changed.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** The script refuses a machine with any `ngv-` volume in the group or any trace of a stand, not only a machine marked live. A rehearsal starts from clean.
2. **New: for the owner to overturn (code).** On a failure in H.2 to H.4, the script leaves the machine as it is and does not run `down`, so a person can look. The line it prints says how to clean the machine.
3. **New: for the owner to overturn (code).** In a worktree, the trial guard reads `TRIAL_SSH` from the main checkout's `local.env` (`git rev-parse --git-common-dir`).

### For the ADRs and `CONTEXT.md`

- ADR 0020, first build: "Release 10 brought a release 9 stand forward on a real node, with Postgres's data, a signed-in route and four running instances. One finalize entry was written at the server's start after the install, and no instance was started again. After a reboot every instance started from the cache the release 9 agent filled, with no manual step."
- `CONTEXT.md`: no new term.

### Invariants the run shows

1. **A raise keeps the data.** The count goes on through the raise, the reboot and the agent's restart (H.2 to H.4).
2. **On a real node, a raise starts no instance again** when no declaration changed (H.2).
3. **After a raise and a reboot, every instance runs with no manual step** (H.3), from an image cache an older agent filled, for images declared by tag.
4. **The raised store backs up and restores** (H.5).

### The feature-table sentence

"One script rehearses the standing install's raise from release 9 to release 10 end to end on a test machine. The store is brought forward in one finalize entry, Postgres's data are kept, and no instance is started again. After a reboot and an agent restart, every instance is back with no manual step."

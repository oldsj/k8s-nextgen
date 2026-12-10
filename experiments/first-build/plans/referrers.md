# The command that lists what refers to an object

This piece builds the second half of row 4 of the feature table, referential integrity: "A delete that would leave a dangling reference is refused, and one command lists what depends on an object." The first half is built: `scripts/typed-refs.sh` and `scripts/controllers.sh` step 1 show a delete refused while a live referrer holds its target, and a delete that waits while its only referrers are retiring. The origin asks for the same thing in its own words: "'What depends on this' is a lookup" (`docs/origin.md`, item 4).

When it is done, `nextgen referrers KIND NAME --tenant T`, or `nextgen referrers --id ID`, prints every object whose dependency reference resolves to the object, and the decisions that belong to it and would hold its retirement, from one read at one index, within a person's read budget. `scripts/referrers.sh` shows the whole sentence on a fresh store.

It is planned at commit `514e880`. **No seed change, no release change, no entry change, no store layout change, no new diagnosis or refusal code.** It adds one read route, one command and two read methods on the store's view over an index the store already has.

## What exists today, checked against the code

1. **The store indexes a reference by its target.** `store_refs` holds one row per reference, keyed by the referrer, the field and the position, with the target's identity once resolved and the obligation. `store_refs_target` indexes `target` where it is set (`internal/store/schema.go`). `View.Referrers(target)` reads every dependency reference to a target, in the order referrer, field, position, and reads each referrer's object: about three rows of the read's budget per referrer, with no bound on how many.
2. **What holds a retiring object is already one function.** `admission.Holds` (`internal/admission/holds.go`) lists the dependency referrers, then the decisions that belong to the object and are in a holding state by a table in the release's code (instance, volume_node, certificate, dns_record, diagnosis). It has no bound either.
3. **A held delete already names what holds it.** A live referrer refuses the delete with P0301, one line per referrer, with no bound (`evaluate.go`). A retiring referrer makes the delete wait, and `plan`, `apply` and `delete` print "NAME waits for KIND REFERRER ID (retiring), through FIELD". `get --id` and `explain` print "held by" lines for a retiring object, at most 16 (`holdLines` in `internal/api/server.go`).
4. **Nothing answers the question for a live object.** A person who wants to know what a delete would meet must plan the delete, which needs a token that may plan, and reads every referrer.
5. **Where a reference resolves.** In the referrer's own tenant, or in the root for the kinds that live only there: gateway, domain, identity provider, node (`rootOnly` in `refs.go`). So a referrer is in its target's tenant, or the target is in the root.
6. **What a token below the root reads** (ADR 0022): get, list, history, diff and kinds of its tenant and those below it, no secret object, and a reference's target in another tenant by name with the identity withheld. A missing object and one it may not read get one answer, decided before any read whose cost depends on the object.
7. **The reference history** (`store_ref_history`) is keyed by the referrer, field, position and index. It has no index by target, so "what referred to X at index I" is a scan of the whole history.

## Decisions

Where an ADR speaks, it decides. Where none does, the choice is listed under "Assumed, for the owner to overturn".

1. **Name and shape.** `nextgen referrers KIND NAME --tenant T [--limit N] [--after KEY] [--json]` and `nextgen referrers --id ID [...]`, in the style of `get`. The route is `GET /v1/referrers` with `tenant`, `kind`, `name` or `id`, `limit` and `after`. "Referrer" is ADR 0008's word for an object that holds a reference to another. *Recommended.*
2. **Direct referrers only.** A delete is refused by its direct live referrers alone, so the direct list is what a person needs to act. A chain is that command run again on each referrer. A walk of the chain has no natural bound, and calls between workloads may form a cycle. *Recommended; the chain is left out.*
3. **Each referrer's line.** Kind, name, identity, tenant path, the field and position it refers through (`calls[0]`, `mounts[0].volume`), its state, and what it does to a delete: a live referrer refuses it; a retiring referrer's reference is kept until its own tombstone, and a delete waits for it (ADR 0008, "A delete whose target's only referrers are retiring is accepted"). The identity is always printed, since a retiring referrer's name may already belong to a new object (ADR 0008).
4. **Holds that are not references are listed, apart and marked.** The decisions that belong to the object and are in a holding state (the table of `holds.go`) follow the referrers under their own heading, each with what it still holds. They never refuse a delete; a delete waits for them. For a live object this says what its retirement would wait for. *Recommended: listed; the table stays the release's code (ADR 0008's first-build limit).*
5. **A referrer in a tenant the token may not read is counted, not shown.** ADR 0022 rejects filtering after a query because it leaks counts; here the count is about the reader's own object, which ADR 0008 already gives to the target's tenant ("both tenants' plans show it" for an offer). So the reply says how many referrers on the page were withheld, and nothing else of them. In this build the case cannot arise for a token below the root: a reference resolves in its own tenant or in the root, and such a token cannot read the root. A referrer of the kind `secret` is withheld from such a token too, as `get` withholds it. *Assumed.*
6. **The object, by kind and name or by identity.** By name finds the live object only, as every lookup by name does (ADR 0008). By identity finds it in any state, so a retiring object's kept referrers and a retired object's empty list can be asked. Both are decided for a scoped token before any read whose cost depends on the object, as `get` is (ADR 0022). **As of an earlier index: left out.** The reference history has no index by target, so the answer would scan the whole history; it needs an index, which is a store layout change.
7. **JSON.** `--json` prints the route's reply, indented: the object, the read index, the total, the referrers with the same fields as the text, the withheld count, the decisions, whether it was truncated and the key of the next page.
8. **The read budget.** A page holds at most `--limit` referrers, 500 by default and 1,000 at most. The total is counted in one row of the budget, as `LiveCount` is. A page of 1,000 costs about 3,000 rows of the 10,000 a person's read may take, so a page always fits. A truncated answer says so, with the total and the `--after` key that reads the next page. Each page is its own read, so pages taken at different indexes may miss or repeat a referrer that changed between them; the reply names its index.
9. **A tenant token's new reach.** Nothing it could not already find by listing every object of its tenant and reading their references, and the decisions of a retiring object through `get --id`. Sentence for ADR 0022 below.

## Done when

`scripts/referrers.sh` passes on a fresh store, with a fake node, and these hold:

1. A workload `api` with three referrers of three kinds (a workload that calls it, a route to it, an object of a kind the tenant declared) is listed with exactly them, and its instance apart, as a decision. By name and by identity the answer is the same. The JSON names the same identities.
2. A delete of `api` is refused, and the refusal names each referrer the command listed, by identity.
3. A token of a second tenant gets the not-found answer of a missing object, by name and by identity. A token of `api`'s own tenant gets the owner's answer. The root's gateway lists the route in `root/demo` with its tenant; that token cannot read the gateway.
4. A referrer deleted while its node is stopped is listed as retiring, its reference kept and a delete waiting for it; once its tombstone is written it is gone from the list.
5. With the last referrer deleted the list is empty, the delete of `api` is accepted and completes, and by identity the retired `api` has no referrers.
6. A workload with 3,000 referrers is answered within the read budget: the first page says it shows 500 of 3,000, and the pages read with `--after` give each referrer exactly once.
7. `go build`, `go vet`, gofmt, stages 1 to 3, `typed-refs.sh`, `controllers.sh`, `stage5.sh` and `debug seed --check` pass unchanged.

## Left out

- Following the chain of referrers (decision 2).
- An as-of answer (decision 6): it needs an index on the reference history by target.
- Unresolved references that name the object's name: they do not refer to it. A live object's name resolves a waiting reference in the entry that creates it; only a retiring referrer's waiting reference never resolves (ADR 0008).
- A bound on the refused delete's list, which ADR 0008 records as unbounded. This command does not change the refusal.
- Decisions that copy a reference as a name (a placement's mounts): they are not references and are not listed (ADR 0008).

## What could go wrong

- The total and the page come from one read, but successive pages do not. A verifier could show a referrer missed between pages under writes. The reply names each page's index, so the reader can tell.
- Counting the total reads every index entry of the target. It is one row of the budget, bounded in time by the read's 2 s, not by rows.
- The decision part reads every decision of five kinds that belongs to the object, with no bound. A workload with very many closed diagnoses would cost a row each.
- A scoped token's check runs per referrer tenant; a bug there shows another tenant's object. In this build no such referrer exists, so the code path is not exercised by the script.

## What an independent verifier should attack

1. A scoped token: by identity of another tenant's object, of a secret, of a root gateway; by name with a kind or tenant that does not exist. Each must give the one not-found answer, with the same work up to it.
2. Truncation at the edges: `--limit 0`, `1`, `1000`, `1001`; an `--after` key that is malformed, names a referrer that has gone, or another object's referrer. Pages must not repeat or skip without writes between them.
3. The budget: an object with 10,000 referrers or more, and one with many decisions; the reply must be a page or a clear budget refusal, never a partial list that claims to be whole.
4. A record's sub-field and a position past 0 (`mounts[1].volume`) named correctly; a referrer in another tenant named with its tenant.
5. The answer against the refusal: for any object, the set the command lists equals the set P0301 names.

## Assumed, for the owner to overturn

- The command's name, `referrers`, and that it lists direct referrers only.
- Decisions that hold the object are listed with the referrers, apart and marked.
- A referrer in a tenant the reader may not read is counted, not shown (decision 5).
- Pages of 500 by default and 1,000 at most, a total counted in one row of the budget, and pages that are separate reads.

## Build log

### What was built

- **The store** (`internal/store/view.go`): two read methods on the view, over the index `store_refs_target` the store already has. `ReferrersPage(target, after, limit)` reads the dependency references to a target in the order of `Referrers`, after a key, at most `limit`. `ReferrerCount(target)` counts them in one row of the read's budget. `RefKey` names one reference: the referrer, the field and the position. No table, index, entry or seed changes.
- **Admission** (`internal/admission/holds.go`): `ReferrerHold` and `DecisionHolds` export the two halves of `Holds`, so that the route pages the referrers and keeps the one rule for what holds an object.
- **The route** (`internal/api/referrers.go`, and one line in `internal/api/server.go`): `GET /v1/referrers`, open to a token whose line holds below the root, with the checks `get` makes, in the same order.
- **The command** (`internal/cli/referrers.go`, and `cmd/nextgen/referrers.go`, which registers the mode the way `authoring.go` does, so `main.go` is not edited): `nextgen referrers KIND NAME --tenant T | --id ID [--limit N] [--after KEY] [--json]`.
- **The script** `scripts/referrers.sh` and its files in `examples/referrers/`.

What the command prints for the script's main example, `referrers workload api --tenant demo`:

```text
read at index 1.18
workload api 01a25f2d-66bf-70b7-8ba2-95bcc254d1c3 in root/demo (live)
3 referrers
  route api 01a25f2d-66bf-76f8-8d30-7a95a668df61 in root/demo (live), through to[0]: refuses a delete
  workload web 01a25f2d-66bf-7c85-82af-be12300bdd37 in root/demo (live), through calls[0]: refuses a delete
  check c1 01a25f2d-66c0-73e3-9e6e-0e0d72606038 in root/demo (live), through target[0]: refuses a delete
decisions that belong to it and hold it; not references: a delete waits for them and is never refused by them
  instance api/0 01a25f2d-66f7-730d-b9dc-db9db1e388f6: placed on node fake-a, which has not reported it stopped
```

With `web` deleted and its node stopped, its line reads `workload web ... (retiring), through calls[0]: a kept reference; a delete waits for it`.

### Differences from the plan, and why

1. **The order of referrers is by identity, not by creation of the reference.** Identities are time-ordered, so in practice this is the order the referrers were created. Objects created in one changeset get identities in the order admission makes them, which is not the file's order (the run above lists `route api` before `web`).
2. **The tenant is printed on every line**, not only for a referrer in another tenant as the `held by` lines do. A reader of a root gateway sees each route's tenant at once.
3. **The page key is text**, `IDENTITY/FIELD/POS`, not opaque. It names a reference, which the reply already shows.

### Shortcuts

- No Go test. The script drives the binary from outside; the two read methods have no store invariant of their own for the conformance check. A verifier's case for "pages without writes between them give each referrer once" belongs there once the store settles.
- The decisions that hold the object are read whole, with no page. Their count is bounded in practice by the rate diagnoses open; it is not bounded by a limit.
- The `why` text of a holding decision was written for a retiring object ("which has not reported it stopped"). For a live object it reads oddly; it is the same text `get` and `explain` print.

### Found wrong

- **Design, for the owner.** The `held by` lines of `get` and `explain` stop at 16 and the P0301 refusal lists every referrer with no bound (ADR 0008); this command pages. The three now disagree on how much they show. Not changed here.
- Nothing found wrong in code older than this piece.

### Results

All on the laptop (Darwin arm64, Go 1.26.5), one run each, from `experiments/first-build`, with a binary built from this tree:

- `go build ./...`, `go vet ./...`: clean. `gofmt -l cmd internal`: nothing.
- `scripts/referrers.sh`, with its own build: PASS, sub-steps `PASS 1.1` to `PASS 6`. The first page of 500 of 3,000 referrers took 0.06 to 0.07 s from the command line, the process's start included; the pages of 1,000 fit the person's read budget of 10,000 rows.
- `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`: PASS.
- `scripts/typed-refs.sh` with a prebuilt release 2 binary: PASS, steps 1 to 4.
- `scripts/controllers.sh`, `scripts/stage5.sh`: PASS.
- `go run ./cmd/nextgen debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, unchanged.
- No nested read was reported by any script.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, `sign-in-cp.sh`.

### Limits

- Direct referrers only. A chain is the command run on each referrer.
- No answer as of an earlier index: the reference history has no index by target, so the answer would scan the whole history. It needs one index on `store_ref_history (target, ...)`, a store layout change.
- Unresolved references that name the object's name are not listed: they do not refer to it.
- Copies of a reference that a decision holds as a name (a placement's mounts) are not references and are not listed (ADR 0008).
- Each page is its own read. Pages taken while referrers change may miss or repeat one; each reply names its index.
- The total is counted in one row of the budget. The count reads every index entry of the target, bounded by the read's 2 s, not by rows.
- A referrer in a tenant the token may not read is counted and not shown. No reference in this build crosses into a tenant a token below the root may read and out of one it may not, so the script cannot show the count; the code path is read, not run.

### After the independent check

The independent check (attack script `verify/attack/referrers-attacks.sh`) found no defect that breaks a guarantee. It found one script sub-step that did not prove its claim, and four small items. Fixed:

1. **Step 3 did not prove the scope check on the by-identity path.** It asked only for another tenant's object, which a later tenant check also stops, so a build without the by-identity check passed the whole script. Step 3 now asks, with root/demo's own token, for a secret of root/demo by identity and by name, and wants the missing answer; the owner reads the same secret. Shown by mutation: in a scratch copy with the by-identity check removed, step 3 fails ("nextgen referrers --id ... exited 0, want 1"); with the check, it passes. Step 3 now reads the owner's answer itself, so `STEPS=3` runs alone.
2. **`--limit 0` was the default page in the command and refused by the route.** A `--limit` that is given now goes to the route as typed, so both refuse 0 with the route's message, "a number from 1 to 1000"; so does a `limit` parameter given empty. Step 6 checks `--limit 0`.
3. **A refused `--after` repeated the whole value.** A refused `after`, `limit` or `id` now quotes at most its first 40 bytes, with its length when it is longer.
4. **The withheld count mixed referrers and decisions, and its text was wrong for a secret.** `withheld` now counts referrers only, and `withheld_decisions` the holding decisions, each with its own line; a withheld referrer is described as "in a tenant it may not read, or a secret", and a truncated page with one says how many it lists and how many it withholds. Neither count can be above 0 in this build, so the fix is checked by reading, not run.
5. **A truncated page did not say each page is its own read.** It now prints "each page is its own read, at the index on its first line: a referrer that changes between two pages may be missed or listed twice". The line does not repeat the index: a first version did, and the check's restart case, which compares answers across a restart with only the "read at index" line set aside, turned from HELD to BROKEN on it. The JSON already has `index`, the read's index, on every page.

Listed, not fixed:

- **Existence can be timed.** About 30 µs on loopback separates an existing tenant path, or an existing identity, from a missing one, for a token that may not read it. The route uses the same checks as `get`, so `get` probably shows the same; not measured. ADR 0022's "the same work up to it" is not quite true at that scale (design).
- **The decision part has no bound.** `Belonging` reads every decision of five kinds that belongs to the object; an object with more than about 3,000 would make every page fail with R0101. No way to make that many within the check was found.
- **A list reference that moves position between pages can be listed twice,** since the page key holds the position.

Results after the fixes, on the laptop, one run each: `go build`, `go vet` and gofmt clean; `scripts/referrers.sh` PASS with the system's `TMPDIR` (ending in `/`) and its own build, and PASS with a `TMPDIR` without one and a prebuilt binary; `STEPS=3` alone PASS; the attack script 18 HELD, 0 BROKEN, 8 NOTE, 0 NOT RUN (the check's own run: 18, 0, 9; the note on `--limit 0` is gone, and the `page-index` note is printed by the case whatever the output); `debug seed --check` `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, unchanged. No other script was run again.

### What this means for the ADRs and `CONTEXT.md`

**[ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md)**

- **Consequences, "A deletion's plan lists every dependent that blocks it and everything the retirement will tear down."** After "but not the second." add:
  > One command, `nextgen referrers`, lists what refers to an object, live, retiring or retired: each object whose dependency reference resolves to it, by kind, name, identity, tenant and field, with whether it refuses a delete (live) or makes a delete wait (retiring, a kept reference), and apart from them the decisions that belong to the object and would hold its retirement. It lists direct referrers only, in pages of at most 1,000 within a person's read budget, with the total. It gives no answer as of an earlier index, because the reference history has no index by target.

**[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)**

- **Consequences, "A token below the root is all of authorization below the root that the first build has."** After "through get, list, history and diff," add "and what refers to an object through `referrers`," and after "with the identity withheld." add:
  > Through `GET /v1/referrers` it reads what refers to an object it may read: each referrer in a tenant it may read, and the decisions that hold the object. A referrer in a tenant it may not read, or of the kind `secret`, is counted and not shown. In the first build a reference resolves in its referrer's own tenant or in the root, which such a token cannot read, so it meets no such referrer, and the route shows it nothing it could not find by listing its tenant's objects and reading their references.

**`docs/design.md`**

- **The first-build limit on typed references** (Data model). After "Deleting a volume a workload mounts, or a secret it names, is refused by the reference rule, naming the workload and the record's field," add:
  > `nextgen referrers` lists what refers to an object, direct referrers only, without an answer as of an earlier index.

**`CONTEXT.md`**, a new term after **Reference history**:

> **Referrer**:
> An object that holds a reference to another. A live referrer's dependency refuses a delete of its target; a retiring referrer keeps its reference until its own retirement completes, and a delete of the target waits for it.
> _Avoid_: Back reference, inbound link, owner

### The invariants the script's steps prove

Each is a sentence about the system, not about this code.

1. One read lists every object whose dependency reference resolves to an object, with the field it refers through, and nothing else; decisions that hold the object are listed apart and are never called references (step 1).
2. The answer for an object is the same whether it is named by kind and name or by identity (step 1).
3. The referrers listed are exactly those a delete of the object is refused for (step 2).
4. A token below the root learns nothing of an object in a tenant it may not read, not even that it exists: the answer is the one for a missing object, by name and by identity (step 3).
5. A retiring referrer is listed, marked as retiring, until the entry that writes its tombstone, and not after (step 4).
6. With no referrer left, the list is empty and a delete of the object is accepted and completes; a retired object has no referrers (step 5).
7. An object with more referrers than a page is answered within a person's read budget, says that it truncated and by how much, and its pages, read with no writes between them, give each referrer exactly once (step 6).

### The feature-table sentence

"A delete that would leave a dangling reference is refused, and one command lists what depends on an object." **Shown on the laptop, with a fake node, by `scripts/referrers.sh`.** One command, `nextgen referrers`, lists every object whose reference holds the object, by identity and field, with whether it refuses a delete or makes one wait; the delete is refused naming exactly those objects, waits while the only referrers are retiring, and completes once the last is gone. A second tenant's token learns nothing of the object. What it does not do: follow the chain of referrers, answer as of an earlier index, or list the references decisions copy as names, such as a placement's mounts, and every decision's node, which ADR 0008 records as name strings rather than references.

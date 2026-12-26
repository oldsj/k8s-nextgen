# Conformance cases

The store's invariants as data, checked through the control plane's HTTP API alone: the store and the typed core, tenants and their tokens, writers, kinds, quota, request IDs, history and plan. A rewrite in another language can run these cases against its own control plane without the Go build and without matching any sentence a command prints.

```text
cases/*.json            one case per file
main.go                 the runner: Go standard library only, a module of its own
run.sh                  builds the first build, starts a control plane in a temporary folder, runs the cases, stops it
tokens-first-build.sh   makes and removes a case's tokens on the first build (the one step outside the API)
```

```sh
experiments/conformance/run.sh                          # every case; last line CONFORMANCE PASS n/n or FAIL p/n
experiments/conformance/run.sh -tags core,tenants       # only the cases whose every tag is listed
experiments/conformance/run.sh cases/09-*.json          # some cases
go run . -addr http://127.0.0.1:PORT -token-file TOKEN -token-cmd CMD [-tags T,U] cases/*.json
```

The runner imports none of the first build's packages and runs no `nextgen` command itself. `run.sh` uses `nextgen` to build the server, make one root admin token that does not expire, and start the server, and passes `tokens-first-build.sh` as the token maker. The runner takes a base address and a token. It gives each case fresh tenants of its own, so cases do not see each other, pass in any order and twice in a row, and can run against a control plane that holds other data. For each case it prints `PASS` or `FAIL`, and under a failure each figure that differed, with what it got and what it wanted. Its last line is `conformance: P of N cases pass`, N counting the cases run.

## Tags

Every case carries `tags`. `-tags` runs only the cases whose every tag is in the list, and prints how many it left out. `core` needs nothing but the API and the root token; each other tag names what else the case needs or what it is about.

| Tag | Cases | Needs or covers |
|-----|-------|-----------------|
| core | 61 | the API and the root token alone; declared files and `cut_off`; what a node cannot take |
| tenants | 44 | a token maker (`-token-cmd`); tokens scoped to a tenant |
| writers | 17 | a token maker; a second actor, or an agent acting for a person |
| kinds | 20 | kinds declared and changed at run time |
| quota | 19 | memory quota, files quota, quota of tenants, write budgets and usage |
| history | 12 | as-of reads, history and diff |
| plan | 21 | plan as an apply that writes nothing |
| requests | 6 | request IDs |
| secrets | 11 | a server that holds secrets (`run.sh` starts one with a key) |
| adr | 50 | written to an ADR line the first build does not meet (`follows`, `known_failure`); left out of a run that lists the other tags |

There are 171 cases; one with several tags counts under each. Every case that makes a token carries `tenants` or `writers`, so `-tags core,kinds,quota,history,plan,requests` runs the 80 cases that need no token maker and that the first build meets.

## Tokens

The API has no route that makes a token. In the design, actors and grants are written by enrolment only, from the server's token file (ADR 0022), and a request that puts either is refused (P0402, case 45). So a case that needs a second person names a token and the runner asks a token maker for it:

```text
CMD add PERSON ROLE TENANT EXPIRES [AGENT]   prints the token on its last line; ROLE is admin or reader, EXPIRES is Ns, Nm, Nh, Nd or never;
                                             with AGENT, the token is that agent's, acting for PERSON
CMD remove TOKEN                             removes the line of that token
```

The runner names the person `{run}-NAME` (or `{run}-PERSON` when the step gives `person`), waits until the token reads its tenant (at most 20 s), and removes every token a case made when the case ends, then waits until the server refuses each one, so the enrolment its removal starts lands before the next case reads its figures. `tokens-first-build.sh` does this with `nextgen token add` and `token remove --hash` on the server's token file; it needs `NEXTGEN` (the binary) and `NEXTGEN_TOKENS` (the file). A rewrite supplies its own. Without `-token-cmd`, a case that makes a token fails and says so.

## The format

A case is one JSON object. Unknown keys are refused, so a typo fails to load rather than checking nothing.

```json
{
  "case": "delete-depended-refused",
  "invariant": "A delete that would leave a dangling reference is refused.",
  "tags": ["core"],
  "tenants": ["a"],
  "setup": [STEP, ...],
  "test": STEP,
  "after": [STEP, ...],
  "expect": {"outcome": "refused", "status": 409, "codes": ["P0301"], "objects": [...], "indexes": [...], "figures": [...]}
}
```

- **`tags`**: required, at least one (above).
- **`follows`** and **`known_failure`**: given together, for a case written to an ADR line that the first build does not meet. `follows` names the line; `known_failure` says what the first build does. The case still counts as failed, and its failure prints both. Fifty cases carry them now: 07, 86, 108 to 116, 118, 123 to 128, 130, 131, 140 to 142, 150, 165, 170 to 179, 181, 184, 190 to 198, 201 and 205 to 207.
- **`tenants`**: names of fresh tenants. The runner makes each under the root before the setup, with one apply of a `tenant` object. In the file, `{t:a}` stands for tenant `a`'s path and `{run}` for a token unique to this case in this run (for names in the root tenant, and for persons). Each tenant's creation reply is saved as `tenant_a`.
- **A step** is one HTTP request: `method`, `path`, `query` (a map), `body` (any JSON). `save` keeps the reply's JSON under a name. `as` sends it with a token the case made; without it the root token is used. A setup or after step must be accepted unless its `outcome` says `refused` or `any`; `status` and `codes`, when given, must match too.
- **Steps that send no request**, each alone in its step: `token` (`{name, person, tenant, role, expires, agent}`, default expiry 1h; with `agent`, the token is that agent's acting for the person) makes a token; `remove_token` (a name) removes one; `wait_ms` waits, for an expiry.
- **`secret`** (`{tenant, name, generate}`), alone in its step, makes a secret whose named fields the server generates. The first build and the platform take that in two forms: the runner sends the platform's, and with `-first-build`, which `run.sh` gives, the other.
- **`test`** is the request under test. Its reply is saved as `test`.
- **`after`** steps run after the objects are checked. Their replies feed `figures`, and they may clean up what a case left in the root tenant.
- **References to saved replies.** A JSON string `"$NAME.PATH"` anywhere in a step or an expectation is replaced by the value at that path: `$test.objects.0.id`, `$s.index`. A path element is a key, a list position (`-1` is the last), or `KEY=VALUE`, the first list element whose KEY is VALUE (`name=api`, `field=gateway`). `"$new:NAME"` is a fresh identity, made once per name in the case (for request IDs).

### The expected outcome

Every expectation is a named figure. None is a sentence.

- **`outcome`**: `accepted`, `refused`, or `any` (the invariant does not depend on it). A reply is refused when its status is 400 or above, or when its body lists `rejections` (a refused plan answers 200 with its rejections).
- **`status`**: the HTTP status, where the invariant names it (403 for a write outside the token's line, 404 for a read, 429 for a spent budget).
- **`codes`**: the refusal's diagnosis codes, compared as a set. They come from `rejections[].code`; a refusal with no rejections (authorization, a hidden read, a spent budget) gives its code only at the head of its `error` text, `error[A0101] ...`, and the runner reads it from there.
- **`objects`**: each `{tenant, kind, name}` read with `GET /v1/object`, now or `at` an index. `exists` (default true), `id`, `state`, `fields` (each named field's value, in the form the API shows) and `refs` (the exact set of references: `field`, `pos`, target `name`, and `target`, the identity it resolves to, or null while it does not).
- **`indexes`**: figures read just before and just after the test. `store.last` (the status figure `last`), `tenant.changesets` (how many changesets a tenant has) and `object.index` (the index of an object's current revision). `moves` says whether it must change; `by` says by how much, for a count. Before the first read the runner waits until `last` holds still for 750 ms, so a controller's decision from the setup does not land between the two reads.
- **`figures`**: a path into a saved reply and what must hold there: `equals` a value (a literal, or a `$` reference; values compare as JSON, so a whole reply can equal another), `absent` (the path leads nowhere), `contains` or `lacks` (a list holds, or holds no, element with these keys and values), or `same_as` another list, compared as a set of the given `keys`.

## What the cases cover

### core, history, plan, requests: cases 01 to 20

| Case | Invariant |
|------|-----------|
| 01 whole-refused-field | Two objects, one missing a required field: refused P0101, neither written, no index moves. |
| 02 whole-accepted | Two objects commit together: one changeset, two outcomes, the reference between them resolved. |
| 03 whole-refused-twice | One object named twice: refused P0201, nothing written. |
| 04 whole-refused-delete-missing | A put beside a delete of a missing object: refused P0205, the put not written. |
| 05 whole-refused-update | A refused changeset leaves an object it would have updated as it was: same fields, same index. |
| 06 ref-missing-waits | A person's reference to a missing workload is accepted and shows unresolved. |
| 07 ref-missing-secret-refused | A reference to a missing secret is refused P0541 (tag `adr`; the first build says P0501). |
| 08 ref-resolves-and-history | A waiting reference resolves when its target is made, without a new revision of the referrer; as of the index before, it reads unresolved. |
| 09 delete-depended-refused | A delete that would leave a dangling reference: refused P0301, the target live, no index moves. |
| 10 delete-with-referrer-changed | The same delete with the referrer changed in the same changeset: accepted, the target retired by the delete's own entry. |
| 11 delete-depended-across-tenants | A root gateway that a route in another tenant uses cannot be deleted: refused P0301, since one changeset cannot also change the referrer's tenant. |
| 12 one-tenant-per-changeset | A change naming another tenant does not write that tenant. |
| 13 as-of-earlier-field | An object read as of an earlier index shows its fields then; before it was made, it is absent. |
| 14 as-of-after-delete | A deleted object is gone now and read back as of an index before the delete. |
| 15 plan-names-what-apply-changes | A plan and the apply after it name the same objects and identities; the changeset's diff hash is the plan's. |
| 16 plan-writes-nothing | A plan writes no object, changeset or index, and shows the defaults it fills. |
| 17 plan-refusal-is-data | A plan of a refused changeset lists the same rejections as the apply. |
| 18 request-id-replays | The same request ID again replays the first answer: same changeset, identities and revisions, nothing written. |
| 19 request-id-other-content | A request ID used again for other content: refused P0701, the first write stands. |
| 20 unchanged-put-writes-nothing | A put of an object exactly as it is writes nothing. |

### tenants: cases 21 to 47 (ADR 0022, ADR 0008)

A token whose line holds on a tenant below the root. Every refused write is A0101 with 403; every read outside its tenants is H0101 with 404, the same bytes as for an object or tenant that does not exist (the design says so, and the first build does it: the cases compare the whole replies as JSON).

| Case | Invariant |
|------|-----------|
| 21 tenant-writes-own | The token writes in its own tenant; the object's writer is its person. |
| 22 tenant-write-other-refused | A write in another tenant: A0101, nothing written there; a write to a tenant that does not exist gets the same status and code. |
| 23 tenant-plan-other-refused | Plan obeys the line: a plan in another tenant is refused A0101, not shown. |
| 24 tenant-delete-other-refused | A delete in another tenant: A0101, the object live; the same answer whether the object exists or not. |
| 25 tenant-read-other-hidden | Another tenant's object, by name and by identity: H0101, byte for byte the answer for a missing name, a missing tenant and an unknown identity. |
| 26 tenant-list-other-hidden | A list of another tenant: the answer for a missing tenant; its own list holds its own objects only. |
| 27 tenant-history-other-hidden | History, as-of (by name and by identity) and diff of another tenant: the answer for a missing object; its own history reads. |
| 28 tenant-ref-other-unresolved | A call to a name only another tenant holds stays unresolved; that object gains no referrer. |
| 29 tenant-ref-by-path-refused | A reference cannot name another tenant's object by path: P0106. |
| 30 tenant-own-quota-refused | A tenant cannot raise its own quota: its tenant object lives in its parent, A0101, quota unchanged. |
| 31 tenant-sibling-refused | A token below the root cannot make a tenant beside its own: A0101. |
| 32 parent-reaches-child | A parent's token makes a child tenant, writes in it and reads what it wrote. |
| 33 child-cannot-write-parent | The child's token is refused a write in the parent: A0101. |
| 34 child-cannot-read-parent | The child's token reads nothing of the parent, not even its own tenant object: H0101. |
| 35 child-cannot-raise-quota | The child's token cannot raise the quota its parent gave it: A0101. |
| 36 tenant-status-refused | `status` is the root's: A0101, 403. |
| 37 token-expired-refused | An expired token is refused: A0100. |
| 38 token-removed-refused | A removed token is refused: A0100, 401. |
| 39 as-of-todays-grants | An as-of read is authorized by today's grants: a token made after a write reads the object as it was before the token existed. |
| 40 reader-cannot-write | The role reader reads and is refused an apply: A0101. |
| 41 tenant-other-reads-hidden | Changesets, decisions, kinds, usage and referrers (by identity and by name) of another tenant: the answer for a missing tenant; each reads for its own. |
| 42 tenant-ref-to-root-withheld | A reference to a root gateway is shown to the token by name and tenant with the identity withheld; the root sees the identity. |
| 43 tenant-body-names-other | The line is checked against the tenant the body names, not the address's: A0101. |
| 44 reader-cannot-plan | The role reader is refused a plan: A0101. |
| 45 tenant-cannot-grant-itself | A token cannot widen its rights: a put of a grant or an actor is refused P0402. |
| 46 tenant-secret-object-hidden | A token below the root reads no secret object through get or list, even in its own tenant: H0101. Its admin reads its own secret list; another tenant's list gets the missing tenant's answer. |
| 47 tenant-cluster-ops-refused | A tenant's admin is refused the cluster's own operations: snapshot, live restore, a node's join file, node removal, volume replacement, secret adoption, the controller list. |

### writers: cases 48 to 51 (ADR 0004, ADR 0022, ADR 0027)

| Case | Invariant |
|------|-----------|
| 48 writer-other-actor-refused | Another actor, even an admin on the root, is refused a put and a delete of an object: P0401; value, revision and writer unchanged. |
| 49 approval-for-named-proposer | An approval for a named proposer: the approver's own apply is refused P0704; the proposer's commits and the proposer is the writer. |
| 50 token-removed-person-new-writer | A person removed and added again under one name is a new writer: P0401 on what the old token wrote. |
| 51 token-expired-person-same-writer | An expiry leaves the actor: a new token for the same person is the same writer and changes what the expired token wrote. |

### kinds: cases 52 to 60 (ADR 0001, ADR 0002, ADR 0011)

| Case | Invariant |
|------|-----------|
| 52 kind-declared-at-run-time | A tenant declares a kind by a changeset, at revision 1; a later changeset writes an object of it, stored in canonical form (`1Ki` as 1024, `5s` as 5000). |
| 53 kind-wrong-type-each-construct | Each construct refuses a value that does not fit, naming object, field and code: string, int, bool, enum, quantity, reference, list, map, record, an unknown field. P0101 to P0106. The whole changeset is refused. |
| 54 kind-used-in-its-own-changeset | A changeset that declares a kind and writes an object of it is refused P0202, and the kind is not made. |
| 55 kind-compatible-change | A field with a default: the kind's revision 2, nothing rewritten (same revision and index), the field reads as its default, the object as of before shows its old shape. |
| 56 kind-type-change-needs-step | A type change with no migration step: refused P0508, the kind at revision 1. |
| 57 kind-convert-rewrites | A convert step rewrites every object of the kind, in two tenants, in the change's own entry; each keeps its writer; as of before, each shows its old value and type. |
| 58 kind-name-above-below | A kind name used above or below is refused P0207 (a child's kind, a root kind's name, a name below); a sibling may reuse it; an object in a child resolves its kind up the tree. |
| 59 release-kinds-refused | The kind that describes kinds (P0503), a decision kind (P0502) and a field the release's code reads (P0501) change only with a release. |
| 60 kind-ref-waits-and-resolves | A tenant kind's reference waits, resolves in its target's entry, lists the referrer, and refuses the target's delete (P0301). |

### quota: cases 61 to 70 (ADR 0022)

| Case | Invariant |
|------|-----------|
| 61 quota-at-limit-and-one-past | Workloads up to exactly the memory quota are admitted; one byte past is refused Q0201, naming workload and field. |
| 62 quota-delete-makes-room | At the limit a new workload is refused; after a delete of one that never ran the same workload is admitted. |
| 63 quota-child-within-parent | A child given more than its parent has left: Q0202; a parent's quota lowered below its use: Q0201. |
| 64 quota-none-no-limit | A tenant with no quota is not limited: 64 GiB admitted. |
| 65 write-budget-spent | A spent write budget refuses a write before its turn (Q0102, 429), nothing written, whoever writes; a delete is admitted. |
| 66 usage-charged-to-own-tenant | A changeset is charged once to its tenant, under its writer; a quiet tenant's usage does not move. |
| 67 write-budget-children-within-parent | Children's budgets that would total more than the parent's: refused at plan and apply, P0605. |
| 68 root-tenant-is-the-release-s | The root tenant object is the release's: no person sets the root's budget or quota (P0401). |
| 69 write-budget-spent-child-budget-admitted | A spent budget never refuses a change to a child's budget; the next refusable write is still refused. |
| 70 write-budget-allowance-spent | Deletes on a spent budget draw on an allowance of ten minutes of the budget; once it is spent a delete is refused Q0104, 429. |

### requests, history, core: cases 71 to 80 (ADR 0027, ADR 0002, ADR 0003, ADR 0008)

| Case | Invariant |
|------|-----------|
| 71 request-id-replay-after-other-writes | A request replayed after a later write changed its object returns the first answer and does not write the first content again. |
| 72 request-id-rejection-not-kept | A refused request is not recorded against its ID: the same ID with the content fixed is admitted, and a third send replays it. |
| 73 request-id-one-use-per-cluster | A request ID names one request in the cluster: the same ID in another tenant, or an apply under an approve's ID, is refused P0701. |
| 74 diff-one-tenant | A tenant's diff names each of its objects that changed, with old and new values, and nothing of another tenant's writes in the span. |
| 75 decision-kinds-not-written | A person's put of a placement, an instance or an outcome is refused P0206; a tenant cannot declare a decision kind (P0502). |
| 76 approval-stale-when-target-changed | Two changesets on one object conflict: an approval whose target changed since is refused P0702; the other write stands. |
| 77 approval-stands-after-unrelated-write | An unrelated write does not make an approval stale; it applies once, and again is P0702. |
| 78 approval-stale-after-recreate | An approval names identities: its target deleted and made again under the same name before apply gives P0702. |
| 79 delete-recreate-new-identity | A name made again after a delete is a new identity at revision 1; the old identity reads retired and its history ends there. |
| 80 referrers-by-name-and-id | Referrers are the same by identity and by name, name the field, and are empty once the referrer is deleted. |

### The second round: cases 81 to 89 (ADR 0001, ADR 0002, ADR 0004, ADR 0027)

Grown where the first round listed gaps. Each passes against the first build, on this branch's copy and on `main`'s at release 11, except case 86, which is written to an ADR line the first build does not meet.

| Case | Invariant |
|------|-----------|
| 81 referrers-paged | Referrers in pages of a limit: each page says whether more follow and where the next starts, the pages hold each referrer once, the total counts all on every page; a limit outside 1 to 1,000 or a start that is not a key is refused 400. |
| 82 seed-kind-field-change-refused | A person's change to a seed kind's field that no code reads (a value added to the secret kind's provider enum) is refused P0519 at plan and apply; the kind does not move. |
| 83 seed-kind-field-dropped-refused | The same field dropped by a drop step: refused P0519; the field stays. |
| 84 kind-change-writes-no-object-of-it | A changeset that changes a kind and writes an object of it is refused P0518; neither moves. |
| 85 approval-refused-after-kind-change | A kind changed between approve and apply: the approval is planned again in the new shape and refused (P0102); nothing is written. |
| 86 old-shape-input-converted-forward | After a rename, input in the old shape is converted forward through the stored migration (tag `adr`; the first build refuses it, P0101 and P0103). |
| 87 agent-writes-as-its-person | An agent's write has its person as writer, with the person's identity; the changeset names the agent; the person's own token then changes the object. |
| 88 agent-bounded-by-its-own-line | An agent holds what its own line grants: a reader agent of an admin person is refused a write (A0101) and reads. |
| 89 agent-applies-its-persons-approval | An approval for a named proposer is applied by the proposer's agent, the proposer the writer; another person's agent is refused P0704. |

Cases 82 and 83 send the secret kind whole, as the first build seeds it (version, versions, provider), since a put of a kind is the whole kind. On a release whose secret kind has other fields the put is refused for those too; the cases check only that P0519 is among the refusals, for the object `secret`, and that the kind does not move.

The task behind cases 01 to 20 asked for "a reference to a missing object is refused". The design does not refuse a person's reference to a missing workload: it waits, unresolved (case 06, as `scripts/stage1.sh` step 2 shows). A reference to a missing secret is refused at once (case 07).

### Releases 11 to 13: cases 90 to 107 (ADR 0002, ADR 0006, ADR 0008, ADR 0022)

What releases 11 to 13 added to the control plane and the API alone can show: declared files stored once, the files quota, `cut_off`, and the backup defaults.

| Case | Invariant |
|------|-----------|
| 90 file-content-stored-once | A declared file is stored once per tenant as a `file_content` named by the SHA-256 of its bytes in base32, given as text or as base64; the workload keeps path, mode, owner, size and a reference. |
| 91 file-content-redeclared-writes-nothing | The same files declared again, in either form, write nothing. |
| 92 file-content-shared | Two workloads share one content; it stays while either uses it. |
| 93 file-content-removed-with-last-use | The changeset that drops the last use removes the content in its own entry; it reads back as of before, and is a new object when declared again. |
| 94 file-content-kept-beside-unchanged-workload | A workload repeated as it is, beside one changed or deleted, still counts as a user of the content they share, in either order. |
| 95 file-content-person-write-refused | A person's put or delete of a `file_content` is refused P0409. |
| 96 file-content-reference-by-person-refused | A declared file that names a content or a size is refused P0409, the same for a content held or not. |
| 97 file-content-other-tenant-hidden | A tenant learns nothing of another's contents: plan says new, naming a digest and every read answer as for a missing one, and its apply stores its own copy. |
| 98 file-content-charged-to-own-tenant | Bytes another tenant holds count against this tenant's own quota: Q0203. |
| 99 files-quota-at-limit-and-one-past | The files quota admits its limit exactly, a shared content counted once; one byte past is Q0203; at the limit a content may be replaced. |
| 100 files-quota-lowered-below-held | A quota lowered below what is held removes nothing, refuses a new content and admits a removal. |
| 101 files-quota-not-down-the-tree | A files quota bounds its own tenant and not its children. |
| 102 declared-file-forms-refused | A file the node could not write (path, form, mode, user, number) is refused P0104 naming its sub-field. |
| 103 plan-names-file-contents-not-bytes | A plan names the contents the apply stores and removes, and lists none of their bytes among an object's fields. |
| 104 cut-off-values | `cut_off` is `stay` by default, marked so in a plan; `replace-now` is accepted; another value is P0105. |
| 105 cut-off-replace-now-with-mount-refused | `replace-now` with a mounted volume is refused P0108, whichever came last. |
| 106 backup-defaults-in-plan | `backup` on and `backup_every` 1h are shown as defaults, for a new volume and for one that stops declaring them. |
| 107 approval-stale-when-content-collected | An approval that relied on a content removed since is refused P0702. |

Every control-plane change of the three releases, and where it is checked. "Elsewhere" names the first build's script or test; a rewrite needs its own.

| Release | Change | Where |
|---------|--------|-------|
| 11 | `file_content`, one for each tenant and digest | cases 90 to 92, 97 |
| 11 | A content collected in the entry that drops its last use, and kept beside an unchanged user | cases 92 to 94, 107 |
| 11 | P0409, a person's write of a content | cases 95, 96 |
| 11 | `tenant.files` and Q0203 | cases 98 to 101 |
| 11 | What plan prints of a file, `GET /v1/files` | cases 90, 92, 97, 103 |
| 11 | The rules for a declared file (release 8's, now checked before the bytes are stored) | case 102; the 512 KiB total is not covered |
| 11 | The compiler lets a list of records gain a sub-field | store rule, elsewhere: `scripts/release-11-shapes.sh` |
| 11 | A file sent by digest, a content asked for once, R0115 reworded (protocol 15) | waits for the node half: only an agent's session shows it |
| 11 | No backup ordered while every workload that mounts the volume is held; the reads of `controller:backups`; the sign-in's read of `made`; a restore order's key identifier | waits for the node half: the controllers act on a node's reports |
| 11 | A workload placed on the node with the least declared memory placed on it | waits for the node half: needs two joined nodes |
| 12 | `cut_off`, its values and default, P0108 with a mount | cases 104, 105 |
| 12 | A replace-now workload placed again when its node's session expires; R0117's words | waits for the node half: needs a node that goes silent |
| 12 | `node_session` keys and endpoints, peers, callers, R0118 (protocol 16) | waits for the node half: an agent's Hello writes them |
| 13 | `backup_every` and `backup_keep` defaults | case 106 for `backup_every`; the platform in `rewrite/` has no `backup_keep` |
| 13 | A stored volume keeps the values it had when a default changes; a store carried forward in one finalize entry | store rule, elsewhere: `scripts/carry-forward.sh` (needs two releases' binaries) |
| 13 | The applier halts at a finalize entry above its release | store rule, elsewhere: `internal/store/finalize_halt_test.go` |
| 13 | Backup sets, `newest_set`, a set's period, a set restored whole (protocol 17) | waits for the node half: a set is of volumes a node has made |
| 13 | `backup now` and P0526 | case 205 for the refusals. Without a node every ask is refused, so a control plane that always refuses would pass it too: `rewrite/scripts/backups-control.sh` shows asks that are met |
| 13 | R0119, a removed call diagnosed | waits for the node half: the workload has to fail on a node |

### The platform's decided rules: cases 108 to 118 (ADR 0002, ADR 0014, ADR 0022, ADR 0033)

What the platform in `rewrite/` decides beyond the first build. The first build passes case 117 and fails the others, which carry the tag `adr` and say what it does instead.

| Case | Invariant |
|------|-----------|
| 108 default-stays-the-writes | A field nobody set keeps the default it was given after the kind's default changes and through a put that leaves it out; the object marks it and shows the default of today; a new object gets today's. |
| 109 default-stated-is-the-writers | A put that states a default's value is one write and makes the value the writer's own, though the value is the same; leaving it out after that gives today's default. |
| 110 default-of-an-added-field-kept | An object written before a field was added reads the default the field came with, also after that default changes. |
| 111 old-shape-warned-and-recorded | Input in an older shape is warned of (W0802), records the kind revision it was written in, writes nothing when repeated, and is not taken by an approval. |
| 112 old-shape-as-far-back-as-accepted | One incompatible change back is accepted, two are not until the kind says `accepts: 2`. |
| 113 old-shape-through-a-convert | Input before a type change takes the migration's convert step, its fallback included. |
| 114 plan-tells-nothing-of-a-name-outside | A tenant's plan of a reference to a root object has the same references, objects and hash before and after the root makes it. |
| 115 quota-of-a-parent-warned | A plan that makes a tenant draw on the memory quota above it warns (W0204). |
| 116 overcommit-said-in-the-plan | A node's `memory_overcommit` goes from 1.0 to 2.0, and the plan that raises it warns (W0120). |
| 117 declarations-and-sign-ins-not-written | A person's put of a `controller` is refused P0803 and of a `sign_in` P0408. |
| 118 command-and-environment-bounded | A workload's `command` and `env` take at most 256 KiB together as JSON; one byte past is refused P0111. |

### Found by the independent pass over the core: cases 119 to 122 (ADR 0004, ADR 0022, ADR 0027)

The first build passes all four; the platform's core did not, and no case said so.

| Case | Invariant |
|------|-----------|
| 119 tenants-nest-64-deep | A tenant 64 levels below the root is made, one 65 below is refused P0208, and a memory quota at the top counts a workload at the bottom (Q0201). |
| 120 approval-not-inherited | An approval made for a person who is then removed is refused to another added under the same name (P0704). |
| 121 approval-that-names-nobody | An approval that names nobody is its approver's: another admin is refused it (P0704). |
| 122 approver-who-lost-the-role | What an agent approved is refused (A0101) once the agent's token is removed, though its person is still an admin; what the person approved commits until the person's is removed too. |

### An agent and its person, the quota of tenants, and an approval's use: cases 123 to 128 (ADR 0022, ADR 0027)

Decided after the same pass. The first build fails them, and each says what it does instead (tag `adr`).

| Case | Invariant |
|------|-----------|
| 123 agent-of-a-reader | The agent of a person who only reads in the tenant cannot write there (A0101), though its own line says admin; it reads. |
| 124 agent-ends-with-its-person | Once the person's token is removed the agent writes nothing (A0101) and reads nothing (H0101), also when a person is added again under the same name. |
| 125 agent-bounded-in-each-tenant | What bounds an agent is what its person holds in the tenant asked for, by any of their lines there; a line in another tenant gives nothing. |
| 126 quota-of-tenants | A tenant with `tenants` holds that many below it, one with a quota of its own counted with that quota; one past is Q0204, and so is a quota below what is held. |
| 127 approval-used-once | An approval applied, and its object deleted: applied again it is refused (P0702). |
| 128 approval-names-agent-and-person | An approval an agent made has the person as its writer and holds the agent's name and identity. |

### What a node can take: cases 129 and 140 to 143 (ADR 0013, ADR 0029, ADR 0033)

The first build passes 129 and 143; the platform accepted a name in the first, which then cost the node its whole set. It fails the others by their codes or fields, and each says how (tag `adr`).

| Case | Invariant |
|------|-----------|
| 129 user-by-number | A workload's `user` that is not UID or UID:GID, such as `postgres`, is refused (P0104); numbers, and no user, are accepted. |
| 140 mount-and-scratch-paths-refused | A volume or a scratch folder where a node could not put it, or that meets another, is refused P0104 naming the entry; a scratch folder at `/run` is taken. |
| 141 secret-delivery-forms-refused | A secret's file that is not plainly below `/run/secrets/`, or could be written or run, and a variable that the loader or a runtime acts on, are refused P0104 naming the sub-field. |
| 142 outside-destination-forms-refused | A destination that is no DNS name of two labels, no IPv4 address or prefix and not `internet`, that is twice there, or that no instance reaches, is refused P0104. |
| 143 variable-that-begins-with-a-digit-refused | A variable in `env` begins with a letter or an underscore (P0106), as one from a secret does. Dots and hyphens after that are taken. |

### A tenant is deleted empty: cases 130 and 131 (ADR 0008)

The first build deletes no tenant (P0504), so it fails both (tag `adr`).

| Case | Invariant |
|------|-----------|
| 130 tenant-that-holds-an-object-kept | Deleting a tenant that holds an object is refused (P0410) and nothing is written. Emptied, it is deleted, and a tenant made again under its name holds nothing. |
| 131 tenant-that-holds-a-tenant-kept | Deleting a tenant with an empty tenant below it is refused (P0410), in a plan too; they go from the lowest up. |

### A node is deleted until it has joined: case 150 (ADR 0014)

The first build lets nobody write a node (P0402), so it fails the case (tag `adr`). A joined node's delete is refused (P0528); no request makes a node join, so `rewrite/scripts/node/control.py` shows that.

| Case | Invariant |
|------|-----------|
| 150 node-that-never-joined-deleted | A node that never joined is deleted, and one made again under its name is another, at revision 1. |

### A volume has one user: case 160 (ADR 0006)

| Case | Invariant |
|------|-----------|
| 160 pinned-volume-mounted-twice-refused | A second live workload that mounts a pinned volume is refused R0302, in a changeset of its own or beside the first, and nothing is written; a volume of its own is admitted. |

### What a change was made from: case 165 (ADR 0027)

| Case | Invariant |
|------|-----------|
| 165 write-made-from-another-revision-refused | A put or a delete that names the object and revision it was made from is refused P0529 when another write came between, in a plan too, and nothing beside it is written. |

### Secrets: cases 170 to 179 (ADR 0029, ADR 0027)

Written with the platform's sealed values. The first build takes a change of a secret in another form and refuses these requests, so it fails them all (tag `adr`). What a file, a log or a core could hold, a kill between the seal and the commit, and an older store beside newer values need the server's folder: `rewrite/scripts/secrets.sh` shows them.

| Case | Invariant |
|------|-----------|
| 170 secret-set-moves-what-reads-it | A secret set again makes one version and moves every workload that reads it, in the same changeset; one held at a version stays. The answer names each field and no value, and a workload put again keeps what it runs. |
| 171 secret-staged-version-moves-nothing | `stage` moves no workload. One that names the secret for the first time takes the newest; a change that names no field makes no version and moves the rest to it. |
| 172 secret-version-in-use-not-destroyed | A version that a workload is to run is not destroyed (P0545). Once nothing runs it, it is, and no workload is held at it (P0543). |
| 173 secret-fields-carried-set-and-left-out | A version has the fields of the one before, but for those the change sets or leaves out. A field that is not there is not left out (P0542), and a version has one or more (P0104). |
| 174 secret-read-only-by-its-writer | An object reads only a secret its own writer wrote (P0407), whichever is written first; only its writer changes a secret (P0401). One that asks for a field or a version that is not there, or for bytes in a variable, is told no more than that. |
| 175 secret-version-recorded-not-written | The version a workload runs is the platform's to record: an author who writes another is refused (P0544), one who sends back what was read is not, and a reference holds one (P0543 when it is not there). |
| 176 secret-change-that-breaks-a-reader | A new field that sets a variable twice (P0104), or one left out that a workload reads (P0542), refuses the whole change and names the workload. |
| 177 secret-request-id-makes-one-version | The same change with the same request ID answers as it did and makes no second version, also of generated values; the ID with another value is refused (P0701). |
| 178 secret-plan-writes-nothing | A plan says which version it would make and what would move, or why it is refused, and writes nothing. A name of the control plane's own secrets is refused in the root (P0546). |
| 179 registry-login-for-its-own-images | A workload names a registry only for an image at or below its address (P0108), which never changes (P0104). Another writer's workload may name it, but it reads only a secret of its own writer (P0407). A new password moves the registry and no workload. |

### What a declaration may change of a volume: cases 180 to 184 (ADR 0006)

| Case | Invariant |
|------|-----------|
| 180 volume-class-not-built-refused | A volume of a class that this release does not build is refused R0301, in a plan too, and nothing beside it is written. |
| 181 volume-size-free-until-made | While a volume has no place on a node its size may change, and the plan of its delete says nothing of data. |
| 182 volume-given-up-only-when-lost | `replacements` is raised only for a volume whose node said that its data is not there: for any other it is refused P0104, in a plan too. |
| 183 volume-made-again-is-another | A volume deleted and declared again under its name is another one, and what mounts the name refers to the new identity. One that is mounted is not deleted (P0301). |
| 184 volume-replace-of-the-one-before-refused | A raise of `replacements` made from a volume that has since been deleted and declared again is refused P0529, and the new one is not touched. |

The rest needs a node that has made the volume: that its size and class stay (P0525), that its data is set aside with an end, what the plans say of the data, and a delete and a new declaration under one name while the node is silent. `rewrite/scripts/node/controllers.py` shows them with a node that is no machine, and `rewrite/scripts/node/volumes.sh` with a real one.

### What a person reads: cases 190 to 198 (ADR 0017, 0022, 0023, 0025, 0028, 0030)

What can be asked with no node. The first build answers the same questions by other routes, or in text, and fails them all (tag `adr`).

| Case | Invariant |
|------|-----------|
| 190 views-of-another-tenant-hidden | Explain, problems, a page, output and outcomes of another tenant get the bytes that a missing one gets (H0101, 404). |
| 191 why-a-workload-does-not-run | A workload that no node can take has one problem, R0120, with its needs as values, what it declares and 72 MiB beside it; problems, explain and the outcome say the same, and explain names what each controller waits for. |
| 192 outcome-at-the-commit | A changeset has an outcome for each object it wrote, and a kind that nothing acts on has converged at its commit. |
| 193 views-as-of-now-alone | Explain, problems and a page are of now: a question for an earlier index is refused (A0400). |
| 194 what-if-is-the-roots | What would come of a node's loss is told to who reads the root alone (A0101), the same for a node that is there and one that is not. |
| 195 output-of-what-never-ran | The output of a workload that has run nowhere is H0102, and of one that is not there H0101. |
| 196 sign-in-before-a-relayed-port-warned | A route that signs people in to a port on IPv4 alone is warned of (W0110), whichever of the two is written last. |
| 197 digest-when-asked-for | The status has the store's digest only when the question asks for it. |
| 198 sign-in-before-a-called-workload-warned | A route that signs people in to a workload that other workloads call is warned of (W0220), whichever of them is written last. |

### A name belongs to one route: cases 200 to 202 (ADR 0025, ADR 0022)

| Case | Invariant |
|------|-----------|
| 200 host-routed-once-in-the-cluster | A second route for a host is refused R0203 in any tenant. Who may not read the other tenant gets the same rejection whichever tenant it is, and once that route is gone the host is free. |
| 201 apex-of-a-domain-is-the-roots | A tenant's route at the apex of a domain is refused R0214 whatever the domain's `records` say; the root's is accepted. |
| 202 sign-in-host-not-routed | A route at a gateway's sign-in host is refused R0209, and a sign-in host that a route has R0702. |

### The backup target, and an ask for a backup: cases 203 to 205 (ADR 0006, ADR 0022)

Case 204 leaves the target in place when other tenants still have volumes that are backed up. It is the same target each time, so a second run is not in its way.

| Case | Invariant |
|------|-----------|
| 203 one-backup-target-over-tls | A cluster has one backup target, named `default` (R0902), at an https address (R0903). |
| 204 backup-target-in-use-kept | The target is not deleted while a volume of any tenant is backed up to it (R0904). |
| 205 backup-now-that-comes-to-nothing-refused | An ask for a volume that no run would take is refused P0526; one of who may only read there A0101, and one of who may not read there H0101, as for a volume that does not exist. |

What a run holds, what its record names and who is told of it need a node that carries runs out: `rewrite/scripts/backups-control.sh` shows them with one that is no machine.

### A volume in the place of another, and a hold: cases 206 to 208 (ADR 0006, ADR 0008, ADR 0022)

What a restore does is shown by `rewrite/scripts/node/restore.sh`, which has a node and a target.

| Case | Invariant |
|------|-----------|
| 206 volume-replaced-as-it-was-read | `replace` ends the volume that was read and makes another under its name, in one entry. Without `made_from` it is refused P0203, with another revision P0529, and P0301 while a workload that refers to the volume is not in the changeset. |
| 207 volume-replaced-by-who-may-write | Who may only read a volume is refused its replacement, and what a restore of it would do: A0101. Who may not read it is told H0101, as for a volume that does not exist. |
| 208 hold-is-lifted-by-name | A put that leaves out the hold of a workload that is held is refused P0523, and one that says `hold: none` lifts it. |

A controller's decisions, a node's capacity and a release's finalize are not reached by a request. `ng-server`'s test `core` tests them (`rewrite/crates/ng-server/tests/core`).

### Against the ADRs

Fifty cases are written against an ADR line the first build fails, and carry `follows`, `known_failure` and the tag `adr`, so a run that lists the other tags leaves them out. Cases 108 to 116, 118, 123 to 128, 130, 131, 140 to 142, 150, 165, 170 to 179, 181, 184, 190 to 198, 201 and 205 to 207 are in the tables above. The first was:

- **Case 86.** ADR 0002: "A source behind a migration is told, not overridden. The kind revision names the oldest shape it accepts. Input in an accepted older shape is converted forward through the stored migrations, with a warning". The first build names no oldest shape and refuses old-shape input (P0101, P0103). Case 111 checks the warning.

Every other case passes against the first build, but for 200, 202 and 208, which were not run on it. Where the design is silent, a case records what the first build does, and a rewrite may choose otherwise:

- **Case 54.** A kind and an object of it in one changeset are refused; ADR 0001 and ADR 0002 do not say whether a changeset may use a kind it declares.
- **Cases 37 and 38.** An expired token gets 403 and a removed one 401, both A0100. ADR 0022 names the code, not the status, so case 37 does not check the status.
- **Case 49.** The reply to an approve gives an identity for each object it would insert, and the apply of the approval makes a different one. ADR 0027 does not say what the identities in an approve's reply are; the case reads the identity from the apply's reply.
- **Cases 87 to 89.** The first build gives an agent a token line of its own, with its own role and tenant, and the cases record that: an agent holds what its line grants, not all its person holds. ADR 0022 decides that its person bounds it too, which cases 123 to 125 check.
- **Case 95.** Deleting a content in use also gives P0301 on the first build; the case checks only that P0409 is among the refusals.
- **Case 103.** The first build's plan also carries its canonical form, which holds the bytes; the case checks the listed fields. How a plan words what it leaves out is not checked.
- **Codes.** Every code a case checks is the first build's numbering. A rewrite keeps the codes or maps them in the runner.

## What is not covered

Each item is left out for the reason given. None is a case written and dropped.

**Needs a node, a clock, or something out of scope:** a reference to a retiring object and a retiring referrer listed as retiring (a workload with no node retires in its delete's entry, so nothing holds it in retiring); a delete and recreate with a late report from the old instance's node (ADR 0008); outcomes and the facts decisions copy (ADR 0003: decisions need controllers acting on nodes), and what explain, what-if, a workload's page and its output say of a node: `rewrite/scripts/views.sh` shows them on fake nodes; routes, gateways being served, sign-in, certificates, DNS, images, and backups but for a volume's declared fields (case 106); a route's host refused as "a route in another tenant" (R0203: a route object with a domain, close to the gateway's scope, not built).

**Needs a step the format lacks:** two writers racing for the last quota slot, a retry while the original is in flight, a reply lost after commit, a leader change between proposal and commit (ADR 0027): the runner sends one request at a time. A subscription checked change by change, and the fifth subscription of one actor refused: the runner reads no stream. A token removed while its write waits in the queue (`POST /v1/test/hold`, test hooks and two requests at once). The fair queue's bound and Q0101 (over its share): timing under load. For the platform, `ng-server`'s test `core` removes a token while its write waits, and `rewrite/scripts/fair.sh` tries the queue under load.

**Possible, not built in the time:** a referrer list longer than the default page of 500 (case 81 pages seven referrers by a limit); a person adding a field to a seed kind, which is allowed and would make that person the seed kind's writer on a server every later case shares; an agent's request IDs, scoped to the agent and not its person; usage's exact charge (the entry's size plus 1,024 bytes; the API shows the total, not the entry's size); the seed itself (`GET /v1/kinds` at revision 1: release-specific); `GET /v1/check/outcomes`; a crash during a kind change (an ADR 0002 scenario). A kind change racing an apply is covered only in sequence, as an approval made before the change and applied after it (case 85).

## What could not be expressed

Each item is a finding for the rewrite. The API was not changed to fix any of them.

1. **A refusal's details are words.** A rejection carries `code`, `object`, `field` and `message`. Whatever else the scripts check is only in `message`: P0301's referrer (its kind, name, identity, tenant, and the field path such as `sources[0].volume`); P0401's current writer; P0701's first index; P0702's changed field with the old and new identities; P0704's proposer; P0601's and P0604's counts and budgets. Only R codes carry `facts`. A case can check that the delete was refused P0301 for target `api`; it cannot check that the refusal names `web`.
2. **Refusals outside admission carry their code only in the error text.** The body is `{"error": "error[A0100] ..."}` with no code field for A0100 (no, unknown, removed or expired token), A0101, Q0101 (over its share, 429), Q0102 (budget spent, 429), R0101 (read budget, 422), H0101 (not found, 404) and a bad request (400). The runner reads the code from the head of the text, so the cases check it; a rewrite should give it a field.
3. **Unknown keys in a request are ignored.** A change carrying `"tenant": "other"` is written to the request's tenant (case 12). That a changeset writes one tenant holds only by the request's shape; the API cannot refuse a changeset that tries to write two, so case 12 does not check the outcome.
4. **A plan and an apply refuse differently.** A refused plan answers 200 with rejections; a refused apply answers 409. A plan says `retire` where the apply's reply says `retired` (or `retire` when the object waits). The runner and case 15 have to know both.
5. **One index, two forms.** Objects and replies give an index as `"1.15"` (generation and counter); the status figure `last` is the counter alone, a number. An apply that changes nothing answers index `"0.0"`, which is no index.
6. **Crashes, restarts and the log.** Stage 1's crash points, kill -9, the rebuild from a snapshot, a damaged page found at start, sealed log segments, `log verify`, `log read`, retention and the refusal of an old format need the server process, its directory or its standard error. `POST /v1/test/crash` arms a crash point through the API, but the restart that shows the replay is outside it.
7. **A client that leaves mid-request.** Stage 1 step 4 (`apply --abandon-after`) needs a client that drops its connection; the format has no step for it.
8. **Tokens are made outside the API.** A second actor, a scoped token, a reader, an expiry and a removal all need a line in the server's token file, by design (ADR 0022: only enrolment writes actors and grants). The runner calls a token maker for them (above); everything else a case does is a request.
9. **The server's configuration.** The schema budget (P0601), the tenant budget (P0604), log segment size and retention are server flags at start; a case cannot set them. The platform's tenant budget is not set at all, and a case that filled a store with 20,000 tenants would refuse every case after it. `ng-server`'s test `core` checks it, with the limits of one changeset (P0602, P0603), whose cases would be a thousand changes long.
10. **The store's own checks.** `nextgen debug conformance` crafts commits that admission never proposes (a wrong previous revision, a reused identity or name) and checks reader pools, nested reads and rebuild after an unclean exit, in process. The status figures `failed_prev`, `failed_identity` and `failed_name` are visible, but no API request makes them move.
11. **Timing under load.** Stage 1 step 10 (a runaway writer must not delay another) needs a load generator and a timing bound; the format checks values, not times.

## Limits

- The runner reads the API's JSON shapes as the first build gives them: `rejections[].code`, the `error[CODE]` head, `objects[]`, `refs[]`, the status figures. A rewrite with other shapes needs an adapter in the runner, not new cases.
- `store.last` moves when a controller writes a decision or enrolment writes actors and grants. The 750 ms wait before the test, and the runner's wait after removing a case's tokens, lower the chance that one lands between the two reads; cases 21 to 80 use `tenant.changesets` and `object.index` instead. In one run in reverse order, before the runner waited for removed tokens, case 59 (then numbered 53) failed once on `store.last`; it no longer reads it.
- Cases 11 and 42 leave a domain and a gateway in the root tenant only if their after steps fail; they delete what they made. Every case's tokens are removed when it ends.
- Cases 37, 38, 50 and 51 wait for an expiry or a removal to take effect: 14 s of the run in `wait_ms` steps, besides the runner's own waits for enrolment.
- Single short runs on one laptop, against one control plane of one member: the whole suite against a fresh server, twice in a row and once in reverse order against one server.

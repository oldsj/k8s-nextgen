# Conformance cases

The store's first-stage invariants as data, checked through the control plane's HTTP API alone. A rewrite in another language can run these cases against its own control plane without the Go build and without matching any sentence a command prints.

```text
cases/*.json   one case per file
main.go        the runner: Go standard library only, a module of its own
run.sh         builds the first build, starts a control plane in a temporary folder, runs the cases, stops it
```

```sh
experiments/conformance/run.sh                          # every case; last line CONFORMANCE PASS n/n or FAIL
experiments/conformance/run.sh cases/09-*.json          # some cases
go run . -addr http://127.0.0.1:PORT -token-file TOKEN cases/*.json   # against a running control plane
```

The runner imports none of the first build's packages and runs no `nextgen` command. `run.sh` uses `nextgen` only to build the server, make one admin token and start the server. The runner takes a base address and a token. It gives each case fresh tenants of its own, so cases do not see each other and can run against a control plane that holds other data. For each case it prints `PASS` or `FAIL`, and under a failure each figure that differed, with what it got and what it wanted.

## The format

A case is one JSON object. Unknown keys are refused, so a typo fails to load rather than checking nothing.

```json
{
  "case": "delete-depended-refused",
  "invariant": "A delete that would leave a dangling reference is refused.",
  "tenants": ["a"],
  "setup": [STEP, ...],
  "test": STEP,
  "after": [STEP, ...],
  "expect": {"outcome": "refused", "codes": ["P0301"], "objects": [...], "indexes": [...], "figures": [...]}
}
```

- **`tenants`**: names of fresh tenants. The runner makes each under the root before the setup, with one apply of a `tenant` object. In the file, `{t:a}` stands for tenant `a`'s path and `{run}` for a token unique to this case in this run (for names in the root tenant). Each tenant's creation reply is saved as `tenant_a`.
- **A step** is one HTTP request: `method`, `path`, `query` (a map), `body` (any JSON). `save` keeps the reply's JSON under a name. A setup or after step must be accepted unless its `outcome` says `refused` or `any`.
- **`test`** is the request under test. Its reply is saved as `test`.
- **`after`** steps run after the objects are checked. Their replies feed `figures`, and they may clean up what a case left in the root tenant.
- **References to saved replies.** A JSON string `"$NAME.PATH"` anywhere in a step or an expectation is replaced by the value at that path: `$test.objects.0.id`, `$s.index`. A path element is a key, a list position (`-1` is the last), or `name=VALUE`, the first list element whose `name` is VALUE. `"$new:NAME"` is a fresh identity, made once per name in the case (for request IDs).

### The expected outcome

Every expectation is a named figure. None is a sentence.

- **`outcome`**: `accepted`, `refused`, or `any` (the invariant does not depend on it). A reply is refused when its status is 400 or above, or when its body lists `rejections` (a refused plan answers 200 with its rejections).
- **`codes`**: the diagnosis codes of the refusal's rejections, compared as a set.
- **`objects`**: each `{tenant, kind, name}` read with `GET /v1/object`, now or `at` an index. `exists` (default true), `id`, `state`, `fields` (each named field's value, in the authored form the API shows) and `refs` (the exact set of references: `field`, `pos`, target `name`, and `target`, the identity it resolves to, or null while it does not).
- **`indexes`**: figures read just before and just after the test. `store.last` (the status figure `last`), `tenant.changesets` (how many changesets a tenant has) and `object.index` (the index of an object's current revision). `moves` says whether it must change; `by` says by how much, for a count. Before the first read the runner waits until `last` holds still for 750 ms, so a controller's decision from the setup does not land between the two reads.
- **`figures`**: a path into a saved reply and the value it must `equal` (a literal, or a `$` reference), or a list that must be the `same_as` another, compared as a set of the given `keys`.

## What the cases cover

| Case | Invariant |
|------|-----------|
| 01 whole-refused-field | Two objects, one missing a required field: refused P0101, neither written, no index moves. |
| 02 whole-accepted | Two objects commit together: one changeset, two outcomes, the reference between them resolved. |
| 03 whole-refused-twice | One object named twice: refused P0201, nothing written. |
| 04 whole-refused-delete-missing | A put beside a delete of a missing object: refused P0205, the put not written. |
| 05 whole-refused-update | A refused changeset leaves an object it would have updated as it was: same fields, same index. |
| 06 ref-missing-waits | A person's reference to a missing workload is accepted and shows unresolved. |
| 07 ref-missing-secret-refused | A reference to a missing secret is refused P0501. |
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

The task asked for "a reference to a missing object is refused". The design does not refuse a person's reference to a missing workload: it waits, unresolved (case 06, as `scripts/stage1.sh` step 2 shows). A reference to a missing secret is refused at once (case 07).

## What could not be expressed

Each item is a finding for the rewrite. The API was not changed to fix any of them.

1. **A refusal's details are words.** A rejection carries `code`, `object`, `field` and `message`. Whatever else the scripts check is only in `message`: P0301's referrer (its kind, name, identity, tenant, and the field path such as `sources[0].volume`); P0401's current writer; P0701's first index; P0702's changed field with the old and new identities; P0704's proposer; P0601's and P0604's counts and budgets. Only R codes carry `facts`. A case can check that the delete was refused P0301 for target `api`; it cannot check that the refusal names `web`.
2. **Refusals outside admission carry their code only in the error text.** The body is `{"error": "error[A0100] ..."}` with no code field for A0100 (no or unknown token), A0101, Q0101 (over its share, 429), R0101 (read budget, 422), H0101 (not found, 404) and a bad request (400). A case can check the status, not the code.
3. **Unknown keys in a request are ignored.** A change carrying `"tenant": "other"` is written to the request's tenant (case 12). That a changeset writes one tenant holds only by the request's shape; the API cannot refuse a changeset that tries to write two, so case 12 does not check the outcome.
4. **A plan and an apply refuse differently.** A refused plan answers 200 with rejections; a refused apply answers 409. A plan says `retire` where the apply's reply says `retired` (or `retire` when the object waits). The runner and case 15 have to know both.
5. **One index, two forms.** Objects and replies give an index as `"1.15"` (generation and counter); the status figure `last` is the counter alone, a number. An apply that changes nothing answers index `"0.0"`, which is no index.
6. **Crashes, restarts and the log.** Stage 1's crash points, kill -9, the rebuild from a snapshot, a damaged page found at start, sealed log segments, `log verify`, `log read`, retention and the refusal of an old format need the server process, its directory or its standard error. `POST /v1/test/crash` arms a crash point through the API, but the restart that shows the replay is outside it.
7. **A client that leaves mid-request.** Stage 1 step 4 (`apply --abandon-after`) needs a client that drops its connection; the format has no step for it.
8. **More than one actor.** The runner holds one token. Writers (P0401), agents acting for a person, approvals for a named proposer (P0704) and a scoped token need several, made by `nextgen token add` on the server's machine; the token file is not reachable through the API.
9. **The server's configuration.** The schema budget (P0601), the tenant budget (P0604), log segment size and retention are server flags at start; a case cannot set them.
10. **The store's own checks.** `nextgen debug conformance` crafts commits that admission never proposes (a wrong previous revision, a reused identity or name) and checks reader pools, nested reads and rebuild after an unclean exit, in process. The status figures `failed_prev`, `failed_identity` and `failed_name` are visible, but no API request makes them move.
11. **Timing under load.** Stage 1 step 10 (a runaway writer must not delay another) needs a load generator and a timing bound; the format checks values, not times.

Not built yet, though the API can express them: the seed (`GET /v1/kinds`: 22 kinds at revision 1), `GET /v1/check/outcomes` after the applies, a retired object read by identity, `GET /v1/history` and `GET /v1/diff`.

## Limits

- The runner reads the API's JSON shapes as the first build gives them: `rejections[].code`, `objects[]`, `refs[]`, the status figures. A rewrite with other shapes needs an adapter in the runner, not new cases.
- `store.last` moves when a controller writes a decision. The 750 ms wait before the test lowers the chance that one lands between the two reads; a case where a decision is likely uses `tenant.changesets` instead (case 11).
- Case 11 leaves a domain and a gateway in the root tenant only if its after steps fail; they delete what it made.
- One short run on the laptop, against one control plane of one member.

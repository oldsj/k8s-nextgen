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

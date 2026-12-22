# Release 11: declared files stored once, and every other seed change gathered

Release 10 is closed: an install that keeps its store took it. So any change to the seed is now release 11, and release 11 must carry a release 10 store forward ([carry-forward.md](carry-forward.md)). Seed changes are gathered into as few releases as possible, so this plan decides, once, everything release 11 holds, before anything is built.

It has three parts. Part 1 is the piece the goal in force names next: "declared files stored once by digest (before pages multiply)". Part 2 lists every other line a builder named as needing a seed or protocol change, each in or out. Part 3 is the build and the raise.

It was written on 12 December 2026 at commit `4663769`, release 10, node protocol 14. No code was written for it. Every "today" below was read from the code at that commit, and the place is named. One measurement was run, on a laptop with a fake node, and is given with what it does not show. Codes written `P0409`, `Q0203`, `R0117` and `R0118` are **placeholders**: no code was allocated. Release 11 and node protocol 15 are the next numbers; the supervisor gives them.

## Part 1. Declared files stored once by digest

### What happens today, checked against the code

| What | Where | Fact |
|---|---|---|
| A workload's files are inline in the workload | `internal/kinds/seed.go`, `fileRecord`, `workload.files` (field 17) | A list of records: `path`, `text` or `base64`, `mode`, `user`. One file is bounded by the type: 524288 characters of text or 699052 of base64 |
| A workload's cap | `internal/nodeproto/filerule.go`, `internal/admission/files.go` | 64 files, 512 KiB in all once decoded, refused at plan (P0104) and again by the node |
| The placement copies them | `seed.go`, the placement kind's `copies`; `internal/admission/decide.go` | Admission copies `workload.files` into `placement.files` from the workload revision it reads, whatever the controller's row says. Every placement generation is a new placement object |
| An update carries the old value | measured below | A put that changes a file writes the whole `files` field twice to the log: the old value and the new |
| History keeps every version | the store's `h_` table of each kind | Every revision of a workload and every placement is a whole row in history. The store has no history horizon: nothing in `internal/store` removes a history row (read, not run) |
| Earlier placements stay | measured below | After three generations each, all thirty placement rows were still live rows in the placement table, each with its copy of the files |
| What a node is sent | `internal/view/read.go` (`nodeFiles`), `internal/session/files.go` | Every file of every instance on the node, decoded and sent as base64, in every assignment set. One set is one frame of at most 4 MiB less 64 KiB (`AssignBudget`, 4128768 bytes), so a node carries about 3 MiB of declared files, about five workloads at the cap |
| Past the frame | `session/files.go`, `fitFrame` | The instance newest to the node is sent no files and does not start; R0115 opens on its workload; plan warns |
| An agent below protocol 12 | `session/files.go`, `filesForVersion` | It is sent a delivery that refuses the start in place of the files |
| One changeset | [home-cluster.md](home-cluster.md), "Build log: 1.2", fix round | At most 8 MiB: eight workloads at the cap were accepted in one, twenty refused |
| What the design says | `docs/design.md`, "Configuration files are part of the workload" | "Storing content once by digest, and sending a node only what it lacks is the intended correction; it is not built and not decided." This plan decides it |

So a workload at revision R with G placement generations holds, of each file: in the log about 2R - 1 copies from its puts and G from its placements; in the store's tables one current copy, R in the workload's history, and 2G in the placements and their history.

### Measured once

On a laptop, a throwaway store, one fake node, the tree's binary at `4663769`. A script of the plan's own, not in the tree, applied ten workloads in one tenant, each with one text file of 204800 bytes that does not repeat, and waited for each to converge on the fake node. Three runs, each a single run:

| Run | What was applied | Bytes of file content | Log segment | `state.db` | Both, less the run with no files | For each byte of content |
|---|---|---|---|---|---|---|
| A | each page applied three times, its file changed each time | 6,144,000 declared in all; 2,048,000 live at the end | 16,722,042 | 21,676,032 | **36.9 MB** | 6.0 bytes stored for each byte declared; 18 for each live byte |
| B | each page applied once, then restarted twice by a change to another field | 2,048,000, never changed | 8,529,149 | 21,676,032 | **28.7 MB** | 14 |
| none | the same thirty applies with no file | 0 | 335,403 | 1,155,072 | - | - |

Sizes are after a clean stop. While the server ran, the database's write-ahead file held about 10 MB more in runs A and B.

Where run A's bytes are:

- **The log, 16.4 MB more than with no files.** The workloads' changesets are 10.28 MB: the first put carries the file once, each later put carries the old file and the new. The placements are 6.22 MB: one copy for each generation.
- **`state.db`, 20.5 MB more.** The workload table holds 2.06 MB (the ten live rows). The workload's history holds 6.17 MB (thirty revisions). The placement table holds 6.17 MB (thirty rows, all live). The placement's history holds 6.17 MB.

Run B is the case that grows without anyone changing a file: the two restarts added 4.1 MB to the log and 8.2 MB of placement rows and history, and the workload's history took a whole copy of the unchanged files at each revision.

The fake node printed 255 file lines in each run. It prints every file it holds each time the set of files it is sent changes, so thirty distinct files were carried in sets at least 255 times: 52 MB before base64. That is a lower bound; sets sent for other reasons are not counted.

**Not shown by this:** a real node; more than one tenant; files as base64; what a snapshot of the log gives back; a workload that fails and restarts on its backoff (the fix round of 1.2 measured 6 MB in two minutes for two such workloads).

### What it should cost instead

A content stored once costs the store three copies in this build: its insert in the log, its row, and its row in history. Nothing more is written when a workload that uses it restarts, when another field of the workload changes, or when a second workload in the tenant declares the same file. Run B should come to about 6 MB in place of 28.7, and run A to about 18 MB in place of 36.9. Slice F1's script measures both again and fails above a bound (Part 3).

### Decisions

Each is **new: for the owner to overturn**, and says design or code.

#### 1. The bytes are held by a kind of their own, in the store. **Design.**

- **A. A declared kind, `file_content`, one object for each distinct content.** Its fields: `sha256` (the digest of the decoded bytes, 64 hex digits, required), `size` (bytes, required), and one of `text` and `base64`, as the first declaration gave it. It is in the store, so it is in the log, in history, in an as-of read, in the store's backup and in a restore, with no new mechanism.
- **B. A folder of files beside the store, named by digest,** as the sealed secrets file sits beside it. The log would carry digests only. Rejected: a second place that the store's backup, a restore, a later second member and an as-of read would each have to learn, and a write that is not in the changeset's transaction.
- **C. Keep the bytes in the workload and stop copying them to the placement.** The placement would name its workload's revision and the session would read the files as of it. It removes the placement's copies, about half of run A. Rejected: a changed file still writes old and new, a restart of the control plane's reads still loads every file with every workload, and two workloads still hold two copies.

**Recommended: A.** Cost: three copies of each content in the store's files, where B would hold one; and the bytes of a content that is no longer used stay in history and in the log, as every revision of every object does, until the store has a history horizon. It is not the design's artifact: an artifact is large data in the artifact registry, which is not built. A file's content stays capped at 512 KiB.

The kind's name is the plan's. `content` and `file` are the other candidates; `blob` is on the glossary's Avoid list.

#### 2. One copy for each tenant, never shared across a tenant line. **Design. Isolation.**

A content object lives in the tenant of the workload that declares it. A reference resolves in the referrer's own tenant, as every reference but the four root-only kinds does (`internal/admission/refs.go`), and a child tenant holds its own copy.

- **What a tenant can observe of another tenant's files: nothing.** Its plan of a file another tenant holds says "new", because plan reads only its own tenant. Its write budget is charged the same. Its token gets the not-found answer for the other tenant's object, by name and by identity, as for any object (ADR 0022). Knowing a digest gives no way to refer to another tenant's content.
- **On a node** the agent keeps fetched content in a folder for each tenant (decision 9), so a start in one tenant is not made faster by another tenant's file.
- **Rejected: one copy for the cluster.** It saves the second copy when two tenants declare the same file. It costs a rule for what plan, the write budget, the quota and the time of an apply may show, since each can say "someone already holds this"; a reference that resolves outside the tenant; and a delete that must count referrers in tenants the writer cannot read. A home cluster's pages sit in one tenant or a few.

Cost: the same file in two tenants is stored twice.

#### 3. The object's name is the digest in base32. **Code.**

An object's name is at most 63 characters of lower-case letters, digits and hyphens (`internal/kinds/validate.go`), and a SHA-256 in hex is 64. The name is the digest's 32 bytes in lower-case base32 without padding: 52 characters. The `sha256` field holds the hex, and plan, view and the fake node print the hex, as today, so a person compares with `shasum` and never types the name. The turn computes both from the bytes; a declared digest is never trusted.

Rejected: the first 63 hex digits as the name. It can be read against `shasum`, but it is a digest cut short used as a name. Rejected: a longer name for one kind.

#### 4. A file refers to its content by a typed reference inside the file record. **Code.**

`workload.files` and `placement.files` keep their record, and the record gains two sub-fields, last: `content`, a reference to `file_content`, and `size`. A stored file then holds `path`, `mode`, `user`, `content` and `size`, and neither `text` nor `base64`: about 150 bytes.

- **The workload's reference is a dependency reference,** stored and indexed by target like a mount's reference to its volume. So "which workloads use this content" is a lookup (`nextgen referrers`), and a delete of a content that a live workload uses is refused (P0301).
- **The placement's copy is copied by admission as today,** by the same `copies` entry, so the kind's `copies` does not change. It is a name, not a stored reference: a decision's row writes only its belongs-to reference today (`internal/admission/decide.go`), and this plan does not change that. A generation is a placement, so it refers the same way.
- **Rejected: a second field beside `files`,** a list of references by position. The placement would have to copy it, and a change to a kind's `copies` is refused by the release compiler (P0512).

Cost: the release compiler must learn one more compatible change, a list of records that gains a sub-field that is not required (decision 11). Today it refuses that with P0508.

#### 5. Content is collected: removed in the entry that drops its last use. **Design.**

Deletion is both refused and collected. A content that a live workload refers to cannot be deleted. A content that no live workload refers to is deleted by the turn itself:

- **A put that changes a workload's files** deletes, in the same entry, each content the old revision used that no live workload in the tenant uses after the changeset. Nothing holds it then, so the entry carries its retire and its tombstone, as a person's delete does.
- **A delete of a workload** deletes its contents the same way. The retiring workload keeps its references until its tombstone, so each content waits for the workload and goes after it, by the retirement controller, as a volume deleted with its workload does.
- **A rollback** is the old declaration applied again. Its content is written again if it was removed.

What "removed" gives back in this build: the object is gone from lists, from the quota and from the name. Its bytes stay in history and in the log. What the store's tables give back at a tombstone was not measured.

Options not taken: never collect, and let a person delete (`P0301` guards a used one), which fills the quota with dead content; keep the last unused revision for a rollback, which doubles what an edited page holds.

Cost: a rollback after a change writes the old content to the log again. And one window, for an agent below protocol 15 only: between a put that removes a content and the instance's next generation, an assignment set built for the old generation cannot carry the removed file, so that generation, if it restarts in that window, does not start. The next generation follows as soon as the instances controller decides it. An agent at 15 holds the file by digest and is not affected.

#### 6. The turn does it; a person still declares content inline. **Code.**

A declaration does not change: a file is a path and its `text` or `base64`. At the start of its evaluation the turn expands the changeset: for each workload put it hashes each file, adds a put of the content object when the tenant holds none of that name, rewrites the file to its reference and size, and adds the deletes of decision 5. Then evaluation runs as for any changeset, so references, the plan's lines, the write budget and the entry are the ordinary ones.

- A person's own put or delete of a `file_content`, and a file that sets `content` or `size`, are refused (`P0409`), as a `sign_in` is written only by its command (P0408). So a content object's name is always the digest of its bytes.
- The writer rule (P0401) does not apply to the kind: a content has one writer in the store, and a second person who changes the workload would otherwise be refused the delete of what the first wrote. What protects a content in use is its reference.
- Rejected: the command line splits the files out before it posts. A caller of the API that sends inline content would then store it inline.

Cost: a changeset's entry holds rows the person did not write. Plan names each one (decision 7).

#### 7. What plan and view print. **Code.**

Plan keeps today's lines under a workload: each file's path, size, SHA-256, mode and owner, both digests of a changed file, the total against the cap, and never a file's content. It adds:

- after each file, `stored: new, N bytes` or `stored: already in this tenant`;
- a line for each content the changeset removes: `content sha256 H, N bytes: no longer used, removed`;
- one line for the tenant: bytes of content after this changeset, of its quota;
- for a workload carried from release 10 that still holds its files inline: `files stored inline since release 10; stored once at their next change`.

`view workload` lists the files with their digests. `get workload --field files` prints references, not content. A new read-only command, `nextgen files --tenant T`, lists the tenant's contents: digest, size and how many files use each. A person who may read the tenant reads a content with `get file_content NAME`, as they read it inside the workload today.

#### 8. The limits. **Design.**

- **One file:** 512 KiB once decoded, as today, by the content kind's own types.
- **One workload:** 64 files and 512 KiB in all, as today. Both are plan's, not the seed's, so they can be raised later with no release, once protocol 15 has removed the frame's bound.
- **One tenant: a quota, `tenant.files`,** a quantity of bytes, default `64Mi`, at most 1 GiB. It counts the distinct contents the tenant's live workloads use after the changeset, each once. A changeset that would pass it is refused at plan (`Q0203`), naming the bytes held, the bytes asked and the quota. Each tenant has its own; a parent's quota does not bound its children's.
- **Rate:** the tenant's write budget, unchanged. A new content is charged once, to the line that wrote it.

Options not taken for the quota: none (the store's disk is then bounded only by the write budget's rate); a fixed figure in code (a second release to make it a field); the memory quota's tree, where the nearest tenant with a quota holds the sum of those below. The tree is the model two tenants built; it is more code than a prototype's file quota needs, and it is the choice to make if the owner wants one rule for both.

Cost: a tenant that makes a child sets the child's files quota, up to 1 GiB, whatever its own: a tenant at files 0 made a child at 1Gi with its own token and stored bytes there. A tenant cannot raise its own quota (A0101), and a child given none holds the default, 64 MiB. The files quota does not bound a tenant that makes a child; to bound it, the quota would be counted down the tree as the memory quota is: not built.

#### 9. A node is sent digests and asks for what it lacks: node protocol 15. **Design.**

- **A. The session resolves each reference and sends the bytes, as today.** No protocol change. The frame's bound stays: about 3 MiB of files for each node, so about fifteen pages of 200 KiB, and R0115 past it.
- **B. Protocol 15: an assignment's file carries its digest and size and no content.** The agent asks for a content it does not hold with a new message, `FileRequest` (the instance, its generation, the digest), and the control plane answers with `FileContent` (the digest, the bytes, or an error), one frame for each file. The session answers only for a digest that an instance in that node's own current assignment set uses, and reads it in that instance's tenant. The agent checks the bytes against the digest before it writes anything, keeps each content in a folder only root reaches, one folder for each tenant, for as long as an instance it is assigned uses it, and starts no instance that lacks a file (R0114, in the node's words).

**Recommended: both, B as the last slices.** A is built first, inside the control plane, and is what every agent is sent until B lands. B removes the bound that pages meet first: ten pages of 200 KiB are 2.7 MB of base64 in a 4.1 MB set today. This is the design's "sending a node only what it lacks".

Cost of B: a start now waits for a fetch when the node holds no copy, the agent keeps a cache it must clean, and one more message pair to keep in step. A set no longer needs any file's bytes to be built, so the window of decision 5 closes.

#### 10. What an older agent sees. **Code.**

A session below 15 is sent what release 10 sends it: the bytes inline, under the frame's bound, with R0115 past it. A session below 12 is refused the start, as today. The session computes the digest of a carried placement's inline file itself, so an agent at 15 is sent every file by digest, whatever form the store holds. R0115's help gains a sentence: an agent at protocol 15 has no such bound. A reworded diagnosis is a compatible change.

#### 11. A release 10 store is carried forward additively, and old objects are read both ways. **Design. Data safety.**

- **A. Additive.** The finalize entry adds the kind, the two sub-fields, the tenant's field, the diagnoses and the changed declarations, and rewrites no object. A workload and a placement made under release 10 keep their inline bytes and read exactly as before. Every reader takes both forms: `internal/view/files.go` gives a file's bytes from its `text` or `base64`, or from its content object. A workload is stored the new way at the next put that changes its files, which restarts it as that change already does.
- **B. Rewritten at finalize.** One entry would move every workload's files into content objects and rewrite every placement. Rejected: the old bytes stay in history and the log, so it gives nothing back; it writes people's objects under the release's actor; it is the largest entry the standing install would ever take, at the moment a mistake costs most; and `carry-forward.sh` could no longer hold "every object reads the same but for added fields".

**Recommended: A.** Cost: two forms in the readers for as long as this build lives. A carried workload whose files never change keeps writing them at each restart. Plan says which workloads those are (decision 7), and the raise's last step lists them, so the owner can change each once.

The compiler's new rule (`internal/kinds/release.go`): a list of records may gain a sub-field that is not required. A stored record is keyed by sub-field identity and an absent sub-field holds nothing, so an old row reads as before. The new sub-fields are the last of the record, and `files` is the last field of both kinds, so a carried store and a fresh one give them the same identities. That last sentence is read from the seed's order, not run: slice S0 shows it.

#### 12. One slice lands the whole seed and protocol 15 first, and release 11 stays open until the standing install takes it. **Code.**

Part 3 says why and what release 10's shapes taught.

## Part 2. What else goes into release 11

A controller's declaration no longer refuses an older store: since "Build log: controller declarations" in [carry-forward.md](carry-forward.md), the one finalize entry writes a new declaration and updates a changed one. So a changed read costs the seed pin and nothing else, when it is gathered into a release that is open anyway. P0522 still refuses two things: a store made by another build of the same release, and a declaration that would strand rows. The first matters only while release 11 is open and amended (Part 3).

A seed field cannot be taken out again (P0509) and a diagnosis's facts are fixed once a store holds one (P0514). So a line is IN only when its code is built before release 11 closes.

### The lines builders named

| Line | Named in | Seed | Protocol | In release 11? | Why |
|---|---|---|---|---|---|
| `controller:backups` reads `volume_node.contents`, and orders a volume's first run only once its node reports it made | [lose-the-machine.md](lose-the-machine.md), "Build log: bak1st", assumed 3; "Build log: L1", limits | one read in the declaration | - | **IN** | The agent's five-minute hold covers a current agent. This covers every node, an older agent and the fake node, and costs one read now or a release later |
| `controller:backups` reads `workload.hold` and `workload.mounts`: no run while every workload that mounts the volume is held | "Build log: L1"; "Build log: L6", "Only one of L1's two gaps is closed" | two reads in the declaration | - | **IN** | Data safety: a backup taken while data is being restored under a hold is listed as good |
| `controller:backups`'s `Due` names the target's wall-clock due time for R0901 | "Build log: L1", for others' files | one `Due` entry | - | **IN** | The declaration then says what the runtime already does; one line |
| `RestoreOrder` carries the root key's identifier | "Build log: bakL6b", shortcuts | - | one field, `key_id`, left out when empty | **IN** | R0112 can then say whether the cluster's key changed or another cluster wrote the backup, without a second command |
| `controller:sign-in` reads `sign_in.made` | [first-fifteen-minutes.md](first-fifteen-minutes.md), "Build log: sign1", F3 | one read in the declaration | - | **IN** | The code's five minutes are computed today from `ends` less the lifetime; a sign-in with a shortened life skips its due |
| R0210's title, "no identity provider is declared", which now applies to groups only | "Build log: slice 7" | words of one diagnosis | - | **IN** | A reworded diagnosis is compatible, and the words are wrong today |
| The stored sign-in's code cleared once admitted, or held as a keyed digest | "Build log: sign1", "can the stored code be cleared" | none needed: a keyed digest cut to 16 characters fits the field | a new meaning for `LiveSignIn.code` | **OUT** | A stored code opens nothing: it is sent for five minutes, admits one browser once, and needs the browser's own cookie. It needs no seed change later, only a protocol version and a gateway change. For the rewrite: store a keyed digest of anything a person types as proof |
| Own codes for the two rules R0219 carries in new words | [two-tenants.md](two-tenants.md), "G3's fix", N-d | two diagnoses on `tenant` | - | **OUT** | The refusals say the right words under R0219 today; a code of its own changes nothing a person does |
| A diagnosis when a route's groups are withheld from a node below protocol 13 | [home-cluster.md](home-cluster.md), 1.3, "What it rules out" | a read and a code | - | **OUT** | After the raise no agent of the install is below 13; the session's log line stands |
| R0704 judged by a controller of its own | first-fifteen-minutes, "Build log: slice 5" | a new declaration | - | **OUT** | It is judged in the certificates pass and works |
| A file's and a secret file's `user` held to 2147483647 by the type | home-cluster, 1.2, fix round | a narrowed bound | - | **OUT** | The compiler refuses a narrowed constraint (P0511), and plan already refuses the value by name |

### What the second node asks

[second-node.md](second-node.md) was written beside this plan and asks four things of release 11 (its decision 6). Two of them depended on a decision the owner had not made when this was written: its decision 3, a WireGuard path between nodes, which departed from `docs/build-plan.md`, "Direction", as it then stood. So each is answered for both cases.

**The owner took the path on 12 December 2026, in release 12 with node protocol 16, after the standing install has taken release 11.** So release 11 holds none of the path: asks 1, 2 and 3b are OUT, and `R0118` goes to release 12. Asks 3a and 4 stay IN, as below. The table keeps both columns as they were written.

| Ask | Seed | Protocol | If the path is IN | If the path is OUT |
|---|---|---|---|---|
| 1. `node_session` gains `mesh_key` and `mesh_endpoint` | two fields with defaults on a decision kind; the sessions controller writes that kind already, so no declaration changes | - | **IN** | **OUT** |
| 2. Protocol 15: `Hello` gains `mesh_key` and `mesh_endpoint`; `Assign` gains `peers`; `Assignment` gains `callers`; `Call` and `Backend` gain `node`; `Backend` gains `ready`; capability 3 | - | seven fields and a capability, in the same version as this plan's files and `key_id` | **IN** | **OUT** |
| 3a. A diagnosis on `workload`: its node is silent (`R0117`) | one diagnosis, and its code in `controller:diagnoses`'s list | - | **IN** | **IN**: wanted either way |
| 3b. A diagnosis on `workload`: its instance is on a node another node has no path to (`R0118`) | one diagnosis, and its code in the list | - | **IN** | **OUT** |
| 4. `controller:instances` reads the memory of the placements on each node; `controller:diagnoses` raises the new codes | two changed declarations | - | **IN** | **IN**: placement by memory and the silent node are wanted either way |

**Whether P0522 applies to ask 4, settled from the code.** Both are changed declarations. `controller:instances` reads placements today only through the workload it acts on (`rd("placement", "field:workload", ...)` in `internal/kinds/controllers.go`); the memory placed on each node is a read of every placement, a new read. `controller:diagnoses` lists its codes in `Diagnoses`, so a new code changes it; whether the silent node is read from the `node.session` observation it already declares, or needs `node_session` as a read, is its builder's to say. Neither refuses a release 10 store: `planDeclarations` (`internal/admission/declarations.go`) puts a changed declaration into the finalize entry. P0522 would refuse only a store made by an earlier build of release 11 itself.

**Can the path's shapes be declared ahead at no cost, as release 10's were? No.** Release 10's shapes were not free (Part 3, "What release 10's shapes taught"), and two costs are permanent here:

- a field of `node_session` cannot be removed by a later release (P0509), so two key fields that nothing fills would stay in every store, in history, for ever;
- protocol 15's schema is pinned when an install takes it. A `peers` message that the path's builders then find wrong is protocol 16.

**Recommended (new: for the owner to overturn; design).** Release 11 holds asks 3a and 4 whatever the owner decides. Asks 1, 2 and 3b go in only if the owner takes the path before release 11 closes, and then their code (second-node's slices C and N) is built and run on two real nodes before the raise. If the path is not decided by the time Part 1's slices and the lines above are shown, release 11 closes without it, and a path taken later is release 12 and protocol 16. Second-node's own fallback for ask 1, keys held in the control plane's memory, needs no seed.

### What release 11 holds, in one list

Either way: the kind `file_content`; the two sub-fields of the file record on `workload` and `placement`; `tenant.files`; `P0409` and `Q0203` (codes in Go); the three reads and the `Due` entry of `controller:backups`; `controller:sign-in`'s read of `made`; R0210 and R0115 reworded; `R0117` on `workload`; the changed declarations of `controller:instances` and `controller:diagnoses`; the compiler's new rule. Protocol 15: a file's `digest` and `size`, `FileRequest`, `FileContent`, and `RestoreOrder.key_id`.

Not in release 11, since the path is release 12's: `node_session.mesh_key` and `mesh_endpoint`; `R0118`; and second-node's seven protocol fields and capability 3, in protocol 16.

## Part 3. The build

### What release 10's shapes taught

[release-10-shapes.md](release-10-shapes.md) declared three plans' shapes in one slice, ahead of their code. What it gave: five builders worked side by side and none shared `internal/kinds` or `internal/nodeproto`. What it cost:

1. **Shapes were wrong, and were found wrong only when their code was built.** The decision kind was renamed. `controller:backups`'s declaration lacked three reads and one `Due` entry. `controller:sign-in`'s lacked `made`. `LiveSignIn` gained a code. `RestoreOrder` still lacks the key's identifier. The declarations and the restore order are in Part 2 because release 10 closed before they were fixed.
2. **The seed's pin moved at least twice and protocol 14's once,** each time by the supervisor, and each move of the seed's refused every test store made by the build before.
3. **Fields were accepted and did nothing.** A tenant took names and a quota that nothing checked, and a volume read `backup: on` while nothing backed it up, until plan was taught to say so.
4. **The hook was outside the slice's files:** one line in a package another builder held.
5. **The owner had overturned "declare ahead, refuse at plan"** a day earlier ([home-cluster.md](home-cluster.md), decision 3), and allowed it again only inside one release, hours ahead, by the plan that uses the shapes.

So, for release 11:

- **One slice, S0, lands the whole seed and protocol 15 first** (decision 12). The alternative, each slice amending an open release 11, has every slice hold `internal/kinds` and the pin, one after the other. Recommended: S0 first.
- **Only shapes whose code is built in this release are declared.** Each one is refused at plan until its slice lands (P0525).
- **Release 11 stays open, and its seed and protocol 15 are amended in place, until the standing install takes it.** A slice that finds a shape wrong says so in its hand-back and does not edit `internal/kinds` or `internal/nodeproto`.
- **The supervisor computes the pin:** a first pin when S0 merges, again at each amendment, and the final one when every IN slice has merged and passed its script, real-node steps included. The rehearsal and the raise use only the final pin.
- **Each slice is given its hook line** in the package it does not hold, by name, in its brief.

### Slices

Sizes are **S** (one build and its script) and **M** (two of those). Every size is a guess.

| Slice | Holds | Size | A separate check? |
|---|---|---|---|
| **S0. The shapes** | `internal/kinds`, `internal/release`, `internal/nodeproto`; a new `internal/admission/shapes11.go` and its one call; the fake node's decoding of protocol 15; `scripts/release-11-shapes.sh`; the kind count in `scripts/stage1.sh` | M | **Yes, one short pass,** on the claim that a release 10 store is carried unchanged: data safety |
| **F1. Stored once** | `internal/admission/files.go` and its one call in `evaluate.go`; `internal/view/files.go` and the file lines of `read.go`; new files `internal/api/files.go` and `internal/cli/files.go`; `scripts/files.sh` | M | **Yes, one short pass,** on decision 2: isolation |
| **F2. The control plane's half of protocol 15** | `internal/session`; `internal/fakenode`; `cmd/nextgen/fake_run.go` | M | **Yes, one short pass,** on "a node is given only content its own instances use": isolation |
| **F3. The node's half** | `internal/agent` | M | No. The builder's break covers the digest check; the rest is delivery |
| **B. Backups' reads, and the sign-in's** | `internal/controllers/backups.go` and `signin.go` | S | **Yes, one short pass,** on "no backup is ordered of a volume whose workloads are held": data safety |

The order: S0 alone; then F1 and B side by side; then F2; then F3. F2 follows F1 because both read `internal/view`'s assignment.

**Where this plan meets the second node's.** Its slice P holds `internal/controllers`, its slice C holds `internal/session`, `internal/view` and `internal/fakenode`, and its slice N holds `internal/agent`. So no two of these run at once: B and P; F1, F2 and C; F3 and N. Recommended: one builder holds `internal/controllers` for the release and builds B then P; C follows F2; N follows F3.

#### S0. The shapes

- **PASS lines:**
  - `PASS pins: release 11's seed and protocol 15's schema are their pins; release 10's seed and protocol versions 10 to 14 are what they were`
  - `PASS a release 11 server starts on a fresh store`
  - `PASS a release 10 store is carried forward in one finalize entry: the plan's lines; a workload with declared files reads the same, byte for byte, and its instance keeps its identity, generation and start time` (`scripts/carry-forward.sh --expect carried`, from release 10's last commit)
  - `PASS the file record's new sub-fields have the same identities on the carried store and on a fresh one`
  - `PASS nextgen debug release-plan on a copy of the release 10 store prints the plan the server then prints, and writes no entry`
  - `PASS declared and not built, each refused at plan by name: a put of a file_content, a file that sets content, a tenant's files quota`
  - `PASS a fake node held to version 14 is sent what release 10 sent it`
- **The break:** the compiler's new rule turned off. `carry-forward.sh --expect carried` then fails: the store is refused, P0508, with nothing written.

#### F1. Stored once

- **PASS lines:**
  - `PASS ten pages of 200 KiB applied once and restarted twice: the store grows by under 4 bytes for each byte of content` (measured here at 14)
  - `PASS the same ten pages applied three times, each file changed each time: the store grows by under 3.5 bytes for each byte declared` (measured here at 6.0)
  - `PASS a restart of a page writes no file content: its placement's entry is under 4 KiB`
  - `PASS plan prints each file's size and digest as before, says which contents are new and which the tenant holds, and prints no content`
  - `PASS two workloads in one tenant that declare the same file share one content; when one drops it the content stays; when the last drops it the content goes in the same entry`
  - `PASS a deleted workload's contents wait for it and go after it`
  - `PASS tenant b declares a file tenant a holds: b's plan says new, b is charged for it, b holds its own object, and b's token gets the not-found answer for a's`
  - `PASS a changeset that passes the tenant's files quota is refused, Q0203, and writes nothing`
  - `PASS a person's put or delete of a file_content is refused, P0409`
  - `PASS a workload carried from release 10 runs and restarts with its inline files, plan says they are inline, and a change to one stores them once`
- **The break:** the content lookup made by name alone, without the tenant. The step for tenant b then fails: b's plan says "already", and b's workload refers to a's object.

#### F2. The control plane's half of protocol 15

- **PASS lines:**
  - `PASS twenty-five pages of 200 KiB run on one fake node at version 15: every file is delivered, no R0115, and the assignment set encodes to under 64 KiB`
  - `PASS the fake node is sent each content once, however many sets carry its digest`
  - `PASS a node that asks for a digest no instance in its set uses is answered with an error and no bytes, and the server's log names the node`
  - `PASS a fake node held to version 14 is sent the bytes inline, and the sixth workload at the cap opens R0115, as before`
  - `PASS a restore order carries the root key's identifier`
- **The break:** the session's check that the digest is in that node's set removed. The refusal step fails: the node is given another node's content.

#### F3. The node's half

On a real node, with `scripts/files.sh` and its `FILES_SSH` steps.

- **PASS lines:**
  - `PASS the real steps of files.sh pass on an agent at version 15: each file fetched once, written where only root reaches, bound read-only`
  - `PASS a content whose bytes do not match its digest is not written, and the instance does not start (R0114, the node's words)`
  - `PASS an instance restarted with the control plane stopped starts from the node's copy`
  - `PASS the node's copies of a deleted workload's files are removed`
  - `PASS R0112 names the cluster's key by the identifier the order gave`
- **The break:** the digest check removed. The second step fails: the instance starts with the wrong file.

#### B. Backups' reads, and the sign-in's

- **PASS lines:**
  - `PASS a volume its node has not reported made has no run ordered and no failure counted; the run is ordered when the node reports it made`
  - `PASS a volume whose every workload is held has no run ordered; one is ordered when a hold lifts`
  - `PASS a sign-in with a shortened life stops sending its code at the code's end`
  - `PASS status reads undeclared_reads 0`
- **The break:** the read of `hold` ignored. The second step fails: a run is ordered under the hold.

### The rehearsal, and the steps from release 10 to release 11

These are for the supervisor. This plan never touches the standing install.

1. **The final pin.** Every IN slice merged and passed; `nextgen debug seed --check` and `debug protocol --check` print the pins the supervisor wrote.
2. **`scripts/carry-forward.sh --expect carried`** from release 10's last commit, on a laptop. It makes a release 10 store with a workload that declares files, raises it, and holds every read to "the same but for added fields".
3. **The plan of the real store, with nothing written.** Take a copy of the standing install's store directory from its newest store backup, and run `nextgen debug release-plan --dir COPY`. Expected: exit 0, and lines for one new kind, the changed `workload`, `placement`, `tenant` and (if the path is IN) `node_session`, the new and reworded diagnoses, and four changed declarations. Any refusal stops here, and the standing install is untouched.
4. **`scripts/raise-rehearsal.sh`** on a fresh test machine, with `REHEARSAL_OLD_TREE` the release 10 tree: H.1 to H.5 as for release 10. Read also: a workload with declared files keeps its execution through the raise, the reboot and the agent's restart.
5. **Before the raise:** a store backup taken and listed at the target, and every volume's newest backup good (no R0307). Release 10 refuses a raised store (P0506), so the way back is this backup, and what it loses is every write after it.
6. **The raise,** as the rehearsal ran it: the control plane first. The agent at protocol 14 keeps its session and is sent the bytes inline. Then the agent, which then speaks 15.
7. **After:** the install's own check; `controllers --order`; `status` reads `undeclared_reads` 0; `nextgen files` for each tenant; plan's line names each workload that still holds inline files.
8. **Optional, the owner's:** change each such workload's files once, which restarts it once.
9. **Release 11 is closed.** A later seed change is release 12.

### What could go wrong

1. **A carried store gives the new sub-fields other identities than a fresh one.** Code reads sub-fields by name, so it should not matter; S0 has a PASS line for it, and its check looks there.
2. **A shape is found wrong after the raise,** as three of release 10's were. Guard: the raise waits for every IN slice's real-node steps. What is left is release 12.
3. **The path's decision holds the release open.** Files that grow the store keep growing it while release 11 waits. Guard: the closing rule in Part 2.
4. **A test store made by an earlier build of release 11 is refused** (P0507, P0522) each time the pin moves. Only throwaway stores are made before the final pin.
5. **Controllers that act on every declared kind act on contents too.** The outcomes and retirement controllers will decide for each content object. That is a few small entries for each new content; F1's first two PASS lines bound it.
6. **The session reads every content to build a set for an agent below 15,** at every change to the node's set. Guard: it keeps what it last sent a node, by digest, at most the frame's 4 MiB for each node.
7. **A rollback writes the old bytes again** (decision 5), and nothing is ever given back to the disk (decision 1). A page edited a hundred times holds a hundred contents in history. The answer is a history horizon, which is the store's and not this release's.
8. **An as-of read changes its answer's shape.** `get workload --at` before the raise prints inline content, and after it prints references. A script that reads `files` from `get` must take both.
9. **A changeset of many new files meets the 8 MiB entry cap sooner than the quota.** Plan's refusal names the entry's size; nothing changes here.

### What would change the documents

- `docs/design.md`, "Configuration files are part of the workload": the files are stored once for each tenant by digest, the placement copies references, a node at protocol 15 is sent digests and asks for what it lacks, and the first-build limit of about 3 MiB for each node holds for an older agent only.
- `CONTEXT.md`, **Declared file**: "the placement copies its reference". A new term for the content object, with `blob` on its Avoid list. **Assignment set** and **Frame** lose "its declared files among them".
- ADR 0020: one more compatible change, a list of records that gains a sub-field that is not required; release 11 carries a release 10 store forward.
- ADR 0028: protocol 15.
- ADR 0008: a reference inside a decision's copy is not a stored reference; a content is held by its workloads and collected by the turn.
- ADR 0022: the tenant's files quota, and that the writer rule does not apply to a content.

## Not settled

- **Whether the path between nodes is in this build.** Settled on 12 December 2026: it is, in release 12, and not in release 11 (Part 2).
- **Codes.** `P0409`, `Q0203`, `R0117`, release 11 and protocol 15 are asked of the supervisor; `R0118` is release 12's.
- **What the tombstone of a content gives back in the store's tables,** and whether the entry that deletes one carries its bytes. Not measured. An update carries old values; a retire was not read.
- **Whether the compiler's `compile` gives a new sub-field the next free identity on a stored revision,** as it does a new field. Read for fields, not for sub-fields; S0's first job.
- **Whether a carried workload could be stored the new way without a restart.** `files` has effect `restart`, and a change of form is a change to the field. Not read further; decision 11 pays one restart for each such workload, or none if they are left.
- **How `controller:diagnoses` reads a silent node:** from the observation it declares or from `node_session`. Second-node's builder says.
- **Whether a content's text and base64 forms should be one stored form.** Decision 1 keeps whichever came first.
- **The kind's name and the name's encoding** (decisions 1 and 3).
- **Not run:** `carry-forward.sh`, the rehearsal, a real node, and any second run of the measurement. The fake node's 255 file lines are a lower bound on what a session carries.
- **The search for named lines** was by the words "seed change", "protocol change", "declaration", "pin" and "not this slice's" in the build logs of the three plans in progress, home-cluster, what-if and carry-forward. A line named in other words may be missing from Part 2.

## Build log: S0

Release 11's whole seed and node protocol 15's schema, with the path between nodes OUT. Nothing new is served: every shape that is declared and not built is refused at plan by name.

### The first job: a list of records gains a sub-field

The compiler can do it soundly, and does. Read from the code first:

- **Identities.** `compile` (`internal/kinds/kindkind.go`) gives a sub-field the identity it holds by name in the stored revision, and a new one the revision's next free identity, as it does a new field. No identity a field or sub-field has held is given again.
- **Storage.** A record is one JSON object keyed by sub-field identity, in the field's one column. The column's type does not change, so the store's extending revision is accepted (`store.extendTable`) and no row is rewritten.
- **Reads.** A record written before holds no key for the new sub-field. An absent sub-field holds nothing, so the record reads as it did, by identity and by name. A reference inside a record is computed by admission from the keys present, so an old record refers to nothing new.
- **Defaults.** A sub-field's default is filled only when a record is written (`record`). An old record would read none where a new one reads the default.

So the rule (`subFieldsAdded` in `internal/kinds/release.go`, called from `fieldChanges`): a change is brought forward when both types are lists of records, the new list holds more sub-fields, and the stored ones come first, each the same in identity, name, type, required and default. Each extra sub-field must be not required (else P0510) and have no default (else P0516). Its plan line is `+ sub-field NAME (field N) of FIELD: TYPE, not required, no default`. The rest of the field is then compared as if its records had held the new sub-fields all along, so any other change to it is judged by the rules that were there.

### What was built

- **The compiler's rule,** above.
- **The seed** (`internal/kinds/seed.go`):
  - a new declared kind, `file_content`, last: `sha256` (64 characters, required), `size` (0 to 524288, required), `text` (512 KiB) and `base64` (699052 characters), each live;
  - the file record, on `workload` and on `placement`, gains `content` (a reference to `file_content`) and `size` (0 to 524288), last, not required, no default;
  - `tenant.files`, a quantity of bytes, 0 to 1 GiB, default `64Mi`, live;
  - R0117 on `workload`, "the workload's node is silent", with facts `workload`, `node`, `since` and `then`;
  - R0210's title, message and help reworded for groups only; R0115's help says an agent at protocol 15 fetches each file by digest and has no such bound.
- **Declarations** (`internal/kinds/controllers.go`):
  - `controller:backups` reads `volume_node.contents`, and `workload.hold` and `workload.mounts` by `targets` (a changed workload invokes it for the volumes it mounts). It gains a `Due` on `backup_target`, wall clock.
  - `controller:sign-in` reads `sign_in.made`.
  - `controller:instances` reads every placement's `node` and `memory`, by `all`. That is second-node's slice P: the memory placed on each node.
  - `controller:diagnoses` lists R0117. It needs no new read, since `node.session` is already observed.
- **Reads** (`internal/kinds/reads.go`): `file_content` is the release's as a whole, as `sign_in` is; `TenantFiles` is the declared read of `tenant.files`.
- **Release 11 and its pin** (`internal/release/release.go`, `internal/kinds/release.go`).
- **Node protocol 15** (`internal/nodeproto`):
  - `File.digest`, a pointer to `FileDigest` (`sha256`, `size`), left out when absent;
  - `Msg.file_request` (`FileRequest`: instance, generation, `sha256`) and `Msg.file_content` (`FileContent`: `sha256`, `content`, `error`);
  - `RestoreOrder.key_id`, a pointer to a string, left out when absent;
  - `ProtocolMax` 15, `Pinned[15]`, and `FileDigestSince`.

  Nothing fills or answers any of them yet.
- **Plan's refusals** (`internal/admission/shapes11.go`, new; called beside `checkShapes10` in `internal/admission/controllers.go`):
  - P0409 for a person's put or delete of a `file_content`, and for a declared file that sets `content` or `size`, at `files[i].content` or `files[i].size`;
  - P0525 for `tenant.files` set to anything but 64Mi.

  Q0203 is named there as a constant for F1.
- **The fake node** (`internal/fakenode/shapes10.go`): a restore order's line in `DIR/orders` ends `key_id ID`, or `key_id none` when absent. It decodes protocol 15 with the schema's own types, so nothing else changed.
- **Scripts:**
  - `scripts/release-11-shapes.sh`, new;
  - `scripts/stage1.sh` counts 26 seed kinds and names `file_content`;
  - `scripts/release-10-shapes.sh` prints `SKIP` and exits 0 on a tree that is not release 10;
  - `scripts/sign-in-cp.sh` expects R0210's new words;
  - `scripts/two-tenants.d/80-cpu.sh` takes an agent's session at protocol 14 or 15 as its newest.

### Differences from the plan, and why

- **`key_id` is a pointer, left out when absent,** as the plan says. It is not a string like `BackupOrder.key_id`, which is on the wire at every version. The schema's rule 3 forbids omitempty only on a scalar that is not a pointer. So a restore order sent to a session below 15 stays release 10's, byte for byte, once slice B fills it for 15.
- **A file's digest and size are one object, `digest`,** and not two fields of `File`. One pointer is either there or not, and a version 14 frame is release 10's byte for byte.
- **R0117's facts are `workload`, `node`, `since` and `then`.** This plan named the title only. [second-node.md](second-node.md), decision 6, names the node, since when, and whether the workload stays or was placed again, which `then` carries as words. A diagnosis's facts are fixed once a store holds one (P0514), so slice P should change them in place while release 11 is open if they are wrong.
- **The release 10 binary** is built from the newest commit that is release 10. In this worktree that is HEAD, `259d451`. After S0 merges, it is the parent of the commit that raised the release. `carry-forward.sh` with no binaries took `main` at the time, `03cd05c`, also release 10.
- **`release-10-shapes.sh` skips on release 11** in place of failing at its first step. It tests release 10's own raise and shapes, and it fails on any later tree. The alternative is to remove it.

### Shortcuts

- **The hook is outside this slice's files** again: one added line in `internal/admission/controllers.go`.
- **`controller:instances`'s new read triggers it today.** A placement written invokes it for every workload, though its code reads no placement's memory until slice P. One already placed decides nothing. The cost was not measured.
- **Nothing exercises a delete of a `file_content`** (none can exist), nor the refusal of one. The put's refusal and the delete's share one branch.
- **`80-cpu.sh` was edited and not run.** It needs a real node.

### Pins

- Release 11's seed: `sha256:e3360f54c304c8faf86ad9359168295cd8a7e5e2b8c47c856b7fae34dbd53f84`.
- Node protocol 15's schema: `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`.

Both are first pins. Release 11 stays open and is amended in place, so each moves with the slice that changes the seed or the schema. Unmoved, as checked by step 1:

| Pin | Value |
|---|---|
| release 10 | `sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20` |
| protocol 10 | `sha256:7fa0c5f3…8779ae28` |
| protocol 11 | `sha256:a9a7ea71…fe58150679` |
| protocol 12 | `sha256:c565300c…f79ff26b` |
| protocol 13 | `sha256:3094d3c3…35ef6fa7e6` |
| protocol 14 | `sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a` |

### Results

`scripts/release-11-shapes.sh`, with `NEXTGEN` unset, on a laptop. It builds the binary, and builds release 10 from this repository's history:

```text
PASS pins: release 11's seed and protocol 15's schema are their pins; release 10's seed and protocol versions 10 to 14 are what they were
PASS a release 11 server starts on a fresh store (cluster version 11, seed sha256:e3360f54c304c8faf86ad9359168295cd8a7e5e2b8c47c856b7fae34dbd53f84, no failed entry)
PASS nextgen debug release-plan on a copy of the release 10 store prints the plan the server then prints, and writes no entry (24 lines, line for line; the copy's 7 entries unchanged, no finalize entry; the store's own directory untouched)
PASS a release 10 store is carried forward in one finalize entry: the plan's lines; a workload with declared files reads the same, byte for byte, and its instance keeps its identity, generation and start time (the entries before it unchanged, cluster version 11, no failed entry, no undeclared read; scripts/carry-forward.sh --expect carried with the same binaries: 24 checks passed, CARRIED, release 11 on a store of release 10)
PASS a fake node held to version 14 is sent what release 10 sent it (its instances, each with its assignment as the node decodes it with protocol 15's types, the same byte for byte before and after the raise; no file sent by digest)
PASS the file record's new sub-fields have the same identities on the carried store and on a fresh one (workload.files: content=38 size=39; placement.files: content=37 size=38; every other sub-field the same too)
PASS declared and not built, each refused at plan by name: a put of a file_content, a file that sets content, a tenant's files quota (P0409 for a file_content, a file's content and its size, P0525 for files 1Gi, by plan and by apply, the index staying 7; a workload's files as before and a quota of 64Mi plan)
PASS all steps
```

The raise's plan, as the server printed it and as `debug release-plan` printed it first:

```text
release 11 brings this store forward from cluster version 10, in one finalize entry that adds 5 schema objects. The plan:
  ~ kind tenant revision 1 -> 2
    + files (field 7): quantity (bytes), default 67108864
  ~ kind workload revision 1 -> 2
    + sub-field content (field 38) of files (field 17): ref to file_content, not required, no default
    + sub-field size (field 39) of files (field 17): int, not required, no default
    ~ diagnosis R0115: reworded
    + diagnosis R0117
  ~ kind route revision 1 -> 2
    ~ diagnosis R0210: reworded
  ~ kind placement revision 1 -> 2
    + sub-field content (field 37) of files (field 19): ref to file_content, not required, no default
    + sub-field size (field 38) of files (field 19): int, not required, no default
  + kind file_content: declared, 4 fields
  ~ controller instances: its declaration changes in reads
      reads: + placement [(exists) node memory] by all (its own rows)
  ~ controller diagnoses: its declaration changes in diagnoses
      diagnoses: + R0117
  ~ controller sign-in: its declaration changes in reads
      reads: + sign_in [made] by self
  ~ controller backups: its declaration changes in due, reads
      due: + backup_target (field, wall clock)
      reads: + volume_node [contents] by field:volume; + workload [(exists) hold mounts] by targets
  cluster version 10 -> 11
```

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/release-11-shapes.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `release-11-shapes` passed; `PRECHECK PASS (logs removed)`.
- `scripts/carry-forward.sh --expect carried`, from `03cd05c`, the newest commit on `main` below release 11: `PASS carry-forward: CARRIED, release 11 on a store of release 10, in 20 s`.
- `scripts/stage2.sh`: steps 1 to 19, `PASS`.
- `scripts/files.sh` (the fake node steps): `PASS the fake node steps`.
- `scripts/backup-restore.sh`: `PASS all steps`.
- `scripts/controllers.sh`, run because four declarations change: `PASS`.
- `scripts/release-10-shapes.sh` prints its `SKIP` line and exits 0.
- `gofmt -l cmd internal` printed nothing.

**The break.** The compiler's new rule was turned off (`ok && false` at its call in `fieldChanges`). `scripts/carry-forward.sh --expect carried` then failed:

```text
REFUSED: release 11 on a store of release 10
FAIL the outcome is REFUSED, --expect carried
      error[P0508] ~ files (field 17): its type changes from list of record {path, text, base64, mode, user} to list of record {path, text, base64, mode, user, content, size}
      error[P0508] ~ files (field 19): its type changes from list of record {path, text, base64, mode, user} to list of record {path, text, base64, mode, user, content, size}
PASS the store's entries are unchanged, byte for byte (34 entries)
PASS no finalize entry
FAIL carry-forward: REFUSED with 1 failed checks, in 20 s
```

The rule was restored and the script passed.

**A second break, of the refusals.** With the call to `checkShapes11` taken out, `SHAPES_CARRY=0 scripts/release-11-shapes.sh` passed steps 1 to 3 and failed at step 4: a person's put of a `file_content` planned with exit 0. The call was restored.

**Not run here:** `scripts/raise-rehearsal.sh`, a real node, the agent at protocol 15 (nothing in it uses 15 yet), `two-tenants.d/80-cpu.sh`, and every script not named above.

### Limits

- Nothing new is served. A tenant's files quota is accepted only at its default and is inert. No content object can be written. Every session is sent each file's bytes inline, as release 10 sent them.
- `FileRequest` and `FileContent` are in the schema and nothing sends or answers them. An agent at 15 that asked would get nothing back.
- A diagnosis's facts are fixed once a store holds one (P0514). R0117 is opened by nothing yet, so its facts can change while release 11 is open.

### Assumptions, each new: for the owner to overturn

1. A list of records may gain sub-fields that are last, not required and without a default. A default or a required sub-field stays refused (design).
2. `File.digest` is one optional object, and `RestoreOrder.key_id` is an optional pointer, so a session below 15 sees release 10's frames (code).
3. `file_content` is the release's as a whole: no person changes its kind (code).
4. `tenant.files` is refused at any value but its default, P0525, until F1 (code).
5. A declared file that sets `content` or `size` is refused with P0409, the same code as a put of a content (code).
6. `controller:instances` reads every placement's `node` and `memory` by `all` now, and pays its invocations before slice P uses them (code).
7. `controller:diagnoses` reads a silent node from the `node.session` observation, with no new read (code: second-node's question, answered here).
8. R0117's facts are `workload`, `node`, `since` and `then` (code).
9. `controller:backups`'s due on the target is on its whole state (`FieldState`), wall clock. The target has no due field of its own (code).
10. `release-10-shapes.sh` skips on a later release (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0020: "A list of records may gain sub-fields that come after the stored ones, are not required and have no default. A record stored before holds no key for them and reads as it did. Release 11 brings a release 10 store forward in one finalize entry."
- ADR 0028: "Protocol version 15 adds a declared file by its digest and size, the node's request for a content it lacks and the control plane's answer, and a restore order's root key identifier. Each is a pointer left out when absent, so a session below 15 is sent what release 10 sent it."
- ADR 0017: "R0117 is declared in release 11 and raised by second-node's slice P. P0409 refuses a person's write of a file's content."
- CONTEXT.md, a new term for the content object, as the plan's "What would change the documents" says. The kind is `file_content`.

### Invariants

- Every shape release 11 declares and does not build is refused at plan by name.
- A release 10 store is carried forward in one finalize entry. Every object reads the same but for added fields, and a running instance keeps its identity, generation and start time.
- The new sub-fields have the same identities on a carried store as on a fresh one: `workload.files` content 38 and size 39, `placement.files` content 37 and size 38.
- A session at protocol 14 is sent what release 10 sent it.

### The feature-table sentence

Release 11 (node protocol 15) declares declared files stored once by digest and a tenant's files quota, and refuses at plan each one it does not build. It carries a release 10 store forward in one finalize entry, with the file record's two new sub-fields.

## Build log: B

Slice B, built on `9e4c785` (release 11, open). No seed, protocol or pin changed: S0 had declared every read this slice uses.

### What was built

- **`controller:backups` waits for a volume to be made** (`internal/controllers/backups.go`). It reads the volume's `volume_node.contents`. Until that reads `existing`, no run is ordered, none is counted failed, no record is written and R0307 does not open. `controller:instances` writes `existing` once the node reports the volume made or attached. `explain` names the wait: "node N has not reported it made".
- **It orders no run while every workload that mounts the volume is held.** It lists the volume's referrers and keeps the live workloads whose `mounts` refer to it. When there is at least one, and every one has a `hold` other than `none`, no run is ordered and R0307 does not open. `explain` says "every workload that mounts it is held (NAMES)". A volume that no live workload mounts is backed up as before. A retiring workload is not counted.
- **A run in flight when either rule begins is withdrawn,** with no failure counted: "run R is withdrawn, and no failure is counted: WHY". The node is not told to stop a run it has started, and its report of that run is not taken.
- **Both rules join the pause that already held runs** while a volume is made from a backup and while R0308 is open. The period then starts again from the newest good backup, or, for a volume with none, when the pause ends. So a lifted hold, or a volume just made, gets a run at once when one is owed.
- **A `targets` read of a named field now invokes the controller** (`internal/controllers/feed.go`). S0's log says a changed workload invokes `controller:backups` for the volumes it mounts. The runtime did not do this: a `targets` step led only to the references an update dropped, and only when the update set a field that holds references. So a change of `hold` invoked nothing. Now, at an insert or at an update that sets the read field, the step leads to every object the row refers to, now and just before the change. A `targets` read of a row's state, which `controller:instances` and `controller:retirement` declare, behaves as before.
- **`controller:sign-in` computes the code's end from `made`** (`internal/controllers/signin.go`): made plus the code's life, as `view.LiveSignIns` computes it. The gateways are kicked then, if that is before the sign-in's end. A sign-in whose life was shortened now keeps its due. Before, the due was computed from the end less the full lifetime, fell before made and was skipped, and the code went only at the sessions' own resend, up to 5 s late.

**How the control plane's rule and the node's own hold meet.** The control plane now orders a backup only once the node has reported the volume made. That holds for every node: an agent at any protocol version, an agent older than bak1st, and the fake node. The agent's own hold stays ("Build log: bak1st"): it holds an ordered run for up to five minutes while it is still making the volume. It covers what the control plane cannot see from its record. Examples are the gap between the node's report and `controller:instances` writing `existing`, and a record that reads `existing` while the node no longer has the volume. Each check covers the other's gaps. With the control plane's rule in place, the agent's hold should rarely be reached. Neither the agent nor a real node was run in this slice.

Files: `internal/controllers/backups.go`, `signin.go` and `feed.go`; `scripts/backup-schedule.sh` (steps B.1 and B.2, a second fake node and the undeclared-reads line as a PASS line); `scripts/first-admit.sh` (step 10, the fake-node half).

### Differences from the plan, and why

- **`feed.go` changed.** The brief gave this slice `backups.go` and `signin.go`. Without the change, a hold set or lifted invokes nothing, so a lift would order no run until some other change came. The file is in the package that this slice and slice P hold. No declaration changed.
- **The sign-in line is in `first-admit.sh`, step 10.** That step already runs a server with a 6 s code life, a fake node and the dump of what the node was sent, and it measures the full-life case.
- **The not-made window comes from a fake node that cannot make volumes.** fake-0's folder for volumes is a file, so `stat` fails and it reports each volume missing. It is first by name, so the new workload `late` is placed there. Removing the file lets the next generation make the volume.

### Shortcuts

- The change outside the named files, `feed.go`, as above.
- The step's figure from the fix to the first run (7.8 s) is mostly the instance's restart backoff on fake-0. What is shown is the order of entries: contents `existing` at one index, and the first run ordered at the next.
- The code's due is registered under the declared due on `sign_in.ends`, as before. The declaration has no due on `made`, and none was needed to kick the gateways.

### Pins

Unchanged. `nextgen debug seed --check` printed `ok sha256:e3360f54c304c8faf86ad9359168295cd8a7e5e2b8c47c856b7fae34dbd53f84` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, the same as on `9e4c785`.

### Results

`scripts/backup-schedule.sh`, on a laptop with fake nodes and a 3 s period. Every earlier step passed unchanged, then:

```text
PASS a volume its node has not reported made has no run ordered and no failure counted; the run is ordered when the node reports it made (on fake-0 with the volume missing: 8 s with no decision of controller:backups, no record, no order; once the node could make it, the volume read existing at index 1.143, the first run was ordered at 1.144 and was good, failures 0; 7.81 s from the fix to now, most of it the instance's restart backoff)
PASS a volume whose every workload is held has no run ordered; one is ordered when a hold lifts (held 8 s from index 1.150 with no order; lifted at 1.163, a run ordered 0.032 s after and good; R0307 opened with the order, the newest good backup being more than two periods old, and ended at the good run)
PASS status reads undeclared_reads 0
PASS all steps
```

`scripts/first-admit.sh`, step 10, with the code's life at 6 s under the test hook:

```text
PASS 7.10 five minutes after the admit the node is sent the sign-in without its code
    a sign-in admitted with a life of 20 s: fake-b is sent it until 2026-12-12T22:26:02Z, with no code 10 ms after its code's end (2026-12-12T22:25:42Z + 6 s)
PASS a sign-in with a shortened life stops sending its code at the code's end (life 20 s, code 6 s: the code gone 10 ms after its end)
```

The same step against a binary built from `9e4c785` failed, as the rule says it should: "the sign-in with a life of 20 s was sent without its code 3248 ms after its code's end (2026-12-12T22:26:16Z + 6 s), not within a second". That is the sessions' 5 s resend. One run; a base run can pass by chance about one time in five.

In step B.1, `explain volume late` printed: "waiting volume a/late: node fake-0 has not reported it made; no backup is ordered, none is counted failed and R0307 does not open until it does. No due time: the wait ends with a change to volume_node.contents, a read it declared". In B.2, `explain volume early` printed: "waiting volume a/early: every workload that mounts it is held (early); no backup is ordered and R0307 does not open until a hold is lifted. No due time: the wait ends with a change to workload.hold, a read it declared, or to workload.mounts, a read it declared".

Also run on this tree:

- `scripts/precheck.sh scripts/backup-schedule.sh`, with `NEXTGEN` unset: build, vet, imports, `stage1`, `stage1-symlink` and `backup-schedule` passed; `PRECHECK PASS (logs removed)`.
- The rest were run with `NEXTGEN` set to a binary built from this tree, after the pre-check had built and vetted it:
- `scripts/first-admit.sh` (the fake-node steps, step 7 running `scripts/sign-in-cp.sh`): every step passed.
- `scripts/backup-restore.sh`: `PASS all steps`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/controllers.sh`, run because the runtime's `targets` step changed: `PASS`.
- `scripts/sign-in-cp.sh`, on its own as well: `sign-in-cp: every step passed`.
- `go test ./internal/controllers/` passed; `gofmt -l cmd internal` printed nothing.

**The break.** The read of `hold` was ignored, with `mountersHeld` taking every hold as `none`. `scripts/backup-schedule.sh` then passed every step through B.1 and failed B.2:

```text
1.158 controller:backups volume early: volume a/early: orders run 27b10c0d on node fake-a [update volume_backup early]
1.165 controller:backups volume early: volume a/early: orders run e0e8da42 on node fake-a [update volume_backup early]
FAIL in step "B.2 A volume whose every workload is held": a run of volume early was ordered under the hold
```

The read was restored, and the script passed.

**Not run here:** a real agent or node; a real five-minute code; `scripts/raise-rehearsal.sh`; and every script not named above. `feed.go` without its change was not run. That a lift would then order nothing is read from the code.

### Limits

- A run the node has already started when a hold begins is not stopped. Its backup reaches the target and is not recorded. A volume made later with `from_backup: newest` could take it, since `newest` is the target's newest. This is inferred from ADR 0006's wording and was not run.
- A volume that one held workload and one unheld workload mount is backed up, by the plan's rule "every workload".
- `existing` is written by `controller:instances` only for a volume that a workload with an instance mounts. A volume fixed on a node whose workload was deleted before the node reported it made is never backed up. The node holds nothing of it to back up.
- When a hold, or a volume not yet made, outlasts two periods from the newest good backup, R0307 opens at the lift together with the run ordered then, and ends at that run's good report. B.2 shows this.
- The `targets` change invokes `controller:backups` for every object a workload refers to when its `hold` or `mounts` changes: secrets, file contents, the volumes. For anything but a volume the controller does nothing. The cost was not measured.

### Assumptions, each new: for the owner to overturn

1. "Every workload is held" needs at least one live workload that mounts the volume. A retiring workload is not counted (design).
2. A run in flight when a hold begins, or when a volume is found not made, is withdrawn with no failure counted. Its report is not taken even if it says done, and the node is not told to stop it (design).
3. After a hold or a not-made volume, the period starts again from the newest good backup, as after R0308 and a restore. So a long hold opens R0307 at its lift until the run ordered then is good. The alternative is a clock paused by the hold, measured from the lift. It needs state that the record does not hold: a field, and so a change to the seed (design).
4. A `targets` read of a named field leads to every object the row refers to now and just before the change, at an insert or at an update that sets the field. A state read is unchanged (code).
5. A sign-in whose `made` does not parse gets no code due. A code whose end falls at or after the sign-in's end is left to the end's due (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, after the sentence on the node's hold: "The control plane orders no backup of a volume until its node has reported it made, and counts no failure for it. The node's own hold covers what the control plane's record cannot see. No backup is ordered while every workload that mounts the volume is held, so a half-restored volume is not listed as backed up. A run already ordered is withdrawn; one the node has started is not stopped."
- ADR 0025: "A gateway is sent a sign-in's code for five minutes from the sign-in's made time, whatever its life."
- ADR 0030: "A `targets` read of a named field leads to every object the row refers to, now and just before the change. A `targets` read of a row's state leads only to the objects it stopped referring to."

### Invariants

- No backup is ordered for a volume whose node has not reported it made, and no failure is counted for it.
- No backup is ordered while every live workload that mounts the volume is held.
- A gateway is not sent a sign-in's code after made plus the code's life.

### The feature-table sentence

`controller:backups` orders no run of a volume its node has not reported made, nor while every workload that mounts it is held, and orders one when the hold lifts. `controller:sign-in` drops a sign-in's code at the code's end whatever the sign-in's life.

## Build log: F1

A workload's declared files are stored once by digest. Each distinct content becomes one `file_content` in the declaring tenant, named by its SHA-256, and the file record refers to it by `content` with its `size`. Nothing in the seed or the protocol changed. Until F2, every node session is still sent each file's bytes inline: the session reads them from the content.

### What was built

- **The expansion** (`storeFiles`, `internal/admission/files.go`), called once in `evaluate.go` after every check that reads the person's own declaration (`checkFiles`, `checkShapes11`, the secret checks) and before references are resolved. For each workload put that sets `files`:
  - each file's bytes are hashed; the content's name is the SHA-256's 32 bytes in lower-case base32 with no padding (52 characters), and its `sha256` field the hex;
  - the content is looked up in the changeset's own tenant only, then among the contents this changeset already adds; if neither holds it, a put of a `file_content` is added (`sha256`, `size`, and `text` or `base64` as the first file that declared it);
  - the file is rewritten to `{path, mode, user, content, size}`, and its reference is resolved by the ordinary rule, in the same tenant;
  - a put whose files, once stored, are the ones the workload has already and which changes nothing else is dropped, and plan prints the workload unchanged.
- **Collection** (decision 5). After the expansion, each content that the changeset's workloads stop using is retired in the same entry when no live workload in the tenant still uses it, counting the changeset's own puts and deletes. A content whose last user is a workload deleted in this changeset waits for it through its reference, and the retirement controller tombstones it after the workload, as it does a volume. The retire's row blanks `text` and `base64`, so the retired and tombstoned rows in history do not copy the bytes again.
- **A person's delete of a `file_content` reaches P0409.** Before F1 it was refused P0504 by the delete rule in `evaluate.go` ("delete exists for workloads, volumes, ..."), so S0's P0409 branch for a delete was never reached. One condition in that rule now lets a `file_content`'s delete through to `checkShapes11`, which refuses it P0409 by name, in use or not. Nothing else about deletes changed. A file with `content: ""` is still refused P0106 by the seed's own type before any of this; both write nothing.
- **The quota** (decision 8). `tenant.files` may now be set: S0's P0525 for it is removed from `shapes11.go`. Plan counts the bytes of the tenant's live contents, adds what the changeset stores and takes off what it retires. A changeset that adds bytes and ends past the quota is refused Q0203 on the first workload that stores a new content, field `files`, naming the bytes held, added, removed and the quota. The root tenant, which has no object, has the default.
- **Plan's lines** (decision 7), under each workload, after each file's existing line: `; stored: new, N bytes`, `; stored: already in this tenant`, or `; stored: new in this changeset, once` for a content two workloads of one changeset add. Then `content sha256 H, N bytes: no longer used, removed`, or `...: used by no workload once this one is gone, removed after it` for a deleted workload; and `files quota: tenant T holds A bytes of file content after this changeset, of its quota of Q (64Mi)`. A carried workload whose put does not touch its files gets `files stored inline since release 10; stored once at their next change`. A `file_content`'s own lines show `text` and `base64` as `N characters, not shown`.
- **The node's half, until F2** (`internal/view/files.go`, one line in `read.go`'s `assignment`). A stored file's bytes are read from its content in the workload's tenant when the assignment is built. A content that is gone gives the file mode -1, which the node refuses as before. The set's size bound (R0115) counts each file's base64 length from its `size` and reads no content.
- **`nextgen files --tenant T [--json]`** (`internal/cli/files.go`, `GET /v1/files` in `internal/api/files.go`, one route line in `server.go`, one `modes` line in `cmd/nextgen/files.go`). It prints the read index, the tenant's live contents and bytes against its quota, and each content's SHA-256, size, state and the workloads and files that use it. It never prints a content. A token that may not read the tenant gets H0101, as `referrers` does.
- **`scripts/files.sh`**: the ten F1 steps in fake mode, after the earlier fake steps; the `files-at` helper reads a stored file's digest from its content's name; step 1.2.9's expectation changed by design (below).

Files: `internal/admission/files.go`, `evaluate.go` (three lines), `shapes11.go` (the tenant case removed); `internal/view/files.go`, `read.go` (one line); `internal/api/files.go` and `internal/cli/files.go`, new, with `internal/api/server.go` and `cmd/nextgen/files.go` (one line each); `scripts/files.sh`; `scripts/release-11-shapes.sh` (one expectation, below).

### Differences from the plan, and why

- **The expansion runs late in evaluation, not at its start.** Decision 6 says "at the start". Run late, every check that reads the person's declaration sees it as written: the file checks, `checkShapes11`'s P0409 for a file that sets `content` or `size`, and the delete rule. The added rows then go through references, plan's lines, the write budget and the entry as any others. The writer rule (P0401) is checked before the expansion, so it never applies to a content, as decision 6 asks.
- **A person's delete of a content now gets P0409, not P0504,** because S0's P0409 branch for a delete could not be reached. One condition in `evaluate.go`'s delete rule.
- **`nextgen files` lists the workloads using each content,** as well as how many files, since a person asking why a content is held wants the names. It lists retiring contents too, marked and not counted.
- **`view workload` does not list the files' digests.** Decision 7 says it does. `internal/view`'s workload view is not in this slice's files beyond the assignment line; `get workload --field files` prints each file's reference and size, and `nextgen files` the digests.
- **The quota counts live `file_content` objects,** not "the distinct contents the tenant's live workloads use". The two are the same while collection holds, except for a workload carried from release 10 whose files are still inline: those bytes are not counted until the workload's files next change.

### Shortcuts

- **Three lines in `evaluate.go` and one in `read.go` outside `files.go`.** The call; the delete rule's condition; the display rule that hides a content's bytes in plan. And `read.go`'s line that reads a stored file's bytes for the session, which F2 replaces.
- **The quota reads every live content of the tenant,** bytes included, on each plan that sets files in it: `v.List` returns whole objects. At the default quota that is up to 64 MiB read for one plan. A sum kept in the store would remove it.
- **A content keeps the form of the first file that declared it,** `text` or `base64`. A later file with the same bytes in the other form refers to it unchanged.
- **The fake node's set size is counted, not measured:** each stored file's base64 length is computed from its size.

### Pins

Unmoved: release 11's seed `sha256:e3360f54c304c8faf86ad9359168295cd8a7e5e2b8c47c856b7fae34dbd53f84`, node protocol 15 `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, by `nextgen debug seed --check` and `nextgen debug protocol --check`.

### Results

`scripts/files.sh fake`, with `NEXTGEN` unset, on a laptop, run by `scripts/precheck.sh scripts/files.sh fake`. Every earlier fake step passed as before, 1.2.9 with its new expectation, and then:

```text
PASS plan prints each file's size and digest as before, says which contents are new and which the tenant holds, and prints no content (webcopy: 7 files "stored: already in this tenant", 1 "stored: new, 13 bytes", one file_content to create, its text shown as "13 characters, not shown")
PASS two workloads in one tenant that declare the same file share one content; when one drops it the content stays; when the last drops it the content goes in the same entry (content sha256 1c5394cafd60..., 2 files then 1; retired at index 1.62, the entry of s2's change)
PASS a deleted workload's contents wait for it and go after it (s2's tombstone at log index 66, its content's at 67)
PASS tenant b declares a file tenant a holds: b's plan says new, b is charged for it, b holds its own object, and b's token gets the not-found answer for a's (b's entry 22750 bytes, a's 22750; two objects; H0101 by name, by identity and for a's list)
PASS a changeset that passes the tenant's files quota is refused, Q0203, and writes nothing (tenant b at 64Ki holding 20000 bytes, asked 70000 more; plan and apply refused; the index stays 78)
PASS a person's put or delete of a file_content is refused, P0409 (a put, by plan and apply; a delete of s1's content, by a changes file and by nextgen delete; the index stays 78)
PASS ten pages of 200 KiB applied once and restarted twice: the store grows by under 4 bytes for each byte of content (6203749 bytes for 2048000, 3.03; measured at 14 before release 11)
PASS the same ten pages applied three times, each file changed each time: the store grows by under 3.5 bytes for each byte declared (14700299 bytes for 6144000, 2.39; measured at 6.0 before release 11)
PASS a restart of a page writes no file content: its placement's entry is under 4 KiB (page1's placements at generations 1 to 3: 2748 2454 2454 bytes, for its file of 204800)
PASS a workload carried from release 10 runs and restarts with its inline files, plan says they are inline, and a change to one stores them once (kept: its two files sent at generation 1 under release 10 and again after the raise, at generation 2 after a restart with the files still inline and no content stored; at generation 3, one file changed, both stored, 2 contents)
PASS the fake node steps
```

The two bounds are measured as Part 1 measured them: ten workloads in one tenant, each with one text file of 204800 bytes that does not repeat, each waited for on the fake node; the log's segments and `state.db` after a clean stop, less the same thirty applies with no file (1.52 MB). Run B grew the store by 6.2 MB (Part 1 expected about 6) and run A by 14.7 MB (about 18 expected). A second run gave the same figures to within 10 KB. The release 10 workload of the last step is made by release 10 built from this repository's history, as `release-11-shapes.sh` builds it (commit `03cd05c` here).

The step 1.2.9 changed by design: one placement of the example was 11346 bytes of files larger than the same workload's with none, and is now 849 bytes larger (3526 against 2677), the references and sizes; the workload's first put, 24851 bytes, carries the files once. The script now checks that the placement is within 4 KiB of the bare one and the first put larger than the files.

**The break.** `lookupContent` was made to find a content by name in tenants a, b and files when the changeset's own tenant lacks it. `scripts/files.sh fake` then failed at tenant b's step:

```text
FAIL in step "F1 Tenant b declares a file tenant a holds: new, charged, its own object; and a's object is not found with b's token": b's plan lacks "file /etc/page.txt: 20000 bytes, sha256 fdadd5ff..., mode 0444, owner the process's; stored: new, 20000 bytes"
    file /etc/page.txt: 20000 bytes, sha256 fdadd5ff..., mode 0444, owner the process's; stored: already in this tenant
```

The lookup was restored and the script passed.

**Each new step broken once**, each with `scripts/files.sh fake`, then restored:

- the quota's check off (`false &&` before it): the Q0203 step failed, plan of a changeset past the quota exiting 0;
- the delete rule's condition for `file_content` taken out: the P0409 step failed with `error[P0504] ...: delete exists for workloads, ... not file_content`;
- no content retired on a put, only after a deleted workload: the sharing step failed, plan of s2's drop lacking `content sha256 1c5394ca..., 13 bytes: no longer used, removed`;
- the retire's blanking of `text` and `base64` off: run A grew by 26.8 MB, 4.36 for each byte, and the bound failed;
- an inline file sent to the node with no bytes (`view.nodeFiles`): the carried step failed after the raise, the node printing `/etc/kept/one.conf 0 bytes`;
- the tenant lookup, above, for the isolation step.

Not broken separately: the plan step's words, and the restart step, whose break (a placement that copies the bytes) is the expansion's absence and fails the plan step first.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/files.sh fake`: build, vet, imports, `stage1`, `stage1-symlink` and `files` passed; `PRECHECK PASS (logs removed)`.
- `scripts/precheck.sh scripts/release-11-shapes.sh`: `PRECHECK PASS (logs removed)`. Its step 4 changed by design: a tenant's files quota of 1Gi now plans, and is no longer refused P0525.
- `scripts/precheck.sh scripts/stage2.sh`: `PRECHECK PASS (logs removed)`.
- `scripts/precheck.sh scripts/two-tenants.sh` (its fake node; it has no other mode): `PRECHECK PASS (logs removed)`. A first run beside four other runs failed at G3.9: an outcome decision of another workload, due by the clock, landed between the refused narrowing and its index check. Run alone, it passed.
- `scripts/carry-forward.sh --expect carried`, from `03cd05c`, the newest commit on `main` below release 11: 24 checks passed, `PASS carry-forward: CARRIED, release 11 on a store of release 10, in 21 s`.
- `nextgen debug seed --check` and `nextgen debug protocol --check`: both `ok`, at the pins above.
- `gofmt -l cmd internal` printed nothing.

**Not run here:** a real node; `scripts/files.sh`'s real-node modes; two persons in one tenant, where the second changes a workload whose contents the first wrote; a rollback that writes a removed content again; a content waiting for a deleted workload while another workload declares it; a content declared as text by one file and as base64 by another; every script not named above.

### Limits

- Every node session is still sent each file's bytes inline, so the frame's bound (R0115) is as before: about fifteen pages of 200 KiB on one node.
- A content removed by a put is gone from the store's live rows at once. An instance whose old generation restarts before its next generation is decided cannot get the removed file (decision 5's window). Not shown here.
- What a tombstone gives back in `state.db` was not measured beyond the two bounds.
- A rollback writes the old content again as a new object of the same name; that was not run.

### Assumptions, each new: for the owner to overturn

1. A retire of a content blanks its `text` and `base64` in the row, so history keeps the bytes only in the content's first revision (design).
2. The quota counts live contents only; a carried workload's inline files are not counted until they change (design).
3. The root tenant's files quota is the default, 64Mi; it has no object to set it on (code).
4. Q0203 refuses a changeset only when it adds bytes and ends past the quota. A quota lowered below what the tenant holds is accepted, and a changeset that only removes is never refused (code).
5. A content keeps the form, `text` or `base64`, of the first file that declared it (code).
6. A person's delete of a `file_content` is refused P0409 whether or not it is in use; collection is the turn's (code).
7. The plan lines' words, above (code).
8. `nextgen files` shows the workloads that use each content to anyone who may read the tenant (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0003, in place of "the declared files, content included" and the cost after it: "A placement copies each declared file's path, mode, owner, size and a reference to its content. Each distinct content is stored once in the workload's tenant, named by its SHA-256, so a restart writes no file content (release 11)."
- ADR 0008: "A file's content is removed by the turn in the entry that drops its last use by a live workload, or after a workload deleted in that entry; a person neither writes nor deletes one (P0409)."
- ADR 0022: "A content is never shared, found or counted across a tenant's line: another tenant that declares the same bytes is told new, is charged for them and holds its own copy. A tenant's files quota bounds the bytes of the contents it holds; a changeset that would pass it is refused at plan (Q0203)."
- CONTEXT.md, the content object's term, as S0's log says. The kind is `file_content`.

### Invariants

- A content is looked up, counted and referred to in the declaring tenant only.
- A placement copies a file's reference, not its bytes; a restart writes no file content.
- A content that a live workload uses is never removed; one that none uses after a changeset is removed in that changeset's entry, or after a workload deleted in it.
- A person cannot write or delete a content (P0409); its name is always the digest of its bytes.
- A workload carried from release 10 keeps its inline files, byte for byte, until a put changes them.

### The feature-table sentence

Release 11 stores a workload's declared files once by digest in the declaring tenant, never shared across a tenant's line, removes each with its last use, and bounds each tenant by a files quota; every node is still sent the bytes inline until F2.

## Build log: F1 fix

One defect that an independent check of slice F1 found, fixed on `b2061e8` (release 11, open). No seed, protocol or pin changed.

### What was built

- **The defect.** A changes file that repeats a workload as it is, beside another workload that it changes or deletes, was refused P0301 when the two share a file's content: "workload m1 ... depends on it through files[0].content; change or delete m1 in the same changeset". Nothing was written. One changes file for several workloads that share a file, applied again after one of them changed, is the ordinary case.
- **The cause, as run.** `storeFiles` builds `byID`, the changeset's rows by identity, before its loop. A put whose files, once stored, are the ones the workload has, and which changes nothing else, is taken out of the changeset, but it stayed in `byID`. Collection then counted that workload neither among the changeset's users (`usedNow` reads the changeset) nor as a live referrer in the store (a referrer in `byID` is skipped), so it retired the shared content, and the reference rule refused the entry. On the binary without the fix, each of the new step's four changes files was refused P0301 at plan, each naming the content it shares with m1 (`files[0]` to `files[3]`): both orders, the change and the delete.
- **The fix** (`internal/admission/files.go`, one line and a comment on `byID`). The dropped put is taken out of `byID` when it is taken out of the changeset, so collection finds the workload in the store as the content's live user.
- **`scripts/files.sh`**: one fake step, after the F1 sharing step. m1 declares four files, and each of m2 to m5 the bytes of one of them, so each content has two users. Four changes files repeat m1 as declared: beside m2 changed off its content (m1 first), m3 changed (m1 last), m4 deleted (m1 first) and m5 deleted (m1 last). Each plans with m1 unchanged and no removal of m1's content, applies with neither m1 nor its content written, and leaves the content found. Once m2 and m3 have restarted with their new bytes and m4 and m5 are tombstoned, `nextgen files` lists each of the four contents used by m1 alone, m1's instance keeps its generation, and the fake node's `file m1/0 ...` lines are the same four, printed again with each new set.

Files: `internal/admission/files.go`, `scripts/files.sh` (the one step).

### Differences from the plan, and why

None. The check's suggested fix was the right place: the map was wrong, not collection's rule.

### Pins

Unmoved: release 11's seed `sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226`, node protocol 15 `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, both `ok` by `nextgen debug seed --check` and `nextgen debug protocol --check`.

### Results

`scripts/files.sh fake`, with `NEXTGEN` unset, on a laptop with a fake node. Every earlier fake step passed as before, and then:

```text
PASS a changes file that repeats an unchanged workload beside one it changes, and beside one it deletes, the two sharing a content, is taken: the shared content stays, the unchanged workload's instance keeps its generation, and the node is sent the same bytes (m1 first and last, beside m2 and m3 changed and m4 and m5 deleted; m1 at generation 1 throughout; its four files' lines the same each of the 8 times the node printed them; each content then used by m1 alone)
```

The F1 steps after it passed as before.

**The break.** With the fix's line taken out, `scripts/files.sh fake` failed at the new step:

```text
FAIL in step "F1 fix: a changes file repeats an unchanged workload beside one it changes or deletes, the two sharing a content": nextgen plan -f .../m.1 --tenant files exited 2, want 0: plan for root/files, read at index 1.77
= workload m1 ... (unchanged)
error[P0301] jk66shxeczo5g5s3e5s4w2lus6g57vpcjyvrq34th2lzv4wsd2tq: workload m1 ... depends on it through files[0].content; change or delete m1 in the same changeset
```

The line was restored and the script passed.

Also run, with `NEXTGEN` unset: `scripts/precheck.sh scripts/files.sh` (build, vet, imports, `stage1`, `stage1-symlink` and `files` passed; with no machine named, `files` runs only its fake steps): `PRECHECK PASS (logs removed)`; `gofmt -l cmd internal` printed nothing.

**Not run here:** a real node; m1 repeated with another field changed, so that its put stays in the changeset (that path does not use the stale entry, and was right before); two persons in one tenant; every script not named above.

### What else the map could mislead

`byID` is read in one place, collection's test for a live referrer. The quota's count (held, from the store; added, from the contents this changeset inserts; removed, from those it retires) and plan's `stored:` lines do not read it. A dropped put adds no content, since every content it refers to is held, and its plan lines are deleted with it. Before the fix the quota's `removed` also counted the content wrongly retired, but that changeset was always refused. `frameLines` runs earlier, on the declaration as written; for an update it replaces the workload's share of its node's set with the same share. That was read, not tested.

### Assumptions, each new: for the owner to overturn

None.

### Sentences for the ADRs and CONTEXT.md

None: F1's stand.

### Invariants

- A workload repeated unchanged in a changes file uses its contents as if it were not in the file: collection never retires a content it uses, in either order, beside a change or a delete.

### The feature-table sentence

F1's stands.

## Build log: F2

The control plane's half of node protocol 15. To a session at 15 a stored file travels as its digest and size, and the node asks for each content it lacks with a `FileRequest`. The session answers with the bytes only when the instance the request names is in the set last sent on that session and was sent that digest, and reads them in that instance's tenant. A session from 12 to 14 is sent the bytes inline, as release 10 sent them. A restore order to a session at 15 names the root key's identifier. The fake node speaks 15 and can still be held to 14. Nothing in the seed or the protocol changed.

### What was built

- **The assignment** (`internal/view/files.go`, `nodeFiles`, and its one line in `read.go`). A stored file is sent as `digest: {sha256, size}` with empty content, and no content is read when the assignment is built. A file stored inline before release 11 is sent with its bytes, as before, at every version. A stored file whose reference is not a content's name is sent under mode -1, which the node refuses. `view.ContentOf` turns a SHA-256 in hex into the content's name.
- **The session** (`internal/session/files.go`, with lines in `serve.go` and `session.go`):
  - `assign` finds the tenant of each workload whose files go by digest (`fileTenants`).
  - For a session from 12 to 14, `inlineFiles` reads each content in its workload's tenant, puts the bytes in the file and takes the digest away, so the frame is release 10's and R0115 counts as before. It keeps what it read for the next set on that session, up to one frame's bytes (the plan's "What could go wrong", 6). A content it cannot read gives the file mode -1.
  - Under the registry's lock, just before the set is sent, `c.files` records what each instance of the set was sent by digest: its tenant, its generation and each SHA-256 (`filesByDigest`).
  - The reader answers each `FileRequest` with one `FileContent` of the same digest (`fileRequest`). The bytes come only when the named instance is in `c.files` and was sent that digest. They are read in that instance's workload's tenant (`view.StoredContent`). Otherwise the answer holds an error and no bytes, and the log names the node, the digest, the instance and the generation. A request that names no SHA-256 is refused the same way. A failed send closes the session.
- **The restore order** (`internal/session/backups.go`). `RestoreOrder.KeyID` is set to the root key's identifier for a session at 15 or above. Below 15 it is absent, so the frame is release 10's.
- **The fake node** (`cmd/nextgen/fake_run.go`). At 15:
  - it prints one line for each set that carries a file: its encoded size and how many files go by digest;
  - it asks once in a session for each content it lacks, by tenant and digest, naming the first instance that uses it;
  - it checks each answer's SHA-256 and size against the set, and keeps a matching content in memory while an instance of its set uses it, across sessions;
  - it applies a set, and its reports acknowledge it, only once no answer is awaited;
  - it prints a file's line, with the size and digest of the bytes it holds, only for an instance that holds every content.

  `--protocol 10-14` holds it to 14 as before. A hidden `--test-ask DIGEST`, refused without `NEXTGEN_TEST_HOOKS=1`, asks once for a digest as the first instance with a file by digest, and prints the answer.
- **`scripts/files.sh`**:
  - the fix round's frame step now runs on the fake node held to 14, and is followed by the fourth PASS line's checks;
  - four F2 steps on a fresh store with tenant `f` and a second fake node, `fake-b`, after the F1 steps.

Files: `internal/session/files.go`, `serve.go`, `session.go` (two fields), `backups.go`; `internal/view/files.go`, `read.go` (one line); `cmd/nextgen/fake_run.go`; `scripts/files.sh`.

### Differences from the plan, and why

- **A request is answered for the instance it names, not for any instance that uses the digest.** Decision 9 says the session answers "for a digest that an instance in that node's own current assignment set uses". F2 asks more: the named instance is in the set last sent on that session and was sent that digest, and the bytes are read in that instance's tenant. An honest node names such an instance anyway. A node that names the wrong instance gets no bytes, so a digest is never read in another tenant on its word.
- **A file carried inline from release 10 goes inline at 15 too.** Decision 10 says the session computes the digest of a carried inline file, so an agent at 15 is sent every file by digest. Its bytes are in the placement, not in a content, so answering a request for it would mean the session keeping every carried file's bytes for each node. The schema already allows a file with content and no digest. The file is stored, and goes by digest, at its next change (F1). Until then a carried workload's files count against the frame at 15 as before.
- **The fourth PASS line is shown by the existing frame step,** run on a node held to 14, and not by a step of its own. The step and its PASS line are as they were; the new checks follow it.
- **The fake node acknowledges a set only once it holds every content.** The control plane counts an instance of an acknowledged set that is missing from the node's report as lost. A fake node that acknowledged at once and started the instance late saw `web/0` lost seven times in a row, with backoff. The real agent must do one or the other (F3, below).
- **"No R0115" in the first PASS line is the instances' diagnosis.** The session opens no R0115, and every page reads diagnosis none. Plan still prints `warning[R0115]` for 10 of the 25 applies. Admission's count of a node's set (`frameLines`, `internal/admission/files.go`) takes every file as inline whatever the node speaks. It is outside this slice's files, and the script prints the count.

### Shortcuts

- **Each `FileRequest` opens a read of the store and reads one content,** on the session's reader goroutine, so the reader takes no report while it reads. A node that lacks 25 contents of 200 KiB asks 25 times.
- **The cache for a session below 15 lives in memory, one for each session,** at most one frame's bytes, and is not shared between sessions.
- **The fake node keeps contents in memory only.** A new process asks again for everything.
- **The fake node does not refuse an instance that lacks a file** after a refused or mismatched answer. It logs the answer and runs the set. The real agent does not start such an instance (R0114).

### Pins

Unmoved: release 11's seed `sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and node protocol 15 `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, by `nextgen debug seed --check` and `nextgen debug protocol --check`.

### Results

`scripts/files.sh fake`, with `NEXTGEN` unset, on a laptop, run by `scripts/precheck.sh scripts/files.sh fake`. Build, vet, imports, `stage1`, `stage1-symlink` and `files` passed: `PRECHECK PASS (logs removed)`. Every earlier fake step passed as before, the F1 steps among them. Then the fix round's frame step, now on a node held to 14, and the F2 steps:

```text
PASS frame: five workloads at the cap (512 KiB each, about 699 KB as base64) run with their files on one node; plan of a sixth warns R0115 that its files fit beside no node's; applied, the sixth, new to the node, is sent no files and R0115 opens on it at once, while the five keep theirs and open nothing; when one of the five goes, the sixth is sent its files and R0115 ends
PASS a fake node held to version 14 is sent the bytes inline, and the sixth workload at the cap opens R0115, as before (the frame step above, run on a node at --protocol 10-14: no set by digest, no fetch and no file request, each cap's 524288 bytes printed with its digest)
PASS twenty-five pages of 200 KiB run on one fake node at version 15: every file is delivered, no R0115, and the assignment set encodes to under 64 KiB (the set of 25 files by digest is 17155 bytes as sent, for 5120000 bytes of content; each page's file printed by the fake node with the size and digest computed here; 25 contents fetched, 25 sent)
PASS the fake node is sent each content once, however many sets carry its digest (p1's content: sent once by the server and fetched once by the fake node, while 36 sets carried its digest, through p1 to p5 restarted twice and q1, which declares p1's file; 25 contents sent in all, for 26 workloads and 36 instance generations)
PASS a node that asks for a digest no instance in its set uses is answered with an error and no bytes, and the server's log names the node (fake-a asked as its own instance p1/0 for the content of other, which runs on fake-b in the same tenant)
PASS a restore order carries the root key's identifier (late's order to fake-a at 15 names key_id 487c16b4557871c0, the root key's as backup key check gives it; the same order to fake-a held to 14 names none)
PASS the fake node steps
```

The lines the script prints with them, cut:

```text
   assignment set version 26: 17155 bytes as sent, 25 declared files, 25 of them by digest
   plan warned R0115 for 10 of the 25 applies: admission's count of a node's set (frameLines) takes every file as inline, whatever the node speaks
   fake-a: test ask: content sha256 a1de490f..., as instance p1/0 generation 3
   fake-a: test ask: content sha256 a1de490f...: refused, 0 bytes: no instance of this node's assignment set is sent content sha256 a1de490f... as instance ...
   server: node fake-a: file request refused: content sha256 a1de490f... for instance ... generation 3, and no instance of the node's assignment set is sent that content as that instance
   at 15: restore f/late run ... backup newest ... key_id 487c16b4557871c0
   at 14: restore f/late run ... backup newest ... key_id none
```

The 25 pages are 5,120,000 bytes of content. Inline they would be about 6.8 MB of base64 in one set, past one frame. By digest the set is 17155 bytes. The step ends with `status --field undeclared_reads` at 0.

**The break.** The session's check that the named instance was sent the digest was removed (`case !ok || !s.sums[q.SHA256]:` made `case !ok:` in `fileRequest`). The refusal step failed, the node given another node's content:

```text
FAIL in step "F2 A node that asks for a digest no instance in its set uses is answered with an error and no bytes": fake-a's ask for other's content was answered: test ask: content sha256 a1de490f...: given, 204800 bytes, sha256 a1de490f...
```

The check was restored and the script passed.

**Each new step broken once,** each restored after its run. Each ran on a scratch copy of `files.sh`: its setup, the frame step for the fourth break only, and the F2 steps, with a binary built with the break.

- Bytes inline at 15 too (the session's bound `< FileDigestSince` taken off): the 25-page step failed. The node's set passed the frame, the pages from `p16` on were sent no files, and R0115 opened on them.
- The fake node asks for every content of every set (its check of what it holds and has asked taken out): the 25-page step's count failed first, `fetched 325 contents and the server sent 325, want 25 each`. The once step was not reached. Its own count is the same check after more sets.
- No bytes read for a session below 15 (`inlineFiles` not called): the frame step on the node held to 14 failed, `cap5/0`'s file never printed.
- No key identifier in a restore order: the restore step failed, `the restore order's key_id is none, want the root key's ...`.

**Found while building, and fixed in the fake node.** The first runs failed in the earlier fake steps. At 1.2.1 the fake node acknowledged each set at once, and the control plane counted `web/0` lost seven times while its contents were fetched. At the held step, a content dropped while the workload was held was never asked for again, because the fake node remembered having asked. The fake node now applies and acknowledges a set only once it holds every content, and forgets an ask when it drops the content.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/release-11-shapes.sh`: `PASS all steps`. Step 3's line, unchanged: `PASS a fake node held to version 14 is sent what release 10 sent it (... each of filed's four files as sent, an empty one and one of 6144 bytes among them, the same size and SHA-256 before and after; no file sent by digest)`.
- `scripts/carry-forward.sh --expect carried`, from `03cd05c`, the newest commit on `main` below release 11: 24 checks passed, `PASS carry-forward: CARRIED, release 11 on a store of release 10`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/node-link.sh`: `SKIP node-link: STAGE4_SSH is not set`.
- `nextgen debug seed --check` and `nextgen debug protocol --check`: both `ok`, at the pins above.
- `gofmt -l cmd internal` printed nothing.

After the pre-check, `files.sh`'s header comment gained the F2 steps and the lines they rely on. That was a comment only, checked with `bash -n`.

**Not run here:**

- a real node, and `files.sh`'s real-node modes;
- `scripts/precheck.sh` for any script but `files.sh`;
- two tenants with the same digest on one node, and their answers matched in order;
- a request after a set that dropped the instance, and a content retired between a set and its request;
- a session below 15 whose cached copy outlives a content;
- every script not named above.

### Limits

- **This tree's real agent offers protocol 15 and writes each file's `content` as sent.** On a real node it would start an instance with every stored file empty, until F3. Nothing of F2 should reach a real node, or a real-node step with declared files, before F3.
- **`FileContent` names neither the instance nor the tenant.** A node that asks for one digest in two tenants matches the two answers to its requests by order. The session answers in the order it reads, so the order holds. A shape that named the instance would remove the question; it is protocol 15's and was not changed.
- **A request is answered from the set last sent on that session.** A node that asks after a newer set dropped the instance gets an error. One that reconnects asks again on the new session.
- **A content retired between a set and the node's request** is answered with an error ("could not be read"). The fake node does not ask again in that session.
- Plan's R0115 warning at 15, above.

### Assumptions, each new: for the owner to overturn

1. A request is answered only for an instance of the set last sent on the same session that was sent that digest, read in that instance's tenant (design, isolation).
2. The generation a request names is logged and not checked. A set sent while the node asked may move the instance to a new generation with the same file (code).
3. A refusal says the same thing whether or not a content of that digest exists anywhere (design, isolation).
4. A file carried inline from release 10 goes inline at every version until its next change (design; decision 10 said otherwise, above).
5. For a session below 15 the session keeps up to one frame of contents and does not read them again. A content retired while a set still carries its digest can be sent from that copy, where a fresh read would send a file that does not decode (code).
6. The fake node acknowledges a set only when it holds every content the set sends by digest (code).
7. The test hook `--test-ask` (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0028, after S0's sentence on protocol 15: "A node at protocol 15 is sent each stored file by its digest and size, and asks for a content it does not hold. The control plane answers only for an instance of the set it last sent on that session that was sent that digest, and reads the content in that instance's tenant. An older node is sent the bytes inline."
- ADR 0014, beside what root on a node reaches: "A node is given the content of a declared file only for an instance placed on it; asking for another digest gets an error and no bytes."

### Invariants

- A node is given a content's bytes only for an instance of the set last sent to it, that was sent that digest, read in that instance's tenant.
- A session below 15 is sent what release 10 sent it: every file's bytes inline, under the frame's bound, with no digest and no key identifier.
- The assignment carries no content's bytes for a stored file; it is built without reading one.

### The feature-table sentence

Release 11 sends a node at protocol 15 each stored file by digest, and gives it a content's bytes only for an instance placed on it, once for each node; an older node is sent the bytes inline, and a restore order names the root key's identifier.

### For slice F3: what the agent must do, message by message

1. **Hello.** It offers versions up to 15 already. Held to 14 (`NEXTGEN_TEST_PROTOCOL_MAX=14` with `NEXTGEN_TEST_HOOKS=1`) it is sent release 10's frames.
2. **Assign.** A file with `digest` set has empty `content`. A file with no `digest` carries its bytes, as before; a workload carried from release 10 sends files this way until they change. Mode -1 is still a file to refuse. For each `digest` file the agent looks for the content in its own copy, one folder for each tenant (the assignment's `tenant` path), only root reaching it.
3. **FileRequest** `{instance, generation, sha256}`, for each content it lacks: once for each tenant and digest, however many instances use it, naming an instance of that tenant whose file has that digest in the set just received. It must be sent on the session the set came on, after the set came. The generation is logged, not checked.
4. **FileContent** `{sha256, content, error}`, one for each request, in the order of the requests. It names no instance or tenant, so two requests for one digest are matched in order. With `error` set, or with bytes whose SHA-256 or length differ from the set's, nothing is written and the instances that need the content do not start (R0114, in the node's words). Otherwise the content is written to the tenant's folder before any instance uses it.
5. **The report.** An instance of an acknowledged set that is missing from the report is counted lost. The agent already reports a new execution as `pulling` while its image is pulled; a fetch can fall in the same state. The fake node instead does not acknowledge the set until it holds every content.
6. **Restart.** An instance restarted with the control plane stopped starts from the node's copy.
7. **Cleaning.** A content no instance of the set uses any more is removed from the node's copy (the fourth F3 line).
8. **RestoreOrder.key_id**, at 15: the root key's identifier, the same value as `backup key check`'s `key` line. R0112 names the cluster's key by it.

## Build log: B fix

A fix of slice B for two findings of its independent check. An order of a run could commit one index after a hold was set. A held workload's delete ordered a backup that was kept as good. Built on `3fa7833` (release 11, open). No seed, protocol, pin or declaration changed: `controller:backups` already declared its reads of `workload.hold` and `workload.mounts` through `targets`, and of a workload's state.

### What was built

- **A decision can name what it was decided from** (`internal/admission/decide.go`). `admission.Decision` has an optional list, `Unchanged`, of objects the decision does not write, each with the revision it was read at. Admission checks each one in commit order, after the declaration's check and before any row is applied. An object at another revision, or gone, refuses the decision as stale, D0101, and nothing is written. The runtime invokes the controller again from 50 ms, doubling, and it decides from what it reads then. Every line of the change:
  - lines 60 to 70: the field `Unchanged []Unchanged` (JSON `unchanged`, left out when empty) at the end of `Decision`, with a three-line comment; the type `Unchanged`, two fields, `ID` and `Rev`, with a one-line comment;
  - lines 162 and 163: one case in `decide`'s first switch, which refuses a list longer than the rows' limit (`MaxChanges`) as too many, P0602, with its own message;
  - lines 177 to 187: one loop after the declaration's check. Each object is read by identity. An error other than not found is returned. An object at another revision, or not found, which reads as revision zero, adds a D0101 naming the object, its revision and the revision the decision was made from. Then, as after the checks before it, a refusal ends the decision.

  The list is not stored in the entry. A decision without it marshals to the same bytes as before, so its request hash is unchanged.
- **An order of a run is made on condition that no workload that mounts the volume has changed** (`internal/controllers/backups.go`). `controller:backups` lists the volume's mounting workloads with the revisions it read. The decision that orders a run carries every one of them in `Unchanged`. A hold set, a mount dropped, a retire or a tombstone of any of them between the read and the commit refuses the order, and the next invocation sees the change. Only an order carries the list: a withdraw, a good run, a failure and R0307 do not.
- **A retiring workload counts, with the hold it has.** A deleted workload keeps its mounts and its hold until its tombstone. `explain` names it "NAME (retiring)".
- **A volume that no workload mounts is ordered nothing,** and R0307 does not open; an open R0307 stays open, as under a hold. `explain` says "no workload mounts it". A run in flight is left to end and its report is taken, since the volume's data is as it was when the run began. When a workload that is not held mounts the volume again, the period starts again from the newest good backup, so a run is ordered at once when one is owed.
- **A workload that begins to retire invokes `controller:backups` for the volumes it mounts** (`internal/controllers/feed.go`, one case in `released`). A `targets` read of a row's state now leads, at the row's retire, to every object the row refers to. Before, it led nowhere at a retire: it led to the references an update dropped and, at the tombstone, to all of them. `controller:instances` and `controller:retirement` declare the same kind of read and are now invoked at a referrer's retire too. From their code, they decide nothing then, since a retiring row keeps its references.

Files: `internal/admission/decide.go`; `internal/controllers/backups.go` and `feed.go`; `scripts/backup-schedule.sh` (steps B.3 to B.5, five commands of its helper, a helper that stops fake-0, and the header).

### How the condition is expressed, and what it costs

The condition is a list of identity and revision pairs on the decision. Admission checks it with one read of each object by identity, in commit order, under the same lock as the rest of the decision. It is the store's staleness rule (D0101), which an update row already applies to the row it writes, extended to rows the decision does not write.

- **Refusals.** An order is refused when any field of any mounting workload changes between the read and the commit, not only `hold`: an image, a port or a file as well. The window is the time a decision waits for its commit, a few milliseconds. A refused order is decided again from 50 ms. The next invocation that succeeds clears the failure from `explain`. In B.3, 3 of 36 holds aimed at the due time met an order in that window, in each of two runs.
- **Admission.** One read by identity for each mounting workload, for each order: one to a few for a home volume.
- **Bytes.** None in the log, since the list is not stored.

### A workload that appears or is deleted between the read and the commit

A list of revisions names only the rows that were there at the read. Neither case can order a run under a hold:

- **A mounting workload that did not exist at the read and is written, held, before the commit.** An order needs at least one mounting workload that is not held, read at the order's read, and in the list. At the commit that one is unchanged, so not every mounting workload is held: the new one does not make the answer "held". If the read found no mounting workload, no order is made (the rule for a volume mounted by none).
- **A mounting workload deleted before the commit.** Its retire and its tombstone each move its revision, and a workload not found reads as revision zero. Either refuses the order.

### A decision replayed

Controllers give each decision a new request ID (`ident.New()`). A restarted controller therefore decides again under a new ID, and the list is checked again then. `decider.Do` resends the same decision with the same ID after Q0101 or after a result it could not learn. If the decision committed, admission replays the stored result before it checks anything; the request hash matches, since the decision is the same. If it did not commit, the list is checked again in commit order. A request stored before this change, with no list, keeps the hash it had. A temporary test, since removed, marshalled a decision without `Unchanged`, and the same decision through a copy of the old struct, and the two hashes matched. One entry added to the list changed the hash.

### Differences from the brief, and why

- **The rule that keeps the audit scan quiet is that a retiring workload counts, not the new trigger.** With a retiring workload counted with its hold, its retire does not change `controller:backups`' answer. So the audit scan would decide nothing at a missed retire either. The trigger keeps the runtime's promise that a change to a declared read invokes the controller, and makes `explain`'s memory name the retiring workload at once.
- **A run in flight when the volume becomes mounted by none is not withdrawn,** unlike under a hold or for a volume not made. Nothing writes to the volume, so its backup is a backup of what the last workload left.
- **B.4 stops the workload's node before the hold, and could not otherwise show a retiring workload.** A held workload's instance is stopped by the control plane, and a retiring workload whose instance has run nothing since the hold retires within a few indexes. With its node stopped, the instance is not reported stopped, so the workload stays retiring until the node is back.

### Shortcuts

- `feed.go`'s change is general: every controller with a `targets` read of a row's state is invoked at a referrer's retire. Only `controller:backups` needs it.
- The order is not conditional on the volume's own rows (`volume`, `volume_node`). A volume found not made, or a restore begun, between the read and the commit does not refuse it. Neither was in the findings.

### Pins

Unchanged. `nextgen debug seed --check` printed `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, the same as on `3fa7833`.

### Results

`scripts/backup-schedule.sh`, on a laptop with fake nodes and a 3 s period, `NEXTGEN` set to a binary built from this tree. Every earlier step passed as before, then:

```text
PASS holds set at the moment a run comes due: no order is committed at or after the hold's index (36 holds aimed at the due time, 3 orders refused and decided again)
  45 orders of volume aim in all, none at an index after a revision of aim with a hold; fake-0 was sent 45, each named by a committed order; 0 runs ordered before a hold and withdrawn at it; explain: held, and no failed invocation in this run's memory
PASS a held workload that is deleted: no run of its volume is ordered while it retires or after it is gone; a workload that mounts the volume and is not held brings the backups back (held at 1.731, deleted at 1.733, retiring with its node stopped for 8 s, retired at 1.749, then 8 s: no order from the hold on; workload back, not held, mounted it at 1.766, a run ordered at 1.768 and good at 1.769)
PASS the audit scan decided nothing: audit_decisions 0, undeclared_reads 0
PASS all steps
```

B.3 holds each order against the workload's revisions from `history --id`, as the check did. Each round lifts the hold, waits for the good run the lift orders, and sets the hold a chosen 0 to 160 ms before the next run comes due. A refused order is logged by the server, one line each:

```text
controller:backups: decision refused, read again later: error[D0101] aim: stale: the object 01a26ca9-1df6-7b89-bee1-bca4972f29f1 is at rev 1.48, decided from 1.47 (volume a/aim: orders run 2af63401 on node fake-0)
```

No order of `aim` followed any of the three until the next lift, and `explain volume aim` printed no failed invocation, so a later invocation of the pair succeeded with the hold in view. The audit scan, run by `nextgen audit` at the end, decided nothing. That line is from the first run, which passed B.3 with the same figures and stopped at B.4 on a helper missing from the script (fake-0 could not be stopped), since added.

In B.4, `explain volume gone` printed, while the workload retired: "waiting volume a/gone: every workload that mounts it is held (gone (retiring)); no backup is ordered and R0307 does not open until a hold is lifted". After its tombstone: "waiting volume a/gone: no workload mounts it; no backup is ordered and R0307 does not open until a workload mounts it". When `back` mounted the volume, the newest good backup was 17 s old, more than two periods, so R0307 opened with the order and ended at the good run, as slice B's third assumption says.

**The break.** The order's condition was removed: the loop that adds each mounting workload to `Unchanged` was emptied. `scripts/backup-schedule.sh` passed every step through B.2 and failed B.3:

```text
FAIL in step "B.3 Holds set at the moment a run comes due": 3 orders of volume aim were committed after a hold: 1.428, after the revision at 1.427 with hold recovering: 1.428 controller:backups volume aim: volume a/aim: orders run 66371f0a on node fake-0 [update volume_backup aim]
1.654, after the revision at 1.653 with hold recovering: ...
1.700, after the revision at 1.699 with hold recovering: ...
```

The condition was restored, and the script passed.

**Each new rule broken once**, each with a copy of the script whose B.3 ran two rounds, then restored:

- the rule for a volume mounted by none removed (`unmounted` left empty): B.4 failed, "a run of volume gone was ordered after its held workload was gone", with three orders at 1.248, 1.257 and 1.265, the first opening R0307. This is the check's second finding;
- a retiring workload not counted: B.4 failed at its first `explain`, which read "no workload mounts it" while the held workload retired. No order was made, since the rule for a volume mounted by none covered it. That rule alone keeps every order of this case away; counting a retiring workload alone keeps it away only while the workload retires.

Not broken separately: the trigger at a retire. With a retiring workload counted, the retire does not change the answer, so no step can see its absence; `explain` evaluates the controller anew and does not show it either.

Also run on this tree:

- `scripts/precheck.sh scripts/backup-schedule.sh`, with `NEXTGEN` unset: build, vet, imports, `stage1`, `stage1-symlink` and `backup-schedule` passed; `PRECHECK PASS (logs removed)`.
- With `NEXTGEN` set to a binary built from this tree: `scripts/controllers.sh` and `scripts/stage2.sh`, run because the runtime's `targets` step and admission changed: both `PASS`. `scripts/first-admit.sh` (its fake-node steps): `first-admit: every step passed`.
- `scripts/lose-the-machine.sh fake` (D.0, which builds its own binary): `backup-schedule`, `backup-plan` and `backup-restore` passed all steps, so the rule for a volume mounted by none broke no earlier step; `release-10-shapes` skipped, as it does at release 11; `store-backup` and `backup-offline` skipped, with no rest-server on the laptop.
- `go test ./internal/controllers/` passed; `gofmt -l cmd internal` printed nothing.

**Not run here:** a real agent or node; a volume mounted by two workloads, one held and one deleted; a restart of the server between a refused order and its next invocation; `scripts/carry-forward.sh` and every script not named above.

### Limits

- **A run the node has already started when a hold begins still reaches the target.** The control plane withdraws it and records nothing, but the backup is at the target, and `from_backup: newest` reads the target's newest. The agent is told a run is withdrawn only by its absence from the next assignment. To close this, the agent would have to stop restic when a run leaves its assignment before the snapshot is written; once it is written, the target is append-only and the agent cannot remove it, so `newest` would instead have to be read from the runs the store recorded. Neither is in this slice.
- **There is no last backup after a held workload's delete.** The volume's newest backup is the last good one before the hold, at most one period old when the hold began. The data on the node is kept until the volume is deleted.
- **A volume that no workload mounts is backed up by nothing,** including one whose workload was deleted unheld. Its newest backup is at most one period old at the delete.
- **Any change to a mounting workload refuses an order in the window,** not only a hold.

Not in this slice: stopping a run in flight on the node (`internal/agent`), as above; and the sign-in code's end, which is not kicked after a server restart inside the code's life (low; found by the check, not examined here).

### Assumptions, each new: for the owner to overturn

1. A decision may carry a list of objects it was decided from, each at a revision; one at another revision refuses it, D0101. Only an order of a backup run carries one (code).
2. A retiring workload counts as mounting the volume, with the hold it has (design).
3. A volume that no workload mounts has no run ordered and R0307 does not open. An open R0307 stays open while it is unmounted, as under a hold (design).
4. A run in flight when the volume becomes mounted by none is left to end, and its report is taken (design).
5. A `targets` read of a row's state leads, at the row's retire, to every object the row refers to, for every controller that declares one (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, after slice B's sentence on holds: "A retiring workload counts with its hold, and no backup is ordered while no workload mounts the volume, so a held workload's delete orders none. An order is made on condition that no workload that mounts the volume has changed since it was read."
- ADR 0030: "A decision may name objects it was decided from and does not write, each at the revision read; one at another revision when it commits refuses it as stale (D0101). A `targets` read of a row's state leads, at the row's retire, to every object it refers to."

### Invariants

- No order of a backup run commits at an index after which every workload that mounts the volume is held.
- No backup run is ordered for a volume that no workload mounts, nor for one whose every mounting workload, retiring ones included, is held.
- A decision with no `Unchanged` list is checked and hashed as before.

### The feature-table sentence

`controller:backups` orders no run of a volume while every workload that mounts it is held, retiring ones included, nor while no workload mounts it, and an order read before a hold is refused if it would commit after it.

## Build log: F3

The node's half of node protocol 15. The real agent looks for each file sent by digest in its own copy. It asks the control plane for a content it lacks, and checks the bytes against the digest and the size before it writes anything. It keeps the content in a folder of its tenant that only root reaches, for as long as an instance of its set uses it. A file sent with its bytes is written as before. Nothing in the seed or the protocol changed.

**THE REAL STEPS WERE NOT RUN.** The machine meant for them could not be had: the hypervisor refused to make it, for memory, and then stopped answering. No other machine was used. So none of the five F3 lines has been printed, and the one break has not been shown on a real node. What was run is under Results. The commands that run the rest are under "To run the real steps". Until they pass, this agent is as unproven on a real node as F2 left it.

### What was built

- **The node's copy and its fetches** (`internal/agent/agent/files.go`, new; the parts that touch no session in `filecontent.go`, new).
  - **The copy** is `DIR/file-contents/TENANT/SHA256` under the agent's state directory. `TENANT` is the assignment's tenant path with `.` for `/` (`root`, `root.files`). Folders are 0700 and each content 0400, all root's, written by rename with fsync. The tenant's names and the digest are checked before they go into a path. A copy is read back with its SHA-256 and size checked; one that does not match is removed and fetched again.
  - **Asking.** An execution that needs a content the node lacks waits for it. The session loop alone sends requests: after each set, and when a new wait begins. One `FileRequest` goes for each tenant and digest, however many executions wait. It names the first instance of the last set that is sent the digest, with its generation. Nothing is asked before the session's first set.
  - **Answers** are matched to requests by digest, oldest first. With bytes, they are checked against the digest and the size the set gave. A mismatch writes nothing, and every execution waiting for the content fails before its process runs, naming the file (R0114, in the node's words). An error with no bytes fails nothing (below, "An answer with an error"). A content no instance of the set uses when it comes is not kept.
  - **Cleaning.** Each set removes from the copy every content no instance of it uses, anything that is not a content (such as a write cut short), and an empty tenant folder. A node removed (S0110) loses its copy with its key.
- **The execution** (`exe.go`).
  - After the node's own check of the files, `resolve` gives each file sent by digest its bytes from the copy, waiting for a fetch when needed. The count and total are checked again with the bytes in hand.
  - The execution is reported `pulling` while it waits, as while its image is pulled; the acknowledgement is not held.
  - Told to stop while it waits, it ends stopped with nothing of its sandbox made, and its record is kept.
  - The record's notes take a digest file's size and SHA-256 from its digest.
- **The restore order's key** (`restore.go`). `RestoreOrder.key_id` at 15 goes into the restore job. The wrong-key line keeps its words up to the repository key's identifier, which `backup-node.sh` L5.3 looks for, and adds the root key's: `the backups of NAME do not open under this cluster's key (identifier REPO), derived from the root key ROOT, as nextgen backup key check names the cluster's key: another key wrote them; nothing was made, and nothing starts empty`. Below 15 the line is as before.
- **Two test hooks.** Each works only with `NEXTGEN_TEST_HOOKS=1` and a file that names a digest. Neither changes what a server sends.
  - `NEXTGEN_TEST_FILE_LIE=FILE` changes the first byte of that content as it comes, before any check, as a control plane would that sends other bytes of the same size.
  - `NEXTGEN_TEST_FILE_ASK_AS=FILE` names another instance of the set in the request for that content, so the server refuses it.
- **The session loop** (`agent.go`). The fetcher begins and ends with each session. After each set it records the set and asks. A `FileContent` goes to the fetcher, and a new wait wakes the loop to ask.
- **A test of the parts that touch no session** (`filecontent_test.go`, new). It runs on any machine, since the rest of the package builds only for Linux. It covers four things:
  - an answer's verdict: the content, a byte changed, a byte short, no bytes, each kind of refusal, and the empty content;
  - two requests for one digest matched in order across two tenants;
  - names refused before they reach a path;
  - the copy's modes and what cleaning removes and keeps.
- **`scripts/files.sh`, the real steps only.** The fake steps are unchanged. The real agent runs with the two hooks' files under the work folder, and setup checks that it is welcomed at protocol 15. The new steps are:
  - before the reboot:
    - a lie, with R0114 and nothing kept or started, then the true bytes once the hook is off;
    - a refused request that fails nothing, printing `ok`, not a PASS line;
    - a workload of two files that drops one and is then deleted;
  - after the reboot:
    - the instance placed again with nothing asked and nothing sent;
    - R0112 against a local restic REST server, version 0.15.0, its tarball pinned by SHA-256, with a repository made under another password;
    - a count over the whole run of what was fetched, sent and kept, with the copy's modes.

  The clean-up also stops the REST server and removes the step's volume group and loop device. `FILES_SSH_CONFIG` names an ssh config for `FILES_SSH`.

Files:
- `internal/agent/agent/files.go`, `filecontent.go` and `filecontent_test.go` (new);
- `agent.go`, `exe.go`, `restore.go`;
- `scripts/files.sh` (its real steps, its header and `node_up`'s real branch).

### Differences from the plan, and why

- **"Restarted with the control plane stopped" is the instance placed again after a reboot during which the control plane was stopped.** The agent starts nothing without a set from the control plane. An execution starts at most once, and each restart is a new generation the control plane places, so no instance can start while the control plane is stopped. The step shows what the line asks where it can be shown:
  - the control plane and the agent are stopped, the machine is rebooted, and both are started;
  - the next generation is sent its files by digest;
  - the agent asks for none, and the server sends none.
- **An answer with an error fails nothing.** The plan, and message 4 of the F2 log, say an error or a mismatch leaves the instances that need the content unstarted, with R0114. The supervisor asked otherwise during the build, from the independent check of F2.
  - **Why.** The control plane answers with an error when the set the request was made under is no longer its last: a content retired, or the instance moved, between a set and the request. A newer set follows.
  - **How the agent tells the two apart.** By the answer's shape, not by its words. Bytes that do not match the digest or the size are a mismatch, and fail every waiting execution with R0114. An `error` with no bytes is a refusal, whatever else comes with it.
  - **What follows a refusal.** The node asks again under the next set, if an instance of it still uses the content. If a newer set already came after the request, it asks again at once.
  - **Meanwhile** the waiting execution is reported `pulling`, with no error, and nothing is failed for it.
- **The fetch is reported as pulling; the acknowledgement is not held.** The F2 log offered either. The agent already reports a new execution `pulling` from the moment it is made until its process starts, and the control plane counts that execution as present, so an acknowledged set loses nothing. Holding the acknowledgement would hold every other instance's change in the same set behind one fetch.
- **A request names the first instance of the last set that is sent the digest,** in set order, with that instance's generation. When an execution of an older generation waits, the request still names the instance as the last set gives it.
- **R0112's line at 15 keeps release 10's words up to the repository key's identifier,** which `backup-node.sh` L5.3 looks for, and adds the root key's identifier after them.

### Shortcuts

- **Each set lists the node's copy** and removes what the set does not use: a read of one folder for each tenant, on the session loop.
- **A content is read whole into memory** before it is checked and written: at most 512 KiB, the cap of one workload's files.
- **A refusal waits for the next set,** with no timer. A control plane that refuses and sends no newer set leaves the execution pulling until one comes; the control plane's progress deadline is what notices it.
- **Cleaning is at once.** A set that drops every user of a content removes it, and a set that brings one back fetches it again.

### Pins

Unmoved: release 11's seed `sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and node protocol 15 `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, by `nextgen debug seed --check` and `nextgen debug protocol --check`.

### Results

On a laptop, with `NEXTGEN` unset:

- `GOOS=linux go vet ./...` and `GOOS=linux go build ./...`: clean. `go build ./...` for the laptop: clean. `gofmt -l cmd internal` printed nothing.
- `scripts/precheck.sh scripts/files.sh`, which runs the fake steps because `FILES_SSH` was not set. Build, vet, imports, `stage1` (54 s), `stage1-symlink` (53 s) and `files` (229 s) passed: `PRECHECK PASS (logs removed)`. The fake steps are unchanged, and the real ones printed SKIP.
- `go test ./internal/agent/agent/`, which on the laptop compiles only the untagged file and its test: `ok`, four tests.
- `bash -n scripts/files.sh`: clean.

**The break, on the laptop only.** The digest check in `judge` was made never to fire (`case !ok:` made `case false && !ok:`). The test failed:

```text
--- FAIL: TestAnswerIsJudgedByItsBytes (0.00s)
    filecontent_test.go:45: one byte changed: verdict 5, want 3
    filecontent_test.go:45: one byte short: verdict 5, want 3
    filecontent_test.go:45: no bytes and no error: verdict 5, want 3
```

The check was restored and the test passed. The break the slice asks for was not run: the same check removed, with the second F3 line failing on a real node. Read from the code, that run should go as follows:

- **`judge`'s check removed.** The changed bytes are written. The read-back check refuses them when the waiting execution reads the copy, removes them and asks again, and gives up at the third try. R0114 opens, but worded "the node's copy of content sha256 ... was removed each time it came". The step fails on the words it needs: "the bytes the control plane sent for content sha256 ... do not match it".
- **The read-back check removed as well.** The instance starts with the changed file, and the step fails with "lie started with /etc/lie.conf of sha256 ...".

**Not run:**

- every real step of `files.sh`, before the reboot and after it, and so all five F3 lines;
- the one break on a real node;
- `release-11-shapes.sh`, `carry-forward.sh`, `backup-node.sh` and every script not named above;
- two tenants with one digest on one node over a session;
- a request that crosses a newer set;
- a session that ends with requests open;
- an agent held to 14 against this agent's code.

### To run the real steps

They need one test machine: a Linux VM that may be rebooted once, with root or passwordless sudo, runsc, and the stage 4 install script's packages, and nothing of the project on it.

1. Run `scripts/stage4-vm.sh` on it (`ssh HOST 'sudo -n bash -s install' < scripts/stage4-vm.sh`).
2. Install lvm2, restic, openssl and python3 on it.
3. From `experiments/first-build`, with `NEXTGEN` unset, run `FILES_SSH=HOST FILES_SSH_CONFIG=FILE scripts/files.sh`. The fake steps take about 4 minutes on a laptop. The real steps follow, with one reboot. The whole is expected to take 20 to 30 minutes. It prints the five F3 lines among the real steps and `ok` for the refused request.
4. The break. Make `case !ok:` in `judge` never fire, and run `scripts/files.sh` with `FILES_SSH` set again; the lie step should fail on its words, as above. To see the instance start with the changed file, also remove the read-back check in `fetcher.read`. Then restore both. The script's clean-up runs pass or fail.

On a first real run, look first at four things:

- the agent's `file content sha256 ...: asked`, `fetched` and `removed` lines through 1.2.1 to 1.2.8, and whether a restart there fetches again after a set that dropped every user;
- after the reboot, whether a set without `web` comes first and empties the copy, which would fail the third line;
- the lie step against the instance controller's 5 s backoff;
- whether R0112's words reach the view whole.

### Limits

- **Nothing of this slice has run on a real node.** F2's limit stands until the real steps pass: nothing built from this tree goes on a real node with declared files.
- **`FileContent` names neither the instance nor the tenant,** so two requests for one digest in two tenants are matched by order. The session answers in the order it reads, so the order holds. A shape that named the instance would remove the question; it is protocol 15's and was not changed.
- **A request can cross a newer set.** The session records a set just before it sends it. A request the node makes under its older set after that can be refused, and the node asks again when the newer set comes, if an instance of it still uses the content.
- **A running instance whose set drops one of its files is not touched.** Read from the code, not run: the running generation keeps the copy written into its execution at start, bound read-only, until it ends. A set of the same generation changes only its live fields. The node's copy goes when no instance of a set uses it, and only a new execution of the old generation would then need to fetch it again. The third real F3 step would show the first part.

### Assumptions, each new: for the owner to overturn

1. A content is fetched only when an execution needs it, not when the set arrives (code). An instance already running is not delayed, and a content no execution waits for is never fetched.
2. The fetch is reported as `pulling`; the acknowledgement is not held (code).
3. An answer with an error and no bytes fails nothing, and the node asks again under a newer set (design, from the supervisor's message; R0114 stays for a mismatch).
4. The node's copy is `DIR/file-contents/root.TENANT/SHA256`, with 0700 folders and 0400 contents, root's. A content that does not read back to its digest and size is removed and fetched again (code).
5. Cleaning at every set, with no grace (code).
6. An execution told to stop while it waits for a content ends `stopped`, its record kept, nothing of its sandbox made (code).
7. A node removed (S0110) removes its copy with its key (code).
8. R0112's wording at 15 (code).
9. Two test hooks, `NEXTGEN_TEST_FILE_LIE` and `NEXTGEN_TEST_FILE_ASK_AS`, each needing `NEXTGEN_TEST_HOOKS=1` (code).
10. The parts that touch no session are in an untagged file with a test that runs on any machine (code). It may be dropped under the rule against over-testing; the real steps are the slice's check.

### Sentences for the ADRs and CONTEXT.md

- ADR 0028, after F2's sentence: "The node keeps each content it was given in a folder of its tenant only root reaches, for as long as an instance of its set uses it. It checks a content's bytes against its digest and size before it writes them, and starts no instance whose content did not match. An answer that refuses a content fails nothing: the node asks again under the next set."
- CONTEXT.md, under the node's copy of declared files, if the glossary takes the term: "**Node's copy**: the contents of declared files a node holds, one folder for each tenant, each named by its SHA-256. Avoid: cache (it is never shared across tenants and holds only what the set uses)."

### Invariants

- No byte of a content is written on the node before its SHA-256 and size match what the set says.
- An instance whose content did not match does not start, and the diagnosis names the file (R0114).
- A content is kept on the node only while an instance of the last set uses it, in its own tenant's folder, reachable by root alone.
- A refusal from the control plane fails no instance.

### The feature-table sentence

Release 11's node fetches each stored file by digest once, checks it before writing it to a folder of its tenant that only root reaches, starts from that copy after a restart, removes what its set no longer uses, and names the cluster's root key when backups do not open. Built, and not yet run on a real node.

## Build log: tidy2

Three small points from the checks of release 11. Plan's R0115 warning counts a node's set as a node at protocol 15 is sent it, and says in a line when only a node below 15 would pass the frame. Steps that show a refusal wrote nothing by an unmoved index wait until the index stands still. Decision 8's cost sentence says what a tenant that makes a child can do with the files quota.

### What was built

- **Plan's count of a node's frame** (`frameLines`, `internal/admission/files.go`). It counts a node's set twice. First as a node at 15 is sent it: a stored file by its digest and size, a file stored inline since release 10 as base64 (`filesSentAt15`). Then as a node below 15 is sent it: every file as base64 (`view.FilesSent`, as before). The changeset's own files are counted at 15 as the turn will store them (`asStored`), on a store that has the kind `file_content`, since plan runs before the turn stores them. A node's placed files are read by `nodeFiles`, the walk of `view.NodeFilesSent` keeping the files.
  - The warning, `warning[R0115]`, is given on the count at 15, in the same words as before. No node is sent less than that, so it holds whatever the node speaks.
  - When the count at 15 fits and the count below 15 does not, plan prints one more line under the workload, not a warning: `frame: a node below protocol 15 is sent each stored file inline, as base64: there its files add N bytes, and on node X they would not fit beside the files there, so R0115 may open on it; plan cannot tell which protocol a node speaks`. For a workload that runs now the line names the node's total and the workloads whose files would be withheld.
  - The frame line under each workload now says its bytes are counted "as a node at protocol 15 is sent them". A workload at the cap adds 160 bytes there, where it added 699,111.
- **What plan can know, and what was chosen.** A node's protocol is agreed in its session's hello and lives in the session registry. The store does not record it: `node_session` holds the agent's name, which the fake node sends the same at 14 and at 15. Plan reads only the store, so it cannot tell a node held to 14 from one at 15, and cannot say "this node is below 15". The line is printed for any node where the count below 15 passes the frame. It is a line and not a warning because a node below 15 is the exception at release 11: an agent of release 10 during a raise, or a fake node held to 14.
- **`scripts/files.sh`**:
  - the frame step keeps its check of the frame line and keeps the plan of the sixth workload at the cap, `cap6`, in a file. What plan says of R0115 is checked in the new step;
  - the 25-pages step runs plan before each apply, since apply prints only the warnings, and counts the plans and applies that warn R0115 and the plans with the line for a node below 15;
  - a new step right after it, "F2 Plan's R0115 warning", checks that no plan or apply of the 25 pages warned R0115, that at least one plan gave the line, and that `cap6`'s plan gives the line naming the node and no warning;
  - the race fix, below.
- **The race** (point 2). A step that shows a refusal wrote nothing compares the store's index before and after. A controller's decision on an earlier step, such as a certificate's diagnosis (R0401), could land between the two reads. Each such step now takes its first index once two reads 3 s apart are equal, giving up after fifteen tries and taking the last read, as `files.sh`'s quota step already did:
  - `scripts/files.sh`: a helper `still_index`, used by 1.2.4, the files quota step (Q0203, its loop moved into the helper) and the P0409 step;
  - `scripts/two-tenants.sh`: a helper `index_still` in the frame, listed in its header, used by S1.6 (`two-tenants.d/05-today.sh`), G1.2 (`10-grants.sh`), G2.1, whose first index G2.2 also compares (`20-secrets.sh`), G3.2, G3.5, G3.7 and G3.9 (`30-names.sh`), and G1.3 (`55-tokens.sh`). G1.6 and G1.7 (`10-grants.sh`) read their first index with their own `settle`, which waits for one second still; they now use `index_still`, and their second read is unchanged;
  - `scripts/release-11-shapes.sh`: a helper `still_index`, used by `refused` and by step 4's own first read;
  - `scripts/second-place.sh`: no step compares the index to show nothing was written. It reads the index only as a position (`--at`, `--from`), so nothing changed.
- **Decision 8's cost sentence** (point 3). It said a parent that makes many child tenants gives each 64 MiB. An independent check showed a tenant at files 0 made a child at 1Gi with its own token and stored bytes there. The sentence now says so, and that the files quota does not bound a tenant that makes a child: to bound it, the quota would be counted down the tree as the memory quota is, which is not built. Nothing else in the decision changed.

Files: `internal/admission/files.go`; `scripts/files.sh`, `scripts/two-tenants.sh`, `scripts/two-tenants.d/05-today.sh`, `10-grants.sh`, `20-secrets.sh`, `30-names.sh`, `55-tokens.sh`, `scripts/release-11-shapes.sh`; this plan.

### Differences from the brief, and why

- **The PASS line says what plan can do, not that it tells the two nodes apart.** The brief's line was "for the sixth workload at the cap on a node held to 14", or, if plan cannot tell the node's version, the wording built. It cannot, so the line says plan gives the sixth workload the line for a node below 15, not a warning, and gives the same line to 10 of the 25 pages' plans on the node at 15.
- **The frame step's plan checks moved to the new step.** The frame step checked that plan of `cap6` warned R0115. That is no longer true by design. The check is now the new step's, in its new form, so that the old count back fails the new step, which names the count of false warnings. The frame step's PASS line says where the check went.
- **The 25-pages step runs plan as well as apply.** Apply prints the warnings and not the lines under a workload, so the line for a node below 15 is seen only in plan.
- **The race fix touched the step files under `scripts/two-tenants.d/`.** The brief named `scripts/two-tenants.sh`. Its steps, G3.7 among them, live in those files. Only the first index read of each step changed.
- **Found while building:** the changeset's own files are still inline when plan counts the frame, since the turn stores them after plan's checks. The first build counted them inline at 15 and so said `cap6` added 699,111 bytes at 15. They are now counted as stored.

### Shortcuts

- `nodeFiles` repeats the walk of `view.NodeFilesSent`, which this slice could not change. `view.NodeFilesSent` now has no caller.
- The count at 15 is `view.FilesSent` less each stored file's base64, plus its digest's JSON. It matches the session's set at 15 for a stored file whose name and size are valid.
- A refusal's step proves nothing was written by an index that stood still for 3 s, not by reading what was written. A decision that lands later, inside the step, would still fail it. A step could instead read `log read --from` its first index and find no entry by the refused actor; no step was rewritten so.
- Each changed read waits at least 3 s, so the three scripts take longer.

### Pins

Unmoved. `nextgen debug seed --check` printed `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`.

### Results

`scripts/precheck.sh scripts/files.sh fake`, with `NEXTGEN` unset, on a laptop: build, vet, imports, `stage1`, `stage1-symlink` and `files` passed, `PRECHECK PASS (logs removed)`. The same script was run once more with `NEXTGEN` set to a binary of this tree, for its lines. The frame step and the new step:

```text
       frame: its files add 160 bytes to its node's assignment set as a node at protocol 15 is sent them, of the 4128768 bytes one set carries; its node is chosen after plan
       frame: a node below protocol 15 is sent each stored file inline, as base64: there its files add 699111 bytes, and on node fake-a they would not fit beside the files there, so R0115 may open on it; plan cannot tell which protocol a node speaks
   cap6: R0115: error[R0115] cap6's declared files are not sent to node fake-a: with them the node's assignment set would encode to 4214798 bytes, past the 4128768 bytes one 4 MiB frame of the node protocol carries
...
   the 25 pages: no R0115 warning; the line for a node below 15 in 10 of the 25 plans
PASS plan warns of R0115 for no apply of the twenty-five pages on a node at version 15, and for the sixth workload at the cap on a node held to 14 says in a line, not a warning, that a node below 15 is sent its files inline and may open R0115: plan cannot tell a node's protocol, so the pages' plans say the same once those placed would pass the frame inline (10 of the 25 plans)
```

Every other step passed as before, `PASS the fake node steps`.

**The break.** `filesSentAt15` made to return `view.FilesSent`, every file counted inline, in a scratch copy of the tree; `scripts/files.sh fake` with that binary. Every step passed through the 25 pages, the frame step among them, and the new step failed:

```text
FAIL in step "F2 Plan's R0115 warning: none for the twenty-five pages at 15; a line, not a warning, for a node below 15": plan warned R0115 for 10 of the 25 applies of pages on a node at version 15, where the session opened none and sent every file by digest
```

The scratch copy was removed. The tree has the count at 15.

`scripts/two-tenants.sh`, with `NEXTGEN` unset, run twice on a laptop. The first two runs, before G1.6 and G1.7 were changed, failed both the same way: `FAIL in step "G1.6 a write held in the queue while its token's line is removed": the index moved from 276 to 279`. The entries were controller decisions: g1-kw's outcome, ready for 1.043 s, which `settle`'s one second missed, and two R0102 outcomes for `s1-crash` at its 60 s, which the new waits before G1.6 moved into the step's window. With G1.6 and G1.7 reading their first index by `index_still`, both runs passed: `two tenants: 24 shown, 5 gaps, 11 listed, of 40 rows`, exit 0, 69 PASS lines each, `PASS G3.7` among them. The five gaps are the rows that need a real node, as before.

`scripts/release-11-shapes.sh`, with `NEXTGEN` set to a binary of this tree: `PASS all steps`; step 4's line, the index staying 7.

`gofmt -l cmd internal` printed nothing.

**Not run here:** a real node or agent; `files.sh`'s real steps; a store before release 11, where plan counts the changeset's files inline at both counts; a workload carried inline from release 10 on a node at 15 near the frame; plan's line for a workload that runs now, on a node that only a node below 15 would find past the frame (the same rule; no step makes it); `scripts/second-place.sh`, unchanged; every script not named here.

### Limits

- **Plan cannot tell which protocol a node speaks.** The line for a node below 15 is printed for every node where that count passes, whatever the node speaks. On a node held to 14 R0115 opens with only that line said, no warning.
- **The warning still counts declared files alone**, not certificates or secret values, as before.
- **An index that stood still for 3 s is not proof of nothing written**, as above. A decision on a timer, such as R0102 when a workload has not converged in 60 s, can land inside a step whenever the steps before it take longer; the G1.6 failure above was one.

### Assumptions, each new: for the owner to overturn

1. Plan's R0115 warning counts the set as a node at 15 is sent it, and the case of a node below 15 is a line under the workload, not a warning (design).
2. The changeset's own files are counted at 15 as stored, on a store with the kind `file_content` (code).
3. A step that compares the store's index first waits until it has stood still for 3 s, giving up after fifteen tries (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0028, beside protocol 15: "Plan warns of R0115 on the set as a node at protocol 15 is sent it. It cannot tell which protocol a node speaks, which only the session knows, so where only a node below 15 would pass the frame it says so in a line, not a warning."
- None for `CONTEXT.md`.

### Invariants

- Plan warns of R0115 only when the set as a node at 15 is sent it would pass the frame, the least any node is sent.
- When only a node below 15 would pass the frame, plan says so and names the node and the protocol.

### The feature-table sentence

Plan warns of R0115 on what a node at protocol 15 is sent, and says in a line where a node below 15 may still open it.

## Build log: the rehearsal of release 11, early

Run on `5802897`, release 11, open. One builder, in its own worktree; nothing committed. No Go change, and no change to `scripts/raise-rehearsal.sh`: every expectation it holds was still right for release 11, ten controllers included. This is a run, not a slice, so no break was made.

**No manual step was needed** at any point of the three runs: not after the raise, not after the reboot, not after the agent's restart.

### The machine and the command

- A fresh `nextgen-` test VM: amd64, Ubuntu 24.04, 2 CPUs and 2 GiB, the default memory. The stand fit in it.
- Prerequisites from `scripts/stage4-vm.sh install`; lvm2, python3, openssl and the DNS tools were already in the image. The volume group `nextgen` on a second, empty 20 GiB disk (`pvcreate`, `vgcreate`).
- The old tree: `git archive ba6b56f experiments/first-build`, release 10's last code commit, which the standing install runs.
- From `experiments/first-build`, with `NEXTGEN` unset: `REHEARSAL_SSH="ssh -F CONFIG HOST" REHEARSAL_OLD_TREE=<ba6b56f's experiments/first-build> bash scripts/raise-rehearsal.sh`. The script is committed without its executable bit, so `scripts/raise-rehearsal.sh` alone is refused by the shell (`Permission denied`, exit 126, before it reaches the machine). `bash` in front runs it.
- Run 1 exited 0 in 107 s from start to the machine clean again.

### Results, run 1

- `PASS H.1 release 10's stand is up and its check passes: count 2, cluster version 10, 5 of 5 instances running`
- `PASS H.1d release 10 runs the workload digest, declared by index digest, as execution ...-0000000001; release 10's image cache holds the index blob`
- `PASS H.2 up from release 11 brought the store forward in 1 finalize entry, and check passes with the count gone on: 2 -> 4`
- `PASS H.2 the cluster version is 11 (got 11); controllers lists 10; undeclared reads 0; every instance runs (5 kept, 0 started again)`
- `PASS H.3d after the reboot the workload digest runs again as ...-0000000002 (it was ...-0000000001), from the cache release 10's agent filled; pulled again: 0`
- `PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 4 -> 6; the page answered 16 s after the kernel's start; images pulled again: 0`
- `PASS H.4 after the agent's restart every instance runs (5 kept their execution and start, 0 started again), check passes and the count goes on: 6 -> 8`
- `PASS H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 0`
- `the machine is clean again`, `PASS raise-rehearsal: release 10 to 11 under data, a reboot, an agent restart and a drill, with no manual step, in 107 s`

What up printed about the store, word for word: `the new build opens the stand's store: no raise`. The server's plan at its first start under release 11, from its journal:

```text
release 11 brings this store forward from cluster version 10, in one finalize entry that adds 5 schema objects. The plan:
  ~ kind tenant revision 1 -> 2
    + files (field 7): quantity (bytes), default 67108864
  ~ kind workload revision 1 -> 2
    + sub-field content (field 38) of files (field 17): ref to file_content, not required, no default
    + sub-field size (field 39) of files (field 17): int, not required, no default
    ~ diagnosis R0115: reworded
    + diagnosis R0117
  ~ kind route revision 1 -> 2
    ~ diagnosis R0210: reworded
  ~ kind placement revision 1 -> 2
    + sub-field content (field 37) of files (field 19): ref to file_content, not required, no default
    + sub-field size (field 38) of files (field 19): int, not required, no default
  + kind file_content: declared, 4 fields
  ~ controller instances: its declaration changes in reads
      reads: + placement [(exists) node memory] by all (its own rows)
  ~ controller diagnoses: its declaration changes in diagnoses
      diagnoses: + R0117
  ~ controller sign-in: its declaration changes in reads
      reads: + sign_in [made] by self
  ~ controller backups: its declaration changes in due, reads
      due: + backup_target (field, wall clock)
      reads: + volume_node [contents] by field:volume; + workload [(exists) hold mounts] by targets
  cluster version 10 -> 11
finalize written at index 1.43: cluster version 11
```

- **The instances through the raise.** All five (page, pg, pg-backup, app, digest) kept their execution (generation 1), sandbox pid and creation time. The agent's journal shows the order of step 6 above: release 10's agent kept its session to the new server at protocol 14 (`welcomed 1.5.1, protocol 14`). The install then restarted it as release 11's agent: `welcomed 1.8.1, protocol 15` and `took back 5 running, 0 exited, 0 dropped, 0 orphans removed`.
- **After the reboot.** The agent logged `new boot: dropped 5 executions from the previous boot (node restarted)`. The instances controller's decision for each reads `execution 1 lost: node node-1 restarted (session 1.9.1); restart at once as generation 2`. The agent's only line about the digest image is `started ...-0000000002`; no line names a pull or the cache.
- **The drill.** `backup ... snapshot at index 54, log indexes 1..54 in 2 segments, 1.7M`, then the restore drill, rc 0. The backup did not leave the machine, because the stand sets no repository.

### Declared files: two more runs, from a copy of the script outside the tree

No workload of the stand declares a file, so the script says nothing about files. Two more runs on the same machine, from clean each time, used a copy of the script kept outside the repository. The copy added one workload, `filed` (busybox 1.37 by tag, user 1000, `sleep`), with one file `/etc/raise.conf` declared inline under release 10. At the end of each part the copy printed what the instance reads at that path through `runsc exec`, the agent's lines about file content, the node's copy on disk, and the workload's `files`. Both runs passed every line above, with `6 kept` in place of `5 kept`.

- **Run 2: a file carried from release 10 and never changed.**
  - Through the raise, `filed` kept execution 1, which reads `carried from release 10`.
  - After the reboot, generation 2 reads the same.
  - The agent has no file content line, and no node's copy was made. The server sent no content.
  - The workload's `files` still holds the bytes inline (`{"mode":"0444","path":"/etc/raise.conf","text":"carried from release 10\n"}`). As the F2 log decided, a carried file goes inline to an agent at 15 until its next change, and the agent at 15 writes inline bytes as before.
- **Run 3: the same, and the file changed once after the raise.**
  - The put printed `update workload filed ... rev 1.2` and `insert file_content cheowbop... rev 1.1`. The instances controller decided `revision 1.2 needs a new generation; restart as generation 2 on node-1`.
  - The server logged `node node-1: file content sha256 11c8eb05... sent, 25 bytes, for instance ... generation 2`.
  - The agent logged, word for word:
    - `file content sha256 11c8eb05cfc4e776c9715336224d101be2e0a1376a2efdaa29fff2af6d40d3da of tenant root/home: asked, as instance filed/0 generation 2`
    - `file content sha256 11c8eb05cfc4e776c9715336224d101be2e0a1376a2efdaa29fff2af6d40d3da of tenant root/home: fetched, 25 bytes, checked and kept`
  - The node's copy is `DIR/file-contents/root.home/11c8eb05...`, and generation 2 reads `changed under release 11`.
  - **After the reboot,** generation 3 started from that copy. The agent asked for nothing and the server sent nothing in that boot, and the instance reads the changed text.
  - **After the agent's restart,** generation 3 kept its execution and start.

This is the first time the node's half of protocol 15 ran on a real node: one content, one tenant, one fetch, kept through a reboot. It is not `scripts/files.sh`'s real steps, and it stands in for none of them.

### Differs from the brief

- The script's expectations needed no change. `controllers` lists ten under release 11 as under release 10, since release 11 adds no controller.
- The files runs are an addition, from a copy outside the tree, so the script the supervisor runs is unchanged.

### Limits

- One run of the script itself. The machine had 2 GiB, not the standing install's 4 GiB. amd64 only. No household app beyond the stand's own and the two added workloads. No backup off the machine.
- The node's copy was not checked for its owner and modes (0700 folders, 0400 contents). Not shown: a content removed when its last user goes, or two tenants with one digest.
- The digest case is a cache hit from release 10's cache, as it was from release 9's in the last rehearsal.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** The script's executable bit was left as committed. The brief's command needs `bash` in front of it, or the bit set.

### For the ADRs and `CONTEXT.md`

- ADR 0020, first build: "Release 11 brought a release 10 stand forward on a real node, with Postgres's data, a signed-in route and five running instances. One finalize entry was written at the server's start after the install, and no instance was started again. The release 10 agent kept its session at protocol 14 until the install restarted it at 15, and it took back every running sandbox. After a reboot every instance started with no manual step."
- `CONTEXT.md`: no new term.

### Invariants the run shows

1. **A raise keeps the data.** The count goes on through the raise, the reboot and the agent's restart.
2. **On a real node, a raise starts no instance again** when no declaration changed, and a workload with a file carried inline keeps its execution.
3. **A file stored before release 11 reaches a protocol 15 agent inline,** with no fetch. A file changed after the raise is fetched once by digest, and is started from the node's copy after a reboot with no fetch.
4. **The raised store backs up and restores.**

### The feature-table sentence

"One script rehearses the standing install's raise from release 10 to release 11 on a test machine. The store is brought forward in one finalize entry, Postgres's data are kept, and no instance is started again. After a reboot and an agent restart, every instance is back with no manual step. A file changed after the raise is fetched by digest once, and a reboot starts it from the node's copy."

## Build log: F3 on a node

Slice F3's real steps, run on a test machine for the first time, on `e573de2` (release 11, open). The agent passed every step as it was merged: nothing in `internal/agent` changed. Two defects were in the script's real steps, and both are fixed. No seed, protocol or pin changed.

### What was run

- **The machine.** One fresh Linux test VM of the default size (2 CPUs, 2 GiB), made for this run and deleted after it. It was set up with `scripts/stage4-vm.sh install` and the packages lvm2, restic, openssl and python3. The script rebooted it once.
- **The real steps of `scripts/files.sh`** six times: once as written, with the fake steps (it failed); once after the first fix (it passed); three times with the break or half of it (below); then the whole script once more with the fake steps, for the result.
- **An agent held to protocol 14**, once, with a scratch script that is not kept (below).

### What failed, and which was wrong

1. **`scripts/files.sh` is not executable.** Its mode has been 644 since release 8, so `scripts/files.sh` as F3's log wrote it is refused by the shell. `bash scripts/files.sh` runs it, as `precheck.sh` does. Not changed: a mode is not a step.
2. **The script was wrong: the F3 workloads declared a port.** `lie`, `later`, `nudge` and `gone` declared `"ports":[{"port":8080}]` with the image's own server config, which listens on IPv4 only. Their instances ran but were never ready, R0110 opened, and the lie step failed at `waitv 120 lie outcome.state converged`, after its mismatch half had passed. The F3 steps read the files in the sandbox and never serve them, so the port is dropped from the five changesets. With no port declared, an instance is ready once it has been up.
3. **The script was wrong: the check that `lie` started could never fire.** The break found it. With both digest checks removed, the step failed on "lie has no R0114 after 120 s" and not on "lie started with ... the wrong file". The loop asked `view workload --field instance.state` for `running`, but that field is the placement's state (`placed`, `backoff`), never the execution's. The loop now asks the sandbox itself: a `runsc exec` that answers means the instance started. The refused step's "later is running without its file" had the same flaw and gets the same fix.

**The agent: nothing failed.** The four things F3's log said to look at first, as they ran:

- **Asked, fetched and removed, through 1.2.1 to 1.2.8.** Each of web's seven contents was asked for once and fetched once, at generation 1. One was fetched again: the server config. In 1.2.8 the set without the listen line dropped its last user and removed it, and putting the line back fetched it again. That is "cleaning is at once", as F3's shortcuts say. The running generation was not touched.
- **After the reboot,** the first set carried web, nothing was emptied, and the agent asked for nothing.
- **The lie step against the 5 s backoff.** R0114 opened on generation 1. Generation 2 came after the hook was off, fetched the true bytes, kept them and started.
- **R0112's words reach the view whole,** both identifiers included (below). The local REST server, started with no authentication, took the client's credentials and answered.

Seen and not changed: 1.2.7's content is fetched and kept before the node refuses the path through the image's link, and it is removed at the next set. And R0114's help, which is the seed's, still speaks of symbolic links when the node's words are about a mismatch.

Files: `scripts/files.sh` (the real steps only: the five changesets and the two checks).

### Differences from the plan, and why

None in the agent. In the script: the F3 workloads declare no port (2 above).

### Shortcuts

- The held-to-14 run is a scratch script, run once by hand. No script in the tree holds it.
- The refused request is made by the agent's own hook, not by a real race between a set and a request.

### Pins

Unmoved: release 11's seed `sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and node protocol 15 `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, both `ok` by `nextgen debug seed --check` and `nextgen debug protocol --check`.

### Results

From `experiments/first-build`, with `NEXTGEN` unset, on a laptop, the test VM named by `FILES_SSH`:

```text
FILES_SSH=HOST FILES_SSH_CONFIG=FILE bash scripts/files.sh
```

It took 406 s in all: the fake steps, the real steps before the reboot, the reboot (back with a new boot ID in 10 s), the real steps after it and the clean-up. Every fake step and every real step passed. The F3 lines, word for word, in the order they print:

```text
PASS a content whose bytes do not match its digest is not written, and the instance does not start (R0114, the node's words)
ok a refused request fails nothing: the content is asked for again under the next set
PASS the node's copies of a deleted workload's files are removed
PASS an instance restarted with the control plane stopped starts from the node's copy
PASS R0112 names the cluster's key by the identifier the order gave
PASS the real steps of files.sh pass on an agent at version 15: each file fetched once, written where only root reaches, bound read-only
PASS all steps; 1.2.10 is the supervisor's, on the standing install
```

Before them, on the agent at 15: 1.2.1, 1.2.3, 1.2.5, 1.2.8, 1.2.2, the kept folder, 1.2.7, and 1.2.6 after the reboot. Some of what the steps printed:

- the lie: "the node said: the bytes the control plane sent for content sha256 2a2bf318... do not match it: 33 bytes, sha256 07ee5ba9...". No copy of the content was on the node, no file under the agent's directory held lie's bytes, and lie's instance had no supervisor or sandbox. With the hook off, the next generation kept the content, 0400 and root's, and started with it.
- the refusal: "refused (no instance of this node's assignment set is sent content sha256 ... as instance ...): a newer set is coming". Three seconds on, later was `placed` with no diagnosis and no failed execution. After the next set it was asked for again as later's own instance, fetched once, and later started with it.
- the deleted workload: when two.conf was dropped, generation 1 ran until generation 2 replaced it and did not fail. Two.conf's copy was removed; one.conf's was kept and not asked for again. After the delete, gone's last content was removed and web's seven stayed.
- after the reboot: generation 5 had its 7 files by digest, none asked for and none sent.
- R0112: "the node said: the backups of files/wk do not open under this cluster's key (identifier ce5d5190fa52c424), derived from the root key fb5c4ec2844d3879, as `nextgen backup key check` names the cluster's key: another key wrote them; nothing was made, and nothing starts empty". No logical volume was made, and wk did not start.
- the count: 4 sessions, all at 15; 15 contents fetched and kept for 14 distinct, 1 of them again after a set dropped every user; 1 refused for its bytes; the server sent 16. The copy was `root.files` with 7 contents, folders 0700 and contents 0400, all root's, each matching its name.

**The break, on the node.** It ran through the real steps only, from a scratch copy of the script's top half that skips the fake steps.

- `case !ok:` in `judge` made never to fire, and the read-back check in `fetcher.read` too. The changed bytes were written under the digest's name, the instance converged with them, and the lie step failed:

  ```text
  FAIL in step "F3 A content whose bytes do not match its digest is not written, and the instance does not start": lie started with /etc/lie.conf of sha256 d506e423e0e45a959d46a6b8556cb4af6695578ea037a49d44b0dd1a2b2fac4e, where the set says a1334a2234b91f3ed81157bcef9f4e540ad7f4a6afcdae9f7806b52a870e9ca7: the instance starts with the wrong file
  ```

  The first run of this break, before fix 3, failed on "lie has no R0114 after 120 s", with lie converged on the changed bytes.
- `judge`'s check removed alone, with the read-back check in place. Each changed copy was written, then refused when read back, removed and asked for again, three times. R0114 opened, worded "the node's copy of content sha256 ... was removed each time it came", and the step failed on the words it needs: `the view of lie lacks "the node said: the bytes the control plane sent for content sha256 ... do not match it"`. So on a node the read-back check alone keeps the instance from starting.
- Both checks were restored (`git diff internal/agent` empty), and the result above was run after.

**Held to protocol 14.** On the same VM, after the script's clean-up, a scratch script ran a server and this tree's agent with `NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_PROTOCOL_MAX=14`. It applied one workload with one declared file (busybox, user 1000). The session was "welcomed 1.2.1, protocol 14". The workload converged, and the file in the sandbox had the declared SHA-256. The agent logged no line of a fetched content and the server none of a content sent, and the agent made no `file-contents` folder: the bytes came inline, as release 10 sends them.

Also run, with `NEXTGEN` unset: `scripts/precheck.sh scripts/files.sh`, `GOOS=linux go vet ./...` and `gofmt -l cmd internal`. Their results are in the hand-back.

### Limits

- **One run of each,** on one VM with one tenant on the node.
- **Not run:** two tenants with one digest over one session on a real node; a request that crosses a newer set by a real race; a session that ends with requests open; a set with no workload arriving first after a reboot (it did not happen here, so the case of an emptied copy was not seen).
- **The refused step's new check was not broken.** Breaking it would need an agent that starts an instance without its file while a refusal stands.
- **1.2.7's `instance.state` = `running` check** has the same flaw as fix 3 and can never fire. It is release 8's step, and its other checks (R0114, nothing written through the link) hold. Not changed.
- F3's limit that "nothing built from this tree goes on a real node with declared files" is lifted for what these steps show. What is listed above was not shown.

### Assumptions, each new: for the owner to overturn

1. The F3 steps' workloads declare no port (code, script). Serving is 1.2.1's and 1.2.8's to show, with the example's own config.
2. R0114's help is left as the seed has it, though its advice fits a path under a link and not a mismatch. Rewording it is a compatible change to the seed and was outside this run (code).

### Sentences for the ADRs and CONTEXT.md

None: F3's stand.

### Invariants, now shown on a node

- No byte of a content is written on the node before its SHA-256 and size match what the set says (the lie step; with the check removed, the changed bytes are written).
- An instance whose content did not match does not start, and the diagnosis names the file (R0114).
- A copy that does not read back to its digest is removed and never used (the second break).
- A content is kept on the node only while an instance of the last set uses it, in its own tenant's folder, reachable by root alone.
- A refusal from the control plane fails no instance.
- An agent held to 14 is sent the bytes inline and fetches nothing.

### The feature-table sentence

Release 11's node fetches each stored file by digest once, checks it before writing it to a folder of its tenant that only root reaches, starts from that copy after a restart, removes what its set no longer uses, and names the cluster's root key when backups do not open. Run on a real node: the five lines pass, and an agent held to 14 still starts with its files inline.

## Build log: the node stops a withdrawn backup

Built on `f33d128` (release 11, open). It narrows the limit that "Build log: B" and "Build log: B fix" left: a backup run the node had already started when a hold began on every workload that mounts the volume was withdrawn by the control plane, and still reached the target. No change to the control plane, the seed or node protocol 15: the agent already learns that a run is withdrawn, by its order's absence from the next set it is sent.

### What was built

- **The agent stops a run whose order leaves its set** (`internal/agent/agent/backup.go`). Each Assign carries every order the control plane holds for the node. When one arrives that no longer carries the order of a run the agent started and has not ended, `backupAssign` closes that run's channel, `BackupJob.Withdrawn`. The run stops where it is:
  - restic is killed by its context (`internal/restic` sends SIGKILL and waits); a process still working in the snapshot's mount is then ended, as the agent's start does for a cut run;
  - the snapshot is unmounted and removed, as a failed run's is;
  - the run's record and report say `failed`, with the words "withdrawn: the run's order left this node's set, and the node stopped the run while WHERE, before restic named a backup". Nothing is reported done. The control plane, which withdrew the run, does not take the report; the agent lets the run go after one report, as any ended run that is no longer ordered;
  - one line in the agent's log: "backup run R of NAME: withdrawn and stopped while WHERE, S s after it began: its order left this node's set; restic named no backup, the run is reported failed, and its snapshot is unmounted and removed". WHERE is how far it was: waiting for the node's backup lock, making or mounting the snapshot, opening the repository, reading the target's backups, or restic sending the volume's data.
- **Withdrawn before it began.** A run held while its volume is made (the node's own hold, "Build log: bak1st") and withdrawn meanwhile, as the control plane does for a volume it finds not made, ends with the same words and makes and sends nothing. Before, a withdrawn run whose volume was made by then went on to back it up.
- **Too late.** Once restic has named a backup, the backup is at the target, which is append-only. A withdrawal then is logged ("withdrawn after restic named backup B ...: the backup stays at the target, and the run ends as ordered") and the run ends as it would have; the control plane does not take its report.
- **What is not stopped.** A run whose order stays in the set, whatever else the set changes. A run for a volume that no workload mounts, which the control plane leaves ordered ("Build log: B fix"). A restore, and a run by hand (`nextgen agent backup`), which have no channel.
- **`scripts/backup-node.sh withdraw`**, a third mode, with the target declared as `restore` declares it (https, its own authority). It makes a volume `bs` of 1 GiB with a workload `bh` that mounts it and does nothing, so a hold on `bh` is a hold on every workload that mounts `bs`. Random data is written into the volume from the node so that restic works in the snapshot long enough to be seen; once it does, the target is stopped with SIGSTOP, as L3.3 does, so the run waits on it while a new set reaches the node.
  - W.1: the target is declared, so `bs` is ordered its first run; with restic in the snapshot and the target stopped, `bh` is held; the node's line is awaited for up to 20 s; the target is let go; once the run has ended, the target must list no backup of `bs`, the node's log must hold the line, and nothing may be left (no restic, no snapshot, no mount, no newest and no run in `volume_backup`).
  - W.2: the hold is lifted; the run the control plane then orders must end good with no command, as the only backup the target lists; then `bs` is deleted and declared again with `from_backup: newest`, and the new volume must be made from that backup.
  - W.3: the volume made from a backup is backed up at once and then every minute; 512 MiB more go in; the next run is held open as in W.1 while a workload with no volume is added, and becomes ready on the node, so the node has a new set that still orders the run. The control plane must still order it, restic must still run, and once the target is let go the run must end good and be taken.

Files: `internal/agent/agent/backup.go`; `scripts/backup-node.sh` (the header, the mode's word in the laptop's half, the https target and the helpers shared with `restore`, and the new block); this plan. `agent.go` did not change: `backupAssign` is already called with every Assign.

### Differences from the brief, and why

- **A third mode, `withdraw`, not three more steps in `restore`.** The steps need the target declared to the control plane, as `restore` does, and none of `restore`'s volumes. As a mode of its own the three run in about two minutes on a clean machine. The helpers of `restore` are shared: its block now opens for both modes, and `withdraw` runs its steps and exits before L6.8.
- **The run is held open by stopping the target**, SIGSTOP of the REST server once restic works in the run's snapshot and has sent a first pack, as L3.3 holds a run, with 128 MiB of random data written into the volume so restic is seen working. No rate limit and no test hook. What it does not show is restic killed while the target is answering (below, "Not run here").
- **`agent.go` did not change.** `backupAssign` is already called with every Assign, and every Assign carries every order the control plane holds for the node.
- **The process group.** restic is one process with no children. It is killed by its context, with SIGKILL, by `internal/restic`, which this slice does not hold and which runs it in no group of its own. Any process still working in the snapshot's mount is then ended by the same sweep as at the agent's start.

### Shortcuts

- The line says how far the run was by its stage and its seconds, not by bytes: restic's progress lines go to `internal/restic`'s reader, which keeps only the summary.
- W.3's "the node had the new set" is read from the new workload being ready on the node, not from the set itself.

### Pins

Unmoved. `nextgen debug seed --check` printed `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, as on `f33d128`.

### Results

`BACKUP_SSH="ssh -F CONFIG HOST" BACKUP_VG=VG NEXTGEN_LINUX=BIN bash scripts/backup-node.sh withdraw`, on a fresh `nextgen-` test VM (amd64, Ubuntu 24.04, the default memory of 2 GiB, restic 0.16.4 from the distribution, rest-server 0.15.0), the volume group on its own 20 GiB disk, the binary built from this tree. Two runs, both `exit 0`, 133 s and 140 s for the whole script with its setup. The first run stopped the target before restic's first pack; the script was then changed to wait for one. The second run:

```text
== W.1 a backup run in flight when a hold begins
   run 01a26d43-... in flight, restic 15074 in its snapshot, the target stopped with 0 snapshot files, 1 packs, 0 index files, 1 lock files; the hold on bh committed in 108 ms, and the node's line was seen 314 ms after the commit:
   "backup run 01a26d43-... of home/bs: withdrawn and stopped while restic sent the volume's data to the target, 5.6 s after it began: its order left this node's set; restic named no backup, the run is reported failed, and its snapshot is unmounted and removed"
   the target lists 0 backups of bs; on its disk: 0 snapshot files, 0 packs, 0 index files, 1 lock files; no snapshot of bs in the group, nothing mounted, restic gone; volume_backup bs: no newest and no run
PASS a backup run in flight when a hold begins is stopped on the node: no snapshot of it is at the target, and the node's log says it was withdrawn and stopped

== W.2 the hold is lifted
   the lift ordered a run, and no command was given: "backup run 01a26d43-... of home/bs: done: backup f7049d0e, 134223933 bytes added of 134217728 read, 1 backups listed at the target, 10.5 s (restic 0.16.4)"
   the target lists only f7049d0e; on its disk: 1 snapshot files, 9 packs, 1 index files, 0 lock files (after the stop: 0 snapshot files, 0 packs, 0 index files, 1 lock files); volume_backup bs: newest f7049d0e, failures 0
   the window, 128 MiB of new data: the last pack was written 1024 ms, the last index file 908 ms and the snapshot's file 890 ms before the agent's done line was seen
   bs deleted and declared again with from_backup newest: ngv-... made from f7049d0e (nextgen.from, made_from), the backup of the run ordered after the lift
PASS after the hold is lifted the next run succeeds with no command, and from_backup newest takes a backup made when no hold was set

== W.3 a new set that still orders the run
   run 01a26d44-... in flight, restic 22518 in its snapshot and the target stopped; workload other added and ready on the node, so the node had the new set; the control plane still ordered 01a26d44-..., restic still ran
   "backup run 01a26d44-... of home/bs: done: backup 5fff5f43, 536898586 bytes added of 671088640 read, 3 backups listed at the target, 16.4 s (restic 0.16.4)"; volume_backup bs: newest 5fff5f43
   the window, 512 MiB of new data in a volume of 640 MiB of data: the last pack was written 1119 ms, the last index file 1007 ms and the snapshot's file 985 ms before the agent's done line was seen
PASS a run whose order stays in the set is not stopped by a new set
```

The first run gave the same three PASS lines, with the node's line 250 ms after the hold's commit, nothing at all at the target after the stop (no pack and no lock: the target was stopped before restic's lock reached it), and the snapshot's file 888 ms (128 MiB) and 964 ms (512 MiB) before the done line. The script reads the agent's log every 50 ms.

**What a stopped run leaves at the target.** Stopped while it sent its first pack: one lock file, and no pack, index or snapshot. One file was under the repository's data folder while the target was stopped and none after: the pack being received when restic was killed, which the REST server did not keep once its connection closed (inferred from the counts; the server's code was not read). The lock stays until the next run, whose `restic unlock` (the agent runs one before every backup) removes it as stale: after W.2 the target held 0 lock files, and that run needed no command. A run stopped later would leave its complete packs as unreferenced data, which an append-only target keeps until a prune with a credential that may delete; that was not seen here.

**The window that remains, measured once.** Two parts, on this machine with the target on loopback:

- **The time a hold takes to reach the node.** From the hold's commit to the node's line: 250 ms and 314 ms. A hold that commits less than about 0.3 s before restic writes the backup does not stop it.
- **The last part of a run, after the backup is written.** The run's index and snapshot files are written about 0.1 s after its last pack; then the agent unmounts and removes the snapshot, lists the target and reports, about 0.9 s for 128 MiB of new data and 1.0 s for 512 MiB in a volume of 640 MiB. A withdrawal in that second is too late: the backup is at the target and stays, and the agent logs "withdrawn after restic named backup B". The part grew by about 0.1 s for four times the new data; the parts before it grow with the data.

**The break.** The stop removed: `backupAssign` marked the run gone and did not close its channel, in a binary built to a scratch path; the source was put back byte for byte. With that binary W.1 failed on the target's list:

```text
FAIL in step "W.1 a backup run in flight when a hold begins": a backup of the withdrawn run 01a26d45-... is at the target: it lists 1: a52bc667... 2026-12-13T02:40:32Z host=nextgen tags=store=...,key=...,volume=home/bs,top=70:70:0755
1 backups
```

Also run on this tree:

- `scripts/precheck.sh scripts/backup-node.sh`, with `NEXTGEN` unset: build, vet, imports, `stage1`, `stage1-symlink` and `backup-node` (no machine named, so its laptop half only) passed; `PRECHECK PASS (logs removed)`.
- `bash scripts/backup-schedule.sh`, with `NEXTGEN` unset: `PASS all steps`, `exit 0` in 260 s. It runs on fake nodes and does not run this code.
- `GOOS=linux go vet ./...` passed; `gofmt -l cmd internal` printed nothing.

**Not run here:** a stop while the target is answering, restic killed mid-stream with complete packs already sent; a run withdrawn while it waits for the node's backup lock or for its volume to be made (the control plane's "not made" case), and so a run that takes its snapshot after the hold began, which is where the stop matters most, since a run backs up the volume as its snapshot found it; a run withdrawn because its volume was deleted; a run that outlasts its period and is withdrawn for it; the agent restarted during a stop; `restore` and the default mode of this script, whose steps did not change; every script not named above.

### Limits

- **About the last second of a run.** A run whose backup restic has written when the set arrives is at the target and stays. With the time a hold takes to reach the node, the exposed span is about the last 1.3 s of a run on this machine; the target is append-only and the agent cannot remove a backup. `from_backup: newest` reads the target's newest, so it could still take one. To close that too, `newest` would be read from the runs the store recorded.
- **A set that arrives after restic has written the snapshot's file and before restic has exited** is logged as stopped, with "restic named no backup", and the run is reported failed, while the backup is at the target. That span is the time restic takes to exit after its last write; it was not measured.
- **A run that outlasts one period is now stopped.** The control plane gives up on a run not ended within one period and drops its order; the agent cannot tell that from a hold and stops it. Before, it ran on unrecorded and its backup still reached the target, so the next run sent little. At the default period of a day this needs a day-long run. At a short period a first backup longer than the period may be stopped every time, unless restic saved part of its index before the stop (inferred from restic's behaviour, not run).
- **Unreferenced packs** from a run stopped late stay at an append-only target until a person prunes with a credential that may delete.
- **The line's "how far"** is a stage and a time, not bytes.
- **A run withdrawn while it is held for its volume to be made.** `volMade` already returned when the order went; before, such a run then failed as "not made", or went on to back the volume up if it had been made at that moment. It now always ends with the withdrawn words.

### Assumptions, each new: for the owner to overturn

1. A backup run is stopped whenever its order leaves the node's set, whatever the reason: a hold, a volume found not made, a deleted volume, or a run the control plane gave up on after one period (design).
2. A stopped run is reported `failed`, with words that say it was withdrawn and how far it was: the protocol has no state for it, and the control plane does not take the report (code).
3. A withdrawal after restic has named a backup does not stop the run: it ends done and is logged as withdrawn too late (design).
4. A run withdrawn before it began, while its volume was being made, ends failed with the withdrawn words and makes and sends nothing (code).
5. The script holds a run open by stopping the target after restic's first pack, in a mode of its own (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, in place of "A run already ordered is withdrawn; one the node has started is not stopped, and its backup reaches the target, where `from_backup: newest` can take it.": "A run already ordered is withdrawn; a node that has started it stops it when its next set no longer orders it, removes its snapshot and reports nothing done. A run whose backup restic has already written stays at the target, where `from_backup: newest` can take it: in the first build that is about the last second of a run. Cost: a run that outlasts its period is stopped at the period's end."
- `docs/build-plan.md`, in release 11's list, in place of the limit "a run the node has already started when a hold begins still reaches the target": "a run the node has already started when a hold begins is stopped by the node, unless restic has already written its backup". `AGENTS.md`'s first paragraph states the same limit and changes with it.
- None for `CONTEXT.md`.

### Invariants

- A backup run whose order leaves the node's set before restic names a backup leaves no backup at the target, and no snapshot, mount or process on the node.
- A run whose order stays in the node's set is not stopped by a new set.
- A stopped run leaves nothing that stops the next ordered run: it needs no command from a person.

### The feature-table sentence

"The node stops a backup run whose order the control plane withdrew, as at a hold, so that its backup does not reach the target unless restic had already written it."

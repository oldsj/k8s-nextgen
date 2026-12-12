# Recoverable: a fresh store that keeps the machine's data, and a hold while data is restored

The owner decided on 11 December 2026: no seed freeze, the Go build stays experimental, a release may need a fresh store. This overturns decisions 2 and 3 of [home-cluster.md](home-cluster.md) (the freeze, and shapes declared ahead) and changes the cost in decision 15 of [home-trial.md](home-trial.md) ("a wiped store does not know the old volume"). So a fresh store must be cheap on a machine that holds real data. This plan is the smallest work for that, on one node, planned at commit `0b9eeb6`.

- **(a) Adoption.** A fresh store takes up what is already on its machine: the Pinned volumes with their data, the secrets file and its root key, the certificate and the ACME account.
- **(b) A recovering hold.** A workload can be held so that it does not run while its data is restored. Lifting the hold is a reviewable change.
- **(c) One script,** `scripts/recoverable.sh`, shows both from outside.

## The three answers

1. **Is (a) one slice?** No. It is three, because the three things live in three places, and a fourth thing was found that the brief does not list. Volumes are at the node (A1). The secrets file is in the control plane (A2). The certificate and the account are not held by the gateway at all: they are two secrets in the same file and one decision in the store, guarded by a rule that a person cannot write them (A3). The fourth is the DNS records the earlier store wrote (A4). The outside opinion ("one slice at the node and in home-stand.sh") is right for volumes alone, with one correction: today nothing on the node says which tenant and name a volume belonged to, so the node must first write that down.
2. **Does (a) need a seed change or a node protocol change?** Neither, and no release or pin change. It must not have one: the build that writes the labels and names has to open the present store, so that what the stand holds today is labelled before the first raise. One condition is under "What could go wrong", 5.
3. **Can (a) be built before (b)?** Yes, and it should be. (b) changes the seed, so it is a release that needs a fresh store. With (a) merged first, (b)'s release is the first real raise that keeps its data, and step 2 of the script is shown across a true raise. This departs from the run's rule that a seed change goes first in a night; the supervisor decides (decision 9).

## What exists today, checked against the code

Paths are under `experiments/first-build`.

**Volumes**

1. **A volume's storage is named by its identity in the store, and nothing else.** The logical volume is `ngv-<id>` (`internal/agent/volume/volume.go:7-9`, `:42`, `:91`; the agent calls `Ensure(id.String(), ...)` at `internal/agent/agent/volumes.go:188`). A fresh store gives the same declaration a new identity, so the node is asked for another logical volume.
2. **Nothing on the node records the tenant or the name.** The agent's record of a volume it made holds the volume group, the filesystem's UUID and a time (`volumes.go:56-60`), in the agent's directory. Logical volumes carry no tags. The Assign does carry the name, "home/db", marked "for logs" (`internal/nodeproto/schema.go:154`; built at `internal/view/read.go:693`), so the node is already told what to write down.
3. **A fresh store's Assign says "new".** `existing` is true only once the volume's `volume_node` says `contents: existing` (`read.go:691-692`), which `controller:instances` writes after the node reports the volume made (`internal/controllers/instances.go:421-459`). Told "new", the agent makes `ngv-<new id>` (`volumes.go:183-188`) and formats it, because it carries no signature (`volume.go:253-260`). The app starts on an empty volume beside its intact data, and nothing says so.
4. **The mount path already takes an existing filesystem as it is.** A device with an ext4 signature is mounted, not formatted, and its owner is not changed (`volume.go:261`, `:275-277`). So once a logical volume has the right name, no other node code needs to change.
5. **Setting a volume aside exists; removing one does not.** `Aside` renames to `ngv-aside-<id>` (`volume.go:306-320`); "Nothing in this package removes a logical volume" (`volume.go:9`).
6. **The scripts are what delete.** `install.sh remove --purge` keeps the logical volumes (`scripts/home-trial/install.sh:139-143`) but removes `/var/lib/nextgen` and `/etc/nextgen`, so the secrets file and the root key go. `home-stand.sh down` then removes every logical volume the stand made (`scripts/home-stand.sh:403-407`; its usage says "the store and the volumes too", `:11-12`). `home-stand.sh up` already moves a foreign install aside under a dated name with nothing deleted (`:256-264`).
7. **The restore drill** replaces each volume empty (`scripts/home-restore-drill.sh:329-332`), deletes the writer by hand because it "would write into the empty database first" (`:336-338`), and runs `pg_restore` inside the dump workload (`:339-343`).

**The secrets file and its key**

8. Values are in `secrets.sealed` in the store's directory (`internal/secrets/file.go:36`), under a root key outside it (`/etc/nextgen/secrets.key`). Each value is sealed to its address, **the tenant's identity**, the name and the version (`file.go:60-61`, `:264-266`).
9. **A fresh store gives every tenant a new identity, the root too** (`internal/kinds/seed.go:724`). So the old file's values do not open at the new addresses, the file does not say which tenant path an identity was, and the new store has no secret objects naming versions.
10. **A kept key with a new store directory is refused at start** ("secrets.sealed is missing, but the root key exists", `file.go:85-107`).
11. The root key also gives the cluster's authority key and the key for DNS ownership tokens (`file.go:215-233`). Keeping the key keeps both.
12. Pieces that exist: `OpenSealed` reads a sealed file from bytes with a key in memory (`internal/secrets/restore.go:70-73`); a version's `how` may be `imported` (`internal/kinds/seed.go:107`; `internal/secrets/service.go:281`).
13. `home-stand.sh up` makes the database's password with `secret generate` when the store has none (`scripts/home-stand.sh:364`). After a fresh store that is a new password, and Postgres on the kept volume still wants the old one.

**The certificate and the ACME account**

14. **The gateway holds neither on disk.** It serves the last snapshot the agent sent, from memory (`internal/agent/gateway/snapshot.go:9-10`). No file under `internal/agent/gateway` and nothing in `cmd/nextgen/gateway.go` creates or writes a file (searched for `WriteFile`, `os.Create` and `OpenFile`).
15. The account key and each certificate's key are secrets in the root tenant, `acme-account` and `tls-<domain object>` (`internal/derive/routes.go:156-160`; `internal/controllers/certificates.go:42-44`, `:432-441`, `:480`). The chain, its dates, the directory and the account's URL are a `certificate` decision in the store (`certificates.go:491-492`; `seed.go:305`). The chain is kept nowhere else.
16. **A person cannot put them back.** A secret under a reserved name is read only when its controller made it (`service.go:610-614`), and design.md's Secrets says a person "cannot set, reveal or create it in advance". So reveal-then-set by script does not carry them.
17. The controller reuses an account key it finds (`certificates.go:553-563`). A fresh store finds none, so it makes a new account and a new order at each raise. At a real authority that meets the limit on duplicate certificates.

**DNS records (not in the brief)**

18. A record's ownership token is keyed over "the cluster", which is the root tenant's identity (`internal/dnswrite/address.go:262-274`). It survives a restore and not a fresh store. So a fresh store finds its own earlier records, takes them for records "the cluster did not write" (R0213, `seed.go:565`), leaves them and does not write its own.

**Holding**

19. **A workload has no field that holds it** (`seed.go:115-129`); an instance's states are placed, backoff, stopped, done and waiting (`seed.go:278`). The only ways to stop one are to delete it or not to apply it.
20. **The control plane's restore hold covers its own outward writes only**: DNS records, certificate orders and their challenges (`internal/restore/restore.go:120-150`; asked at `internal/api/server.go:349` and `internal/controllers/records.go:846`). A workload that writes to its database or calls out is not held.
21. Work on a timer is a looping service (home-cluster.md, decision 9), so holding the workload holds its timed work. The dump workload loops (`examples/postgres/backup.sh:71-76`) and uploads each dump when `UPLOAD_URL` is set (`:36-38`): after a loss it would upload a dump of an empty database.
22. **A new workload field changes the release.** The fields `controller:instances` reads are in its declaration (`internal/kinds/controllers.go:561`), the declarations are in the seed's hash (`internal/kinds/release.go:469-491`), and a store whose declarations differ is refused (P0522, `internal/admission/declarations.go:58-66`).

## Slices, in order

| | Slice | Size | Seed | Release or pin | Node protocol | Packages |
|---|---|---|---|---|---|---|
| A1 | The node labels its volumes and adopts a named one | M | none | none | none | `internal/agent/volume`, `internal/agent/agent`, `cmd/nextgen` (agent), scripts |
| A2 | A fresh store adopts people's secrets from the kept file, under the kept key | M | none | none | none | `internal/secrets`, `internal/api`, `internal/cli`, `cmd/nextgen` (server), scripts |
| A3 | The certificate and the account are adopted, not ordered again | S | none | none | none | `internal/controllers` (certificates), `internal/secrets`, scripts |
| A4 | The earlier store's DNS records are recognised | S | none | none | none | `internal/controllers` (records), `internal/dnswrite`, scripts |
| B1 | The hold | M | **yes** | **yes**: a release number and its pin | none | `internal/kinds`, `internal/controllers` (instances), `internal/view`, `internal/cli`, scripts |
| C1 | The stand and the drill use both | S | none | none | none | scripts only |

A1 and A2 touch different packages and can be built side by side; A1 owns the new script files and A2 adds its steps after A1 merges. A3 needs A2. A4 stands alone. B1 can be built at any time and merges after A1 and A2 (answer 3).

### A1. The node labels its volumes and adopts a named one

- **Label.** Each time the agent makes a volume ready (`volumes.go`, `ready`), it sets tags on the logical volume if they are not there: the name from the Assign (`home/db`) and the filesystem's UUID. This also labels volumes made before, at the first start of the new agent under the present store. `schema.go` is not touched.
- **List.** `nextgen agent volumes --volume-group VG [--json]`, on the node, reads only: each `ngv-` logical volume with its identity, label, size, whether the filesystem's UUID is the labelled one, and whether it is mounted or set aside.
- **Never empty beside labelled data.** Told to make a new volume whose logical volume is not there, the agent first looks for a logical volume that is labelled with the same name, is not set aside, and is claimed by no volume in the Assign. If there is one, it makes nothing. Without leave to adopt it reports the volume missing, and the sentence names the logical volume found and the two ways on: adopt it, or set it aside. R0112 carries the sentence, so `view workload` shows it: an execution that cannot ready a volume ends with the node's words whether the volume was new or not (`internal/agent/agent/exe.go:234-239`; `internal/controllers/diagnoses.go:235-240`). No new diagnosis code is needed.
- **Adopt, by name.** The agent takes `--adopt-volume NAME`, repeatable. For a named volume it adopts only when exactly one candidate exists, the filesystem's UUID is the labelled one, the logical volume is at least the declared size, and it is neither mounted nor attached by a running instance. It renames the logical volume to the new identity, keeps the old identity as a tag, and goes on down the existing path (fact 4). It logs one line with both identities. Two candidates, or a failed check, is a report of missing with the reason.
- **Scripts.** `install.sh` gains a verb, `fresh`, that sets the old store aside and installs a new one: stop the units, stop every execution (`agent clean`), unmount the volumes, move `/var/lib/nextgen` and `/etc/nextgen` aside under a dated name (as `home-stand.sh:256-264` does), install, with `--adopt-volume` for each name it is given. Before it stops a running server it asks it for every volume's tenant, name and identity and compares each with the node's list: that is the check against the store that made the volume. When the old server does not run, the labels alone are the evidence and the script says so. `home-stand.sh down` keeps the volumes unless `--volumes` is given; with it, down removes them as today.
- **Steps in `scripts/recoverable.sh`**, on a test machine that is not marked live, with the Postgres example and its writer:
  - `PASS 1.1 first life: pg, its dump workload and the writer are ready; N rows acknowledged`
  - `PASS 1.2 the node lists each volume with its label, and each label matches the running store (tenant, name, identity)`
  - `PASS 1.3 a fresh store with the declarations applied again and no leave to adopt: pg is not started, R0112 names the labelled volume, and no new logical volume was made`
  - `PASS 1.4 with leave to adopt home/pg-data: the node adopted it (old identity, new identity, the same filesystem); pg is ready`
  - `PASS 1.5 the rows are there: the highest row is at least the last one acknowledged before the fresh store, with no gap` (read through the database's socket on the node; the app's password comes with A2)
  - `PASS 1.6 a volume named by no leave, and one with two candidates, are left exactly as they were`

### A2. A fresh store adopts people's secrets from the kept file

- **The file says what it holds.** The sealed file gains a sealed map of tenant identity to tenant path, kept current by the secrets service at each write and filled at start. The format stays 2; an older build ignores the map.
- **A kept key starts a new file.** With the old sealed file placed in the new store's directory as `secrets.adopt`, the server starts with the kept key, opens the old file with it (a wrong key is refused as today) and makes a new `secrets.sealed` under the same key. Without `secrets.adopt`, the refusal of fact 10 stands.
- **Adopt, by name.** `nextgen secret adopt --tenant T [NAME...] [--version N] [--plan]` takes the value at that tenant's path and name from the old file and writes it as version 1 of a new secret, `how: imported`, by the person who ran it. It takes the highest version the old file holds unless told one. The plan lists what the old file offers for the tenant, with no values. A reserved name is refused here (A3). A name the new store already has is refused.
- **Scripts.** `install.sh fresh` keeps the key in place and puts the old file at `secrets.adopt`. Before it stops a running server it reads each secret's running version and passes it. The script adopts before it applies the declarations, in place of `secret generate`.
- **Steps:**
  - `PASS 1.7 the fresh store started under the kept key and offers the earlier store's secrets by tenant path and name; no value was printed`
  - `PASS 1.8 secret pg adopted in home: imported, by the owner; its value's sha256 is the same as before the fresh store`
  - `PASS 1.9 the app signs in to Postgres over TCP with the adopted password, nobody typed it, and shows the rows`

### A3. The certificate and the account are adopted, not ordered again

- At each issue, `controller:certificates` keeps the chain and the directory beside the key, as fields of the same secret version.
- With no account key in the store, the controller takes `acme-account` from `secrets.adopt` before it makes one. With no certificate decision for a domain, it takes `tls-<domain object>` from `secrets.adopt` when the chain's leaf matches the key, the names cover the domain and its wildcard, the directory is the domain's, and the renewal time has not come. It then writes its own secret and the `certificate` decision, whose reason says adopted and from when. Anything else is an order, as today.
- A certificate issued before this slice has no chain beside its key, so the first fresh store after A3 orders once.
- **Steps:**
  - `PASS 1.10 after the fresh store the page is served with the same certificate (same serial) and the test authority's log shows no new account and no new order`
  - `PASS 1.11 a chain that does not match its key is not adopted: an order is made`

### A4. The earlier store's DNS records are recognised

- An ownership record names the cluster that wrote it. When it names another cluster and its token verifies under this store's key for the name and address in the zone, an earlier store under the same root key wrote it: the controller rewrites the ownership record under its own identity and treats the address as its own. A token that does not verify is R0213, as today.
- **Step:** `PASS 1.12 after the fresh store the zone holds one address record for each route, none is reported under R0213, and each ownership record names the new store`

### B1. The hold

- **Seed.** The workload gains `hold`, an enum of `none` and `recovering`, default `none`, and one diagnosis on the workload saying it is held, since when and by whom. Needed from the supervisor: one diagnosis code, one release number and its pin.
- **What a held workload does.** `controller:instances` stops its instance with its stop grace and places none. Its volumes stay where they are. A route to it answers as for any workload with no ready instance. It is not counted as failing and is not in backoff. `view workload` and `status` say held.
- **Lifting it** is an ordinary changeset that sets `hold` back to `none`. Its plan shows the field's change and that the workload will be started. The history shows who lifted it.
- **Steps**, in the second life, after the raise:
  - `PASS 2.1 the release was raised under the running app: a fresh store, the declarations applied again, the volume adopted, the rows there` (steps 1.3 to 1.9 again, with the first life made by the build before B1)
  - `PASS 2.2 the data volume is lost (set aside by the script); the app, the writer and the dump workload are held by one changeset; each is stopped, and each says held`
  - `PASS 2.3 volume replace --empty; pg starts empty; the dump is restored through pg; the rows are the dump's`
  - `PASS 2.4 held for two of the writer's periods and one of the dump workload's: no row above the dump's highest, no new dump file, and the upload listener saw no request`
  - `PASS 2.5 the plan of the lift names the three workloads and what starts; nothing is written by the plan`
  - `PASS 2.6 after the lift the writer goes on from the next row, and the rows have no gap`

### C1. The stand and the drill use both

- `home-stand.sh up`, on a machine whose store the new build refuses, runs `install.sh fresh` with the stand's volume names in place of failing; `check` gains a line that the stand's data is from before the raise.
- `home-restore-drill.sh` holds the writer in place of deleting it, and restores through pg.
- **Step:** `PASS 3.1 the standing install was raised: down was not run, the app's visit count went on from where it was`

## Decisions, each for the owner to overturn

1. **A label, written by the node, is the evidence of what a volume was.** *New; design.* The store that made the volume told the node its tenant and name; the node writes them on the volume. A fresh store's claim is checked against the label, and at a planned raise also against the old store while it still runs.
2. **The label is LVM tags, not a file in the filesystem.** *New; code.* Tags are read with one command and no mount. Cost: a label does not travel with a copy of the device to another volume group. A file beside `data` would travel; it needs a mount to read. For the rewrite: the label belongs with the data.
3. **Leave to adopt is given at the node, by name, in the agent's settings.** *New; design.* The store does not record that a volume was adopted; the agent's log does, and the store's decision says only that the node reports it made. Rejected: adopting any labelled volume of the right name without leave (a test that declares `home/db` on the stand's volume group would take the stand's data); a `volume adopt` command that writes `volume_node` (a person would write a decision); a field in the Assign (a protocol change).
4. **A node never makes an empty volume beside labelled data of the same name.** *New; design.* It holds whether or not anything is adopted. Cost: after a real loss the owner sets the old logical volume aside by hand before a new empty one is made.
5. **Secrets are adopted from the kept file by tenant path and name, one command per tenant, as imported.** *New; design.* Rejected: reveal and set by script (it cannot carry a generated value once the old server is gone, it passes values through the script, and it cannot carry the control plane's own secrets).
6. **A controller adopts its own secret from an earlier store under the same root key.** *New; design. It extends design.md's Secrets and ADR 0029*, which say a secret someone else wrote under a reserved name is never adopted. Here the writer was the same controller, and the proof is that the value opens under the root key at the reserved name in the earlier store's root tenant, and for a certificate that the chain matches the key. The owner may prefer an order at each raise, which costs nothing at the test authority.
7. **DNS ownership is carried by the root key, not by the store's identity.** *New; design.* Rejected for now: one cluster identity kept across fresh stores, derived from the root key. It would settle facts 9 and 18 for the root tenant at once, and it changes the bootstrap. Noted for the rewrite.
8. **The hold is a field of the workload, with one reason.** *New; design.* Not built: a hold on a tenant. The script that applies an app's declarations sets the field on each workload but the database. Cost: a workload the script misses runs. A tenant-wide hold with named exceptions is safer and is two fields; it is left for the owner to ask for.
9. **Order: A1, A2, then B1's release, then A3, A4, C1.** *New; code.* It departs from "a seed change goes first".
10. **`home-stand.sh down` keeps volumes unless told.** *New; code.* Every check that starts "from clean" then passes `--volumes`.
11. **The word.** The glossary's Adoption is admitting a machine. This plan uses the brief's "adopt" for a fresh store taking up what is on its machine. A documents pass picks the word.

## What could go wrong

1. **Two databases on one volume.** An instance of the old store may still run under its supervisor when the new agent starts. The agent never adopts a volume that is mounted or attached, and `fresh` stops every execution first. This is the check the independent review should attack first.
2. **The wrong volume under a right name.** Two logical volumes with one label (a leftover of an earlier test, or of `volume replace --empty`). The agent refuses on two candidates and names both.
3. **A staged secret version.** The old file's highest version may be one that was set and never rolled. The script passes the running version when the old server runs; when it does not, the highest is taken and the plan says which.
4. **A build older than A1 or A2 ran last.** Then volumes have no label and the file has no map of tenants. Adoption refuses, and the way on is the restore drill. The stand must run the A1 and A2 build once before the first raise; step 1.2 is the proof.
5. **A3 or A4 may turn out to change a controller's declaration.** Then it is a seed change (fact 22) and rides with B1's release. The builder says so before writing code.
6. **A tenant path that changed** between the two stores is a different name to every check here. Rename is not built.
7. **The root key is now the proof for three things**: values, the control plane's own secrets, and DNS ownership. Whoever holds it and can write the machine can make a fresh store adopt them. That was already true of a restore.
8. **A held workload's route answers an error while held,** and the control plane goes on writing that route's record and certificate. The hold stops the application, not the cluster.
9. **`pg_restore` through the database's own instance** reads the dump from standard input; it was not run for this plan.

## Not in this plan

A hold on a tenant; a hold set by the control plane itself after `nextgen restore`; adoption on a second node or of a volume from another machine; the sign-in key (people sign in again after a raise); the store's history across a raise (it stays with the old store, set aside); the script that applies the home's private folder and the script that raises a release, which this plan's `install.sh fresh` serves.

## Not verified

- No code was run. Every fact above is from reading at `0b9eeb6`.
- That a fresh store accepts the kept token file and the node enrols again with its old token was not read; `fresh` as written moves `/etc/nextgen` aside and takes a new install's tokens, which is the path `home-stand.sh up` shows today.
- That `agent clean` stops every execution and unmounts nothing it should not was taken from `install.sh`'s comments, not from the agent's code.
- LVM's tag characters were not checked on a machine. An object's name is lower-case letters, digits and hyphens (`internal/kinds/validate.go:16`) and a path joins names with `/`, which tags are expected to allow.
- design.md and ADRs 0006, 0019 and 0029 were searched for adoption and holds, not read through. Nothing found there describes a hold on a workload or the adoption of a volume by a fresh store.

## Build log: C1b

Built on `a556677` (release 7). One builder, in its own worktree; nothing committed. C1b is the second half of C1: a database is restored from a dump while its writer is held, and the writer goes on from the dump's last row. The plan's step 3.1 is C1a's raise and is not repeated here.

### What was built

- **`scripts/restore-hold.sh`**, new: the hold-and-restore steps on their own, in the test VM. The drill loses and remakes a machine's volume group on the build machine, so its steps were also put in a small script. It brings up its own server and agent, and uses the test bed's volume group `ngtestbed` as `scripts/recoverable.sh` does: it brings the test bed up when the group is not there (which installs lvm2) and takes it down at the end. From `examples/postgres` it runs pg, pg-backup and the writer, as they are. It takes a dump on demand (`/dumps/now`) and lets the writer go 20 rows past it. Then, in the order a person restores:
  1. The writer is held by a changeset that names it. The changeset is `writer.json` with `"hold": "recovering"` added. pg and pg-backup go on running.
  2. A restore of the dump without its last 64 bytes fails. The writer stays held at the same generation with R0113 open, and the table is as it was.
  3. The dump is restored through pg: `runsc exec` into pg's own instance runs `pg_restore --clean --if-exists --single-transaction --no-owner`, with the dump on standard input.
  4. Held 5 s more, the writer writes nothing.
  5. `writer.json`, which names no hold, is refused by plan and apply with P0523. The applied index does not move.
  6. The lift is `writer.json` with `"hold": "none"`. Its plan says what starts, and the writer runs a new generation. It prints "writer: from D", D being the dump's last row, then acknowledges D+1 onwards with no gap.
- **`scripts/home-restore-drill.sh`**: the second life holds the writer (H1), with the same changeset, before the node enrols. Before, it deleted the writer just before the restore. The restore moves out of pg-backup's sandbox over TCP and into pg's own instance with the dump on standard input, as one transaction. First a cut dump fails and the writer stays held (H2). Then the dump is restored and the rows are the dump's (H3). Held, the writer writes nothing (H4), and `writer.json` is refused with P0523 (H5). The lift puts the writer back, and it goes on from the dump's last row (H6). The steps from 7 on are unchanged.
- **The home's private folder** (outside this repository; nothing of it is named here):
  - *The apply script* carries each workload's hold. A workload held now is applied with its hold named. Any other is applied with no hold named, as before. So an apply never lifts a hold and is never refused for one.
  - *A new restore script*:
    1. It holds the app's workload only, by a changeset that names it, and waits until the store says it is held.
    2. It declares the app's dump workload again as a job (`lifecycle: job`) whose command restores the named dump, or the newest, into the live database from its own sandbox over the network, as one transaction. The same dump then goes through the restore check against the live database.
    3. It waits until the job is `done`, or ends in backoff with its diagnosis.
    4. On success it puts the dump workload back as declared and lifts the hold by a changeset that names `"hold": "none"`. On failure it leaves the app held and the dump workload a failed job, prints the job's last lines and diagnosis, and says how to look and how to lift.
    5. Its `plan` says what a restore would do and writes nothing. Its `dump` runs the dump workload once as a job that takes a dump with its restore check, and names that dump. Put back, the dump workload skips its start dump, so the dump named stays the newest.

### Files

- `scripts/restore-hold.sh`: new.
- `scripts/home-restore-drill.sh`: the header, the second life's steps 3 and 6, and `clean`.

Not touched: `internal`, `cmd`, any pin. `git diff a556677 -- internal cmd` is empty.

### Differences from the plan, and why

1. **The steps run in `restore-hold.sh`, not in a run of the drill.** The drill destroys and remakes the volume group on the build machine, which is not this slice's machine. The drill's new steps use the same commands as the script.
2. **The drill restores through pg's own instance**, as the brief asks, and no longer from pg-backup's sandbox over TCP. The drill used to show `pg_restore` signing in over TCP with the password restored from the secrets. Now the writer shows it after the lift, in H6.
3. **The private restore goes through the dump workload's sandbox, over the network**, not through pg's own instance. The build has no command that runs a step in an instance, and a script on the laptop has no root on the node. A separate restore workload cannot read the dumps volume, because a volume is attached by one live workload only, held or not (R0302). So the dump workload itself becomes the job.

### Shortcuts

- `runsc exec` into pg's instance is root on the node. `restore-hold.sh` and the drill run there, as the test scripts do.
- The private folder's demonstration harness is a scratch script outside the tree. It drives the private scripts against a scratch server in the test VM, in a scratch tenant, with the same Postgres and dump declarations and a stand-in for the app.

### Found wrong

- **A running execution's output lines are not in `view workload`.** The node reports the last lines only when an execution ends (`lastLines` at the end or at a failed start). The first form of the dump-now mode waited through the API for the dump workload's own start dump, which never showed. Now it skips that start dump (above).
- **A dump cut in half did not test the one transaction.** The first runs used one. `pg_restore` failed while reading its table of contents, before it dropped anything, so the restore without `--single-transaction` also passed (break K3 at first). On the stand-in's 3.5 KB dump, cuts of 200, 400 and 800 bytes from the end also failed before any table was made, and a cut of 64 made the three tables first. The failing restore is now the dump without its last 64 bytes, in the script, the drill and the harness. A much larger dump with a cut of 64 bytes loses only the end of its last data block, which fails later still.
- **lvm2 was not on the test VM as found.** Another script's `install.sh remove --purge` removes it. It was installed for these runs and the same packages purged after.
- **A stand-in that writes one of the app's key tables every second fails the restore check of a dump taken while it runs**, as the check means to: the check fails when those tables differ. The stand-in writes a table the check only reports, as the real app's busy rows do.

### Pins

None changed. Release 7, the seed, `internal/nodeproto` and the store's schema are as at `a556677`. No diagnosis code was allocated.

### Results

On the laptop and the test VM (`STAGE4_VM`: arm64, Ubuntu 24.04, lvm2 installed for the run), from `experiments/first-build`, NEXTGEN unset, `STAGE4_VM` exported. Docker Hub answered the pull.

- `scripts/restore-hold.sh`, from clean, after the failing restore was changed to a dump without its last 64 bytes (Found wrong):

  ```text
  pg, pg-backup and the writer ready; the dump app-<time>.dump holds 76 rows (its restore test says so); the writer goes on past it: acknowledged 158
  1. one changeset holds pg-writer: held at generation 1, R0113 open, set by owner; pg and pg-backup ready; the table has rows 161 (highest 161, last acknowledged 160), 85 of them after the dump
  PASS 1 the writer is held by a changeset that names it, before anything touches the database
  2. pg_restore of the dump without its last 64 bytes (its table of contents whole, its data cut) exited non-zero ("pg_restore: error: could not read from input file: end of file"); the writer is still held at generation 1 with R0113 open; the table is as it was (rows 161, highest 161): the restore ran as one transaction
  PASS 2 a restore that fails leaves the writer held and says so, and the database as it was
  3. pg_restore ran in pg's own instance and read app-<time>.dump on standard input, in 0 s; the table has rows 1 to 76, the dump's; rows 77 to 161, written after the dump, are gone
  PASS 3 the dump restored through pg: the rows are the dump's
  4. through the failed restore, the restore and 5 s after it: no row written (rows 76, highest 76), the writer's last acknowledgement still 160, generation 1
  PASS 4 a held writer writes nothing while the restore runs
  5. writer.json, which names no hold, applied again: plan and apply exit 2 with P0523; applied stays 22; the writer still held at generation 1 and the rows still 76
  PASS 5 the original declaration applied again during the restore is refused (P0523), and nothing starts
  6. lifted: the plan said what starts; the writer runs generation 2: "writer: from 76", then ack 77 to 118; the table has rows 1 to 118 with no gap
  PASS 6 after the lift the rows are the dump's and the writer goes on from its last row, with no gap
  restore-hold.sh: 6 of 6 passed
  ```

  So `runsc exec` passes standard input through to the process in the sandbox (plan, What could go wrong, 9).
- `scripts/precheck.sh scripts/restore-hold.sh`: build, vet, imports, stage1, stage1-symlink and restore-hold passed (restore-hold in 40 s); `PRECHECK PASS (logs removed)`.
- The private folder's scripts, by the scratch harness, against a scratch server in the test VM reached over TLS. Its server and token were set explicitly, the variable for the trial machine named nothing, and the secrets and rendered files were the harness's own:

  ```text
  PASS P2.1 the apply script from clean: pg, pg-backup and the stand-in ready
  PASS P2.2 the apply script again changes nothing (applied 21)
  PASS P2.3 the restore script's plan says what it would do and writes nothing
  PASS P2.4 its dump took a dump and named the newest
  PASS P2.5 marker written
  PASS P2.6 a restore that fails leaves the app held and says so; the database is as it was
  PASS P2.7 the apply script during the hold exits 0, keeps the hold, leaves the failed job, and writes nothing
  PASS P2.7b the apply script run twice while the hold stands: both exit 0, the hold is kept, nothing is written
  PASS P2.8 the restore script restored the newest dump with the app held: the marker is gone, the dump's rows are there, the app goes on
  PASS P2.9 the apply script after the restore changes nothing
  ```

  The figures, from the last run from clean: the failed restore (the dump without its last 64 bytes) said `restore ... of cut.dump failed, and nothing of it was kept (one transaction): pg_restore: error: could not read from input file: end of file`, and its diagnosis was `error[R0103] pg-backup: the job exited with code 1 after 0.5 s`. The restore of the newest dump said `restore ok ...; restore check ok ...: <the stand-in's table> restored 6 live 6; other tables that differ: none`, and the job was done at exit 0 after 1.1 s. The stand-in printed "standin: from 6" and went on. P2.7b ran in the run before it, on the same scripts.
- `gofmt -l cmd internal`: nothing.

### Each sub-step broken once

Each break was made in the file, run with the one command that should catch it, and taken out again (the files compared equal to the kept copies).

`restore-hold.sh`, each run through the laptop's half into the test VM:

1. **The hold**: the changeset names `"hold": "none"` in place of `recovering`. `FAIL in step "1. ...": writer-held.json lacks "committed": unchanged: nothing to propose`. The first attempt at this break did not apply: its pattern missed a quote, and the run passed unbroken. It was made again and ran as above.
2. **One transaction**: `--single-transaction` taken out of the restore. `PASS 1`, then `FAIL in step "2. ...": the failed restore changed the table: rows "169 169" before, "0 0" after; it should have run as one transaction`.
3. **The restore through pg**: `--clean --if-exists` taken out, so the restore meets the tables already there. `PASS 1, 2`, then `FAIL in step "3. ...": pg_restore of app-<time>.dump failed`.
4. **Held during the restore**: the writer lifted right after the restore. `PASS 1 to 3`, then `FAIL in step "4. ...": rows went from "87 87" to "201 201" while the writer was held`.
5. **P0523**: the refusal turned off in `internal/admission/evaluate.go` (the workload check named another kind) and the binary built from it. `PASS 1 to 4`, then `FAIL in step "5. ...": nextgen plan -f .../writer.json --tenant home exited 0, want 2`.
6. **The lift**: the lift's changeset names `recovering` in place of `none`. `PASS 1 to 5`, then `FAIL in step "6. ...": the plan of the lift lacks "starts: instance pg-writer/0, placed again as a new generation now that the hold (recovering) is lifted"`. As with break 1, the first attempt did not apply, and it was made again.

The private folder's scripts, each on the scratch stand after a full run, by a scratch script:

- **K4, the restore script's plan writes**: its plan applied the hold in place of planning it. The script itself stopped with "the store moved from 49 to 51 while planning (something else wrote)", which is P2.3's check.
- **K1, the apply script carries no hold**: the hold was not written into the held workload's put. The apply script exited 2 with `error[P0523] standin.hold: standin is held: recovering since ...`, which is P2.7's check (the apply exits 0). The applied index stayed at 57 and the hold stood.
- **K2, a failed restore lifts the hold**: the failure path lifted first. After the restore of a dump that does not exist, the stand-in read `hold none, placed`, which is P2.6's check (held after the failed restore).
- **K3, the live restore not one transaction**: `--single-transaction` taken out of the dump workload's restore. The failing restore (the dump without its last 64 bytes) dropped and made the tables before failing, and the marker row was gone, which is P2.6's check (the database as it was). The first form of this break passed: the dump cut in half failed before anything was dropped (Found wrong).

### Limits

- **`home-restore-drill.sh` was not run.** It needs the build machine, which this slice did not use. Its new steps were checked by `bash -n` and by reading against `restore-hold.sh`, whose commands they repeat.
- `pg_restore --clean` drops the objects the dump holds and then makes them again. If the live schema holds an object that the dump does not, and something depends on it, the drop fails and the one transaction rolls back. The restore fails and keeps nothing.
- Only the app is held by the private restore. A client of the database other than the app goes on writing, and then the restore check after the live restore fails and the app stays held.
- While the dump workload is the restore's job it takes no dumps, and the apply script leaves it alone. Putting it back restarts it.
- The private folder's scripts ran against a stand-in, not the app. The app's own restore on the standing install is the supervisor's demonstration.
- One node, one machine.

### Assumed, for the owner to overturn

1. **The restore in a test script goes through pg's own instance by `runsc exec`, with the dump on standard input.** *Code.* It needs root on the node. The build has no command for it (`nextgen exec` does not exist).
2. **The private restore turns the dump workload into a one-shot job** to read the dumps volume and report its result through the store. *Design.* Rejected: a workload of its own, which R0302 refuses while the dump workload holds the volume. Also rejected: deleting the dump workload for the restore, which loses its history and diagnosis.
3. **The apply script reads each workload's hold and carries it**, rather than naming `hold` in every workload. *Design.* Naming `"hold": "none"` in every put would lift any hold, and naming `recovering` would hold everything. Carrying the hold read just before keeps it. A hold that lands between the read and the apply is refused with P0523 and writes nothing.
4. **A failed restore leaves the dump workload a failed job**, so that it takes no dump of a database that may be wrong. *Design.* The cost: no dumps until a person puts it back.
5. **The live restore runs as one transaction** (`--single-transaction`). *Code.* A failure keeps nothing. The cost: one transaction holds every lock for the whole restore.
6. **After the dump-now mode the dump workload skips its start dump**, signalled by a note on the dumps volume. *Code.*

### What this means for the ADRs and `CONTEXT.md`

- **ADR 0006 (volume classes)**, on restoring a Pinned volume's data: "A database is restored from a dump with its writers held: the hold comes before the restore, a restore that fails leaves them held, and only a changeset that names `hold: none` lets them write again."
- **CONTEXT.md**: nothing new.

### The invariants the steps prove

1. **A held writer writes nothing while its data comes back** (PASS 1, 4).
2. **A restore that fails changes nothing and lifts nothing** (PASS 2, P2.6).
3. **Applying the original declarations again during a restore starts nothing** (PASS 5), and the home's apply script keeps the hold (P2.7, P2.7b).
4. **After the lift the writer goes on from the dump's last row, with no gap** (PASS 6, P2.8).

### The feature-table sentence

No row of design.md's feature table is this slice's. Nearest: volumes. The slice shows a database restored from a dump through its own instance while its writer is held, a failed restore that keeps nothing and lifts nothing, and the writer going on from the dump's last row after the lift (on a real node with gVisor sandboxes and a Pinned volume).

### Fix round

After an independent check by reading (its runs on the test VM stalled in `runsc exec`) and the supervisor's own run of `restore-hold.sh`. The check found no way to lose the database's data, restore into another database, or lift the hold after a failed restore. It listed findings in the private scripts, and the supervisor's run ended at once with "FAIL: needs lvm2 (vgcreate)": the script relied on a package the first run had installed by hand.

**In this repository.**

- **R1. `restore-hold.sh` brings its volume group.** It no longer makes `ngrh` on a loop device of its own. It uses the test bed's group, `ngtestbed`, as `scripts/recoverable.sh` and `scripts/raise-interrupted.sh` do: when the group is not there it runs `testbed.sh up`, which installs lvm2 and the test bed's other packages, and at the end `testbed.sh down`, which purges what it installed. When the group is there it removes only the volumes it made. Run from the test VM as found (no lvm2, no test bed), with NEXTGEN unset and `STAGE4_VM` exported:

  ```text
  image docker.io/library/postgres:17.12-alpine3.25 pulled from Docker Hub into the run's cache
  the test bed is up, for its volume group ngtestbed
  pg, pg-backup and the writer ready; the dump app-<time>.dump holds 146 rows (its restore test says so); the writer goes on past it: acknowledged 227
  PASS 1 the writer is held by a changeset that names it, before anything touches the database
  PASS 2 a restore that fails leaves the writer held and says so, and the database as it was
  PASS 3 the dump restored through pg: the rows are the dump's
  PASS 4 a held writer writes nothing while the restore runs
  PASS 5 the original declaration applied again during the restore is refused (P0523), and nothing starts
  PASS 6 after the lift the rows are the dump's and the writer goes on from its last row, with no gap
  restore-hold.sh: 6 of 6 passed
  removed 13
  the test bed is down
  ```

  `scripts/precheck.sh scripts/restore-hold.sh`, NEXTGEN unset and `STAGE4_VM` exported, from the VM as found again: build, vet, imports, stage1, stage1-symlink and restore-hold passed (restore-hold in 39 s); `PRECHECK PASS (logs removed)`. After each run the VM had no lvm2, no loop device, no `nextgen0` and no `/run/nextgen`; `/var/tmp` held what it held before, and the run's image cache, which the header says to remove by hand.
- **R2. H1 in `home-restore-drill.sh` waits for the writer to read `held` before the new node enrols. By the code it does not die there.** The restore names the lost node (`--node-lost node-1`). At its start the restored server ends that node's record: the session registry's `Start` removes each node given as lost whose record is still the backup's, and marks its `node_session` removed. The instance controller's hold (`holdInstance`) waits for the node to report the execution stopped only while the node's record is not removed. With the record removed it decides `held` at once ("node node-1 was removed, so the stop of execution N is not waited for"). An instance already moved to `waiting` or `backoff` reads `held` at once too. A held control plane after a restore holds only its writes outside the machine (certificates, sign-in, DNS records), not the instance controller. H1 is unchanged but for a comment that says why, and its failure message now names the writer's diagnosis. **The drill was still not run.**

**In the home's private folder** (outside this repository; nothing of it is named here):

- **P1.** The restore is explicit: `restore.sh run NAME`, NAME a dump's file name or the word `newest`. With no argument the script prints its usage and the newest dump the store knows of, and changes nothing. Any other word, and any name that is not a dump's file name, is refused before anything is read. The volume can be listed only by a job of the dump workload (no command runs in an instance, and a running service's output never reaches the API), so `run` first declares the dump workload as a short job that lists the volume. The name must be there; if it is not, the dump workload is put back and the script stops, and the app was never held. Then one line names the server, the tenant, the app and the dump, and only then is the app held. `restore.sh list` runs the same job on its own.
- **P2.** `run newest` takes the newest dump from that list, before the hold, and names it in that line and in its last line. The restore job is given the file's name, not the word. The usage and the README say to restore by name after an incident, because every start of the dump workload takes a dump 30 s later.
- **P3.** On success the hold is lifted first and the dump workload is put back after. The dump is in and checked by then, so a failure after the lift costs dumps, not the app. Wherever the script stops after the hold (a failure, Ctrl-C, TERM; not kill -9), its last line says what is held and which command goes on.
- **P4.** `NEXTGEN_SERVER` set without `NEXTGEN_TOKEN` is refused before anything is sent: the stand's owner token goes only through the tunnel to the stand. Every mode, and the apply script, first prints a target line: the server and how it was reached, the tenant, and the name of each setting taken from the environment.
- **P5.** `lift` is refused while the dump workload's job runs or will be started again, and `back` while it runs; `--force` overrides each.
- **P6.** Each job run (list, dump, restore) carries a run name new to it, so each is a new generation, and a dump killed before `back` never blocks the next.
- **P7, P8** are in the README's limits: a note left on the volume skips one start dump, never more, and the restore marks are never removed; a dump of an older schema restored with `--clean` drops only what the dump holds.
- The restore job waits through a restart: a job that ends without a result of its own (killed part way) is started again by the control plane, and the script says so and waits.

**The interruption tests**, by a scratch harness against a scratch server in the test VM reached over TLS, with a stand-in for the app. The server, the token and the command were set explicitly, the variable for the trial machine named nothing, and the target line said "from NEXTGEN_SERVER" each time. A filler table of 1,000,000 rows made each restore job take seconds rather than a moment. Each kill was TERM to the script unless it says KILL. After each, the marker row written after the dump was gone, the app lifted and ready, and its rows the dump's:

```text
PASS F0 dump DB-<time>.dump, the marker after it
PASS F1 no argument changes nothing; a name not on the volume stops before the hold
PASS K1 killed after the hold: held until the re-run restored; then ready with the dump's rows
PASS K2 killed during the job: lift and back refused while it ran (exit 1, 1); the job finished; lift, back: ready with the dump's rows
PASS K3 killed after the job: held until lift; lift and back: ready with the dump's rows
PASS K4 killed before back: the app was lifted and ready; back put the dump workload back
PASS K5 the job killed half way: the control plane started it again, it restored the same dump, restore.sh waited and finished
PASS K6 a dump after a killed dump runs a new generation and ends
PASS K3c killed after the job and before the lift: held, apply.sh kept the hold; lift and back: ready with the dump's rows
PASS K6c after a dump killed before back (pg-backup the done dump job, generation 48), dump ran a new generation and ended
PASS K7 killed just after the restore job was declared: lift refused (exit 1); the job ran and ended done; lift, back: ready with the dump's rows
PASS F2 a failed restore by name leaves the app held and the database as it was; apply.sh and back keep the hold
PASS F3 run newest names its dump before the hold and in its last line, restores it, and lifts
```

- K1: the script's last line was "stopped. standin is held, and the dump is not restored: restore.sh run NAME restores; ...". The apply script between kept the hold and left the done job. The same command again said "held already: kept" and restored.
- K2: killed with the restore job placed. `lift` and `back` both exited 1 ("a restore may be under way"); the job ended done; the apply script kept the hold; `lift` and `back` finished it.
- K3 and K4: in K3 the TERM landed while the lift was being applied, and the script exits only when that command returns, so the hold was lifted; its last line then said the app was held. That line now says "held, or its lift was just applied". The kill before the lift was shown by K3c, which killed the script with KILL as soon as the store showed the restore job done.
- K5: the job's sandbox was killed with KILL (`runsc kill`) 1.5 s after it started, while `pg_restore` ran (its log has the line "into the live database" and nothing after). The control plane ended it with R0103, exit 137, and started it again; the new generation restored the same dump and passed the check. The script printed "the job ended without a result of its own ...; the control plane starts it again: waiting", then finished.
- K6 and the first K6b, killed on the script's "dump taken" line, landed after `back` was applied. K6c killed it with KILL as soon as the store showed the dump job done: the dump workload was left the done job, and the next `dump` was a new generation and ended.
- F2: the dump without its last 64 bytes, named as a dump, was listed, the app held, and the job ended "FAILED: ... failed, and nothing of it was kept (one transaction): pg_restore: error: could not read from input file: end of file", R0103 exit 1. The marker was still there; the apply script and `back` kept the hold. F3, `run newest`, named the file in its first line ("dump DB-<time>.dump (the newest on the volume)") and its last.
- No VM exec stalled in these runs; each call through the VM was bounded at 90 s.

**Found wrong in this round, and fixed.** The first form of `lift`'s check read only the instance's state. In the moment after the restore job is declared and before it starts, the store still shows the list job's generation `done`. A kill there, then `lift`, lifted the app; `back` then replaced the job before it ran. Nothing was lost and nothing was half restored (the database was as it was before the run), but the app was lifted without the restore the owner asked for. The check now also reads the workload's outcome: `done` with the outcome `progressing` is a job declared and not started. K7 kills the script at that moment, and `lift` is refused. K1 to K6, F0 and F1 ran before this change and before the stop lines were reworded after K3; F2, F3 and K6b ran before this change only; K7, K3c and K6c ran on the final scripts.

**Listed, not fixed.**

- A kill of the script short of KILL lands only when its running command returns, so the last line can be one step behind; each line is written to stay true either way.
- `restore.sh` with no argument names the newest dump only from the last lines of an execution of the dump workload that ended; while the service runs it says none, and `list` asks the volume.
- `list` restarts the dump workload twice (into the job and back); the note it leaves skips the start dump after it.
- The interruption tests ran against a stand-in on a scratch server, not the app on the standing install.
## Build log: A3 and A4

Built on `fb278ef` (release 7), as one slice: after `install.sh fresh`, the fresh store adopts the earlier store's certificate and ACME account, not ordering again, and recognises the earlier store's DNS records, not opening R0213 on them.

**The seed question, answered before the code: no declaration changes.** `controller:certificates` declares writes of `certificate` and `diagnosis`, and `controller:records` of `dns_record` and `diagnosis`. Both are timed loops with no declared reads (`internal/kinds/controllers.go`). The secrets they write go through the secrets service, as before. No kind, field, decision row, diagnosis code or node message changes. `nextgen debug seed --check` prints `ok sha256:fc30f370...a0ded2`, release 7's pin (`internal/kinds/release.go`).

### What was built

- **A controller's own secret carries a mark.** `secrets.Service.WriteOwn` writes a version of one of the control plane's own secrets in the root tenant, and only for the controller that the reserved name belongs to (`derive.ReservedSecret`). The version holds exactly the fields given, plus one more, `mark`. The mark is an HMAC-SHA-256 over the controller, the name and every other field, each field's name and value length-prefixed, in name order. Its key is derived from the root key with its own label (`nextgen own secret mark v1`), held in memory and never written. A field named `mark` from the caller is refused. Any other field the latest version holds is unset, so a version holds only what its writer wrote.
- **What a certificate's secret holds.** At each issue `controller:certificates` writes `tls-<domain object>` through `WriteOwn`, with `value` (the key), `chain`, `directory` and `account` (the account's URL) in one version. It writes the account key `acme-account` through `WriteOwn` too. Each order still makes a new certificate key, as before.
- **Reading an earlier store's own secret.** `secrets.Service.EarlierOwn` reads one of the controller's own names from `secrets.adopt`: the highest version held in the earlier store's root tenant, found by A2's tenants map. With no `secrets.adopt`, or no such secret in the earlier root tenant, it returns nothing and no error, so a domain the earlier store never had is ordered with nothing said. It refuses, with a reason and no value, when:
  - the controller does not own the name;
  - the file has no tenants map;
  - the name is held under two identities with the root's path;
  - the version does not open under the root key;
  - the version's mark is missing, or is not the controller's for its fields.

  The last case covers everything a person or another writer put under a reserved name, through the test hook or a build from before reserved names. It also covers every version written before this slice.
- **The certificate is adopted, not ordered.** When a domain has no `certificate` decision, `certAttempt` first tries the earlier store's `tls-<domain object>`. It takes it only when every check passes, in this order:
  1. this store has no secret of that name yet;
  2. the version holds a chain;
  3. its directory is the domain's;
  4. the key parses;
  5. the chain's leaf is for that key;
  6. each certificate in the chain is signed by the next;
  7. the leaf's names, sorted, are exactly the domain and its wildcard (`derive.CertNames`);
  8. it is valid now;
  9. its renewal time has not come. The renewal time is the authority's renewal information, or else two thirds of the certificate's life, with no floor.

  The controller then writes its own `tls-<domain object>`, marked imported, and the `certificate` decision. The decision's reason reads: `certificate *.Z,Z adopted from the earlier store's tls-tb version 1, under the kept root key: issued by ISSUER at NOT_BEFORE, serial S, expires ..., renew at ... (ari); kept as version 1, and nothing was ordered; the ACME account key is the earlier store's (acme-account version 1, ...)`. Adoption contacts the authority only to read the renewal information.

  When a check fails, the controller orders as before. The order's reason ends with why the earlier certificate was not adopted, for example `the earlier store's tls-sub version 1 is not adopted: the chain's leaf (serial S) is not for its key`. The reason is clipped to 1024 bytes. The same note is logged. Neither holds a key or a value.
- **The account is adopted.** When the store has no `acme-account`, the controller takes the earlier store's before it makes one. The same rules apply: the mark, and a key that parses. It writes the key as its own, imported. An adopted certificate also adopts the account in the same pass when the store has none, and never makes one. The decision of the pass that takes or makes the account says so: that it is the earlier store's, or why the earlier one was not adopted and that a new key was made. With no `secrets.adopt`, nothing is said, as before.
- **The earlier store's records are recognised.** `dnswrite.Listing.EarlierOwners` looks at a host's ownership name for records of the exact form `nextgen cluster=C v=T`, where C is not this cluster and T is `OwnerToken` under this store's key for C, the host and an address. The key is derived from the root key, as before. `controller:records` treats such a record as its own, not as foreign:
  - **At a name it wants, holding the address the record vouches for:** the row is decided, and its reason says that an earlier store under the same root key (naming that cluster) wrote the record and that this store takes it back. This store's ownership record is written first and the earlier one removed second, so the name is never without one.
  - **At a name with only an earlier ownership record and no address:** the record goes with this store's own dangling ones, and the pair is written together, as before.
  - **At a kept row whose earlier record is still beside this store's** (a pass that stopped between the two writes): the earlier record is removed. A move or a removal removes it too.
  - **At a name nothing wants:** the record is listed under R0411 as this cluster's, and removed only when named in `remove_records`, as before.

  A record that names another cluster and does not verify is foreign, as before: R0213 on a route, R0703 on a sign-in host, and the name is left alone.
- **A test hook**, `NEXTGEN_TEST_CERT_KEEP_OTHER_KEY=<domain object>` with `NEXTGEN_TEST_HOOKS=1`. An order for that domain keeps, beside its chain, a key that is not the certificate's, as a damaged or tampered version would.
- **`scripts/recoverable.sh` steps 1.11 to 1.13.** They run after 1.10, or alone with `RECOVERABLE_ONLY=certs` from a plain install (used for the breaks). The setup:
  - The third store is installed again, with the test bed's DNS server as the self-check's authority and the hook for domain `sub`.
  - It issues `tb` (the test zone, records on) and `sub` (one label below it, no records), serves a page at the machine's address with routes `page` and `www`, and writes their records.
  - A name `forged.ZONE` is planted with the same address and an ownership record that names a random cluster, with a token that is not one.
  - The hook is taken out and `install.sh fresh` makes a fourth store. The declarations are applied again, now with a route at the forged name.

### Files

- `internal/secrets/own.go` (new): `MarkField`, `ownMark`, `marked`, `Service.WriteOwn`, `Service.EarlierOwn`.
- `internal/secrets/file.go`: the mark key, derived with the other keys and held in memory.
- `internal/controllers/certificates.go`:
  - the `SecretStore` interface gains `WriteOwn` and `EarlierOwn`;
  - `certAttempt` adopts before it orders;
  - `order` keeps the chain, the directory and the account beside the key;
  - new: `accountKey`, `adoptAccount`, `adoptCertificate`, `renewalTime` (split from `renewal`), `parseChain`, `clearFields`, and the hook `keepOtherKey`;
  - `key` is gone.
- `internal/controllers/records.go`: `zoneNow.at` returns the earlier store's records separately; the kept loop, the orphans and `writeRecord` take them back; new `earlierValues` and `earlierClusters`.
- `internal/dnswrite/address.go`: `Earlier`, `ownerCluster`, `Listing.EarlierOwners`, `Listing.EarlierHosts`.
- `scripts/recoverable.sh`: steps 1.11 to 1.13, `RECOVERABLE_ONLY=certs`, and the comment that describes them.

Not touched:
- `internal/controllers/secrets.go`, which needed nothing;
- `signin.go`, whose field of type `SecretStore` is the same interface, still met by `*secrets.Service`;
- every other controller file (`whatif.go`, `instances.go`, `outcomes.go`, `diagnoses.go`, `explain.go`, `runtime.go`, `hold.go`);
- the seed, the release number and every pin;
- `internal/nodeproto`, `internal/session` and `internal/agent/**`;
- `scripts/home-trial/install.sh`, `scripts/home-stand.sh` and `scripts/home-restore-drill.sh`.

### Differences from the plan, and why

1. **The steps are 1.11 to 1.13, not 1.10 to 1.12**, because C1a took 1.10. Step 1.13 adds the forged name, so a token that does not verify is shown staying R0213 beside the ones that verify.
2. **A controller's own secret is proven by its mark, not only by its value opening under the root key.** In the sealed file every value opens under the root key, whoever wrote it, and the file does not record writers. Opening alone would therefore adopt a value a person put under a reserved name through the test hook, or that a build from before reserved names let anyone write. The mark is made only on the controller's own write path.
3. **So a certificate and an account from before this slice are both not adopted.** The plan says the first fresh store after A3 orders the certificate once, because it has no chain. With the mark, the account is not adopted either: the first fresh store makes one new account, and the earlier account stays registered at the authority, unused. What a pre-slice certificate does at the first raise was run with the base build making the third store: see Results, "Before this slice".
4. **A certificate is adopted only while this store has no secret of its name.** The plan's condition is "no certificate decision". A secret with no decision means an order in this store got as far as writing, and adopting over it would put an older key over a newer one.
5. **A certificate is adopted only when its names are exactly the domain and its wildcard**, not when they merely cover them. A certificate with more names is ordered again.
6. **The order's reason says why the earlier certificate was not adopted.** The brief asks for this. The plan says only "anything else is an order".

### Shortcuts

- The mark is checked on the highest version held only. An older version with a valid mark is not looked for.
- The authority's renewal information is read again at adoption, as at every renewal check. When the authority does not answer, the controller falls back to two thirds of the certificate's life.
- Adoption is tried at each pass while a domain has no decision. Each refused try costs one read of `secrets.adopt`, which the server holds in memory, and one log line.
- The test hook writes a version whose key is not the chain's. The only other way to make such a version is by hand in the sealed file.

### Found wrong

- **A domain the earlier store never had said "not adopted".** The first pre-check's run showed the third store ordering `tb` and `sub` with the note `secrets.adopt holds no secret tls-tb in the earlier store's root tenant`. `secrets.adopt` stays beside the store (A2), so every new domain for the store's whole life would have carried that note. A missing secret is now nothing to adopt and is not mentioned. The pre-check was run again after the change. The breaks were made before it; none of them touches that path.

### Pins

None changed. Release 7, the seed (`debug seed --check`: release 7's pin), `internal/nodeproto` and the store's schema are as at `fb278ef`. No diagnosis code was allocated. A reason says "adopted" and when the certificate was issued, renews and expires.

### Results

On the laptop and the test VM (`STAGE4_VM`: arm64, gVisor `release-20261130.0`, LVM, the volume group `ngtestbed` from `testbed.sh up`), from `experiments/first-build`, with NEXTGEN unset and `STAGE4_VM` exported. The test VM has no BIND or LVM tools of its own, so each run brought the test bed up and took it down again.

- `scripts/recoverable.sh` from clean:

  ```text
  PASS 1.1 first life: pg, its dump workload and the writer are ready; 109 rows acknowledged
  PASS 1.2 ... PASS 1.10 (as in C1a's log)
  PASS 1.11 after the fresh store the page is served with the same certificate (serial 267002579536ff47), adopted with the account key, and the test authority logged no new account and no new order
  PASS 1.12 a chain that does not match its key is not adopted: an order is made (serial 1d051b774c93a5b8, 1 order logged), under the adopted account
  PASS 1.13 after the fresh store the zone holds one address record for each route, none is reported under R0213, and each ownership record names the new store; a forged ownership record stays R0213, and its name is as it was
  PASS
  ```

  The figures it judged:
  - **The third store:** `tb serial 267002579536ff47, sub serial 656a115f0e979b0e`. `page` and `www` each held the machine's address with its ownership record. The authority had logged 1 new account and 2 orders.
  - **`fresh`:** `adopted root/tsig, version 1 of the old store (the version that runs)`.
  - **`tb`'s decision in the fourth store:** `certificate *.trial.example.test,trial.example.test adopted from the earlier store's tls-tb version 1, under the kept root key: issued by Pebble Intermediate CA ... serial 267002579536ff47, expires 2027-03-12T09:26:38Z, renew at 2027-02-11T05:41:07Z (ari); kept as version 1, and nothing was ordered; the ACME account key is the earlier store's (acme-account version 1, ...`.
  - **`secret show`:** `tls-tb: v1 ... controller:certificates imported fields: account, chain, directory, mark, value used by: certificate tb revealed: never` and `acme-account: v1 ... controller:certificates imported fields: mark, value`.
  - **The authority's log:** no new account and no new order after the fresh store.
  - **The page:** served by the gateway with serial 267002579536ff47, and its body read back.
  - **The server's journal:** no `PRIVATE KEY`.
  - **1.12:** `the earlier store's tls-sub version 1 is not adopted: the chain's leaf (serial 656a115f0e979b0e) is not for its key`, followed by an order. No new account.
  - **1.13:** `page` and `www` each have one address and one ownership record, which names the fourth store's cluster. A `dns_record` decision says the record was written by an earlier store under the same root key, naming the third store's cluster. There is no R0213 on either route. The forged name: `opens error[R0213] forged.trial.example.test holds A ADDR, _nextgen.forged.trial.example.test: TXT nextgen cluster=8203d149-...`, and its records are as planted.
- **Before this slice: a certificate issued before A3, at the first raise after it.** A copy of the script outside the tree, run with `RECOVERABLE_ONLY=certs`, installs the third store with the base build (`fb278ef`, exported from git). It drops 1.12, whose hook the base build does not have, and keeps 1.13. The fourth store runs this tree's build.

  ```text
  tb in the fourth store: serial 46ccfa78f0dc3b5c (the third store's: d51a796b7de6d36)
  decision: certificate *.trial.example.test,trial.example.test issued by Pebble Intermediate CA ..., expires 2027-03-12T09:36:14Z, renew at 2027-02-10T05:18:03Z (ari); the earlier store's tls-tb is not adopted: version 1 carries no mark of controller:certificates, or one that is not for its fields: it was not written by controller:certificates's own write path under this root key (a build before marks, or someone else); the earlier store's acme-account is not adopted: version 1 carries no mark of controller:certificates, ...; a new account key was made
  the authority since the third store: 1 new accounts, 1 orders
  PASS 1.13 after the fresh store the zone holds one address record for each route, none is reported under R0213, and each ownership record names the new store; a forged ownership record stays R0213, and its name is as it was
  ```

  The plan's "orders once" holds, and the first raise also makes one new account. The records a build before A4 wrote are taken back, because the token's form has not changed. After that one order and new account, the next raise adopts both.
- `scripts/precheck.sh scripts/recoverable.sh`, NEXTGEN unset, after the last change: build, vet, imports, stage1, stage1-symlink and recoverable passed; `PRECHECK PASS (logs removed)`. On the test VM's journal in that run: `tb` adopted, `sub` not adopted for its leaf, R0213 on the forged name, and no note for a domain the earlier store never had.
- `gofmt -l cmd internal`: nothing. `go vet ./internal/secrets/ ./internal/controllers/ ./internal/dnswrite/`: nothing. `go test ./internal/controllers/`: ok. `nextgen debug seed --check`: `ok sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2`.

### Each sub-step broken once

Each break was made in the tree, run with `RECOVERABLE_ONLY=certs scripts/recoverable.sh`, and taken out again; the files then compared equal to the kept copies.

1. **The trust rule: the chain is not checked against the key** (the leaf-key check in `adoptCertificate` taken out). PASS 1.11, then `FAIL in step "1.12 A chain that does not match its key is not adopted": sub's certificate was adopted (serial 6c7c1fcbb3ec27ef), with a key that is not its own`.
2. **No adoption** (`certAttempt` never tries the earlier store). `FAIL in step "1.11 ...": tb's certificate in the fourth store has serial 1d27472aa1987beb, not 1118c8174fb6fa18`.
3. **The account is not adopted** (`adoptAccount` gives nothing). `FAIL in step "1.11 ...": tb's decision does not say the account key was adopted`.
4. **An earlier store's record is not recognised** (`EarlierOwners` gives nothing, so every earlier record is foreign). PASS 1.11, 1.12, then `FAIL in step "1.13 The earlier store's DNS records are recognised": the records of page and www: ADDR nextgen cluster=01a26997-... v=c3f514fd5abb3fbb / ADDR nextgen cluster=01a26997-... v=5166f2f3d2a2d670`: the third store's ownership records stayed, and nothing was written for the fourth.
5. **The token is not checked** (`EarlierOwners` takes any record that names another cluster). PASS 1.11, 1.12, then `FAIL in step "1.13 ...": no R0213 on route forged`: the forged name was taken as the earlier store's.
6. **Not broken alone:** the mark itself (a version with no mark is shown refused by the before-this-slice run, not by a break), the names, the directory, the expiry and the renewal-time checks, which no step reaches, and the order of the two record writes.

### Limits

- **Two live stores under one root key take each other's records.** Each one's token verifies for the other. ADR 0025 already says so of two control planes from one backup. At a raise the old store is stopped before the fresh one starts.
- **Only `controller:certificates` adopts.** The sign-in key, also a reserved name, is not adopted; people sign in again after a raise, as the plan says (Not in this plan).
- **Of the nine checks on an earlier certificate, only the leaf-key check (5) is shown refusing**, by 1.12. The other eight are shown only passing, by 1.11. A certificate past its renewal time, one for other names, another directory and a broken chain are not run by any step.
- **No step runs a raise of the stand.** The stand's next raise is the first. Its certificate there was issued before this slice, so it orders once (Results, "Before this slice").
- One node, one machine, the test authority. Let's Encrypt's renewal information was not read.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). A controller's own secret carries a mark, and an earlier store's version is adopted only with the controller's mark.** Cost: every certificate and account written before this slice is ordered or made once more at the first raise. To overturn toward the plan's rule: accept a version without a mark when its value opens under the root key and it sits at a reserved name in the root tenant. A person's write through the test hook, or one from a build before reserved names, would then be adopted as the controller's.
2. **New: for the owner to overturn (design). A certificate is adopted only while this store has no secret of its name, and only when its names are exactly the domain and its wildcard.**
3. **New: for the owner to overturn (design). The order's reason, and the log, say why the earlier certificate was not adopted.** Clipped to the reason's 1024 bytes.
4. **New: for the owner to overturn (design). An earlier store's record at a name nothing wants is listed under R0411 as this cluster's**, and removed only when named in `remove_records`.
5. **New: for the owner to overturn (design). Two live stores under one root key take each other's records.** It follows from decision 7. One cluster identity kept across fresh stores would end it, and is left for the rewrite.
6. **New: for the owner to overturn (code). `RECOVERABLE_ONLY=certs` runs steps 1.11 to 1.13 alone**, for the breaks.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass.

**ADR 0029 (secrets)** and **`docs/design.md`**, Secrets, after the sentence on a secret someone else wrote under a reserved name:

> **A controller's own secret carries its mark.** A controller writes its reserved secret with a mark, an HMAC under a key derived from the root key over the controller, the name and the fields. A fresh store started with the earlier store's root key and sealed file adopts a controller's own secret from that file only when the mark is that controller's. A certificate is also adopted only when its chain matches its key, its names are the domain and its wildcard, its directory is the domain's and its renewal time has not come. Otherwise the controller orders, and the order's reason says why. Cost: a version written before marks existed is not adopted.

**ADR 0025 (sign-in and route reach)**, after "Ownership survives a restore of the store, and a credential that can write TXT records in the zone cannot forge it.":

> It survives a fresh store under the kept root key too: an ownership record that names another cluster, whose token verifies under this store's key for that cluster, the name and the address, was written by an earlier store under the same root key. The controller takes it back, writes the ownership record again under its own identity, and then removes the earlier one. A token that does not verify stays foreign. Cost: as with two control planes from one backup, two live stores under one root key take each other's records.

**`CONTEXT.md`**: nothing new.

### The invariants the steps prove

1. **A raise does not order a certificate it has**: the same serial is served, the authority logs no new account and no new order, and the decision says adopted (1.11).
2. **A certificate whose chain is not for its key is never adopted** (1.12; break 1).
3. **A raise does not report its own records as foreign**: no R0213 on the routes, and each ownership record names the new store (1.13).
4. **A record whose token does not verify is never taken back**: it stays R0213, and its name is left exactly as it was (1.13; break 5).
5. **No private key is in the server's log** (1.11).

### The feature-table sentence

No row of design.md's feature table is this slice's. The nearest are certificates and DNS records. Proposed: "A release raise keeps the cluster's certificates, its ACME account and its DNS records: the fresh store adopts what the same controllers wrote under the kept root key, and orders only what does not pass every check."

## Build log: C1a

Built on `638a6f5`, then moved to `9e2dc04` for the fix round (at the end of this log). One builder, in its own worktree; nothing committed. C1a is the first half of C1: a release raise keeps its data end to end on one machine, short of the hold. `home-restore-drill.sh` is not touched.

### What was built

- **`install.sh fresh`, completed.**
  1. *The image cache* moves to the new store by a rename (`OLD/images` to `/var/lib/nextgen/images`), never copied, and `fresh` prints its size and file count.
  2. *Secrets.* The root key is kept: `fresh` takes the old `NEXTGEN_SECRET_KEY` (or `/etc/nextgen/secrets.key`) unless `--secret-key` is given, copies it back under the new `/etc/nextgen`, and puts the old `secrets.sealed` beside the new store as `secrets.adopt`. While the old server answers, `fresh` walks the tenants (as A1 did for volumes) and records, for each secret not reserved and not the control plane's own, its running version: the highest version a workload runs (`used_by` in `secret list --json`), else the latest. After the install it declares each tenant, parents first, with its description only, and adopts each secret with `nextgen secret adopt NAME --tenant P --version N`, naming each: "adopted root/home/pg, version 1 of the old store (the version that runs)". When the old server does not answer, it says so, asks the new store which tenant paths the earlier file holds (`secret adopt --plan --json`, field `tenants`), adopts each tenant's secrets with no name, and names each: "... (the highest held: it may be one that was staged)". Any refusal stops `fresh` with the command's words.
  3. *Settings carried.* Lines of the old `server.env` and `agent.env` other than those the install writes, and the agent's flags other than a leave, are written into the new files, and the units restarted: "carried from the old settings: NEXTGEN_SIGNIN_ALLOW_LOOPBACK NEXTGEN_TEST_HOOKS".
  4. *A live machine.* `fresh` refuses a machine marked live unless `--allow-live` is given. With it, the marker is moved into `fresh`'s own temporary folder only while `agent clean` runs (which refuses under it), and an exit trap puts it back whatever happens. The marker is kept.
  5. *The labels alone.* When the old server does not answer, an unlabelled `ngv-` volume refuses `fresh`, naming it, with nothing changed, unless `--allow-unlabelled` is given; with it, the volume is listed and `fresh` carries on.
  6. A shutdown drain unit (`nextgen-drain.service`, another builder's) is stopped beside the others before `agent clean`; where none is installed the stop does nothing. And at its end `fresh` clears systemd's start limit for the server and agent (Found wrong).
- **`nextgen secret adopt`, F1** (`internal/secrets/adopt.go`, `internal/cli/secret.go`). An adopt refused part way, after it has written one or more names (a write budget, or a later name's refusal), answers 200 with `stopped` (the refusal, with "nothing was written" said of that changeset alone) and `left` (the names not written); the command prints "stopped: ...", then "written: a; not written: b. Run secret adopt --tenant T again with no name to take the names left", and exits 2. A refusal before any write is answered as before. A name the store already has whose version 1 was imported is marked `here` in the plan, said "..., adopted", and skipped by an adopt with no names, so a second run takes the ones left. A name given twice is refused (S0406): "secret pg is named twice; name each secret once". The reply also lists `tenants`, the tenant paths the earlier file holds values for.
- **`scripts/recoverable.sh`**, steps 1.7 to 1.10 on the node's own store, in the test VM:
  - 1.1 generates pg's password, applies the writer, and after 100 rows stages a second version (`secret generate --stage`), so version 1 runs and version 2 is held and runs nowhere.
  - 1.3 checks that the image cache moved: the old store has no `images`, and the new one has the same file count. The script no longer seeds the second store's cache, and no longer generates a password there.
  - 1.7: the key and `secrets.adopt` are the old ones byte for byte; the server's journal says a new sealed file was made under the kept key; the plan shows pg with versions 1 and 2 held, already adopted. No value is in `fresh`'s output, the plan or either journal.
  - 1.8: `fresh` adopted pg at version 1, the one that ran, not the staged 2; `secret show` has version 1, imported, by the owner, and no version 2; the value's hash is the one before.
  - 1.9: the writer is applied again in the second life and signs in over TCP with the adopted password: "writer: from N" with N at least the last row acknowledged, then 20 more rows with no gap.
  - 1.10: a third life, from what `fresh` finds when the old server does not answer. The script stops the server, marks the machine live, adds a line to `server.env` and makes an unlabelled 64 MiB volume. `fresh` refuses without `--allow-live`; with it, it refuses the unlabelled volume, naming it, and nothing moves (the store's folder has the same inode); with `--allow-unlabelled` too it goes on from the labels, adopts pg at the highest version held and names it, keeps the marker and carries the line. pg is ready again and the writer goes on.
- **`scripts/recoverable-secrets.sh`** stays the laptop-only form, and gains R6 (a write budget stops an adopt of two names after the first: exit 2, "error[Q0102] ...", "nothing of this changeset was written", "written: api-key; not written: pg. Run secret adopt --tenant root/home again with no name to take the names left"; with the budget lifted, a second run with no name takes pg alone and says api-key is adopted already) and R7 (a name given twice is refused).
- **`home-stand.sh`, the raise.** The machine's half gains `raise`, which `up` runs before its install, and `node raise` runs alone. When the stand is installed, it stops the server, copies the store's folder, starts the server again, and starts the new build on the copy with loopback listeners on port 0, for at most 60 s. If the new build writes its address file, it opens the store: the copy is removed and `up` goes on as before. If it exits with one of the refusals that end "on a new directory" (a release that does not bring the store forward, another build of the same release, declarations, usage, budgets), `raise` runs `install.sh fresh --bin NEW --allow-live` with leave for `home/pg-data`, `home/pg-dumps` and any name listed one a line in `state/adopt-volumes` on the machine; records the time and the old store's folder in `state/raised`; and the install after it gets the same leave. Any other exit stops `up` with the server's words. The laptop's `up` copies the "raised:" line and the count of the last passing check before it; `check` then gains a line: `PASS the stand's data are from before the raise (...): down was not run, and the count goes on from B, the last passing check before it, at N`, or a FAIL.

### Files

- `internal/secrets/adopt.go`: `Offer.Here`, `AdoptReply.Tenants`, `Stopped`, `Left`, `(*File).tenantPaths`, the duplicate refusal, the stop part way.
- `internal/cli/secret.go`: the exit code and the lines for a stop part way.
- `scripts/home-trial/install.sh`: `fresh` and its helpers, its header and usage. The units section is not touched.
- `scripts/home-stand.sh`: `raise`, `node raise`, `up` on both halves, `check`'s line, the header and usage.
- `scripts/recoverable.sh`: 1.1, 1.3, 1.7 to 1.10, the header.
- `scripts/recoverable-secrets.sh`: R6, R7, the header.

Not touched: `internal/kinds`, `internal/controllers`, `internal/view`, `internal/nodeproto`, `internal/release`, `cmd`, any pin. `git diff 638a6f5 -- internal/kinds internal/nodeproto internal/release internal/controllers internal/view cmd` is empty.

### Differences from the plan, and why

1. **`up` knows a refused store by starting the new build on a copy of it**, not by comparing release numbers. A lower release with the same seed is brought forward, not refused, and a seed that differs at the same release is refused; only the server knows. The copy because a refused start still writes (a new election term), and the store stays the old build's until `fresh`. The refusal is read by its words: every store refusal at start ends "start this build on a new directory" or "start this release on a new directory".
2. **Leave for volumes other than the stand's two** comes from `state/adopt-volumes` on the machine. The standing install also runs an app declared by hand; without leave for its volumes they would be reported missing after a raise.
3. **`check` holds the count to the last passing check before the raise.** The plan's step 3.1 says the visit count went on; the count `check` already reads is that count, and the line needs a figure from before.
4. **The raise was shown by `node raise`, then the install with leave, then the declarations**, on a stand-like install, not by `home-stand.sh up` and `check` (Results, Limits).
5. **"A store this build refuses" was made by a scratch copy of this tree with one live field added to a kind in the seed**, at the same release 6, built for the VM; the brief's other way, the release lowered by one, gives a store this build brings forward.
6. **`fresh` declares the tenants with their descriptions only** before adopting, as a secret is adopted into a tenant that exists. The declarations set the rest.

### Shortcuts

- The refusal is matched by its text, as the server says no code for it on exit.
- `raise` stops the stand's server twice: once for the copy (a few seconds) and once in `fresh`.
- The running version is read from `used_by`; a secret no workload runs is adopted at its latest version, staged or not.
- The demonstration harness for item 4 is a scratch script outside the tree: it needs a second build with a changed seed.

### Found wrong

- **A workload put after a staged version runs the staged one.** The first run staged version 2 before applying the writer; the writer recorded version 2 and signed in with a password Postgres did not have. 1.1 now stages after the writer's rows. Not changed: whether a new workload should take the version that rolls or the latest is the secrets design's matter.
- **systemd's start limit.** `fresh` starts the server several times in a few seconds; the install right after it in `home-stand.sh up` met "Start request repeated too quickly". `fresh` now clears the limit at its end.
- **`set -o pipefail`** made a `grep` with no match end `fresh` silently in 1.10; it now ends `|| true`.
- **An apostrophe inside `${x:+...}`** broke the script under macOS's bash 3.2.
- **The server keeps a lock file beside its folder** (`DIR.lock`); the first run of the raise left the copy's. Both are removed now.

### Pins

None changed. Release 6, the seed, `internal/nodeproto` and the store's schema are as at `638a6f5`. No diagnosis code was allocated: the duplicate refusal uses S0406, adopt's refusal, as A2's other refusals do.

### Results

On the laptop and the test VM (`STAGE4_VM`: arm64, LVM, the volume group `ngtestbed` from `testbed.sh up`), from `experiments/first-build`, NEXTGEN unset, `STAGE4_VM` exported, `RECOVERABLE_IMAGES` not set (Docker Hub answered the pulls).

- `scripts/precheck.sh scripts/recoverable.sh`: build, vet, imports, stage1, stage1-symlink and recoverable passed; `PRECHECK PASS (logs removed)`.
- `scripts/recoverable.sh`, once more after it, from clean:

  ```text
  PASS 1.1 first life: pg, its dump workload and the writer are ready; 102 rows acknowledged
  PASS 1.2 the node lists each volume with its label, and each label matches the running store (tenant, name, identity)
  PASS 1.3 a fresh store with the declarations applied again and no leave to adopt: pg is not started, R0112 names the labelled volume, and no new logical volume was made
  PASS 1.4 with leave to adopt home/pg-data: the node adopted it (old identity, new identity, the same filesystem); pg is ready
  PASS 1.5 the rows are there: the highest row is at least the last one acknowledged before the fresh store, with no gap
  PASS 1.6 a volume named by no leave, and one with two candidates, are left exactly as they were
  PASS 1.7 the fresh store started under the kept key and offers the earlier store's secrets by tenant path and name; no value was printed
  PASS 1.8 secret pg adopted in home: imported, by the owner; its value's sha256 is the same as before the fresh store
  PASS 1.9 the app signs in to Postgres over TCP with the adopted password, nobody typed it, and shows the rows
  PASS 1.10 with the old server stopped: a live machine and an unlabelled volume each refuse fresh until named; then the labels and the highest version of pg are taken, each named, and the writer goes on
  PASS
  ```

  The figures it judged: "the image cache moved to the new store by a rename: 113M, 14 files", 14 files and none copied; the writer's last row before the fresh store 125, through pg's socket rows 1 to 125; pg's version 1 used by pg and pg-backup; "writer: from 125", then rows 126 to 153; in 1.10 "refusing: /etc/nextgen/live marks this machine live; fresh stops every execution on it. Give --allow-live to raise a live machine (the marker is kept)", then "ngtestbed/ngv-<id>: REFUSED: unlabelled: ...", then "carried on, as --allow-unlabelled was given", "carried from the old settings: NEXTGEN_RECOVERABLE_MARK", "adopted root/home/pg, version 1 of the old store (the highest held: it may be one that was staged)", and in the third store "writer: from 160", then up to row 194.
- `NEXTGEN=<this tree's build> scripts/recoverable-secrets.sh` on the laptop: PASS R1, R2, 1.7, 1.8, R3, R4, R5, R6, R7, PASS.
- **The raise, on the test VM only**, by the scratch harness (as root in the VM): a stand-like install made with the old build (the seed changed, release 6): the stand's `installed` and `live-ours` notes, the live marker, the test hooks in `server.env`, tenant `home`, pg and pg-backup from `examples/postgres`, the writer, and a line `home/extra` in `state/adopt-volumes`. Then `VG=ngtestbed home-stand.sh node raise` with this tree's build, the install with the leave, and the declarations again:

  ```text
     the new build refuses the stand's store: this store was made by another build of release 6: its seed differs from this build's (P0507), and no release brings it forward: 1 changes are refused (P0509); start it with the build that made it, or start this build on a new directory
     fresh: /etc/nextgen/live marks this machine live; --allow-live was given, and the marker is kept
     fresh: the old server answers: 1 tenants below the root, 1 secrets to adopt at the version each runs
     fresh: the image cache moved to the new store by a rename: 113M, 14 files
     fresh: carried from the old settings: NEXTGEN_SIGNIN_ALLOW_LOOPBACK NEXTGEN_TEST_HOOKS
     fresh: a new store is installed, with leave: --adopt-volume home/pg-data --adopt-volume home/pg-dumps --adopt-volume home/extra
     fresh: adopted root/home/pg, version 1 of the old store (the version that runs)
     raised: <time>, the old store at /var/lib/nextgen.old-<date>-<time>
  the writer's last ack before the raise: 80; the live marker kept; the test hooks carried
  after the raise: pg and pg-backup ready on their adopted volumes; the writer: "writer: from 80", then up to ack 106
     the new build opens the stand's store: no raise
  PASS the stand was raised: down was not run, the store this build refuses was set aside, and the rows went on from where they were
  ```

  The second `node raise` is the case where the new build opens the store: nothing set aside, and no trial copy left. Earlier runs: the first two met systemd's start limit, the fifth left the copy's lock file (Found wrong).
- `gofmt -l cmd internal`: nothing. `go vet ./internal/secrets/ ./internal/cli/`: nothing.

### Each sub-step broken once

Each break was made in the tree, run with the one command that should catch it, and taken out again (the files compared equal to the kept copies).

1. **F1, the stop part way**: the stop returns the error whatever was written. `recoverable-secrets.sh`: PASS to R5, then `FAIL in step "R6 ...": nextgen secret adopt --tenant home exited 3, want 2: error[Q0102] ... nothing was written ...`.
2. **F1, a name twice**: the duplicate check off. `recoverable-secrets.sh`: PASS to R6, then `FAIL in step "R7 ...": output lacks "secret pg is named twice"`.
3. **The running version**: `fresh` takes the latest version always. `recoverable.sh`: PASS 1.1 to 1.7, then `FAIL in step "1.8 pg was adopted at the version that ran": fresh did not adopt pg at version 1`. With 1.8's two checks also skipped: `FAIL in step "1.9 ...": the writer acknowledged up to  in 90 s`; the app could not sign in with the staged password.
4. **The image cache**: the move taken out of `fresh`. `recoverable.sh`: PASS 1.1, 1.2, then `FAIL in step "1.3 ...": fresh did not move the image cache`.
5. **A live machine**: the refusal taken out. `recoverable.sh`: PASS 1.1 to 1.9, then `FAIL in step "1.10 ...": fresh's refusal on a live machine:` showing that it went on to the unlabelled refusal.
6. **The labels alone**: `--allow-unlabelled` always on. `recoverable.sh`: PASS 1.1 to 1.9, then `FAIL in step "1.10 ...": fresh carried on past an unlabelled volume`.
7. **The raise's test of the store**: the refusal's words not matched. The harness: `FAIL the new build could not open the stand's store, and not for a release (exit 1): ...`, and nothing was set aside.
8. **Not broken**: the settings carried and the key kept are checked in 1.7 and 1.10 and the raise, and were not broken alone; `check`'s new line was not run (Limits).

### Limits

- **`home-stand.sh up` and `check` were not run end to end.** The laptop's half refuses a `TRIAL_SSH` naming the test VM, rightly, and the trial machine is out of bounds, so the raise was shown by the machine's half alone, without the test bed's DNS and authority, the test provider, page.json and app.json. `check`'s new line has been read and parsed (`bash -n`), not run. The first real `up` after a release raise is its first run.
- The stand's app (declared by hand on the standing install) needs its volumes named in `state/adopt-volumes` before the raise, or they are reported missing after it. Its secrets and tenant need nothing: `fresh` walks every tenant.
- In 1.10 the earlier file is the second store's, which holds pg's version 1 only, so "the highest held" is 1 there; that the highest is taken even when staged is shown by 1.7's plan line ("versions held 1, 2; takes 2"), not by an adoption.
- The agent's flags other than a leave are carried, but no such flag exists today, so that path was not run.
- One node, one machine.

### Assumed, for the owner to overturn

1. **`fresh --allow-live` keeps the marker and takes it away only around `agent clean`.** *Design.* A release raise of a live machine is then one command with one flag, and the machine is never unmarked while anything else runs.
2. **The running version is the highest version a workload runs.** *Code.* Two workloads on two versions: the higher is adopted, and the workload on the lower signs in with a newer password. Nothing in the home does that today.
3. **A partial adopt answers 200 with what it wrote, and exits 2.** *Design.* The alternative, an error code with a body, would hide the names written from a client that reads only the error.
4. **`up` raises without asking** when the new build refuses the store. *Design.* The Note asks for it; the old store is kept aside, nothing is deleted.
5. **Leave for a raise is the stand's two volumes plus `state/adopt-volumes`.** *Code.*
6. **The refusal is recognised by its words.** *Code.* A refusal worded otherwise stops `up`, which fails safe.
7. **`fresh` clears systemd's start limit.** *Code.*
8. **`fresh` stops `nextgen-drain.service` before `agent clean`.** *Code.* Asked by the supervisor for the drain builder's unit; not run with that unit.

### What this means for the ADRs and `CONTEXT.md`

- **ADR 0029 (secrets)**: "An adoption that stops part way says which names it wrote and which it did not, and a second adoption with no names takes those left."
- **ADR 0020 (upgrades), and design.md, The control plane itself**: "A release that cannot bring a store forward is raised on the same machine by a fresh store that keeps the machine's volumes, image cache and secrets, each adopted by name; the old store is set aside, never deleted."
- **CONTEXT.md**: nothing new; "raise" is used as the build plan uses it.

### The invariants the steps prove

1. **A raise keeps the database's rows**: the writer goes on from the row it reached, with no gap, in the second and third stores (1.9, 1.10) and after the stand's raise.
2. **A raise adopts the secret version that ran, not one staged** (1.8), and the app signs in with it (1.9).
3. **A raise never copies the image cache** (1.3).
4. **`fresh` does nothing on a live machine without leave, nor past an unlabelled volume when only labels speak**, and moves nothing when it refuses (1.10).
5. **An adoption stopped part way says what it wrote** (R6).

### The feature-table sentence

No row of design.md's feature table is this slice's. Nearest: upgrades. The slice shows that a release the store refuses is raised on one machine with its data, its secrets at the version that ran and its image cache, and the old store kept aside.

### Fix round: a raise finished by running it again

On `9e2dc04` (release 7: the hold and the drain), after an independent check found that a raise killed after the old store was moved aside was not finished by running `up` again (its F1 to F8). In none of the checker's runs was anything lost. The rule this round meets: wherever the raise is killed (kill -9, a dropped link), running the same command again finishes it, with the same data, the same secret versions and the leave given, and with the live marker there; nothing in `up` makes a new value for a secret the kept file holds.

The true pair is used throughout: the old build is `638a6f5` (release 6, the build the standing install runs), taken with `git archive`, and the new build is this tree at release 7, which refuses it with P0522 ("release 7 does not bring this store forward from cluster version 6: the stored declarations of 3 controllers differ ... (P0522) ... on a new directory").

- **F1, the record.** `install.sh fresh` writes `/var/lib/nextgen-raise` before anything is stopped or moved. It is written whole beside, as `nextgen-raise.new`, then renamed into place. It holds:
  - the settings: node, volume group, listen address, server flags, key path, the date the old store goes aside under, and whether the old server answered;
  - the leave and the tenants;
  - each secret's version that runs, read while the old server answers;
  - the old settings' other lines;
  - whether the machine is marked live;
  - a copy of the new binary.

  Each stage is written to it as it is reached: `recorded`, `moved` (stopped, cleaned, moved aside), `installed` (with the leave and the carried lines) and `done` (adopted). A run that finds the record does not read its own flags, and refuses a `--bin` that is not the same build. It puts the marker back, then carries on from the stage reached. Stopping, cleaning and the moves are run again in full until `moved`; a folder already moved is not moved again. The image cache, the key and `secrets.adopt` are each skipped when already in place. The install runs again whole. A carried line is added only if it is not there. A tenant already in the store is not declared again. A secret adopted by an earlier run is recognised by adopt's refusal ("..., adopted") and counted as done. At `done` the record is kept as `nextgen-raise.done-<date>`, without the binary.

  `home-stand.sh` carries a raise on from the record:
  - When the record is there, `raise` never runs the trial again. It runs `fresh` with no flags, so the record's binary and leave are used.
  - The secrets are adopted inside `fresh`, before `raise` returns, so `up`'s `secret show || secret generate` lines come after them.
  - `state/raised` gets one line for each `done` record it does not hold yet, so a kill between the end of `fresh` and that line is caught at the next run.
  - `up`'s install, and the install `node raise` now runs after the raise as `up` does, give the agent leave for each name in the stand's two and in `state/adopt-volumes` while the node holds a logical volume labelled with that name that is none of the running store's volumes. That covers the stand's volumes after a raise until the declarations have them adopted, and a name added to the file later, at the next `up`. Once a volume is adopted, its leave is not given again.
- **F2.** `fresh` read the old settings through `sed ... | tail -1` under `pipefail`, so it exited 2 with no word when `/etc/nextgen` was gone. On a re-run the settings now come from the record, and the read no longer fails on a missing file.
- **F3, the live marker.** It is owed in the record and taken away only while `agent clean` runs; `agent clean` is not changed. It is put back:
  - right after `agent clean`;
  - right after `/etc/nextgen` is moved aside, in a new `/etc/nextgen`;
  - after the install;
  - at the end;
  - first thing on any run that finds the record.

  `home-stand.sh up` puts back a marker the record owes, without counting it as the stand's own. It writes `live-ours` only when it makes a marker nothing owes.
- **F4.** If the new build neither opens nor refuses the copy in 60 s, `up` stops and says so: "neither opened nor refused ... nothing was installed, and the old server runs again". The trial is killed, the copy removed, and nothing is installed.
- **F5.** After the trial, `raise` waits up to 30 s for the old server and otherwise stops with nothing raised. `fresh` itself refuses when the old server does not answer, unless `--no-old-server` is given; only then does it take the labels path and the highest versions held. The versions are taken while the old server answers and written in the record before anything is stopped.
- **F6.** systemd's start limit is cleared before `fresh`'s install, before each restart that follows it, at its end, in `home-stand.sh` before its own install, and before the old server is started again after the copy.
- **F7.** The advice for an unlabelled volume names the build that made the running store (A1 or later), or the label by hand with `lvchange --addtag`. It no longer says "this build".
- **F8.** Nothing the raise carries is lost that a plain `up` did not already drop. `up`'s install writes `server.env` afresh, as at every `up` before this slice, and `up` adds back the stand's own lines (the test hooks). `agent.env` keeps its other lines. The agent's flags are rewritten to the leave `up` gives; no other agent flag exists today. Not changed.
- **The ssh link.** The laptop's `up` now starts the machine's half with `setsid`, writing to `/var/lib/nextgen-stand/up.log` on the machine, and shows it with `tail --pid`. A dropped link ends only the tail. Running `up` again finishes a raise in any case. The detached start was checked with `bash -n` only.

Files: `scripts/home-trial/install.sh` (`fresh` and its header and usage), `scripts/home-stand.sh` (`raise`, `leaveflags`, `install_new`, `putlive`, `recordraised`, `node raise`, `up` on both halves, header), `scripts/recoverable.sh` (1.10 gives `--no-old-server` and checks the refusal without it; its clean step removes the raise records), `scripts/raise-interrupted.sh` (new).

New, each for the owner to overturn:
1. *Code.* The record lives in `/var/lib/nextgen-raise`, outside both folders that move. It is kept as `.done-<date>`.
2. *Code.* `fresh` has a test hook, `NEXTGEN_TEST_FRESH_KILL_AT`, that kills it with -9 at a named point.
3. *Design.* `--no-old-server` is required to raise without an answering old server, on any machine.
4. *Design.* `up` gives leave by "a labelled candidate exists that is none of the running store's volumes", for the stand's names and `state/adopt-volumes`. It is not given only during a raise. A name stays in the file until a person takes it out.
5. *Code.* `node raise` is the raise and `up`'s install after it, so a re-run of either does what `up` does up to the declarations.

Results, on the test VM with the old build at `638a6f5` and this tree:

- `scripts/raise-interrupted.sh`, all eight points (none, stopped, clean, moved1, moved2, installed, adopt1, declarations): PASS. Each kill was followed by one run of the same command (`home-stand.sh node raise`), and that run finished the raise. After each:
  - pg is at version 1, the version that ran, with its value; version 2 was staged and not taken;
  - api keeps its value;
  - `up`'s pg line generated nothing;
  - both volumes were adopted;
  - the writer signed in and went on from its last row before the raise with no gap (for example "from 97", then rows 98 to 161);
  - the live marker is there, `state/raised` has one line, and the drain unit is active.

  At `declarations`, the next run said "no raise" and installed with leave. Killed at `clean`, the marker is absent until the next run, which puts it back first.
- The first run of the script failed at moved2. Killed after `/etc/nextgen` was moved aside, each re-run of `fresh` exited 2 with no word: the old settings were read under `pipefail` from a file that was gone. That read was fixed (F2), and the marker is now put back right after the move.
- Broken once: with the record not written where a run looks for it, point moved2 fails ("state/raised has no lines": the re-run tries the raise afresh and cannot finish it). With the record restored, it passes.
- The checker's attack-e and attack-c, copied and changed only to check a finished raise at the end:
  - attack-e: killed right after both moves aside, one run of `node raise` finished the raise, and a second said "no raise". pg is at the version that ran, the writer went on from its row 49, both volumes were adopted, `raised` has one line, and the marker is there.
  - attack-c: killed right after "a new store is installed", with `home/extra` added to `state/adopt-volumes` before the re-run. One run of `node raise` finished the raise ("stage installed: carrying it on"), and a second said "no raise". pg is at the version that ran, and adopting it again is refused as "already adopted". pg came up ready on its adopted data. `raised` has one line, and the marker is there. Its end read the writer's current log, which starts "from 843": the agent rotates an execution's log, so this attack does not show the first start's row. `raise-interrupted.sh` checks that row at every point.
- `scripts/recoverable.sh` (steps 1.1 to 1.10, with 1.10 now giving `--no-old-server`): PASS, run directly and through `scripts/precheck.sh scripts/recoverable.sh` (PRECHECK PASS). At 1.10, fresh without `--no-old-server` is refused and nothing is recorded.

Not done: the detached `ssh` start was not run against a dropped link. A raise killed during the trial copy or before the record is written was not shown; neither has moved anything by then. A poweroff in the middle of a raise was not run.

### Follow-up: the second check's findings

On `a556677`, for the second independent check's findings G1 to G4. The check found a single raise and each re-run after it safe.

- **G1, two runs at once.**
  - `up`, `raise` and `down` on the machine take a lock, `/run/nextgen-stand.lock`, which is outside the folders a raise moves. A second run refuses with exit 75 and says which run holds the lock and since when, for example "refusing: a raise or an up is running on this machine (home-stand.sh node raise, pid …, since …); nothing was touched". It touches nothing, not even `up.log`.
  - The laptop starts the machine's half with a new `node detach up`. That command takes the lock, empties `up.log` only after it holds the lock, hands the lock to the run in its own session, and shows the log until the run ends. Because `up.log` exists before the tail starts, this also closes the checker's G5.
  - The laptop's `up` asks first whether the lock is held, and stops before its copy if so. A second `up` therefore no longer replaces the scripts and the binary under a first one.
  - `fresh` refuses to mark a raise done while the old `secrets.adopt` still offers, in any tenant, a secret the new store has not adopted. It also refuses while the record lists secrets and `secrets.adopt` is not beside the new store. In both cases it stops with words and the stage stays `installed`. A record whose list of secrets is short, as two runs sharing it could leave, can no longer end the raise with pg missing, which `up` would then generate anew.
- **G3.** A `.done` record is reported as a raise once. It is then marked `raised` inside, and `down` marks the ones it leaves. A run that raises nothing no longer reports an old record after a `down`.
- **G4.** A record at stage `done` whose binary was already removed is finished by the next run: the rename to `.done` is done, with no person needed.
- **G2: done; it took more than two lines.** Each `up` prints the last raise the machine holds ("last raise: …") after its raise step. The laptop records it when it differs from the one it holds, and reads it before a failure stops `up`. So the laptop learns of a raise whose `up` it did not see end, and `check` holds the data to the last count before it. It reads the output with `grep -a`.

  One limit: if `check` was run between a dropped link and the next `up`, that check's count is taken as the count before the raise.
- **`raise-interrupted.sh`.**
  - "both volumes adopted" now checks the agent's log for `home/pg-data` and `home/pg-dumps` by name.
  - Two new points:
    - `twice`: a second `node detach raise` while the first runs is refused with exit 75, and `up.log` is the first run's whole output with no NUL byte.
    - `short`: killed at `stopped`, with the record's list of secrets then emptied. The next run refuses "the raise is not done: the old store's secrets.adopt still offers root/home/api root/home/pg …", the stage stays `installed`, and pg is not in the new store. With the list back, the run after finishes.

Results, on the test VM with `638a6f5` and this tree:

- **`scripts/raise-interrupted.sh`, all ten points (none, stopped, clean, moved1, moved2, installed, adopt1, declarations, twice, short): PASS.**
  - Its first run failed at `clean`. The `agent clean` left running by the killed `fresh` had inherited the lock and held off the next three runs. That clean, and the trial server, are now started without the lock's descriptor.
- **The checker's two-runs.sh, copied** (the detached line changed to `node detach raise`, and the laptop's new busy check added before run 2's copy). Run 2 began once run 1 showed "refuses". Its busy check read "home-stand.sh node raise, pid …, since …", so it copied nothing, and its machine half exited 75. Run 1 ended 0 with its `raised:` line, and the stand check passed: pg at the version that ran, api kept, the writer on from row 101 to 102.
- **The checker's short-record.sh, copied:**
  - The re-run with the record's list emptied stops: "the raise is not done: the old store's secrets.adopt still offers root/home/api root/home/pg …".
  - The stage stays `installed`.
  - `node raise` fails before `up` could reach its pg line.
- **The checker's records.sh, copied:**
  - (c): with `state/raised` gone, a run printed "no raise" and no `raised:` line.
  - (a): with a done record without its binary, the next run printed "fresh: the raise is done; its record is kept at …", and the run after said "no raise".
- **`scripts/recoverable.sh`, through `scripts/precheck.sh`:** PRECHECK PASS (NEXTGEN unset).

Listed, not done:
- The trial machine's sshd with `KillUserProcesses=yes` was not tried. `setsid` does not leave a logind session scope, so such a setting could still kill the machine's half on a dropped link. A re-run finishes the raise either way.
- A raise carried on with a build of another seed (the checker's G6) is still only refused by `fresh`, not by `up`'s install after it. Do not change the tree between a killed `up` and its re-run.
- The lock is in `/run` and goes at a reboot, as does any run that held it.

## Build log: A2

### What was built

- **The sealed file says what it holds.** `secrets.sealed` gains `tenants`: a JSON map of tenant identity to tenant path, sealed under the root key with its own additional data ("nextgen secrets tenants"). The format stays 2; an older build ignores the field and drops it at its next write. The map is filled at each start from every live tenant (`Service.KeepTenants`, called by the server before any controller starts), and kept current at each write: `Set`, which every person's, agent's and controller's write goes through, records the tenant's path in the same save as the value. A deleted tenant's entry is kept, as its values are. `Open` and `OpenSealed` open the map, and refuse a file whose map does not open under the key.
- **A kept key starts a new file.** With an earlier store's sealed file in the store's directory as `secrets.adopt`, `Open` reads it under the root key at every start, with the provider file's refusals (format, key id, the check value, and now the map). With no `secrets.sealed` beside a key that exists, it then makes a new, empty `secrets.sealed` under the same key, where the refusal of fact 10 stood. Without `secrets.adopt` that refusal stands, and its sentence now names `secrets.adopt` as the way to start a fresh store from an earlier store's secrets. `secrets.adopt` with no key at all is refused too: a new key would not open it. At start the server says it made the file under the kept key, and how many values and tenants `secrets.adopt` holds.
- **`nextgen secret adopt [NAME...] --tenant T [--version N] [--plan] [--json]`**, served by `POST /v1/secret/adopt/plan` and `/apply`. It lists what `secrets.adopt` offers for the tenant's path: each name, the versions whose values it holds, the version it takes and that version's field names, and why a name would not be adopted. No value. It takes the highest version held unless `--version` names one; `--version` takes exactly one name. It writes version 1 of a new secret, `how: imported`, by whoever ran it, through `Set` under the secret service's one lock, so no other write can make the name exist between the check and the write. Every name is checked before anything is written, and any refusal writes nothing: a reserved name in the root tenant (P0507), a name the store has, a name the file does not offer, a version it does not hold, a name held under two identities that both had the path, a file with no map, a store with no `secrets.adopt`. With no name it takes every name the file offers but the reserved ones, and is refused whole if one of them is refused; with `--plan` and no name it lists them all.
- **`scripts/recoverable-secrets.sh`**, on the laptop alone, no node: a first store with tenant home, `pg` generated twice (version 2, rolled) and `api-key` set and then set again with `--stage` (version 2 staged, version 1 running); the server stopped; a fresh store directory with the kept key and the old file as `secrets.adopt`. Steps 1.7 and 1.8 in the plan's words, and five refusals, R1 to R5.

### Files

- `internal/secrets/file.go`: `AdoptName`; `fileData.Tenants`; `File.tenants`, `adopt` and `made`; `Open`'s new cases; `openTenants`, `noteTenant`, `KeepTenants`; `save` seals the map.
- `internal/secrets/restore.go`: `OpenSealed` split into `parseSealed`, which `Open` uses for `secrets.adopt`; the map is opened there.
- `internal/secrets/adopt.go` (new): `AdoptRequest`, `Offer`, `AdoptReply`, `File.Adopting`, `File.offers`, `Service.Adopt`, `Service.KeepTenants`.
- `internal/secrets/service.go`: `Set` split into `Set` and `setLocked`; the map learns the tenant before `Put`.
- `internal/api/server.go` (two routes), `internal/api/secrets.go` (`secretAdopt`), `internal/api/client.go` (`SecretAdopt`).
- `internal/cli/secret.go`: the verb, its usage line and `printAdopt`.
- `cmd/nextgen/server.go`: `KeepTenants` at start, and the two lines about `secrets.adopt`.
- `scripts/recoverable-secrets.sh` (new).

Not touched: `internal/kinds/seed.go`, `internal/kinds/release.go`, `internal/nodeproto`, the release number, any pin, `internal/agent/**`, `scripts/home-trial/install.sh`, `scripts/home-stand.sh`, `scripts/recoverable.sh`.

### Differences from the plan, and why

1. **The steps are in a script of their own**, `scripts/recoverable-secrets.sh`, not in `scripts/recoverable.sh`, which the A1 builder writes at the same time. When A1 merges, 1.7 and 1.8 move into it after 1.6, against the stand's Postgres, and 1.9 follows.
2. **`install.sh fresh` is not changed** (another builder holds the file). The wiring the plan names (the key kept in place, the old file put at `secrets.adopt`, each secret's running version read before the old server stops and passed with `--version`, adopt before the declarations in place of `secret generate`) comes after A1 merges. The command has what it needs: `--version` for one name.
3. **A reserved name is refused in the root tenant only.** The names are reserved there and nowhere else (`derive.ReservedSecret`, `view.OwnSecret`): `tls-x` in a tenant below the root is an ordinary name today, and adopt treats it as one.
4. **No name means every name but the reserved ones.** The plan's `[NAME...]` does not say. It is refused whole if one is refused, so a partial adoption names its secrets.
5. **`secrets.adopt` without a key is refused.** Not in the plan. Without this case the first start would make a new key and then refuse the file under it as a wrong key, leaving the new key behind.
6. **The refusal codes are reused, not new**: S0406 (HTTP 400) for every adopt refusal but the reserved name, which is P0507, the code for the control plane's own secret. The brief forbids allocating a code. "A name the store has" is a conflict and may want its own code and 409; asked in the hand-back.

### Shortcuts

- **The map is sealed again at every save** with a fresh nonce, though it changes rarely: one seal more per write, well inside the 2^32 seals per key the file already counts on.
- **One changeset per adopted secret.** Every refusal is checked first, so only a failure of admission or of the provider's write part way leaves the earlier names adopted and the later not; the reply lists what was written.
- **The server holds `secrets.adopt` in memory** for as long as it runs, and reads it at every start while the file is there.

### Pins

None changed. No seed change, no release raise, no node-protocol change. The sealed file's format stays 2.

### Results

One run each, on the laptop, loopback only, from `experiments/first-build`, base `4f22f51`.

- `scripts/recoverable-secrets.sh`, NEXTGEN unset: PASS R1, PASS R2, PASS 1.7, PASS 1.8, PASS R3, PASS R4, PASS R5, PASS. The lines it judged:
  - before the fresh store: the sealed file holds `"tenants":"…"`, and the path `root/home` is not in it in clear; `secret adopt` on the first store: "error[S0406] this store's directory holds no secrets.adopt, so there is nothing to adopt. …".
  - R1: "secrets: …/no-adopt/secrets.sealed is missing, but the root key … exists: … to start a fresh store that adopts an earlier store's secrets, put its sealed file in this directory as secrets.adopt (nothing was changed)"; no `secrets.sealed` made.
  - R2: "secrets: …/wrong/secrets.adopt, an earlier store's sealed file: the sealed file was sealed under key …, and the key given is key …: a wrong key (nothing was changed)"; no `secrets.sealed` made.
  - 1.7: the server's "secrets: a new secrets.sealed was made under the kept root key, the key secrets.adopt is sealed under" and "secrets: secrets.adopt, an earlier store's sealed file, opens under the root key: 4 values in 2 tenants by path; …"; the plan "root/home/api-key: versions held 1, 2; takes 2; fields value" and "root/home/pg: versions held 1, 2; takes 2; fields value"; nothing written by the plan.
  - 1.8: "secret root/home/pg: adopted as version 1, imported, from the earlier store's version 2"; `secret show pg`: "v1  …  owner  imported  fields: value"; `api-key --version 1` adopted from the earlier version 1; both SHA-256s equal the first store's, also after a restart of the fresh store, which did not make its file again.
  - 1.7 and 1.8: none of the three values (pg v2, api-key v1 and v2) in any reply, either server's log, or any file of the work directory but the binary and the sealed files.
  - R3: "error[P0507] secret acme-account in the root tenant is reserved for controller:certificates, the control plane's own: nobody adopts it, and controller:certificates makes its own"; also refused for `tls-www` with `--plan`.
  - R4: "error[S0406] secret pg is not adopted: this store has a secret pg already (latest version 1, writer owner)"; pg still at v1.
  - R5: the first store's file with `tenants` removed, as `secrets.adopt`: "error[S0406] secrets.adopt holds no map of tenants: a build before this one wrote it last, … Start the earlier store once with this build, which fills the map, …".
- `scripts/precheck.sh scripts/recoverable-secrets.sh`, NEXTGEN unset: build, vet, imports, stage1 (51 s), stage1-symlink (56 s), recoverable-secrets (10 s), PRECHECK PASS.
- **A release 6 store from the base build**, by hand with a scratch script: the base build (`4f22f51`) makes a store with tenant home and a generated pg, and writes no map; this build starts on that store and its sealed file, and fills the map at start; a fresh store with that file as `secrets.adopt` adopts pg, and the SHA-256 is the same. The other way: the base build opens a sealed file this build wrote, map and all, and reveals the same bytes.
- **Each new sub-step broken once**, each break run through the script and then restored:
  - 1.7, `secrets.adopt` not kept on the new file (`adopt: nil`): FAIL in 1.7, "the server did not say it made a new file".
  - 1.7, the map not kept at a write (the `noteTenant` line in `Set` removed): FAIL in 1.7, the plan lacks "root/home/pg: versions held 1, 2; …"; only the root tenant was in the map at start.
  - 1.8, `Imported` not set: FAIL in 1.8, "pg v1 is not imported by owner".
  - R1, the missing-file refusal skipped: FAIL in R1, "the server started". This break first hung the script, whose refusal check waited for the server to exit; the check now gives a start 10 s and fails if the server is ready.
  - R2, the error of opening `secrets.adopt` ignored: FAIL in R2, "the server started".
  - R3, the reserved-name check removed: FAIL in R3, the reply was "secrets.adopt offers no secret acme-account …".
  - R4, the exists check removed: FAIL in R4, "was not refused" (it would have written pg v2).
  - R5, the no-map check removed: FAIL in R5, "was not refused" (it offered nothing).
- `nice -n 19 go test -p 2` on the four packages touched: no test files. `go run ./cmd/nextgen debug seed --check`: `ok sha256:0ee8a35926254fc005c1d6fd2935f6a1545ff90328cc40ee8e15ffcc8a880f71`, unchanged.
- `gofmt -l cmd internal`: nothing.

### Limits

- **The highest version held is not always the running one.** It may be staged and never rolled (What could go wrong 3; the script's `api-key`), or a version a set wrote to the file whose changeset then failed, which the earlier store never named. Without the earlier server nothing tells them apart. The plan lists every version held; `--version` picks one.
- **A file last written by an older build has no map**, and adopt refuses it with the way on (R5): start the earlier store once with this build. An older build that writes the file after that drops the map again until this build's next start.
- **`secrets.adopt` is not in a backup.** `backup.sh` copies `secrets.sealed` only. What was adopted is in the fresh store's own file and is backed up; what was not is offered only while `secrets.adopt` is in the directory. Nothing removes it: it holds the earlier store's values under the same key, as a backup of that store does, and taking it away once adoption is done is the owner's step.
- **A controller's own secret below the root is not known by name.** The sealed file does not record writers, so only the root tenant's reserved names are refused.
- **A tenant path that changed between the stores** is a different tenant (What could go wrong 6). A name held under two identities with one path is refused.
- **Who may adopt** is whoever admission lets set a secret in the tenant, an agent included; the version records the agent. A version adopted by an agent is a value the agent moved and was never shown, as with `secret set` from a file.
- **One run on the laptop**, one member, no node. The value reaching a workload, and 1.9, are not shown.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). The map holds every live tenant, filled at start, and keeps a deleted tenant's entry.** The sealed file now names tenant paths, which it did not before; sealed, so a copy of the file without the key shows no path. To overturn toward tenants with values only: one filter in `KeepTenants`.
2. **New: for the owner to overturn (design). `secret adopt` with no name takes every offered name but the reserved ones, all or nothing.**
3. **New: for the owner to overturn (design). `secrets.adopt` is opened at every start while it is there, and nothing removes it.** To overturn toward one adoption window: the server could refuse to start with it once every offered value is adopted, or rename it; neither is built.
4. **New: for the owner to overturn (code). `secrets.adopt` with no root key refuses the start**, rather than making a key that cannot open it.
5. **New: for the owner to overturn (code). Adopt's refusals reuse S0406 and P0507.**
6. **New: for the owner to overturn (design). An agent may adopt**, as it may set.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass.

**[ADR 0029](../../../docs/adr/0029-secrets.md)** and **`docs/design.md`**, Secrets, after "A restore asks for the root key ...":

> **A fresh store keeps people's secrets under the kept root key.** The provider's file holds, sealed, the path of each tenant its values belong to. A fresh store started with the earlier store's root key and its sealed file beside it opens that file and makes a new one under the same key. `secret adopt` takes a value by tenant path and name and writes it as version 1 of a new secret, imported, by whoever ran it; its plan lists what the earlier file offers, with no value. A name the store has, or one reserved for a controller, is refused. Cost: the earlier file stays beside the store, under the same key, until the owner removes it.

**`CONTEXT.md`**: the plan's decision 11 leaves the word to a documents pass. If "adopt" stays, a sense of its own:

> **Adopt (a secret)**:
> A fresh store taking a person's secret from an earlier store's sealed file under the same root key, by tenant path and name, as version 1 of a new secret.
> _Avoid_: import (that is from an env file), restore (that brings back a whole store)

### The invariants the steps prove

1. **No reply, log or file but `reveal`'s holds a value**: the plan and the adopt print names, version numbers and field names; every reply, both servers' logs and every file in the work directory but the sealed files were searched for the three values (1.7, 1.8).
2. **A value moves from one store to another only under the root key both are sealed under**: a wrong key refuses the start and no file is made (R2); with no `secrets.adopt` the start is refused as before (R1).
3. **Adopt never writes a version of a secret that exists**: it writes version 1 of a new one, or is refused (R4).
4. **The control plane's own secrets are not adopted by a person** (R3).
5. **The bytes are the same**: the adopted version's SHA-256 is the earlier version's, before and after a restart of the fresh store (1.8).

### The feature-table sentence

No row was given. Proposed: "A fresh store on a machine with real data keeps people's secrets: under the kept root key, `secret adopt` takes each by tenant path and name from the earlier store's sealed file, as version 1, imported, and no value is printed."

## Build log: A1

Built on `4f22f51`. One builder, in its own worktree; nothing committed.

### What was built

- **The label.** Each time the agent makes a volume ready (`volumes.go`, `ready`), after the mount and before it records the volume made, it sets two LVM tags on the logical volume when they are missing or differ: `nextgen.name=` the volume's name from the Assign (`home/pg-data`; a root tenant's volume is its bare name) and `nextgen.fs=` the filesystem's UUID. An adopted volume carries a third, `nextgen.was=` the identity it had before. The agent caches what it wrote, so it runs `lvs` once per volume per start and `lvchange` only on a change, and logs `labelled ...` when it changes a tag. A label that cannot be written is logged, and the volume is still made ready. Volumes made before this build are labelled at the first start of this agent under the store that made them. `schema.go` is not touched.
- **The list.** `nextgen agent volumes --volume-group VG [--json]`, on the node, reads only, refuses nothing (a live marker included). Each `ngv-` logical volume: its path, identity, label or "unlabelled", size in bytes, the filesystem and whether it is the labelled one, where it is mounted or whether it is open elsewhere, set aside, and the identity it was adopted from. `--json` prints an array (`[]` when there is none) with the fields `volume_group`, `lv`, `id`, `aside`, `name`, `fs_label`, `fs_uuid`, `size_bytes`, `open`, `mounted`, `was`.
- **Never empty beside labelled data.** Told to make a new volume (`existing` false) whose logical volume is not there, set aside or not, the agent first lists the group. A candidate is a logical volume labelled with the same name, not set aside, not the volume's own, and claimed by no volume in the Assign. An inactive candidate is activated to read its filesystem. With no candidate it goes on as before. With one or more it makes nothing unless it adopts, and the sentence it reports names what it found and the ways on. Each refusal ends up in R0112 through the existing path (`exe.go` to `diagnoses.go`, "the node said: ..."); no new code.
- **Adopt, by name.** `nextgen agent --adopt-volume NAME`, repeatable, names a volume; it is checked as `[a-z0-9-/]` with no `/` at either end. For a named volume the agent adopts only when every one of these holds, in this order, and otherwise refuses with the first that fails:
  1. exactly one candidate (two or more: each is named);
  2. leave for that name;
  3. the logical volume is not open (`lv_attr`'s sixth character), not mounted on the node, and not attached by a running instance;
  4. the filesystem's UUID is the labelled one, and there is a filesystem;
  5. the logical volume is at least the declared size.

  To adopt, it adds `nextgen.was=<old identity>` (replacing an earlier one), then renames `ngv-<old>` to `ngv-<new>`, logs one line with both identities and the filesystem, and goes on down the existing path as a volume that exists: mounted with format off, checked against the labelled UUID, recorded made, relabelled. The tag goes first, so a rename that does not happen leaves only a tag.
- **`install.sh`.** `install --adopt-volume NAME` writes `NEXTGEN_AGENT_FLAGS=--adopt-volume NAME ...` into `/etc/nextgen/agent.env` at every install, empty without the flag, and the agent's unit passes `$NEXTGEN_AGENT_FLAGS` unbraced, so it splits into zero or more arguments. A leave lasts until the next install. The new verb **`fresh --bin PATH [--adopt-volume NAME]... [install's flags]`**:
  1. refuses a machine marked live, and a machine with no installation; it keeps the node's name, the listen address, the volume group and the server flags of the installation it replaces, unless they are given;
  2. with a volume group, reads the node's list; when the old server answers with the owner's token, walks every tenant from the root, lists each tenant's volumes, and prints each volume against the node's label. A volume of the running store on this node that is unlabelled, or labelled with another name or filesystem, refuses `fresh` with nothing changed. A labelled volume the store does not know is listed as a candidate. When the server does not answer, the labels alone are listed as the evidence, and the script says so;
  3. stops the backup timer and service, the gateway, the agent and the server, runs `agent clean`, and waits up to 10 s for no `nextgen supervise` and no container under the agent's runsc root; any left refuses, with nothing moved;
  4. unmounts everything under `/var/lib/nextgen/`, deepest first, and refuses if any `ngv-` logical volume is still open;
  5. moves `/var/lib/nextgen` and `/etc/nextgen` aside as `.old-<date>-<time>`, deletes nothing, and syncs;
  6. installs a new store with the kept settings, any `--secret-key` given, and the leave.
- **`home-stand.sh down --yes [--volumes]`.** Without `--volumes`, down removes the stand and its store and keeps every logical volume, listing them with their tags. It also keeps the stand's record of the volumes that were there before its first install, so the volumes kept now stay the stand's: a later `down --volumes` removes them, and the next `up` does not count them as there before. With `--volumes` it removes the stand's volumes as before.
- **`scripts/recoverable.sh`**, steps 1.1 to 1.6, on the test VM (`STAGE4_VM`), as the plan words them.

### Files

- `internal/agent/volume/candidate.go` (new, every platform): the label's tag names, `LV`, `Candidates`, `Want`, `Choose` (the rule and its sentences), `ParseTags`, `Relabel`; `Prefix` and `AsidePrefix`, moved here from `volume.go` so the rule builds and is tested on any machine.
- `internal/agent/volume/label.go` (new, Linux): `Inventory` (one `lvs`, then `blkid` and `findmnt` per device that exists), `Label`, `Beside` (the rule against the group), `adopt`.
- `internal/agent/volume/candidate_test.go` (new): the candidate rule, 14 cases; the relabel arguments and the tag parser.
- `internal/agent/volume/volume.go`: the two constants out, 4 lines.
- `internal/agent/agent/volumes.go`: `ready` calls `Beside` before it makes a volume, and `label` after it mounts one; `claimed`, `label`, `adoptable`, `attachedVolumes`; the label cache.
- `internal/agent/agent/agent.go`: `Options.AdoptVolumes`.
- `cmd/nextgen/agent.go`: `agent volumes`, `--adopt-volume`; `cmd/nextgen/agent_usage.go`: the usage line.
- `scripts/home-trial/install.sh`: `--adopt-volume`, `fresh`, the header.
- `scripts/home-trial/nextgen-agent.service`: `$NEXTGEN_AGENT_FLAGS`.
- `scripts/home-stand.sh`: `down --yes [--volumes]`, its header, usage and the node half.
- `scripts/recoverable.sh` (new).

Not touched: `internal/kinds/seed.go`, `internal/kinds/release.go`, `internal/nodeproto`, `internal/release`, `schema.go`, any controller, any pin. The build opens a release 6 store.

### Differences from the plan, and why

1. **A candidate is never the volume's own logical volume or one set aside**, besides "claimed by no volume in the Assign". The plan's words would count `ngv-aside-<id>` and the volume's own; neither is data of an earlier store.
2. **"Open" is a fourth refusal beside mounted and attached.** A sandbox's gofer binds a volume in a mount namespace of its own, which `findmnt` on the host does not show; after the host's mount is gone the device is still open. LVM's `lv_attr` shows an open device whatever the namespace. Attached by a running instance names the new store's identities, which no candidate has, so in practice open and mounted carry the check.
3. **`fresh` refuses on a running store's volume that is unlabelled or mislabelled.** The plan says compare; refusing is what keeps a fresh store from making an empty volume beside data that was never labelled (What could go wrong, 4).
4. **`fresh` refuses a machine marked live.** It stops every execution, as `agent clean` does, and `agent clean` refuses there. C1 has to take the stand's marker away first, or pass its own note.
5. **The second life applies `examples/postgres/postgres.json` alone.** The writer and the dump workload sign in with the old store's password over TCP, which a fresh store has only with A2; the rows are read through pg's socket with `runsc exec`, as the plan says.
6. **Too small is shown by the unit test only.** Step 1.4 shows the mounted refusal and the wrong-filesystem refusal on the machine. Showing too small there needs the fresh store's `pg-data` declared larger than 512 MiB and then put back before the adoption; whether admission lets a new volume's size go down was not tried. The unit test holds the sentence.
7. **`home-stand.sh down` without `--volumes` keeps the stand's record of the volumes there before it.** Without that, the next `up` would count the kept volumes as not the stand's, and no later `down --volumes` would remove them.

### Shortcuts

- **Leave lives in the agent's settings** (`agent.env`) and is given at install. A second install drops it. The store records no adoption; the agent's log and the `nextgen.was` tag do.
- **The candidate rule lists the whole group** each time a new volume's logical volume is missing: one `lvs`, and one `blkid` and one `findmnt` per active `ngv-` device. A group of a few hundred volumes makes that a few hundred short commands per new volume.
- **The check against the running store** walks every tenant with one `list tenant` and one `list volume` each, from the script. A large tree is slow; nothing is cached.

### Found wrong

- **The first run looped in `fresh`'s tenant walk**: `list tenant --tenant root` lists the root tenant in itself, so the walk went `root/root/root/...`. Killed by hand inside the VM; the script's clean step removed what it had made. The walk now skips `root/root`.
- **`lvcreate` failed in step 1.6** with "device not cleared ... Failed to wipe start of new LV" on the test VM: LVM zeroes the start of a new logical volume through its device node, and udev had not made it yet. It fails about one time in two to four on this machine, whatever the flags (`-qq` or `-q -y --type linear`, the agent's own). The script now makes its second candidate with `-Zn -Wn` and lets `mkfs` write it after `udevadm settle`. The agent's own `lvcreate` (`volume.go`, `Ensure`) has the same exposure, and is not changed here: a failure is reported missing and tried again at the next Assign.
- **The registry's pull limit.** The third run failed in 1.1: Docker Hub refused `postgres:17.12-alpine3.25` ("toomanyrequests: You have reached your unauthenticated pull rate limit"). Each store pulls the image into its own cache, `remove --purge` deletes it, and other work on the same network pulls too. The script now gives the second store a copy of the first's cache, and copies `RECOVERABLE_IMAGES` into the first's when it is set. For these runs that folder was filled once on the VM with `skopeo copy` from a public mirror of the same image (`mirror.gcr.io/library/postgres:17.12-alpine3.25`) under the cache's name for the Docker Hub reference, and removed afterwards. `fresh` does not carry the image cache; it could, as the cache checks every blob.
- **A rebuilt binary was unreadable inside the VM** once ("install: cannot open ... for reading"), though the laptop had just written it: the VM sees the worktree through a share. The laptop half now builds to a new name each run and removes it after, and the machine copies it once and checks its hash.
- **`testbed.sh down` once left `named` running** (started by `testbed.sh up` at the start of the work), after the stand test below had run a second `testbed.sh down` with another `TESTBED_DIR`. It was stopped by its process number. When the script brought the test bed up and down itself, nothing was left. The cause was not looked for.

### Pins

None changed. The seed pin, the release number (6), `internal/nodeproto` and the store's schema are as at `4f22f51`: `git diff 4f22f51 -- internal/kinds internal/nodeproto internal/release` is empty.

### Results

On the laptop and the test VM (`STAGE4_VM`: arm64, runsc release-20261130.0, LVM 2.03.16, the volume group `ngtestbed` on a loop file from `testbed.sh up`), from `experiments/first-build`, NEXTGEN unset, `STAGE4_VM` and `RECOVERABLE_IMAGES` exported (the second names a folder on the VM with the Postgres image; Found wrong).

- `scripts/precheck.sh scripts/recoverable.sh`: build, vet, imports, stage1, stage1-symlink and recoverable passed; `PRECHECK PASS (logs removed)`.
- `scripts/recoverable.sh`, once more after it, from clean:

  ```text
  PASS 1.1 first life: pg, its dump workload and the writer are ready; 102 rows acknowledged
  PASS 1.2 the node lists each volume with its label, and each label matches the running store (tenant, name, identity)
  PASS 1.3 a fresh store with the declarations applied again and no leave to adopt: pg is not started, R0112 names the labelled volume, and no new logical volume was made
  PASS 1.4 with leave to adopt home/pg-data: the node adopted it (old identity, new identity, the same filesystem); pg is ready
  PASS 1.5 the rows are there: the highest row is at least the last one acknowledged before the fresh store, with no gap
  PASS 1.6 a volume named by no leave, and one with two candidates, are left exactly as they were
  PASS
  ```

  The figures it judged: `fresh` found both volumes "agrees", `agent clean: removed 12`, no execution left, none open; the writer's last acknowledged row 126; through pg's socket the highest row 126, 126 rows, the lowest 1. pg's R0112: "the node said: the logical volume ngtestbed/ngv-<old> is labelled home/pg-data and holds that volume's data from an earlier store; no empty volume is made beside it: give the agent leave to adopt it (--adopt-volume home/pg-data), or set it aside by hand (lvrename ngtestbed ngv-<old> ngv-aside-<old>) for an empty volume". The refusals in 1.4: "... is mounted at <work>/held; it is not adopted while something may write to it, ..." and "... is labelled home/pg-data with filesystem "00000000-0000-4000-8000-000000000000", but holds filesystem <uuid>; it is not adopted, ...". The adoption: "volume home/pg-data (<new>): adopted ngtestbed/ngv-<old> by leave of --adopt-volume: old identity <old>, new identity <new>, filesystem <uuid>"; pg ready at generation 2. In 1.6: "2 logical volumes are labelled home/pg-dumps: ngtestbed/ngv-<old>, ngtestbed/ngv-<other>; none is adopted, ...".
- Earlier runs: the first looped in `fresh` (Found wrong); the second passed 1.1 to 1.5 and failed in 1.6 at `lvcreate` (Found wrong); the third met the registry's pull limit (Found wrong). With the cache, every run of the script from clean passed in about 40 s.
- `go test ./internal/agent/volume/`: ok. `GOOS=linux go vet ./internal/agent/... ./cmd/nextgen/`: nothing. `gofmt -l cmd internal`: nothing.
- `home-stand.sh`, on the laptop with `TRIAL_SSH=none.invalid`, which reaches no machine: `down` refuses ("run it as down --yes [--volumes]"), `down --yes --bogus` refuses with the usage line. The machine's half, on the test VM only, against a volume group of its own (`ngstandtest`, a loop file) and a copy of the scripts in the stand's folder, with one logical volume recorded as there before and one labelled `home/pg-data`: `VG=ngstandtest home-stand.sh node down` kept both ("kept the logical volumes, as --volumes was not given: ...") and left only `state/lvs-before`; `node down --volumes` then removed the labelled one, left the one there before, and removed the folder. The laptop half's `down --yes [--volumes]` with a real `TRIAL_SSH` was not run: it would reach the trial machine.

### Each sub-step broken once

Each break was made in the tree, run with the one command that should catch it, and taken out again (the files compared equal to the kept copies).

1. **1.2, the label**: `v.label(...)` taken out of `ready`. `scripts/recoverable.sh`: PASS 1.1, then `FAIL in step "1.2 ...": the node's ngv-<id> is labelled "", not home/pg-data`.
2. **1.3, never empty beside**: `Beside` returns at once. `scripts/recoverable.sh`: PASS 1.1, 1.2, then `FAIL in step "1.3 ...": no R0112 on pg in 240 s`; pg was ready on a new empty volume made beside the labelled one.
3. **1.3, `fresh` stops every execution**: `agent clean` taken out of `fresh`. `scripts/recoverable.sh`: PASS 1.1, 1.2, then `FAIL in step "1.3 ..."`; `fresh` itself refused: "an execution still runs after agent clean; nothing was moved: <pid> /usr/local/bin/nextgen supervise ...", and the old store stayed where it was.
4. **1.4, not while something may write**: the open, mounted and attached case taken out of `Choose`. `scripts/recoverable.sh`: PASS 1.1 to 1.3, then `FAIL in step "1.4 ...": the agent did not refuse the mounted volume`. The agent had renamed the mounted logical volume to the new identity; only the mount ("already mounted or mount point busy") stopped it. `go test ./internal/agent/volume/`: the cases mounted, open elsewhere and attached fail.
5. **1.6, two candidates**: `len(cs) > 1` made `> 2`. `scripts/recoverable.sh` (bringing the test bed up and down itself): PASS 1.1 to 1.5, then `FAIL in step "1.6 ...": the agent did not refuse two candidates: volume home/pg-dumps (<new>): adopted ngtestbed/ngv-<old> ...`. `go test`: "two candidates: got ok true".
6. **The filesystem and size checks**, each taken out of `Choose`: `go test ./internal/agent/volume/` fails "a filesystem that is not the labelled one" and "no filesystem", then "too small". The filesystem refusal is also step 1.4's second.
7. **1.5 was not broken.** The agent formats no device that carries a signature (`MountOwned`), so no change in this slice's code reaches the rows; a break would need one outside it. 1.1 is the first life and has nothing of this slice's to break but the label (break 1).

### Not verified in the plan, now checked

- **LVM's tag characters**, on the test VM, LVM 2.03.16: `nextgen.name=home/pg-data`, `nextgen.fs=<uuid>` and `nextgen.was=<identity>` are accepted together, and so are `/ = : # & !` and a leading `-` (`a/b=c:d#e&f!g`, `-bad`); a space or a comma is refused ("Invalid argument for --addtag"). `lvs -o lv_tags` returns them sorted, joined by commas. An object's name is lower-case letters, digits and `-`, and a path joins them with `/`, so every name fits.
- **What `agent clean` stops** (`internal/agent/agent/adopt.go`, `Clean`, read and run): it refuses on a live marker, sends KILL to every container under `/run/nextgen/runsc`, removes the orphaned containers, `ng-` namespaces and veths, cgroups, secrets folders, the nft table and the forwarding it turned on. It does not unmount any volume and does not touch `/var/lib/nextgen`; `fresh` unmounts after it. In step 1.3 it printed `removed 12` or `removed 13`, and `fresh` then found no `nextgen supervise` and no container left. Without it (break 3) the supervisors were still there after the units stopped, as the agent's unit stops only the agent.
- **`runsc list -quiet`** under the agent's root works on the test VM (exit 0, nothing printed when no container runs).
- **An open logical volume** shows `o` in `lv_attr`'s sixth place while mounted (`-wi-ao----`), and not after the unmount.
- Still not verified: a fresh store with the kept token file. `fresh` moves `/etc/nextgen` aside and takes a new install's tokens, as `home-stand.sh up` does.

### Limits

- One node and one volume group. A label does not travel with a copy of the device to another group (decision 2).
- A volume is labelled only when this build's agent makes it ready. A volume whose workload never ran under this build has no label: `fresh` refuses while the old server answers, and when it does not, the volume is listed as unlabelled and a fresh store makes an empty one beside it if one of its name is declared.
- Between the rule's check and the rename the agent holds its volume lock, so no other volume of this node is made or adopted in between; an instance of an earlier store could still start in that window only if something other than the agent started it.
- The refusals are words in R0112, not fields. A script reads them by their text.
- `agent volumes` reads the group and each device; it does not read the store, so "the labelled one" is the node's own evidence only.
- On the trial machine nothing was run, as the brief says; `home-stand.sh` was tested in part on the test VM (Results).

### Assumed, for the owner to overturn

1. **The tags are `nextgen.name=`, `nextgen.fs=` and `nextgen.was=`.** *Code.* One tag a value, readable with `lvs -o lv_tags`; the prefix keeps them apart from anyone else's tags.
2. **Open is read from `lv_attr`.** *Code.* It is the one check that sees a sandbox's bind of a volume after the node's own mount is gone.
3. **Leave lasts until the next install**, through `NEXTGEN_AGENT_FLAGS` in `agent.env`. *Design.* An install without `--adopt-volume` takes it away; the plan said only "in the agent's settings".
4. **`fresh` refuses a machine marked live.** *Design.* The stand is marked live, so C1 must take the marker away, or `fresh` must learn the stand's note.
5. **`fresh` refuses when a running store's volume on this node is unlabelled or mislabelled.** *Design.* The way on is one start of this build's agent under the old store.
6. **`fresh` carries the node's name, the listen address, the volume group and the server flags, and nothing else.** *Code.* The secret key is the new install's unless `--secret-key` is given (A2's matter), and other lines in `server.env`, such as `home-stand.sh`'s `NEXTGEN_TEST_HOOKS`, are dropped. C1 must give them again.
7. **A label that cannot be written does not stop the volume.** *Code.* The workload runs; the agent logs it, and tries again at its next start.
8. **The way to set a volume aside by hand is `lvrename VG ngv-ID ngv-aside-ID`**, the name the agent already treats as set aside. *Code.*
9. **The second life does not apply the writer**, until A2 brings the old password. *Code.*
10. **`home-stand.sh down` keeps the stand's record of the volumes there before it when it keeps the volumes.** *Code.* (Difference 7.)
11. **`agent volumes` refuses nothing**, a live machine included. *Code.* It only reads.

### What this means for the ADRs and `CONTEXT.md`

- **ADR 0006 (volumes)**: "A node labels each logical volume it makes ready with the volume's tenant path and name and its filesystem's UUID, as LVM tags. Told to make a new volume, a node first looks for a logical volume labelled with the same name; if it finds one it makes nothing. It adopts such a volume only with leave given at the node for that name, and only when it is the one candidate, is not open, mounted or attached, holds the labelled filesystem and is at least the declared size."
- **design.md, Volumes**: "A Pinned volume's data outlives its store. A fresh store on the same machine gets it back by the node's label and the owner's leave, never as an empty volume made beside it."
- **CONTEXT.md**: a term for a volume's label (the node's record, on the volume, of the name it was made for), with "tag" on its Avoid list except when quoting LVM. The word for a fresh store taking up a volume is decision 11's: "adopt" collides with Adoption, admitting a machine.

### The invariants step 1 proves

1. **A node never makes an empty volume beside labelled data of the same name**: a fresh store's declarations applied with no leave leave the group's logical volumes exactly as they were, and pg is reported R0112 with the labelled volume named (1.3); pg-dumps, named by no leave, likewise (1.6).
2. **A volume is never adopted while something may write to it**: mounted beside the agent, it is refused and left as it was (1.4); the unit test holds open and attached.
3. **A volume is never adopted when its filesystem is not the labelled one** (1.4), **nor when two logical volumes carry the name** (1.6), and each is left as it was.
4. **An adopted volume keeps its data**: the rows a writer had acknowledged before the fresh store are all there, with no gap (1.5).

### The feature-table sentence

No row of design.md's feature table is this slice's. Nearest: "Knowing at declaration what a stateful workload can and cannot do" (volume classes). The slice shows that a Pinned volume's data outlives its store on one machine, and comes back to a fresh store only by the node's label and the owner's leave.

## Build log: B1 (the hold, and a job's exit 0)

Release 7. The night's one seed change. Built on the laptop from `4f22f51`, then shown on the laptop with a fake node and on the spike machine with a real node.

### What was built

- **The hold.** The workload gains `hold`, an enum of `none` and `recovering`, default `none`, effect `live`. For a held workload `controller:instances` places none and stops the instance it has:
  - A placed instance leaves the node's set at once (`view.Assignments` leaves out the instances of a held workload), so the node stops its execution with the stop grace it was given. The instance becomes `held` when the node reports the stop, in the decision that records that observation, with its failures in a row and backoff cleared and its last end kept. An instance in backoff or waiting becomes `held` at once; so does one whose node was removed. A job that is done stays `done`.
  - A held instance holds nothing for a retirement: retiring a held workload stops it from the store alone.
  - Its volumes stay where they are. Nothing in the volume path reads the hold: a volume's node comes from `volume_node` and the workload's references, not from the set.
  - A new workload declared held is not placed until the hold is lifted.
- **Lifting it** is a changeset that names `"hold": "none"`. The held instance is placed again on its node as a new generation, with the placement reason `lifted`, no failure counted and no backoff. If its node was removed it waits for a node, as any instance does. If the node's stop report had not been recorded when the hold was lifted, the plain stop that follows is not a failure either: it is placed again at once with reason `lifted`. That holds only when the workload's history shows a hold written after that generation was placed. Any other plain stop is a failure with backoff (fix round, below).
- **A put that leaves `hold` out while the workload is held is refused, P0523** (fix round, below). Its default `none` would lift the hold. `plan` and `apply` exit 2 and nothing is written.
- **What says held.**
  - `view workload`: a `hold` line, `recovering since TIME (index I, rev R), set by ACTOR`, read from the workload's history (the oldest revision of the current run of that value, its commit time and its writer). The `now` line says `held: generation N is stopped, and none is placed until the hold is lifted; not failing, not in backoff`, or that the stop is pending, with the stop grace. The instance line reads `held, placed at I`, since the index is the placement's. New `--field` names: `hold`, `hold.since`, `hold.by`, `hold.line`, `instance.finished`, `now`.
  - `status`: `workloads_on_hold` (a count) and `on_hold` (tenant paths and names), kept in memory by `controller:instances`, which invokes every workload at start.
  - `explain`: `controller:instances` evaluated now names the hold with since and by.
  - One diagnosis, **R0113** "the workload is held": `error[R0113] web is held (recovering) since TIME, set by owner: its instance is stopped and none is placed`, with help that says how to lift it. It replaces whatever diagnosis was open on the workload, and ends with the reason `lifted` when the hold is lifted.
  - The outcome of the changeset that sets the hold converges once no execution runs: `held (recovering); instance web/0 is held at generation 1 on NODE`. While the stop is pending, a ready report converges nothing.
- **The plan.** Under a workload whose hold changes, `plan` prints one line: `holds (recovering): instance W/0 is stopped with its stop grace, and none is placed until the hold is lifted; its volumes stay where they are`, or for a lift `starts: instance W/0, placed again as a new generation now that the hold (recovering) is lifted`, or for a new held workload `held (recovering): instance W/0 is not placed until the hold is lifted`. The field line reads `hold (field 16): "recovering" -> "none"    live: needs no new generation of its own; see holds or starts above`. Since the fix round, plan reads the instance: a job that is done gets `lifted (recovering): instance W/0 is a job that is done, and this revision needs no new generation, so nothing starts`, or a `starts:` line that says it runs once more when the revision needs a new generation. A workload never placed gets `placed for the first time`.
- **A job's exit 0 ends it.** A `lifecycle: job` instance whose execution exits 0 (no signal, no OOM kill, its status not lost) goes to the new instance state `done`: nothing is restarted, its failures and backoff are 0, and its last end is kept. `view workload` prints `finished  exit 0 after D s, at TIME (index I)` and a `now` line saying it finished. The outcome converges: `the job finished at generation 1 on NODE (exit 0)`. An open diagnosis on it ends `ready`. A change to the declaration that needs a new generation (`derive.Runs`) runs it again as the next generation. A non-zero exit is a failure with backoff, as before. A service's exit 0 is still a failure.
  - **What the code did before, and why.** Before release 7, the placed-and-ended branch of `controller:instances` had no lifecycle check: every end that was not a loss counted as a failure, so a job that exited 0 got `failures 1, backoff 5 s` and was placed again as the next generation, and again after that. `plans/stage2.md` counts a failure only on a job's non-zero exit; the code did not read the lifecycle there, and no script declared a job. The instance kind had no state for "finished".
- **Seed.** Workload field `hold`; instance state `held` and `done` (the comment above the instance kind now lists every state); placement reason `lifted`; diagnosis end reason `lifted`; R0113. Declarations: `controller:instances` reads the workload's `hold` and `stop_grace`; `controller:outcomes` reads the workload's `hold` and the instance's `last_end`; `controller:diagnoses` reads the workload's `hold` and may write R0113. `kinds.ReleaseReads` lists `workload.hold`. `release.Version` is 7 with `SeedPins[7]`.

### Files

`internal/kinds/seed.go`, `internal/kinds/release.go`, `internal/kinds/controllers.go`, `internal/kinds/reads.go`, `internal/release/release.go`, `internal/controllers/instances.go`, `diagnoses.go`, `outcomes.go`, `controllers.go`, `runtime.go`, `internal/view/workload.go`, `internal/view/read.go`, `internal/derive/derive.go`, `internal/admission/evaluate.go`, `internal/cli/nodes.go`; new `scripts/hold.sh`.

### Differences from the plan, and why

- **The instance gains two states, `held` and `done`,** and the placement a reason, `lifted`. The plan named none. A held instance could have stayed `stopped`, but `stopped` already means retired (evidence refuses reports about it, E0106); a separate state keeps the two apart and survives a server restart from the store alone.
- **The plan line needed `internal/derive` and `internal/admission/evaluate.go`,** outside the files this slice held. The change there is one call under the workload's existing derive lines and one wording case in `derive.Effect`.
- **`controller:instances` also reads `stop_grace`** (to name it in its wait) and **`controller:outcomes` reads `last_end`** (to say how the job finished). Both are declaration reads beyond the hold.
- **A plain stop of a placed instance is not a failure when a hold explains it** (above). It covers a lift that comes before the stop was recorded. The first build took every plain stop of a live workload as that. Since the fix round, `controller:instances` reads the workload's history for a revision that held it after the generation was placed. Without one, the plain stop is a failure with backoff.
- **P0523 is new:** a put that leaves `hold` out while the workload is held is refused. The plan had a lift as any changeset that ends with `hold: none`, and a put replaces the whole object, so re-applying the original declaration lifted the hold (the independent check's finding 1).
- **The word.** `held` already names the decision-budget holds in the view and the `held_<ctl>` figures, and the control plane's restore hold in `status`. The new view line is `hold`, and the figures are `workloads_on_hold` and `on_hold`, so no existing name changes meaning.
- **Step 2 on the laptop** cannot count rows: the fake node runs no process. There it shows that no generation was placed, the instance stayed held and the volume stayed on its node. `scripts/hold.sh node` counts the writer's rows on a real node.
- **The plan's steps 2.1 to 2.6** are for `scripts/recoverable.sh`, which this slice does not create. `scripts/hold.sh` shows the hold on its own: steps 1 to 4 are 2.2, 2.4, 2.5 and 2.6 without the raise and the restore.

### Shortcuts

- **`status` reads a map in memory,** filled by `controller:instances`' invocations, not a store query. It is right after the start scan; an explain's evaluation does not change it.
- **The hold's since and by are read from history** at each `view workload`, `explain` and diagnosis decision: a walk back over the workload's revisions while `hold` keeps its value. A workload with a long history reads more of it.

### Pins

- Seed: release 7, `sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2`.
- Protocol: unchanged, `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`. `internal/nodeproto` was not touched; the node is told about a hold only by the set it already receives.

### Results

On the laptop (Darwin arm64), one run each unless said:

- `nice -n 19 go build -p 2 ./...`, `go vet ./internal/... ./cmd/...`, `gofmt -l cmd internal`: clean. `go test ./internal/kinds/... ./internal/controllers/... ./internal/admission/... ./internal/derive/... ./internal/view/... ./internal/release/...`: ok (only `internal/controllers` has tests).
- `nextgen debug seed --check`: `ok sha256:fc30f370...`. `nextgen debug protocol --check`: `ok sha256:7fa0c5f3...`.
- **A release 6 store is refused.** A store made by the `4f22f51` binary (built from `git archive`), then this build started on it: exit 1, `release 7 does not bring this store forward from cluster version 6: the stored declarations of 3 controllers differ from this release's (P0522): instances, outcomes, diagnoses. ... nothing is written`. A store made by this build opens again after a stop.
- `scripts/hold.sh` (fake node, time scale 10): 7 of 7 passed. Its lines:
  1. One changeset holds `web` and `writer`. Each instance reads `held` at its generation, failures 0, backoff 0; R0113 is open; the outcome of the hold's changeset converges; `status` gives `workloads_on_hold 2` and `on_hold root/hold/web, root/hold/writer`; `explain` names the hold, since and by.
  2. Held for 5 s (two of the writer's 2 s periods and one more): no generation placed, still held, volume `wdata` still on node `fake-a` and its file still there.
  3. The plan of the lift shows `hold (field 16): "recovering" -> "none"` and `starts: instance NAME/0, ...` for both; `status --field applied` is the same before and after.
  4. After the lift both run generation 2 and converge, R0113 ends, `workloads_on_hold 0`.
  5. `job0` (`exit:0`) is `done` at generation 1 with `finished exit 0 after 0.1 s, at ...`, no failure, no diagnosis, its outcome converged, and still generation 1 after 30 s.
  6. `job1` (`exit:1`) is in backoff, failures 1, backoff 500 ms (5 s at scale 10), R0103 open.
  7. `env RUN=2` on `job0` runs it as generation 2, done again, and still generation 2 after 5 s.
- **Each step broken once,** with `scripts/hold.sh` run on the broken build and the code restored after:
  1. A held instance's state written as `backoff` in place of `held`: step 1 fails, `web: instance.state is "backoff" after 60 s, want "held"`.
  2. The hold lapses 3 s after the instance is held (a due time, then a restart): step 1 passes and step 2 fails on `web` no longer held. (A first try at 6 s lapsed after step 2 had looked: the step's window starts when the instance is held.)
  3. The plan's hold lines dropped in `evaluate.go`: step 3 fails, `plan lacks "starts: instance web/0, ..."`.
  4. The lift places nothing: step 4 fails, `writer: instance.generation is "1" after 60 s, want "2"`.
  5. The job check in the exit branch never matching (the code before this slice): step 5 fails, `job0: instance.state is "backoff" ..., want "done"`.
  6. Any job exit taken as done (`Code >= 0`): steps 1 to 5 pass and step 6 fails, `job1: instance.state is "done" ..., want "backoff"`.
  7. `done` left out of the revision check: steps 1 to 6 pass and step 7 fails, `job0: instance.generation is "1" after 60 s, want "2"`.
- `scripts/precheck.sh scripts/hold.sh`, with `NEXTGEN` unset, on the final script: build, vet and imports passed; `stage1` passed in 54 s, `stage1-symlink` in 51 s, `hold` in 48 s; `PRECHECK PASS (logs removed)`.
- **On a real node.** `HOLD_SSH=$MICROVM_SSH scripts/hold.sh node`, on the spike machine (Ubuntu 24.04, amd64, runsc, gVisor sandboxes, a 1 GiB loop-file volume group `nghold` in the run's work directory), three runs, each 7 of 7. The form for the laptop's test VM named by STAGE4_VM was kept and not run. The last run's lines:
  - setup: `web and writer converged; the writer writes: rows 8, then 10 after 4 s`.
  - 1, the stop: `the writer took TERM after row 10 and was held 448 ms after the apply (grace 10 s); web ignores TERM and was held 3757 ms after it (grace 3 s, then KILL)`. The other runs: 452 and 3551 ms, 431 and 3481 ms. The rest of step 1 as on the laptop.
  - 2: `5 s held: no row written (rows 10, then 10 after 5 s); generations 1 and 1 unchanged; volume wdata still on node node-a`. The row count was still 10 just before the lift, after step 3.
  - 4: `rows 10 through the hold, then 18; the first row after the lift is "row 11", and rows 1 to 18 have no gap`.
  - 5: `job0` printed `the job ran`, was done at generation 1 (`exit 0 after 0.1 s`), its outcome converged, and it was still generation 1 after 30 s.
  - 6: `job1 exited 1: backoff, failures 1, backoff 5000 ms, R0103 open`.
  - 7: generation 2, done again, still generation 2 after 5 s.
  - The image: the first run pulled `busybox:1.37` from Docker Hub; the next two took it from `mirror.gcr.io/library/busybox:1.37` into the run's own cache under Docker Hub's name (`HOLD_IMAGE_MIRROR=1`). The machine's shared image cache was not used.
  - **One node check broken:** the set's stop grace written as 1 ms (`view.Assignments`): step 1 fails, `web was held 458 ms after the hold's apply, before its stop grace of 3 s ended: it ignores TERM`. Restored, and the third run passed.
  - **The machine afterwards:** no volume group, logical volume, loop device, mount, network namespace, nft table, process, cgroup or folder of the run. The first run left the node's address device `nextgen0`, `/run/nextgen` with runsc's null-netns mount and the empty cgroup `nextgen`; the journal and the cgroup's time put their making inside that run, so they were removed by hand, and the script now removes each of them when it was absent before the run, as `scripts/node-link.sh` does.

### Fix round (after the independent check)

The check's verdict was "merge", with findings. Three were fixed here, still as release 7, on the laptop only. The seed pin did not move: P0523 is an admission code, not a seed object, and history is read through the fields `controller:instances` already declares.

1. **A lift nobody reviewed (high, design).** Before, a put that left `hold` out lifted the hold by the default. So did the original declaration applied again, a put of one workload, a put that changed only the image, and `"hold": null`. The apply's output said nothing of it.
   - **The fix:** admission refuses a put of a held workload that leaves `hold` out or sets it to null, with P0523. The sentence names the workload, its hold since when and by whom, and what to do: `error[P0523] web.hold: web is held: recovering since TIME (index I, rev R), set by owner. This put leaves "hold" out, and its default "none" would lift the hold, so it is refused and nothing is written. Lifting the hold takes a changeset that sets "hold": "none"; to change web and keep it held, set "hold": "recovering"`. `plan` gives the same refusal. Code: `internal/admission/evaluate.go`, in the put path, using `kinds.Defaulted`, the same test that marks `(default)` in a plan.
   - **Chosen: refuse, not accept with the hold kept.** It is smaller: one check, no change to what a put means, and no new wording in plan or reply. Nothing changes without the person seeing why: the refusal writes nothing and says how to lift the hold or keep it. Keeping the hold would make `hold` the one field a put does not replace, which a reader of the declaration cannot see. The cost: a script that applies every declaration fails, exit 2, while a hold stands, until the held workloads' files name `hold`. No exception is made for a put that changes nothing else, so there is one rule.
2. **A plain stop for a workload never held was recorded as a lift (medium, code).** The "placed again at once, reason lifted" branch now applies only when the workload's history has a revision that held it after the stopped generation's placement. Any other plain stop is a failure with backoff, with the reason `execution N was stopped by node X, and the control plane did not ask for it: W was not held since generation N was placed at I`. Code: `internal/controllers/instances.go` (`heldSince`).
3. **The plan's `starts:` line for a done job (low, code).** Plan now reads the workload's instance and its placement: a done job whose revision needs no new generation gets `lifted (recovering): ... so nothing starts`. A done job whose revision does need one gets `starts: ... runs once more as a new generation`. Code: `derive.HoldLines` takes the instance as read (`internal/derive/derive.go`), and `instanceNow` in `evaluate.go`.

`scripts/hold.sh` gains step 4. The original declaration, which now leaves `hold` out, is applied again while both workloads are held. `plan` and `apply` each exit 2 with P0523 for `web` and `writer`, `status --field applied` is unchanged, and 2 s later both are still held at their generations; on a real node the rows are unchanged too. Step 5 is the lift, a changeset that names `"hold": "none"`. The steps after it are renumbered, 8 in all.

Results, on the laptop, one run each:

- The check's own scripts, copied to a folder of this slice's and pointed at the rebuilt binary (the originals were not changed; their SHA-256 matched the check's list):
  - `a2-lift.sh`: the original file, the put of one workload, and the put that changes only the image are each refused with P0523, and `plan` too. Both workloads stay held at generation 1 and `workloads_on_hold` stays 2. A delete followed by a new put makes a new workload that is not held, as before.
  - `a6-plainstop.sh`: the first plain stop gives `failures 1, backoff 0.5 s` with the reason above. After the loop: generation 5, failures 4, backoff 4000 ms, `undeclared_reads=0`. Two of the loop's five rounds printed a Python traceback: the instance was in backoff, so the fake node held no execution to mark stopped.
  - `a4-job.sh` step 4d: `lifted (recovering): instance jobh/0 is a job that is done, and this revision needs no new generation, so nothing starts`. The job stayed done at generation 1. Held with a new image and then lifted, it ran as generation 2.
- `scripts/hold.sh` (fake node): 8 of 8 passed.
- **The new step broken once:** the P0523 check never matching. Step 4 fails, `nextgen plan -f .../up.json --tenant hold exited 0, want 2`. Restored; the binary rebuilt from the restored code is byte for byte the one the runs above used.
- `nextgen debug seed --check`: `ok sha256:fc30f370...ded2`, unchanged. `debug protocol --check`: `ok sha256:7fa0c5f3...`, unchanged.
- `experiments/conformance/run.sh` (the same as main's), with this binary: `CONFORMANCE PASS 20/20`.
- `scripts/precheck.sh scripts/hold.sh`, with `NEXTGEN` unset: `stage1` passed in 53 s, `stage1-symlink` in 54 s, `hold` in 51 s; `PRECHECK PASS (logs removed)`.
- Not run in this round: `scripts/hold.sh node`. The real-node runs above are of the 7-step script, before this round.
- **The gate, after the fix round:** `hold` is workload field 16. Sub-field identities come after every top-level field, so the workload's sub-fields each moved up by one (ports 17 and 18, mounts 19 and 20, secrets 21 to 28, outside 29 to 31), and its `next_field` is now 32. `scripts/stage3.sh` lines 1279, 1299 and 1303 now expect the added `label` at field 32, not 31, and `env -u NEXTGEN bash scripts/stage3.sh` gives `PASS`. A grep of `scripts/` and `verify/attack/` found nothing else that carries a workload sub-field identity, an instance state list, a placement reason list or a seed count this release moved. A later release that brings a store forward instead of refusing it would need a new top-level field to take an explicit identity after the sub-fields; release 7 refuses a release 6 store (P0522), so its move is harmless.
- **Seen, not fixed (the check's finding 3, left for later):** in one `a4-job.sh` run, `job1`'s backoff ended just before its hold, so a new generation was placed as the hold landed. The instance read `placed` with hold `recovering` 2 s later. After the lift that generation ran, exited 1, and counted as failure 7 with a 30 s backoff.

### Not run
- The scripts that say `release 6`: `scripts/typed-refs.sh:438` checks the text `release 6 refuses this store at cluster version 2` and will fail under release 7 until it says `release 7`; line 418's comment says the tree is release 6. Left as asked. Nothing else in `scripts/` or `verify/attack/` names release 6 or its seed pin.
- `scripts/stage2.sh`, `stage3.sh`, `stage4.sh`, the controller and write-budget scripts, and the home scripts. No script but `hold.sh` declares a job; no script expected a job's exit 0 to restart it.

### Limits

- **A server restart between the hold and the stop report** can leave the instance `placed` while its workload is held: nothing runs, the workload counts as on hold, but the instance does not read `held`. At the lift it goes back through the rules for a missing execution. Read from the code, not run.
- **A done job is run again only by a change that needs a new generation.** A change to a live field does not run it, and nor does a lift: a job that finished before or during a hold stays done.
- **R0113 replaces the workload's open diagnosis,** through the same damping as any change of code. While held, the diagnosis of what was failing before is not shown; it comes back, if it still holds, after the lift.
- **A held workload's route answers as for a workload with no ready instance,** and the control plane goes on writing its records and certificate (the plan's "What could go wrong" 8). Not shown by the script.
- **The fake node's step 2** shows no execution, not no rows; the node mode counts the rows.
- **R0113 hides the workload's other diagnoses while it is held,** R0112 (a volume missing) among them. A volume lost during a hold is seen in `view workload`'s volume line and by the node's report, not as R0112, until the lift.
- **Volumes while held** (read from the code, not run): nothing in the volume path reads the hold. The node's volume list comes from `volume_node` and references, so a held workload's volume stays in the Assign and can be adopted there (slice A1's adoption, not in this tree, acts on that list). `volume replace --empty` works while held: `volumeContents` runs before the hold is read, and fixes the volume again, empty, on the instance's node. Nothing runs to restore into it: a restore goes through a workload that is not held, the database in the plan's order (decision 8).
- **A plain stop is not a loop.** A plain stop is placed again at once only when the workload's history shows a hold written after the stopped generation was placed, so each one needs a person's changeset. Any other plain stop is a failure with backoff, such as a stop the node makes on its own at shutdown (the drain slice). A process killed from outside is reported `exited` with its code or signal and takes the failure path too.

### Assumptions for the owner

- A plain stop report (no exit code, no error) for a live workload is not a failure only when its history shows a hold after the generation was placed. Otherwise it is a failure with backoff. If another cause of a node stopping an execution is added, such as a drain, it is a failure until it gets its own branch. *New: for the owner to overturn; code.*
- A put that leaves `hold` out while the workload is held is refused (P0523), not accepted with the hold kept. *New: for the owner to overturn; design.*
- A held workload's outcome converges once nothing runs, not when the hold is committed. *New: for the owner to overturn; code.*
- R0113 replaces any open diagnosis rather than standing beside it. *New: for the owner to overturn; design.*
- The two new instance states, `held` and `done`, rather than a flag on `stopped`. *New: for the owner to overturn; design.*

### Sentences for the documents

- **ADR 0028 (evidence, outcomes and watches):** "A job's instance whose execution exits 0 is done: no failure is counted, nothing is restarted, and its outcome converges with the exit as evidence. A change that needs a new generation runs it again." And: "A held workload's outcome converges once no execution of it runs."
- **ADR 0017 (diagnoses are declared):** "R0113, the workload is held, replaces the workload's open diagnosis while the hold stands and ends `lifted`."
- **ADR 0030 (controllers):** "`controller:instances` reads a workload's `hold`: a held workload's instance leaves the node's set, is `held` once its stop is reported, and is placed again as a new generation when the hold is lifted."
- **docs/design.md, Workloads:** "A workload may be held (`hold: recovering`) while its data is restored: its instance is stopped with its stop grace, none is placed, its volumes stay where they are, and it is neither failing nor in backoff. Lifting the hold takes a changeset that sets `hold: none`, and its plan says what starts. A put that leaves `hold` out while the workload is held is refused (P0523), so applying the original declaration again does not lift it."
- **CONTEXT.md:** a new term, **Hold**: "A workload's field that keeps it stopped, with its volumes in place, while its data is restored. A held workload is not failing." _Avoid_: pause, suspend, scale to zero, cordon. **Job** gains: "A job whose process exits 0 is done and is not started again until its declaration changes."

### Invariants the step proves

- A held workload runs no execution and is placed nowhere until a changeset that names `"hold": "none"` lifts the hold; while held it counts no failure and has no backoff. A put that leaves `hold` out is refused, and writes nothing.
- A hold moves no volume.
- A plan of the lift writes nothing.
- A job runs once per generation that its declaration needs: an exit 0 ends it, a non-zero exit is retried with backoff.
- A release 6 store is refused by this build before anything is written (P0522).

### The feature-table sentence

"A workload can be held while its data is restored: one changeset stops it and its writer with their stop grace and keeps their volumes in place, `view workload`, `status`, `explain` and R0113 say held, since when and by whom, the original declaration applied again while held is refused, the lift's plan says what starts, and after the lift the writer goes on; a job that exits 0 is done and is not run again until its declaration changes (on the laptop with a fake node, and on a real node with gVisor sandboxes and a Pinned volume)."

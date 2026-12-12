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

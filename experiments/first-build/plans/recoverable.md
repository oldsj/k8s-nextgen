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

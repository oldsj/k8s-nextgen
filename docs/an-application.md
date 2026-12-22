# An application with data

After [the first page](getting-started.md), one household application with data: a to-do list, Vikunja, with its own Postgres, on volumes of the node, backed up off the machine, opened from another device, changed, upgraded, diagnosed, and brought back to yesterday.

> **This page describes the Go build, which is frozen.** The platform in Rust has nothing to install yet; this page is rewritten when it does.

> **This is a first draft, for release 13.** Two fresh agents, each given only this page and the first one, have walked it to its end on two clean test machines, on release 12 and on release 13, nine tasks with no hint and 36 commands each time; no person has. Its commands are copied from the build's scripts, hints and usage text. Sections 4, 5, 8, 10 and part of 9 have since run on real test machines through the build's harness, once each, with no command typed by a person. Each section starts with a box that says what has run on a real machine, what has run only against a stand-in node on a laptop, and what is not yet one command. Where something ran once, it says one run. The first build is a prototype that tests a design; do not put anything on it that you need to keep.

Each section needs only the sections before it, and you can stop after any of them.

Five words the tool prints on every page and that this page uses as it does. The glossary, `CONTEXT.md` in the public repository, defines them and every other term:

- **changeset**: a set of changes to objects, written as one unit; `apply` and `secret generate` each write one.
- **outcome**: what became of a changeset for each object it changed: converged, failed, superseded by a later one, or still progressing. `apply --wait` ends 0 only when every outcome converged.
- **placement**: the control plane's choice of a node for a workload's instance.
- **generation**: a number on an instance that goes up with each new placement, a restart included.
- **index**: a position in the store's log, such as `1.48`, where a changeset was committed or a read was made: the store's recovery generation, then the position.

## What you need

- The cluster from [the first page](getting-started.md), steps 1 to 3 at least. All the commands below run on that machine, in the folder that holds the unpacked bundle, unless a section says otherwise.
- A place for data on that machine: a second disk that holds nothing, or room on the system disk for a file.
- The application's declaration: four files, `app.ts`, `images.json`, `tasks.ts` and `tasks-upgraded.ts`. The bundle carries them in `nextgen/examples/tasks`, from `experiments/first-build/examples/tasks` in the public repository. Copy them into a folder `tasks` beside the bundle, where the commands below look for them: `cp -r nextgen/examples/tasks tasks`.
- For backups: a second machine to hold them, and a checkout of the repository on a computer that reaches it with `ssh`.
- For another device: a machine with a browser, `curl` and `openssl` that reaches the cluster's machine.

## 1. Data on a volume

> **Ran on a real machine:** `install --data DISK` and `install --data file:SIZE`, on test machines made for the run, each refusal below on real disks with every byte of the disk the same before and after. An independent check of the claim that install never writes to a disk that holds anything found it wrong for one kind of disk; the fix is in this release and was run on a fresh machine.
> **Only against a stand-in node:** nothing here.
> **Not yet one command:** nothing. Two limits: on a real disk larger than 16 GiB the reading times are computed, not measured; and `blkdiscard -z` has not been run by the build.

The install you ran gave the node no place for volumes. A workload that mounts a volume is then not started, and `apply --wait` ends with the node's line that names the command below.

Find the disk. `lsblk` lists the machine's disks; the one you give install has no partitions:

```sh
lsblk
```

Run the install again with that disk, as root, on the running cluster, with the disk's name in place of `DISK`:

```sh
sudo ./nextgen/install --data /dev/DISK
```

On a cluster that runs, only the node's agent restarts, and what runs keeps running. Install makes a volume group named `nextgen` on the disk and adds the packages `lvm2` and `restic`. Its summary has a line `data:` with the group and its size.

Before it writes anything, install looks at the disk and refuses one that holds anything it can see, and names what it found and where: a partition table, a filesystem or another signature, a mount, a volume group, a holder, or a byte that is not zero. It looks again just before its one write. What it reads:

- A disk of 16 GiB or less: every byte. On a test machine an 8 GiB disk took 2.7 s, one run.
- A larger disk: its first and last 64 MiB, a window at each place where ext4, xfs and btrfs keep copies of their metadata, and samples across the rest. Its `met` line says what it read and that the rest was not read.

Install proves only what it reads. Data that lies wholly between two samples of a large disk, or that is made only of zero bytes, is not seen. So a disk that ever held data is wiped first. This zeroes every byte, and all it held is lost:

```sh
sudo blkdiscard -z /dev/DISK
```

When content is the only thing in the way, install's refusal names that same command. To have install read every byte of a larger disk, as long as that takes:

```sh
sudo ./nextgen/install --data /dev/DISK --read-whole
```

A machine with one disk can give a file on the system disk instead, here of 8 GiB:

```sh
sudo ./nextgen/install --data file:8G
```

The file is `/var/lib/nextgen-data/volumes.img`. It shares the system disk's space, and its fate: when that disk is lost, so is the file. A unit, `nextgen-data.service`, attaches it at each boot.

`sudo ./nextgen/install remove`, and `remove --purge`, keep the volume group, every volume in it, the file, `lvm2` and `restic`, and say so.

## 2. A database beside it

> **Ran on a real machine:** the application as declared in `examples/tasks`, its server and Postgres, both in the Sandbox class, on a test machine with 2 GiB of memory, one run; a task written through its API was read back after both restarted. In a later run, also one, on the same size of machine with `install --data`, `apply --wait` rode out the server's first exits and ended with exit 0.
> **Ran on a real machine, beside the example:** three other public images, each in a tenant of its own, through the build's harness `scripts/shadow.sh`, one run each on a test machine with 4 GiB: a notification server with no data; a media request application with the plain `postgres` 18 image, a generated password and two volumes; and an object store with its files on a volume. Each started with `apply --wait`, answered, and the two with data kept a marker through a restart and through `backup now` and `volume restore`. Each needed a named change against its image's defaults, such as a user by number, a writable path as a volume, or a password read from a file into the variable the application reads. The harness also runs services together on one test machine and measures the whole: three small ones on a machine with 2 GiB left 1245 MiB of its memory available at rest, with the control plane and the agent using about 3% of one core between them.
> **Only against a stand-in node:** `apply --wait` ending 5 when R0102 is still open after `ready_within`.
> **Not yet one command:** a declaration cannot say "start after the database". The server starts before Postgres answers, exits once, and is started again.

`tasks/app.ts` declares two volumes, two workloads and a route:

- the volumes `tasks-db` and `tasks-files`, each `class: "pinned"` and `1Gi`: made on the node's volume group, on this node only;
- the workload `tasks-db`: Postgres 17 by digest, run as the user `70:70`, never root, with a memory limit of 384 MiB, its data on the volume `tasks-db`, and its password read from a file, `/run/secrets/db-password`, which its start command sets as the role's password at every start (section 8);
- the workload `tasks`: the Vikunja server by digest, as `1000:1000`, port 3456, 256 MiB, its files on the volume `tasks-files`, a call to `tasks-db` declared, so it reaches the database by that name and reaches nothing else, and both of its secrets read from files;
- the route `tasks`, at `tasks.home.internal`, with `certificate: "cluster"`, private and for the cluster's members, like the first page.

An image may be named by a tag or by a digest: of an OCI index, as `images.json` does, of a Docker manifest list, or of one platform's manifest. The node runs each. The three above ran before the node could run a Docker manifest list's digest, so the notification server is named by its tag.

The comment at the top of `app.ts` lists what it says that the application's own compose example does not. Every field a kind takes, with its type, is in the file that `sudo nextgen types --tenant root/home --out types` writes, `types/kinds.d.ts`.

The two secrets must be there before the workloads are applied, or plan refuses them. The cluster generates the values, and no one types or sees them:

```sh
sudo nextgen secret generate tasks-db password --tenant root/home
sudo nextgen secret generate tasks secret --tenant root/home
```

Apply it, and wait:

```sh
sudo nextgen apply -f tasks/tasks.ts --tenant root/home --wait
```

With `--plan` in place of `--wait`, apply prints the plan, the same as `nextgen plan -f` with the same arguments, and writes nothing; it has run against a stand-in node only.

The plan names the five objects. Until a backup target is declared (section 4), it warns for each volume, `warning[W0302]`, that its data will be on one disk only. On the test machine, from the apply, Postgres was ready in 19.4 s and the server in 28.4 s, each with its image's first pull, one run.

The server starts before Postgres answers, prints `Could not connect to db` and exits 1. That is R0102, a process that exits before it was ever ready. The node starts it again after its backoff; on the test machine it was ready about ten seconds after Postgres, with nothing done. On that run, before apply could ride it out, `apply --wait` ended at that first exit with `not converged` and exit 5, a failure that was not one.

Now apply rides it out: it prints one line for each exit, with the backoff and how long it will still wait, and waits until the workload's `ready_within`, 60 s here, counted from its first start. When a later start is ready it ends `converged`, exit 0, with a line saying how many starts it took. When R0102 is still open after that time, it ends 5. Every other diagnosis still ends the wait at once. On a real machine, one run, it rode out the server's exits and ended 0; the end at 5 has been shown against a stand-in node only. Ask where a workload stands now:

```sh
sudo nextgen view workload tasks --tenant root/home --field ready
```

`view` and `logs` need `--tenant root/home`; `apply`, `get` and `problems` take the tenant `home` when none is given.

## 3. Secrets

> **Ran on a real machine:** `secret generate` of the two secrets above, one run.
> **Only against a stand-in node:** nothing here.
> **Not yet one command:** nothing for reading them. `secret show` and `secret list` read the store only; they have run in the build's other scripts, not on this application.

A secret is a set of named fields. `secret generate NAME FIELD` writes a version with a value made by the cluster: it says `field password: generated, ...; shown to nobody; revealed: never`. A workload is given a field as a file in its sandbox, at the path its declaration names, and the application reads it through a `_FILE` variable, so no password is in an environment variable, a declaration or your shell.

What the cluster holds of a secret, with no value printed: its fields, each version, who wrote it, and which workloads run which version:

```sh
sudo nextgen secret show tasks-db --tenant root/home
```

And every secret of the tenant:

```sh
sudo nextgen secret list --tenant root/home
```

Only `secret reveal` prints a value, and `secret show` says whether anyone ever has. Every secret is encrypted in the store under the root key, which `/etc/nextgen` holds: section 4 says to keep a copy of it off the machine.

## 4. Backups

> **Ran on a real machine:** one run, on two test machines with the application up: the storage, made by `backup-target.sh target up` on a clean second machine; `nextgen backup target set`, after which each volume's first backup was at the target within 12 s, with no value of the credential in the command, its output or the store's log; the store's own backup at its next run, started by hand; `backup list`, with and without `--volume`; and a target on the cluster's own machine refused. On release 13, on two test machines, mostly one run each: both volumes backed up as one set, frozen 272 to 330 ms; `backup list` naming the set on one line; `backup now` of the set, done in 8 s; `backup now --store`, in 5 s with no `systemctl` typed; and `backup now` refused while the workloads are held. A lost machine recovered from such backups has run on real machines in earlier releases.
> **Only against a stand-in node:** nothing more.
> **Not yet one command:** the storage is made by a script from a checkout, not by a command of the cluster. After the first, a volume's next backup comes at its `backup_every`, one hour unless it declares one. To have backups sooner or less often, declare a period on the volume, as below; `nextgen backup now` takes one at once.

Until a backup target is declared, a volume's data is on one disk, on its node, and so is the store's own backup.

**The storage.** A backup target is a restic REST server on another machine, never on the cluster's own. From a checkout of the repository, on a computer that reaches that machine with `ssh`, this makes one: rest-server 0.15.0, append-only, so the cluster may write and read its backups and may not delete them, over HTTPS under its own small authority. Give the ssh name of the storage machine in place of `STORAGE`, and in place of `NAME` the name or IPv4 address the cluster reaches it at:

```sh
BAK_TARGET_SSH=STORAGE experiments/first-build/scripts/home-trial/backup-target.sh target up --dir ~/nextgen-target --name NAME
```

It shows what it will change and asks you to type `yes`; with `--yes` it does not ask. The folder `~/nextgen-target` on your computer then holds `credential`, one line `USER:PASSWORD` that the cluster writes with, and `ca.pem`, the authority of the storage's certificate. Keep that folder: the credential's only other copy is on the cluster. The storage answers at `https://NAME:8000/cluster`.

**The target.** Copy `credential` and `ca.pem` to the cluster's machine, beside the bundle, with `credential` readable by you alone (`chmod 600 credential`). Then, as root on the cluster's machine:

```sh
sudo nextgen backup target set --address https://NAME:8000/cluster --credential credential --ca ca.pem
```

It refuses an address that is this machine. It tries the storage from this machine with the credential, unless `--no-check`. It puts the credential in the secret `backup-target` in the root tenant without printing it, prints the plan of the target's declaration, writes the store's own backup settings, and applies. Its last lines: every volume that does not say `backup: off` is backed up there now, and then at its own period, every hour by default; the store's own backup goes there at its next run, within the hour, and `sudo systemctl start nextgen-backup.service` runs it now; and three things to keep off this machine, for when it is lost: the root key, `/etc/nextgen/secrets.key`, without which no backup opens; your declarations, the files you applied; and the target's address, credential and authority.

**What is there.** Each volume's backups, newest first, read from the storage with the install's own credential and keys:

```sh
sudo nextgen backup list --volume tasks-db --tenant root/home
```

With no `--volume`, one line for the store's own backups and one for each volume of the tenant, each with its newest backup and its age. A volume with none yet reads `no backups yet`.

**A backup set.** Volumes of one tenant whose workloads are joined by declared calls are backed up together, as one backup set: here the server's files and the database, because the server declares a call to `tasks-db`. The node freezes the set's volumes for a moment, about a quarter of a second for these two on a test machine, takes a snapshot of each, and lets them go: every backup of the set carries one time and holds the data of that instant. `backup list` and `volume restore` name the set. A set runs at the shortest period among its volumes, and the plan of a change that moves that period names the other volumes whose runs change with it.

**Sooner than an hour.** `sudo nextgen backup now tasks-db --tenant root/home` takes a backup now of the volume named and of every volume backed up with it, waits, and prints each backup's identifier and its time, which is after the ask. It exits 0 when done, 1 when a run failed, 2 when refused, and 6 when its wait ended first, after 10 minutes by default (`--timeout`). It is refused, and nothing is ordered, when no backup target is set, and when the workloads that mount a volume are held, as they are during a restore. The ask is held in the control plane's memory and changes nothing declared: if the control plane restarts while the command waits, the command asks again. `sudo nextgen backup now --store` does the same for the store's own backup. Beyond that, a volume is backed up every hour, and 336 good backups of it are kept, two weeks of them at that period, unless it declares its own: `backup_every`, at least one minute, and `backup_keep`. In `tasks/app.ts`, for a backup of the database every 15 minutes:

```ts
const dbData = volume("tasks-db", { class: "pinned", size: "1Gi", backup_every: "15m" });
```

Apply the file again. Until a volume has a backup at or before the time you want, section 10 cannot bring it back to that time.

## 5. From another device

> **Ran on a real machine:** one run, a headless Chromium on a second machine running Ubuntu: the device fetched the root from the real gateway on port 80, and its fingerprint was the one `authority root` printed on the node; a fresh browser profile that trusted it loaded this application by its name over HTTPS with no warning, was shown a code, and after the admit went on to the application by itself; a second profile that typed the first one's code was not signed in; the application was used through the browser, an upload of 5 MiB and its download included; and after the node was rebooted the same profile opened the application with no command. In an earlier run the same browser refused a certificate the cluster's root signed for a name outside `home.internal`.
> **Only against a stand-in node:** nothing here.
> **Not yet one command:** the device finds the names by a line in its hosts file, and the root is added to the browser by hand. No other browser, desktop system or phone has been tried.

On the cluster's machine, the address the device must reach:

```sh
sudo nextgen get gateway home --tenant root --field address
```

On the device, one line in its hosts file, with that address in place of `ADDRESS`. It names the application and the sign-in host, since the browser is sent there first:

```sh
echo 'ADDRESS tasks.home.internal sign-in.home.internal' | sudo tee -a /etc/hosts >/dev/null
```

The gateway serves the cluster's root on port 80 at `/.nextgen/root.pem`, and the plan of the route printed that address and the root's fingerprint. On the device, fetch it, and print its fingerprint:

```sh
curl -o root.pem http://ADDRESS/.nextgen/root.pem
openssl x509 -in root.pem -outform der | sha256sum
```

On the cluster's machine, the root's fingerprint as the cluster holds it is in the line this prints, after `sha256:`, before the certificate itself:

```sh
sudo nextgen authority root
```

Compare all 64 characters. Trust the file only if they are the same. The fetch is plain HTTP, so anyone on the way can hand the device another file; the fingerprint read on the cluster's machine, over a connection you already trust, is the only defence against that, and a reader who skips the comparison trusts whatever the network gave them.

Chromium on Linux trusts a root added to the user's own certificate store, `~/.pki/nssdb`, with `certutil` from the package `libnss3-tools`. This makes the store only when `~/.pki/nssdb/cert9.db` is missing, since `certutil -N` on a store that exists asks for the store's password, and with no terminal asks again without end:

```sh
sudo apt-get install -y libnss3-tools && mkdir -p ~/.pki/nssdb && { [ -f ~/.pki/nssdb/cert9.db ] || certutil -d sql:$HOME/.pki/nssdb -N --empty-password; } && certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n home.internal -i root.pem
```

Open `https://tasks.home.internal/`. The browser is sent to the sign-in host, which shows a code and loads itself again every five seconds. On the cluster's machine, admit it, with the code in place of `CODE`:

```sh
sudo nextgen sign-in admit CODE --yes
```

On the test device the browser went on to the application's login page by itself, 2 s after the admit, one run. With the root taken out of the store, the browser refused the sign-in host's certificate with `ERR_CERT_AUTHORITY_INVALID`.

What trusting the root hands over: in that browser the cluster can vouch for any name under `home.internal`, so whoever controls the cluster can serve a page there that shows no warning. It hands over no other name: the same browser refused a certificate the root had signed for `outside.example.com`, with `ERR_CERT_INVALID`. That is one browser on one run.

The cluster's sign-in only lets a member's browser reach the application. Vikunja then asks for its own account. As declared, `VIKUNJA_SERVICE_ENABLEREGISTRATION` is `"true"`, so the login page offers to make one.

## 6. Change a setting

> **Ran on a real machine:** nothing of this section, for this application.
> **Only against a stand-in node:** a plan that names each changed environment value, `apply --plan`, and `apply --wait` counting readiness from the generation the change placed.
> **Not yet one command:** nothing.

Once your account is made, close registration. In `tasks/app.ts`, change the line `VIKUNJA_SERVICE_ENABLEREGISTRATION: "true",` to `"false"`, with any editor. See what would change, with nothing written:

```sh
sudo nextgen apply -f tasks/tasks.ts --tenant root/home --plan
```

The plan prints, under `workload tasks`, the value that changed, its old and its new value, and its effect: `restart`, which stops the instance and starts it again, as its next generation, on the same node and the same volume. Then apply it:

```sh
sudo nextgen apply -f tasks/tasks.ts --tenant root/home --wait
```

It prints the same plan, commits, and waits for that generation: `generation N, placed by this change, started`, then ready.

## 7. Upgrade

> **Ran on a real machine:** pulling a new image before the running instance is stopped, with a small page and a volume, not this application, one run: through an image change the page did not answer for 1.7 s, and for 4.9 s before this release. An image that cannot be pulled, one run, as below. `skopeo inspect` of Vikunja 2.8.0.
> **Only against a stand-in node:** the plan's two digests, and `apply --plan`.
> **Not yet one command:** nothing. Not run: this application upgraded from 2.7.1 to 2.8.0, with the database migration its server makes at its first start.

The new release's digest, from the registry, on the cluster's machine (install added `skopeo`):

```sh
skopeo inspect --no-tags docker://docker.io/vikunja/vikunja:2.8.0 --format '{{.Digest}}'
```

That digest may be an OCI index's or a Docker manifest list's, as most images on Docker Hub are; the node runs either, though until a change after release 13 closed it refused a Docker manifest list with R0109. `tasks/images.json` holds that digest as `upgraded`, and `tasks/tasks-upgraded.ts` declares the application with it. See the change first, then apply it:

```sh
sudo nextgen apply -f tasks/tasks-upgraded.ts --tenant root/home --plan
sudo nextgen apply -f tasks/tasks-upgraded.ts --tenant root/home --wait
```

The plan prints the old digest and the new one, and says what a tag does not record. On the apply, the node then prepares the new instance beside the running one: it checks the secrets and files, pulls and unpacks the image, and checks the user. Only then is the running one asked to stop, and the new one starts on the volume once the old one has ended, so one instance at a time writes to it. The application does not answer during that hand-over, not during the pull. An independent check of the hand-over found that a generation replaced or held just as it took over could still start on the volume for a moment, with never two writers; that is fixed in this release.

When the image cannot be pulled, R0101 opens and `apply --wait` ends with exit 5. The old instance answers while the pull fails, and is stopped after it, as before this release, so the application is down until you apply a digest that pulls, such as `tasks/tasks.ts` again.

What runs now, by digest:

```sh
sudo nextgen view workload tasks --tenant root/home --field image_digest
```

It shows the digest of the image for this machine's platform, not the multi-platform digest the declaration names: on the test machine `sha256:3a848c…` for 2.7.1, where `images.json` names `sha256:f7dc84…`. `sudo nextgen view workload tasks --tenant root/home`, with no `--field`, prints both: the digest that runs on its image line, and the reference declared on the line under it, with a word on why they differ when they do. Both digests have been printed on a real node, for an image named by a Docker manifest list's digest (`scripts/image-list.sh`, one run); the word on why has been shown against a stand-in node only.

## 8. Rotate a password

> **Ran on a real machine:** one run, the one command below on this application with real Postgres: both workloads restarted, the application read and wrote after it, and Postgres refused the old password; no value of either version was in the command, its output, either instance's output or a file outside an instance; and the database's volume put back as it was before the rotation took the present password. With the password step taken out of the database's start command, the server was refused by Postgres after the rotation.
> **Only against a stand-in node:** the plan with `--plan`, as below, and the old version kept.
> **Not yet one command:** nothing. An independent check of the claim that no value is shown is still to come.

`secret generate` writes a new version of a secret and restarts every workload that runs it, in one changeset. For the database's password, which both workloads run, plan first:

```sh
sudo nextgen secret generate tasks-db password --tenant root/home --plan
```

It names the workloads that would restart and the version each would run, says the old version would be kept, and ends by saying nothing was written. Without `--plan` it does it:

```sh
sudo nextgen secret generate tasks-db password --tenant root/home
```

Its last lines name each workload restarted and the version it now runs, and the version kept, with its value, and the command that destroys it once nothing runs it, `nextgen secret destroy NAME --version N --tenant root/home`. The server's own secret, `tasks secret`, is rotated the same way and restarts only the workload `tasks`.

What makes this the whole rotation: Postgres keeps its own copy of the password in its data, and the image reads the password file only when it first makes that data. So the database's start command in `examples/tasks/app.ts` sets the role's password from the secret's file at every start, before it serves, and a start that cannot set it exits 1 and serves nothing. A database declared the compose example's way would keep the old password after the command, and the server, given the new one, would be refused.

A password you choose by hand with `secret set` that has the shape of a Postgres password hash, `md5` and 32 hex digits or a whole SCRAM verifier, is stored by Postgres as that hash and not as a password, so the application is locked out until the next rotation; `secret generate` cannot make one.

## 9. When it is broken

> **Ran on a real machine:** `view workload` and `nextgen problems` for this application, one run each.
> **Ran on real machines, release 13:** R0119, twice: the server's call to its database removed in a change that also starts the server again, and `nextgen problems` named the removed call, its changeset, its writer and its time within 12 and 13 s; with the call declared again the diagnosis ended and the application served. With the call removed and nothing else changed, the server is not started again and keeps the connection it holds, and nothing opens: R0119 sees a removed call only once the workload fails.
> **Only against a stand-in node:** `changesets`, `diff` and `plan -f` finding a removed call, one run each.
> **Not yet one command:** a diagnosis for a declared call that a changeset removed. `explain` and `logs` have run in the build's other scripts, not on this application.

What is wrong now, in the tenant:

```sh
sudo nextgen problems
```

It prints one line for each open diagnosis, oldest first: its code, the object, since when, its first line, and its help. It exits 0 with `no problems in root/home: no diagnosis is open`, and 5 when any is open.

Where one workload stands and why, with its diagnosis if one is open:

```sh
sudo nextgen explain workload tasks --tenant root/home
```

What its process printed last:

```sh
sudo nextgen logs workload tasks --tenant root/home
```

Every field of where it stands, the instance, its generation, its node, ready or not, and the digest that runs:

```sh
sudo nextgen view workload tasks --tenant root/home
```

**What changed, and who changed it.** Every changeset written to the tenant, oldest first, one line each: its identifier, the index it was committed at, how many changes it made, and by whom:

```sh
sudo nextgen changesets --tenant root/home
```

What changed between two of those indexes, object by object and field by field, old value and new, in the plan's form:

```sh
sudo nextgen diff --from INDEX --to INDEX --tenant root/home
```

To see a change someone else made since you last applied, plan your own declaration against what runs: whatever the plan would change back is a change you did not make. Against a stand-in node, after a changeset removed the server's call to the database, `diff` across that changeset printed, in part:

```text
~ workload tasks 01a26fa3-956c-7188-a1f4-0c90269c62b0
    calls (field 4): ["tasks-db"] -> []
```

and `plan -f` of the declaration that declares the call:

```text
    calls (field 4): [] -> ["tasks-db"]    live: applies without a restart
```

A call removed by a changeset is diagnosed once the server fails: when the server is started again after the removal and fails, `nextgen problems` shows R0119 in place of the start's own diagnosis. It names the database, the changeset that removed the call, who wrote it and when, and what is failing, and its help says how to declare the call again. It says what changed since the server last worked, not that this is why it fails, and it can name a removal that is not the cause. While the server stays running and ready nothing opens, though its requests to the database are dropped: the diagnosis is made from the store, and nothing on the node tells it that the server tried to reach the database. Applying your declaration again puts the call back.

## 10. Bring back yesterday

> **Ran on a real machine:** one run, `nextgen volume restore` of both volumes to an RFC 3339 time: a row deleted after the time was back, a row written after it was gone, a file in the second volume had the bytes it had then, Postgres started on the data with no command, and the copy that was there was set aside on the node. The gap between the two volumes' backups was 4 to 5 s. On release 13, on two test machines: both volumes brought back from one backup set, taken while a writer appended a counter to a file in each, and the two counters came back equal; and one volume named alone refused with nothing written. After release 13, on one test machine with a volume of the script's own: a restore with no room said so at once and went on once `nextgen volume aside remove` removed a copy set aside.
> **Only against a stand-in node:** the plan's other cases, the other refusals, and a run killed part way and run again. Not run on a machine: `--from` with a span or with a backup's identifier.
> **Not yet one command:** nothing, given backups at or before the time: it needs section 4, and a backup is taken only when the target is set and then at each volume's `backup_every`. An independent check of the claim that a restore loses nothing but the writes after its time is still to come.

First, the backups there are to go back to, each with its identifier and time, newest first:

```sh
sudo nextgen backup list --volume tasks-db --tenant root/home
sudo nextgen backup list --volume tasks-files --tenant root/home
```

Then both volumes back as they were at a time those lists cover, plan first, with the time in place of `TIME`:

```sh
sudo nextgen volume restore tasks-db tasks-files --tenant root/home --from TIME --plan
```

`--from` takes a time, in RFC 3339, such as `2026-12-12T09:30:00Z`, or as `YYYY-MM-DD HH:MM` in local time; a backup's identifier from `backup list`, or 8 or more of its first characters; or a span such as `24h`, for that long ago. On the machine it was given an RFC 3339 time. A span reaches back only as far as the backups do: on an install younger than a day, or one whose target was set less than a day ago, `--from 24h` asks for a time before the oldest backup and is refused. The application's two volumes are backed up together, as one backup set with one time, because its server declares a call to its database. For a time, the restore takes the newest set the store recorded at or before then that holds a backup of every volume named, and the plan says `one instant` and names the set; it names any newer backup of one volume taken alone, which it does not take. With no such set, each volume takes its own newest backup at or before then, and the plan says `NOT one instant`, with each time and the gap. Naming one of the two volumes is refused, with the other's name, and nothing is written; `--only` restores it alone, and the plan then says the two will be from different instants. `sudo nextgen backup list --tenant root/home`, with no `--volume`, lists the backups by set, newest first, and marks a backup the storage holds that the store did not record: a restore cannot choose that one. A backup's time, here and in `backup list`, is read just before the node takes the volume's snapshot, so every write at or before it is in the backup, and a write in the moment after it may be too. The plan prints, for each volume, the backup and when it was taken, and that every write after then is lost; the gap between the two volumes' backups; each workload that stops, and that it is held while the restore runs; where the present copy is set aside, never deleted; and `nothing is written: this is the plan (--plan)`. A reader's credential may see the plan and may not run it.

Without `--plan` it does it:

```sh
sudo nextgen volume restore tasks-db tasks-files --tenant root/home --from TIME
```

Five steps, each one changeset or one wait, each printed: the workloads that mount the volumes are held; the volumes are taken out of their mounts and deleted, and the node sets each present copy aside; each is declared again under its name, made from the backup chosen, with the mounts put back, still held; it waits until each is made from that backup; and the hold is lifted. No backup is ordered between the hold and the lift. A restored volume is a new volume with the same name, and its backups stay in the same repository. A workload that declares files keeps them through the restore: each file's path, mode, owner and SHA-256 are what they were, shown on one test machine for one volume and for a backup set of two.

It exits 0 when restored, 2 when refused, and 6 when a wait ended first, after 30 minutes by default (`--timeout`). Stopped part way, the workloads stay held, and the same command run again finds where the restore stood and finishes it. If a restore was interrupted, run the same `nextgen volume restore` command again, and do not lift the hold by hand, though `nextgen problems` shows it as R0113, whose help says to: that starts the workloads without their volumes. One restore of a volume runs at a time: while one is under way, another `volume restore` that names any of its volumes with a different `--from` is refused, exits 2 and writes nothing, and names the restore under way and its backup; the same command with the same `--from` finishes it. There is one window where that does not hold, found by an independent check on two machines: between a restore's delete of the volumes and its declaring them again, nothing in the store names the backup it chose, so a second restore to another time started in that moment takes over and the first is the one refused. One of the two still ends refused, both volumes come from one backup set, and nothing is lost; do not start two restores of the same volumes at once. After a restore, `plan -f` of your own declaration shows no change to the volumes: the backup a volume was made from is how it was first filled, and it stays recorded once the volume is made.

What a restore does not bring back, which the plan lists under `not brought back`, with only the lines that apply. Writes after each backup's time are lost. Declarations are not restored: every volume, workload and secret stays as it is declared now, so a size, a backup period, an image or a command changed since the backup stays changed. A secret stays at the version each workload runs now, but a copy of it kept inside a volume comes back as it was: Postgres keeps its own copy of its password in its data, so a restore to before a rotation brings the old password back inside the data while the secret stays at the new version. The example's database sets its role's password from the secret's file at every start (section 8), so the two agree again when the hold is lifted; a database without such a step keeps the old password, the server given the new one is refused, and you must set the database's password from the secret yourself after the restore. Volumes not named in the command stay as they are, though a workload that mounts one stops with the restore. And what the application keeps outside its volumes, or sent elsewhere since the backup, is not brought back.

Nothing removes a copy set aside by itself. The restore's last lines say where each is, a logical volume named `ngv-aside-...` in the group `nextgen` on its node, and the commands that list and remove them there. It is kept until you remove it, and it takes the volume's whole size from the node's volume group: each restore of this application keeps 2 GiB there. On the node, `sudo nextgen volume aside list` prints each copy set aside, oldest first, with the volume and tenant it was, when it was set aside and its size, and the room free in the group. `sudo nextgen volume aside remove NAME...` removes the copies named, and `--older-than 7d` those set aside longer ago than that; each prints what it removed and the room now free, and `--plan` prints what it would remove and removes nothing. It removes only a copy set aside: a logical volume in the node's group named `ngv-aside-` and a volume's identity, that LVM says is a plain logical volume not open, and whose identity the store holds as no volume that is live or being deleted. Anything else is refused with the reason, and when one name given is refused nothing is removed. When the group has no room left, a restore waits, and it says so at once, in the node's words, with the room free and the room needed and the two commands; once a copy is removed it goes on by itself. `view volume` and `nextgen problems` do not show that wait. On one test machine with an 8 GiB disk and a volume of 2 GiB, the third restore said there was no room 1 s after it declared the volume again, and finished 4 s after `volume aside remove` took the oldest copy, with no other command. The same command refused a live volume's logical volume, a copy made by hand with a live volume's identity, and a name not on the node, and removed nothing.

## Measured walks

A fresh agent with no terminal, given only this page and the first one, walked the page's nine tasks once on two clean test machines of release 12: install, the application with its data and backups, sign-in from the other device, use, a setting changed, an upgrade, a password rotated, two breaks found and repaired, and a deleted project brought back. All nine were done by the harness's own check, with 36 commands, 4 files written, no retry and no hint, in about 13 minutes. What cost it most: no way on the page to see a change before making it and to find what changed, which the page now gives (`apply --plan`, and "What changed, and who changed it" in section 9); how often to back up, which the page left to the reader; and no list of what a restore does not bring back, which the plan of a restore now prints. One walk, one agent, one machine size; no person has walked it.

## What it costs

These figures come from one machine of the documented size, 2 CPUs and 2 GiB, measured once in ten-minute states under a made-up load, on release 12. With nothing declared, the install leaves 1.5 GiB of memory free and used about 5% of one core, almost all of it the store polling its log every millisecond; that was the largest cost the build could avoid. It is fixed since: the store wakes when something is written, and on one machine of this size with the first page's example the server at rest went from 5.5% of one core to 0.4%. The cost of the fix: a read or a write under light load answers about half a millisecond to a millisecond later at the median. The figures below were measured before the fix. The to-do application with its database leaves 1.28 GiB free at rest and 1.24 GiB under one person's use. With four small services beside it, 1.2 GiB is free. The application's server uses about 0.3 GiB and its database about 0.15 GiB. A backup of both volumes takes 4 to 7 s and needs about 70 MiB more memory while it runs. Measured again on release 13, once at rest and once after writes, with both volumes backed up together every hour: a run took 8 s from the ask to both backups at the target; both volumes were frozen for 281 and 289 ms, so a write to either waits that long once an hour; the backup program's largest memory was 56 MiB at rest and 71 MiB after writes; the run read the database's whole volume, about 50 MiB here, and added 1.5 MiB at the target at rest and 4.8 MiB after 200 new tasks of 800 bytes each, with under 1 KiB for the files volume; and each volume's snapshot is given a tenth of the volume's size from the volume group while the run reads, 104 MiB for a 1 GiB volume, of which almost none was used. At 336 backups kept, the target holds two weeks of what each hour changed. On disk, the images and their unpacked copies take about 0.9 GiB for seven images, the application's volumes 87 MiB with the generated data, and the install's own store under 6 MiB. Restarting the server, the agent or the gateway leaves no request unanswered that a probe every 3 s can see. Changing a setting or upgrading the application's image costs at most one unanswered probe, 3 s. Rebooting the machine costs 18 s.

Two more costs the build could avoid, not fixed: an image's downloaded layers are kept beside their unpacked copy (319 MiB beside 601 MiB here), and each sandbox has its own supervisor process (about 44 MiB for six). Not measured: growth past ten minutes, a second run, another machine size, an outage shorter than 3 s.

# Build log: shadowa, a first track of public images through the harness

The aim, as in shadow0: a public service is run from its real image on a test node, in the Sandbox class, with generated data and no credentials, and gets one row. This slice ran fifteen through `scripts/shadow.sh`, unchanged. The services, their declarations and the rows stay outside the repository.

Base commit `0cfd320`, release 13. No code, script, seed or protocol change. Two test machines: the node 4 GiB and 2 CPUs, the backup target 2 GiB and 2 CPUs.

## Results

By each folder's last row: **12 run with a named change, 2 fail at (d) on one defect of the build, 1 blocked.** Every image was declared by digest, among them Docker manifest lists, which the node refused before the image fix and now runs. Memory at rest went from 14 MiB for an exporter to about 1 GiB for a server on the JVM; most took under 65 MiB.

What the services needed against their images' defaults, by kind of change, counted over the fourteen declared:

- **A user by number: 14.** Most images declare root or no user, which the node refuses, and ran as a user the image names or as 1000.
- **A writable path as a volume: 10.** Every service with data.
- **A config file as a declared file: 4,** most of them for a listener on `::`.
- **A listen address by flag or variable: 2.**
- **A secret through the image's own `_FILE` variable or `file://`: 3.** None needed a shell to read one.
- **Outside names: 3.** `internet` alone was tried first and is not enough: below.
- **A smaller worker count and limit: 1.** Four web workers were killed at a limit of 1 GiB 75 s after start (R0106); one worker and 1.5 GiB ran.

## Defect of the build found

**`volume restore` is refused for a volume whose workload declares a file.** The hold puts the workload back as stored, and as stored its declared files carry `content` and `size`, which admission refuses from anyone but the turn (P0409). So nothing restores such a volume. Two of the fourteen met it at (d), and any workload with a config file and a volume will. The cause, by reading: `workloadPut` in `internal/cli/volumerestore.go` copies every stored field into a put; `checkShapes11` in `internal/admission/shapes11.go` refuses a put of a workload whose files set `content` or `size`.

The smallest reproduction, on the node, in a tenant of its own:

```ts
const v = volume("v", { class: "pinned", size: "64Mi" });
workload("w", {
  image: IMAGE, // any small image with a shell, by digest
  user: "1000:1000", command: ["sh", "-c", "exec sleep 2147483647"], memory: "64Mi",
  files: [{ path: "/etc/repro.txt", text: "one\n" }],
  mounts: [{ volume: v, path: "/v" }],
});
```

`nextgen apply -f repro.ts --wait`, `nextgen backup now v`, then `nextgen volume restore v --from ID` exits 2:

```
volume restore: refused: the hold: error[P0409] w.files[0].content: a declared file's content is set from its text or base64 when its content is stored, never by a person
  help: give the file's text or base64, and leave content and size out; error[P0409] w.files[0].size: ...
nothing was written
```

The same declaration with the `files` line taken out restores, exit 0, and the hold is lifted. Nothing was written by the refused restore, so no data is lost; the volume simply cannot be brought back from its backups by this command.

## Limits of the build met, not defects

- **`internet` alone reaches nothing by name.** The node's resolver answers only names a workload declares, and only to a workload that declares one, as design.md says. A proxy with `internet` on 443 started, then timed out on every lookup and answered 404. With its two names declared it ran every step. Almost all software reaches the internet by name, so `internet` is useful only beside the names.
- **No step before a server on its own volume.** One server exits with `no such table: config` until its `migrate` command has run on its database, and its image has no shell to run both. A job that runs `migrate` on the same volume is refused at plan: a pinned volume is attached by one workload (R0302). It is blocked.
- **A full volume group is named as a missing volume.** One service's second run never started: the diagnosis was R0112, "node node-1 reports its pinned volume NAME missing"; the agent's journal said the group had 764 MiB free and the volume needed 1024. The application page already says that only the journal says why.

## Limits of the harness met

- **(b) is HTTP only.** A service that speaks its own protocol on TCP declares no answer, and the row says (b) not asked.
- **The cleanup does not delete the volumes' data.** A deleted volume is set aside on the node, as a restore's present copy is, and nothing removes either. After seventeen rows nineteen copies filled the 16 GiB group and the next start waited for room. Between services, on the test node only, they were removed by hand with `lvremove`. The harness's own header says the data goes with the volumes; it does not.
- **(a) passes on a start that does not last.** One service's first run passed (a) and was killed at its limit within the next minute; (b) then failed.
- **A folder run again appends a second row.** The rows file keeps every row; the last for a folder is the one that counts.
- The image kind column calls a Docker manifest list an "index digest". `ref` says which.

## Not run, or not verified

- One run of each service, one machine size, one network. Memory is one reading after 60 s idle.
- The file marker is written by the node into the volume's folder, not by the service: it shows the volume across a restart and a restore, not that the service reads it.
- Services that speak their own protocols were not spoken to in them.

## For the rewrite

- A restore that rewrites a workload must carry what the system itself stored, not replay it as a person's write. Any field the system fills on write needs the same care in every command that puts an object back.
- A one-shot step before a server, on the server's own volume, is a common shape (database migrations) that the build cannot declare.
- A refused restore writes nothing (seen), and a restore of a set brings every member back to one backup.

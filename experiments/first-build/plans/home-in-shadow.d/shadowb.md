# Build log: shadowb, a second track of public images through the harness

The aim, as in shadow0: a public service is run from its real image on a test machine, in the Sandbox class, with generated data and no credentials, and gets one row. A service that needs a subsystem the build does not have gets a blocked row. The service folders and the rows stay outside the repository.

Base commit `0cfd320`, release 13. No code, script, seed or protocol change. One test machine of 2 GiB and 2 CPUs, its own backup target: `backup-target.sh target up` refuses a machine that holds an install and `nextgen backup target set` refuses a loopback address, so the target was made by hand on the loopback, as `scripts/restore-room.sh` makes one.

## Results

Every service that was run passed in its last row, ten in all; those with data kept a marker through a restart and through `backup now` and `volume restore`. What they needed:

- **The application's own binary as the command,** for an image whose s6-overlay init refuses a `/run` owned by root. The build has no tmpfs mount.
- **`HOME` and the XDG folders inside a volume,** where the software writes below its home folder.
- **A setting that turns on IPv6,** or a listen address changed from `0.0.0.0` to `::`.
- **A user by number, and each path with data a volume.**

What blocks a service altogether on this build, by gap: UDP, a device, an exit, a privilege the class refuses, a registry credential, and a credential of an outside service. Some services run only as a core without one of these; their row says so in a change line.

## Found

- **Set-aside volumes fill the node.** A deleted volume's logical volume is renamed `ngv-aside-<id>` "for a later purge", and so is the volume a restore replaces; at this base no command removes either (`nextgen volume aside remove` came later, on main). The harness deletes each service's volumes, so each 1 GiB volume it ran left 2 GiB set aside: after the first seven runs that held volumes, 15 set-aside volumes, 1020 MiB free of 16 GiB, and the next service's volume was not made. The harness's header says the volumes' data is deleted with them; it is kept. Between runs, with no shadow tenant holding a live volume, they were removed by hand with `lvremove -y`, without `--force`.
- **R0112 says "missing" when the node has no room.** Reproduction on the node with 16 GiB free: one workload of any image with a mount of `volume("big", { class: "pinned", size: "20Gi" })`, `nextgen apply -f FILE --tenant T --wait`, exit 5. The diagnosis: "error[R0112] idle is not started: node node-1 reports its pinned volume big missing", with the help "the volume's data is not where the node keeps it; check the node's volume group". The instance's last line says what is so: "no room to make it: the volume group nextgen has 16380 MiB free, and the volume needs 20480 MiB; nothing was made, and this node tries again every 2s until there is room". The probe's objects were deleted after.

No defect of the build stopped a service.

## The harness's limits met

- `setup` cannot make the node its own backup target: `target up` refuses a machine with an install, and `backup target set` refuses a loopback address. What it would need: a form that runs the target on the node's loopback and declares it by a changeset, as `scripts/restore-room.sh` does, when `SHADOW_TARGET_SSH` names the node.
- The cleanup leaves set-aside volumes, above: a long run of services needs them removed after each, which on main `nextgen volume aside remove` can do.
- A second run of a folder appends a second row; the first stays. A table of services needs the last row of each folder.
- A blocked folder needs a node, since its row is written there.
- Two runs at once on one node would rewrite the node's copy of the script while the other reads it; runs were kept one at a time.
- (b) checks one HTTP status and text; a sign-in redirect counts as an answer. No service in this track needed TCP alone.
- The file marker is written by the node into the volume's folder, as in shadow0: it shows the volume's data through a restart and a restore, not that the service reads it.
- A service whose real use is blocked but whose core runs gets the verdict "runs with a named change", with a change line that starts "blocked:"; the verdict column does not say the run was partial.

## Limits

- One run of each service, one machine size (2 GiB, 2 CPUs), one network. Memory is one reading of the sandbox cgroup's `memory.current` after 60 s.
- No outside was declared: nothing fetched anything, so no download, update check or index was tried.
- Users by number were the harness's choice where the image declares root, and guessed for one image whose user is named.
- No independent check: the slice makes no security, isolation or data-safety claim.
- No sub-step was added, so there was nothing new to break.

## Decisions, each new: for the owner to overturn

- Code: the node is its own backup target, on loopback, declared by a changeset past `backup target set`'s refusal, as `restore-room.sh` does; the backups are on the same machine, which only a test node may do.
- Code: set-aside volumes were removed by hand with `lvremove` between services, on a node whose build has no command for it.
- Design: a service whose real use needs a missing subsystem but whose core runs is run, and its row says what is blocked in a change line, not in the verdict.

## For the rewrite

- s6-overlay images refuse a `/run` owned by root as a non-root user; their application's own binary, started as the image's run script starts it, ran in every case tried here. A tmpfs mount owned by the workload's user would let such an image run as published.
- A node that keeps every deleted or replaced volume needs a removal that a person or a policy runs, or a test of many services fills it within the hour.

## Sentences for the ADRs and CONTEXT.md

None needed. R0112's words for a volume that cannot be made, above, are for whoever next touches the volume diagnoses.

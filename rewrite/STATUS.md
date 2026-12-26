# Where it stands

**Paused on 26 December 2026.** Nobody is building. Nothing on `main` is half done. The plan is [PLAN.md](PLAN.md), and this page only says where in it the work stopped.

## What works

- **M1, one machine and one command, is shown.** A person who was given only the two pages, [getting-started.md](../docs/getting-started.md) and [an-application.md](../docs/an-application.md), got from a clean machine to an application with a database behind a sign-in. The whole set of checks passed on amd64 and arm64 on 26 December.
- **Of M2, trustworthy with data, on amd64 and arm64:** the volumes of an application are backed up together, as of one instant, every hour (C1, C2). `nextgen raise` takes an install to a newer bundle, or leads it back (C6, first half).
- **Of M2, on amd64 only:** `nextgen volume restore` brings an application's volumes back from their backups, all as of one instant (C3). It was merged last, and its script has not run on arm64 yet.

It has no release and no users. A machine that is lost cannot be brought back yet, so nothing that somebody wants to keep belongs on it.

## What is open

- **Undoing a restore** is on the branch [`rs-c3u`](https://github.com/oldsj/k8s-nextgen/tree/rs-c3u), not on `main`. It is built, and `scripts/node/restore.sh` passes with it. Missing: the unit tests of `ng-decide`, `ng-volume`, `ng-control`, `ng-session`, `ng-view` and `ng-kinds` and the contract case 207 have not run on it; no test shows that no copy is removed while an undo needs it, or that somebody who may not write in the tenant is told nothing of it; and nobody but its builder has read it. Until it is merged, what a restore replaced is kept for 7 days, or for at least a day if room is short, and no command brings it back.
- **The rest of M2,** in the plan's order: the store's own backup, and the control plane on a new machine from it (C4, C5); how long backups are kept, and somebody hearing of a late one (C8); growing a volume (C11); kills, a power cut on a real drive and a full disk over all of it (C10); two tenants beside each other, whole (C7). Also a raise that skips a release, and signed bundles (C6, second half).
- **M2 ends** when the kill, power-cut and restore scripts pass, and one independent check each of data safety and of tenancy has no open high or medium finding. Neither check has been made.
- **Budgets that are missed:** PLAN.md, section 5, names the rows.

## The next step

1. Finish the undo: `git rebase --onto origin/main 63989202 rs-c3u`, run the tests that are missing, add the two that show the guards, read the change, run `scripts/node/restore.sh` once, and merge.
2. Run the whole workflow by hand on `main` if no daily run has passed since the restore was merged: `gh workflow run rewrite.yml`. It runs `restore.sh` on arm64 for the first time.
3. Then a trial of one real application with made-up data on a test machine, and then C4.

## How to pick it up

- Read this page, [PLAN.md](PLAN.md) section 7, [FOUNDATION.md](FOUNDATION.md) and the ADR of the slice.
- `rewrite/gate.sh` is the check before a change, beside the slice's own script. The workflow `rewrite` runs the rest on a pull request, and all of it once a day on `main`, also while the work is paused. A daily run that failed meanwhile is looked at first: it may be the world that changed, such as an image or a registry, and not the code.
- The scripts under `scripts/node/` need root and a Linux machine that is used for nothing else. Each says at its top what it needs.
- No release was cut, so the seed may still change within release 1. `golden/store-0` is then made again, as [golden/README.md](golden/README.md) says.

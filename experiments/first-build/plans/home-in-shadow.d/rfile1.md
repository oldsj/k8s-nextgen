# Build log: rfile1, a volume whose workload declares a file can be restored

Built on `d1c8f0f` (release 13 closed). A change on main: no seed, kind, admission or protocol change.

Found by the first track of public services in shadow (`shadowa.md`, "`volume restore` is refused for a volume whose workload declares a file"): `nextgen volume restore` was refused with P0409 for any volume mounted by a workload that declares a file. Nothing was written and no data was lost, but such a volume could not be brought back from its backups.

## The cause

The restore writes each workload that mounts the volumes four times: the hold, the delete (the mounts taken out), the declare (the mounts put back) and the lift. Each is a put, and a put is a whole declaration, so `workloadPut` in `internal/cli/volumerestore.go` copied every stored field into it. Since release 11 the turn stores a declared file as its path, mode, user, a reference `content` to the tenant's `file_content` named by the bytes' SHA-256, and `size`. `checkShapes11` in `internal/admission/shapes11.go` refuses `content` and `size` from anyone but the turn. The first put, the hold, was refused, and nothing after it ran.

## What changed

All in `internal/cli/volumerestore.go`.

- `workloadPut` is now a method of the restore and returns an error. It gives the files field as `declaredFiles` gives it. The four call sites (hold, delete, declare, lift) stop the restore on that error before the changeset is sent. At the hold, nothing is written. At a later step, the workloads stay held and the same command run again finishes, as for any stop.
- `declaredFiles` turns each stored file back into a person's form. Each file that refers to a content gets that content's bytes, as `base64` when the content holds base64 and else as `text`, with its path, mode and user as they are. Its `content` and `size` are left out. A file stored inline since release 10 holds its text or base64 and is given as it is.
- `storedContent` reads the tenant's `file_content` of that name once per run, with `get`'s read (`/v1/object`). It checks that the bytes hash to the name, and `declaredFiles` checks them against the file's size. A content that fails either check stops the restore: a put never declares bytes other than those the file referred to.
- Admission then stores the same bytes under the same name again. `storeFiles` in `internal/admission/files.go` already treats a file declared again as it is stored as no change ("stored: already in this tenant", and the files field leaves the row). So the files are what they were, by digest, at every step.
- The volume's put in the declare step was read and left alone. Every field of a volume is a person's, and `from_backup` is the restore's own. The workload's `secret_versions` is still sent as stored. Admission records it itself and accepts a sent value when it is what it would record (P0505), which the stored value always is here.

The cost: each held workload's file bytes, up to 512 KiB, travel in each of the four changesets, where only references travelled before. Each content is read once per run.

## Results

The laptop runs were on this computer under the lock `laptop-timed`, with `NEXTGEN` unset.

- `bash scripts/one-application.sh R`: 10 PASS lines and 3 SKIP lines for machine steps (R.2, R.3, R.7), last line `PASS one application: groups R`.
- `bash scripts/release-13.sh L`: last line `PASS release 13: groups L`, with L.1 to L.5 and group R's lines.
- `bash scripts/precheck.sh scripts/restore-file.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `restore-file` each passed, then `PRECHECK PASS (logs removed)`. Its run of `restore-file` printed SKIP, since no node is named on this computer.
- `nextgen debug seed --check`: `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. `gofmt -l cmd internal` printed nothing. `go vet ./internal/cli` passed for linux/amd64. `shellcheck scripts/restore-file.sh`: no findings.

On two fresh test machines: Ubuntu 24.04 amd64 (kernel 6.8.0-147), a node of 4 GiB and 2 CPUs with an empty 16 GiB data disk, and a backup target of 2 GiB on the second machine. They were installed by `bash scripts/shadow.sh setup` from a bundle of this tree with the fix; the installed binary's SHA-256 began `a6ffb5590db904da`. `bash scripts/restore-file.sh`, all four steps, one run, exit 0, `rfile: the steps ran: 1 2 3 4`:

```text
PASS rfile 1 the smallest case: a workload with one declared file and one volume; backup now 97cc640e, the marker changed, volume restore exit 0 and "restored in", the first marker back
PASS rfile 2 rf-one's declared files at the hold, the delete, the declare and after the lift are those before the restore: path, mode, user, content by SHA-256 (e8a2cce98cdd) and size; nextgen files the same; its instance's new generation (1 to 2) printed the file's text
PASS rfile 3 a backup set of two volumes (rfile/rf-a, rfile/rf-b), rf-app declaring a file: backup now c6bd3000 took the set, volume restore of both exit 0, both first markers back, rf-app's files at the hold, the delete, the declare and after the lift those before, rf-db's unchanged, and rf-app's new generation (1 to 2) printed the file's text
PASS rfile 4 a workload with no file: backup now bce48c3b, the marker changed, volume restore exit 0, the first marker back, its files (none) the same
```

The figures:

- The restores took 5 s (one volume), 10 s (the set of two) and 8 s (no file).
- Step 1's file was `/etc/rfile/one.txt 0444 - e8a2cce98cdd9c687eaac5c7ee2777d2638c032d1fe72c188d78f3e47aae0479 36` before, and the same at the indexes 1.64 (held), 1.68 (deleted), 1.74 (declared) and 1.80 (lifted). Step 3's file, declared as base64 with mode 0440 and user 1000, was `/etc/rfile/set.txt 0440 1000 e682d2631585cfaa3ceb039eacedf4ec73f41d070f29bb6932ca2e5b3c07756b 49` at all four. Both digests are the SHA-256 of the declared bytes, computed apart on this computer.
- `nextgen files` printed `sha256 e8a2cce9... 36 bytes: 1 file, workload rf-one` before and after.
- The set's restore said `one instant` once.

## The two services that failed at (d)

`bash scripts/shadow.sh` on the two service folders of the first track that failed at (d) for this defect, on the same node, with `SHADOW_ROWS` in the private rows file. Both rows: `runs with a named change`, with (d) `yes (backup ...; marker changed; restored; the first marker back)`. The run ended `shadow: 2 rows written, 0 of them fails`. Every other step passed as before. One service declares no answer, so its (b) is `not asked`, as in its first row.

## The break

In the hold's put alone, the stored files were put back after `workloadPut`: `put.Fields["files"] = ofields(o)["files"]`. That is the put as it was before the fix. The SHA-256 of `internal/cli/volumerestore.go` was recorded first (`667ce8ec15548dc5...`). A Linux binary was built with the change (`841152e234ae1cee...`), and the file was copied back. Its SHA-256 matched again, and no `THE BREAK` mark was left in it.

`RFILE_NEXTGEN=<that binary> bash scripts/restore-file.sh 1` ran step 1 with it as the command. The installed server and agent were not touched. It failed:

```text
FAIL in step "1 the smallest case: one declared file and one volume, restored": volume restore rf-one exited 2: ...
volume restore: refused: the hold: error[P0409] rf-one.files[0].content: a declared file's content is set from its text or base64 when its content is stored, never by a person
  help: give the file's text or base64, and leave content and size out; error[P0409] rf-one.files[0].size: ...
nothing was written
```

`bash scripts/restore-file.sh 1 2` with the installed binary then passed both steps again.

## Fix round

- **`volume restore` refused with P0409 for a volume whose workload declares a file.** The change: `workloadPut` gives each stored file as its content's text or base64, read and checked from the tenant's `file_content`, and leaves out `content` and `size`, at all four puts. The check that failed before: `RFILE_NEXTGEN=<the break's binary> bash scripts/restore-file.sh 1` (P0409, exit 1). It passes after: `bash scripts/restore-file.sh` (steps 1 to 4, exit 0) and `bash scripts/restore-file.sh 1 2` after the break, each with `RFILE_SSH` naming the node.

## Not verified

- One run of each step, on one machine size and one network. One file per workload; neither a workload of many files nor one near the 512 KiB cap.
- A file stored inline since release 10, on a store carried forward from release 10. By reading, it is given as it is, which admission accepts.
- A file of no bytes (its content holds neither text nor base64). By reading, it is given as empty text.
- A credential narrower than the install's own. By reading, `get` of a `file_content` is refused only for a secret, so a reader of the tenant can read it.
- A content whose bytes do not hash to its name, or whose size disagrees. By reading, the restore stops before it sends the changeset.
- A restore stopped after the hold and run again, with a file. Groups R and L run that on a fake node with no file.
- The standing install.

## Found, not fixed

- `nextgen volume restore` keeps the instance's identity and starts a new generation. A check that the restored workload is a new instance must read `instance.generation`: the script's first run read `instance.id` and failed on that.
- Each delete and each restore sets aside a copy, as `shadowa.md` and `shadowb.md` found. This node held 16 copies after the runs: 12988 MiB free of 16380.

## Decisions, each new: for the owner to overturn

1. **The client gives the bytes back, not a reference** (code). The restore reads each content and declares its bytes again, as a person would. The alternative, letting a client put a stored reference back, would change admission's rule, which the brief ruled out. The cost is the bytes in each changeset.
2. **A content is checked against its name and size before it is declared** (code). A mismatch stops the restore with nothing sent at that step. The server checks neither on a put of text, so without this a damaged content would be stored again under a new name.
3. **The form is the content's own** (code). A file is given as base64 when its content holds base64, else as text, whichever form the person first wrote. The digest is the same either way, and the stored file holds no form.
4. **`secret_versions` is still sent as stored** (code). Admission accepts it when it is what it records, and here it always is. Leaving it out would record the same value.
5. **The script reuses a node set up by `shadow.sh setup` and takes the command's binary from `RFILE_NEXTGEN`** (script). The break needs only the client changed, so the server and agent stay as installed, and nothing is installed again for it.

## For the rewrite

- A command that writes back an object it read must write it in the form a person writes, not the form the store holds. Here every field the turn fills on write had to be turned back by hand, in the client. A rewrite should give such a command a way to change one field, such as a hold, without restating the whole object.

# Build log: img1, an image named by a Docker manifest list's digest

Built on `5eaa2d8`, release 13, closed. One builder, in its own worktree; nothing committed. Shown on one test machine made for the run (amd64, Ubuntu 24.04, 2 GiB, 2 CPUs), installed by the first page from the bundle, with skopeo 1.13.3 and umoci 0.4.7. No change to the seed, a diagnosis code, a kind or the node protocol: `nextgen debug seed --check` and `nextgen debug protocol --check` print ok.

## The defect

A workload whose image is declared by the digest of a Docker manifest list (`application/vnd.docker.distribution.manifest.list.v2+json`) was refused by the node with R0109. Most public images on Docker Hub are published that way. One declared by the digest of an OCI image index has run since release 9. It was met with one public image declared by the digest its registry gives for a tag.

## The cause, reproduced

On the machine, ntfy v2.15.0 declared as `docker.io/binwiederhier/ntfy@sha256:aa10e84d…`, in the Sandbox class:

- `skopeo inspect --raw` of the tag hashes to `sha256:aa10e84d…`. It is a Docker manifest list, and it names the Docker image manifest `sha256:bc3557c9…` for linux/amd64.
- The agent kept the list, as it keeps an index (`keepIndex`). Then `skopeo copy docker://… oci:CACHE:NAME` wrote `sha256:d72148a6…` under the reference. That is an OCI manifest skopeo made itself: an OCI layout takes OCI manifests, so skopeo turned the Docker manifest into one. The layers are the same blobs. The config is written again, `sha256:76de5942…` becoming `sha256:1872ef30…`, of the same size and the same JSON values.
- `agrees` then found that the kept list does not name `d72148a6…`, and the start was refused with R0109: "the node's image cache holds manifest sha256:d72148a6… under …, not the declared sha256:aa10e84d… (the index … does not list sha256:d72148a6… for linux/amd64); the cache was changed after the pull, or by something other than the node agent; nothing was unpacked".

An OCI index ran because the manifests it names are OCI manifests already, which skopeo writes as the registry served them.

## What was built

- **A reference by digest is pulled with `--preserve-digests`** (`internal/agent/image/image.go`, `copyIn`). skopeo then writes the Docker image manifest `bc3557c9…` under the reference, byte for byte, with its own config `76de5942…`. The checks that were there then hold the rule with no change: the list hashes to the declared digest (`keepIndex`, and `indexLists` at every start after); the list names the manifest under the reference for linux and this architecture (`indexLists`); the manifest hashes to its digest (`readManifest`); and its config and each layer hash to what it names (`verify`, before umoci runs). A manifest that skopeo cannot write as served fails the pull, with skopeo's words. A reference by tag is copied as before.
- **umoci is given an OCI manifest of the same blobs** (`view`, `ociOf`). umoci 0.4.7 unpacks OCI manifests only. For a Docker image manifest, the layout made for one unpack also holds an OCI manifest made there, which names the same config and layers by digest and size, in order: the Docker config as an OCI config, each Docker gzip layer as an OCI gzip layer. umoci reads that manifest, and the config and layers it reads are the blobs the Docker manifest names, hashed just before. The cache's own layout is not changed.
- **An unknown media type is refused, in words.** A manifest that is neither OCI nor a Docker image manifest, or a Docker image manifest whose config or a layer has any other media type, is refused (R0109) with the media type named. A kept index whose media type is neither an OCI index (or left out) nor a Docker manifest list is refused as before, now with its media type named.
- `internal/agent/image/image_test.go`: `TestUnpackBoundToDigest` gains one case: a Docker manifest list naming a Docker image manifest is taken from the cache, and umoci is given an OCI manifest of its config and layer.
- `scripts/image-list.sh` (new): four steps on a node installed by the pages, with `IMG_SSH` naming the machine; with none, each step prints SKIP and names the variable.

## Results

From `experiments/first-build`, `NEXTGEN` unset:

- `IMG_SSH=… bash scripts/image-list.sh`: `image-list.sh: 4 of 4 passed`, twice with the fix in place, before and after the break. The machine was installed by the pages from a bundle without the fix, for the reproduction, so both runs took the script's later-run path: its workloads deleted, the image cache emptied, the bundle's binary and agent unit put in place. A run of the script on a fresh machine, its install path, was not made.
  - `PASS image-list 1 ntfy named by its Docker manifest list's digest started in the Sandbox class and answers on port 8080: {"healthy":true}`
  - `PASS image-list 2 view workload prints the declared list's digest sha256:aa10e84d… and the platform's sha256:bc3557c9…, the image digest the node reports`
  - `PASS image-list 3 the list's digest with one hex digit changed runs nothing (R0101: no registry holds it); the kept list changed by one hex digit in the cache is refused with R0109, both digests named, nothing run; the list put back`
  - `PASS image-list 4 busybox 1.37 named by its OCI index's digest sha256:a7dbc319… started and answers on port 8080; it reports sha256:66a6306d…, the manifest the index names for linux/amd64`
- After the run the cache held `bc3557c9…` and its config `76de5942…`, and no `d72148a6…`.
- `bash scripts/precheck.sh scripts/image-list.sh`: `PRECHECK PASS (logs removed)`, with image-list's steps SKIPPED.
- `go test ./internal/agent/image/`: ok. `GOOS=linux go vet ./internal/agent/...`: clean. `gofmt -l cmd internal`: nothing.

## The break

`--preserve-digests` taken out of `copyIn`, the bundle built again, and `scripts/image-list.sh` run on the same machine: `FAIL in step "1 ntfy named by its Docker manifest list's digest": apply l1 exit 5`, and the workload's diagnosis R0109, the node saying "the node's image cache holds manifest sha256:d72148a6… under docker.io/binwiederhier/ntfy@sha256:aa10e84d…, not the declared sha256:aa10e84d…". The file was put back and its SHA-256 checked equal to the fixed file's.

## Fix round

One finding, the defect above. What changed: `copyIn`, `view` with `ociOf`, and `indexLists`' media type, in `internal/agent/image/image.go`. The check that failed before and passes after is `IMG_SSH=… bash scripts/image-list.sh`, step 1: R0109 on a bundle without the fix (the reproduction by hand and the break), `PASS image-list 1` with it.

## Found, not fixed

1. **Step 3's changed digest is R0101, not R0109.** No registry holds a digest with one hex digit changed, so the pull fails and nothing is kept, as `zstd-image.sh` 4.2.3 says. R0109 is shown by the kept list changed by one hex digit in the node's cache, read at a start that skips the pull.
2. **A node that met the defect stays refused.** Its cache holds skopeo's OCI manifest under the reference and the list beside it. The list does not name that manifest, which `unpack-digest.sh` U.c keeps refused (R0109), so a node with this fix still refuses that reference until the cache is put right. Removing the kept list's blob (`blobs/sha256/HEX` of the declared digest, in the agent's image cache) should make it a miss and pull it again. That is by reading `agrees`, and was not run.
3. **R0109's words blamed the wrong party.** For this defect the node said the cache "was changed after the pull, or by something other than the node agent", where the agent itself wrote it.
4. **A reference by tag still turns a Docker image manifest into an OCI one.** The digest the node reports for it is of skopeo's manifest, which no registry serves. This is unchanged and was not run.

## Listed, not verified

- One amd64 machine, one image of each kind, one run each. No arm64; a list's variant (`v8`, `v7`) is still not compared.
- A Docker image manifest named by its own digest, with no list: with `--preserve-digests` it should now run. By reading; not run.
- An older agent reading a cache this agent filled: its unpack would give umoci the Docker manifest, which umoci refuses. Not run.
- `scripts/unpack-digest.sh`, `scripts/zstd-image.sh` and `nextgen agent try` were not run on a machine after the change to `view`; the OCI path is shown by step 4 and the unit tests.
- A Docker schema 1 manifest named by digest now fails at the pull, since skopeo cannot keep it in an OCI layout as served. By reading.
- No independent check.

## Decisions, for the owner to overturn

1. **New: for the owner to overturn (code). Every reference by digest is pulled with `--preserve-digests`**, not only a Docker manifest list's. The layout then holds what the registry served under each digest, and nothing skopeo made.
2. **New: for the owner to overturn (code). umoci is given an OCI manifest made on the node that names the Docker manifest's blobs**, not skopeo's conversion, so the config umoci reads is the one the list's manifest names, byte for byte. The made manifest lives only in the layout of one unpack.
3. **New: for the owner to overturn (code). A refused media type is R0109**, the code a refused image already takes. No code was allocated.
4. **New: for the owner to overturn (code). Step 3 shows R0109 through the kept list changed in the cache**, since the registry cannot be made to serve a changed digest; the changed digest itself is shown running nothing, with R0101.

## For the rewrite

A tool that changes a format on the way in breaks a chain of digests without saying so. skopeo's conversion kept every layer and still left a manifest and a config that no list names. Keep what the registry served, by its digest, and map formats in the build's own code at the unpack, after the hash, where the mapping is visible and checked.

## Independent check

One short pass on one fresh test machine, from the commit as merged: narrowed, nothing unproved ran. `image-list.sh` passed 4 of 4 by its fresh-install path, `unpack-digest.sh` 9 of 9 and `zstd-image.sh` 3 of 3. Every regular file of the running root of the image declared by a Docker manifest list's digest had the SHA-256 of the same file taken from the image's layers by other means. With the agent stopped and one byte changed in the cache: the kept list, the config and a layer were each refused with R0109 and nothing ran; a changed manifest was not refused, the cache was emptied and pulled again, and the registry's bytes ran. A Docker manifest named by its own digest runs. What narrows: a refusal at the pull is R0101, not R0109, as for a list from a registry that names no manifest for the node's platform, or a manifest whose body claims another media type; R0109 is what the node finds in its cache and at the unpack. Found, not from this change: one changed manifest empties the whole image cache, so with the registry unreachable every start on that node then fails with R0101. Not run: arm64, schema 1, a reference by tag, an older agent reading this cache.

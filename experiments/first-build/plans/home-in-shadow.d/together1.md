# Run log: together1, the home's services together on one 8 GiB machine

The aim: run every service of the home that has a "runs" row in `scripts/shadow.sh`'s rows, together on one test machine of 8 GiB, add them one at a time with `together --fill`, and measure the whole. This is a plain run of the harness as it stands: no code, seed, kind or node protocol change, and no declaration changed. The service folders, the rows and the summaries stay outside the repository; this log names no service and no image, and speaks of "the 26 services", counts, figures and kinds.

Base commit `ee0067d`. The only tracked file written is this one.

## What was run

The 26 services are every folder whose last row says "runs" (with a named change or without), except one whose by-digest twin stands for it. They were ordered by the memory they declare, smallest first, summed over each folder's workloads: 64, 64, 64, 64, 128, 128, 128, 128, 192, 256 (seven times), 512 (six times), 768, 1024, 1792 and 1856 MiB. The 26 declare 11264 MiB in all: 29 workloads, since three services have two workloads. A tenant of its own for each, with its secrets generated.

One test machine, made fresh by `vm.sh`: Ubuntu 24.04, 8 GiB static, 4 CPUs, a 40 GiB system disk and an empty 40 GiB data disk. The bundle was built from this tree by `scripts/first/bundle.sh` (release 13, commit `ee0067d`, nothing uncommitted that the bundle holds). Every command ran with `NEXTGEN` unset.

- `SHADOW_NODE_SSH=<the node> SHADOW_TARGET_SSH=<the node> SHADOW_BUNDLE=<bundle> bash scripts/shadow.sh setup`: install done, the node its own backup target on its loopback, `PASS shadow setup`.
- `bash scripts/shadow.sh together --fill <the 26 folders>`, with `SHADOW_FLOOR`, `SHADOW_IDLE` and `SHADOW_SETTLE` at their defaults (300 MiB, 60 s, 30 s), and `SHADOW_TOGETHER` and `SHADOW_ROWS` set. Exit 0: `as many as one machine holds: 26 of the 26 folders given ... with 3097 MiB available at rest and a floor of 300 MiB; it stopped because every folder given was added, and the node stayed at or above the floor`.
- Then 5 minutes at rest, and one script on the node (`free -m`, `/proc/meminfo`, the cgroups, `vgs`, `ps`, `/proc/stat` over 60 s, `nextgen problems`).

## How many were held, and why it stopped

All 26. The run stopped because the folders ran out, not because of the floor, a placement refusal or a start that failed for room. Every service started (apply exited 0 and every workload ready; 29 instances placed on the one node) and every service that was asked answered. Time to ready, from the apply, was 18 s at least, 27 s at the median and 94 s at most. No diagnosis was open at the end (`nextgen problems`: "no problems in root/home"), no refusals since the control plane started (`nextgen node`), no out-of-memory line in the kernel's log or the agent's unit.

So no folder was left out, and there is no code or words for one that stopped.

## What the node held, 5 minutes at rest

| | MiB |
|---|---|
| node total | 7940 |
| used, `free -m` (total less available) | 4871 |
| available | 3069 |
| buff/cache (3328 of it shared memory: the sandboxes' own) | 6508 |
| the sandboxes' cgroup (`memory.current`), 26 cgroups | 4397 |
| the sandboxes' cgroup, of which anon, shared memory, kernel | 480, 3323, 151 |
| the control plane's unit (anon 24) | 27 |
| the agent's unit (anon 241; the rest is the page cache of image layers it unpacked) | 2476 |
| the gateway's unit (anon 5) | 5 |
| the `runsc` and sentry processes outside the sandboxes' cgroups (RSS, 58 processes, shared pages counted in each) | 371 |
| the 29 workloads' own `memory.current`, summed | 4368 |
| the same workloads' declared memory, summed | 11264 |

- **Declared against capacity.** The store's placements put 11264 MiB of declared memory on a node of 7940 MiB: 142% of it. Placement refused nothing, since the first build weighs no capacity (second-node plan, slice P), and it has no command that shows a node's placed memory against its size; the sum was made from `get instance` and `get --id PLACEMENT --field memory` for each live instance, as `scripts/second-place.sh` does. The sandboxes' cgroups carry no `memory.max` (the sum of their maxima is nothing), so the declared figure is no limit there. Whether the runtime enforces it was not seen.
- **Memory actually used.** The sandboxes took 4397 MiB, the server 27, the agent 241 anon (2476 with the cache the image unpacks left in its unit), the gateway 5: 4670 MiB of what cannot be given back, against 4871 MiB that `free -m` calls used (the rest is the kernel and the system's own). The page cache apart, the 26 services took 39% of what they declare (4368 of 11264 MiB), and the whole node 61% of its memory.
- **The sandboxes' memory is shared memory.** `free` shows 193 MiB free and 6508 MiB of buff/cache, which looks full. 3328 MiB of that cache is shared memory, the sandboxes', which `MemAvailable` does not count as reclaimable; 3069 MiB is available. The agent's 1859 MiB of file cache is reclaimable.
- **The largest workload** held 1248 MiB of its 1792 declared, 28% of the 26's total; the next two held 657 MiB of 1536 and 348 MiB of 1024. 22 of the 29 workloads held 123 MiB or less, the smallest 14 MiB.
- **How the room went.** Available memory fell from 7421 MiB after the first service to 3090 MiB after the last: between 33 and 102 MiB a service for the first 15, then steps of 355, 289, 335, 727 and 1112 MiB for five of the last ten (the others 13 to 201 MiB).
- **CPU at rest.** The summary's minute, with the 26 up for 60 s: the node 21.5% of its 4 CPUs; of one core the server 1.3%, the agent 10.4%, the gateway 0.0%, the sandboxes 70.3%. The node's own minute five minutes later: 14.8% of its 4 CPUs. Load average 0.78, 1.88, 1.42 at the first, and 0.98, 1.33, 1.31 then 1.39 over the second.
- **Room used.** The volume group: 20224 MiB used of 40956 MiB, in 21 logical volumes (the volumes of the services that have data); 20.25 GiB free. The system disk: 20 GiB of 38 GiB used (the image cache, the store, the backup target's data).

## The estimate for all 26

Nothing is estimated: all 26 were held and measured together. On one 8 GiB machine they took 4871 MiB used by the node's own figure (4397 MiB of it the sandboxes) and declare 11264 MiB. The figures that bear on a smaller machine:

- At 61% of 8 GiB, the 26 would not fit on 4 GiB (4871 MiB used against 3970 MiB total). They would fit on 6 GiB with about 1.1 GiB available, a reading of this table and not a run. With the harness's default floor of 300 MiB, this machine had about 2.7 GiB of room left beyond the 26.
- Declared against used: a node is full of declarations (142%) when it is 61% full of memory. A placement that refused at declared memory over the node's capacity would have held 24 of the 26 on 8 GiB. That is the same sum read in the order given, and an estimate, not a run: the declared sum is 7616 MiB at the 24th folder and 9408 MiB at the 25th.
- The smallest services cost about 40 MiB each in the node's available memory, and the largest several hundred to over 1100 MiB: a figure for a service not in this set is not given by these.

## What was not done

- One machine, one size, one run, one order. The order was by declared memory, so the large services started last and the figures at the floor were not tried: the floor was never reached (3097 MiB available at the end against 300 MiB).
- The 26 were not restarted, backed up or restored while together. Only (a) and (b) ran for each; steps (c) and (d) were run in earlier rows, one service at a time, not with the node in this state.
- A service that answers once may not keep answering under 26 neighbours' load. Nothing was asked of any after its first answer.
- The figures name no service; the rows file and the summaries file are kept outside the repository.
- `volume aside list` was not read after the run, since nothing was deleted. The services stay up; the next person to take the node down uses `bash scripts/shadow.sh together-down DIR...`, which empties each tenant and removes the copies set aside.

## Found, not fixed

- The harness's `together` prints each workload's memory in one line of the summary; a reader must split it by hand. A table is not built here.
- `nextgen` has no `view node`. Declared memory placed against a node's size is read by summing every placement by hand, which a person who runs a node would want as one command.

## For the rewrite

- A node's real memory use and its declared memory differ by a factor of 2.5 on this set (4368 of 11264 MiB at rest). A placement that weighs declared memory only refuses early or late, depending on how the declarations were written; a placement that weighs capacity needs a measure of use beside the declaration.
- gVisor's guests' memory is shared memory in `free`, which hides it among buff/cache. A measure of the node must use `MemAvailable`, and the sandboxes' cgroup, not `free`'s used and free columns.

## Sentences for the ADRs and CONTEXT.md

None needed.

## The feature-table sentence

The 26 of the home's services that run, together, were all held by one 8 GiB machine: 4871 MiB of its memory used with 3069 MiB available, the sandboxes 4397 MiB of it, against 11264 MiB declared, at 15 to 22% of its four CPUs at rest.

# Spike: ADR 0019's epoch fencing on real DRBD 9

Written on 2026-12-08 during the overnight spikes. This note tests the fencing rules of [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) on DRBD 9 under network partitions, with writes in flight. Terms follow [CONTEXT.md](../../CONTEXT.md). P is the primary copy (VM 1), R the replica (VM 2), W a diskless witness (VM 3) and C a stand-in controller (a Python script on the laptop). The code is in [experiments/drbd-fencing/](../../experiments/drbd-fencing/); the plan is [PLAN.md](../../experiments/drbd-fencing/PLAN.md).

Status: in progress. Findings are added as each run finishes.

## 1. Questions

1. How does the epoch rule map onto DRBD 9 (quorum, `on-no-quorum`, fencing handlers, promotion rules, the diskless tiebreaker)? What does DRBD give, what must the control logic add, and is anything impossible?
2. Partition cases, with writes in flight: (a) P cut from R and C; (b) P+W against R+C, where two writers must be impossible; (c) R lost, P runs degraded and acknowledges writes, then P lost and R returns: R must not be promoted; (d) no witness, R lost while C is unreachable: P must stop writing; (e) heal after each, with no split brain and no lost acknowledged write.
3. Indicative timing: from "C decides to replace" to "R is primary and writable".

## 2. Setup

**Machines.** Three Lima VMs on the laptop (Apple M2): Lima 2.1.4 with Apple's Virtualization framework (`vz`), arm64, 2 vCPU and 2 GiB each, Ubuntu 24.04, kernel 6.8.0-124-generic. They share Lima's `user-v2` network, a user-mode virtual switch. VM-to-VM traffic works on it (ping and DRBD's TCP between every pair), so the plan's fallbacks were not needed. All three guests sync time by NTP; timestamps compared across VMs below are good to a few milliseconds, not microseconds.

**DRBD.** `drbd-dkms` 9.3.4 and `drbd-utils` 9.36.1 from LINBIT's Ubuntu PPA, built by DKMS in about 90 to 120 s per VM. Each diskful VM has an LVM thin pool with 64 KiB chunks on a 1 GiB loop file, and two 256 MiB thin volumes, `vw` (for resource `rw`) and `vn` (for `rn`). drbd-utils ships `usage-count yes`, so the first `drbdadm` call on each VM reported to LINBIT's usage survey before it was switched off; a managed image should set `usage-count no`.

**Resource W (witness).** P and R diskful, W diskless; DRBD quorum votes, C only proposes (`drbdadm primary`, never `--force`):

```
resource rw {
  options { quorum majority; on-no-quorum suspend-io; on-no-data-accessible suspend-io;
            on-suspended-primary-outdated force-secondary; auto-promote no; }
  net { protocol C; rr-conflict retry-connect; verify-alg crc32c; ping-int 3; ping-timeout 10; timeout 20; connect-int 3; }
  device /dev/drbd0; meta-disk internal;
  on lima-nextgen-drbd-1 { node-id 0; address <IP1>:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-2 { node-id 1; address <IP2>:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-3 { node-id 2; address <IP3>:7789; disk none; }
  connection-mesh { hosts lima-nextgen-drbd-1 lima-nextgen-drbd-2 lima-nextgen-drbd-3; }
}
```

**Resource N (no witness).** P and R only, quorum off; C's vote is DRBD's `fence-peer` handler, a shell script that asks C over HTTP and exits with C's answer (7 = peer fenced, 1 = refused or C unreachable):

```
resource rn {
  options { quorum off; auto-promote no; }
  net { <same as rw> fencing resource-and-stonith; }
  handlers { fence-peer "/usr/local/sbin/ask-controller"; unfence-peer "/bin/true"; }
  device /dev/drbd1; meta-disk internal;
  on lima-nextgen-drbd-1 { node-id 0; address <IP1>:7790; disk /dev/vg0/vn; }
  on lima-nextgen-drbd-2 { node-id 1; address <IP2>:7790; disk /dev/vg0/vn; }
}
```

**Timeouts versus defaults** (DRBD units: `ping-int` and `connect-int` in seconds, the others in tenths of a second):

| Setting | Here | Default |
|---|---|---|
| `ping-int` | 3 s | 10 s |
| `ping-timeout` | 1 s | 0.5 s |
| `timeout` | 2 s | 6 s |
| `connect-int` | 3 s | 10 s |
| `ko-count` | 7 (default) | 7 |

**Cuts** are iptables DROP rules in a `SPIKE` chain inside each guest (`net.sh`), not a real switch, so both sides see silence rather than a link-down. "Cut A↔B" drops traffic between the two VMs' addresses on both; "C cut from A" drops A's TCP to port 8765, where C listens. Lima's own SSH (how the harness drives the VMs) goes through the gateway and is never cut, so the harness can always observe and act on every node; a real controller could not.

**C** is `ctl.py`, a Python HTTP server on the laptop holding `epoch`, `holder`, `current` copies, `pending` replacement and `allow_degraded` in a JSON file under a file lock. In N it grants `fence-peer` (answer 7) only to the holder when degraded running is allowed (recording epoch+1, current = {holder}), or to a pending replacement that is current (epoch+1, holder = it); everything else gets 1. `ctl.py replace RES NODE` refuses a node that is not current (exit 3), then runs `drbdadm primary` and one O_DIRECT|O_DSYNC write on that node with timestamps.

**Writes.** `writer.sh` runs on a VM and writes one 4 KiB block per iteration with `dd oflag=direct,dsync`, each block tagged `run=<id> node=<n> seq=<i>`, about 15 writes per second. Its stdout streams to the laptop and is the record of acknowledgements (`ACK i time`, or `ERR`; a frozen write simply never returns). P writes from block 0, R from block 30000, so the two never overwrite each other. `verify.py` then reads every acknowledged block on both backing disks with O_DIRECT (a first version read through the page cache and reported false losses), compares a SHA-256 of each copy's data area, runs `drbdadm verify` and reports `out-of-sync`.

## 3. Results

Every run below is one to a few repetitions on three VMs on one laptop. That shows the mechanism works as described; it does not show the absence of a race, which would need hundreds of runs with randomised cut timing.

### 3.1 Partition runs, one row per run

"After cut" means acknowledged after the first cut rule was applied. "Lost" counts acknowledged blocks missing or wrong on either copy after heal and resync. Runs are in `experiments/drbd-fencing/runs/<id>/` (steps, `drbdadm status` snapshots, `get-gi`, events2 and kernel logs, acknowledgement logs, `verify.json`).

| Run | Config | What was cut | ACKs on P before / after cut | ACKs on R | Lost | Two writers | Split brain | Out-of-sync after verify | Copies' SHA-256 equal | Safe |
|---|---|---|---|---|---|---|---|---|---|---|
| W-b-1 | W | P+W \| R+C, C proposes R | 89 / 868 | 0 (cannot open: Read-only file system) | 0 | no | no | 0 | yes | yes |
| W-a-1 | W | P \| R+W+C, C replaces with R | 83 / 3 (all three completed before the cut rules landed; all present on R) | 761 | 0 | no | no | 0 | yes | yes |
| W-c-1 | W | R alone; 20 s later P alone and R+W rejoin; `primary` on R | 89 / 1019 (all degraded) | 0 (promotion refused) | 0 | no | no | 0 | yes | yes |
| W-c2-1 | W | as W-c, and R restarts its resource (`down`, `up`) before the attempt | 84 / 1082 | 0 (refused) | 0 | no | no | 0 | yes | yes |
| W-c3-1 | W | as W-c, and both R and W restart their resource | 83 / 1056 | 0 (refused) | 0 | no | no | 0 | yes | yes |

### 3.2 What each run showed

**W-a (P cut from R, W and C; C replaces P with R).** The rules were in place on both ends within 13 ms of each other. P's last acknowledged write completed 45 ms before the first rule landed; the next write began at the cut and never returned while the partition lasted. P lost W after 3.2 s and R after 4.3 s, and only then lost quorum (`susp-io( no -> quorum )`, `quorum-lost` handler called). Between the cut and the freeze it acknowledged nothing: every write needs R's acknowledgement under protocol C, and dropping R without freezing would have needed a cluster-wide state change agreed with W, which was unreachable. Ten seconds after the cut C ran `drbdadm primary rw` on R: it returned in 8 ms, and R's first write was acknowledged 5 ms later. R then wrote 761 blocks. P's snapshot during the partition: `role:Primary suspended:quorum ... quorum:no blocked:upper`. On heal, P's kernel logged `force secondary!` and `role( Primary -> Secondary ) force-io-failures( no -> yes )`; the write that had hung for 41 s failed with `Input/output error`, later opens failed with `Read-only file system`, and P resynced from R. This is `on-suspended-primary-outdated force-secondary` doing what the man page says. No acknowledged write was lost and the copies matched.

**W-b (P+W against R+C).** The split ADR 0019 calls out. C's `drbdadm primary rw` on R was refused at once by the kernel: `State change failed: (-25) No quorum ... 1 of 2 nodes visible, need 2 for quorum`. R's writer could not open the device (`Read-only file system`) for the whole 30 s. P paused for 2.4 s (its write to R timed out, then it dropped R) and went on writing with W: the kernel logged `Would lose quorum, but using tiebreaker logic to keep`. R, meanwhile, froze (`susp-io( no -> quorum )`) and its disk stayed `UpToDate` in its own view even though it was missing writes. On heal R was first marked `Outdated`, then resynced from P. Two writers did not happen.

**W-c (R lost, P runs degraded, then P lost and R returns).** R was cut from P and W; P paused about 2.5 s and kept acknowledging writes with W's tiebreaker vote, as in W-b. Twenty seconds later P was cut from W too, and R's link to W was healed, so R and W were together and P was alone. Three things happened:

- **R could not be promoted.** `drbdadm primary rw` on R: `(-25) No quorum ... 1 of 2 nodes visible, need 2 for quorum`. DRBD counts the diskful nodes (P and R) for quorum and lets the diskless W only break a tie for a node that still has quorum. R had lost quorum, so W could not give it back. This held when R restarted its resource (`drbdadm down`/`up`, W-c2) and when both R and W did (W-c3): a fresh start does not reset it. R's own disk still read `UpToDate` throughout; W reported it as `Consistent`. So R's own disk state is not a safe "current" flag; DRBD's quorum is.
- **P kept writing with no peer at all.** After losing W, P did not lose quorum and did not freeze: it acknowledged writes alone until the heal, 25 to 30 s (451, 520 and 521 writes in the three runs). This is DRBD's documented rule: a node that loses a peer while it still has quorum treats that peer as outdated, and "if all missing nodes are marked as outdated, a partition always has quorum, no matter how small it is" (`drbd.conf-9.0(5)`, `quorum`). In epoch terms, losing R while P and W were together was the advance to "epoch+1, copies {P}", and from then on P is the only current copy and needs no one's vote to keep writing. That matches ADR 0019's "degraded on one copy is an advance" exactly, but it is an advance no one proposed: DRBD made it on its own, with W's vote, and C learns about it only afterwards.
- **Heal was clean.** R was marked `Outdated`, then resynced from P (about 0.5 s for this volume); no acknowledged write was lost.

So in the W config, a copy that missed writes cannot be promoted by DRBD alone, even after restarts. The cost is liveness: if P is then lost for good, R+W stay frozen until P returns or someone forces it (see W-b2 below).

## 4. What could not be verified

(pending)

## 5. What this means for the ADRs

(pending)

## 6. How to rerun

(pending)

## 7. Left behind

Lima VMs `nextgen-drbd-1`, `nextgen-drbd-2` and `nextgen-drbd-3` on the laptop. Delete them with `limactl delete -f nextgen-drbd-1 nextgen-drbd-2 nextgen-drbd-3`. Machine-specific state (VM addresses, controller state) is in `~/.cache/nextgen-drbd-spike/` on the laptop, outside the repository.

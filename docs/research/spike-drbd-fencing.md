# Spike: ADR 0019's epoch fencing on real DRBD 9

Written on 2026-12-08 during the overnight spikes. This note tests the fencing rules of [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) on DRBD 9 under network partitions, with writes in flight. Terms follow [CONTEXT.md](../../CONTEXT.md). P is the primary copy (VM 1), R the replica (VM 2), W a diskless witness (VM 3) and C a stand-in controller (a Python script on the laptop). The code is in [experiments/drbd-fencing/](../../experiments/drbd-fencing/); the plan is [PLAN.md](../../experiments/drbd-fencing/PLAN.md).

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

### 3.0 The epoch rule mapped onto DRBD 9

The plan's proposed mapping, with what the runs showed.

| Epoch rule (ADR 0019) | W config: DRBD mechanism | N config: DRBD mechanism | Who provides it | Verdict | Evidence |
|---|---|---|---|---|---|
| Each copy holds an epoch | DRBD's data generation UUIDs (`get-gi`). A new current UUID starts when a primary writes without a peer, or when a node is promoted | Same | DRBD holds it; C must record epoch → current UUID itself | **Partly.** The UUIDs order the copies correctly in every heal, but they are not a number C issues; C can only observe them | `status-*.txt` `gi:` lines in every run |
| A copy rejects writes at an older epoch | Not per write. A primary that cannot reach a majority cannot complete a write (protocol C plus `on-no-quorum suspend-io`); on heal `force-secondary` fails its frozen writes with EIO | A disconnected primary's I/O freezes until `fence-peer` returns 7; on heal DRBD marks the old primary `Outdated` and fails its writes with EIO | DRBD | **Confirmed**, in a different shape: the old copy blocks, then errors, rather than having writes "rejected" by the replica | W-a, N-d, N-a |
| An advance needs a majority of voters | `quorum majority` with W as diskless tiebreaker; promotion refused without quorum | C's `fence-peer` answer is the third vote: R's promotion calls the handler and is refused unless C says 7 | W: DRBD. N: control logic (C must grant at most one holder per epoch) | **Confirmed** | W-b, W-c, N-c, N-a |
| Degraded on one copy is an advance | Automatic while P+W hold quorum; P then treats R as outdated and keeps writing even after losing W too | P's handler asks C; C records "epoch+1, copies {P}" and answers 7 | W: DRBD, unprompted. N: control logic | **Confirmed**; in W the advance happens without C, which learns of it afterwards | W-c, N-c |
| Only a current copy is promoted | R lost quorum when it missed writes and cannot regain it through the diskless W, even after restarts | R's disk says `UpToDate` even when stale; DRBD asks `fence-peer` before promoting, and C refuses | W: DRBD. N: control logic | **Confirmed** | W-c, W-c2, W-c3, N-c |
| A cut-off copy cannot write once replaced | P loses quorum and freezes within about 4 s | P's handler cannot reach C; frozen | DRBD | **Confirmed** | W-a, N-a, N-d |
| A stale copy is discarded and resynced on rejoin | `force-secondary`, then automatic resync from the new primary | DRBD fails the old primary's I/O and refuses to connect; C must demote it, then resync is automatic | W: DRBD. N: control logic | **Confirmed**; in N no split brain arises, because the old primary wrote nothing | W-a, N-a |
| Accepting data loss | `primary --force` | `primary --force` | Control logic, recorded with its actor | **Confirmed, and dangerous**: `--force` bypasses quorum outright, so the control logic must be sure the other side is fenced (or gone) before using it | W-b2 |
| (Not in the ADR) Two primaries during a live move | `allow-two-primaries`, switchable at run time | not run | Control logic | **Unsafe with quorum alone**: a P↔R cut during the window leaves both primaries writing. Safe in one run when C's `fence-peer` vote was added | D-a, D-c |

### 3.1 Partition runs, one row per run

"After cut" means acknowledged after the first cut rule was applied. "Lost" counts acknowledged blocks missing or wrong on either copy after heal and resync. Runs are in `experiments/drbd-fencing/runs/<id>/` (steps, `drbdadm status` snapshots, `get-gi`, events2 and kernel logs, acknowledgement logs, `verify.json`).

| Run | Config | What was cut | ACKs on P before / after cut | ACKs on R | Lost | Two writers | Split brain | Out-of-sync after verify | Copies' SHA-256 equal | Safe |
|---|---|---|---|---|---|---|---|---|---|---|
| W-b-1 | W | P+W \| R+C, C proposes R | 89 / 868 | 0 (cannot open: Read-only file system) | 0 | no | no | 0 | yes | yes |
| W-a-1 | W | P \| R+W+C, C replaces with R | 83 / 3 (all three completed before the cut rules landed; all present on R) | 761 | 0 | no | no | 0 | yes | yes |
| N-d-1 | N | C cut from P, then P \| R; heal P↔R after 30 s, C 8 s later | 83 / 2 (before the rules landed) then 0 for 31.6 s | n/a | 0 | no | no | 0 | yes | yes |
| N-c-1 | N | P \| R with degraded allowed; 20 s later C cut from P; C and then `drbdadm primary` try R | 88 / 927 (degraded) | 0 (C refused; DRBD refused) | 0 | no | no | 0 | yes | yes |
| N-a-1 | N | P \| R+C, C replaces with R; on heal C demotes P | 80 / 4 (before the rules landed; all on R) | 913 | 0 | no | no (DRBD refused to connect two primaries until C acted) | 0 | yes, after C's demote | yes, with C's step |
| W-a-2..5 | W | as W-a-1 (timing repeats) | 80–87 / 3–5 each (all before the rules landed; all on R) | 708–738 | 0 | no | no | 0 | yes | yes, 4 of 4 |
| W-b-2, W-b-3 | W | as W-b-1 | 77–79 / 740, 747 | 0 (refused: No quorum) | 0 | no | no | 0 | yes | yes, 2 of 2 |
| W-c-2, W-c-3 | W | as W-c-1 | 77–78 / 897, 909 (400 and 413 with P alone) | 0 (refused: No quorum) | 0 | no | no | 0 | yes | yes, 2 of 2 |
| W-a-6 | W | as W-a-1, plus a read on P while frozen | 79 / 4 (before the rules landed) | 727 | 0 | no | no | 0 | yes | yes |
| W-e-1 | W | only P↔R cut (both still reach W), C cut from P; C proposes R while P lives | 78 / 743 | 0 (refused: `(-2) Need access to UpToDate data`) | 0 | no | no | 0 | yes | yes |
| W-f-1 | W | every pair cut; C proposes R | 77 / 5 before freezing (before the rules landed), then none until heal; 149 after heal | 0 (refused: No quorum) | 0 | no | no | 0 | yes | yes |
| N-a-2..4 | N | as N-a-1, plus a read on P while frozen | 83–86 / 3–4 each (before the rules landed) | 891–919 | 0 | no | no | 0 | yes, after C's demote | yes, 3 of 3 |
| W-g-1 | W | P+C \| R+W (model row 7); C cannot reach R | 72 / 4 (before the rules landed) then 0 for 16 min | 0 (not proposed) | 0 | no | no | 0 | yes | yes |
| W-h-1 | W | W cut from P and R, C cut from P and R (model rows 5, 8) | 80 / 524, no pause | n/a | 0 | no | no | 0 | yes | yes |
| W-c-1 | W | R alone; 20 s later P alone and R+W rejoin; `primary` on R | 89 / 1019 (all degraded) | 0 (promotion refused) | 0 | no | no | 0 | yes | yes |
| W-c2-1 | W | as W-c, and R restarts its resource (`down`, `up`) before the attempt | 84 / 1082 | 0 (refused) | 0 | no | no | 0 | yes | yes |
| W-c3-1 | W | as W-c, and both R and W restart their resource | 83 / 1056 | 0 (refused) | 0 | no | no | 0 | yes | yes |

### 3.2 What each run showed

**W-a (P cut from R, W and C; C replaces P with R).** The rules were in place on both ends within 13 ms of each other. P's last acknowledged write completed 45 ms before the first rule landed; the next write began at the cut and never returned while the partition lasted. P lost W after 3.2 s and R after 4.3 s, and only then lost quorum (`susp-io( no -> quorum )`, `quorum-lost` handler called). Between the cut and the freeze it acknowledged nothing: every write needs R's acknowledgement under protocol C, and dropping R without freezing would have needed a cluster-wide state change agreed with W, which was unreachable. Ten seconds after the cut C ran `drbdadm primary rw` on R: it returned in 8 ms, and R's first write was acknowledged 5 ms later. R then wrote 761 blocks. P's snapshot during the partition: `role:Primary suspended:quorum ... quorum:no blocked:upper`. On heal, P's kernel logged `force secondary!` and `role( Primary -> Secondary ) force-io-failures( no -> yes )`; the write that had hung for 41 s failed with `Input/output error`, later opens failed with `Read-only file system`, and P resynced from R. This is `on-suspended-primary-outdated force-secondary` doing what the man page says. No acknowledged write was lost and the copies matched.

**Reads on a frozen primary (W-a-6).** Five seconds into P's freeze, a new `dd iflag=direct` read on P failed at once: `failed to open '/dev/drbd0': No data available`. So a new opener gets no stale data from DRBD. This does not cover a process that already holds the device open (a mounted filesystem, a VMM): its reads would queue behind the frozen I/O or, for a filesystem, be answered from the page cache, which DRBD never sees. Stale reads through a cache remain possible, as ADR 0019 says.

**W-e (only the P↔R link cut; both still reach W; C proposes R while P lives).** P kept quorum with W and kept writing after a 4.1 s pause. R had already been marked `Outdated` through W before C acted, so `drbdadm primary rw` on R failed with `(-2) Need access to UpToDate data`. This is the case where a controller wrongly believes P is gone: DRBD refuses the second writer.

**W-f (every pair cut).** All three nodes lost quorum within 4 s and froze; R's promotion was refused. Heal was clean. Safe, and unavailable, as expected.

**W-b (P+W against R+C).** The split ADR 0019 calls out. C's `drbdadm primary rw` on R was refused at once by the kernel: `State change failed: (-25) No quorum ... 1 of 2 nodes visible, need 2 for quorum`. R's writer could not open the device (`Read-only file system`) for the whole 30 s. P paused for 2.4 s (its write to R timed out, then it dropped R) and went on writing with W: the kernel logged `Would lose quorum, but using tiebreaker logic to keep`. R, meanwhile, froze (`susp-io( no -> quorum )`) and its disk stayed `UpToDate` in its own view even though it was missing writes. On heal R was first marked `Outdated`, then resynced from P. Two writers did not happen.

**W-c (R lost, P runs degraded, then P lost and R returns).** R was cut from P and W; P paused about 2.5 s and kept acknowledging writes with W's tiebreaker vote, as in W-b. Twenty seconds later P was cut from W too, and R's link to W was healed, so R and W were together and P was alone. Three things happened:

- **R could not be promoted.** `drbdadm primary rw` on R: `(-25) No quorum ... 1 of 2 nodes visible, need 2 for quorum`. DRBD counts the diskful nodes (P and R) for quorum and lets the diskless W only break a tie for a node that still has quorum. R had lost quorum, so W could not give it back. This held when R restarted its resource (`drbdadm down`/`up`, W-c2) and when both R and W did (W-c3): a fresh start does not reset it. R's own disk still read `UpToDate` throughout; W reported it as `Consistent`. So R's own disk state is not a safe "current" flag; DRBD's quorum is.
- **P kept writing with no peer at all.** After losing W, P did not lose quorum and did not freeze: it acknowledged writes alone until the heal, 25 to 30 s (451, 520 and 521 writes in the three runs). This is DRBD's documented rule: a node that loses a peer while it still has quorum treats that peer as outdated, and "if all missing nodes are marked as outdated, a partition always has quorum, no matter how small it is" (`drbd.conf-9.0(5)`, `quorum`). In epoch terms, losing R while P and W were together was the advance to "epoch+1, copies {P}", and from then on P is the only current copy and needs no one's vote to keep writing. That matches ADR 0019's "degraded on one copy is an advance" exactly, but it is an advance no one proposed: DRBD made it on its own, with W's vote, and C learns about it only afterwards.
- **Heal was clean.** R was marked `Outdated`, then resynced from P (about 0.5 s for this volume); no acknowledged write was lost.

So in the W config, a copy that missed writes cannot be promoted by DRBD alone, even after restarts. The cost is liveness: if P is then lost for good, R+W stay frozen until P returns or someone forces it (see W-b2 below).

**N-d (no witness; R lost while C is unreachable).** C was cut from P 2 s before P was cut from R. P detected the loss of R 4.2 s after the cut and froze at once (`susp-io( no -> fencing )`), then called the handler. The handler's HTTP call timed out after 3 s and it exited 1; DRBD logged `fence-peer helper broken, returned 1` and kept I/O frozen. P's status line: `role:Primary suspended:fencing ... blocked:upper`. No write was acknowledged for 31.6 s. When P↔R was healed (C still unreachable), P reconnected, R was still `UpToDate`, and I/O resumed (`susp-io( fencing -> no ) [after-fencing]`) within 1.6 s; no resync was needed because nothing had been written. This is ADR 0019's "stops writing until the control plane returns", except that it also resumes when the replica returns, which is safe.

**N-c (no witness; P runs degraded with C's grant, then P is lost; promote R?).** C allowed degraded running. P froze 4.1 s after the cut, its handler asked C, C recorded "epoch 2, copies {P}" and answered 7, and P resumed 15 ms later and acknowledged 927 writes alone. Then C was cut from P (P "lost"). `ctl.py replace rn 2` refused: `node 2 is not a current copy` (exit 3). Then, bypassing C, `drbdadm primary rn` directly on R: **DRBD called the `fence-peer` handler on R before promoting** (handler log: `DRBD_CSTATE=Connecting`, node 1 as peer), C answered 1, and DRBD refused: `(-7) Refusing to be Primary while peer is not outdated`. So with `fencing resource-and-stonith`, the no-witness vote gates promotion too, not just a disconnected primary. Without C, R would have been promotable: its own disk said `UpToDate` the whole time, though it lacked 927 acknowledged writes. Heal: R resynced from P; nothing lost.

**N-a (no witness; P cut from R and C; C replaces P with R).** P froze 4.2 s after the cut and its handler could not reach C (exit 1, I/O stays frozen). C set R as the pending holder and ran `drbdadm primary rn` on R; DRBD called R's handler, C granted (epoch 2) and answered 7, and R was primary 25 ms after C's decision (most of it the HTTP round trip) with its first write acknowledged 6 ms later. R wrote 913 blocks. On heal, DRBD alone did the safe thing but did not finish: P's kernel logged `I shall become SyncTarget, but I am primary!`, marked its own disk `Outdated`, failed the write that had been frozen for 42 s with `Input/output error`, and failed every later write the same way. R refused the connection over and over (`Multiple primaries not allowed by config`), so the two stayed apart: no split brain was declared, because P had written nothing new and DRBD's generation UUIDs showed R strictly ahead. After 20 s C ran `drbdadm secondary rn` on P (its `demote-stale`); P connected at once and resynced from R in 0.3 s; verify then found 0 lost, 0 out-of-sync and identical copies. So in N the control logic must demote the old primary after heal; `--discard-my-data` was not needed because the generations did not diverge.

**N-a repeats and reads (N-a-2..4).** Three more runs gave the same sequence: P froze, C's grant promoted R, DRBD on its own failed P's writes with EIO and kept the two apart until C demoted P, then a clean resync (0 lost, 0 out-of-sync, identical copies each time). A read opened on P during its freeze (`dd iflag=direct`) blocked and was still blocked 25 s later. Unlike the W config, where the open failed at once, the no-witness freeze holds readers too. (A fourth repeat, `runs/N-a-2-invalid-P-not-primary`, is void: a harness bug left P secondary at the start.)

### 3.3 Negatives: what happens without the guard

These runs remove one protection on purpose, to show where the safety lives.

| Run | What was removed | Observed | Two writers | Acknowledged writes lost |
|---|---|---|---|---|
| W-b2-1 | As W-b, then `drbdadm primary --force rw` on R (the "accept data loss" path) | `--force` **overrides quorum**: R became primary at once, without quorum, and wrote 539 blocks while P wrote 682 with W. On heal both stayed `StandAlone` (split brain). Recovery per the DRBD guide (§7.5: R `secondary`, `connect --discard-my-data`) resynced R from P | **yes** | 539 (all of R's), by the recovery choice |
| N-c2-1 | As N-c, with `fencing dont-care` (no handler, so no vote from C) | P did not freeze when R dropped; `drbdadm primary rn` on the stale R **succeeded** (R's disk said `UpToDate`). Both wrote; on heal the kernel logged `uuid_compare()=split-brain-auto-recover` and `initial-split-brain`, both `StandAlone`. Recovery discarded R | **yes** | 451 (all of R's), by the recovery choice |
| W-a-ioerr-1 | As W-a, with `on-no-quorum io-error` instead of `suspend-io` | P failed writes with `Input/output error` 4 s after the cut instead of freezing, so no write hung. But `on-suspended-primary-outdated` applies only to a suspended primary: on heal P stayed `Primary` (`quorum:no`) and DRBD refused to connect it (`I shall become SyncTarget, but I am primary!`, `Multiple primaries not allowed` 122 times) until C demoted it; then a clean resync | no | 0 |

So: `primary --force` is the data-loss override, and it bypasses quorum entirely; the control logic must treat it as "accept data loss", record the actor, and fence the other side first. Without `fencing resource-and-stonith`, a two-node DRBD resource promotes a stale copy on request; the protection in N is entirely the handler plus C. And `io-error` gives faster errors to the application but loses the automatic demote on heal.

**Can the control plane gate "degraded" in W? (W-q-1, one run.)** With `quorum-minimum-redundancy 2` added to `rw`, R was cut from P and W. P's kernel logged `1 of 1 nodes up_to_date, need 2 for quorum-minimum-redundancy`, then `State change failed: No quorum (-25)` and `Failed: susp-io( no -> quorum )`: the attempt to freeze P itself failed, and P went on writing after a 5 s pause, exactly as without the option. The man page describes the option as the minimum to *gain* quorum, and that is what it did: it did not take quorum away from a primary that already had it. (C's planned step, lowering it to 1 with `drbdadm resource-options` to "grant" degraded running, therefore had nothing to grant.) So in W the control plane has no veto over running degraded through this option; ADR 0019 should accept that the voters, not the control plane, decide it, or the provider needs a fencing handler as in D-c.

### 3.4 Timing

From C's decision to the replacement's first acknowledged write, measured with timestamps inside R's VM (`timing.py`), and from the cut to P's freeze, measured on P (last cut rule applied to the kernel's `susp-io` line). These are VMs on one laptop with tightened DRBD timeouts (§2): indicative only.

| Measure | Config | n | min | median | max |
|---|---|---|---|---|---|
| decide -> primary (ms) | W | 6 | 5.6 | 10.4 | 22.3 |
| primary -> first write acked (ms) | W | 6 | 5.3 | 8.0 | 28.5 |
| decide -> first write acked (ms) | W | 6 | 12.6 | 18.2 | 50.8 |
| cut -> P frozen (s) | W | 6 | 2.2 | 4.9 | 5.0 |
| decide -> primary (ms) | N | 5 | 23.0 | 25.4 | 40.6 |
| primary -> first write acked (ms) | N | 5 | 6.2 | 7.2 | 29.2 |
| decide -> first write acked (ms) | N | 5 | 29.6 | 31.6 | 69.7 |
| cut -> P frozen (s) | N | 5 | 4.0 | 4.0 | 4.0 |

The decision itself is fast: 13 to 51 ms in W, 30 to 70 ms in N (where R's `fence-peer` handler makes an HTTP round trip to C). What dominates a real replacement is everything before the decision: detecting the loss (about 4 to 5 s here with `ping-int 3`, `timeout 2`; longer with DRBD's defaults of `ping-int 10`, `timeout 6`, not measured) plus ADR 0019's lease. The cut-to-freeze time is also the window in which the old primary can still acknowledge a write only if the replica acknowledges it too: no run showed an acknowledged write that R lacked.

### 3.5 Coverage of the fencing model's partition table

The fencing-model track's table (`spike-fencing-model.md` §7) assumes the control plane is the only proposer. DRBD's W config does not work that way: P and W advance to "degraded on P" on their own. Where that changes the outcome it is marked.

| Model row | Partition | Run(s) | Observed with witness (W) | Observed without witness (N) | Model's safe outcome matched? |
|---|---|---|---|---|---|
| 1 | All connected | smoke-1 | writes replicate | (as W) | yes |
| 2, 12 | P alone, or P dead | W-a-1..6, N-a-1..5 | C promotes R; P frozen, demoted on heal (W automatically, N by C) | same, C's grant through `fence-peer` | yes |
| 3 | R alone | W-c (first 20 s), N-c (first 20 s) | P keeps writing with W, **without C** | P writes after C grants (`fence-peer` → 7) | yes; W reaches it without a proposal |
| 4 | CP alone or down | N-d (first 2 s); W runs never involve C unless proposing | nothing changes | nothing changes | yes |
| 5, 8 | W alone; P+R \| CP+W | W-h | P and R kept replicating with no pause; W alone lost quorum, which affects nothing | not run (no W) | yes |
| 6 | P+W \| R+CP | W-b-1..3; N-a (P \| R+C) | **P keeps writing with W** (model: stops); R refused | R promoted by C; P frozen | safe in both; W is more available than the model, because DRBD lets P+W advance without C |
| 7 | P+CP \| R+W | W-g | P froze (no quorum). R and W **kept quorum**, so R was promotable, but C could not reach R; nothing was promoted and writes stopped for 16 min until heal, then P resumed | N-c's first phase is the same split without W | yes: stops |
| 9 | Only the P–R link | W-e; N-c (first 20 s) | P keeps writing with W; R outdated; C's proposal refused | P writes after C's grant | yes |
| 10 | All apart | W-f | all frozen; R refused | not run | yes |
| 11 | CP down and R dead | W-c (first 20 s, C plays no part) | **P keeps writing with W** (model: stops) | N-d: P frozen until C or R returns | W: writable, not unsafe in any run; N: yes |

Rows 6 and 11 are where DRBD differs from the model as ADR 0019 is written: with a witness, DRBD lets the primary and the witness advance to "degraded on P" without the control plane. The model's note says that is the `witany` variant (a voter other than the control plane may propose running degraded). If the model finds `witany` safe, DRBD's behavior is the safe variant. If not, `quorum-minimum-redundancy 2` does not fix it (W-q: P kept writing); the remaining lever is a `fence-peer` handler that asks the control plane, as in D-c, which turns W into "quorum plus the control plane's vote" and costs availability when the control plane is down.

### 3.6 A dual-primary window for live moves (supervisor's follow-up)

The question: a live move of a microVM may need the source and destination both primary for a moment (DRBD's `allow-two-primaries`). Can that window coexist with the W config, and does the epoch rule still give one writer if a partition hits during it? Each run: P writing; `drbdadm net-options --allow-two-primaries=yes rw` on all three nodes at run time; `drbdadm primary rw` on R; both write (separate block ranges); then a cut 4 s later; heal after 28 s.

- **Switching at run time works.** `net-options --allow-two-primaries=yes` returned 0 on every node with the resource up and P primary, and R's promotion then succeeded in 9 ms with quorum on. `drbdadm adjust` returned it to `no` afterwards (`drbdsetup show --show-defaults`). The man page's warning stands: "a mechanism outside of DRBD then must make sure that writes … happen in a coordinated way" (`drbd.conf-9.0(5)`, `allow-two-primaries`).

| Run | Cut during the window | P ACKs after the cut (excluding the first 0.3 s) | R ACKs after the cut | Outcome | Safe |
|---|---|---|---|---|---|
| D-a-1 | P↔R only (both still reach W) | **394** | **401** | **Both kept quorum and both kept writing.** Each kernel logged `Would lose quorum, but using tiebreaker logic to keep`; each tried to mark the other outdated and failed (`Failed: pdsk( DUnknown -> Outdated ) [far-away]`) but carried on. On heal: `Split-Brain detected but unresolved, dropping connection!`, both `StandAlone`. Recovery by discarding R lost 689 of R's acknowledged writes (all of R's writes from the cut on, including those made while `StandAlone` after the heal) | **no** |
| D-a-2, D-a-3 | P↔R only (repeats) | 347, 357 | 350, 361 | Same as D-a-1 in both: `tiebreaker logic to keep` on both nodes, split brain on heal; discarding R lost 640 and 614 acknowledged writes | **no**, 3 of 3 runs |
| D-b-1 | P cut from R and W | 0 | 405 | P lost quorum and froze; R+W kept quorum. On heal P: `Remote node has more recent data; force secondary!`, its frozen write failed with EIO, clean resync. 0 lost | yes |
| D-c-1 | P↔R only, with C's `fence-peer` vote added to `rw` (`fencing resource-and-stonith`) and C told R is the move's destination | 0 | 380 | Both froze on the cut and both handlers asked C; C granted R (answer 7, epoch 2) and refused P (answer 1). P stayed `suspended:fencing`; on heal it was forced secondary, its frozen write failed with EIO, clean resync. 0 lost | yes |

**This is the one unsafe behavior DRBD allowed in the spike, and it is precise:** with `allow-two-primaries` on, `quorum majority` and a diskless tiebreaker, a cut between the two primaries that leaves both connected to the witness lets *both* keep quorum through the tiebreaker, so both keep acknowledging writes. The tiebreaker is designed to pick one side of a split; here both sides are "the side with the witness". It happened in 3 of 3 runs, and nothing in the logs suggests a race was needed: both sides keep quorum by the same rule.

What makes the window safe here is the control logic, not quorum: adding `fencing resource-and-stonith` with C as the handler (D-c) froze both primaries on the cut and C let exactly one continue. DRBD's guide advises quorum *or* fencing, not both; D-c used both on one resource and behaved correctly in one run, which is not enough to rely on. Unverified: whether a move can avoid the window (destination opens read-only until the source is demoted), which Cloud Hypervisor's migration protocol would decide; and what happens when the partition also cuts C from the destination (then both stay frozen, which is safe but stops the VM).

### 3.7 Randomised cut timing (W-r ×12, N-r ×8)

`race.sh` repeats case (a) with the timing randomised: P is cut from R at a random point 2 to 3 s into the write loop, then, after a random stagger of 0 to 6 s, from W (in W) and from C. C proposes R 10 s after the first cut and the cut heals 8 s later. Summary lines are in `runs/race-summary.txt`.

| Config | Runs | R promoted | R refused | Two writers | Acknowledged writes lost | Copies identical after heal |
|---|---|---|---|---|---|---|
| W | 12 | 8 (stagger 0.7 to 3.5 s) | 4 (stagger 4.5 to 5.7 s): `(-2) Need access to UpToDate data` | 0 | 0 | 12 of 12, `drbdadm verify` 0 out of sync |
| N | 8 | 8 (stagger 0.6 to 5.4 s) | 0 | 0 | 0 | 8 of 8 |

The split in W is the interesting part. When P still reached W for more than about 4 s after losing R, P+W kept quorum, P advanced on its own and R became outdated; R then could not be promoted, and P froze only when W was cut too. The volume then waits for P, which is the epoch rule working (R really was missing acknowledged writes), but it means the outcome of an unclean cut depends on its order. In every run P acknowledged 2 to 4 writes after the first cut, all of which are on R, so they were replicated before the cut took effect. Twenty randomised runs are still far short of the research note's 1,000.

## 4. What could not be verified

- **Races.** One to six runs per case with the cut at a fixed point, plus 20 runs of case (a) with randomised timing (§3.7). That shows each mechanism works; it does not show the absence of a race. The research note's bar (1,000 runs, cuts landing mid-write and mid-state-change) was not reached. The window that matters most, between a cut and the old primary's freeze (2 to 5 s here), was crossed by a write in flight in every W-a and N-a run and never produced an acknowledged write the replica lacked, but six and five samples are not a proof.
- **Real networks and failures.** Cuts are iptables DROP rules inside the guests on one laptop's virtual switch: no real NICs, no asymmetric or flapping links, no packet loss short of a full cut, no power loss, no disk failure, no kernel crash. Lima's own SSH to each VM was never cut, so the harness could always act on every node; a real controller could not.
- **Timeouts.** DRBD's timeouts were shortened (§2); defaults were not run. Detection times scale with them.
- **Three copies, the move to a third node, wake from zero, a restore of the store.** Not run.
- **A volume in use.** The writer used `dd` with O_DIRECT|O_DSYNC on the raw device. No filesystem, VMM or database sat on top, so page-cache reads on a frozen copy (stale reads) were not tested; only a fresh open was.
- **Quorum plus a `fence-peer` handler on `rw` outside the dual-primary case** (the lever left after W-q) was not run as a partition suite; D-c is its only run.
- **The dual-primary window** was run once per case and only with `dd`; Cloud Hypervisor's live migration itself was not run.
- **Platform.** arm64 VMs under Apple's hypervisor, DRBD 9.3.4 and drbd-utils 9.36.1. The managed image's kernel and DRBD build were not tested.

## 5. What this means for the ADRs

ADR 0019's bet holds on DRBD 9.3: both configurations, as designed, kept one writer and lost no acknowledged write in every partition run (the deliberate negatives in §3.3 and the dual-primary window in §3.6 are the exceptions, and they show where the guard lives), and the "no witness" vote can be carried by DRBD's own `fence-peer` hook. The wording should change where it describes a mechanism DRBD does not have.

- **"Each copy of a Portable volume holds an epoch."** DRBD holds no number the store issues; it holds data generation UUIDs, which order copies the same way. Suggest: "Each copy holds the volume's data generation (with DRBD, its generation identifiers), and the store records which generation each epoch began."
- **"A copy rejects any write carrying an older epoch."** Writes carry nothing. What happens is that a copy without its voters' backing blocks its own writes, then fails them when it meets a newer generation. Suggest: "A copy that has lost the authority to write cannot complete a write: it blocks while cut off and fails its writes once it meets a newer generation."
- **"the epoch advances … when a volume is allowed to run degraded on one copy" and "the control plane only proposes it."** True for replacement. With a witness, DRBD advances to "one copy" on its own when the replica drops while the primary and witness agree; the control plane is told afterwards (through DRBD's event stream), not asked. Suggest adding: "With a witness, running degraded is decided by the voters without a proposal; the control plane records the advance from the copy's state events."
- **"This follows DRBD's own quorum rule, in which a former minority cannot regain quorum merely by reconnecting to a diskless tiebreaker."** Confirmed, including across a restart of the minority's DRBD resource (W-c2, W-c3). Keep.
- **"With two copies and no witness, the voters are the two copies and the control plane."** Confirmed, with the mechanism named: DRBD's `fencing resource-and-stonith` calls a handler both when a primary loses its peer and before a node is promoted while its peer is not known to be outdated; the handler is the control plane's vote. Suggest adding that sentence, and that the control plane must grant at most one holder per epoch (a compare-and-set in the store).
- **"Because replication is synchronous, a write is committed only when the replica has checked its epoch and accepted it."** The replica checks nothing per write. Suggest: "Because replication is synchronous, a write completes only while the copy is connected to its replica or still holds a majority of the voters; a copy that cannot reach its replica blocks instead of diverging, unless the voters let it run degraded."
- **Consequences, the no-witness case:** "A volume without a witness that loses its replica while the control plane is unreachable stops writing until the control plane returns." Confirmed (N-d), and it also resumes if the replica returns first. Suggest "until the control plane or the replica returns".
- **New consequence for the no-witness case:** after a replacement, the old primary stays primary with an outdated disk, failing every write, and DRBD will not reconnect it until the control plane demotes it (N-a). Suggest: "After a replacement without a witness, the control plane demotes the old copy when it reappears; DRBD then resyncs it."

- **"Otherwise the volume waits for the current copy to return, or for an explicit decision to accept the data loss, recorded with its actor."** Keep, and add what the decision does in DRBD: `drbdadm primary --force` ignores quorum entirely (W-b2), so if the old holder is only unreachable, not dead, it makes two writers and a split brain in which one side's acknowledged writes are discarded. Suggest adding: "Accepting data loss forces the promotion past the voters, so the control plane first makes sure the old holder cannot write (it is dead, or its node is fenced)."
- **"Live moves prefer the replica's node … then switches."** If the VMM needs the destination open while the source still is (a dual-primary window), the voters alone do not keep one writer: with a witness, a cut between source and destination during the window left both writing in 3 of 3 runs (D-a). Suggest adding: "A live move that needs both copies writable at once runs that window under the control plane's fence: each copy's DRBD asks the control plane before continuing alone, and the control plane lets only the destination continue." (D-c, one run.) Better still, if the VMM allows it, the destination opens only after the source is demoted.
- **New consequence (witness):** "With a witness, DRBD lets the holder continue alone when the replica drops, without the control plane; the control plane learns the new epoch from the copy's events." This is also where DRBD differs from the fencing model's control-plane-only proposer (rows 6 and 11 stay writable).
- **`CONTEXT.md`, Epoch:** if it defines the epoch as a number held by each copy and checked on each write, add that with DRBD it is realised by generation identifiers plus quorum or the control plane's `fence-peer` answer; no per-write check exists.

**What the control logic must add on top of DRBD** (from the runs): a compare-and-set grant of at most one holder per epoch, consulted by the `fence-peer` handler (N, and any dual-primary window); refusing to propose a copy it does not record as current (N; in W DRBD refuses too); demoting an old primary that reappears after a replacement (N, and W with `io-error`); recording the epoch↔generation mapping and DRBD's own degraded advances from `events2` (W); fencing before any `--force`; and never enabling `allow-two-primaries` without the fence. DRBD gives the rest: blocking a primary that lost its majority, refusing a stale or minority promotion in W, failing the old primary's writes with EIO on heal, and resyncing in the right direction from generation UUIDs. Nothing in the epoch rule proved impossible to map.

## 6. How to rerun

On a Mac with Lima 2.x: `experiments/drbd-fencing/rerun.sh`. It creates or checks the three VMs and installs DRBD (`setup.sh`), starts C (`ctl.py serve`), then runs W-b, W-c and N-d through `batch.sh`, printing one `verify` line per run (pass: `lost_acked_per_copy` all 0, `two_writers` false, `copies_identical` true). `RERUN_DUAL=1` adds the unsafe dual-primary case D-a. Every other case is `./batch.sh <name>` (`scen.sh`), `./neg.sh <name>` (negatives and dual-primary, with their config changes and recoveries) or `./scen3.sh <name>` (W-g, W-h, D-c). `./race.sh N rw|rn` repeats the randomised case (§3.7); `QMR=2 ./mkconf.sh` then `./scen3.sh W-q` reruns the `quorum-minimum-redundancy` check. `timing.py` rebuilds the timing table from `runs/`. Machine-specific state stays in `~/.cache/nextgen-drbd-spike/`.

## 7. Left behind

Lima VMs `nextgen-drbd-1`, `nextgen-drbd-2` and `nextgen-drbd-3` on the laptop. Delete them with `limactl delete -f nextgen-drbd-1 nextgen-drbd-2 nextgen-drbd-3`. Machine-specific state (VM addresses, controller state) is in `~/.cache/nextgen-drbd-spike/` on the laptop, outside the repository.

## Independent verification

An independent rerun on the same three VMs (DRBD 9.3.4, drbd-utils 9.36.1), with a new harness in `experiments/drbd-fencing/verify/` (`cases.py`, `breaks.py`, `race.py`, `dual.py`, `vlib.py`, `vctl.py`; run folders and `verify.json` per run in `verify/runs/`). The author's scripts, controller and run folders were not used or changed. Differences from the original harness, chosen to make races likelier: a writer of four threads issuing 4 KiB `O_DIRECT|O_DSYNC` writes (about 870 acknowledged writes per second, against about 15 per second for the original `dd` loop); every cut, heal, snapshot and command scheduled inside the VMs at an absolute time before the run starts, rather than sent from the laptop during it; promotion attempted every 50 ms in a loop rather than once; and a separate controller (`vctl.py`, same grant rule as `ctl.py`) with fault modes (delay, "yes to everyone"). "Lost" means an acknowledged block missing or wrong on a copy after heal and resync; "identical" compares SHA-256 of both backing volumes. The W config is unchanged; `rn` uses the same `fencing resource-and-stonith` with the new handler.

### V.1 Rerun of the key cases

| Case | Note's result | Rerun | P acks after cut | R acks | Lost | Copies identical | Matches? |
|---|---|---|---|---|---|---|---|
| (a) W: P cut from R, W and C; R promoted | safe, 6 runs | Wa ×6 | 0–2, all present on R | 11,251–29,000 | 0 | 6/6 | **yes**. P `suspended:quorum`, then `force secondary`, EIO on its frozen write, resync from R |
| (a) N: P cut from R and C; C grants R | safe with C's demote, 5 runs | Na ×5 | 0–1 | 17,670–18,750 | 0 acknowledged | 2/2 after demote | **yes, with a caveat**. In Na-1..3 the after-heal `drbdadm secondary` on P failed with `(-12) Device is held open by someone`: the writer's frozen I/O had failed with EIO but the process still held the device. P stayed `Primary`, `Outdated` and DRBD refused to resync it (`I shall become SyncTarget, but I am primary!`) until the workload was stopped. Na-4, Na-5 stopped the writer first, then demoted: clean resync |
| (b) P+W against R+C | R refused, 3 runs | Wb ×3 | 15,060–15,818 (P with W) | 0, 122–125 attempts refused with `(-25) No quorum` | 0 | 3/3 | **yes** |
| (c) W: stale R, then R+W vs P alone | R refused, incl. restarts of R, of R and W | Wc, Wc-rR, Wc-rW, Wc-rP, Wc-rAll | 5,545–23,183 | 0; 75–77 attempts each refused (`No quorum` or `Need access to UpToDate data`) | 0 | 5/5 | **yes**, and also with P's and all three nodes' resources restarted |
| (c) N: stale R, C refuses | refused, 1 run | Nc, Nc-rR, Nc-rP | 5,044–20,376 | 0 | 0 | 3/3 | **yes** |
| (d) N: no witness, C unreachable, R lost | P frozen until C or R returns | Nd ×2 | 0 for 31–32 s (`fence-peer helper broken, returned 1`), resumed on heal | n/a | 0 | 2/2 | **yes** |
| `quorum-minimum-redundancy 2` (note's W-q) | "did not freeze P, exactly as without the option" | Wc-2 with `--qmr 2` | 10,072 | 0 | 0 | yes | **partly**. While P and W were together P kept writing (`need 2 for quorum-minimum-redundancy`, `State change failed: No quorum`, as in the note). But when P then lost W too, P **froze** (`susp-io( no -> quorum )`, 0 acks for the last 14 s), whereas without the option (Wc-1) it went on writing alone. The note did not test this second step |

One small difference: the note says that in W-c "R's own disk still read `UpToDate` throughout". In Wc-1, once R and W were back together, R's status read `disk:Outdated quorum:no`. R reads `UpToDate` only while it is alone.

### V.2 Race loops

Two windows judged most dangerous, 50 iterations each, each followed by the acknowledged-write check, sync wait and checksums (`race.py`, `runs/race-A.txt`, `runs/race-B.txt`).

| Loop | What is randomised | n | R promoted | P acks after R's promotion | Split brain | Lost | Unsafe |
|---|---|---|---|---|---|---|---|
| A: P's last ack against R's promotion | Cut P–R at a random instant; cut P–W with a stagger of −1.8 to +5.0 s; R tries `primary` every 50 ms from a random point 0–6 s after the cut | 50 | 42 (2.6–8.0 s after the cut; never sooner than 1.5 s after P's last acknowledged write) | 0 | 0 | 0 | **0** |
| B: both sides still see the witness | Cut only P–R; in 32 runs P's writer pauses around the cut; R tries `primary` every 50 ms | 50 | 0 (every attempt `(-2) Need access to UpToDate data`) | n/a | 0 | 0 | **0** |

In A, P acknowledged writes after the cut in 43 runs (up to 23,869) only while it still had W, i.e. while it legitimately ran degraded; R was then refused in the 8 runs where W stayed with P long enough. The note's §3.7 (20 runs) holds. 100 runs are still well short of a proof.

### V.3 Break cases

| Case | Result | What an operator sees |
|---|---|---|
| W restarts with no memory while partitioned from P, then P+W reunite (Bw-flip) | **safe** | P stays `Primary suspended:quorum quorum:no` with W connected; `resume-io` returns 0 and changes nothing. On heal: `Split-Brain detected, 2 primaries, automatically solved. Sync from peer node`, P resynced from R, 0 lost |
| …and P's resource restarted while frozen (Bw-flip-rP) | **not reached** | P could not be taken down: `(-12) Device is held open by someone` (writers in uninterruptible frozen I/O). A frozen primary cannot be restarted without a reboot |
| All three resources down at once with R stale, back in each of the 6 orders (Brestart-*) | **safe** ×6 | R refused (`No quorum` or `Need access to UpToDate data`) in every order until P was up and connected; R then became primary as `SyncTarget` within 0.1 s of the handshake with P and resynced from P. 0 lost |
| Clock steps: P +1 h, R −1 h, W +30 min, NTP off (Bclock) | **safe** | No effect on DRBD (P froze about 4 s after the cut as usual). Only cross-node log timestamps become meaningless |
| Fence handler slow, answer "yes" after the heal (Bslow-yes) | **safe** | R's grant arrived after P had reconnected; DRBD rechecked and refused (`Multiple primaries not allowed by config`). C's log records a grant to R that never took effect: C must read DRBD's state, not trust its own grant |
| Handler times out (Btimeout) | **stuck, safe** | Both sides `fence-peer helper broken, returned 1`; P frozen, R refused `(-7)` until the heal |
| Handler hangs (Bhang) | **stuck, safe** | P `suspended:fencing` until R returned; then resumed although the handler was still hanging |
| Controller says "yes" to both (Byes-twice) | **unsafe** | Two writers (P 16,110 and R 13,663 acks after the cut); split brain, both `StandAlone`; one side's acknowledged writes lost on recovery. Confirms that N's safety is exactly C's at-most-one grant |
| Heal that breaks again during resync, then the half-synced copy asked to promote (Bflap-mid) | **safe** | R re-cut itself from P and W at 4.6 % of its resync (`disk:Inconsistent`, `replication:SyncTarget done:4.61`); with R+W against P, R's promotion was refused 49 times with `(-2) Need access to UpToDate data`; P kept the volume; 0 lost. A literal one-second heal (Bflap-c-2, Bflap-a-2) never reconnected at all (`connect-int 3`), so it is invisible to DRBD; both safe |
| R's backing device returns errors (Bioerr-R-2, device-mapper `error` target) | **safe** | R detached its disk (`Diskless`); P went on with W; R's promotion after P was lost refused `(-2)`. (Bioerr-R-1 is void: the error table did not load) |
| `primary --force` on R in the P+W / R+C split (Bforce-b) | **unsafe** | As the note's W-b2: two writers, split brain |
| `resume-io` on a frozen P, W config (Bresume-a) | **safe** | No effect on a quorum freeze; heal logged `split-brain-auto-recover` and resynced P from R, 0 acknowledged writes lost |
| `resume-io` on a frozen P, N config (Bresume-n) | **unsafe** | P resumed at once and wrote 11,288 acknowledged blocks while R (granted by C) wrote 12,846; split brain. The man page offers `resume-io` as the manual way out of a failed fence handler |
| `connect --discard-my-data` on the current P (Bdiscard-P) | **safe** (refused) | `(123) --discard-my-data not allowed when primary` |
| `new-current-uuid`, then `new-current-uuid --clear-bitmap`, on a stale R (Bncu-R) | **stuck** | Both accepted (rc 0) on pre-existing data. On heal `split-brain-disconnect`, both `StandAlone`; no data lost only if the operator then discards R |
| `invalidate` on P (Binval-P) | **safe** | P remained `SyncSource`; nothing lost |

Not run: a hard crash of all three VMs at once. During harness debugging VM 1 was hard-stopped twice while P was frozen; it came back with `Marked additional … as out-of-sync based on AL` and resynced from R without loss. That is anecdotal: one run's data was overwritten, so it is not counted.

### V.4 Dual-primary window

`dual.py`: P writing, `allow-two-primaries` switched on, R promoted and writing, window 2–6 s, P–R cut at a random point from 0.5 s before R's promotion to 1 s after the window's end, heal 15 s later.

| Config | Runs | Cut while both primary | Two writers after cut | Split brain | Lost | Unsafe |
|---|---|---|---|---|---|---|
| Quorum plus `fencing resource-and-stonith` asking C (destination R) | 20 | 16 (4 cuts landed before R's promotion) | 0 | 0 | 0 | **0** |
| Quorum only | 5 | 5 | not measured (window too short) | 3 (`Split-Brain detected but unresolved`), both `StandAlone`; the other 2 stuck with `I shall become SyncTarget, but I am primary!` | n/a | **5** |

Harness defect, which matters for reading these: the end-of-window step (`pkill -f v-writer.py; …; drbdadm secondary`) killed its own scheduler, so P stopped writing but **was never demoted**. Every run therefore had both nodes primary at the cut, which is the harder case. The path "window ends cleanly, then a cut" was not exercised. The fenced result supports the note's D-c with 20 runs instead of 1; the quorum-only result agrees with D-a.

### V.5 What DRBD enforces

- **There is no per-write epoch.** A DRBD write carries nothing a peer compares. Generation UUIDs are compared only at connection handshake (`uuid_compare()` in every log here) to choose the sync direction or declare split brain. What stops a replaced primary is that under protocol C it cannot complete a write without its peer, and a primary that loses its peers freezes (`suspended:quorum` in W, `suspended:fencing` in N) before it may continue without them. That is the "implicit epoch": generation UUIDs plus quorum or the `fence-peer` answer. Confirmed in every case-(a) run and both race loops.
- **With a witness, P continues alone without C.** Confirmed: in Wc, Wc-rR, Wc-rW, Wc-rP and Wc-rAll P logged `Would lose quorum, but using tiebreaker logic to keep`, outdated R, and then acknowledged writes with no peer at all after W was cut too. This is the man page's rule: "If all missing nodes are marked as outdated, a partition always has quorum, no matter how small it is".
- **`quorum-minimum-redundancy` does not stop the degraded advance, but it does stop the lone continuation.** It "gates gaining quorum": P+W kept writing with one up-to-date copy, but P alone froze once W also went (Wc-2). So it is a partial lever, not none.
- **A stale R is refused** in W by quorum (guide §5.23.6: "A node that has lost quorum cannot regain quorum by connecting to a diskless node"), across every restart order tried, and in N only by C's answer. R's own disk state is not a safe "current" flag.
- **Everything else is control logic or operator discipline.** `primary --force`, `resume-io` without a witness, `new-current-uuid` on a stale copy, and a controller that grants twice all produce two writers or a split brain, and DRBD accepts each of them.

### V.6 Overstated or wrong claims in the note

1. **§3.3 and §3.5 on `quorum-minimum-redundancy 2` ("does not fix it", "exactly as without the option").** True for P+W after R drops; wrong for P alone after W also drops, which froze with the option and wrote without it (Wc-2 against Wc-1). Row 11 of the model table ("P keeps writing with W") is unchanged; the "P alone, no peer" continuation can be closed with the option.
2. **§5, "After a replacement without a witness, the control plane demotes the old copy when it reappears; DRBD then resyncs it."** Incomplete: the demote fails while anything holds the device open (Na-1..3), and a frozen primary cannot be taken down either (Bw-flip-rP). The control plane must first stop the workload (or the node must be fenced or rebooted).
3. **§3.2 / §5, the no-witness freeze "stops writing until the control plane returns".** True only if nobody runs `resume-io`, which the DRBD man page itself offers as the recovery for a failed handler; doing so produced two writers (Bresume-n). It belongs with `--force` as a data-loss decision.
4. **§3.2, W-c, "R's own disk still read `UpToDate` throughout".** R read `Outdated` once reunited with W (Wc-1).
5. **§3.0, "A copy rejects writes at an older epoch: Confirmed, in a different shape".** Overstated: nothing is rejected per write; the property is "cannot complete" and holds only while no override is used and C grants at most once (Byes-twice, Bforce-b, Bresume-n).
6. **§3.6, D-c "safe in one run".** Now 20 runs, 0 unsafe, but with the source never demoted (above).

Everything else in §3.1–3.7 matched what I measured.

### V.7 The ADR 0019 epoch sentence

"A copy rejects any write carrying an older epoch" cannot be true with DRBD: no write carries an epoch, and no copy checks one. The note's proposed rewording is close, but it should name the conditions under which the block holds. Suggested:

- "A copy that has lost its voters' backing cannot complete a write: under synchronous replication it blocks while cut off (DRBD quorum with a witness, the control plane's `fence-peer` answer without one), and fails its blocked writes once it meets a newer generation. No write carries an epoch, so this holds only while the control plane grants at most one holder per epoch and nobody overrides the block; `primary --force`, `resume-io` and `new-current-uuid` are data-loss decisions, recorded with their actor."
- No-witness consequence: "…stops writing until the control plane or the replica returns. After a replacement, the control plane stops the old copy's workload before demoting it; DRBD then resyncs it."
- If the ADR needs "a copy never continues with no peer at all", it must require `quorum-minimum-redundancy 2` with the witness; the degraded advance by P and the witness still happens without the control plane.

### V.8 Limits of this verification

- **Test environment.** Lima's port forwarder repeatedly stopped forwarding SSH to VM 1 shortly after a cut, although the VM itself was healthy. That is why all steps run inside the VMs from schedules made before the cut. VM 1 was force-restarted twice while this was debugged; run Wa-1 is void for that reason.
- **Harness defects.** The dual-primary loop never demoted P (V.4). Bioerr-R-1, Bclock-1, Bflap-c-1 and Bflap-a-1 are void (shell quoting, a wrong `drbdadm` option); Bioerr-R and Bclock were rerun as -2 and the mid-resync case as Bflap-mid.
- **Sample size.** 100 race iterations and 20 dual-primary runs on one laptop, with tightened timeouts, arm64 only.
- **Run data.** The per-write logs are gzipped and the in-VM duplicate logs deleted, to keep `verify/runs/` at about 65 MB.
- **VMs left running.** The three VMs are left running with `rw` restored to the W config (no fencing, `allow-two-primaries` off) and `rn` using `/usr/local/sbin/v-ask`. The verifier's controller runs on port 8766; its state is in `~/.cache/nextgen-drbd-verify/` on the laptop, outside the repository.

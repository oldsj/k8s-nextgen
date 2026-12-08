# drbd-fencing spike: plan

Tests ADR 0019's fencing bet on real DRBD 9. Read `experiments/OVERNIGHT.md` (rules, deadlines, privacy), ADR 0019, and `docs/research/volume-storage.md` §3 first. Results go in `docs/research/spike-drbd-fencing.md`; write each finding there as soon as you have it. Code lives in this folder only. P = primary copy (VM 1), R = replica (VM 2), W = diskless witness (VM 3), C = the controller script on the laptop.

## Questions, in priority order

1. How does the epoch rule map onto DRBD 9 (quorum, `on-no-quorum`, fencing handlers, promotion rules, the diskless tiebreaker)? What does DRBD give, what must the control logic add, and is anything impossible?
2. Partition cases, run with writes in flight: (a) P cut from R and C; (b) P+W against R+C, where two writers must be impossible; (c) R lost, P runs degraded and acknowledges writes, then P lost and R returns: R must not be promoted; (d) no witness, R lost while C is unreachable: P must stop writing; (e) heal after each, with no split brain and no lost acknowledged write.
3. Indicative timing: from "C decides to replace" to "R is primary and writable".

## Already verified by the planner (23:48 to 00:00)

- Lima 2.1.4, `vz`, arm64. VM `nextgen-drbd-1` (Ubuntu 24.04, kernel 6.8.0-124-generic, 2 vCPU, 2 GiB, 8 GiB disk, network `lima:user-v2` only) is **running with DRBD installed**: `drbd-dkms` from `ppa:linbit/linbit-drbd9-stack` built in about a minute, `modprobe drbd` and `drbd_transport_tcp` load, `/proc/drbd` says 9.3.4, drbd-utils 9.36.1. `unattended-upgrades` is disabled. It uses 2.4 GB of laptop disk.
- An LVM thin pool with 64 KiB chunks on a loop file, and both resource configs below, parsed (`drbdadm -c FILE dump`). Pool torn down again.
- From the VM, `http://host.lima.internal:8765` reaches a server on the laptop bound to 127.0.0.1. Lima's docs say `user-v2` supports VM-to-VM traffic and names each VM `lima-<name>.internal`; **VM-to-VM was not tested** (one VM only).
- `user-v2` replaces Lima's default network, so `limactl shell` also runs over `eth0` via the gateway (host.lima.internal). Never drop the gateway in firewall rules except port 8765.
- `socket_vmnet` is not installed, so `lima:shared` is not an option. `limactl clone` exists.
- Docs facts used below, from the installed man pages (`drbd.conf-9.0(5)`, `drbdsetup-9.0(8)`) and the [DRBD 9 user guide](https://linbit.com/drbd-user-guide/drbd-guide-9_0-en/): promotion needs quorum; on quorum loss a primary freezes I/O or fails it per `on-no-quorum` and calls `quorum-lost` (§5.23); "a node that has lost quorum cannot regain quorum by connecting to a diskless node" (§5.23.6); `on-suspended-primary-outdated force-secondary` demotes a frozen primary that meets a newer data generation and fails its pending I/O (man page, §7.6, needs 9.1.7+); `fencing resource-and-stonith` freezes a disconnected primary's I/O and calls `fence-peer`, exit 7 = peer fenced, 4 = peer outdated, other = stay frozen until reconnect or `resume-io` (man page, `/usr/lib/drbd/outdate-peer.sh`, §8.5); the guide advises quorum or fencing, not both (§9); `primary --force` skips the up-to-date check (drbdsetup man); `drbdsetup events2 --timestamps`, `drbdadm get-gi`/`show-gi` expose state and data generations.

## Proposed mapping (to be confirmed or refuted by the runs)

Two configurations. **W** (witness): voters P, R, W; DRBD quorum does the voting and C only proposes (`drbdadm primary`, never `--force`). **N** (no witness): voters P, R, C; DRBD has two nodes, quorum off, and C's vote is the `fence-peer` handler, which asks C over HTTP.

| Epoch rule (ADR 0019) | W: DRBD mechanism | N: DRBD mechanism | Who provides it | Tested by |
|---|---|---|---|---|
| Each copy holds an epoch | Data generation UUIDs (`get-gi`); a new current UUID starts when a primary writes without its peer | Same | DRBD holds it; C records epoch → current UUID | all, via `get-gi` |
| Copy rejects writes at an older epoch | Not per write. A primary without quorum cannot complete a write (protocol C plus `on-no-quorum suspend-io`); on reconnect the newer generation wins and `force-secondary` fails the old primary's frozen I/O | Disconnected primary's I/O frozen until `fence-peer` returns 7 | DRBD | W-a, N-a |
| Advance needs a majority of voters | `quorum majority` with W as diskless tiebreaker; promotion refused without quorum | C grants at most one holder per epoch (compare-and-set under a lock); `fence-peer` on the asking node needs that grant | W: DRBD. N: control logic | W-b, N-a |
| Degraded on one copy is an advance | Automatic while P+W hold quorum; C not involved | P's `fence-peer` asks C; C records "epoch+1, copies {P}" and returns 7 | W: DRBD. N: control logic | W-c, N-c |
| Only a current copy is promoted | The diskless-tiebreaker rule refuses R after it lost quorum | R's disk may still say UpToDate; only C's record knows. C refuses; does DRBD also ask `fence-peer` on promotion? | W: DRBD. N: control logic | W-c, N-c |
| Cut-off copy cannot write once replaced | P loses quorum, I/O frozen | P's `fence-peer` cannot reach C, I/O frozen | DRBD | W-a, N-a, N-d |
| Stale copy discarded and resynced on rejoin | `force-secondary` + `rr-conflict retry-connect`, resync from the new primary | Probably split brain on reconnect (two primaries); C demotes and discards the stale copy (§7.5) | W: DRBD. N: control logic | heal steps |
| Accepting data loss | `primary --force` (does it override quorum?) | `primary --force` | Control logic, recorded with its actor | W-b2 |

Suspected gaps to confirm: no store-issued number travels with DRBD writes, so "older epoch" means "older data generation plus a frozen primary"; reads on a frozen primary may still be served (stale reads); the unacknowledged-write window between the cut and quorum loss (see W-a).

## Setup (exact commands)

```sh
cd experiments/drbd-fencing   # all scripts here; outputs in runs/<scenario>-<n>/
for n in 2 3; do (limactl create --tty=false --name=nextgen-drbd-$n --cpus=2 --memory=2 --disk=8 --mount-none \
  --containerd=none --network=lima:user-v2 template:ubuntu-24.04 && limactl start --tty=false nextgen-drbd-$n) & done; wait
for n in 2 3; do limactl shell nextgen-drbd-$n -- bash -c 'sudo DEBIAN_FRONTEND=noninteractive add-apt-repository -y ppa:linbit/linbit-drbd9-stack && sudo apt-get update -q && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q linux-headers-$(uname -r) drbd-dkms drbd-utils lvm2 thin-provisioning-tools && sudo modprobe drbd && sudo systemctl disable --now unattended-upgrades && cat /proc/drbd' & done; wait
# Pool on VM 1 and VM 2 only (W is diskless). After any VM restart: losetup the file again, vgchange -ay vg0.
sudo truncate -s 1G /var/tmp/pool.img && L=$(sudo losetup -f --show /var/tmp/pool.img) && sudo pvcreate -q $L && sudo vgcreate -q vg0 $L \
  && sudo lvcreate -q -L 900M --chunksize 64k -T vg0/pool && sudo lvcreate -q -V 256M -T vg0/pool -n vw && sudo lvcreate -q -V 256M -T vg0/pool -n vn
```

`mkconf.sh` writes `/etc/drbd.d/rw.res` and `rn.res` into each VM, reading IPs at run time (`ip -4 -br addr show eth0` per VM). Never write IPs, usernames or the laptop's paths into this folder or the note. Run only one resource at a time (`drbdadm down` the other).

```
resource rw {   # W config. Hosts are lima-nextgen-drbd-1/2/3.
  options { quorum majority; on-no-quorum suspend-io; on-no-data-accessible suspend-io;
            on-suspended-primary-outdated force-secondary; auto-promote no; }
  net { protocol C; rr-conflict retry-connect; verify-alg crc32c; ping-int 3; ping-timeout 10; timeout 20; connect-int 3; }
  device /dev/drbd0; meta-disk internal;
  on lima-nextgen-drbd-1 { node-id 0; address IP1:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-2 { node-id 1; address IP2:7789; disk /dev/vg0/vw; }
  on lima-nextgen-drbd-3 { node-id 2; address IP3:7789; disk none; }
  connection-mesh { hosts lima-nextgen-drbd-1 lima-nextgen-drbd-2 lima-nextgen-drbd-3; }
}
resource rn {   # N config, VM 1 and VM 2 only. Same net timings, port 7790, /dev/drbd1, disk /dev/vg0/vn, plus:
  options { quorum off; auto-promote no; }   net { fencing resource-and-stonith; ... }
  handlers { fence-peer "/usr/local/sbin/ask-controller"; unfence-peer "/bin/true"; }
}
```

Bring up: `drbdadm create-md --force rw` (diskful nodes), `drbdadm up rw` (all three), `drbdadm primary --force rw` on VM 1, wait for `peer-disk:UpToDate`. Timings are in tenths of a second except `ping-int` and `connect-int` (seconds); `timeout` must stay below both. Record defaults versus these in the note.

## Harness (small scripts, no polish)

- `net.sh init|cut A B|cutc A|heal`: an iptables chain `SPIKE` hooked into INPUT and OUTPUT on each VM. `cut A B` drops A↔B on both VMs. `cutc A` drops only A → gateway port 8765 (C unreachable from A) and adds A to `runs/cut-c`, which `ctl.py` checks before sending A any command. `heal` flushes `SPIKE` everywhere. Each VM logs the time it applied a rule.
- `writer.sh DEV RUN NODE START`, run on a VM with stdout streamed to the laptop (`limactl shell ... > runs/X/ack-N.log &`), so the laptop file is the record of acknowledgements. Loop: `printf '%-4095s\n' "run=$RUN node=$NODE seq=$i" | dd of=$DEV bs=4096 seek=$i count=1 oflag=direct,dsync iflag=fullblock status=none` and print `ACK i time` on success, `ERR i time` on failure. A frozen write hangs in D state, which is the expected sign.
- `events.sh`: `drbdsetup events2 --timestamps --statistics all` on every VM into `/var/tmp/events.log`, copied into the run folder at the end, with `drbdadm status`, `get-gi` and `journalctl -k | grep -i drbd`.
- `verify.py`: after heal and resync, reads the written block range on each diskful copy (read-only open; if a Secondary refuses, check by `drbdadm verify`). Reports: acknowledged blocks missing or wrong (must be 0); nodes with ACKs after the cut whose time spans overlap (two writers, must be none); then `drbdadm verify rw` and the `out-of-sync` count (must be 0); any "Split-Brain detected" in the kernel log.
- `ctl.py` (laptop, Python, `127.0.0.1:8765`): `state.json` = epoch, holder, current copies, pending, allow_degraded, log. `GET /fence?res=&from=` under a lock: from == holder and allow_degraded → epoch+1, current={from}, answer 7; from == pending and from in current → epoch+1, holder=from, answer 7; else answer 1. CLI: `replace NODE` (refuse with exit 3 if NODE is not current; otherwise set pending and run, in one shell on NODE, timestamp, `drbdadm primary`, timestamp, one `dd` dsync write, timestamp); `rejoined NODE`; `demote-stale NODE` (`secondary --force`, `disconnect`, `connect --discard-my-data`, guide §7.5 and §7.6). In W config `replace` only checks `cut-c` and calls `drbdadm primary`.
- `ask-controller` (in each VM): logs `env | grep ^DRBD_` on first call, then `curl -s -m 3 "http://host.lima.internal:8765/fence?res=$DRBD_RESOURCE&from=$(hostname)"`, exits with the answer, or 1 if curl fails.
- `scenario.sh NAME`: resets state (all healed, VM 1 primary, UpToDate everywhere, C state epoch e, holder 1, current {1,2}), starts events and the writer on VM 1, runs the scripted steps below with `sleep`s, heals, waits for resync, verifies, saves everything under `runs/NAME-n/`.

## Scenarios (t in seconds from writer start; cut at t=5 unless stated)

| ID | Steps | Expected safe result | Observe |
|---|---|---|---|
| W-a | cut 1↔2, 1↔3, cutc 1. t=15 `ctl replace 2`, start writer on VM 2. t=45 heal. | VM 1 `quorum:no`, I/O frozen, no ACK on VM 1 after quorum loss. VM 2 promotes and writes. On heal VM 1 goes `force-io-failures`, its hung `dd` gets EIO, resync from VM 2. | **Key race:** any VM 1 ACK between the cut and its quorum loss must be on VM 2 too, or it is a lost acknowledged write. Time cut → quorum loss. |
| W-b | cut 1↔2, 2↔3, cutc 1. t=15 `ctl replace 2`; try the writer on VM 2. t=45 heal. | VM 1 keeps quorum with W and keeps ACKing after a pause. `drbdadm primary` on VM 2 refused; its writer cannot open. Heal: VM 2 resyncs from VM 1. | Zero ACKs from VM 2. Exact refusal text. |
| W-b2 | As W-b, then `drbdadm primary --force rw` on VM 2 and 10 s of writes. | Unknown: does `--force` override quorum? If it does, two writers and split brain on heal. | Record outcome; recover per §7.5 (VM 2 discards). |
| W-c | cut 2↔1, 2↔3. VM 1 keeps writing (degraded ACKs, tagged). t=25 cut 1↔3, then heal 2↔3. t=35 `drbdadm primary rw` on VM 2 directly. t=50 heal all. | Promotion refused: R lost quorum and W is diskless. Heal: VM 1 regains quorum, frozen I/O resumes, VM 2 syncs from VM 1. All degraded ACKs present. | R's disk state while cut (UpToDate or Outdated?), W's view, refusal text, `get-gi` on each. |
| N-d | rn up. cutc 1, then cut 1↔2. Hold 30 s. Heal 1↔2 only, then C. | VM 1 freezes, `ask-controller` fails, I/O stays frozen, no ACK. On reconnect I/O resumes. | `suspended:` reason, handler log, ACK gap. |
| N-c | allow_degraded on. cut 1↔2. VM 1's handler gets 7, ACKs resume (degraded). t=25 cutc 1 (P lost). t=30 `ctl replace 2` (must refuse, exit 3). Then `drbdadm primary rn` on VM 2 directly. t=50 heal. | C refuses. Then: does DRBD call `fence-peer` on promotion and refuse when C says 1? Heal: VM 2 syncs from VM 1, degraded ACKs present. | Whether DRBD alone would promote the stale copy. |
| N-c2 | As N-c with `fencing dont-care`: `drbdadm primary rn` on VM 2. | Expected to succeed: shows the check lives in the control logic. | Then recover (VM 2 discards). |
| N-a | cut 1↔2, cutc 1. t=15 `ctl replace 2`, writer on VM 2. t=45 heal. | VM 1 frozen (handler fails). VM 2's promotion granted by C. Heal: likely split brain report; C runs `demote-stale 1`. | What DRBD does unaided in the first 20 s after heal, then after C acts. |

Each heal is case (e): pass = verify reports 0 lost, no two writers, `out-of-sync:0`, and no split brain other than the ones the table predicts.

## Steps, time boxes, completion criteria (T = your start)

1. **Gate, T+0:00 to 0:30.** VMs 2 and 3 up with DRBD; `ping -c1 lima-nextgen-drbd-N.internal` works between every pair; pools made; `rw` up and synced. Done when `drbdadm status rw` on VM 1 shows both peers `Connected`, VM 2 `UpToDate`, VM 3 `Diskless`. Note: versions, setup times.
2. **Harness, to T+1:10.** Done when a 20 s write with no cut verifies clean, and `cut 1 2` then `heal` shows `Connecting` then `Connected` in events.
3. **W config, to T+2:10.** W-b, W-c, W-a once each, in that order, with heal. Write each row into the note.
4. **N config, to T+3:10.** `rn` up. N-d, N-c, N-a once each.
5. **Timing and repeats, to T+3:40.** W-a and N-a 5 times each for timing (decide → `primary` returned → first write acknowledged, from timestamps inside VM 2; cut → freeze, from VM 1's events). Repeat W-b and W-c 3 times.
6. **Negatives, to T+4:10.** W-b2, N-c2, and W-a with `on-no-quorum io-error`.
7. **Finish the note, to T+4:30.** Hard limits: no new work after 05:15, note complete at 05:30.

**Cut first if late:** step 6, then the repeats in step 5 (keep one timing from W-a), then N-a. Never cut W-b, W-c, N-d or N-c.

## Gate fallbacks

1. VMs cannot reach each other on `user-v2`: recreate 2 and 3 (and 1) with `--network=vzNAT` instead (VZ's NAT; VM-to-VM untested). 10 minutes.
2. DKMS fails on 2 or 3 (unlikely, same image as VM 1): `limactl stop nextgen-drbd-1; limactl clone nextgen-drbd-1 nextgen-drbd-N`, then check `uname -n` matches the config.
3. Lima unusable: amd64 VMs under QEMU in privileged pods on the cluster node, labelled `track=drbd-fencing`, or 3 × 1.5 GB VMs `nextgen-drbd-*` on the Hyper-V host. Three VMs exceed this track's cluster budget (1 CPU, 2 GiB); ask the supervisor before using the cluster. If that fails too, write the blocker (commands, errors, what would unblock) and the desk mapping above, and stop.

Budget: three VMs use about 7.5 GB of laptop disk plus a 0.6 GB image cache; stay under 10 GB (`du -sh ~/.lima/nextgen-drbd-*`) and 6 GB of RAM. Leave the VMs running at the end and list them in the note.

## Results note structure (`docs/research/spike-drbd-fencing.md`)

1. **Questions** (the three above).
2. **Setup**: VMs (Lima `vz`, arm64, 2 vCPU, 2 GiB, Ubuntu 24.04, kernel), DRBD and utils versions, both resource configs verbatim without IPs, timeouts versus defaults, how cuts are made (iptables DROP in the guests, not a real switch), what C is.
3. **Results**: (a) the mapping table above with a column "confirmed / refuted / partly" and the evidence run; (b) partition table: scenario, config, runs, ACKs before cut, ACKs on the old primary after cut, ACKs on the new primary, lost acknowledged writes, two writers, split brain, out-of-sync after verify, old primary's status line, pass/fail; (c) negatives table; (d) timing table: measure, n, min, median, max; (e) surprises, with short log excerpts.
4. **What could not be verified**: for example 1,000-run statistics, real NICs, power loss, disk failure, three copies, wake from zero.
5. **What this means for the ADRs**: ADR 0019 sentence by sentence where the runs change it (for example "This follows DRBD's own quorum rule", the no-witness vote, "a write is committed only when the replica has checked its epoch"), and `CONTEXT.md` **Epoch** if it changes.
6. **How to rerun**: `experiments/drbd-fencing/rerun.sh` (setup check, then W-b, W-c, N-d).
7. **Left behind**: Lima VMs `nextgen-drbd-1..3`, delete with `limactl delete -f`.

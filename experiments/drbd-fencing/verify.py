#!/usr/bin/env python3
"""verify.py RUN_DIR RES [CUT_TIME]: checks acknowledged writes against every diskful copy after heal.
Reads backing devices directly (data starts at offset 0 with internal metadata), compares sha256 of the data
area across copies, runs drbdadm verify and reports out-of-sync. Prints a one-line summary at the end."""
import glob, json, os, re, subprocess, sys, time

run_dir, res = sys.argv[1], sys.argv[2]
cut = float(sys.argv[3]) if len(sys.argv) > 3 else None
run = re.search(r"RUN=(\S+)", open(os.path.join(run_dir, "run.env")).read()).group(1)
lv = "/dev/vg0/vw" if res == "rw" else "/dev/vg0/vn"


def vm(n, cmd):
    return subprocess.run(["limactl", "shell", "--workdir", "/", f"nextgen-drbd-{n}", "sudo", "bash", "-c", cmd],
                          capture_output=True, text=True).stdout


acks = {}  # (node, start) -> {seq: time}
for f in glob.glob(os.path.join(run_dir, "ack-*.log")):
    node, start = map(int, re.search(r"ack-(\d+)-(\d+)\.log", f).group(1, 2))
    for line in open(f):
        p = line.split()
        if p and p[0] == "ACK":
            acks.setdefault((node, start), {})[int(p[1])] = float(p[2])
out = {"run": run, "acks": {f"{k[0]}@{k[1]}": len(v) for k, v in acks.items()}}
if cut:
    after = {}
    for (node, start), d in acks.items():
        ts = [t for t in d.values() if t > cut]
        if ts:
            after[node] = after.get(node, []) + ts
    out["acks_after_cut"] = {n: len(t) for n, t in after.items()}
    spans = {n: (min(t), max(t)) for n, t in after.items()}
    out["spans_after_cut"] = {n: [round(a - cut, 2), round(b - cut, 2)] for n, (a, b) in spans.items()}
    ns = list(spans)
    out["two_writers"] = any(spans[a][0] <= spans[b][1] and spans[b][0] <= spans[a][1]
                             for i, a in enumerate(ns) for b in ns[i + 1:])
size = int(vm(1, f"echo $(( $(cat /sys/block/drbd{0 if res == 'rw' else 1}/size) * 512 ))").strip() or 0)
lost = {}
sums = {}
for n in (1, 2):
    found = {}
    for (node, start), d in acks.items():
        if not d:
            continue
        txt = vm(n, f"/usr/local/sbin/readblocks.py {lv} {start} {max(d) + 1}")
        for line in txt.splitlines():
            b, hdr = line.split(" ", 1)
            found[int(b)] = hdr
    miss = []
    for (node, start), d in acks.items():
        for seq in d:
            if found.get(start + seq) != f"run={run} node={node} seq={seq}":
                miss.append(f"{node}@{start}+{seq}")
    lost[n] = miss
    if size:
        sums[n] = vm(n, f"dd if={lv} bs=4096 count={size // 4096} iflag=direct status=none | sha256sum").split()[0][:16]
out["lost_acked_per_copy"] = {n: len(m) for n, m in lost.items()}
out["lost_examples"] = {n: m[:10] for n, m in lost.items() if m}
out["sha256_data_area"] = sums
out["copies_identical"] = len(set(sums.values())) == 1 if sums else None
# online verify from node 1 (if connected)
vm(1, f"drbdadm verify {res}")
for _ in range(60):
    st = vm(1, f"drbdsetup status {res} --verbose --statistics")
    if "Verify" not in st:
        break
    time.sleep(1)
oos = re.findall(r"out-of-sync:(\d+)", st)
out["out_of_sync_kib_after_verify"] = [int(x) for x in oos]
kern = vm(1, "journalctl -k --no-pager | grep -ci 'split-brain'") + vm(2, "journalctl -k --no-pager | grep -ci 'split-brain'")
out["split_brain_lines_total_since_boot"] = [int(x) for x in kern.split()]
print(json.dumps(out))
open(os.path.join(run_dir, "verify.json"), "w").write(json.dumps(out, indent=1))

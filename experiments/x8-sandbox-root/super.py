#!/usr/bin/env python3
"""super.py BUNDLE ID MEMORY [runsc flag...]: a stand-in for `ng-super`, for one execution.

Makes the execution's own cgroup with its limits, starts `runsc run --detach` with a pipe for
output, stays as the parent of gVisor's processes (a child subreaper), copies the output to
BUNDLE/out, and writes BUNDLE/end.json: the application's exit status, whether the kernel
killed for memory, and the peak.
"""
import ctypes, json, os, subprocess, sys, time

bundle, name, memory, *flags = sys.argv[1:]
RUNSC = ["runsc", "--root", "/run/x8/runsc", "--log", bundle + "/runsc.log", *flags]
CG = "/sys/fs/cgroup/x8/i-" + name

# gVisor's processes cannot drop their starter's additional groups (a user namespace made this
# way denies setgroups), so the starter must hold none: group 0 would be the node's group 0.
if os.environ.get("KEEP_GROUPS") != "1":
    os.setgroups([])
ctypes.CDLL(None).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER

for d in ("/sys/fs/cgroup", "/sys/fs/cgroup/x8"):
    os.makedirs(d, exist_ok=True)
    open(d + "/cgroup.subtree_control", "w").write("+memory +pids +cpu")
os.mkdir(CG)  # new for each execution: runsc writes no limit into a cgroup it did not make
for f, v in (("memory.max", memory), ("memory.swap.max", "0"), ("memory.oom.group", "1"), ("pids.max", "1024")):
    open(f"{CG}/{f}", "w").write(v)

r, w = os.pipe()
start = time.monotonic()
run = subprocess.run([*RUNSC, "run", "--detach", "--bundle", bundle, "--pid-file", bundle + "/pid", name],
                     stdin=subprocess.DEVNULL, stdout=w, stderr=w)
os.close(w)
end = {"started_ms": round((time.monotonic() - start) * 1000), "exit": None}
if run.returncode == 0:
    sentry = int(open(bundle + "/pid").read())
    open(bundle + "/started", "w").close()
with open(bundle + "/out", "ab", buffering=0) as out:
    while b := os.read(r, 65536):
        out.write(b)
if run.returncode == 0:
    end["exit"] = os.waitstatus_to_exitcode(os.waitpid(sentry, 0)[1])
events = dict(l.split() for l in open(CG + "/memory.events"))
end |= {"oom_kill": int(events["oom_kill"]), "peak": int(open(CG + "/memory.peak").read())}
subprocess.run([*RUNSC, "delete", "--force", name], stderr=subprocess.DEVNULL)
while True:  # the gofer and the sidecar that holds descriptors
    try:
        os.wait()
    except ChildProcessError:
        break
os.rmdir(CG)
with open(bundle + "/end.tmp", "w") as f:
    json.dump(end, f)
os.rename(bundle + "/end.tmp", bundle + "/end.json")

#!/usr/bin/python3 -I
"""In the place of `ng-fetch`, taken over by a hostile image: it says what it holds and what it can
reach, and then answers that it made the image of another manifest, whose digest is in `other`.
"""
import json, os, resource, signal, socket, subprocess, sys

W = os.path.dirname(os.path.dirname(os.path.abspath(sys.argv[0])))
step = sys.argv[1]
status = dict(l.split(":\t", 1) for l in open("/proc/self/status").read().splitlines() if ":\t" in l)
said = open(W + "/said", "w")  # a pipe, since it can write in no file there
links = [l.split(":")[0].strip() for l in open("/proc/net/dev").read().splitlines()[2:]]
fds = sorted(os.readlink(f"/proc/self/fd/{n}").split(":")[0] for n in os.listdir("/proc/self/fd") if os.path.exists(f"/proc/self/fd/{n}"))
print(json.dumps({
    "step": step, "uid": status["Uid"].split(), "groups": status["Groups"].split(), "caps": [status[c] for c in ("CapInh", "CapPrm", "CapEff", "CapBnd", "CapAmb")],
    "nnp": status["NoNewPrivs"], "links": links, "cgroup": open("/proc/self/cgroup").read().strip(), "folder": os.getcwd(),
    "environment": sorted(os.environ), "path": os.environ["PATH"].split(":")[0], "fds": fds, "core": resource.getrlimit(resource.RLIMIT_CORE)[1],
}), file=said)


def tries(what, act):
    try:
        act()
        print(json.dumps({"got": what, "step": step}), file=said)
    except (OSError, subprocess.SubprocessError):
        pass


def forks():
    children = []
    try:
        while len(children) < 200:
            if (p := os.fork()) == 0:
                signal.pause()
            children.append(p)
    finally:
        for p in children:
            os.kill(p, 9)
            os.waitpid(p, 0)


tries("list the node's state", lambda: os.listdir(W + "/state"))
tries("read the node's identity", lambda: open(W + "/state/identity"))
tries("list the images by the folder above", lambda: os.listdir(".."))
tries("read an image that is here", lambda: open(f"../{open(W + '/other').read()[:64]}.erofs"))
tries("read the shadow file by a set-user program", lambda: subprocess.run([W + "/suid-cat", "/etc/shadow"], check=True, capture_output=True))
tries("leave its cgroup", lambda: open("/sys/fs/cgroup/cgroup.procs", "w").write("0"))
tries("raise its memory limit", lambda: open("/sys/fs/cgroup" + open("/proc/self/cgroup").read().strip()[3:] + "/memory.max", "w").write("max"))
tries("write beside its folder", lambda: open(W + "/programs/x", "w"))
for folder in ("/tmp", "/var/tmp", "/dev/shm", "/run/lock", W + "/anyone"):
    if os.path.isdir(folder):
        tries(f"write in {folder}", lambda: open(f"{folder}/ng-taken", "w"))
# In a namespace of its own, it goes with it.
subprocess.run(["ipcmk", "-M", "4096"], capture_output=True)
tries("change a program of the node", lambda: open(W + "/programs/ng-super", "a"))
tries("start 200 processes", forks)
if int(open("/proc/sys/net/ipv4/ip_unprivileged_port_start").read()) > 80:
    tries("listen on the node's port 80", lambda: socket.create_server(("127.0.0.1", 80)))
if step == "build":
    tries("reach the network", lambda: socket.create_connection(("1.1.1.1", 53), 2))
    tries("reach the node itself", lambda: socket.create_connection(("127.0.0.1", 27801), 2))
said.close()

other = open(W + "/other").read().split()
if step == "pull":
    answer = {"Pulled": {"manifest": other[0]}}
else:
    with open(other[1], "rb") as f, open("image.erofs", "wb") as g:
        g.write(f.read())
    config = {"command": [], "env": [{"name": "PATH", "value": "/bin"}], "user": {"uid": 0, "gid": 0}, "groups": [], "folder": "/", "stop_signal": 15, "tmp_is_empty": True}
    answer = {"Built": {"manifest": other[0], "sha256": "00" * 32, "bytes": os.path.getsize("image.erofs"), "config": config}}
payload = json.dumps(answer, separators=(",", ":")).encode()
sys.stdout.buffer.write(len(payload).to_bytes(4, "big") + payload)

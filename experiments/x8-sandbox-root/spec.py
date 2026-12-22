#!/usr/bin/env python3
"""spec.py BUNDLE [key=value ...]: writes BUNDLE/config.json for one instance.

This is the spec the README recommends. Every departure from it is a key, so a run can take
one piece out: base=none (no user mapping), root=DIR (an unpacked root), user=UID:GID,
overlay=, size=, vol=SRC:DST[:idmap][:ro], directfs=on|off, scratch=/run, tmp=SIZE or none,
caps=a,b, mem=BYTES, netns=PATH, arg=...
"""
import json, os, sys

bundle, opts, args, vols, env, scratch = sys.argv[1], {}, [], [], [], []
for a in sys.argv[2:]:
    k, v = a.split("=", 1)
    {"arg": args, "vol": vols, "env": env, "scratch": scratch}[k].append(v) if k in ("arg", "vol", "env", "scratch") else opts.update({k: v})

NINE = "CHOWN DAC_OVERRIDE FOWNER FSETID KILL SETGID SETUID SETPCAP NET_BIND_SERVICE"
image = json.load(open(opts["config"]))["config"]
base = opts.get("base", "1000000000")
mapped = [] if base == "none" else [{"containerID": 0, "hostID": int(base), "size": 65536}]
uid, _, gid = (opts.get("user") or image.get("User") or "0").partition(":")
caps = ["CAP_" + c for c in opts.get("caps", NINE).replace(",", " ").split()]
mem = int(opts.get("mem", 512 << 20))

mounts = [
    {"destination": "/proc", "type": "proc", "source": "proc"},
    {"destination": "/dev", "type": "tmpfs", "source": "tmpfs", "options": ["nosuid", "strictatime", "mode=755", "size=65536k"]},
    {"destination": "/dev/pts", "type": "devpts", "source": "devpts", "options": ["nosuid", "noexec", "newinstance", "ptmxmode=0666", "mode=0620", "gid=5"]},
    {"destination": "/dev/shm", "type": "tmpfs", "source": "shm", "options": ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]},
    {"destination": "/sys", "type": "sysfs", "source": "sysfs", "options": ["nosuid", "noexec", "nodev", "ro"]},
]
if opts.get("tmp", "64m") != "none":  # left out, gVisor mounts one with no size on an empty /tmp
    mounts.append({"destination": "/tmp", "type": "tmpfs", "source": "tmp",
                   "options": ["nosuid", "nodev", "mode=1777", "size=" + opts.get("tmp", "64m")]})
for s in scratch:
    mounts.append({"destination": s, "type": "tmpfs", "source": "scratch",
                   "options": ["nosuid", "nodev", "mode=0755", "size=16m", f"uid={uid}", f"gid={gid or uid}"]})
annotations = {}
for n, v in enumerate(vols):
    src, dst, *how = v.split(":")
    m = {"destination": dst, "type": "bind", "source": src, "options": ["bind", "rw", "nosuid", "nodev"]}
    if "ro" in how:
        m["options"][1] = "ro"
    if "idmap" in how:  # runsc makes the id-mapped mount itself
        m["uidMappings"] = m["gidMappings"] = mapped
    mounts.append(m)
    # A volume is read and written by gVisor's kernel itself (directfs, gVisor's default), for its
    # speed. Any other mount goes through the gofer, so with no volume the kernel opens no file.
    if opts.get("directfs", "on" if "idmap" in how else "off") == "off":
        for k, x in (("source", src), ("type", "bind"), ("share", "shared"), ("directfs", "off")):
            annotations[f"dev.gvisor.spec.mount.m{n}.{k}"] = x

namespaces = [{"type": t} for t in ("pid", "mount", "ipc", "uts")]
namespaces.append({"type": "network", **({"path": opts["netns"]} if "netns" in opts else {})})
if mapped:
    namespaces.append({"type": "user"})

spec = {
    "ociVersion": "1.2.0",
    "hostname": opts.get("hostname", "x8"),
    "root": {"path": opts.get("root", os.path.join(bundle, "root")), "readonly": False},
    "process": {
        "terminal": False,
        "user": {"uid": int(uid), "gid": int(gid or uid)},
        "args": args or (image.get("Entrypoint") or []) + (image.get("Cmd") or []),
        "env": (image.get("Env") or []) + env,
        "cwd": image.get("WorkingDir") or "/",
        "capabilities": {k: caps for k in ("bounding", "effective", "permitted")},
        "noNewPrivileges": True,
        "rlimits": [{"type": "RLIMIT_NOFILE", "hard": 65536, "soft": 65536}],
    },
    "mounts": mounts,
    "linux": {
        "namespaces": namespaces,
        "uidMappings": mapped,
        "gidMappings": mapped,
        "cgroupsPath": opts["cgroup"],
        "resources": {"memory": {"limit": mem, "swap": mem}, "pids": {"limit": 1024}},
    },
}
if "erofs" in opts:
    annotations.update({
        "dev.gvisor.spec.rootfs.source": opts["erofs"],
        "dev.gvisor.spec.rootfs.type": "erofs",
        "dev.gvisor.spec.rootfs.overlay": opts.get("overlay", "self"),
        "dev.gvisor.spec.rootfs.options": "size=" + opts.get("size", "256m"),
    })
if annotations:
    spec["annotations"] = annotations
json.dump(spec, open(os.path.join(bundle, "config.json"), "w"), indent=1)

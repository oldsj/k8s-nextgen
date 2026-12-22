#!/usr/bin/env python3
"""merge.py LAYOUT OUT.tar OUT.json: one image of an OCI layout as one merged tar stream.

Reads the layers as streams and creates no path the image names. A stand-in for
`ng-fetch build` in this spike: it refuses nothing a hostile image may do, and must not be
reused for that. OUT.json gets the image's config.
"""
import gzip, io, json, os, platform, shutil, subprocess, sys, tarfile, tempfile

layout, out_tar, out_json = sys.argv[1:4]
blob = lambda d: os.path.join(layout, "blobs", *d.split(":", 1))
arch = {"aarch64": "arm64", "x86_64": "amd64"}[platform.machine()]


def manifest(desc):
    m = json.load(open(blob(desc["digest"])))
    if "manifests" not in m:
        return m
    for d in m["manifests"]:
        p = d.get("platform", {})
        if p.get("architecture") == arch and p.get("os") == "linux":
            return manifest(d)
    sys.exit("no manifest for " + arch)


man = manifest(json.load(open(os.path.join(layout, "index.json")))["manifests"][0])
shutil.copyfile(blob(man["config"]["digest"]), out_json)


def norm(name):
    return "/".join(p for p in name.split("/") if p not in ("", "."))


layers = []
for l in man["layers"]:
    f = tempfile.TemporaryFile(dir=os.path.dirname(os.path.abspath(out_tar)))
    if l["mediaType"].endswith("zstd"):
        subprocess.run(["zstd", "-dc", blob(l["digest"])], stdout=f, check=True)
    else:
        with open(blob(l["digest"]), "rb") as b:
            gz = b.read(2) == b"\x1f\x8b"
            b.seek(0)
            shutil.copyfileobj(gzip.GzipFile(fileobj=b) if gz else b, f, 1 << 20)
    f.seek(0)
    layers.append(tarfile.open(fileobj=f, mode="r:"))

# From the lowest layer up: what each path is now, and which stored file its content is.
now, content = {}, {}


def drop(path, itself):
    for p in [p for p in now if p.startswith(path + "/") or (itself and p == path) or path == ""]:
        now.pop(p), content.pop(p, None)


for n, t in enumerate(layers):
    entries, hides = [], []
    for m in t:
        path = norm(m.name)
        base = path.rsplit("/", 1)[-1]
        if base == ".wh..wh..opq":
            hides.append((path[: -len(base)].rstrip("/"), False))
        elif base.startswith(".wh."):
            hides.append((path[: -len(base)] + base[4:], True))
        else:
            entries.append((path, m))
    for h in hides:  # a whiteout hides lower layers only
        drop(*h)
    for path, m in entries:
        if path == "":
            continue
        old = now.get(path)
        if old and old.isdir() and not m.isdir():
            drop(path, True)
        if m.islnk():
            to = norm(m.linkname)
            if to not in content:
                sys.exit("hard link to nothing: " + path)
            content[path] = content[to]
            m = now[to]
        elif m.isreg():
            content[path] = (n, m)
        now[path] = m

first = {}  # stored file -> the path it was written at
with tarfile.open(out_tar, "w", format=tarfile.PAX_FORMAT) as out:
    for path in sorted(now, key=lambda p: p.split("/")):
        src = now[path]
        m = tarfile.TarInfo(path)
        m.type, m.mode, m.uid, m.gid, m.mtime = src.type, src.mode, src.uid, src.gid, src.mtime
        m.linkname, m.devmajor, m.devminor = src.linkname, src.devmajor, src.devminor
        m.pax_headers = {k: v for k, v in src.pax_headers.items() if k.startswith("SCHILY.xattr.")}
        if path not in content or not src.isreg():
            out.addfile(m)
            continue
        n, stored = content[path]
        if (n, stored.offset_data, stored.name) in first:
            m.type, m.linkname = tarfile.LNKTYPE, first[(n, stored.offset_data, stored.name)]
            out.addfile(m)
        else:
            first[(n, stored.offset_data, stored.name)] = path
            m.size = src.size
            out.addfile(m, layers[n].extractfile(stored))
print(f"{len(now)} entries from {len(layers)} layers")

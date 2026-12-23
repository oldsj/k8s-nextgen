"""Makes images: tar entries down to the byte, and the documents that name them."""
import gzip, hashlib, json, struct, subprocess

OCI = "application/vnd.oci.image."
ARCH = {"Arm64": "arm64", "Amd64": "amd64"}


def raw(name, kind=b"0", size=0, link=b"", mode=0o644, uid=0, gid=0, mtime=1_600_000_000, dev=(0, 0), magic=b"ustar\x0000", sum_off=0, fields=None, rest=b""):
    """One header block. A number may be bytes, to be written as they are."""

    def n(value, wide):
        if isinstance(value, bytes):
            return value.ljust(wide, b"\0")
        if 0 <= value < 8 ** (wide - 1):
            return b"%0*o\0" % (wide - 1, value)
        return bytes([0x80 if value >= 0 else 0xFF]) + (value % (1 << (8 * (wide - 1)))).to_bytes(wide - 1, "big")

    b = bytearray(512)
    b[0:100] = name[:100].ljust(100, b"\0")
    b[100:108], b[108:116], b[116:124] = n(mode, 8), n(uid, 8), n(gid, 8)
    b[124:136], b[136:148] = n(size, 12), n(mtime, 12)
    b[156:157] = kind
    b[157:257] = link[:100].ljust(100, b"\0")
    b[257:265] = magic
    b[329:337], b[337:345] = n(dev[0], 8), n(dev[1], 8)
    if rest:
        b[345:345 + len(rest)] = rest
    for at, value in (fields or {}).items():
        b[at:at + len(value)] = value
    b[148:156] = b" " * 8
    b[148:156] = b"%06o\0 " % (sum(b) + sum_off)
    return bytes(b)


def pad(body):
    return body + bytes(-len(body) % 512)


def record(key, value):
    """One PAX record, which counts its own length."""
    size = len(key) + len(value) + 3
    while size != len(key) + len(value) + 3 + len(str(size)):
        size = len(key) + len(value) + 3 + len(str(size))
    return b"%d %s=%s\n" % (size, key, value)


def pax(body, kind=b"x"):
    return raw(b"pax", kind, len(body)) + pad(body)


def entry(name, kind=b"0", body=b"", link=b"", long="gnu", **how):
    """An entry, with a long name or target in one of the two ways there are."""
    before = b""
    for key, tag, text in ((b"path", b"L", name), (b"linkpath", b"K", link)):
        if len(text) > 100:
            before += raw(b"././@LongLink", tag, len(text) + 1) + pad(text + b"\0") if long == "gnu" else pax(record(key, text))
    return before + raw(name, kind, len(body), link, **how) + pad(body)


def folder(name, **how):
    return entry(name, b"5", **{"mode": 0o755, **how})


def symlink(name, to, **how):
    return entry(name, b"2", link=to, **how)


def hard(name, to, **how):
    return entry(name, b"1", link=to, **how)


def end(*entries):
    return b"".join(entries) + bytes(1024)


def packed(body):
    return gzip.compress(body, 1, mtime=0)


def zstd(body, *options):
    return subprocess.run(["zstd", "-q", "-c", *options], input=body, stdout=subprocess.PIPE, check=True).stdout


def sha(body):
    return hashlib.sha256(body).hexdigest()


def text(value):
    return json.dumps(value).encode()


def named(kind, body, **more):
    return {"mediaType": kind, "digest": "sha256:" + sha(body), "size": len(body), **more}


class Image:
    """An image of `layers`, each (its blob, its tar stream) or a tar stream to be packed. `change`
    is given the config and the manifest, as Python values, to spoil."""

    def __init__(self, layers, arch, settings=None, change=None):
        pairs = [layer if isinstance(layer, tuple) else (packed(layer), layer) for layer in layers]
        config = {
            "architecture": ARCH[arch], "os": "linux", "config": settings or {},
            "rootfs": {"type": "layers", "diff_ids": ["sha256:" + sha(tar) for _, tar in pairs]},
        }
        manifest = {
            "schemaVersion": 2, "mediaType": OCI + "manifest.v1+json", "config": None,
            "layers": [
                named(OCI + ("layer.v1.tar+zstd" if blob[:4] in (b"\x28\xb5\x2f\xfd", b"\x50\x2a\x4d\x18") else "layer.v1.tar+gzip"), blob)
                for blob, _ in pairs
            ],
        }
        if change:
            change(config, manifest)
        config = text(config)
        if manifest["config"] is None:
            manifest["config"] = named(OCI + "config.v1+json", config)
        self.blobs = [blob for blob, _ in pairs]
        self.config = config
        self.manifest = text(manifest)
        self.digest = sha(self.manifest)

    def documents(self):
        return [self.manifest, self.config, *self.blobs]

    def write(self, path):
        for body in self.documents():
            with open(f"{path}/{sha(body)}", "wb") as f:
                f.write(body)


def index(*manifests, arch="arm64", kind="index", **platform):
    return text({
        "schemaVersion": 2, "mediaType": OCI + "index.v1+json",
        "manifests": [named(OCI + kind + ".v1+json", m, platform={"os": "linux", "architecture": arch, **platform}) for m in manifests],
    })

"""Hostile and odd images, made here and never downloaded."""
import gzip, random, struct
from layers import *

FILE = entry(b"f", body=b"x")


def gnu_sparse(name, real, pieces, body, extended=b""):
    """The oldest sparse form: up to four pieces in the header, and more in blocks after it."""
    fields = {386 + 24 * i: b"%011o\0%011o\0" % p for i, p in enumerate(pieces[:4])}
    fields[483] = b"%011o\0" % real
    if extended:
        fields[482] = b"\1"
    return raw(name, b"S", len(body), magic=b"ustar  \0", fields=fields) + extended + pad(body)


def pax_sparse(name, real, pieces, body, version):
    pairs = [n for p in pieces for n in p]
    if version == b"1.0":
        records = [record(b"GNU.sparse.major", b"1"), record(b"GNU.sparse.minor", b"0"), record(b"GNU.sparse.name", name), record(b"GNU.sparse.realsize", b"%d" % real)]
        body = pad(b"%d\n" % len(pieces) + b"".join(b"%d\n" % n for n in pairs)) + body
    elif version == b"0.1":
        records = [record(b"GNU.sparse.major", b"0"), record(b"GNU.sparse.minor", b"1"), record(b"GNU.sparse.name", name), record(b"GNU.sparse.size", b"%d" % real), record(b"GNU.sparse.numblocks", b"%d" % len(pieces)), record(b"GNU.sparse.map", b",".join(b"%d" % n for n in pairs))]
    else:
        records = [record(b"GNU.sparse.size", b"%d" % real), record(b"GNU.sparse.numblocks", b"%d" % len(pieces))]
        for offset, length in pieces:
            records += [record(b"GNU.sparse.offset", b"%d" % offset), record(b"GNU.sparse.numbytes", b"%d" % length)]
    return pax(b"".join(records)) + raw(name if version == b"0.0" else b"GNUSparseFile.0/x", size=len(body)) + pad(body)


def hostile_layers():
    """Name, layers, and what must be answered: the part that is wrong, or another reason."""
    deep = b"/".join([b"d"] * 300)
    long = b"/".join([b"n" * 200] * 21)
    links = [symlink(b"l%d" % i, b"l%d" % (i + 1)) for i in range(60)]
    smuggled = raw(b"smuggled", size=4) + pad(b"evil") + bytes(1024)
    big = (1 << 32) + 512
    yield "a name with ..", [end(entry(b"../x"))], "Layer"
    yield "a name with .. further in", [end(folder(b"a/"), entry(b"a/../../x"))], "Layer"
    yield "a long name with ..", [end(entry(b"a/" * 80 + b"../" * 90 + b"x"))], "Layer"
    yield "a PAX path with ..", [end(pax(record(b"path", b"../x")) + raw(b"x"))], "Layer"
    yield "a folder named ..", [end(folder(b".."))], "Layer"
    yield "a hard link that leaves", [end(hard(b"x", b"../../etc/passwd"))], "Layer"
    yield "a hard link to nothing", [end(hard(b"x", b"/etc/passwd"))], "Layer"
    yield "a hard link to a folder", [end(folder(b"d"), hard(b"x", b"d"))], "Layer"
    yield "a hard link to the root", [end(hard(b"x", b"/"))], "Layer"
    yield "a hard link to itself", [end(FILE, hard(b"f", b"f"))], "Layer"
    yield "a hard link through a link that leaves", [end(symlink(b"out", b"/../../etc"), hard(b"x", b"out/passwd"))], "Layer"
    yield "a path through a file", [end(FILE, entry(b"f/x"))], "Layer"
    yield "a path through a file below", [end(FILE), end(entry(b"f/x"))], "Layer"
    yield "a path through a device", [end(entry(b"n", b"3", dev=(1, 3)), entry(b"n/x"))], "Layer"
    yield "links in a ring", [end(symlink(b"a", b"b"), symlink(b"b", b"a"), entry(b"a/x"))], "Layer"
    yield "a link to itself", [end(symlink(b"a", b"a"), entry(b"a/x"))], "Layer"
    yield "sixty links in a row", [end(*links, folder(b"l60"), entry(b"l0/x"))], "Layer"
    yield "a link to nowhere", [end(symlink(b"a", b""))], "Layer"
    yield "a link of 5,000 bytes", [end(symlink(b"a", b"x/" * 2500))], "Layer"
    yield "the root as a file", [end(entry(b"./"))], "Layer"
    yield "the root as a link", [end(symlink(b"/", b"/etc"))], "Layer"
    yield "a whiteout of nothing", [end(entry(b".wh."))], "Layer"
    yield "a whiteout of .", [end(entry(b"a/.wh.."))], "Layer"
    yield "a whiteout of ..", [end(entry(b"a/.wh..."))], "Layer"
    yield "a whiteout in a ring of links", [end(symlink(b"a", b"a")), end(entry(b"a/.wh.x"))], "Layer"
    yield "a whiteout as a folder", [end(entry(b".wh.a/x"))], "Layer"
    yield "a name of 255 bytes", [end(entry(b"n" * 255))], "Layer"
    yield "a path of 4,200 bytes", [end(entry(long))], "Layer"
    yield "300 folders deep", [end(entry(deep))], "Layer"
    yield "folders through links, ever deeper", [end(*[e for i in range(9) for e in (folder(b"d/" * (30 * (i + 1))), symlink(b"s%d" % i, (b"s%d/" % (i - 1) if i else b"") + b"d/" * 30))], entry(b"s8/" + b"d/" * 100 + b"x"))], "Layer"
    yield "a zero byte in a name", [end(pax(record(b"path", b"a\0b")) + raw(b"x"))], "Layer"
    yield "a type of its own", [end(entry(b"x", b"Z"))], "Layer"
    yield "a device past EROFS", [end(entry(b"x", b"3", dev=(5000, 1)))], "Layer"
    yield "an owner of -1", [end(entry(b"x", uid=-1))], "Layer"
    yield "an owner of 2^32 - 1", [end(entry(b"x", uid=0xFFFFFFFF))], "Layer"
    yield "a wrong checksum", [end(raw(b"x", sum_off=1))], "Layer"
    yield "a header cut short", [FILE + raw(b"y")[:300]], "Layer"
    yield "a file cut short", [raw(b"x", size=5000) + bytes(1000)], "Layer"
    yield "a size below zero", [end(raw(b"x", size=-1))], "Layer"
    yield "a size of 8 EiB", [end(raw(b"x", size=(1 << 63) - 1))], "Layer"
    yield "a size past 64 bits", [end(raw(b"x", size=1 << 80))], "Layer"
    yield "a size of no number", [end(raw(b"x", size=b"12z"))], "Layer"
    yield "a PAX size below zero", [end(pax(record(b"size", b"-5")) + raw(b"x"))], "Layer"
    yield "a PAX record with a wrong length", [end(pax(b"99 path=x\n") + raw(b"x"))], "Layer"
    yield "a PAX record of length 0", [end(pax(b"0 path=x\n") + raw(b"x"))], "Layer"
    yield "a PAX length past 64 bits", [end(pax(b"99999999999999999999999 path=x\n") + raw(b"x"))], "Layer"
    yield "a PAX record with no newline", [end(pax(b"9 path=xy") + raw(b"x"))], "Layer"
    yield "a PAX header of 2 MiB", [end(pax(record(b"path", b"x" * (2 << 20))) + raw(b"x"))], "Layer"
    yield "a PAX header claiming 1 TiB", [raw(b"pax", b"x", 1 << 40)], "Layer"
    yield "a PAX header and no entry", [end(pax(record(b"path", b"x")))], "Layer"
    yield "a long name of 2 MiB", [end(raw(b"././@LongLink", b"L", 2 << 20) + bytes(2 << 20) + raw(b"x"))], "Layer"
    yield "a long name claiming 1 TiB", [raw(b"././@LongLink", b"L", 1 << 40)], "Layer"
    yield "sparse pieces that overlap", [end(gnu_sparse(b"s", 4096, [(0, 512), (256, 512)], bytes(1024)))], "Layer"
    yield "a sparse piece past the end", [end(gnu_sparse(b"s", 100, [(0, 512)], bytes(512)))], "Layer"
    yield "sparse pieces past 64 bits", [end(pax_sparse(b"s", 4096, [((1 << 63) - 1, (1 << 63) - 1)], b"", b"0.1"))], "Layer"
    yield "sparse pieces and too few bytes", [end(gnu_sparse(b"s", 4096, [(0, 2048)], bytes(512)))], "Layer"
    yield "a sparse map without end", [raw(b"s", b"S", 0, magic=b"ustar  \0", fields={482: b"\1", 483: b"%011o\0" % 99}) + (bytes(504) + b"\1" + bytes(7)) * 9000], "Layer"
    yield "a sparse map of 200,000 pieces", [end(pax_sparse(b"s", 1 << 30, [(i, 1) for i in range(200_000)], b"", b"1.0"))], "Layer"
    yield "a sparse map with a line of 1 MiB", [end(raw_sparse(1 << 20) + b"1" * (1 << 20))], "Layer"
    yield "a sparse file of 1 TiB", [end(gnu_sparse(b"s", 1 << 40, [(0, 512)], bytes(512)))], "Size"
    yield "200 sparse files of 2 GiB", [end(*[pax_sparse(b"s%d" % i, (1 << 31) - 1, [], b"", b"0.1") for i in range(200)])], "NoRoom"
    yield "a file whose bytes hold an entry", [end(pax_sparse(b"big", big, [(512, len(smuggled))], smuggled, b"1.0"))], "Size"
    yield "500,001 entries", [end(*[raw(b"%d/%d" % (i % 100, i)) for i in range(500_001)])], "Size"
    yield "40,001 names in one folder", [end(*[raw(b"%d" % i) for i in range(40_001)])], "Size"
    yield "one file under 260 MiB of paths", [end(*[entry(b"/".join([b"p" * 250] * 14) + b"/%d" % i) for i in range(39_999)], *[entry(b"/".join([b"p" * 250] * 14) + b"/q/%d" % i) for i in range(39_999)])], "Size"
    yield "80 MiB of names", [end(*[entry(b"%d/" % (i % 50) + b"%06d" % i + b"m" * 240) for i in range(330_000)])], "Size"
    good = end(FILE)
    yield "a layer other than its config says", [(packed(good), end(entry(b"g")))], "ImageDigest"
    yield "bytes after the end, not in the config's hash", [(packed(good + b"more"), good)], "ImageDigest"
    yield "gzip with a wrong checksum", [(packed(good)[:-8] + b"\0\1\2\3" + packed(good)[-4:], good)], "Layer"
    yield "gzip cut short", [(packed(good)[:-10], good)], "Layer"
    yield "gzip with rubbish after it", [(packed(good) + b"rubbish, and more of it", good)], "Layer"
    yield "zstd cut short", [(zstd(good)[:-6], good)], "Layer"
    yield "zstd with rubbish after it", [(zstd(good) + b"rubbish", good)], "Layer"
    yield "zstd with a window of 2 GiB", [(b"\x28\xb5\x2f\xfd\x00" + bytes([(31 - 10) << 3]) + b"\1\0\0", good)], "Layer"
    yield "zstd with a dictionary", [(b"\x28\xb5\x2f\xfd\x21\x07\x00\x01\0\0", good)], "Layer"
    yield "zstd, a skipped frame with no end", [(b"\x50\x2a\x4d\x18" + struct.pack("<I", 1 << 30), good)], "Layer"
    yield "a layer that is no tar", [b"this is not a tar stream" * 100], "Layer"


def greedy_layers():
    """Layers of 300 MiB that ask a reader to hold all of it. Their blobs are small."""
    much = 300 << 20
    yield "a sparse map whose first line does not end", raw_sparse(much) + b"1" * much
    yield "a sparse map in blocks without end", raw(b"s", b"S", 0, magic=b"ustar  \0", fields={482: b"\1", 483: b"%011o\0" % 99}) + ((b"%011o\0%011o\0" % (0, 0)) * 21 + b"\1" + bytes(7)) * (much // 512)
    yield "a long name of 300 MiB", raw(b"././@LongLink", b"L", much) + b"n" * much


def raw_sparse(size):
    records = record(b"GNU.sparse.major", b"1") + record(b"GNU.sparse.minor", b"0") + record(b"GNU.sparse.realsize", b"9")
    return pax(records) + raw(b"s", size=size)


def settings(**values):
    return lambda config, manifest: config.update(config=values)


def hostile_documents(arch):
    """Name, image, and what must be answered."""
    good = [end(FILE)]

    def manifest(**values):
        return lambda _, m: m.update(values)

    def layer(**values):
        return lambda _, m: m["layers"][0].update(values)

    def config(**values):
        return lambda c, _: c.update(values)

    other = {"Arm64": "amd64", "Amd64": "arm64"}[arch]
    for name, change, want in [
        ("schema 1", manifest(schemaVersion=1), "Manifest"),
        ("a manifest that is an index too", manifest(manifests=[]), "Manifest"),
        ("a manifest that says it is an index", manifest(mediaType=OCI + "index.v1+json"), "Manifest"),
        ("no layers", manifest(layers=[]), "Size"),
        ("a layer of a type of its own", layer(mediaType="application/x"), "Layer"),
        ("an encrypted layer", layer(mediaType=OCI + "layer.v1.tar+gzip+encrypted"), "Layer"),
        ("a layer by SHA-512", layer(digest="sha512:" + "0" * 128), "Layer"),
        ("a digest that is a path", layer(digest="sha256:../../../../etc/passwd"), "Layer"),
        ("a digest in capitals", layer(digest="sha256:" + "A" * 64), "Layer"),
        ("a layer of 1 TiB", layer(size=1 << 40), "Size"),
        ("a layer of size -1", layer(size=-1), "Manifest"),
        ("300 layers", lambda c, m: (m.update(layers=m["layers"] * 300), c["rootfs"].update(diff_ids=c["rootfs"]["diff_ids"] * 300)), "Size"),
        ("a config that is no image's", manifest(config=named("application/vnd.cncf.helm.config.v1+json", b"{}")), "Config"),
        ("a config for another processor", config(architecture=other), "Platform"),
        ("a config for another system", config(os="windows"), "Platform"),
        ("a config with one hash too many", lambda c, _: c["rootfs"]["diff_ids"].append("sha256:" + "0" * 64), "Config"),
        ("a config with no hashes", config(rootfs={}), "Config"),
        ("a variable with no =", settings(Env=["PATH"]), "Config"),
        ("a variable with no name", settings(Env=["=x"]), "Config"),
        ("a zero byte in the command", settings(Cmd=["a\0b"]), "Config"),
        ("a command that is one text", settings(Cmd="sh"), "Config"),
        ("an environment of 1 MiB", settings(Env=["A=" + "x" * (1 << 20)]), "Size"),
        ("a user it does not have", settings(User="nobody-here"), "UserUnknown"),
        ("a group it does not have", settings(User="0:nobody-here"), "UserUnknown"),
        ("a user past the last", settings(User="4294967295"), "Config"),
    ]:
        yield name, Image(good, arch, change=change), want
    nested = Image(good, arch)
    for name, body, want in [
        ("no JSON", b"\x7fELF", "Manifest"),
        ("half a manifest", nested.manifest[:80], "Manifest"),
        ("100,000 lists in each other", b'{"schemaVersion":2,"manifests":' + b"[" * 100_000, "Manifest"),
        ("one name twice", nested.manifest.replace(b'{"schemaVersion": 2,', b'{"schemaVersion": 2, "layers": [],', 1), "Manifest"),
        ("an empty index", index(), "Platform"),
        ("an index for others", index(nested.manifest, arch="riscv64"), "Platform"),
        ("an index for a newer processor", index(nested.manifest, arch=ARCH[arch], variant="v9"), "Platform"),
    ]:
        nested = Image(good, arch)
        nested.manifest, nested.digest = body, sha(body)
        yield name, nested, want
    # An index in an index in an index.
    inner = Image(good, arch)
    chain, extra = inner.manifest, []
    for _ in range(3):
        extra.append(chain)
        chain = index(chain, arch=ARCH[arch], kind="manifest" if len(extra) == 1 else "index")
    inner.blobs += extra
    inner.manifest, inner.digest = chain, sha(chain)
    yield "an index three deep", inner, "Manifest"


def odd_layers():
    """What the format allows and few images have. The reference must agree on every entry."""
    old = 5_000_000
    body = bytes(range(256)) * 8
    # The last piece is empty and says where the file ends, as GNU tar writes it and needs it.
    pieces = [(4096, 1024), (65536, 1024), (100_000, 0)]
    more = b"".join(b"%011o\0%011o\0" % p for p in [*((8192 * i, 512) for i in range(5, 9)), (100_000, 0)]).ljust(504, b"\0") + bytes(8)
    yield "names that are not UTF-8", [end(entry(b"\xff\xfe\x80"), folder(b"d\xe9"), entry(b"d\xe9/\xc3\x28", body=b"y"), symlink(b"s\xff", b"\xff\xfe\x80"))]
    yield "names with spaces, newlines and quotes", [end(entry(b"a b\nc\t\"'\\"), entry(b" "), entry(b"-rf"), entry(b"*"))]
    yield "long names in both forms", [end(entry(b"g" * 200, body=b"1"), entry(b"p" * 200, body=b"2", long="pax"), symlink(b"s" * 150, b"t" * 300), symlink(b"u" * 150, b"v" * 300, long="pax"), entry(b"n" * 254), entry(b"m" * 100), entry(b"x/" * 120 + b"y"))]
    yield "a name split by ustar", [end(raw(b"tail/file", rest=b"head/" + b"h" * 60, size=1) + pad(b"z"))]
    yield "PAX over the header", [end(pax(record(b"uid", b"70000") + record(b"gid", b"3000000") + record(b"mtime", b"1234567890.123456789") + record(b"size", b"3") + record(b"SCHILY.xattr.user.a", b"b") + record(b"comment", b"\xff") + record(b"uname", b"who")) + raw(b"x", size=0) + pad(b"abc"))]
    yield "a PAX header for all", [end(pax(record(b"mtime", b"5"), b"g"), entry(b"x", body=b"1"), entry(b"y"))]
    yield "PAX records that take back", [end(pax(record(b"uid", b"5") + record(b"uid", b"") + record(b"path", b"") + record(b"linkpath", b"")) + raw(b"kept", uid=7))]
    yield "numbers in base 256", [end(entry(b"x", uid=5_000_000, gid=4_000_000_000), entry(b"old", mtime=-old), entry(b"far", mtime=1 << 33))]
    yield "every permission", [end(*[entry(b"m%o" % m, mode=m) for m in (0o7777, 0o4755, 0o2755, 0o1777, 0, 0o100644, 0o40755)], folder(b"t", mode=0o1777), folder(b"g", mode=0o2775, gid=5))]
    yield "devices and pipes", [end(entry(b"null", b"3", dev=(1, 3)), entry(b"sda", b"4", dev=(8, 0)), entry(b"high", b"3", dev=(4095, 1048575)), entry(b"mid", b"4", dev=(259, 300)), entry(b"pipe", b"6"))]
    yield "sizes on what has no bytes", [end(raw(b"d", b"5", 512), raw(b"s", b"2", 700, b"d"), entry(b"f", body=b"1"), raw(b"h", b"1", 100, b"f"), entry(b"after", body=b"2"))]
    yield "the oldest form of all", [end(raw(b"dir/", b"\0", magic=bytes(8), mode=0o700), raw(b"dir/f", b"\0", 1, magic=bytes(8)) + pad(b"q"))]
    yield "an old sparse file", [end(gnu_sparse(b"s", 100_000, pieces, body[:2048]), entry(b"after", body=b"1"))]
    yield "an old sparse file of eight pieces", [end(gnu_sparse(b"s", 100_000, [(8192 * i, 512) for i in range(1, 5)], (body * 2)[:4096], more), entry(b"after", body=b"1"))]
    for version in (b"0.0", b"0.1", b"1.0"):
        yield f"a PAX sparse file {version.decode()}", [end(pax_sparse(b"dir/s", 100_000, pieces, body[:2048], version), entry(b"after", body=b"1"))]
    yield "a sparse file of holes only", [end(pax_sparse(b"s", 1_000_000, [], b"", b"1.0"), entry(b"after", body=b"1"))]
    yield "links that leave the root", [end(symlink(b"up", b"../../../../etc"), folder(b"etc"), entry(b"up/x", body=b"1"), symlink(b"abs", b"/../..//./deep/er"), entry(b"abs/y", body=b"2"), hard(b"z", b"up/x"))]
    yield "a link to a folder of a later layer", [end(symlink(b"l", b"later/on")), end(entry(b"l/x", body=b"1"))]
    yield "links in a row", [end(*[symlink(b"l%d" % i, b"l%d" % (i + 1)) for i in range(30)], folder(b"l30")), end(entry(b"l0/x", body=b"1"))]
    yield "hard links over layers", [end(entry(b"a", body=b"1", mode=0o755), hard(b"b", b"a")), end(hard(b"c", b"b"), entry(b"a", body=b"2")), end(hard(b"d", b"/./c"), entry(b".wh.b"), hard(b"e", b"a"))]
    yield "hard links to a link, a pipe and an empty file", [end(symlink(b"s", b"nowhere"), hard(b"t", b"s"), entry(b"p", b"6"), hard(b"q", b"p"), entry(b"e"), hard(b"o", b"e"))]
    yield "a hard link in place of its target's folder", [end(entry(b"d/f", body=b"1"), hard(b"x", b"d/f")), end(hard(b"d", b"x"))]
    yield "one name many times", [end(entry(b"x", body=b"1"), folder(b"x"), entry(b"x/y", body=b"2"), symlink(b"x", b"z"), entry(b"x", body=b"3"), entry(b"x", body=b"4" * 9000))]
    yield "a folder twice", [end(folder(b"d", mode=0o700, uid=5), entry(b"d/f", body=b"1"), folder(b"d", mode=0o711, uid=6, mtime=77)), end(folder(b"d", mode=0o755, mtime=99))]
    yield "a file in place of a folder, and back", [end(folder(b"d"), entry(b"d/f", body=b"1"), entry(b"g", body=b"1")), end(entry(b"d", body=b"2"), folder(b"g")), end(folder(b"d"), entry(b"d/h", body=b"3"))]
    yield "whiteouts", [end(entry(b"a/x"), entry(b"a/y"), entry(b"b/x"), entry(b"c")), end(entry(b"a/.wh.x"), entry(b".wh.b"), entry(b".wh.nothing"), entry(b"no/where/.wh.x"), entry(b".wh.c", b"2", link=b"y"))]
    yield "a whiteout and a new file, each first", [end(entry(b"a/old", body=b"1"), entry(b"b/old", body=b"1")), end(entry(b".wh.a"), entry(b"a/new", body=b"2"), entry(b"b/new", body=b"2"), entry(b".wh.b"))]
    yield "an opaque folder", [end(entry(b"a/x"), entry(b"a/b/y"), entry(b"a/b/c/z")), end(entry(b"a/new"), entry(b"a/b/new"), entry(b"a/.wh..wh..opq")), end(entry(b"a/b/.wh..wh..opq"), entry(b"a/b/last"))]
    yield "an opaque root", [end(entry(b"a/x"), entry(b"y")), end(entry(b".wh..wh..opq"), entry(b"z"))]
    yield "a whiteout through a link", [end(folder(b"r"), entry(b"r/x"), entry(b"r/y"), symlink(b"l", b"r")), end(entry(b"l/.wh.x"))]
    yield "whiteouts under a file", [end(FILE), end(entry(b"f/.wh.x"), entry(b"f/y/.wh.x"), entry(b"f/.wh..wh..opq"))]
    yield "an attribute of the root", [end(folder(b"./", mode=0o700, uid=9), entry(b"./x"), entry(b"//y"), entry(b"/z"), entry(b"./a//b/./c"))]
    yield "a layer with nothing in it", [end(FILE), end(), b""]
    good = end(entry(b"x", body=b"1" * 70_000), entry(b"y", body=b"2"))
    half = len(good) // 2
    yield "gzip in two parts", [(packed(good[:half]) + packed(good[half:]), good)]
    yield "a layer that is not packed", [(good, good)]
    yield "zstd in many frames, some skipped", [(b"\x50\x2a\x4d\x18\3\0\0\0abc" + zstd(good[:half]) + b"\x5f\x2a\x4d\x18\0\0\0\0" + zstd(b"") + zstd(good[half:], "-19") + b"\x51\x2a\x4d\x18\1\0\0\0z", good)]
    yield "zstd with a window of 128 MiB", [(zstd(good, "--long=27"), good)]
    # The unpacked bytes are held to the config's SHA-256, so the frame's own checksum says nothing more.
    yield "zstd with a wrong checksum", [(zstd(good, "--check")[:-4] + b"\0\1\2\3", good)]
    yield "bytes after the end of the tar", [good + b"\1" * 5000]


def random_layers(seed):
    """A few layers of entries over few names, so that they meet often."""
    r = random.Random(seed)
    names = [b"a", b"b", b"c", b"\xff\x01", b"l" * 120]

    def path(most=3):
        return b"/".join(r.choice(names) for _ in range(r.randint(1, most)))

    def target():
        return r.choice([b"", b"/", b"../", b"../../", b"./"]) + path()

    def one():
        how = {"uid": r.choice([0, 7, 70_000]), "gid": r.choice([0, 9]), "mtime": r.randrange(1 << 31), "mode": r.choice([0o644, 0o755, 0o4755, 0o600])}
        kind = r.random()
        name = path()
        body = r.randbytes(r.choice([0, 0, 1, 511, 512, 513, 9000]))
        if kind < 0.30:
            return entry(name, body=body, **how)
        if kind < 0.50:
            return folder(name, **{**how, "mode": r.choice([0o755, 0o700, 0o1777])})
        if kind < 0.62:
            return symlink(name, target(), **how)
        if kind < 0.74:
            return hard(name, path(), **how)
        if kind < 0.86:
            return entry((name.rpartition(b"/")[0] + b"/" if b"/" in name else b"") + b".wh." + r.choice(names))
        if kind < 0.92:
            return entry((name + b"/" if r.random() < 0.8 else b"") + b".wh..wh..opq")
        if kind < 0.96:
            return entry(name, r.choice([b"3", b"4"]), dev=(r.randrange(256), r.randrange(256)), **how)
        return entry(name, b"6", **how)

    # Few entries, because one that is wrong ends the whole image.
    return [[one() for _ in range(r.randint(1, 7))] for _ in range(r.randint(1, 3))]

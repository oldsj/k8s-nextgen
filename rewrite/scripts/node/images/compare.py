"""Compares two folders entry by entry, all that an image can say of each: its type, permissions,
owner, size, contents, target, device numbers, whole seconds of its time, and which names are one file."""
import hashlib, os, stat


def describe(root):
    root = os.fsencode(root)
    found, same = {}, {}
    todo = [b""]
    while todo:
        at = todo.pop()
        for e in os.scandir(root + b"/" + at):
            name = at + b"/" + e.name if at else e.name
            s = os.lstat(e.path)
            what = {"type": stat.S_IFMT(s.st_mode), "mode": oct(s.st_mode & 0o7777), "owner": (s.st_uid, s.st_gid), "time": int(s.st_mtime_ns // 10**9)}
            if stat.S_ISDIR(s.st_mode):
                todo.append(name)
            else:
                same.setdefault(s.st_ino, []).append(name)
            if stat.S_ISREG(s.st_mode):
                with open(e.path, "rb") as f:
                    what["bytes"] = (s.st_size, hashlib.file_digest(f, "sha256").hexdigest())
            elif stat.S_ISLNK(s.st_mode):
                what["to"] = os.readlink(e.path)
            elif stat.S_ISCHR(s.st_mode) or stat.S_ISBLK(s.st_mode):
                what["device"] = (os.major(s.st_rdev), os.minor(s.st_rdev))
            found[name] = what
    for names in same.values():
        for name in names:
            found[name]["names"] = sorted(names)
    return found


def differences(ours, reference, since):
    """A folder that no entry of the image names is dated by the reference when it unpacks, which is
    after `since`; we give it 1970, as we do whatever is older. The reference then forgets the time of
    the folder above it as well."""
    a, b = describe(ours), describe(reference)
    out = [f"only here: {n!r}" for n in sorted(a.keys() - b.keys())] + [f"only there: {n!r}" for n in sorted(b.keys() - a.keys())]
    invented = {n for n in a if stat.S_ISDIR(a[n]["type"]) and a[n]["time"] == 0}
    invented |= {n.rpartition(b"/")[0] for n in invented}
    for name in sorted(a.keys() & b.keys()):
        for part in sorted(a[name].keys() | b[name].keys()):
            x, y = a[name].get(part), b[name].get(part)
            if part == "time" and ((x == 0 and y < 0) or (y >= since and name in invented)):
                continue
            if x != y:
                out.append(f"{name!r}: {part} here {x}, there {y}")
    return len(a), out

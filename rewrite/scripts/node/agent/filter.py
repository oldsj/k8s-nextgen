"""The system-call filter that a process runs under, read out of the kernel, and what it allows."""
import ctypes, errno, os, struct

ARCH = {"x86_64": 0xC000003E, "aarch64": 0xC00000B7}[os.uname().machine]
CALLS = {"read": (0, 63), "openat": (257, 56), "openat2": (437, 437), "getdents64": (217, 61), "readlinkat": (267, 78), "unlinkat": (263, 35),
         "mkdirat": (258, 34), "mknodat": (259, 33), "linkat": (265, 37), "symlinkat": (266, 36), "renameat2": (316, 276), "fchownat": (260, 54),
         "open_by_handle_at": (304, 265), "io_uring_setup": (425, 425), "socket": (41, 198), "socketpair": (53, 199)}
# amd64's second form of a call, which a filter sees as another number of the same processor.
CALLS |= {"x32 " + name: (1 << 30 | CALLS[name][0], None) for name in ("open_by_handle_at", "io_uring_setup", "socket", "socketpair")}
SEIZE, INTERRUPT, DETACH, GET_FILTER = 0x4206, 0x4207, 17, 0x420C
WALL = 0x40000000
ALLOW = 0x7FFF0000

libc = ctypes.CDLL(None, use_errno=True)
libc.ptrace.restype = ctypes.c_long
libc.ptrace.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]


def ptrace(what, pid, a=None, b=None):
    got = libc.ptrace(what, pid, a, b)
    if got < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return got


def filters(pid):
    """Every filter of the process's first thread, which stands still for as long."""
    ptrace(SEIZE, pid)
    try:
        ptrace(INTERRUPT, pid)
        os.waitpid(pid, WALL)
        found = []
        while True:
            try:
                count = ptrace(GET_FILTER, pid, len(found))
            except OSError as e:
                if e.errno == errno.ENOENT and found:
                    return found
                raise
            code = ctypes.create_string_buffer(8 * count)
            ptrace(GET_FILTER, pid, len(found), code)
            found.append(list(struct.iter_unpack("HBBI", code.raw)))
    finally:
        ptrace(DETACH, pid)


def answer(program, data):
    """Runs one filter on a call, as the kernel does. An instruction not known here ends the script."""
    at, a, x, memory = 0, 0, 0, [0] * 16
    while True:
        code, yes, no, k = program[at]
        at += 1
        if code == 0x20:  # load a word of the call
            a, = struct.unpack_from("I", data, k)
        elif code == 0x00:
            a = k
        elif code == 0x01:
            x = k
        elif code == 0x60:
            a = memory[k]
        elif code == 0x61:
            x = memory[k]
        elif code == 0x02:
            memory[k] = a
        elif code == 0x03:
            memory[k] = x
        elif code == 0x07:
            x = a
        elif code == 0x87:
            a = x
        elif code == 0x06:
            return k
        elif code == 0x16:
            return a
        elif code == 0x05:
            at += k
        elif code & 7 == 5 and code & 0xF0 in (0x10, 0x20, 0x30, 0x40):
            than = x if code & 8 else k
            at += yes if {0x10: a == than, 0x20: a > than, 0x30: a >= than, 0x40: a & than != 0}[code & 0xF0] else no
        elif code & 7 == 4 and code & 0xF0 in (0x40, 0x50, 0x60, 0x70):
            by = x if code & 8 else k
            a = {0x40: a | by, 0x50: a & by, 0x60: a << by, 0x70: a >> by}[code & 0xF0] & 0xFFFFFFFF
        else:
            raise SystemExit(f"an instruction of a filter that is not known: {code:#x}")


def allows(found, name, *arguments):
    data = struct.pack("=iIQ6Q", CALLS[name][os.uname().machine == "aarch64"], ARCH, 0, *(n & (1 << 64) - 1 for n in (*arguments, 0, 0, 0, 0, 0, 0)[:6]))
    return all(answer(f, data) & 0xFFFF0000 == ALLOW for f in found)


def opens(pid):
    """The calls that open, list, make or remove a file by a name, and that its filter allows, with the
    arguments that gVisor gives them where it reaches a volume itself, on each descriptor it may hold."""
    found = filters(pid)
    if not allows(found, "read", 0, 1, 1):
        raise SystemExit("a filter that allows no read is not the one that was meant")
    base = os.O_CLOEXEC | os.O_NOCTTY
    flags = [base | mode | more for mode in (os.O_RDONLY, os.O_WRONLY, os.O_RDWR) for more in (0, os.O_NOFOLLOW, os.O_NOFOLLOW | os.O_CREAT | os.O_EXCL)]
    flags += [base | os.O_NOFOLLOW | os.O_PATH, base | os.O_NOFOLLOW | os.O_DIRECTORY]
    got = set()
    for fd in (-100, *range(256)):
        tries = [("openat", fd, 1, f, 0o600) for f in flags] + [
            ("openat2", fd, 1, 1, 24), ("getdents64", fd, 1, 4096), ("readlinkat", fd, 1, 1, 4096), ("unlinkat", fd, 1, 0), ("mkdirat", fd, 1, 0o700),
            ("mknodat", fd, 1, 0o100600, 0), ("linkat", fd, 1, 5, 1, 0x400), ("symlinkat", 1, fd, 1), ("renameat2", fd, 1, 5, 1, 0), ("fchownat", fd, 1, 0, 0, 0x1100)]
        got |= {t[0] for t in tries if t[0] not in got and allows(found, *t)}
    return sorted(got)

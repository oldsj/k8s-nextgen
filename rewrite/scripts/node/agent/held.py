"""held.py PID FOLDER: becomes the user of a gVisor process, with no filter and no capability, holding
copies of every descriptor that it holds, and says what each is and what can be done with it. FOLDER is
on the execution's own filesystem.
"""
import ctypes, os, stat, sys

pid, own = int(sys.argv[1]), os.stat(sys.argv[2]).st_dev
execution = os.path.basename(os.path.dirname(sys.argv[2]))
libc = ctypes.CDLL(None, use_errno=True)

held = []
pidfd = os.pidfd_open(pid)
for n in sorted(map(int, os.listdir(f"/proc/{pid}/fd"))):
    copy = libc.syscall(438, pidfd, n, 0)  # pidfd_getfd
    if copy >= 0:
        flags = int(next(l.split()[1] for l in open(f"/proc/{pid}/fdinfo/{n}") if l.startswith("flags")), 8)
        held.append((copy, os.readlink(f"/proc/{pid}/fd/{n}"), flags & 3))
os.close(pidfd)
user = int(next(l.split()[1] for l in open(f"/proc/{pid}/status") if l.startswith("Uid")))
os.setgroups([])
os.setresgid(user, user, user)
os.setresuid(user, user, user)


def above(fd, path):
    """Whether the node's own tree can be seen from there: its folder of executions, or its root."""
    names = os.listdir(os.open(path, os.O_RDONLY, dir_fd=fd))
    if execution not in names and "boot" not in names:
        raise OSError


for fd, name, mode in held:
    of = os.fstat(fd)
    kind = "folder" if stat.S_ISDIR(of.st_mode) else "file" if stat.S_ISREG(of.st_mode) else stat.filemode(of.st_mode)[0]
    print("holds", kind, "own" if of.st_dev == own else "node", "rw" if mode else "r", name.split("[")[0] if kind == "s" else name)
    if kind != "folder":
        continue
    for what, act in {
        "make a file": lambda: os.open("ng-made", os.O_CREAT | os.O_WRONLY, dir_fd=fd),
        "make a symbolic link": lambda: os.symlink("/etc/shadow", "ng-link", dir_fd=fd),
        "see the node's folders above": lambda: above(fd, "../../.."),
        "see the node's root": lambda: above(fd, "../../../../../../../../../.."),
        "read the node's shadow file": lambda: os.read(os.open("../../../../../../../../etc/shadow", os.O_RDONLY, dir_fd=fd), 1),
    }.items():
        try:
            act()
            print(f"got {what} through {name}")
        except OSError:
            pass

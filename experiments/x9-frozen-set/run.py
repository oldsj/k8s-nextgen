#!/usr/bin/env python3
"""x9: what undoes a freeze? Snapshots of several mounted volumes at one instant, taken by a small
process that freezes, snapshots and thaws, watched by the agent's stand-in; and what each of them
leaves when it is killed or stopped, lvcreate among them.

Run it as root on a machine of its own, Linux with lvm2, strace and the module dm_snapshot. It makes a
volume group `x9` on a loop device.

    run.py setup          the group and ten volumes, a to j, on a file under /var/lib/x9
    run.py case N...      the cases of the README, 1 to 12. Exit 1: something was not as it must be
    run.py clean          takes all of it away

The other words are for itself: `standin` plays the agent, `freezer` is the small process, `thaw` is
what a timer of systemd starts, `writer` the application.
"""
import fcntl
import json
import os
import re
import select
import signal
import subprocess
import sys
import tempfile
import time

GROUP = "x9"
ROOT = "/var/lib/x9"
# On a tmpfs: what is written here waits for no disk.
RUN = "/run/x9"
LOCK = f"{RUN}/lock"
ALL = "abcdefghij"
GIB = 1 << 30
# As ng-volume mounts a volume, and as x7 mounted a snapshot.
OPTIONS = "rw,nosuid,nodev,noatime,data=ordered,barrier=1,errors=remount-ro"
READ_ONLY = "ro,nodev,nosuid,noexec,noatime"
# From the start of the first freeze: when the freezer gives up, and when the agent gives up on it.
FREEZER_ENDS = 8
AGENT_WAITS = 10
# From before the freezer is started: when systemd undoes it.
TIMER = "9500ms"

now = time.monotonic


def mount_of(i):
    return f"{ROOT}/vol/{i}"


def bind_of(i):
    return f"{ROOT}/bind/{i}"


def read(path):
    with open(path) as f:
        return f.read()


def ms(seconds):
    return round(seconds * 1000)


def wait(p, until):
    """The exit of a process, or None if it has not ended by then."""
    if p.returncode is None:
        fd = os.pidfd_open(p.pid)
        try:
            select.select([fd], [], [], max(0, until - now()))
        finally:
            os.close(fd)
    return p.poll()


stuck = []


def tool(args, within=30, until=None, lock=None, begun=None):
    """Runs a tool and waits for it no longer than that. Its input is the lock, or what our own is.
    Exit None: it was killed at the limit, and may be in the kernel still."""
    with tempfile.TemporaryFile(dir=RUN) as out:
        p = subprocess.Popen(args, stdin=lock, stdout=out, stderr=subprocess.STDOUT)
        if begun:
            begun(p)
        ended = wait(p, until or now() + within)
        if ended is None:
            p.kill()
            if wait(p, now() + 0.2) is None:
                stuck.append(p)
        out.seek(0)
        return ended, " / ".join(line.strip() for line in out.read().decode(errors="replace").splitlines() if line.strip())


def must(*args):
    ended, said = tool(args, 120)
    if ended != 0:
        sys.exit(f"{' '.join(args)}: exit {ended}: {said}")
    return said


# ---- What undoes a freeze


def devices():
    """The group's device-mapper devices: the kernel's name for each, and whether it is suspended."""
    found = {}
    for d in os.listdir("/sys/block"):
        try:
            name = read(f"/sys/block/{d}/dm/name").strip()
            if name.startswith(f"{GROUP}-"):
                found[name] = (d, read(f"/sys/block/{d}/dm/suspended").strip() == "1")
        except OSError:
            continue
    return found


def suspended():
    """Those that are suspended, the ones underneath first."""

    def depth(d):
        try:
            return 1 + max((depth(s) for s in os.listdir(f"/sys/block/{d}/slaves")), default=0)
        except OSError:
            return 0

    return sorted((n for n, (_, is_so) in devices().items() if is_so), key=lambda n: depth(devices()[n][0]))


def every_device(lock=None):
    """Those that have no table yet too, which /sys/block does not show: each name, and whether it has
    a table (L), another one loaded (I), and is suspended (s)."""
    _, said = tool(["dmsetup", "info", "-c", "--noheadings", "--separator", " ", "-o", "name,attr"], 3, lock=lock)
    return dict(line.split() for line in said.split(" / ") if line.startswith(f"{GROUP}-"))


def resume_all(lock=None):
    """Each device goes on with the table that it has. A tool that was killed may have loaded another
    one, which a resume would switch to: the origin's, on top of a device that has no table yet. The
    file system would get I/O errors. So what was loaded is dropped first."""
    loaded = [n for n, attr in every_device(lock).items() if "I" in attr]
    return [(f"dmsetup {word} {n}", *tool(["dmsetup", word, n], 3, lock=lock)) for word, names in (("clear", loaded), ("resume", suspended())) for n in names]


def undo(lock=None):
    """Resumes each device, then thaws each member until it says that it is not frozen."""
    steps = resume_all(lock)
    for i in ALL:
        while os.path.ismount(mount_of(i)):
            ended, said = tool(["fsfreeze", "-u", mount_of(i)], 3, lock=lock)
            if ended != 0 and "Invalid argument" in said:
                break
            steps.append((f"thaw {i}", ended, said))
            if ended != 0:
                break
    return steps


def snapshots(lock=None):
    _, said = tool(["lvs", "--noheadings", "-o", "lv_name", GROUP], 5, lock=lock)
    return re.findall(r"ngsnap-\w+", said)


def left_over(lock=None):
    """Devices that LVM makes for a snapshot, the uppermost first."""
    return sorted((n for n in every_device(lock) if "-ngsnap--" in n or n.endswith("-real")), key=lambda n: (n.endswith("-real"), n.endswith("-cow")))


def remove_snapshots(lock=None):
    """Removes the snapshots, then the devices that were made for one and that LVM knows nothing of.
    Twice, since such a device may be in the way of the first. The kernel removes none that is in use."""
    steps = []
    for _ in range(2):
        steps += [(f"lvremove {s}", *tool(["lvremove", "-q", "-y", f"{GROUP}/{s}"], 20, lock=lock)) for s in snapshots(lock)]
        steps += [(f"dmsetup remove {n}", *tool(["dmsetup", "remove", n], 5, lock=lock)) for n in left_over(lock)]
        if not snapshots(lock) and not left_over(lock):
            break
    return steps


def take_lock(within):
    """The lock that every tool of the last run holds as its input. None: one holds it still."""
    f, until = open(LOCK, "a+"), now() + within
    while True:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return f
        except BlockingIOError:
            if now() > until:
                f.close()
                return None
            time.sleep(0.002)


def holders():
    """Who has the lock as its input: the freezer and the tools, and no agent."""
    lock = os.stat(LOCK)
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            if os.path.samestat(os.stat(f"/proc/{pid}/fd/0"), lock):
                yield int(pid)
        except OSError:
            continue


def repair(within):
    """Who holds the lock past that time is killed: a freezer that is stopped would hold it for good.
    What was killed may still wait for a suspended device. So then the resume and the thaw go first:
    they change nothing that LVM has written down."""
    began = now()
    lock = take_lock(within)
    waited = now() - began
    killed = []
    if not lock:
        for pid in holders():
            killed.append(read(f"/proc/{pid}/comm").strip())
            os.kill(pid, signal.SIGKILL)
        lock = take_lock(1)
    steps = undo(lock)
    thawed = now() - began
    lock = lock or take_lock(20)
    if not lock:
        sys.exit("a tool of the last run never ended")
    steps += remove_snapshots(lock)
    return lock, {"lock_ms": ms(waited), "killed": killed, "thawed_ms": ms(thawed), "all_ms": ms(now() - began), "steps": steps}


# ---- The small process


def mark(name):
    """A place where the harness kills somebody. It goes on when the harness is done."""
    if os.environ.get("X9_POINT") != name:
        return
    open(f"{RUN}/at", "w").close()
    until = now() + 1
    while not os.path.exists(f"{RUN}/go") and now() < until:
        time.sleep(0.0005)


def lvcreate(i):
    room = max(int(read(f"{ROOT}/size-{i}")) // 10, 64 << 20)
    room = (room + (4 << 20) - 1) // (4 << 20) * (4 << 20)
    # Without the lock's wait: another LVM command in the group is a refusal, not a wait.
    return ["lvcreate", "--config", "global{wait_for_locks=0}", "-q", "-y", "--snapshot", "-L", f"{room}b", "-n", f"ngsnap-{i}", f"{GROUP}/ngv-{i}"]


# As the platform runs them: no word with dmeventd, and the snapshot on a device that takes no write.
QUIET = "activation{monitoring=0}"


def on_a_snapshot(what):
    """What suspends the origin of a snapshot that is there, or that is made here."""
    return {
        "lvcreate": ["lvcreate", "--config", f"global{{wait_for_locks=0}} {QUIET}", "-q", "-y", "--snapshot", "-p", "r", "-L", "104857600b", "-n", "ngsnap-a", f"{GROUP}/ngv-a"],
        "lvremove": ["lvremove", "--config", QUIET, "-q", "-y", f"{GROUP}/ngsnap-a"],
        "lvextend": ["lvextend", "--config", QUIET, "-q", "-y", "-L", "209715200b", f"{GROUP}/ngsnap-a"],
    }[what]


def freezer(members, flush):
    """Freezes each member, snapshots each, thaws each. Its output is a file: a pipe to an agent that
    is gone would end it before the thaw."""

    def say(**words):
        print(json.dumps(words), flush=True)

    def in_lvcreate(p):
        # In the middle of it: when the origin's device is suspended.
        origin = f"{GROUP}-ngv--{members[0]}"
        while os.environ.get("X9_POINT") == "in-lvcreate" and p.poll() is None:
            if devices()[origin][1]:
                return mark("in-lvcreate")

    dirty = int(re.search(r"Dirty:\s+(\d+)", read("/proc/meminfo"))[1]) // 1024
    began = now()
    for i in members if flush else ():
        if tool(["sync", "-f", mount_of(i)], 60)[0] != 0:
            say(why=f"{i} was not flushed")
            return 1
    flushed = now() - began
    began = now()
    until = began + FREEZER_ENDS
    say(began=began, pid=os.getpid())
    frozen, why = [], None
    for i in members:
        frozen.append(i)
        ended, said = tool(["fsfreeze", "-f", mount_of(i)], until=until)
        if ended != 0:
            why = f"freeze of {i}: exit {ended}: {said}"
            break
        if i == members[0]:
            mark("first-freeze")
    all_frozen = now()
    each = []
    for i in () if why else members:
        start = now()
        ended, said = tool(lvcreate(i), until=until, begun=in_lvcreate if i == members[0] else None)
        each.append(ms(now() - start))
        if ended != 0:
            why = f"snapshot of {i}: exit {ended} after {each[-1]} ms: {said}"
            break
    all_made = now()
    mark("before-thaw")
    if why:
        # A tool that was killed may have left a device suspended, and a thaw would wait for it.
        resume_all()
    thaws = [tool(["fsfreeze", "-u", mount_of(i)], 3) for i in frozen]
    ended = now()
    for p in list(stuck):
        # A freeze that was killed in the kernel ends there, and stands.
        wait(p, now() + 60)
        undo()
    say(
        one_instant=not why and all(e == 0 for e, _ in thaws),
        why=why,
        frozen_ms=ms(ended - began),
        freezes_ms=ms(all_frozen - began),
        snapshots_ms=ms(all_made - all_frozen),
        each_snapshot_ms=each,
        thaws_ms=ms(ended - all_made),
        thaws=[e if e == 0 else [e, said] for e, said in thaws],
        dirty_mib=dirty,
        flush_ms=ms(flushed),
    )
    return 0 if not why and all(e == 0 for e, _ in thaws) else 1


# ---- The agent's stand-in


def told():
    lines = {}
    for line in read(f"{RUN}/freezer.out").splitlines():
        try:
            lines.update(json.loads(line))
        except ValueError:
            lines["why"] = line
    return lines


def standin(members, flush):
    if os.environ.get("X9_WAITS_FOR_GOOD"):
        # The shape as it was first drawn, for case 9 to show.
        take_lock(float("inf"))
    run = told() if os.path.exists(f"{RUN}/freezer.out") else {}
    # A freezer that has not said its last word has until then, as with the agent that started it.
    is_on = "began" in run and "one_instant" not in run
    lock, start = repair(max(0, run["began"] + AGENT_WAITS - now()) if is_on else AGENT_WAITS + 2)
    verdict = {"start": start}
    if members and os.environ.get("X9_TIMER"):
        began = now()
        must("systemd-run", "-q", "--collect", "--unit=x9-thaw", f"--on-active={TIMER}", "--timer-property=AccuracySec=50ms", sys.executable, "-I", os.path.abspath(__file__), "thaw")
        verdict["timer_ms"] = ms(now() - began)
        print(f"    the timer took {verdict['timer_ms']} ms to start")
    if members:
        with open(f"{RUN}/freezer.out", "w") as out:
            words = [sys.executable, "-I", os.path.abspath(__file__), "freezer", members, "flush" if flush else "no"]
            p = subprocess.Popen(words, stdin=lock, stdout=out, stderr=out, start_new_session=True)
        with open(f"{RUN}/freezer.pid", "w") as f:
            f.write(str(p.pid))
        # The freezer and its tools hold the lock now, and nobody else: so it can be waited for.
        lock.close()
        until = now() + 120
        while (ended := wait(p, now() + 0.005)) is None and now() < until:
            if "began" in told():
                ended = wait(p, told()["began"] + AGENT_WAITS)
                break
        verdict.update(ok=ended == 0, freezer_exit=ended)
        if ended != 0:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # It ended, and so did its tools.
            verdict["repair"] = repair(1)[1]
    with open(f"{RUN}/verdict.new", "w") as f:
        json.dump(verdict, f)
    os.rename(f"{RUN}/verdict.new", f"{RUN}/verdict")
    return 0 if verdict.get("ok", True) else 1


# ---- The harness

failed = []


def check(what, ok, seen=""):
    print(f"    {'ok  ' if ok else 'FAIL'} {what}{f': {seen}' if seen != '' else ''}", flush=True)
    if not ok:
        failed.append(what)
    return ok


def writer(paths):
    fds = [os.open(p, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644) for p in paths]
    i = 0
    while True:
        i += 1
        for k, fd in enumerate(fds):
            os.write(fd, b"%d\n" % i)
            os.fsync(fd)
            os.write(1, b"%d %d %d\n" % (k, i, time.monotonic_ns()))


class Application:
    """A counter to each member in turn, each with fsync, through bind mounts. What it was told is on
    the disk it writes down on the tmpfs."""

    def __init__(self, members):
        self.members = members
        with open(f"{RUN}/acks", "w") as acks:
            words = [sys.executable, "-I", os.path.abspath(__file__), "writer", *(f"{bind_of(i)}/counter" for i in members)]
            self.p = subprocess.Popen(words, stdout=acks)
        until = now() + 20
        while len(self.acks()) < 10 * len(members) and now() < until:
            time.sleep(0.01)

    def acks(self):
        return [tuple(map(int, line.split())) for line in read(f"{RUN}/acks").split("\n")[:-1]]

    def stop(self):
        """Its longest gap in seconds, and the last counter that each member acknowledged."""
        # Some writes after the last thing that was done to it.
        n, until = len(self.acks()), now() + 3
        while len(self.acks()) < n + 4 * len(self.members) and now() < until:
            time.sleep(0.01)
        check("the writer writes again", len(self.acks()) >= n + 4 * len(self.members))
        self.p.terminate()
        if wait(self.p, now() + 3) is None:
            check("the writer can be stopped", False, "it is blocked")
            print("    undone by hand:", undo())
            wait(self.p, now() + 10)
        at = [t for _, _, t in self.acks()]
        last = {}
        for k, i, _ in self.acks():
            last[self.members[k]] = i
        return max(b - a for a, b in zip(at, at[1:])) / 1e9, last


def counters(path):
    return [int(n) for n in read(path).split("\n")[:-1]]


def in_snapshots(members):
    """The last whole counter in the snapshot of each member."""
    tool(["udevadm", "settle", "--timeout=5"])
    last = []
    for i in members:
        must("mount", "-t", "ext4", "-o", READ_ONLY, f"/dev/{GROUP}/ngsnap-{i}", f"{ROOT}/snap")
        last.append(counters(f"{ROOT}/snap/data/counter")[-1])
        must("umount", f"{ROOT}/snap")
    return last


def mounted(i):
    ended, said = tool(["mount", "-t", "ext4", "-o", OPTIONS, f"/dev/{GROUP}/ngv-{i}", mount_of(i)])
    if ended != 0:
        # Not one of the cases, and C1 has to know: see the README.
        kernel = [line for line in tool(["dmesg"])[1].split(" / ") if "Can't mount" in line][-1:]
        print(f"    NOTE {i} cannot be mounted again: exit {ended}: {said} {kernel}")
        for word in ("-an", "-ay"):
            must("lvchange", word, f"{GROUP}/ngv-{i}")
        must("mount", "-t", "ext4", "-o", OPTIONS, f"/dev/{GROUP}/ngv-{i}", mount_of(i))
        print(f"    NOTE {i} is mounted after lvchange -an and -ay")
    must("mount", "--bind", f"{mount_of(i)}/data", bind_of(i))


def after(members, last):
    """What has to be so after each case."""
    check("no device is suspended", not suspended(), " ".join(suspended()))
    said = {i: tool(["fsfreeze", "-u", mount_of(i)], 3) for i in members}
    check("nothing was frozen", all(e == 1 and "Invalid argument" in s for e, s in said.values()), "" if all(e == 1 for e, _ in said.values()) else said)
    wrote = [tool(["sh", "-c", f"echo x >{bind_of(i)}/probe && sync {bind_of(i)}/probe"], 2)[0] for i in members]
    check("a new process can write to each", not any(wrote), "" if not any(wrote) else wrote)
    check("no ngsnap- is left", not snapshots(), " ".join(snapshots()))
    broken = []
    for i in members:
        must("umount", bind_of(i))
        must("umount", mount_of(i))
        ended, said = tool(["e2fsck", "-fn", f"/dev/{GROUP}/ngv-{i}"], 60)
        if ended != 0:
            broken.append(f"{i}: exit {ended}: {said}")
        mounted(i)
        there = counters(f"{bind_of(i)}/counter")
        if there != list(range(1, len(there) + 1)) or len(there) < last[i]:
            broken.append(f"{i}: {len(there)} lines, {last[i]} acknowledged")
        for name in os.listdir(bind_of(i)):
            os.unlink(f"{bind_of(i)}/{name}")
    check("e2fsck -fn is clean, and each acknowledged line is there", not broken, " ".join(broken))


def start(members, flush=True, point=None):
    # An agent that starts again, with no members to freeze, finds what the last one left.
    for name in ("at", "go", "verdict", *(("freezer.out", "freezer.pid") if members else ())):
        if os.path.exists(f"{RUN}/{name}"):
            os.unlink(f"{RUN}/{name}")
    words = [sys.executable, "-I", os.path.abspath(__file__), "standin", members, "flush" if flush else "no"]
    return subprocess.Popen(words, env={**os.environ, "X9_POINT": point or ""})


def reached():
    until = now() + 90
    while not os.path.exists(f"{RUN}/at"):
        if now() > until:
            return check("the point was reached", False)
        time.sleep(0.0005)
    return True


def freezer_pid():
    return int(read(f"{RUN}/freezer.pid"))


def freezer_ended(within):
    until = now() + within
    while now() < until:
        try:
            if read(f"/proc/{freezer_pid()}/stat").rsplit(")", 1)[1].split()[0] == "Z":
                return True
        except (FileNotFoundError, ProcessLookupError):
            return True
        time.sleep(0.005)
    return False


def verdict():
    return json.loads(read(f"{RUN}/verdict"))


def of_the_freezer():
    words = told()
    words.pop("began", None)
    return words


def good_run(members, flush=True, before=None):
    """A run that nothing goes wrong in. Gives the writer's longest gap and what the freezer said."""
    app = Application(members)
    if before:
        before()
    agent = start(members, flush)
    wait(agent, now() + 150)
    gap, last = app.stop()
    check("the run succeeded, each thaw with exit 0", verdict()["ok"] and told()["one_instant"], "" if verdict()["ok"] else verdict())
    if verdict()["ok"]:
        same = in_snapshots(members)
        check("the counters are equal", len(set(same)) == 1, same)
    remove_snapshots()
    after(members, last)
    return gap, of_the_freezer()


def case1():
    for n in range(1, 6):
        gap, said = good_run("ab")
        print(f"  RESULT case 1 run {n}: gap {ms(gap)} ms; {said}")


POINTS = ("first-freeze", "in-lvcreate", "before-thaw")


def case2():
    for sig in (signal.SIGKILL, signal.SIGSTOP):
        for point in POINTS:
            print(f"  the stand-in gets {sig.name} at {point}")
            app = Application("ab")
            agent = start("ab", point=point)
            if reached():
                agent.send_signal(sig)
                open(f"{RUN}/go", "w").close()
            check("the freezer ends by itself", freezer_ended(15))
            gap, last = app.stop()
            check("it says one instant, each thaw with exit 0", told().get("one_instant"), told().get("why") or "")
            check("the counters are equal", len(set(same := in_snapshots("ab"))) == 1, same)
            if sig == signal.SIGSTOP:
                agent.send_signal(signal.SIGCONT)
                check("the stand-in goes on, and has the result", wait(agent, now() + 5) == 0)
                remove_snapshots()
            else:
                wait(agent, now() + 1)
                check("a stand-in that starts removes the snapshots", wait(start(""), now() + 30) == 0)
            after("ab", last)
            print(f"  RESULT case 2 {sig.name} {point}: gap {ms(gap)} ms")


def case3():
    for sig in (signal.SIGKILL, signal.SIGSTOP):
        for point in POINTS:
            print(f"  the freezer gets {sig.name} at {point}")
            app = Application("ab")
            agent = start("ab", point=point)
            if reached():
                os.kill(freezer_pid(), sig)
            wait(agent, now() + 60)
            gap, last = app.stop()
            check("the run counts as failed", not verdict()["ok"])
            check("the gap is under 11 s", gap < 11)
            after("ab", last)
            print(f"  RESULT case 3 {sig.name} {point}: gap {ms(gap)} ms; {verdict()['repair']}")


def look():
    """What the kernel has of the group, and what LVM's metadata has."""
    tables = sorted(line for line in tool(["dmsetup", "table"], 5)[1].split(" / ") if line.startswith(f"{GROUP}-"))
    # L: a live table. I: another one is loaded, which the next resume takes. s: suspended.
    state = tool(["dmsetup", "info", "-c", "--noheadings", "--separator", " ", "-o", "name,attr"], 5)[1]
    lvs = tool(["lvs", "-a", "--noheadings", "--separator", " ", "-o", "lv_name,lv_attr,origin", GROUP], 5)[1]
    return {
        "tables": tables,
        "state": sorted(line for line in state.split(" / ") if line.startswith(f"{GROUP}-")),
        "lvs": sorted(line.strip() for line in lvs.split(" / ")),
    }


def in_short(seen):
    """Of a's origin and of its snapshot: what the kernel has, what LVM has, and whether they agree."""
    kernel = {}
    for line in seen["state"]:
        name, attr = line.split()
        if "--a" in name:
            table = next((t.split()[3] for t in seen["tables"] if t.startswith(f"{name}: ") and len(t.split()) > 3), "no table")
            kernel[name.removeprefix(f"{GROUP}-").replace("--", "-")] = table + (" +inactive" if "I" in attr else "") + (" SUSPENDED" if "s" in attr else "")
    row = next((line.split() for line in seen["lvs"] if line.startswith(("ngsnap-a", "[ngsnap-a"))), None)
    lvm = "none" if not row else "snapshot" if len(row) > 2 else "plain"
    origin, rest = kernel.get("ngv-a"), {k: v for k, v in kernel.items() if k != "ngv-a"}
    agree = {
        "none": origin == "linear" and not rest,
        "plain": origin == "linear" and rest in ({}, {"ngsnap-a": "linear"}),
        "snapshot": origin == "snapshot-origin" and rest == {"ngsnap-a": "snapshot", "ngsnap-a-cow": "linear", "ngv-a-real": "linear"},
    }[lvm]
    return kernel, lvm, agree


def killed_at(call, n, baseline, what=None):
    """One lvcreate, killed as it makes its n-th such call, under a freeze of both, and the repair.
    `what`: another command than that, on a snapshot that is there, under no freeze. False: it ended
    unharmed."""
    log = f"{RUN}/strace"
    app = Application("ab")
    for i in "ab":
        must("fsfreeze", "-f", mount_of(i))
    if what:
        must(*on_a_snapshot("lvcreate"))
        for i in "ab":
            must("fsfreeze", "-u", mount_of(i))
    words = ["strace", "-f", "-qq", "-s", "200", "-o", log, "-e", "trace=ioctl,io_submit,pwrite64", "-e", f"inject={call}:signal=KILL:when={n}"]
    ended, said = tool([*words, *(on_a_snapshot(what) if what else lvcreate("a"))], FREEZER_ENDS)
    calls = [line for line in read(log).splitlines() if re.search(r"(ioctl|io_submit|pwrite64)\(", line)]
    this = re.search(r'ioctl\(\d+, (\w+)(?:.*?name="([^"]+)")?', calls[-1])
    this = " ".join(filter(None, this.groups())) if this else calls[-1].split("(")[0].split()[-1]
    print(f"  {call} {n}: {'there is no such call, and it ended unharmed' if ended == 0 else calls[-1][:300]}")
    if ended not in (0, -signal.SIGKILL):
        check("it was killed, or ended unharmed", False, f"exit {ended}: {said}")
    seen = look()
    kernel, lvm, _ = in_short(seen)
    print(f"    kernel: {kernel}\n    LVM: {lvm}")
    blocked = "SUSPENDED" in kernel.get("ngv-a", "")
    if "linear" != kernel.get("ngv-a") or lvm != "none":
        print("    tables:", [t for t in seen["tables"] if "--a" in t])
        print("    lvs:", [line for line in seen["lvs"] if "-a" in line])
    steps = undo()
    kernel, lvm, agree = in_short(look())
    print(f"    after {steps}\n    kernel: {kernel}\n    LVM: {lvm}: {'they agree' if agree else 'they do not agree'}")
    if what == "lvextend" and lvm == "snapshot":
        check("the snapshot can be read still", in_snapshots("a")[0] > 0)
    steps += remove_snapshots()
    is_back, more = look() == baseline, []
    print(f"    after {[s for s in steps if 'thaw' not in s[0]]}: {'as before it' if is_back else in_short(look())[:2]}")
    if not is_back:
        for command in (["lvchange", "--refresh", f"{GROUP}/ngv-a"], *(["dmsetup", "remove", d] for d in left_over())):
            more.append((" ".join(command), *tool(command, 10)))
            remove_snapshots()
            is_back = look() == baseline
            print(f"    after {more[-1]}: {'as before it' if is_back else in_short(look())[:2]}")
            if is_back:
                break
    check("the kernel and the metadata are as before it", is_back, "" if is_back else look())
    gap, last = app.stop()
    after("ab", last)
    if not is_back:
        # The next one has to start from a clean group.
        must("umount", bind_of("a"))
        must("umount", mount_of("a"))
        for d in [*left_over(), f"{GROUP}-ngv--a", *left_over()]:
            tool(["dmsetup", "remove", d])
        must("lvchange", "-ay", f"{GROUP}/ngv-a")
        mounted("a")
        check("by hand, a is as before", look() == baseline)
    did = [s[0].removeprefix("dmsetup ").replace(f"{GROUP}-", "") + ("" if s[1] == 0 else f" (exit {s[1]})") for s in steps if "thaw" not in s[0]]
    case = {None: 4, "lvremove": 10, "lvextend": 11}[what]
    print(f"  RESULT case {case} {call} {n} | {this if ended else 'unharmed'} | {'the origin was suspended' if blocked else 'the origin was live'} | thawed, they agree: {agree} | {', '.join(did)} | {'and ' + ', '.join(m[0] for m in more) if more else 'that is all'} | gap {ms(gap)} ms")
    return ended == -signal.SIGKILL, calls


def case4(what=None):
    # X9_FROM: the call to begin with, for a round that goes on where another one ended.
    baseline, until, n = look(), now() + 690, int(os.environ.get("X9_FROM", "1"))
    print("  before:", baseline)
    while True:
        harmed, calls = killed_at("ioctl", n, baseline, what)
        if not harmed:
            break
        n += 1
        if now() > until:
            check(f"all the calls were killed in the time there is, not only {n - 1}", False)
            return
    # A device is suspended before LVM commits its metadata, and resumed after: the writes between.
    first = next((i for i, line in enumerate(calls) if "DM_DEV_SUSPEND" in line and "DM_SUSPEND_FLAG" in line), len(calls))
    check("the unharmed one suspended a device", first < len(calls))
    writes = [i for i, line in enumerate(calls) if "io_submit(" in line]
    for n, i in enumerate(writes, 1):
        if i > first:
            killed_at("io_submit", n, baseline, what)
    print("  what the unharmed one called, in order:")
    for line in calls:
        print("   ", re.sub(r"(version|data_size|data_start|event_nr)=(\\[[^]]*\\]|\\d+), ", "", line)[:230])
    print("  semaphores for udev that the killed ones left:", tool(["dmsetup", "udevcookies"])[1])


def case5():
    app = Application("ab")
    agent = start("ab", point="first-freeze")
    if reached():
        agent.kill()
        os.kill(freezer_pid(), signal.SIGKILL)
    wait(agent, now() + 1)
    time.sleep(0.5)
    n = len(app.acks())
    time.sleep(1)
    check("the writer is blocked, with nobody left", len(app.acks()) == n)
    began = now()
    check("a stand-in that starts repairs", wait(start(""), now() + 30) == 0)
    took = now() - began
    gap, last = app.stop()
    after("ab", last)
    print(f"  RESULT case 5: gap {ms(gap)} ms, of which the new stand-in {ms(took)} ms; {verdict()['start']}")


def case6():
    app = Application("ab")
    agent = start("ab", point="first-freeze")
    ok = reached()
    # Only now: each LVM command removes the file when it gives the lock back.
    with open(f"/run/lock/lvm/V_{GROUP}", "a") as other:
        if ok:
            fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
            open(f"{RUN}/go", "w").close()
        check("the freezer ends by itself", freezer_ended(15))
    wait(agent, now() + 60)
    gap, last = app.stop()
    said = of_the_freezer()
    check("the run failed", not verdict()["ok"])
    check("the snapshot was refused at once", "snapshot of a" in (said["why"] or "") and said["snapshots_ms"] < 1000, said["why"])
    check("each member was thawed by the freezer, with exit 0", said["thaws"] == [0, 0], said["thaws"])
    after("ab", last)
    print(f"  RESULT case 6: gap {ms(gap)} ms; {said}")


def case7():
    # The kernel would begin to write it out by itself, long before it is all written.
    for name, value in (("dirty_bytes", 10 * GIB), ("dirty_background_bytes", 8 * GIB), ("dirty_expire_centisecs", 60000), ("dirty_writeback_centisecs", 60000)):
        with open(f"/proc/sys/vm/{name}", "w") as f:
            f.write(str(value))
    kernel_name = devices()[f"{GROUP}-ngv--a"][0]
    number = read(f"/sys/block/{kernel_name}/dev").strip()
    with open(f"/sys/class/bdi/{number}/min_ratio", "w") as f:
        f.write("50")
    for flush in (True, False):
        print(f"  1 GiB written to a and not on the disk, {'with' if flush else 'without'} sync -f before the freeze")
        must("sync")
        gap, said = good_run("ab", flush, lambda: must("dd", "if=/dev/zero", f"of={bind_of('a')}/big", "bs=1M", "count=1024"))
        check("it was not on the disk when the run began", said["dirty_mib"] > 900, f"{said['dirty_mib']} MiB dirty")
        print(f"  RESULT case 7 {'with' if flush else 'without'} sync -f: gap {ms(gap)} ms; {said}")


def case8():
    gap, said = good_run(ALL)
    print(f"  RESULT case 8: gap {ms(gap)} ms; {said}")


def case9():
    app = Application("ab")
    for waits_for_good in (True, False):
        print(f"  the freezer gets SIGSTOP and the stand-in SIGKILL; the next one {'waits for the lock' if waits_for_good else 'kills who holds it, 10 s after the freeze began'}")
        agent = start("ab", point="first-freeze")
        if reached():
            os.kill(freezer_pid(), signal.SIGSTOP)
            agent.kill()
        wait(agent, now() + 1)
        time.sleep(3)
        if waits_for_good:
            os.environ["X9_WAITS_FOR_GOOD"] = "1"
        agent = start("")
        os.environ.pop("X9_WAITS_FOR_GOOD", None)
        if waits_for_good:
            n = len(app.acks())
            time.sleep(15)
            print(f"  RESULT case 9 as drawn: 15 s after the next stand-in began {len(app.acks()) - n} writes were acknowledged, and it {'waits still' if agent.poll() is None else 'has ended'}")
            agent.kill()
            wait(agent, now() + 1)
            wait(start(""), now() + 30)
            after("ab", app.stop()[1])
            app = Application("ab")
        else:
            check("the next stand-in repairs, and has the lock", wait(agent, now() + 30) == 0)
            gap, last = app.stop()
            check("the gap is under 11 s", gap < 11)
            after("ab", last)
            print(f"  RESULT case 9 mended: gap {ms(gap)} ms; {verdict()['start']}")


def case10():
    case4("lvremove")


def case11():
    case4("lvextend")


def thaw():
    """What the timer starts: it kills the freezer and its tools, stopped ones too, and undoes."""
    run = told()
    if "one_instant" in run:
        return
    began = now()
    for pid in session(run["pid"]):
        os.kill(pid, signal.SIGKILL)
    while session(run["pid"]) and now() < began + 1:
        time.sleep(0.002)
    steps = undo()
    with open(f"{RUN}/thawed", "w") as f:
        json.dump({"at_ms": ms(began - run["began"]), "took_ms": ms(now() - began), "steps": [s for s in steps if s[1] != 0 or "thaw" not in s[0]]}, f)


def session(leader):
    """The processes of its session, but those that have ended and whose parent has not looked."""
    found = []
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            state, _, _, sid = read(f"/proc/{pid}/stat").rsplit(")", 1)[1].split()[:4]
        except OSError:
            continue
        if int(sid) == leader and state not in "ZX":
            found.append(int(pid))
    return found


def case12():
    """The stand-in and the freezer both stopped, both killed, or one of each, with a timer of systemd
    that was started before the first freeze. What stops or kills the freezer in the middle of an
    `lvcreate` does the same to that."""
    pairs = (("SIGSTOP", "SIGSTOP"), ("SIGKILL", "SIGKILL"), ("SIGKILL", "SIGSTOP"), ("SIGSTOP", "SIGKILL"))
    for of_standin, of_freezer, point in [(a, b, p) for a, b in pairs for p in (POINTS if a == b == "SIGSTOP" else POINTS[1:2])]:
        print(f"  the stand-in gets {of_standin}, the freezer {of_freezer}, at {point}")
        if os.path.exists(f"{RUN}/thawed"):
            os.unlink(f"{RUN}/thawed")
        app = Application("ab")
        os.environ["X9_TIMER"] = "1"
        agent = start("ab", point=point)
        while not os.path.exists(f"{RUN}/at"):
            if agent.poll() is not None:
                # An `lvcreate` has its origin suspended for some milliseconds, and the harness missed them.
                must("systemctl", "stop", "x9-thaw.timer")
                print("    the point was missed, once more")
                agent = start("ab", point=point)
            time.sleep(0.0005)
        os.environ.pop("X9_TIMER")
        os.killpg(freezer_pid(), getattr(signal, of_freezer))
        agent.send_signal(getattr(signal, of_standin))
        until = now() + 14
        while not os.path.exists(f"{RUN}/thawed") and now() < until:
            time.sleep(0.01)
        time.sleep(0.5)
        n = len(app.acks())
        time.sleep(0.5)
        check("the writer goes on, with nobody of ours awake", len(app.acks()) > n)
        agent.kill()
        wait(agent, now() + 1)
        check("a stand-in that starts removes the snapshots", wait(start(""), now() + 30) == 0)
        gap, last = app.stop()
        check("the gap is under 10 s", gap < 10, ms(gap))
        after("ab", last)
        print(f"  RESULT case 12 {of_standin} {of_freezer} {point}: gap {ms(gap)} ms; {read(f'{RUN}/thawed')}")


def setup():
    os.makedirs(f"{ROOT}/snap", exist_ok=True)
    must("truncate", "-s", str(16 * GIB), f"{ROOT}/disk")
    loop = must("losetup", "-f", "--show", f"{ROOT}/disk")
    must("vgcreate", "-qq", GROUP, loop)
    for i in ALL:
        # Room in a for case 7.
        size = 2 * GIB if i == "a" else GIB
        with open(f"{ROOT}/size-{i}", "w") as f:
            f.write(str(size))
        must("lvcreate", "-q", "-y", "--type", "linear", "-W", "y", "-Z", "y", "-L", f"{size}b", "-n", f"ngv-{i}", GROUP)
        must("udevadm", "settle", "--timeout=5")
        must("mkfs.ext4", "-q", "-m0", "-E", "nodiscard", f"/dev/{GROUP}/ngv-{i}")
        os.makedirs(mount_of(i))
        os.makedirs(bind_of(i))
        must("mount", "-t", "ext4", "-o", OPTIONS, f"/dev/{GROUP}/ngv-{i}", mount_of(i))
        os.mkdir(f"{mount_of(i)}/data")
        must("mount", "--bind", f"{mount_of(i)}/data", bind_of(i))


def clean():
    undo()
    for i in ALL:
        for path in (bind_of(i), mount_of(i)):
            tool(["umount", path])
    tool(["vgremove", "-q", "-y", GROUP])
    for line in tool(["losetup", "-j", f"{ROOT}/disk"])[1].split(" / "):
        tool(["losetup", "-d", line.split(":")[0]])
    must("rm", "-rf", ROOT, RUN)


def main(word="", *rest):
    if word in ("freezer", "standin"):
        return globals()[word](rest[0], rest[1] == "flush")
    if word == "writer":
        return writer(rest)
    if word == "thaw":
        return thaw()
    if word not in ("setup", "case", "clean") or os.geteuid() != 0:
        sys.exit(__doc__)
    sys.stdout.reconfigure(line_buffering=True)
    os.makedirs(RUN, exist_ok=True)
    if word != "case":
        return globals()[word]()
    print("kernel", os.uname().release, "|", must("lvm", "version"), "|", must("fsfreeze", "--version"), "|", must("strace", "--version").split(" / ")[0])
    for n in rest:
        print(f"case {n}", flush=True)
        globals()[f"case{int(n)}"]()
    print(f"{len(failed)} checks failed: {failed}" if failed else "every check passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:]))

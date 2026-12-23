"""See ../limits.sh."""
import glob, hashlib, os, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import MB, PRIVATE, SLICE, STATE, W, Checks, Node, busybox_image, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
KIB = 1 << 10
PAGE = "httpd -p [::]:8080 -h /www; "

# A process of the range's first user, with no group and no capability, that has the overlay's file
# open for writing, as gVisor's kernel has.
FILL = """
import os, sys
fd, uid, n = os.open(sys.argv[1], os.O_RDWR), int(sys.argv[2]), 0
end = os.fstat(fd).st_size
os.setgroups([]); os.setresgid(uid, uid, uid); os.setresuid(uid, uid, uid)
try:
    while n < 1024:
        os.pwrite(fd, b"x" * (1 << 20), end + (n << 20)); n += 1
    os.fsync(fd)
except OSError:
    pass
print(n)
"""


class Neighbor:
    """Asks the neighbor's page all the while, and keeps the longest it took and what went wrong."""

    def __init__(self, node):
        self.node, self.longest, self.asked, self.wrong, self.over = node, 0, 0, [], False
        self.thread = threading.Thread(target=self.watch, daemon=True)
        self.thread.start()

    def watch(self):
        while not self.over:
            t = time.monotonic()
            got = self.node.get("neighbor")
            took = time.monotonic() - t
            self.asked, self.longest = self.asked + 1, max(self.longest, took)
            if got != "a page\n":
                self.wrong.append((round(t, 1), got))
            time.sleep(0.02)

    def since(self, ok, what):
        ok.is_so(f"the neighbor answered all the while ({self.asked} times, {self.longest * 1000:.0f} ms at most)", self.asked and not self.wrong, f"{what}: {self.wrong[:3]}")
        self.asked, self.longest, self.wrong = 0, 0, []


def cgroup(execution, file):
    return read(f"{SLICE}/i-{execution}/{file}").strip()


def inside(execution, script):
    done = run(RUNSC, "--root", f"{PRIVATE}/x/{execution}", "exec", execution, "/bin/sh", "-c", script, timeout=120)
    return (done.stdout + done.stderr).strip()


def free():
    s = os.statvfs(STATE)
    return s.f_bavail * s.f_frsize // MB


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: limits.sh BIN")
    ok = Checks("LIMITS")
    node = Node(sys.argv[1], RUNSC, disk=1024)
    print(f"limits: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    image = busybox_image(node)

    def start(name, script, **more):
        node.put(name, image, ["/bin/sh", "-c", script], **more)
        node.set()
        return node.until(f"{name} does not start", lambda: node.ready(name))

    start("neighbor", PAGE + "exec sleep 1000000", ports=[8080])
    neighbor = Neighbor(node)

    print("1. what is written down")
    one = start("one", PAGE + "exec sleep 1000000", ports=[8080], memory=200 * MB, scratch=["/scratch"])
    ok.equal("memory.max, what is declared and 64 MiB for the sandbox", cgroup(one, "memory.max"), str(264 * MB))
    ok.equal("memory.swap.max", cgroup(one, "memory.swap.max"), "0")
    ok.equal("memory.oom.group", cgroup(one, "memory.oom.group"), "1")
    ok.equal("pids.max", cgroup(one, "pids.max"), "1024")
    ok.equal("cpu.weight", cgroup(one, "cpu.weight"), "100")
    disk = os.stat(f"{STATE}/x/{one}/disk")
    ok.is_so("its filesystem's blocks are taken, and not only promised", disk.st_blocks * 512 >= disk.st_size > 64 * MB, disk)

    total = inside(one, "grep MemTotal /proc/meminfo").split()
    ok.equal("the application sees the limit as the machine's memory", total[1:], [str(264 * KIB), "kB"])

    print("2. memory")
    node.put("hungry", image, ["/bin/sh", "-c", PAGE + "sleep 1; tail /dev/zero"], ports=[8080], memory=100 * MB)
    node.set()
    end = node.until("one that takes all memory does not end", lambda: node.ends_of("hungry"), 60)[0]
    ok.is_so("it ended for memory, and the end says so", end["out_of_memory"] and end["exit"] == {"Signal": 9}, end)
    ok.is_so(f"with the peak, {end['memory_peak'] // MB} MiB", 150 * MB < end["memory_peak"] <= 165 * MB, end["memory_peak"])
    ok.equal("nothing of it runs", node.processes(end["id"]), [])
    node.drop("hungry")
    neighbor.since(ok, "memory")

    print("3. processes")
    bomb = start("bomb", "sleep 1; while :; do sleep 1000000 & done", memory=400 * MB)
    most = 0
    until = time.monotonic() + 10
    while time.monotonic() < until and not node.ends_of("bomb"):
        most = max(most, int(cgroup(bomb, "pids.current") or 0))
        time.sleep(0.05)
    ended = node.ends_of("bomb")
    print(f"        {most} tasks on the node at most; " + (f"it ended: {ended[0]['exit']}, out of memory: {ended[0]['out_of_memory']}" if ended else "it goes on"))
    ok.is_so("never more than its number", 0 < most <= 1024, most)
    node.drop("bomb")
    node.set()
    node.until("the bomb does not go", lambda: not node.executions("bomb"), 60)
    ok.equal("its end says that it had as many as it may, and the hungry one's does not", [node.ends_of(n)[0]["process_limit"] for n in ("bomb", "hungry")], [True, False])
    neighbor.since(ok, "processes")

    print("4. the disk")
    before = free()
    said = inside(one, "dd if=/dev/zero of=/fill bs=1M count=400 2>&1; df -m / | tail -1")
    wrote = next((int(l.split("+")[0]) for l in said.splitlines() if l.endswith("records out")), -1)
    ok.is_so(f"a write of 400 MiB stops at 64 ({wrote})", 60 <= wrote <= 64, said)
    ok.equal("the application answers with its disk full", node.get("one"), "a page\n")
    store = glob.glob(f"{STATE}/x/{one}/f/root/.gvisor.filestore.*")
    ok.equal("the overlay's file", len(store), 1)
    user = os.stat(store[0]).st_uid or next(int(l.split()[1]) for l in open(f"/proc/{node.processes(one)[0]}/status") if l.startswith("Uid"))
    past = int(run("python3", "-Ic", FILL, store[0], user).stdout or -1)
    ok.is_so(f"past gVisor's limit, on the file itself: {past} MiB of 1024 tried", 0 <= past <= 16, past)
    ok.is_so("the node's disk gave nothing more than it had set aside", before - free() <= 4, (before, free()))
    ok.equal("the application still answers", node.get("one"), "a page\n")
    neighbor.since(ok, "the disk")

    print("5. folders in memory")
    for folder in ("/tmp", "/scratch"):
        said = inside(one, f"dd if=/dev/zero of={folder}/fill bs=1M count=400 2>&1")
        wrote = next((int(l.split("+")[0]) for l in said.splitlines() if l.endswith("records out")), -1)
        ok.is_so(f"{folder}: a write of 400 MiB stops at a quarter of its memory, 50 ({wrote})", 49 <= wrote <= 50, said)
        ok.equal("the application answers with it full", node.get("one"), "a page\n")
    neighbor.since(ok, "folders in memory")

    print("6. output without end")
    loud = start("loud", "yes 0123456789", memory=64 * MB)
    time.sleep(4)
    pid = read(f"{STATE}/x/{loud}/begun")
    written = lambda: int(next(l.split()[1] for l in read(f"/proc/{pid}/io").splitlines() if l.startswith("wchar")))
    a, t = written(), time.monotonic()
    time.sleep(5)
    rate = (written() - a) / (time.monotonic() - t) / MB
    ok.is_so(f"it is written at {rate:.2f} MiB a second", 0.5 < rate < 1.1, rate)
    kept = sum(os.path.getsize(f) for f in glob.glob(f"{STATE}/x/{loud}/out-*"))
    ok.is_so(f"{kept} bytes are kept", kept <= MB + 65536, kept)
    first, bytes_, ended = node.output(loud, {"Byte": 0}, 4096)
    ok.is_so(f"asked for its first bytes, the node says that it has none before {first}", first > MB and len(bytes_) == 4096 and not ended, (first, len(bytes_), ended))
    line = b"0123456789\n"
    ok.equal("and gives those that belong there", bytes_, (line * 400)[first % 11:][:4096])
    node.drop("loud")
    neighbor.since(ok, "output")

    print("7. every CPU")
    start("busy", "for i in $(seq 64); do (while :; do :; done) & done; wait", memory=128 * MB)
    time.sleep(5)
    neighbor.since(ok, "every CPU")

    print("8. the node's own disk, of 1 GiB: a twentieth stays free")
    node.drop("busy", "one")
    node.set()
    node.until("they stay", lambda: len(node.report["executions"]) == 1, 30)
    full = os.statvfs(STATE)
    floor, before = full.f_blocks * full.f_frsize // MB // 20, free()
    no_room = lambda name: next(iter(f["reason"].items()))[1] if (f := node.failure(name)) and "NoRoom" in f["reason"] else None
    # An eighth is beside what the application may write.
    node.put("too much", image, ["/bin/sh", "-c", "exec sleep 1000000"], root_bytes=(before - floor // 2) * MB * 8 // 9)
    node.set()
    node.until("neither", lambda: node.ready("too much") or node.failure("too much"))
    ok.is_so("an instance that would leave less does not start", no_room("too much") and free() >= before - 1, (node.failure("too much"), free(), before))
    node.put("too much", image, ["/bin/sh", "-c", "exec sleep 1000000"], root_bytes=(before - floor * 2) * MB * 8 // 9)
    node.set()
    node.until("one that leaves enough does not start", lambda: node.ready("too much"))
    ok.is_so(f"one that leaves {free()} MiB does", free() >= floor, free())
    node.drop("too much")
    node.set()
    node.until("it stays", lambda: len(node.report["executions"]) == 1, 30)
    for what, takes in (("bytes", "os.posix_fallocate(f, 0, 4 << 20)"), ("files", "os.close(f)")):
        node.program("ng-fetch", f"""#!/usr/bin/python3 -I
import itertools, os, time
for n in itertools.count():
    try:
        f = os.open(str(n), os.O_CREAT | os.O_WRONLY)
        {takes}
    except OSError:
        time.sleep(0.01)
""")
        node.put(what, hashlib.sha256(what.encode()).hexdigest(), [])
        node.set()
        since, short, least = time.monotonic(), 0, 1.0
        while not node.failure(what) and time.monotonic() - since < 20:
            s = os.statvfs(STATE)
            part = min(s.f_bavail / s.f_blocks, s.f_favail / s.f_files)
            short, least = short + (part < 0.05) * 0.005, min(least, part)
            time.sleep(0.005)
        node.drop(what)
        node.set()
        ok.is_so(f"a taken ng-fetch that takes {what} without end is ended: {least:.1%} was left at the least, and under a twentieth for {short:.2f} s", no_room(what) and short < 2, node.failure(what))
        node.until("what it took is not given back", lambda: free() >= before - 1, 20)
    # What an image needs is the word of whoever made it.
    spare = f"{STATE}/images/{busybox_image(node, stop_signal=9)}.erofs"
    for what, need, stays in (("more than there can be", 1 << 60, True), ("what there is without it", (free() - 2 * floor + 2) * MB, False)):
        answer = '{"Failed":{"reason":{"NoRoom":{"of":"Disk","need":%d,"free":0}},"detail":null}}' % need
        node.program("ng-fetch", f'''#!/usr/bin/python3 -I
import os, sys
sys.stdin.buffer.read()
os.write(1, len({answer!r}).to_bytes(4, "big") + {answer!r}.encode())
''')
        node.put(what, hashlib.sha256(what.encode()).hexdigest(), [])
        node.set()
        fault = node.until("no answer of it", lambda: node.failure(what))
        node.drop(what)
        node.set()
        ok.is_so(f"an unused image {'stays' if stays else 'goes'} for one that needs {what}", "NoRoom" in fault["reason"] and os.path.exists(spare) == stays, (fault, os.listdir(STATE + "/images")))
    neighbor.since(ok, "the node's disk")

    neighbor.over = True
    neighbor.thread.join()
    ok.end()


main()

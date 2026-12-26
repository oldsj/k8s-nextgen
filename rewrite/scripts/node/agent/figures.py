"""See ../figures.sh."""
import os, statistics, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import SLICE, STATE, Node, busybox_image, machine, read  # noqa: E402

MANY = 10


def available():
    with open("/proc/sys/vm/drop_caches", "w") as f:
        f.write("3")
    time.sleep(1)
    return int(next(l.split()[1] for l in open("/proc/meminfo") if l.startswith("MemAvailable"))) / 1024


def kib(pid, key, file="status"):
    return int(next(l.split()[1] for l in read(f"/proc/{pid}/{file}").splitlines() if l.startswith(key)))


node = Node(sys.argv[1], os.environ.get("RUNSC"))
print(f"figures: {machine()}")
image = busybox_image(node)
page = ["/bin/sh", "-c", "exec httpd -f -p [::]:8080 -h /www"]

took = []
for n in range(20):
    node.put("page", image, page, ports=[8080])
    t = time.monotonic()
    node.set()
    node.until("it does not answer", lambda: node.ready("page"))
    took.append((time.monotonic() - t) * 1000)
    node.until("the one before stays", lambda: len(node.executions("page")) == 1)
print(f"s2  from the set to a report of ready, one page of busybox with one port, {len(took)} starts, the first alone and the rest beside the one before: "
      f"first {took[0]:.0f} ms, median {statistics.median(took):.0f} ms, longest {max(took):.0f} ms")
node.drop("page")
node.set()
node.until("it does not go", lambda: not node.executions("page"))

# 26 instances, each of which calls four others, and a call that comes and goes. The time is to the
# report that the set is applied, which the agent sends once its rules are in place.
names = [f"idle-{n}" for n in range(26)]
for name in names:
    node.put(name, image, ["/bin/sleep", "1000000"], memory=32 << 20)
for n, name in enumerate(names):
    for other in range(1, 5):
        node.call(name, names[(n + other) % 26], 8080)
node.set()
node.until("not all 26 run", lambda: all(node.ready(n) for n in names), 90)
time.sleep(2)
took = []
for n in range(40):
    if n % 2:
        node.drop("idle-0 calls idle-9")
    else:
        node.call("idle-0", "idle-9", 8080)
    applied, t = node.report["applied"], time.monotonic()
    node.set()
    node.until("it is not applied", lambda: node.report["applied"] != applied)
    took.append((time.monotonic() - t) * 1000)
    time.sleep(0.25)
print(f"s4  a changed call beside 26 instances and 104 calls, from the set to the report that it holds: median {statistics.median(took):.0f} ms, longest {max(took):.0f} ms")
node.items.clear()
node.set()
node.until("they do not go", lambda: not node.report["executions"], 60)

before = available()
for n in range(MANY):
    node.put(f"idle {n}", image, ["/bin/sleep", "1000000"])
node.set()
node.until("not all run", lambda: all(node.ready(f"idle {n}") for n in range(MANY)), 60)
time.sleep(3)
after = available()
ids = [node.ready(f"idle {n}") for n in range(MANY)]
supers = [read(f"{STATE}/x/{i}/begun") for i in ids]
print(f"row\ts4\t{statistics.median(took):.0f}\nrow\tm7\t{(before - after) / MANY:.1f}\nrow\tm6\t{statistics.mean(kib(p, 'VmRSS') for p in supers) / 1024:.2f}")
print(f"m7  {(before - after) / MANY:.1f} MiB of the machine's memory for each of {MANY} idle instances; in its cgroup "
      f"{statistics.mean(int(read(f'{SLICE}/i-{i}/memory.current')) for i in ids) / (1 << 20):.1f} MiB")
print(f"m6  ng-super: {statistics.mean(kib(p, 'VmRSS') for p in supers) / 1024:.2f} MiB resident, "
      f"{statistics.mean(kib(p, 'Pss:', 'smaps_rollup') for p in supers) / 1024:.2f} by share")
print(f"    ng-agent beside {MANY}: {kib(node.agent.pid, 'VmRSS') / 1024:.1f} MiB resident")

# Six at once, as in ADR 0013: with gVisor's files in the machine's memory, and then with none of them
# there. What a cgroup is the first to read of a file is charged to it, for as long as the file is held.
for state in ("warm", "cold"):
    node.items.clear()
    node.set()
    node.until("they do not go", lambda: not node.report["executions"], 60)
    if state == "cold":
        available()
    for n in range(6):
        node.put(f"six {n}", image, ["/bin/sleep", "1000000"])
    node.set()
    node.until("not all six run", lambda: all(node.ready(f"six {n}") for n in range(6)), 60)
    time.sleep(3)
    held = []
    for n in range(6):
        group = f"{SLICE}/i-{node.ready(f'six {n}')}"
        of = dict(line.split() for line in read(f"{group}/memory.stat").splitlines())
        held.append([int(v) / (1 << 20) for v in (read(f"{group}/memory.current"), of["anon"], of["file"], of["kernel"])])
    print(f"m7 {state}, six started at once, MiB in each cgroup (anonymous, files, kernel): "
          + "; ".join("{:.1f} ({:.1f}, {:.1f}, {:.1f})".format(*h) for h in sorted(held, reverse=True)))

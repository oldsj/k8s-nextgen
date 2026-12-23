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

before = available()
for n in range(MANY):
    node.put(f"idle {n}", image, ["/bin/sleep", "1000000"])
node.set()
node.until("not all run", lambda: all(node.ready(f"idle {n}") for n in range(MANY)), 60)
time.sleep(3)
after = available()
ids = [node.ready(f"idle {n}") for n in range(MANY)]
supers = [read(f"{STATE}/x/{i}/begun") for i in ids]
print(f"m7  {(before - after) / MANY:.1f} MiB of the machine's memory for each of {MANY} idle instances; in its cgroup "
      f"{statistics.mean(int(read(f'{SLICE}/i-{i}/memory.current')) for i in ids) / (1 << 20):.1f} MiB")
print(f"m6  ng-super: {statistics.mean(kib(p, 'VmRSS') for p in supers) / 1024:.2f} MiB resident, "
      f"{statistics.mean(kib(p, 'Pss:', 'smaps_rollup') for p in supers) / 1024:.2f} by share")
print(f"    ng-agent beside {MANY}: {kib(node.agent.pid, 'VmRSS') / 1024:.1f} MiB resident")

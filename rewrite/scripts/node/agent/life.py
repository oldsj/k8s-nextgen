"""See ../life.sh."""
import json, os, shutil, subprocess, sys, threading, time, urllib.request

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from node import PROGRAMS, SLICE, STATE, W, Checks, Node, busybox_image, identity, left, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
STUBBORN = "trap '' TERM; echo here; while :; do sleep 1; done"


def page(says):
    return ["/bin/sh", "-c", f"mkdir /tmp/w; echo {says} >/tmp/w/index.html; exec httpd -f -p [::]:8080 -h /tmp/w"]


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: life.sh BIN")
    ok = Checks("LIFE")
    node = Node(sys.argv[1], RUNSC)
    print(f"life: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    image = busybox_image(node)
    by_quit = busybox_image(node, stop_signal=3)

    def start(name, script, of=image, **more):
        node.put(name, of, script if isinstance(script, list) else ["/bin/sh", "-c", script], **more)
        node.set()
        return node.until(f"{name} does not start", lambda: node.ready(name))

    def end_of(execution, seconds=20):
        return node.until(f"no end of {execution}", lambda: next((e for e in node.ends if e["id"] == execution), None), seconds)

    def gone(name, seconds=20):
        """Takes it out of the set. Its end, and how long that took."""
        execution, t = node.ready(name), time.monotonic()
        node.drop(name)
        node.set()
        return end_of(execution, seconds), time.monotonic() - t

    print("1. stop")
    for name, of, signal in (("polite", image, "TERM"), ("by the image", by_quit, "QUIT")):
        start(name, f"trap 'echo asked; exit 7' {signal}; echo here; while :; do sleep 0.1; done", of, stop_grace_ms=60000)
        node.until("nothing is printed", lambda: node.output(node.ready(name))[1])
        end, took = gone(name)
        ok.is_so(f"{name}: SIG{signal} is sent, and its own end is told ({took:.1f} s)", end["exit"] == {"Code": 7} and bytes.fromhex(end["last_output"]).endswith(b"asked\n") and took < 5, end)
    start("stubborn", STUBBORN, stop_grace_ms=2000)
    end, took = gone("stubborn")
    # gVisor's kernel ends the application, and then itself with 128 and the signal, as a shell would.
    ok.is_so(f"one that does not listen is ended after its 2 s ({took:.1f} s)", end["exit"] == {"Code": 137} and 2 <= took < 4, (end["exit"], took))
    first = start("changed", STUBBORN, stop_grace_ms=600_000)
    node.items["changed"]["Instance"]["stop_grace_ms"] = 1000
    node.set()
    time.sleep(0.5)
    ok.equal("a changed grace starts nothing", node.ready("changed"), first)
    end, took = gone("changed")
    ok.is_so(f"a grace changed while it ran is the one that holds ({took:.1f} s)", 1 <= took < 3, took)
    first = start("being stopped", STUBBORN, stop_grace_ms=600_000)
    node.put("being stopped", image, ["/bin/sh", "-c", "exec sleep 1000000"], stop_grace_ms=600_000)
    node.set()
    node.until("it is not being stopped", lambda: node.executions("being stopped", "Stopping"))
    time.sleep(1)
    waits = not [e for e in node.ends if e["id"] == first]
    node.items["being stopped"]["Instance"]["stop_grace_ms"] = 100
    node.set()
    end_of(first, 3)
    ok.is_so("one changed while it is being stopped holds at once", waits)
    node.until("the next does not start", lambda: node.ready("being stopped"))
    node.drop("being stopped")

    print("2. a new generation")
    start("page", page("one"), ports=[8080])
    got, over = [], threading.Event()

    def ask():
        while not over.is_set():
            t = time.monotonic()
            try:
                with urllib.request.urlopen(f"http://[{node.address('page')}]:8080/", timeout=2) as r:
                    got.append(r.read().decode())
            except OSError as e:
                got.append(f"{e!r} after {(time.monotonic() - t) * 1000:.0f} ms")
            time.sleep(0.005)

    asker = threading.Thread(target=ask)
    asker.start()
    start("page", page("two"), ports=[8080])
    node.until("the new one does not answer", lambda: node.get("page") == "two\n")
    asked = len(got)
    second = node.ready("page")
    node.put("page", image, ["/bin/sh", "-c", "echo mute; exec sleep 1000000"], ports=[8080])
    node.set()
    third = node.until("the third does not run", lambda: [e for e in node.executions("page", "Running") if e["generation"] == 3])[0]["id"]
    time.sleep(1.5)
    ok.is_so("one that never answers takes nothing from the one before", [e["id"] for e in node.executions("page", "Running")] == [second, third], node.executions("page"))
    node.put("page", "00" * 32, page("nowhere"), ports=[8080])
    node.set()
    fault = node.until("a missing image is no failure", lambda: node.failure("page"))
    ok.is_so("nor does one whose image cannot be had", node.executions("page", "Running")[0]["id"] == second and "Image" in str(fault["reason"]), fault)
    start("page", page("five"), ports=[8080])
    node.until("the fifth does not answer", lambda: node.get("page") == "five\n")
    over.set()
    asker.join()
    # The connection that is open when the address moves is cut: its packets come to the new one,
    # which knows nothing of it.
    cut = [x for x in got if "Error" in x]
    order = [x for x in got if x not in cut]
    order = [x for n, x in enumerate(order) if n == 0 or order[n - 1] != x]
    ok.equal(f"{len(got)} requests, {asked} of them over the first change: the answers", order, ["one\n", "two\n", "five\n"])
    ok.is_so(f"at most one was cut at each of the two changes, and at once ({cut})", len(cut) <= 2 and all("ConnectionReset" in c for c in cut), cut)
    node.until("the ones before stay", lambda: len(node.executions("page")) == 1)

    print("3. output")
    ids = []
    for n in range(5):
        ids.append(start("writer", f"echo first {n}; echo second {n}; exec sleep 1000000"))
        node.until("nothing is printed", lambda: node.output(ids[-1])[1])
    text = b"first 4\nsecond 4\n"
    ok.equal("while it runs, from a position", node.output(ids[4], {"Byte": 8}), (8, text[8:], False))
    ok.equal("the last bytes", node.output(ids[4], "End", 5), (len(text) - 5, text[-5:], False))
    ok.equal("past the end: none yet", node.output(ids[4], {"Byte": len(text)}), (len(text), b"", False))
    node.until("the ones before stay", lambda: len(node.executions("writer")) == 1)
    for n, id_ in enumerate(ids[:4]):
        want = (0, f"first {n}\nsecond {n}\n".encode(), True) if n > 0 else (0, b"", True)
        ok.equal(f"generation {n + 1}, which has ended" + (", and is older than the last three" if n == 0 else ""), node.output(id_, {"Byte": 0}), want)
    node.drop("writer")
    node.set()
    node.until("its output stays with no instance", lambda: identity("writer") not in os.listdir(STATE + "/o"))
    ok.is_so("goes with its instance", True)

    print("4. cut off")
    node.items["secret"] = {"SecretVersion": {"secret": identity("secret"), "version": 1, "fields": [{"name": "word", "value": b"open sesame".hex()}]}}
    reads = {"secrets": [{"secret": identity("secret"), "version": 1, "field": "word", "to": {"File": {"path": "/run/word", "mode": 0o400, "owner": None}}}],
             "files": [node.file("/etc/app.conf", b"declared\n")]}
    service = start("service", "cat /etc/app.conf /run/word; exec sleep 1000000", **reads)
    done = start("done", "sleep 3; exit 0", lifecycle="Job")
    failing = start("failing", "sleep 3; exit 1", lifecycle="Job")
    crashing = start("crashing", "sleep 3; exit 1")
    node.until("no page", lambda: node.get("page") == "five\n")
    before = len(node.ends)
    cut = time.monotonic()
    node.sessions(False)
    time.sleep(1)
    with open(f"{SLICE}/i-{service}/cgroup.kill", "w") as f:
        f.write("1")
    time.sleep(3)
    node.kill_agent()
    node.start_agent()
    started = {}
    late = None
    while time.monotonic() - cut < 75:
        for name in ("service", "done", "failing", "crashing"):
            for id_ in os.listdir(STATE + "/x"):
                if identity(name) in open(f"{STATE}/x/{id_}/record").read() if os.path.exists(f"{STATE}/x/{id_}/begun") else False:
                    started.setdefault(name, {}).setdefault(id_, time.monotonic() - cut)
        time.sleep(0.05)
    times = {n: [round(t, 1) for i, t in s.items() if i not in (service, done, failing, crashing)] for n, s in started.items()}
    print(f"        started again, in seconds since the cut; the agent was killed at 4: {times}")
    ok.is_so("a service that ended runs again, once, and not before 30 s", len(times["service"]) == 1 and 30 < times["service"][0] < 40, times)
    ok.equal("a job that ended with 0 does not", times["done"], [])
    ok.is_so("a job that failed does", len(times["failing"]) >= 1, times)
    gaps = [round(b - a - 3) for a, b in zip(times["crashing"], times["crashing"][1:])]
    ok.is_so(f"one that keeps ending is started after waits that double ({gaps})", gaps[:2] in ([10, 20], [10], [10, 21], [11, 20], [11, 21]), gaps)
    ok.equal("the page never stopped", node.get("page"), "five\n")
    node.sessions(True)
    reports = node.reports
    node.until("no session after", lambda: node.reports > reports, 40)
    again = node.until("the service does not run", lambda: node.ready("service"))
    ok.is_so("at the same generation, as another execution", again != service)
    ok.equal("with its secret and its declared file", node.output(again, {"Byte": 0})[1], b"declared\nopen sesame")
    told = node.until("not every end is told", lambda: (lambda n: n if len(n) >= 4 + len(times["failing"]) + len(times["crashing"]) - 2 else None)(node.ends[before:]), 20)
    ok.is_so(f"{len(told)} ends are told, each once", len({e["id"] for e in told}) == len(told) and {service, done, failing, crashing} <= {e["id"] for e in told}, [(e["id"], e["exit"]) for e in told])

    print("5. killed at a bad moment")
    # Each tool that changes the machine waits a little, and says when it begins and when it has ended.
    slow, calls = W + "/slow", W + "/calls"
    os.mkdir(slow)
    tools = ("ip", "nft", "mount", "mkfs.ext4")
    for tool in tools:
        with open(f"{slow}/{tool}", "w") as f:
            # Its parent is `timeout`, and that one's the agent.
            f.write(f'#!/bin/sh\nof=$(cut -d" " -f4 /proc/$PPID/stat)\necho "$of in {tool}" >>{calls}\nsleep 0.2\n{shutil.which(tool)} "$@"\ns=$?\necho "$of out {tool}" >>{calls}\nexit $s\n')
        os.chmod(f"{slow}/{tool}", 0o755)
    open(calls, "w").close()
    node.drop("service", "done", "failing", "crashing", "secret")
    node.set()
    node.until("something else stays", lambda: len(node.report["executions"]) == 1)
    node.kill_agent()
    node.start_agent(slow)

    def killed_in(tool):
        """Kills the agent while this tool runs that it started from now on."""
        seen, agent = len(read(calls).splitlines()), node.agent.pid
        node.set()
        def runs():
            new = read(calls).splitlines()[seen:]
            return new.count(f"{agent} in {tool}") > new.count(f"{agent} out {tool}")
        node.until(f"{tool} is not run", runs)
        node.kill_agent()

    for n, tool in enumerate(tools + ("ip", "mount")):
        node.put("page", image, page(f"after {n}"), ports=[8080])
        killed_in(tool)
        node.start_agent(slow)
        node.until(f"the page does not answer after a kill in {tool}", lambda: node.get("page") == f"after {n}\n", 60)
    node.until("the ones before stay", lambda: len(node.executions("page")) == 1)
    # The rules go with the last instance, and may not go once there is one again.
    node.drop("page")
    killed_in("nft")
    node.put("page", image, page("the last"), ports=[8080])
    node.set()
    node.start_agent(slow)
    node.until("the page does not answer after a kill while the rules went", lambda: node.get("page") == "the last\n", 60)
    time.sleep(0.5)
    ok.is_so("the node's rules are there", "nextgen" in run("nft", "list", "tables").stdout)
    open_, crossed, count = {}, [], 0
    for line in read(calls).splitlines():
        agent, what, tool = line.split()
        if what == "in":
            count += 1
            open_[agent] = open_.get(agent, 0) + 1
            crossed += [line for other, n in open_.items() if other != agent and n]
        else:
            open_[agent] -= 1
    ok.equal(f"of {count} tools of 8 agents, those that ran beside one of an agent before", crossed, [])
    node.kill_agent()
    node.start_agent()

    lost = []
    for wait in (0, 5, 10, 20, 30, 40, 60, 80):
        before = set(os.listdir(STATE + "/x"))
        node.put("short-lived", image, ["/bin/sh", "-c", "exec sleep 1000000"])
        node.set()
        new = lambda: [x for x in set(os.listdir(STATE + "/x")) - before if "." not in x and read(f"{STATE}/x/{x}/begun")]
        end = time.monotonic() + 10
        while not new() and time.monotonic() < end:
            pass
        lost += new()
        time.sleep(wait / 1000)
        os.kill(int(read(f"{STATE}/x/{lost[-1]}/begun")), 9)
        # Before the application began, it is a start that failed, and another follows.
        exit_ = node.until("neither an end nor a failure", lambda: next((e["exit"] for e in node.ends if e["id"] == lost[-1]), None)
                           or not os.path.exists(f"{STATE}/x/{lost[-1]}") and "never started")
        time.sleep(0.3)
        stays = [p for p in os.listdir("/proc") if p.isdigit() and lost[-1] in read(f"/proc/{p}/cmdline") + read(f"/proc/{p}/cgroup")]
        ok.is_so(f"a supervisor killed {wait} ms into a start: {exit_}, and nothing of it runs", exit_ in ("Lost", "never started") and not stays, (exit_, stays))
    node.drop("short-lived")

    deaf = start("deaf", "exec sleep 1000000")
    for p in node.processes(deaf):
        os.kill(p, 19)
    end, took = gone("deaf", 30)
    ok.is_so(f"a gVisor that does not answer is ended all the same ({took:.1f} s)", took < 15, end["exit"])

    print("6. what cannot be given back")
    # A folder held open here keeps an execution's filesystem mounted. A process that the kernel cannot end
    # yet does the same.
    hold = lambda e: node.held.append(os.open(f"{STATE}/x/{e}/f", os.O_RDONLY | os.O_DIRECTORY))
    record = lambda e: read(f"{STATE}/x/{e}/record")
    slot = lambda e: json.loads(record(e))["slot"]
    of = lambda name: sorted(e for e in os.listdir(STATE + "/x") if identity(name) in record(e))
    ended = start("ended", "exec sleep 1000000")
    hold(ended)
    with open(f"{SLICE}/i-{ended}/cgroup.kill", "w") as f:
        f.write("1")
    runsc = read(PROGRAMS + "/runsc")
    node.program("runsc", f'''#!/bin/sh
case " $* " in *" run --detach "*)
    echo here >{W}/asked
    while [ ! -e {W}/held ]; do sleep 0.05; done
    exit 1;;
esac
exec {RUNSC} "$@"
''')
    node.put("failed", image, ["/bin/sh", "-c", "exec sleep 1000000"])
    node.set()
    node.until("no start is tried", lambda: read(W + "/asked"))
    failed, = of("failed")
    hold(failed)
    open(W + "/held", "w").close()
    node.until("a start that fails is no failure", lambda: node.failure("failed"))
    node.program("runsc", runsc)
    after = start("after", "exec sleep 1000000")
    ok.is_so("another instance starts, with a range that neither of the two had", slot(after) not in (slot(ended), slot(failed)), [slot(e) for e in (ended, failed, after)])

    def next_agent():
        node.kill_agent()
        reports = node.reports
        node.start_agent()
        node.until("the next agent does not report", lambda: node.reports > reports, 30)

    os.mkdir(STATE + "/x/stray")
    next_agent()
    time.sleep(4)
    ok.is_so("the next agent goes on with the rest", node.get("page") == "the last\n" and node.ready("after") == after, node.report["executions"])
    ok.equal("nothing runs beside the two", (of("ended"), of("failed")), ([ended], [failed]))
    ok.is_so("and it says which", failed in read(W + "/agent.log") and node.executions("ended") and node.executions("failed"), node.report["executions"])
    with open(f"{STATE}/x/{failed}/record", "w") as f:
        f.write("{}")
    next_agent()
    node.put("late", image, ["/bin/sh", "-c", "exec sleep 1000000"])
    node.set()
    fault = node.until("one starts beside an execution that may be its own", lambda: node.failure("late"))
    ok.is_so("while one can be neither read nor removed, nothing new starts, and it says why", failed in str(fault["detail"]) and not of("late") and not of("failed"), fault)
    ok.equal("what runs goes on", node.get("page"), "the last\n")
    node.let_go()
    end_of(ended, 90)
    for name in ("failed", "late"):
        node.until(f"{name} does not start once that is over", lambda: node.ready(name), 90)
    ok.is_so("once all is given back, the end is told and the others start", not os.path.exists(f"{STATE}/x/{failed}") and "stray" in read(W + "/agent.log"))
    os.rmdir(STATE + "/x/stray")

    # A tool of an agent before that does not end.
    node.kill_agent()
    holder = subprocess.Popen(["flock", STATE + "/lock", "sleep", "600"])
    node.held.append(holder)
    time.sleep(0.2)
    since = len(read(W + "/agent.log"))
    node.start_agent()
    node.until("an agent that waits does not say for what", lambda: f"sleep ({''.join(read(f'/proc/{holder.pid}/task/{holder.pid}/children').split())})" in read(W + "/agent.log")[since:], 10)
    ok.is_so("an agent that waits for a tool of the one before names it", True)
    node.let_go()
    reports = node.reports
    node.until("no session after it", lambda: node.reports > reports, 30)

    print("7. what is left")
    node.items.clear()
    node.set()
    node.until("something is left", lambda: not left(), 40)
    ok.equal("on the machine", left(), [])
    ok.equal("processes that the agent started and that have ended, or not", run("ps", "-o", "stat=,comm=", "--ppid", node.agent.pid).stdout.split("\n")[:-1], [])
    ok.end()


main()

"""See ../secrets.sh."""
import glob, json, os, re, secrets, statistics, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/../images"]
import layers, registry  # noqa: E402
from node import MB, PRIVATE, SLICE, STATE, W, Checks, Node, busybox_image, identity, machine, read, run  # noqa: E402
from private import NAME, Private, holds  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
KIB = 1 << 10
EVERYONE = 0o444
# So many that declare the least are started together.
AT_ONCE = 23


def used(execution=None):
    """The bytes that are taken of the memory for secrets, by one execution or by all."""
    if execution is None:
        s = os.statvfs(PRIVATE)
        return (s.f_blocks - s.f_bfree) * s.f_frsize
    return sum(int(run("du", "-s", "-B1", d).stdout.split()[0]) for d in glob.glob(f"{PRIVATE}/*/{execution}"))


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: secrets.sh BIN")
    ok = Checks("SECRETS")
    node = Node(sys.argv[1], RUNSC)
    print(f"secrets: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    image = busybox_image(node)
    log = lambda: read(W + "/agent.log")

    def secret(name, version, **fields):
        node.items[f"secret {name} {version}"] = {"SecretVersion": {"secret": identity(name), "version": version,
                                                                    "fields": [{"name": k, "value": v.encode().hex()} for k, v in fields.items()]}}

    def file(name, path, field=None, version=1, mode=EVERYONE):
        return {"secret": identity(name), "version": version, "field": field, "to": {"File": {"path": "/run/secrets/" + path, "mode": mode, "owner": None}}}

    def variable(name, called, field, version=1):
        return {"secret": identity(name), "version": version, "field": field, "to": {"Variable": called}}

    def start(name, script, seconds=60, **more):
        node.put(name, image, ["/bin/sh", "-c", script], **more)
        node.set()
        return node.until(f"{name} does not start: {node.failure(name)}", lambda: node.ready(name), seconds)

    def says(execution):
        return node.until("it says nothing", lambda: node.output(execution, {"Byte": 0})[1], 10).decode().strip()

    def fails(name, seconds=30):
        return node.until(f"{name} does not fail", lambda: node.failure(name), seconds)

    print("1. the largest that admission allows")
    # As ng-admission counts: each file, each folder and each copy in whole pages, a copy twice its
    # bytes, a variable three times; 1 MiB in all. A command and an environment of 256 KiB beside them.
    env = [{"name": f"E{i}", "value": "e" * (60 * KIB)} for i in range(4)]
    # The 64 folders are as many mounts as volumes may be.
    beside = {"env": env, "scratch": [f"/scratch/{i}" for i in range(64)], "files": [node.file(f"/files/{i}", b"declared") for i in range(64)]}
    secret("small", 1, **{f"f{i}": "x" for i in range(64)})
    secret("large", 1, a="a" * (64 * KIB))
    many = [file("small", f"{n}/{i}", f"f{i % 64}") for n in range(2) for i in range(125)]
    variables = [variable("large", f"V{i}", "a") for i in range(3)] + [variable("large", "V3", "a")] + [file("small", str(i), f"f{i}") for i in range(28)]
    forms = {
        "the most files": (dict(secrets=many), "find /run/secrets -type f | wc -l", "250"),
        "the most variables": (dict(secrets=variables), "echo ${#V0} ${#V1} ${#V2} ${#V3}", " ".join(["65536"] * 4)),
        "the longest command, in one argument": (dict(secrets=many, env=[], command="c" * (250 * KIB)), "echo ${#1}", str(250 * KIB)),
    }
    largest = 0
    for name, (more, script, want) in forms.items():
        began = time.monotonic()
        given = {**beside, **more}
        words = [given.pop("command")] if "command" in given else []
        node.put(name, image, ["/bin/sh", "-c", script + "; exec sleep 1000000", "sh", *words], **given)
        node.set()
        one = node.until(f"{name} does not start: {node.failure(name)}", lambda: node.ready(name) or node.failure(name), 60)
        if not isinstance(one, str):
            ok.is_so(f"{name} starts", False, one)
            continue
        ok.equal(f"{name}, started in {time.monotonic() - began:.1f} s", says(one), want)
        largest = max(largest, used(one))
        print(f"        {used(one) // KIB} KiB of the memory for secrets")
    ok.is_so(f"an execution takes at most 2 MiB of it ({largest // KIB} KiB)", 0 < largest <= 2 * MB, largest)

    print("2. as many as the node takes")
    s = os.statvfs(PRIVATE)
    size = s.f_blocks * s.f_frsize
    total = int(re.search(r"MemTotal:\s+(\d+)", read("/proc/meminfo"))[1]) * KIB
    offered = total - 640 * MB
    ok.is_so(f"the memory for secrets is {size // MB} MiB of the {offered // MB} that the node offers", size >= max(256 * MB, offered // 16) - 4096, size)
    # The least that is declared, 32 MiB, is charged 104.
    fits = offered // (104 * MB)
    ok.is_so(f"{fits} instances, twice each while they are replaced, take {fits * 4} MiB at most", fits * 4 * MB <= size, size)
    count = min(int(os.environ.get("MOST", fits)), fits) - 1
    full = lambda name: {"env": env, "secrets": [variable(name, f"V{n}", "a") for n in range(4)] + [file("small", str(n), f"f{n}") for n in range(28)]}
    # Each with a secret of its own, as another tenant's has.
    own = [f"own {i}" for i in range(max(count, AT_ONCE))]
    for i, name in enumerate(own):
        secret(name, 1, a=f"{i:04}" * (16 * KIB))

    def least(count, what, more):
        """So many that declare 32 MiB, started together: all run after 30 s, and none ended. What
        gVisor takes beside them depends on the kernel, and on what starts at the same time."""
        names = [f"{what} {i} of {count}" for i in range(count)]
        for i, name in enumerate(names):
            node.put(name, image, ["/bin/sh", "-c", "exec sleep 1000000"], memory=32 * MB, root_bytes=16 * MB, **more(i))
        node.set()
        time.sleep(30)
        run_now = [e["phase"]["Running"]["memory"]["peak"] for name in names if (one := node.ready(name)) for e in node.executions(name, "Running") if e["id"] == one]
        ends = [e for name in names for e in node.ends_of(name)]
        peaks = lambda of: f"{max(of) / MB:.1f} MiB at most, {statistics.median(of) / MB:.1f} the median" if of else "none"
        ok.is_so(f"{count} at once that declare 32 MiB, {what}: all run and none ends (their peaks: {peaks(run_now)})", len(run_now) == count and not ends,
                 f"{len(run_now)} run; {len(ends)} ends, {sum(e['out_of_memory'] for e in ends)} out of memory (their peaks: {peaks([e['memory_peak'] for e in ends])})")
        node.drop(*names)
        node.set()
        node.until("they do not go", lambda: not any(node.executions(name) for name in names), 60)
    node.drop(*forms)
    for n in 1, AT_ONCE:
        least(n, "plain", lambda _: {})
        least(n, "full", lambda i: full(own[i]))
    for i in range(count):
        node.put(f"full {i}", image, ["/bin/sh", "-c", "exec sleep 1000000"], memory=32 * MB, root_bytes=16 * MB, **full(own[i]))
    node.set()
    node.until("they do not all start", lambda: all(node.ready(f"full {i}") for i in range(count)), 60 + 10 * count)
    print(f"        {count} at their limits take {used() // MB} MiB of it")
    secret("other", 1, word="another tenant's")
    ok.equal("another tenant's small one starts and reads its own", says(start("other", "cat /run/secrets/word; exec sleep 1000000", secrets=[file("other", "word", "word")])), "another tenant's")
    node.drop(*[f"full {i}" for i in range(count)], *[f"secret {name} 1" for name in own], "secret small 1", "secret large 1")
    node.set()
    node.until("they do not go", lambda: not any(node.executions(f"full {i}") for i in range(count)), 60)

    print("3. a new version")
    old, new = "ng-" + secrets.token_hex(12), "ng-" + secrets.token_hex(12)
    reads = lambda n: dict(secrets=[file("db", "db", None, n), variable("db", "PASSWORD", "password", n)])
    # In one write: what it says is read as soon as there is some of it.
    show = 'echo "$(cat /run/secrets/db/password) $PASSWORD"; exec sleep 1000000'
    secret("db", 1, password=old, user="someone")
    ok.equal("the first is read, as a file and as a variable", says(start("page", show, **reads(1))), f"{old} {old}")
    ok.is_so("and is in the memory for secrets", len(holds(old)) >= 2, holds(old))
    node.drop("secret db 1")
    secret("db", 2, password=new, user="someone")
    ok.equal("the second is read", says(start("page", show, **reads(2))), f"{new} {new}")
    node.until("the old value stays", lambda: not holds(old), 30)
    ok.is_so("the first is nowhere in it any more", not holds(old), holds(old))

    print("4. a value that is not here")
    node.put("waits", image, ["/bin/sh", "-c", "cat /run/secrets/x; exec sleep 1000000"], secrets=[file("late", "x", "x", 3)])
    page = node.ready("page")
    node.set()
    ok.equal("its instance says which", fails("waits")["reason"], {"SecretMissing": {"secret": identity("late"), "version": 3}})
    secret("late", 3, x="late")
    node.set()
    ok.equal("and starts once it is sent", says(node.until("it does not start", lambda: node.ready("waits"))), "late")
    # What reads a version that is sent no more goes on.
    node.drop("secret db 2")
    node.set()
    node.until("the copy stays", lambda: not glob.glob(f"{PRIVATE}/v/{identity('db')}.*"))
    ok.equal("what runs goes on when its value is sent no more", node.ready("page"), page)
    secret("db", 2, password=new, user="someone")
    node.set()

    print("5. that memory full")
    with open(PRIVATE + "/filler", "wb", buffering=0) as f:
        for size in MB, 4 * KIB:
            try:
                while f.write(bytes(size)):
                    pass
            except OSError:
                continue
    secret("more", 1, x="m" * 9000)
    node.put("cannot", image, ["/bin/sh", "-c", "wc -c </run/secrets/x; exec sleep 1000000"], secrets=[file("more", "x", "x")])
    node.set()
    why = fails("cannot")
    ok.is_so(f"what cannot start says so: {why['detail']}", why["reason"] == "Internal" or "Internal" in why["reason"], why)
    ok.equal("what runs goes on", node.ready("page"), page)
    ok.is_so("the agent says that its copy is not whole", "copy in memory of this node's secrets is not whole" in log())
    os.remove(PRIVATE + "/filler")
    ok.equal("with room it starts", says(node.until("it does not start", lambda: node.ready("cannot"), 60)), "9000")
    node.until("the copy is not made up for", lambda: glob.glob(f"{PRIVATE}/v/{identity('more')}.1"))
    node.kill_agent()
    node.sessions(False)
    supervised = node.processes(node.ready("cannot"))
    node.start_agent()
    before = len(re.findall("started in", log()))
    for p in supervised:
        try:
            os.kill(p, 9)
        except ProcessLookupError:
            pass
    node.until("it is not started again with no session", lambda: len(re.findall("started in", log())) > before, 60)
    ok.is_so("an agent with no control plane starts it again from that copy", True)
    node.sessions(True)
    node.until("no session", lambda: node.ready("cannot"), 60)
    node.drop("waits", "cannot", "page", "other", *[n for n in node.items if n.startswith("secret ")])
    node.set()

    print("6. a private image")
    beside = Private()
    made = beside.image()
    layer = layers.sha(made.blobs[0])
    gate = threading.Event()

    def held_up(h, body):
        gate.wait(60)
        registry.Registry.send(h, 200, body)
    how = beside.registry.how
    how["team/app"] = registry.How(auth="Basic", lies={layer: held_up})
    how[""] = registry.How(auth="Basic")
    how["open/app"] = registry.How()
    login = lambda name, version=1: {"user": "tester", "secret": identity(name), "version": version, "field": "password"}

    def wants(name, repository="team/app", **more):
        node.put(name, {"Oci": {"repository": f"{NAME}/{repository}", "at": {"Digest": made.digest}}}, ["/bin/sh", "-c", "cat /private; exec sleep 1000000"], **more)

    secret("team", 1, password=registry.PASSWORD)
    secret("guess", 1, password="wrong horse")
    wants("a", login=login("team"))
    node.set()
    node.until("the layer is not asked for", lambda: "blobs" in [p.split("/")[-2] for _, p, _ in beside.registry.log if layer in p], 60)
    wants("b")
    wants("c", login=login("guess"))
    node.set()
    coming = [fails(n) for n in ("b", "c")]
    ok.equal("while it is on its way, one with no login and one with a wrong one are refused", [f["reason"] for f in coming], ["ImageAuth"] * 2)
    ok.equal("and its own still waits", node.failure("a"), None)
    gate.set()
    one = node.until("it does not start", lambda: node.ready("a"), 60)
    ok.equal("who may pull it runs it", says(one), "for some")
    beside.asked()
    node.drop("b", "c")
    node.set()
    node.until("they do not go", lambda: not node.executions("b") + node.executions("c"))
    wants("b")
    wants("c", login=login("guess"))
    node.set()
    here = [fails(n) for n in ("b", "c")]
    ok.equal("when it is here they are refused in the same words", here, coming)
    ok.is_so("and are given no layer", {kind for kind, _ in beside.asked()} == {"manifests"})
    print(f"        {coming[0]['detail']}")
    values = [registry.PASSWORD, "wrong horse"]
    found = run("grep", "-rlF", *[a for v in values for a in ("-e", v, "-e", v.encode().hex())], STATE, W + "/agent.log", node.arguments).stdout.split()
    ok.equal("where on the node's disk a password is", found, [])
    node.drop("b", "c")
    # Another repository of the same registry that gives the image to anyone: its right is its own.
    wants("anyone", "open/app")
    node.set()
    ok.equal("a repository that asks for no login shows its own right", says(node.until("it does not start", lambda: node.ready("anyone"), 60)), "for some")
    ok.equal("with one document asked for", beside.asked(), [("manifests", "")])
    shown = [int(n) for n in re.findall(r"bytes, shown in (\d+) ms", log())]

    beside.stop()
    began = []
    for _ in range(5):
        generation = node.items["a"]["Instance"]["generation"]
        wants("a", login=login("team"))
        node.set()
        at = time.monotonic()
        node.until("it does not start with the registry away", lambda: node.ready("a"), 60)
        began.append(time.monotonic() - at)
        assert node.items["a"]["Instance"]["generation"] == generation + 1
    ok.is_so(f"who has shown the right starts it with the registry away ({statistics.median(began) * 1000:.0f} ms)", True)
    node.kill_agent()
    node.start_agent()
    wants("a", login=login("team"))
    node.set()
    node.until("it does not start with the registry away after the agent's own start", lambda: node.ready("a"), 60)
    ok.is_so("and so does an agent that starts", True)
    wants("late", "open/other")
    node.set()
    ok.equal("who has not shown it waits for the registry", fails("late", 60)["reason"], "ImageUnreachable")
    node.drop("late")

    running = node.ready("a")
    beside.start()
    registry.PASSWORD = "another staple"
    node.drop("secret team 1")
    secret("team", 2, password=registry.PASSWORD)
    node.items["a"]["Instance"]["login"] = login("team", 2)
    node.set()
    rights = f"{STATE}/images/{made.digest}.rights"
    node.until("the right by the old password stays", lambda: '"version":1' not in read(rights))
    time.sleep(1)
    ok.equal("a new password restarts nothing", node.ready("a"), running)
    ok.equal("and asks for nothing", beside.asked(), [])
    wants("a", login=login("team", 2))
    node.set()
    node.until("it does not start by the new password", lambda: node.ready("a"), 60)
    # The first is what the registry answers by saying which login it wants.
    ok.equal("the next start shows the right again, with one document", beside.asked(), [("manifests", ""), ("manifests", "with a login")])
    shown += [int(n) for n in re.findall(r"bytes, shown in (\d+) ms", log())][len(shown):]
    print(f"        a right shown in {sorted(shown)} ms")

    print("7. a private image by its tag")
    node.drop("a", "b", "c", "anyone")
    node.set()
    node.until("they do not go", lambda: not any(node.executions(n) for n in ("a", "b", "c", "anyone")))
    index = beside.registry.put(layers.index(made.manifest, arch={"aarch64": "arm64", "x86_64": "amd64"}[os.uname().machine]))
    moved = beside.image(b"for some, later\n")
    beside.registry.tags = {("team/app", "1"): index, ("team/app", "2"): made.digest}
    beside.asked()

    def by_tag(name, tag="1", version=2, who="team"):
        """A new generation, with a new login or the same."""
        node.put(name, {"Oci": {"repository": f"{NAME}/team/app", "at": {"Tag": tag}}}, ["/bin/sh", "-c", "cat /private; exec sleep 1000000"], login=login(who, version))
        node.set()

    def starts(name):
        return says(node.until(f"{name} does not start: {node.failure(name)}", lambda: node.ready(name), 60))

    def kinds():
        return sorted({kind for kind, _ in beside.asked()})
    at = f"{STATE}/images/{made.digest}.erofs"
    file_was = os.stat(at).st_ino
    by_tag("tagged")
    ok.equal("a tag of an index comes to the image that is here", (starts("tagged"), kinds(), os.stat(at).st_ino), ("for some", ["manifests"], file_was))
    by_tag("tagged")
    ok.equal("so does its second generation, and no layer is asked for", (starts("tagged"), kinds()), ("for some", ["manifests"]))
    by_tag("two", "2")
    ok.equal("and another tag, of the manifest itself", (starts("two"), kinds()), ("for some", ["manifests"]))
    beside.registry.tags["team/app", "2"] = moved.digest
    by_tag("two", "2")
    ok.equal("a tag that moved brings the new image", (starts("two"), kinds()), ("for some, later", ["blobs", "manifests"]))

    beside.stop()
    # What an agent knows after its start is what is on the disk.
    node.kill_agent()
    node.start_agent()
    for name, tag, want in ("tagged", "1", "for some"), ("two", "2", "for some, later"):
        by_tag(name, tag)
        ok.equal(f"with the registry away, tag {tag} starts with what it gave last", starts(name), want)
    ok.is_so("and the log says so, with the digest", re.search(f"was not reached.* starts as {moved.digest}", log()))
    by_tag("guessed", who="guess", version=1)
    ok.equal("a login it was not given to does not start", fails("guessed", 60)["reason"], "ImageUnreachable")
    by_tag("third", "3")
    ok.equal("nor does a tag that was never asked for", fails("third", 60)["reason"], "ImageUnreachable")
    node.drop("guessed", "third")
    beside.start()
    for status in 429, 503:
        beside.registry.how["team/app"] = registry.How(auth="Basic", status=status)
        by_tag("tagged")
        ok.equal(f"with the answer {status} it starts", starts("tagged"), "for some")
    password, registry.PASSWORD = registry.PASSWORD, "a third staple"
    for what, how, reason in ("refuses the login now", registry.How(auth="Basic"), "ImageAuth"), ("answers 404", registry.How(status=404), "ImageNotFound"):
        beside.registry.how["team/app"] = how
        by_tag("tagged")
        ok.equal(f"with a registry that {what} it does not", (fails("tagged")["reason"], node.ready("tagged")), (reason, None))
        node.drop("tagged")
        node.set()
        node.until("it does not go", lambda: not node.executions("tagged"))
    registry.PASSWORD = password
    node.drop("two")
    node.set()

    # A fetcher that was taken over says that the registry gave it.
    for what, leaves in ("with nothing", ":"), ("with another document", f"echo '{{}}' >{made.digest}"), ("with a link to the image's own words", f"ln -s {STATE}/images/{made.digest}.json {made.digest}"):
        answer = json.dumps({"Shown": {"document": made.digest}}, separators=(",", ":"))
        node.program("ng-fetch", f"#!/bin/sh\ncat >/dev/null\n{leaves}\nprintf '\\000\\000\\000\\{len(answer):03o}%s' '{answer}'\n")
        wants("liar", "open/liar")
        node.set()
        why = fails("liar")
        ok.is_so(f"a fetcher that says so {what} is not believed", "Internal" in str(why["reason"]) and not node.ready("liar") and "open/liar" not in read(rights), why)
        node.drop("liar")
        node.set()
        node.until("it does not go", lambda: not node.executions("liar"))
    ok.end()


main()

"""See ../secrets.sh."""
import atexit, glob, json, os, re, secrets, statistics, subprocess, sys, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/../images"]
import layers, registry  # noqa: E402
from node import MB, PRIVATE, SLICE, STATE, W, Checks, Node, busybox_image, identity, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
AWAY, HOME, BESIDE = "registry-of-ng", "192.0.2.10", "192.0.2.1"
NAME = "registry.test:25443"
KIB = 1 << 10
EVERYONE = 0o444


class Private:
    """The registry, on a machine of its own beside the node, with a name and a certificate."""

    def __init__(self):
        atexit.register(self.clean)
        self.at = W + "/tls"
        os.mkdir(self.at)
        ip = lambda *a: subprocess.run(["ip", *a], check=True)
        ip("netns", "add", AWAY)
        ip("link", "add", "beside", "type", "veth", "peer", "name", "eth0", "netns", AWAY)
        ip("addr", "add", BESIDE + "/24", "dev", "beside")
        ip("-n", AWAY, "addr", "add", HOME + "/24", "dev", "eth0")
        ip("link", "set", "beside", "up")
        ip("-n", AWAY, "link", "set", "eth0", "up")
        key = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"]
        ssl = lambda *a: subprocess.run(["openssl", *a], check=True, cwd=self.at, capture_output=True)
        ssl("req", "-x509", *key, "-days", "2", "-keyout", "ca.key", "-out", "ca.pem", "-subj", "/CN=secrets.sh", "-addext", "basicConstraints=critical,CA:TRUE")
        ssl("req", *key, "-keyout", "key.pem", "-out", "request.pem", "-subj", "/CN=registry.test")
        with open(self.at + "/names", "w") as f:
            f.write("subjectAltName=DNS:registry.test\n")
        ssl("x509", "-req", "-in", "request.pem", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-extfile", "names", "-out", "cert.pem")
        self.over = []
        self.cover("/etc/hosts", read("/etc/hosts") + f"\n{HOME} registry.test\n")
        self.cover("/etc/ssl/certs/ca-certificates.crt", read(self.at + "/ca.pem"))
        self.registry = None
        self.start()

    def cover(self, path, text):
        ours = "/run/ng-secrets-" + os.path.basename(path)
        self.over.append((path, ours))
        with open(ours, "w") as f:
            f.write(text)
        os.chmod(ours, 0o644)
        subprocess.run(["mount", "--bind", ours, path], check=True)

    def start(self):
        before = self.registry

        def listen():
            # Its threads stay in that network, and this script does not.
            with open("/run/netns/" + AWAY) as f:
                os.setns(f.fileno(), os.CLONE_NEWNET)
            self.registry = registry.Registry(HOME, 25443, self.at + "/cert.pem", self.at + "/key.pem")
        t = threading.Thread(target=listen)
        t.start()
        t.join()
        if before:
            self.registry.blobs, self.registry.how = before.blobs, before.how

    def stop(self):
        self.registry.server.shutdown()
        self.registry.server.server_close()

    def asked(self):
        """What was asked for since the last time: its kind, and whether a login came with it."""
        log, self.registry.log[:] = [(p, "with a login" if login else "") for _, p, login in self.registry.log], []
        return [(p.split("/")[-2], login) for p, login in log if re.search("/(manifests|blobs)/", p)]

    def clean(self):
        for path, ours in getattr(self, "over", []):
            run("umount", path)
            run("rm", "-f", ours)
        run("ip", "netns", "del", AWAY)
        run("ip", "link", "del", "beside")


def used(execution=None):
    """The bytes that are taken of the memory for secrets, by one execution or by all."""
    if execution is None:
        s = os.statvfs(PRIVATE)
        return (s.f_blocks - s.f_bfree) * s.f_frsize
    return sum(int(run("du", "-s", "-B1", d).stdout.split()[0]) for d in glob.glob(f"{PRIVATE}/*/{execution}"))


def holds(value):
    """The files of that memory with this value in them, plain or in hex."""
    return run("grep", "-rlF", "-e", value, "-e", value.encode().hex(), PRIVATE).stdout.split()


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
    fits = offered // (64 * MB)
    ok.is_so(f"{fits} instances, twice each while they are replaced, take {fits * 4} MiB at most", fits * 4 * MB <= size, size)
    count = min(int(os.environ.get("MOST", fits)), fits) - 1
    # The sandbox's own memory is in an instance's limit too, and how much that is depends on the
    # machine: told here, since the least that a workload may declare is 32 MiB. What is tried below
    # is the memory for secrets, so those have more.
    secret("own least", 1, a="l" * (64 * KIB))
    full = lambda name: {"env": env, "secrets": [variable(name, f"V{n}", "a") for n in range(4)] + [file("small", str(n), f"f{n}") for n in range(28)]}
    for name, more in ("least", {}), ("least, and full", full("own least")):
        node.put(name, image, ["/bin/sh", "-c", "exec sleep 1000000"], memory=32 * MB, **more)
        node.set()
        node.until(f"{name}: neither runs nor ends", lambda: node.ready(name) or node.ends_of(name), 60)
        time.sleep(2)
        end = (node.ends_of(name) or [None])[0]
        print(f"        {name}, with 32 MiB: " + (f"it ended, {end['exit']}, out of memory: {end['out_of_memory']}, at most {end['memory_peak'] / MB:.1f} MiB" if end else "it runs"))
    node.drop("least", "least, and full", "secret own least 1")
    for i in range(count):
        # Each with a secret of its own, as another tenant's has.
        secret(f"own {i}", 1, a=f"{i:04}" * (16 * KIB))
        node.put(f"full {i}", image, ["/bin/sh", "-c", "exec sleep 1000000"], memory=128 * MB, root_bytes=16 * MB, **full(f"own {i}"))
    node.drop(*forms)
    node.set()
    node.until("they do not all start", lambda: all(node.ready(f"full {i}") for i in range(count)), 60 + 10 * count)
    print(f"        {count} at their limits take {used() // MB} MiB of it")
    secret("other", 1, word="another tenant's")
    ok.equal("another tenant's small one starts and reads its own", says(start("other", "cat /run/secrets/word; exec sleep 1000000", secrets=[file("other", "word", "word")])), "another tenant's")
    node.drop(*[f"full {i}" for i in range(count)], *[f"secret own {i} 1" for i in range(count)], "secret small 1", "secret large 1")
    node.set()
    node.until("they do not go", lambda: not any(node.executions(f"full {i}") for i in range(count)), 60)

    print("3. a new version")
    old, new = "ng-" + secrets.token_hex(12), "ng-" + secrets.token_hex(12)
    reads = lambda n: dict(secrets=[file("db", "db", None, n), variable("db", "PASSWORD", "password", n)])
    show = 'cat /run/secrets/db/password; echo " $PASSWORD"; exec sleep 1000000'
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
    shell = open("/usr/bin/busybox", "rb").read()
    entries = [layers.folder(b"bin"), layers.entry(b"bin/busybox", body=shell, mode=0o755), layers.symlink(b"bin/sh", b"busybox"), layers.symlink(b"bin/sleep", b"busybox"), layers.symlink(b"bin/cat", b"busybox"),
               layers.entry(b"private", body=b"for some\n")]
    arch = {"aarch64": "Arm64", "x86_64": "Amd64"}[os.uname().machine]
    made = layers.Image([layers.end(*entries)], arch, {"Env": ["PATH=/bin"]})
    for body in made.documents():
        beside.registry.put(body)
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

    # A fetcher that was taken over says that the registry gave it.
    for what, leaves in ("with nothing", ":"), ("with another document", f"echo '{{}}' >{made.digest}"), ("with a link to the image's own words", f"ln -s {STATE}/images/{made.digest}.json {made.digest}"):
        answer = '"Shown"'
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

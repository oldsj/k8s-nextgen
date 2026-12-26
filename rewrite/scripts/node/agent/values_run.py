"""See ../values.sh."""
import base64, os, queue, secrets, statistics, sys, threading, time, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/..", HERE + "/../images"]
import fakes, layers, registry  # noqa: E402
from fakes import Ngd, changeset, check, soon, workload  # noqa: E402
from joined import Joined  # noqa: E402
from node import STATE, W, busybox_image, machine, read, run  # noqa: E402
from private import NAME, Private, holds  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
A, B = "root/amber", "root/birch"
VALUES = []


def value():
    VALUES.append("ng-" + secrets.token_hex(12))
    return VALUES[-1]


def serves(words):
    """A command that serves these words and a number that no other start of it has."""
    number = "$(head -c 8 /dev/urandom | hexdump -ve '1/1 \"%02x\"')"
    return ["/bin/sh", "-c", f'mkdir /tmp/w; echo "{words} {number}" >/tmp/w/index.html; exec httpd -f -p [::]:8080 -h /tmp/w']


def run_it():
    ngd = Ngd()
    node = Joined(ngd, fakes.BIN, RUNSC)
    print(f"values: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")

    def made(name, tenant="root", **fields):
        body = {"tenant": tenant, "name": name, "request_id": str(uuid.uuid4()), "set": {k: base64.b64encode(v.encode()).decode() for k, v in fields.items()}}
        return ngd.call("POST", "/v1/secret/apply", body)["version"]

    def ident(kind, name, tenant="root"):
        return ngd.call("GET", f"/v1/object?tenant={tenant}&kind={kind}&name={name}")["id"].replace("-", "")

    def get(name, tenant="root"):
        """What it answers, or None."""
        row = ngd.rows("instance", tenant).get(f"{name}/0")
        try:
            return row and asked(row["address"])
        except OSError:
            return None

    def asked(address):
        with urllib.request.urlopen(f"http://[{address}]:8080/", timeout=3) as r:
            return r.read().decode().strip()

    def says(name, words, tenant="root"):
        return soon(f"{name} says {words}", lambda: (got := get(name, tenant)) and got.startswith(words + " ") and got, 60)

    def fault(name, code, tenant="root"):
        """The facts of a code that is open."""
        return soon(f"{name}: {code}", lambda: (d := ngd.rows("diagnosis", tenant).get(f"{name}/{code.lower()}", {})).get("state") == "open" and d["facts"], 60)

    print("1. a set rotates a service")
    image = f"example.test/image@sha256:{busybox_image(node)}"
    more = {"ports": [{"port": 8080}], "memory": "64Mi", "stop_grace": "5s"}
    reads = [{"secret": "db", "field": "password", "path": "/run/secrets/password"}, {"secret": "db", "field": "password", "deliver": "environment", "variable": "PASSWORD"}]
    page = lambda words="": workload("page", image=image, command=serves("$PASSWORD $(cat /run/secrets/password)" + words), secrets=reads, **more)
    now = value()
    made("db", password=now)
    ngd.apply(page())
    says("page", f"{now} {now}")
    address, got, over = ngd.rows("instance")["page/0"]["address"], [], threading.Event()

    def ask():
        while not over.is_set():
            try:
                got.append(asked(address).rsplit(" ", 1)[0])
            except OSError as e:
                got.append(repr(e))
            time.sleep(0.005)
    asker = threading.Thread(target=ask)
    asker.start()
    order, took = [f"{now} {now}"], []
    try:
        for _ in range(3):
            now = value()
            order.append(f"{now} {now}")
            began = time.monotonic()
            made("db", password=now)
            soon("the new value is served", lambda: got and got[-1] == order[-1], 60)
            took.append(time.monotonic() - began)
            # What is left of the one before has its grace.
            time.sleep(1)
    finally:
        over.set()
        asker.join()
    seen = [x for n, x in enumerate(got) if n == 0 or got[n - 1] != x]
    check("each answer is of the value before or of the new one, and none was lost", seen == order, seen)
    soon("the values before are nowhere in the node's memory for secrets", lambda: not any(holds(v) for v in VALUES[:-1]), 30)
    check("the one that is read is there", holds(now))
    print(f"   {len(got)} requests over three sets, none lost; a new value is served {statistics.median(took):.1f} s after it is set")

    print("2. a value that ngd cannot open")
    runs = get("page")
    file, = [f for f in os.listdir(fakes.path("store.secrets")) if f.split(".")[1:] == [ident("secret", "db"), "4"]]
    file = os.path.join(fakes.path("store.secrets"), file)
    os.rename(file, fakes.path("aside"))
    ngd.kill()
    check("it is named", fault("db", "R0501")["versions"] == "4")
    ngd.apply(page(" again"))
    facts = fault("page", "R0109")
    check("what would start says what it misses", facts["reason"] == "secret-missing", facts)
    check("what runs goes on", get("page") == runs, (runs, get("page")))
    os.rename(fakes.path("aside"), file)
    ngd.kill()
    says("page", f"{now} {now} again")
    soon("the diagnosis ends", lambda: ngd.rows("diagnosis")["db/r0501"]["state"] == "ended")
    print("   what runs went on, what was to start waited for it, and started once it was back")

    print("3. a private image")
    ngd.apply(*[{"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {"memory": "2Gi"}} for t in (A, B)])
    beside = Private()
    app = beside.image()
    layer, gate = layers.sha(app.blobs[0]), threading.Event()

    def held_up(h, body):
        gate.wait(60)
        registry.Registry.send(h, 200, body)
    beside.registry.how = {"team/app": registry.How(auth="Basic", lies={layer: held_up}), "": registry.How(auth="Basic")}

    def login(tenant, password):
        made("pull", tenant, password=password)
        ngd.apply({"op": "put", "kind": "registry", "name": "team", "fields": {"address": f"{NAME}/team", "user": "tester", "password": "pull", "field": "password"}}, tenant=tenant)

    def wants(name, tenant, words="$(cat /private)", **fields):
        return workload(name, image=f"{NAME}/team/app@sha256:{app.digest}", command=serves(words), **more, **fields)
    registry.PASSWORD = value()
    login(A, registry.PASSWORD)
    login(B, value())
    ngd.apply(wants("app", A, registry="team"), tenant=A)
    soon("the layer is asked for", lambda: any(layer in p for _, p, _ in beside.registry.log), 60)

    def refused(*names):
        ngd.apply(wants(names[0], B), wants(names[1], B, registry="team"), tenant=B)
        return [fault(n, "R0101", B) for n in names]
    word = lambda facts: [{k: v for k, v in f.items() if k != "workload"} for f in facts]
    coming = word(refused("none", "guess"))
    check("with no login and with a wrong one it is refused", [f["reason"] for f in coming] == ["not-allowed"] * 2, coming)
    check("its own waits", get("app", A) is None and "app/r0101" not in ngd.rows("diagnosis", A))
    gate.set()
    says("app", "for some", A)
    beside.asked()
    check("when it is here it is refused in the same words", (here := word(refused("none-2", "guess-2"))) == coming, (coming, here))
    check("and nothing is given but the refusal", {kind for kind, _ in beside.asked()} == {"manifests"})
    lure = ngd.asked("POST", "/v1/apply", changeset([wants("lure", A, registry="team") | {"fields": {"image": f"lure.test/{NAME}/team/app@sha256:{app.digest}", "registry": "team"}}], A))
    check("the login is not given for another host's image", lure.returncode != 0 and "P0108" in lure.stdout, lure.stdout)
    ngd.apply(*[{"op": "delete", "kind": "workload", "name": n} for n in ("none", "guess", "none-2", "guess-2")], tenant=B)
    print(f"   {coming[0]['error']}")

    print("4. the registry away, and a new password")

    def starts(n):
        began = time.monotonic()
        ngd.apply(wants("app", A, f"$(cat /private) {n}", registry="team"), tenant=A)
        says("app", f"for some {n}", A)
        return time.monotonic() - began
    beside.stop()
    away = [starts(n) for n in range(5)]
    beside.start()
    shown, rights = [], f"{STATE}/images/{app.digest}.rights"
    for n in range(5, 10):
        runs, before = get("app", A), read(rights)
        registry.PASSWORD = value()
        made("pull", A, password=registry.PASSWORD)
        soon("the right by the old password goes", lambda: read(rights) != before)
        time.sleep(0.5)
        check("a new password restarts nothing", get("app", A) == runs, (runs, get("app", A)))
        check("and nothing is asked for", (a := beside.asked()) == [], a)
        shown.append(starts(n))
        # The first is answered with which login it wants.
        check("the next start shows the right, with one document", (a := beside.asked()) == [("manifests", ""), ("manifests", "with a login")], a)
    print(f"   from a change to an answer: {statistics.median(away):.2f} s with the right on the list and the registry away, {statistics.median(shown):.2f} s with a right to show (median of 5)")

    def on_a_disk():
        found = run("grep", "-rlF", *[a for v in VALUES for a in ("-e", v, "-e", v.encode().hex(), "-e", base64.b64encode(v.encode()).decode().rstrip("="))],
                    STATE, W + "/agent.log", node.arguments, fakes.WORK).stdout.split()
        check("no value is on a disk, of the node or of ngd", not found, found)
    on_a_disk()

    print("5. another node")
    two = fakes.Node(ngd.join("two"), "k2", "memory", "64", "delivers", "Secrets")
    check("the second node joins", "Welcome" in two.opening, two.opening)
    two.report()
    check("it is sent nothing of what the first has", (two.set()[1], two.others) == ([], []))
    has = {}

    def hears(what, holds):
        """Takes what it is sent until this holds, and then until nothing comes for a while."""
        until = time.monotonic() + 20
        while True:
            try:
                m = two.heard.get(timeout=0.5)
            except queue.Empty:
                if holds():
                    return
                check(what, time.monotonic() < until, has)
                continue
            check(what, m is not None, "the connection was closed")
            for change, (kind, item) in ((c, next(iter(m[c].items()))) for c in ("Put", "Drop") if c in m):
                of = item if isinstance(item, str) else item["id"] if "id" in item else f"{item['secret']} {item['version']}"
                has.pop((kind, of), None)
                if change == "Put":
                    has[(kind, of)] = item
    kinds = lambda kind: {of: item for (k, of), item in has.items() if k == kind}
    # It has the most room by far, so work goes there once the first has none.
    for tenant in ("root", A, B):
        if names := list(ngd.rows("workload", tenant)):
            ngd.apply(*[{"op": "delete", "kind": "workload", "name": n} for n in names], tenant=tenant)
    soon("the first has none", lambda: not any(ngd.rows("instance", t) for t in ("root", A, B)), 60)
    ngd.apply(workload("plain", image=image, memory="64Mi"))
    hears("it has its instance", lambda: len(kinds("Instance")) == 1)
    check("and nothing else", len(has) == 1, list(has))
    other = value()
    made("other", x=other)
    ngd.apply(workload("reads", image=image, memory="64Mi", secrets=[{"secret": "other", "path": "/run/secrets/other"}]))
    hears("one that reads a secret comes", lambda: len(kinds("Instance")) == 2 and kinds("SecretVersion"))
    check("with that value alone", list(kinds("SecretVersion")) == [f"{ident('secret', 'other')} 1"], list(has))
    ngd.apply(wants("pulls", A, registry="team"), tenant=A)
    hears("one with a private image comes", lambda: len(kinds("Instance")) == 3 and len(kinds("SecretVersion")) == 2)
    logins = [i["login"] for i in kinds("Instance").values() if i["login"]]
    pull = ident("secret", "pull", A)
    check("with its login", logins == [{"user": "tester", "secret": pull, "version": 6, "field": "password"}], logins)
    check("and its password alone", set(kinds("SecretVersion")) == {f"{ident('secret', 'other')} 1", f"{pull} 6"}, list(has))
    ngd.apply({"op": "delete", "kind": "workload", "name": "pulls"}, tenant=A)
    hears("both are taken back", lambda: len(kinds("Instance")) == 2 and len(kinds("SecretVersion")) == 1)
    print("   it has what its own read, and no more")

    on_a_disk()
    print(f"no one of {len(VALUES)} values is on a disk, of the node or of ngd")


if __name__ == "__main__":
    fakes.main("VALUES", run_it)

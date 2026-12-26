"""See ../names.sh."""
import atexit, hashlib, http.client, json, os, socket, ssl, subprocess, sys, threading, time, urllib.request, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from fakes import Ngd, Wrong, check, soon, workload  # noqa: E402
from node import Node, busybox_image, machine, run  # noqa: E402
from values_run import Joined  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
LINK, ADDRESS = "names0", "192.0.2.7"
DOMAIN, KEY = "home.internal", "tls-home"
PAGE, WIKI, LOGIN = (f"{n}.{DOMAIN}" for n in ("page", "wiki", "login"))
OUT = "/.nextgen/sign-out"
# The second machine, and the link to it.
FAR, FAR_LINK = "names-far", "names1"
# A certificate is good for 43 s, and its successor is due after 29 s.
SHORTER = "60000"


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def delete(kind, name):
    return {"op": "delete", "kind": kind, "name": name}


def dialed(host, root):
    """A connection for a client that trusts this root alone and leaves nothing unchecked."""
    trusts = ssl.create_default_context(cadata=root)
    trusts.verify_flags |= ssl.VERIFY_X509_STRICT
    c = http.client.HTTPSConnection(host, timeout=5)
    c.sock = trusts.wrap_socket(socket.create_connection((ADDRESS, 443), timeout=5), server_hostname=host)
    return c


def https(host, root, accept="*/*", path="/", cookies=None):
    """The status, the headers, the body and the certificate's number. `cookies`: a browser's at this
    host, which the answer changes."""
    cookies = {} if cookies is None else cookies
    c = dialed(host, root)
    try:
        number = c.sock.getpeercert()["serialNumber"]
        c.request("GET", path, headers={"Accept": accept, "Connection": "close"} | spoken(cookies))
        r = c.getresponse()
        for line in r.headers.get_all("set-cookie", []):
            name, value = line.split(";")[0].split("=", 1)
            cookies.pop(name, None)
            if "Max-Age=0" not in line:
                cookies[name] = value
        return r.status, {k.lower(): v for k, v in r.headers.items()}, r.read().decode(), number
    except http.client.HTTPException as e:
        raise OSError(repr(e))
    finally:
        c.close()


def spoken(cookies):
    return {"Cookie": "; ".join(f"{k}={v}" for k, v in cookies.items())} if cookies else {}


class Browser:
    """It keeps each host's cookies and goes where it is sent."""

    def __init__(self, root):
        self.root, self.cookies = root, {}

    def load(self, host, path="/"):
        """Where that came to, the status and the page."""
        for _ in range(6):
            status, headers, body, _ = https(host, self.root, "text/html", path, self.cookies.setdefault(host, {}))
            if status == 429:
                # The gateway counts the code pages of one address, and all of these have one.
                time.sleep(1)
            elif status in (302, 303):
                host, _, path = headers["location"].removeprefix("https://").partition("/")
                path = "/" + path
            else:
                return host, status, body
        raise Wrong(f"a browser is sent round: {host}{path}")

    def code(self):
        """What it is shown when it wants the wiki and is not signed in."""
        at, status, body = self.load(WIKI)
        check("a browser that is not signed in is shown a code", (at, status) == (LOGIN, 200) and 'id="code">' in body, (at, status, body))
        return body.split('id="code">')[1].split("<")[0]

    def enters(self):
        time.sleep(0.3)
        return self.load(WIKI) == (WIKI, 200, "a page\n")


class Watching:
    """A browser that asks for the wiki on one connection without a pause, until it is let in no more."""

    def __init__(self, browser):
        self.browser, self.answers, self.over = browser, [], threading.Event()
        self.thread = threading.Thread(target=self.ask)
        self.thread.start()

    def ask(self):
        c = None
        while not self.over.is_set():
            try:
                c = c or dialed(WIKI, self.browser.root)
                c.request("GET", "/", headers={"Accept": "*/*"} | spoken(self.browser.cookies[WIKI]))
                r = c.getresponse()
                self.answers.append((time.monotonic(), r.status, r.read().decode()))
            except (OSError, http.client.HTTPException):
                c = None

    def refused(self, status, since, within=10):
        """In how many milliseconds from then on it was first refused, with this. None let it in after.
        The request that its page had not answered yet is cut off, and told 404."""
        try:
            soon(f"who is let in no more is told {status}", lambda: any(a[1] != 200 for a in self.answers), within)
            time.sleep(0.2)
        finally:
            self.over.set()
            self.thread.join()
        first = next(n for n, a in enumerate(self.answers) if a[1] != 200)
        check("it was let in until then", first > 0, self.answers[:3])
        others = [(f"{(at - self.answers[first][0]) * 1000:.0f} ms", s, body) for n, (at, s, body) in enumerate(self.answers[first:]) if s != status and (n, s) != (0, 404)]
        check("and never after, nor told anything else", not others, (len(others), len(self.answers) - first, others[:3], others[-1:]))
        return (self.answers[first][0] - since) * 1000


def has_page(root):
    try:
        status, _, body, number = https(PAGE, root)
        return status == 200 and body == "a page\n" and number
    except OSError:
        return None


class Asking:
    """A client that asks for the page without a pause, on a new connection each time."""

    def __init__(self, root):
        self.numbers, self.failed, self.count, self.over = [], [], 0, threading.Event()
        self.thread = threading.Thread(target=self.ask, args=(root,))
        self.thread.start()

    def ask(self, root):
        while not self.over.is_set():
            self.count += 1
            try:
                status, _, body, number = https(PAGE, root)
                if (status, body) != (200, "a page\n"):
                    self.failed.append((status, body))
                elif number not in self.numbers:
                    self.numbers.append(number)
            except OSError as e:
                self.failed.append(repr(e))
            time.sleep(0.01)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.over.set()
        self.thread.join()


def run_it():
    ngd = Ngd()
    node = Joined(ngd, fakes.BIN, RUNSC)
    print(f"names: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    atexit.register(run, "ip", "link", "del", LINK)

    def problem(name, code, tenant="root"):
        """The facts of a code that is open."""
        d = ngd.rows("diagnosis", tenant).get(f"{name}/{code.lower()}", {})
        return d.get("state") == "open" and d["facts"]
    ended = lambda name, code: ngd.rows("diagnosis")[f"{name}/{code.lower()}"]["state"] == "ended"
    ident = lambda kind, name: ngd.call("GET", f"/v1/object?tenant=root&kind={kind}&name={name}")["id"].replace("-", "")

    print("1. the gateway's address, taken and freed")
    image = f"example.test/image@sha256:{busybox_image(node)}"
    route = lambda host, **more: put("route", host.split(".")[0], host=host, to="page", port=8080, certificate="cluster", **{"gateway": "door", **more})
    page, wiki = route(PAGE, who="public"), route(WIKI)
    ngd.apply(
        put("domain", "home", domain=DOMAIN, certificates="cluster"),
        put("gateway", "door", node="one", address=ADDRESS, sign_in_host=LOGIN),
        workload("page", image=image, command=["httpd", "-f", "-p", "[::]:8080", "-h", "/www"], ports=[{"port": 8080}], memory="64Mi"),
    )
    ngd.apply(page, wiki)
    facts = soon("the address is missed", lambda: problem("door", "R0704"), 30)
    check("the diagnosis says which address, and which there are", facts["address"] == ADDRESS and facts["node"] == "one" and facts["addresses"] and ADDRESS not in facts["addresses"].split(", "), facts)
    other = socket.socket()
    other.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    # The address comes with the port taken.
    other.setsockopt(socket.IPPROTO_IP, 15, 1)  # IP_FREEBIND
    other.bind((ADDRESS, 443))
    other.listen()
    check("the address is given", all(run("ip", *a).returncode == 0 for a in (["link", "add", LINK, "type", "dummy"], ["addr", "add", ADDRESS + "/32", "dev", LINK], ["link", "set", LINK, "up"])))
    facts = soon("the port is missed", lambda: problem("door", "R0705"), 30)
    check("the diagnosis says which port", facts["port"] == "443", facts)
    soon("the address is missed no more", lambda: ended("door", "R0704"))
    other.close()
    soon("the port is missed no more", lambda: ended("door", "R0705"))

    print("2. the root, and a client that checks everything")

    def fetched():
        try:
            with urllib.request.urlopen(f"http://{ADDRESS}/.nextgen/root.pem", timeout=3) as r:
                return r.read().decode()
        except OSError:
            return None
    root = soon("the gateway gives the root", fetched, 30)
    digest = "sha256:" + hashlib.sha256(ssl.PEM_cert_to_DER_cert(root)).hexdigest()
    says = ngd.call("GET", "/v1/authority")
    check("the API gives the same", (says["root"]["pem"], says["root"]["names"], says["pin"]) == (root, [DOMAIN], ngd.pin), says)
    check("and its fingerprint", says["root"]["sha256"].removeprefix("sha256:") == digest.removeprefix("sha256:"), says["root"]["sha256"])
    notes = {n["code"]: n for n in ngd.call("POST", "/v1/plan", {"tenant": "root", "changeset": {"changes": [wiki]}})["notes"]}
    check("a route's plan has it too, and where to get it", notes["root"]["facts"] == {"url": f"http://{ADDRESS}/.nextgen/root.pem", "sha256": digest}, notes)
    check("with the line for a hosts file", notes["hosts"]["facts"]["line"] == f"{ADDRESS} {WIKI} {LOGIN}", notes)
    check("and who is let in", notes["lets-in"]["facts"]["members"] == ["ann"], notes)
    text = run("openssl", "x509", "-noout", "-ext", "nameConstraints", input=root).stdout.split()
    check("the root vouches for its domain and nothing else", text == f"X509v3 Name Constraints: critical Permitted: DNS:{DOMAIN} Excluded: IP:0.0.0.0/0.0.0.0 IP:0:0:0:0:0:0:0:0/0:0:0:0:0:0:0:0".split(), text)
    soon("the page is served", lambda: has_page(root), 60)

    def sent():
        try:
            status, headers, _, _ = https(WIKI, root, "text/html")
        except OSError:
            return None
        check("nobody gets in without a sign-in", status != 200, status)
        return status == 302 and headers["location"].startswith(f"https://{LOGIN}/") and headers["location"]
    there = soon("a browser that is not signed in is sent to the sign-in host", sent, 30)
    check("and a program is told to sign in", https(WIKI, root)[0] == 401)
    status, _, body, _ = https(LOGIN, root, "text/html", there.removeprefix(f"https://{LOGIN}"))
    check("where a page has a code for it", status == 200 and "nextgen sign-in admit" in body, (status, body))
    print(f"   {digest}")

    print("3. people")
    hosts = [n["facts"]["line"] for r in (page, wiki) for n in ngd.call("POST", "/v1/plan", {"tenant": "root", "changeset": {"changes": [r]}})["notes"] if n["code"] == "hosts"]
    on_far = lambda *a: run("ip", "netns", "exec", FAR, *a)

    @atexit.register
    def far_gone():
        run("ip", "link", "del", FAR_LINK)
        run("ip", "netns", "del", FAR)
        run("rm", "-rf", f"/etc/netns/{FAR}")
        run("rmdir", "/etc/netns")
    os.makedirs(f"/etc/netns/{FAR}", exist_ok=True)
    with open(f"/etc/netns/{FAR}/hosts", "w") as f:
        f.write("\n".join(hosts) + "\n")
    made = [run("ip", *a.split()) for a in (f"netns add {FAR}", f"link add {FAR_LINK} type veth peer name eth0 netns {FAR}", f"addr add 198.51.100.1/24 dev {FAR_LINK}", f"link set {FAR_LINK} up")]
    made += [on_far("ip", *a.split()) for a in ("addr add 198.51.100.2/24 dev eth0", "link set eth0 up", "route add default via 198.51.100.1")]
    check("a second machine is made", all(m.returncode == 0 for m in made), [m.stderr for m in made])
    pem = fakes.path("far-root.pem")
    soon("it fetches the root", lambda: on_far("curl", "-sSf", "-m", "3", "-o", pem, notes["root"]["facts"]["url"]).returncode == 0)
    text = run("openssl", "x509", "-noout", "-fingerprint", "-sha256", "-in", pem).stdout.split("=")[1]
    check("which has the fingerprint that the plan told", text.strip().replace(":", "").lower() == digest.removeprefix("sha256:"), (text, digest))
    done = on_far("curl", "-sS", "-m", "5", "--cacert", pem, f"https://{PAGE}/")
    check("with it, it gets the page by name", (done.returncode, done.stdout) == (0, "a page\n"), (done.stdout, done.stderr))
    check("and without it nothing", on_far("curl", "-sS", "-m", "5", f"https://{PAGE}/").returncode == 60)
    done = on_far("curl", "-sS", "-m", "5", "--cacert", pem, "-L", "-H", "Accept: text/html", f"https://{WIKI}/")
    check("nor the wiki, but a code", "nextgen sign-in admit" in done.stdout, (done.stdout, done.stderr))

    ngd.apply(put("tenant", "a"))
    bob = ngd.person("bob", role="reader")
    dave, below = ngd.person("dave", role="reader"), ngd.person("dave", role="reader", tenant="root/a")

    def let_in(browser, token):
        """Its sign-in, once it is in."""
        body = {"code": browser.code(), "request_id": str(uuid.uuid4())}
        made = ngd.call("POST", "/v1/sign-in/admit", body, token)["id"]
        soon("its browser is let in", browser.enters)
        return made
    live = lambda: {s["id"]: s["person"] for s in ngd.call("GET", "/v1/sign-ins")["sign_ins"]}
    anns, bobs, daves, nobodys = (Browser(root) for _ in range(4))
    shown = nobodys.code()
    of = {let_in(b, t): name for b, t, name in ((anns, ngd.token, "ann"), (bobs, bob, "bob"), (daves, dave, "dave"))}
    check("each is signed in as who admitted the code", live() == of, (live(), of))
    check("and who has a code that nobody admitted is not", nobodys.code() == shown)

    # Dave keeps a role below the root, and with it the sign-in; the wiki is the root's.
    watching = Watching(daves)
    soon("dave is let in", lambda: watching.answers)
    ngd.forget(dave)
    took = watching.refused(403, time.monotonic(), 60)
    check("a stranger to the route is signed in, and not let in", live() == of and daves.load(WIKI)[1] == 403, live())
    print(f"   who has no role there any more: refused {took / 1000:.1f} s after, with nobody calling the API")

    calls = subprocess.Popen([f"{fakes.BIN}/ng-fakenode", "calls", fakes.SERVER, ngd.pin], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    fakes.RUNNING.append(calls)
    took = []
    for _ in range(3):
        browser = Browser(root)
        watching, made = None, let_in(browser, bob)
        watching = Watching(browser)
        soon("it is let in", lambda: watching.answers)
        calls.stdin.write(json.dumps([bob, "POST", "/v1/sign-in/end", json.dumps({"id": made, "request_id": str(uuid.uuid4())})]) + "\n")
        calls.stdin.flush()
        status = json.loads(calls.stdout.readline())[0]
        took.append(watching.refused(401, time.monotonic()))
        check("a sign-in is ended by who made it", status == 200 and made not in live(), status)
    print("   ended by command: refused " + ", ".join(f"{t:.0f}" for t in took) + " ms after the answer")
    print(f"row\ts3\t{max(took):.1f}")

    two = fakes.Node(ngd.join("two"), "k2", "delivers", "Calls,SignIn")
    check("a second node joins", "Welcome" in two.opening, two.opening)
    two.report()
    ngd.apply(put("gateway", "side", node="two", address="192.0.2.9", sign_in_host=f"side.{DOMAIN}"))

    def hears(what, sort, id):
        while True:
            m = two.next()
            check(what, m is not None, "the connection was closed")
            item = m.get(sort)
            if item and "LiveSignIn" in item and id.replace("-", "") in json.dumps(item):
                return time.monotonic()
    one, = (i for i, name in of.items() if name == "ann")
    hears("the other gateway's node has the sign-in", "Put", one)
    since = time.monotonic()
    check("ann signs out at this one", anns.load(WIKI, OUT)[1] == 200)
    there = hears("and the other's ends it", "Drop", one) - since
    check("it is over", anns.load(WIKI)[0] == LOGIN and one not in live())
    one = let_in(anns, ngd.token)
    hears("the other gateway's node has the next", "Put", one)
    watching = Watching(anns)
    soon("ann is let in", lambda: watching.answers)
    two.report(signed_out=[one.replace("-", "")])
    back = watching.refused(401, time.monotonic())
    check("it is over too", one not in live())
    print(f"   signed out at one gateway: the other's node is told {there * 1000:.0f} ms after, and the other way round refuses {back:.0f} ms after")
    ngd.apply(delete("gateway", "side"))
    two.close()

    watching = Watching(bobs)
    soon("bob is let in still", lambda: watching.answers)
    ngd.forget(bob)
    took = watching.refused(401, time.monotonic(), 60)
    print(f"   a token removed: refused {took / 1000:.1f} s after, with nobody calling the API")
    check("no sign-in of bob's is left", "bob" not in live().values(), live())
    let_in(anns, ngd.token)

    print("4. the key lost, and ngd killed")
    folder = fakes.path("store.secrets")
    mine = ident("secret", KEY)

    def keys():
        """The versions of the certificate's key that have a value here."""
        found = {}
        for name in os.listdir(folder):
            parts = name.split(".")
            try:
                if len(parts) == 3 and parts[1] == mine and os.path.getsize(f"{folder}/{name}"):
                    found[int(parts[2])] = f"{folder}/{name}"
            except FileNotFoundError:
                pass  # removed meanwhile
        return found
    unknown = lambda: int(next(f["value"] for f in ngd.call("GET", "/v1/status") if f["name"] == "secret_versions_the_store_does_not_know"))

    def stop():
        ngd.process.kill()
        ngd.process.wait()

    def another(number):
        soon("another certificate is served", lambda: (now := has_page(root)) and now != number, 60)
    with Asking(root) as client:
        # Of two losses in ten minutes, the second is mended only when those are over.
        for lost in range(2):
            number = has_page(root)
            stop()
            had = keys()
            os.remove(had[max(had)])
            ngd.start()
            if not lost:
                another(number)
        soon("the node is sent a set without the certificate", lambda: ngd.call("GET", "/v1/controllers")["left_out"])
        time.sleep(2)
        check("what is served stays", has_page(root) == number and not client.failed, (len(client.failed), client.count, client.failed[:3]))
        stop()
        ngd.options += ["--shorter-times", SHORTER]
        ngd.start()
        another(number)
        before, between, rounds = unknown(), 0, 0
        # Until one kill came between the two, and once for each of these times after the key was there.
        while rounds < 8 or not between and rounds < 40:
            after = [0, 0, 1, 2, 3, 5, 10, 20][rounds % 8] / 1000
            rounds += 1
            number = has_page(root)
            stop()
            had = keys()
            os.remove(had[max(had)])

            def kill():
                until = time.monotonic() + 20
                while time.monotonic() < until:
                    if max(keys(), default=0) > max(had):
                        time.sleep(after)
                        return ngd.process.kill()
            killer = threading.Thread(target=kill)
            killer.start()
            ngd.start()
            killer.join()
            check("a key is made for the one that is lost", max(keys(), default=0) > max(had), (had, keys()))
            ngd.process.wait()
            ngd.start()
            another(number)
            rows = ngd.rows("certificate")
            check("there is one", len(rows) == 1, list(rows))
            row, = rows.values()
            check("under the same root", row["chain"].endswith(root), row["chain"])
            check("and its key is here", row["key_version"] in keys(), (row["key_version"], keys()))
            between += unknown() > before
            before = unknown()
    check("ngd was killed between a key and its entry", between, rounds)
    check("no request failed meanwhile", not client.failed, (len(client.failed), client.count, client.failed[:3]))
    print(f"   {rounds} kills, {between} of them between a key and its entry; {client.count} requests meanwhile, none failed")

    check("who was signed in is so still", anns.load(WIKI) == (WIKI, 200, "a page\n"))

    print("5. renewals")
    with Asking(root) as client:
        soon("the certificate is renewed twice", lambda: len(client.numbers) > 2, 100)
        time.sleep(1)
    check("no request failed", not client.failed, client.failed[:3])
    versions = ngd.rows("secret")[KEY]["versions"]
    held = {v["n"] for v in versions if not v.get("destroyed_at")}
    over = {v["n"] for v in versions} - held
    check("the keys that nothing uses are gone", len(held) <= 2 and over and not over & set(keys()), (versions, keys()))
    # One that no entry names is kept: it could be from after an older copy of the store (ADR 0029).
    check("and what is left beside them is of the kills between a key and its entry", len(set(keys()) - held) == between, (between, held, keys()))
    check("and no problem is open", not problem("home", "R0402"))
    print(f"   {client.count} requests over {len(client.numbers) - 1} renewals, none failed")

    print("6. a gateway that cannot sign people in")
    other = fakes.Node(ngd.join("three"), "k3", "delivers", "Calls")
    check("another node joins", "Welcome" in other.opening, other.opening)
    other.report()
    ngd.apply(put("gateway", "far", node="three", address="192.0.2.8", sign_in_host=f"far.{DOMAIN}"))
    ngd.apply(route(f"notes.{DOMAIN}", gateway="far"))
    facts = soon("the route says that it is not served", lambda: problem("notes", "R0212"), 30)
    check("and by which node", (facts["node"], facts["gateway"]) == ("three", "far"), facts)
    sent = []
    time.sleep(2)
    while not other.heard.empty():
        m = other.next()
        check("that node is connected", m is not None)
        if "Put" in m:
            sent.append(next(iter(m["Put"])))
    check("it is sent the gateway and nothing else", set(sent) == {"Gateway"}, sent)

    print("7. the end of a route and of its domain")
    ngd.refused("R0407", delete("domain", "home"))
    ngd.apply(*(delete("route", n) for n in ("page", "wiki", "notes")))
    soon("the page is served no more", lambda: has_page(root) is None)
    ngd.apply(put("gateway", "door", node="one", address=ADDRESS), put("gateway", "far", node="three", address="192.0.2.8"))
    ngd.apply(delete("domain", "home"))
    soon("its certificate is over", lambda: not ngd.rows("certificate"))
    soon("and its root is given to nobody", lambda: fetched() is None)


if __name__ == "__main__":
    fakes.main("NAMES", run_it)

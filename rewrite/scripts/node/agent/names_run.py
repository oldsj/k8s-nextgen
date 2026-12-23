"""See ../names.sh."""
import atexit, hashlib, os, socket, ssl, sys, threading, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from fakes import Ngd, Wrong, changeset, check, soon, workload  # noqa: E402
from node import Node, busybox_image, machine, run  # noqa: E402
from values_run import Joined  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
LINK, ADDRESS = "names0", "192.0.2.7"
DOMAIN, KEY = "home.internal", "tls-home"
PAGE, WIKI, LOGIN = (f"{n}.{DOMAIN}" for n in ("page", "wiki", "login"))
# A certificate is good for 43 s, and its successor is due after 29 s.
SHORTER = "60000"


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def delete(kind, name):
    return {"op": "delete", "kind": kind, "name": name}


def https(host, root, accept="*/*", path="/"):
    """The status, the headers, the body and the certificate's number, for a client that trusts this
    root alone and leaves nothing unchecked."""
    trusts = ssl.create_default_context(cadata=root)
    trusts.verify_flags |= ssl.VERIFY_X509_STRICT
    with socket.create_connection((ADDRESS, 443), timeout=5) as tcp, trusts.wrap_socket(tcp, server_hostname=host) as s:
        s.sendall(f"GET {path} HTTP/1.1\r\nHost: {host}\r\nAccept: {accept}\r\nConnection: close\r\n\r\n".encode())
        head, _, body = b"".join(iter(lambda: s.recv(65536), b"")).partition(b"\r\n\r\n")
        lines = head.decode().split("\r\n")
        headers = {k.lower(): v.strip() for k, _, v in (l.partition(":") for l in lines[1:])}
        return int(lines[0].split()[1]), headers, body.decode(), s.getpeercert()["serialNumber"]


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

    print("3. the key lost, and ngd killed")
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
    before, between, rounds = unknown(), 0, 0
    with Asking(root) as client:
        ngd.options += ["--shorter-times", SHORTER]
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
            soon("another certificate is served", lambda: (now := has_page(root)) and now != number, 60)
            rows = ngd.rows("certificate")
            check("there is one", len(rows) == 1, list(rows))
            row, = rows.values()
            check("under the same root", row["chain"].endswith(root), row["chain"])
            check("and its key is here", row["key_version"] in keys(), (row["key_version"], keys()))
            between += unknown() > before
            before = unknown()
    check("ngd was killed between a key and its entry", between, rounds)
    print(f"   {rounds} kills, {between} of them between a key and its entry; {len(client.failed)} of {client.count} requests failed meanwhile: {sorted(set(map(str, client.failed)))}")

    print("4. renewals")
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

    print("5. a gateway that cannot sign people in")
    two = fakes.Node(ngd.join("two"), "k2", "delivers", "Calls")
    check("the second node joins", "Welcome" in two.opening, two.opening)
    two.report()
    ngd.apply(put("gateway", "far", node="two", address="192.0.2.8", sign_in_host=f"far.{DOMAIN}"))
    ngd.apply(route(f"notes.{DOMAIN}", gateway="far"))
    facts = soon("the route says that it is not served", lambda: problem("notes", "R0212"), 30)
    check("and by which node", (facts["node"], facts["gateway"]) == ("two", "far"), facts)
    sent = []
    time.sleep(2)
    while not two.heard.empty():
        m = two.next()
        check("the second node is connected", m is not None)
        if "Put" in m:
            sent.append(next(iter(m["Put"])))
    check("it is sent the gateway and nothing else", set(sent) == {"Gateway"}, sent)

    print("6. the end of a route and of its domain")
    ngd.refused("R0407", delete("domain", "home"))
    ngd.apply(*(delete("route", n) for n in ("page", "wiki", "notes")))
    soon("the page is served no more", lambda: has_page(root) is None)
    ngd.apply(put("gateway", "door", node="one", address=ADDRESS), put("gateway", "far", node="two", address="192.0.2.8"))
    ngd.apply(delete("domain", "home"))
    soon("its certificate is over", lambda: not ngd.rows("certificate"))
    soon("and its root is given to nobody", lambda: fetched() is None)


if __name__ == "__main__":
    fakes.main("NAMES", run_it)

"""See ../names.sh. NAMED and PEBBLE are programs, LIBS is for the first; the machine's resolv.conf names 192.0.2.53."""
import atexit, base64, http.client, os, re, secrets, signal, socket, ssl, subprocess, sys, threading, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from fakes import Ngd, Wrong, check, soon, workload  # noqa: E402
from node import busybox_image, machine, run  # noqa: E402
from values_run import Joined  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
LINK, SERVERS, ADDRESS, MOVED = "names2", "192.0.2.53", "192.0.2.7", "192.0.2.8"
ZONE, DOMAIN = "example.test", "home.example.test"
PAGE, SHOP, LOGIN = (f"{n}.{DOMAIN}" for n in ("page", "shop", "login"))
CHALLENGE = f"_acme-challenge.{DOMAIN}"
# One authority under two names, which is two to the cluster.
DIRECTORY, OTHER = f"https://acme.{ZONE}:14000/dir", f"https://other.{ZONE}:14000/dir"
# A certificate is good for this many seconds, and its authority advises two thirds of it.
GOOD_FOR = 100
# The first pause between two orders is 6 s, and a zone is looked at every 12 s.
SHORTER = "10"
TSIG = base64.b64encode(secrets.token_bytes(32)).decode()
WILD, FOREIGN = "198.51.100.200", "198.51.100.9"


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def delete(kind, name):
    return {"op": "delete", "kind": kind, "name": name}


def write(name, text):
    with open(fakes.path(name), "w") as f:
        f.write(text)
    return fakes.path(name)


def started(name, *command, **env):
    """One that ends with the script, and what it says goes to a file."""
    p = subprocess.Popen(command, stdout=open(fakes.path(name + ".log"), "a"), stderr=subprocess.STDOUT, env=os.environ | env)
    fakes.RUNNING.append(p)
    return p


def named():
    folder = fakes.path("named")
    if not os.path.isdir(folder):
        os.mkdir(folder)
        write("named/zone", f"""$TTL 60
@ SOA ns.{ZONE}. root.{ZONE}. 1 3600 600 86400 60
@ NS ns.{ZONE}.
ns A {SERVERS}
acme A {SERVERS}
other A {SERVERS}
*.home A {WILD}
""")
        write("named/key", f'key "nextgen" {{ algorithm hmac-sha256; secret "{TSIG}"; }};\n')
        write("named/conf", f"""include "{folder}/key";
options {{ directory "{folder}"; listen-on port 53 {{ {SERVERS}; }}; listen-on-v6 {{ none; }}; pid-file "{folder}/pid";
  session-keyfile "{folder}/session"; lock-file none; recursion no; dnssec-validation no; allow-transfer {{ key nextgen; }}; }};
controls {{ }};
zone "{ZONE}" {{ type primary; file "{folder}/zone"; update-policy {{ grant nextgen zonesub TXT A AAAA; }}; }};
""")
    p = started("named", os.environ["NAMED"], "-g", "-c", f"{folder}/conf", LD_LIBRARY_PATH=os.environ.get("LIBS", ""))
    soon("the name server answers", lambda: dig("ns." + ZONE) == [SERVERS])
    return p


def dig(name, kind="A", *more):
    done = run("dig", "+short", "+tries=1", "+time=2", *more, f"@{SERVERS}", name, kind)
    return sorted(done.stdout.split("\n")[:-1]) if done.returncode == 0 else None


def zone():
    """All that it holds, but for the count of its changes."""
    lines = run("dig", "+noall", "+answer", "-k", fakes.path("named/key"), f"@{SERVERS}", ZONE, "AXFR").stdout.splitlines()
    return sorted({" ".join(line.split()) for line in lines if " SOA " not in " ".join(line.split())})


def nsupdate(*lines):
    done = run("nsupdate", "-k", fakes.path("named/key"), input="\n".join([f"server {SERVERS}", f"zone {ZONE}", *lines, "send", ""]))
    check("somebody else writes in the zone", done.returncode == 0, done.stderr)


class Between:
    """Between the authority and the name server, over TCP. While `blind`, the authority finds nothing there."""

    def __init__(self):
        self.blind = False
        self.listener = socket.create_server((SERVERS, 5353))
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            threading.Thread(target=self.pass_on, args=(self.listener.accept()[0],), daemon=True).start()

    def pass_on(self, asker):
        """One question, and its answer."""
        with asker:
            asker.settimeout(5)
            try:
                ask = asker.recv(65536)
                if self.blind:
                    # The question again, as an answer that there is no such name.
                    asker.sendall(ask[:4] + b"\x81\x83" + ask[6:8] + bytes(6) + ask[14:])
                    return
                with socket.create_connection((SERVERS, 53), timeout=5) as server:
                    server.sendall(ask)
                    asker.sendall(server.recv(65536))
            except OSError:
                pass


def certified():
    """A root of its own for the authority's interface, and a certificate under it."""
    of = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes"]
    names = write("names", f"subjectAltName=DNS:acme.{ZONE},DNS:other.{ZONE}\n")
    for command in (
        ["req", "-x509", *of, "-days", "2", "-subj", "/CN=a root", "-keyout", fakes.path("root.key"), "-out", fakes.path("root.pem")],
        ["req", *of, "-subj", f"/CN=acme.{ZONE}", "-keyout", fakes.path("leaf.key"), "-out", fakes.path("leaf.csr")],
        ["x509", "-req", "-days", "2", "-in", fakes.path("leaf.csr"), "-CA", fakes.path("root.pem"), "-CAkey", fakes.path("root.key"), "-CAcreateserial", "-extfile", names, "-out", fakes.path("leaf.pem")],
    ):
        done = run("openssl", *command)
        check("a certificate for the authority", done.returncode == 0, done.stderr)
    return open(fakes.path("root.pem")).read()


class Pebble:
    """An authority for tests."""

    def __init__(self):
        write("pebble.json", f"""{{"pebble": {{"listenAddress": "{SERVERS}:14000", "managementListenAddress": "{SERVERS}:15000",
          "certificate": "{fakes.path('leaf.pem')}", "privateKey": "{fakes.path('leaf.key')}", "httpPort": 5002, "tlsPort": 5001,
          "externalAccountBindingRequired": false, "keyAlgorithm": "ecdsa",
          "profiles": {{"default": {{"description": "short", "validityPeriod": {GOOD_FOR}}}}}}}}}""")
        self.process = started("pebble", os.environ["PEBBLE"], "-config", fakes.path("pebble.json"), "-dnsserver", f"{SERVERS}:5353", PEBBLE_VA_NOSLEEP="1", PEBBLE_AUTHZREUSE="0")
        self.root = soon("the authority answers", lambda: run("curl", "-sSf", "-m", "2", "--cacert", fakes.path("root.pem"), f"https://acme.{ZONE}:15000/roots/0").stdout)


def orders():
    """How many were made at the authority."""
    return len(re.findall(r"Added order ", open(fakes.path("pebble.log")).read()))


def next_order():
    """The longest that the next one waits, in seconds: 6 s after the first, and twice that with each."""
    return 6 * 2 ** (orders() - 1)


def page(root, host=PAGE):
    """The number of the certificate that it is served with, to a client that trusts this root."""
    c = http.client.HTTPSConnection(host, timeout=5)
    try:
        c.sock = ssl.create_default_context(cadata=root).wrap_socket(socket.create_connection((ADDRESS, 443), timeout=5), server_hostname=host)
        number = c.sock.getpeercert()["serialNumber"]
        c.request("GET", "/", headers={"Connection": "close"})
        r = c.getresponse()
        return r.status == 200 and r.read() == b"a page\n" and number
    except (OSError, http.client.HTTPException):
        return None
    finally:
        c.close()


class Asking:
    """A client that asks for the page without a pause, on a new connection each time."""

    def __init__(self, root):
        self.root, self.numbers, self.failed, self.count, self.over = root, [], 0, 0, threading.Event()
        self.thread = threading.Thread(target=self.ask)

    def ask(self):
        while not self.over.is_set():
            self.count += 1
            number = page(self.root)
            if not number:
                self.failed += 1
            elif number not in self.numbers:
                self.numbers.append(number)
            time.sleep(0.02)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.over.set()
        self.thread.join()


def run_it():
    print(f"outside: {machine()}, {run(os.environ['NAMED'], '-v', env=os.environ | {'LD_LIBRARY_PATH': os.environ.get('LIBS', '')}).stdout.strip()}")
    atexit.register(run, "ip", "link", "del", LINK)
    made = [run("ip", *a.split()) for a in (f"link add {LINK} type dummy", *(f"addr add {a}/32 dev {LINK}" for a in (SERVERS, ADDRESS, MOVED)), f"link set {LINK} up")]
    check("the addresses are given", all(m.returncode == 0 for m in made), [m.stderr for m in made])
    dns, between, trusted = named(), Between(), certified()
    empty, authority = zone(), Pebble()

    ngd = Ngd("--shorter-times", SHORTER)
    try:
        cases(ngd, between, trusted, dns, authority, empty)
    except Wrong:
        # What was told by then, and the authority's side of it.
        print("\n".join(str(d["facts"]) for d in ngd.rows("diagnosis").values() if d.get("state") == "open"), file=sys.stderr)
        print(open(fakes.path("pebble.log")).read()[-3000:], file=sys.stderr)
        raise


def cases(ngd, between, trusted, dns, authority, empty):
    node = Joined(ngd, fakes.BIN, RUNSC)

    def problem(name, code):
        """The facts of a code that is open."""
        d = ngd.rows("diagnosis").get(f"{name}/{code.lower()}", {})
        return d.get("state") == "open" and d["facts"]
    certificate = lambda: ngd.rows("certificate").get("home", {})
    records = lambda: {r["host"]: r["value"] for r in ngd.rows("dns_record").values()}
    route = lambda host: put("route", host.split(".")[0], host=host, to="page", port=8080, gateway="door", who="public")

    def domain(**more):
        fields = {"domain": DOMAIN, "records": "dns", "dns": "rfc2136", "credential": "zone-key", "dns_server": f"ns.{ZONE}", "dns_key_name": "nextgen", "zone": ZONE, "directory": DIRECTORY, "directory_root": trusted, "contact": f"ann@{ZONE}"}
        return put("domain", "home", **fields | more)
    image = f"example.test/image@sha256:{busybox_image(node)}"
    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "zone-key", "request_id": str(uuid.uuid4()), "set": {"value": base64.b64encode(TSIG.encode()).decode()}})
    ngd.apply(workload("page", image=image, command=["httpd", "-f", "-p", "[::]:8080", "-h", "/www"], ports=[{"port": 8080}], memory="64Mi"))

    print("1. a set-up that is wrong")
    ngd.refused("R0405", domain(dns_key_name=""))
    ngd.apply(domain(zone=""))
    for code in ("R0401", "R0410"):
        facts = soon(f"{code} is told", lambda: problem("home", code), 30)
        check("with the zone that it is in", f"in the zone {ZONE}" in facts["error"], facts)
    ngd.apply(domain(dns_key_name="another"))
    soon("a key that is not known is told", lambda: "no key named another" in (problem("home", "R0401") or {}).get("error", ""), 30)
    check("and no order was made, and nothing written", orders() == 0 and zone() == empty, (orders(), zone()))

    print("2. a certificate and a record")
    since = time.monotonic()
    ngd.apply(domain(), put("gateway", "door", node="one", address=ADDRESS, sign_in_host=LOGIN), route(PAGE))
    soon("the page is served", lambda: page(authority.root), 60)
    took = time.monotonic() - since
    soon("its name leads to the gateway, and not where the wildcard does", lambda: dig(PAGE) == [ADDRESS] and dig(LOGIN) == [ADDRESS])
    soon("both have a row", lambda: records() == {PAGE: ADDRESS, LOGIN: ADDRESS})
    soon("no problem is open", lambda: not problem("home", "R0401") and not problem("home", "R0402") and not problem("home", "R0410"))
    soon("the challenge is gone, and the order ended", lambda: dig(CHALLENGE, "TXT") == [] and certificate()["order"] == "")
    check("one order was made", orders() == 1, orders())
    since = time.monotonic()
    ngd.apply(route(f"more.{DOMAIN}"))
    soon("another route is served", lambda: page(authority.root, f"more.{DOMAIN}"))
    served = time.monotonic() - since
    soon("and has its record", lambda: dig(f"more.{DOMAIN}") == [ADDRESS])
    print(f"   domain, gateway and route declared at once: the page after {took:.1f} s; one more route: served after {served:.1f} s, its record after {time.monotonic() - since:.1f} s")

    print("3. a record that somebody else wrote")
    nsupdate(f"update add {SHOP} 60 A {FOREIGN}")
    ngd.apply(route(SHOP))
    soon("the route says so", lambda: problem("shop", "R0213") or dig(SHOP) != [FOREIGN], 40)
    time.sleep(3)
    check("it is as it was", dig(SHOP) == [FOREIGN] and dig(f"_nextgen.{SHOP}", "TXT") == [] and SHOP not in records(), (dig(SHOP), records()))
    facts = problem("shop", "R0213")
    check("and the route says what is there", facts and facts["holds"] == f"A {FOREIGN}" and facts["want"] == f"A {ADDRESS}", facts)
    nsupdate(f"update delete {SHOP} A")
    soon("once it is gone, the cluster writes its own", lambda: dig(SHOP) == [ADDRESS], 60)
    soon("and the route says nothing any more", lambda: not problem("shop", "R0213"), 60)
    nsupdate(f"update add {SHOP} 60 A {FOREIGN}")
    soon("one that comes beside ours is told", lambda: problem("shop", "R0213"), 60)
    ngd.apply(delete("route", "shop"))
    soon("and when the route goes, ours goes and theirs stays", lambda: dig(SHOP) == [FOREIGN] and SHOP not in records(), 30)
    check("with our mark", dig(f"_nextgen.{SHOP}", "TXT") == [])

    print("4. a gateway that moves")
    ngd.apply(put("gateway", "door", node="one", address=MOVED, sign_in_host=LOGIN))
    soon("its names lead there", lambda: dig(PAGE) == [MOVED] and dig(LOGIN) == [MOVED], 30)
    ngd.apply(put("gateway", "door", node="one", address=ADDRESS, sign_in_host=LOGIN))
    soon("and back", lambda: dig(PAGE) == [ADDRESS] and dig(LOGIN) == [ADDRESS], 30)
    soon("the page is served", lambda: page(authority.root), 30)

    print("5. renewals")
    before = orders()
    with Asking(authority.root) as client:
        soon("the certificate is renewed", lambda: len(client.numbers) > 1, GOOD_FOR)
        soon("and the order ended", lambda: certificate()["order"] == "")
    check("no request failed", not client.failed, (client.failed, client.count))
    check("each by one order", orders() - before == len(client.numbers) - 1, (before, orders(), client.numbers))
    soon("by the authority's advice", lambda: certificate()["renew_by"] == "ari")
    print(f"   {client.count} requests, none failed")

    print("6. the key lost, and ngd killed with an order open")
    folder, secret = fakes.path("store.secrets"), ngd.rows("secret")["tls-home"]["id"].replace("-", "")
    before, number = orders(), page(authority.root)
    ngd.process.kill()
    ngd.process.wait()
    for name in os.listdir(folder):
        if name.split(".")[1:2] == [secret]:
            os.remove(f"{folder}/{name}")
    ngd.start()
    soon("an order has its name in the store", lambda: certificate()["order"].startswith("https://"), 30)
    ngd.kill()
    soon("its values are in the zone", lambda: dig(CHALLENGE, "TXT"), 30)
    ngd.kill()
    soon("the next certificate is served", lambda: page(authority.root) not in (number, None, False), 60)
    soon("the order is ended, and its values are gone", lambda: certificate()["order"] == "" and dig(CHALLENGE, "TXT") == [])
    check("it was one order", orders() - before == 1, orders() - before)

    print("7. another authority, which refuses")
    between.blind, before, number = True, orders(), page(authority.root)
    print(f"   {before} orders so far")
    ngd.apply(domain(directory=OTHER))
    facts = soon("the refusal is told", lambda: problem("home", "R0402"), next_order() + 15)
    check("in the authority's words", facts["directory"] == OTHER and "TXT" in facts["error"], facts)
    print(f"   {facts['error']}")
    time.sleep(20)
    ngd.kill()
    time.sleep(2)
    made = orders() - before
    check("orders are asked for after a pause that grows, also by an ngd that was killed", 1 <= made <= 3, made)
    check("the old certificate is served", page(authority.root) == number)
    between.blind = False
    soon("the next is issued once it finds the values", lambda: page(authority.root) not in (number, None, False), next_order() + 30)
    soon("nothing is told any more, and nothing left", lambda: not problem("home", "R0402") and certificate()["order"] == "" and dig(CHALLENGE, "TXT") == [])
    print(f"   {made} orders while it refused")

    print("8. the authority and the name server stopped")
    dns.kill()
    authority.process.send_signal(signal.SIGSTOP)
    with Asking(authority.root) as client:
        facts = soon("the zone is told to be out of reach", lambda: problem("home", "R0410"), 40)
        time.sleep(5)
    check("what is served is served", not client.failed and len(client.numbers) == 1, (client.failed, client.count))
    print(f"   {client.count} requests, none failed: {facts['error']}")
    named()
    authority.process.send_signal(signal.SIGCONT)
    soon("the zone is changed again", lambda: not problem("home", "R0410"), 60)
    number = page(authority.root)
    soon("and the next certificate is issued", lambda: page(authority.root) not in (number, None, False), GOOD_FOR)

    print("9. the end")
    ngd.refused("P0410", delete("domain", "home"))
    ngd.apply(delete("route", "page"), delete("route", "more"), put("gateway", "door", node="one", address=ADDRESS))
    soon("the records are gone", lambda: not records(), 30)
    soon("with the order", lambda: certificate()["order"] == "", 60)
    ngd.apply(delete("domain", "home"))
    soon("the certificate is over", lambda: not certificate())
    foreign = f"{SHOP}. 60 IN A {FOREIGN}"
    check("the zone holds what it held, and what somebody else wrote", zone() == sorted([*empty, foreign]), zone())
    told = open(fakes.path("ngd.log")).read() + str(ngd.rows("diagnosis"))
    check("the credential is in no log and no diagnosis", TSIG not in told)
    kept = run("grep", "-rlF", TSIG, fakes.path("store"), folder)
    check("nor in the store", kept.returncode == 1, kept.stdout)


if __name__ == "__main__":
    fakes.main("OUTSIDE", run_it)

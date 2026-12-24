"""See ../provider.sh."""
import atexit, base64, http.client, json, os, secrets, socket, ssl, subprocess, sys, threading, time, urllib.parse, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from fakes import Wrong, check, soon, workload  # noqa: E402
from joined import Joined  # noqa: E402
from node import W, busybox_image, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
LINK, ADDRESS = "names0", "192.0.2.7"
DOMAIN = "home.internal"
FRIENDS, ANYONE, WIKI, LOGIN = (f"{n}.{DOMAIN}" for n in ("friends", "anyone", "wiki", "login"))
# The provider's machine: ngd asks none that is its own.
FAR, FAR_LINK, THERE = "provider-far", "provider1", "198.51.100.2"
ID = "id.example.test"
ISSUER = f"https://{ID}"
CLIENT, SECRET = "the gateway", "ng+&=/" + secrets.token_hex(12)
OWN = "/.nextgen/"


def put(kind, name, **fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def delete(kind, name):
    return {"op": "delete", "kind": kind, "name": name}


class Ngd(fakes.Ngd):
    """One that finds the provider by a hosts file of its own."""

    def start(self):
        with open(fakes.path("hosts"), "w") as f:
            f.write(f"127.0.0.1 localhost\n{THERE} {ID}\n")
        inside = f"mount --bind {fakes.path('hosts')} /etc/hosts && exec setpriv --reuid {fakes.USER} --regid {fakes.USER} --clear-groups \"$@\""
        args = ["--store", fakes.path("store"), "--listen", fakes.SERVER, "--tokens", fakes.path("tokens"), "--root-key", fakes.path("root-key"), *self.options]
        self.process = subprocess.Popen(["unshare", "-m", "sh", "-c", inside, "sh", self.program, *args], stdout=subprocess.PIPE, stderr=open(fakes.path("ngd.log"), "a"), text=True)
        fakes.RUNNING.append(self.process)
        line = self.process.stdout.readline()
        self.pin = line.split("authority ")[1].split(",")[0]


class Provider:
    """The stand-in, on a machine of its own, which is a network namespace."""

    def __init__(self):
        self.folder = fakes.path("provider")
        os.mkdir(self.folder, 0o700)
        openssl = lambda *a: check("openssl " + a[0], (done := run("openssl", *a, cwd=self.folder)).returncode == 0, done.stderr)
        openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-days", "2", "-subj", f"/CN={ID}", "-addext", f"subjectAltName=DNS:{ID}", "-addext", "basicConstraints=critical,CA:TRUE", "-keyout", "ca.key", "-out", "ca.pem")
        openssl("req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-subj", f"/CN={ID}", "-addext", f"subjectAltName=DNS:{ID}", "-keyout", "server.key", "-out", "server.csr")
        openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.pem", "-CAkey", "ca.key", "-CAcreateserial", "-days", "2", "-copy_extensions", "copyall", "-out", "server.pem")
        openssl("genrsa", "-out", "signs.key", "2048")
        self.ca = read(self.folder + "/ca.pem")
        self.says()
        atexit.register(self.gone)
        made = [run("ip", *a.split()) for a in (
            f"netns add {FAR}", f"link add {FAR_LINK} type veth peer name eth0 netns {FAR}", f"addr add 198.51.100.1/24 dev {FAR_LINK}", f"link set {FAR_LINK} up",
            f"-n {FAR} addr add {THERE}/24 dev eth0", f"-n {FAR} link set eth0 up",
        )]
        check("the provider's machine is made", all(m.returncode == 0 for m in made), [m.stderr for m in made])
        self.start()

    def gone(self):
        run("ip", "link", "del", FAR_LINK)
        run("ip", "netns", "del", FAR)

    def says(self, sub="7", name="ann", groups=("friends",), **more):
        """Who signs in there from now on, and what is wrong with the tokens it gives."""
        claims = {"sub": sub, "preferred_username": name, "groups": list(groups)}
        with open(self.folder + "/new", "w") as f:
            json.dump({"client": CLIENT, "secret": SECRET, "claims": claims, **more}, f)
        os.rename(self.folder + "/new", self.folder + "/says")

    def start(self):
        self.process = subprocess.Popen(["ip", "netns", "exec", FAR, sys.executable, "-I", HERE + "/provider_standin.py", self.folder, ISSUER, THERE, "443"], stdout=subprocess.PIPE, text=True)
        fakes.RUNNING.append(self.process)
        check("the provider answers", self.process.stdout.readline() == "ready\n")

    def stop(self):
        self.process.kill()
        self.process.wait()

    def told(self, path):
        """How often it was asked for a path."""
        return read(self.folder + "/told").splitlines().count(path)


class Browser:
    """It keeps each host's cookies and goes where it is sent. It trusts the cluster's root and the
    provider's, and leaves nothing unchecked."""

    def __init__(self, root, provider):
        self.trusts = ssl.create_default_context(cadata=root + provider.ca)
        self.cookies = {}

    def get(self, host, path="/"):
        """The status, where it sends the browser on to, and the page."""
        mine = self.cookies.setdefault(host, {})
        c = http.client.HTTPSConnection(host, timeout=45)
        c.sock = self.trusts.wrap_socket(socket.create_connection((THERE if host == ID else ADDRESS, 443), timeout=45), server_hostname=host)
        try:
            c.request("GET", path, headers={"Accept": "text/html", "Connection": "close", "X-Nextgen-User": "root", "X-Nextgen-Groups": "all"} | ({"Cookie": "; ".join(f"{k}={v}" for k, v in mine.items())} if mine else {}))
            r = c.getresponse()
            for line in r.headers.get_all("set-cookie", []):
                name, value = line.split(";")[0].split("=", 1)
                mine.pop(name, None)
                if "Max-Age=0" not in line:
                    mine[name] = value
            return r.status, r.headers["location"], r.read().decode()
        except http.client.HTTPException as e:
            raise OSError(repr(e))
        finally:
            c.close()

    def load(self, host, path="/", stop=None):
        """Goes on until there is a page, or until it would go to a path that begins with `stop`. Gives where
        it is, the status and the page; of a stop, the path."""
        for _ in range(12):
            status, to, body = self.get(host, path)
            if status == 429:
                # The gateway counts the sign-in pages of one address, and all of these have one.
                time.sleep(1)
            elif status in (302, 303):
                at = urllib.parse.urlsplit(to)
                check("a browser is sent on over TLS", at.scheme == "https", to)
                host, path = at.netloc, at.path + (f"?{at.query}" if at.query else "")
                if stop and path.startswith(stop):
                    return host, 0, path
            else:
                return host, status, body
        raise Wrong(f"a browser is sent round: {host}")


def run_it():
    ngd = Ngd()
    node = Joined(ngd, fakes.BIN, RUNSC)
    provider = Provider()
    print(f"provider: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}; the provider is a stand-in")

    def problem(code):
        d = ngd.rows("diagnosis").get(f"house/{code.lower()}", {})
        return d.get("state") == "open" and d["facts"]
    declared = lambda **more: put("identity_provider", "house", **{"issuer": ISSUER, "client_id": CLIENT, "client_secret": "client", "ca": provider.ca, "name_claim": "preferred_username", **more})
    live = lambda: ngd.call("GET", "/v1/sign-ins")["sign_ins"]
    end = lambda s, token=None: ngd.call("POST", "/v1/sign-in/end", {"id": s["id"], "request_id": str(uuid.uuid4())}, token)

    print("1. a provider is declared, and a person of its group is let in")
    atexit.register(run, "ip", "link", "del", LINK)
    check("the address is given", all(run("ip", *a.split()).returncode == 0 for a in (f"link add {LINK} type dummy", f"addr add {ADDRESS}/32 dev {LINK}", f"link set {LINK} up")))
    www = fakes.path("tree/www/cgi-bin")
    os.makedirs(www)
    with open(www + "/who", "w") as f:
        f.write("#!/bin/sh\necho 'Content-Type: text/plain'\necho\nenv | grep -i nextgen | sort\n")
    os.chmod(www + "/who", 0o755)
    image = f"example.test/image@sha256:{busybox_image(node, fakes.path('tree'))}"
    route = lambda host, **more: put("route", host.split(".")[0], host=host, to="page", port=8080, certificate="cluster", gateway="door", **more)
    friends, anyone = route(FRIENDS, who="signed-in", groups=["friends", "family"]), route(ANYONE, who="signed-in")
    ngd.apply(
        put("domain", "home", domain=DOMAIN, certificates="cluster"),
        put("gateway", "door", node="one", address=ADDRESS, sign_in_host=LOGIN),
        workload("page", image=image, command=["httpd", "-f", "-p", "[::]:8080", "-h", "/www"], ports=[{"port": 8080}], memory="64Mi"),
    )
    ngd.apply(anyone, route(WIKI))
    ngd.refused("R0210", friends)
    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "client", "request_id": str(uuid.uuid4()), "set": {"value": base64.b64encode(SECRET.encode()).decode()}})
    notes = {n["code"]: n["facts"] for n in ngd.call("POST", "/v1/plan", {"tenant": "root", "changeset": {"changes": [declared()]}})["notes"]}
    check("the plan says what to register there", notes["callback"]["url"] == f"https://{LOGIN}{OWN}sign-in/callback", notes)
    ngd.apply(declared(issuer=ISSUER + "/"))
    facts = soon("another issuer than is declared is told", lambda: problem("R0602"), 30)
    check("with both", (facts["found"], facts["declared"]) == (ISSUER, ISSUER + "/"), facts)
    ngd.apply(declared())
    soon("the provider's description is read", lambda: ngd.rows("provider_metadata").get("house", {}).get("issuer") == ISSUER, 30)
    soon("and nothing is wrong with it", lambda: not problem("R0602"))
    ngd.apply(friends)
    root = soon("there is a root", lambda: ngd.call("GET", "/v1/authority").get("root"), 30)["pem"]

    first = Browser(root, provider)

    def signs_in(b, host=FRIENDS):
        try:
            return b.load(host)
        except OSError:
            return None
    soon("a friend is let in", lambda: signs_in(first) == (FRIENDS, 200, "a page\n"), 60)
    one, = live()
    check("they are listed with their issuer, and as no person of the cluster", (one["person"], one["name"], one["issuer"]) == ("", "ann", ISSUER), one)
    seen = first.load(FRIENDS, "/cgi-bin/who")[2]
    check("the application is told who it is, and nothing that a client says of itself", "HTTP_X_NEXTGEN_USER=ann" in seen and ISSUER in seen and "root" not in seen and "all" not in seen, seen)
    check("one sign-in opens the next page", first.load(ANYONE) == (ANYONE, 200, "a page\n") and len(live()) == 1)
    at, status, body = first.load(WIKI)
    check("a page for members is not theirs, though they have a member's name", (at, status) == (LOGIN, 200) and 'id="code">' in body and "sign-in/provider" not in body, (at, status, body))

    print("2. groups")
    provider.says(sub="8", name="eve", groups=["others"])
    eve = Browser(root, provider)
    at, status, body = eve.load(FRIENDS)
    check("who is in no group of the page is signed in and not let in", (at, status) == (FRIENDS, 403) and "family" not in body, (at, status, body))
    check("a page for anyone who is signed in opens to them", eve.load(ANYONE)[1] == 200)
    provider.says(groups=[])
    check("a group that is taken away counts from the next sign-in", first.load(FRIENDS)[1] == 200)
    status, _, body = first.get(FRIENDS, OWN + "sign-out")
    check("who signs out is told of the provider", status == 200 and ISSUER + "/out" in body, (status, body))
    soon("that sign-in is over", lambda: one["id"] not in [s["id"] for s in live()])
    check("and then they are not let in", first.load(FRIENDS)[:2] == (FRIENDS, 403))
    check("nor by a code, which says so", ngd.call("POST", "/v1/sign-in/admit", {"code": "ABCDEFGH", "request_id": str(uuid.uuid4()), "plan": True}).get("not_for_groups") is True)

    print("3. tokens that sign nobody in")
    now, before = int(time.time()), {s["id"] for s in live()}
    wrong = {
        "for another client": {"wrong": {"aud": "another"}},
        "for another client beside ours": {"wrong": {"aud": [CLIENT, "another"], "azp": "another"}},
        "of another issuer": {"wrong": {"iss": "https://other.example.test"}},
        "that is late": {"wrong": {"iat": now - 200, "exp": now - 100}},
        "for another sign-in": {"wrong": {"nonce": "0" * 64}},
        "with no signature": {"alg": "none"},
        "with no subject": {"wrong": {"sub": ""}},
    }
    for what, how in wrong.items():
        provider.says(**how)
        b, asked = Browser(root, provider), provider.told("/token")
        at, status, body = b.load(FRIENDS)
        check(f"a token {what} is refused", (at, status) == (LOGIN, 403) and provider.told("/token") == asked + 1, (at, status, body))
        print(f"   {what}: {body.splitlines()[0]}")
    check("nobody is signed in by them", {s["id"] for s in live()} == before)

    provider.says()
    b, other = Browser(root, provider), Browser(root, provider)
    host, _, path = b.load(FRIENDS, stop=OWN + "sign-in/callback")
    other.load(FRIENDS, stop=OWN + "sign-in/callback")
    asked = provider.told("/token")
    check("what one browser brings back is refused from another", other.get(host, path)[0] == 400 and Browser(root, provider).get(host, path)[0] == 400)
    check("and is not taken to the provider", provider.told("/token") == asked)
    check("its own is let in", b.load(host, path) == (FRIENDS, 200, "a page\n"))
    check("once", b.get(host, path)[0] == 400 and provider.told("/token") == asked + 1)

    # A node that does not serve the gateway cannot have it sign anyone in.
    two = fakes.Node(ngd.join("two"), "k2", "delivers", "SignIn")
    check("a second node joins", "Welcome" in two.opening, two.opening)
    two.report()
    ident = lambda kind, name: ngd.call("GET", f"/v1/object?tenant=root&kind={kind}&name={name}")["id"].replace("-", "")
    two.send({"Exchange": {"ask": 5, "gateway": ident("gateway", "door"), "provider": ident("identity_provider", "house"), "code": b"code".hex(), "verifier": (b"v" * 43).hex(), "nonce": (b"n" * 16).hex()}})
    said = two.until("Exchanged")
    check("another node's ask is refused", said["ask"] == 5 and "No" in said["said"] and provider.told("/token") == asked + 1, said)
    two.close()

    print("4. a provider that is slow, and one that is away")
    provider.says(slow=6)
    slow, done = Browser(root, provider), []
    waits = threading.Thread(target=lambda: done.append(slow.load(FRIENDS)))
    asked = provider.told("/token")
    waits.start()
    soon("it is being asked", lambda: provider.told("/token") > asked)

    def by_code():
        """A browser that a person lets in by a code, and in how many seconds."""
        b = Browser(root, provider)
        at, status, body = b.load(ANYONE)
        check("a browser is shown a code, and the provider beside it", (at, status) == (LOGIN, 200) and "sign-in/provider?state=" in body, (at, status, body))
        since = time.monotonic()
        ngd.call("POST", "/v1/sign-in/admit", {"code": body.split('id="code">')[1].split("<")[0], "request_id": str(uuid.uuid4())})
        soon("the code lets it in", lambda: b.load(ANYONE) == (ANYONE, 200, "a page\n"), 5)
        return time.monotonic() - since
    took = by_code()
    check("the node's link carries all else meanwhile", not done and took < 3, (done, took))
    waits.join()
    check("and the slow one comes to its end", done == [(FRIENDS, 200, "a page\n")], done)
    print(f"   by a code while the provider took 6 s: in after {took * 1000:.0f} ms")

    b = Browser(root, provider)
    host, _, path = b.load(FRIENDS, stop=OWN + "sign-in/callback")
    provider.says()
    provider.stop()
    ngd.apply(declared(signed_in_for="2h"))
    facts = soon("that it cannot be read is told", lambda: problem("R0601"), 60)
    check("with what goes on", "go on with what it said before" in facts["state"], facts)
    at, status, body = b.load(host, path)
    check("who comes back from it meanwhile is told so", (at, status) == (LOGIN, 503) and "could not be reached" in body, (at, status, body))
    check("who was signed in is so still", slow.load(FRIENDS)[1] == 200)
    ngd.kill()
    check("also after a kill of the control plane", soon("ngd answers", live) and slow.load(FRIENDS)[1] == 200)
    # The agent finds its way back to it.
    soon("and a code lets people in", lambda: ngd.rows("node_facts"), 30)
    by_code()
    provider.start()
    ngd.apply(declared(signed_in_for="1h"))
    soon("it is read again", lambda: not problem("R0601"), 60)
    b = Browser(root, provider)
    check("and signs people in again", b.load(FRIENDS) == (FRIENDS, 200, "a page\n"))
    # An identity begins with its time, to the millisecond.
    last = max(live(), key=lambda s: s["id"])
    check("for as long as is declared", 3_590_000 <= last["ends"] - last["made"] <= 3_600_000, last)

    print("5. an end by the root, and by the provider's own")
    end(last)
    soon("a sign-in that the root ended opens nothing", lambda: b.get(FRIENDS)[0] == 302)
    ngd.refused("R0210", delete("identity_provider", "house"))
    ngd.apply(delete("route", "friends"))
    ngd.apply(delete("identity_provider", "house"))
    soon("nobody of the provider's is signed in any more", lambda: not [s for s in live() if s.get("issuer")])
    soon("nor let in", lambda: slow.load(ANYONE)[0] == LOGIN)

    gave = [line for line in read(provider.folder + "/gave").splitlines() if line]
    logs = {"ngd's": (fakes.path("ngd.log"), "did not come about"), "the agent's and the gateway's": (W + "/agent.log", "by the identity provider")}
    for whose, (at, tells) in logs.items():
        log = read(at)
        check(f"{whose} log tells of these sign-ins", tells in log, log[-2000:])
        check(f"no secret, code or token is in {whose} log", not [g for g in [SECRET, urllib.parse.quote_plus(SECRET), *gave, *(g.split(".")[1] for g in gave if g.count(".") == 2)] if g in log])
    print(f"   {len(gave)} codes and tokens were given, and none is in a log")


if __name__ == "__main__":
    fakes.main("PROVIDER", run_it)

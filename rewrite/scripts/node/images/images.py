"""The judge of images.sh. See there for what it shows."""
import base64, collections, hashlib, json, os, re, shutil, socket, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import compare, corpus, fetcher, layers, registry
from fetcher import both, folder, order, step, strays

WORK, CACHE, ADDRESS, PUBLIC = (os.environ[n] for n in ("WORK", "CACHE", "ADDRESS", "PUBLIC"))
PORT, OTHER = int(os.environ["PORT"]), int(os.environ["PORT"]) + 1
HERE = {"aarch64": "Arm64", "x86_64": "Amd64"}[os.uname().machine]
AWAY = {"Arm64": "Amd64", "Amd64": "Arm64"}[HERE]
HOW = {"certificates": f"{WORK}/tls/ca.pem", "hosts": f"{WORK}/hosts"}
START = int(time.time())
counts = collections.Counter()


def check(good, name, why=""):
    counts["ok" if good else "FAIL"] += 1
    if not good:
        print(f"FAIL  {name}: {why}", flush=True)
    return good


def section(title, since=[None, counts.copy()]):
    if since[0]:
        n = counts - since[1]
        print(f"{'FAIL' if n['FAIL'] else 'ok'}    {since[0]}: {n['ok']} of {n['ok'] + n['FAIL']}", flush=True)
    since[:] = title, counts.copy()


def reason(answer):
    """The one word that says what an answer is."""
    if "Failed" not in answer:
        return next(iter(answer))
    r = answer["Failed"]["reason"]
    if isinstance(r, str):
        return r
    (kind, inside), = r.items()
    return inside["what"] if kind == "ImageForm" else kind


def quiet(*command, **how):
    done = subprocess.run(command, capture_output=True, text=True, errors="replace", **how)
    return done.returncode, (done.stderr or done.stdout).strip()[-300:]


def must(*command):
    code, said = quiet(*command)
    if code:
        sys.exit(f"{' '.join(command[:4])}...: exit {code}: {said}")


def reference(source, name):
    """An image unpacked by umoci, from an OCI layout. Gives its folder, or None and what it said."""
    path = f"{WORK}/reference/{name}"
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    code, said = quiet("umoci", "unpack", "--image", source, path)
    return (f"{path}/rootfs", "") if code == 0 else (None, said)


def by_tar(made, name):
    """For the forms umoci does not know: one layer with no whiteout, unpacked by GNU tar."""
    path = f"{WORK}/reference/{name}"
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path)
    # Container tools pass over a header for all entries, which GNU tar would apply.
    body = made[0][1024:] if made[0][156:157] == b"g" else made[0]
    done = subprocess.run(["tar", "-x", "-p", "--same-owner", "-C", path], input=body, capture_output=True)
    return (path, "") if done.returncode == 0 else (None, done.stderr.decode()[-300:])


def layout(image):
    """An image of ours as an OCI layout."""
    path = f"{WORK}/layout"
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(f"{path}/blobs/sha256")
    image.write(f"{path}/blobs/sha256")
    entry = layers.named(layers.OCI + "manifest.v1+json", image.manifest, annotations={"org.opencontainers.image.ref.name": "x"})
    for name, body in ("oci-layout", {"imageLayoutVersion": "1.0.0"}), ("index.json", {"schemaVersion": 2, "manifests": [entry]}):
        with open(f"{path}/{name}", "wb") as f:
            f.write(layers.text(body))
    return f"{path}:x"


def compared(path, rootfs):
    """Mounts the image file as a node does, and compares it. Gives the number of entries and what differs."""
    where = f"{WORK}/mount"
    os.makedirs(where, exist_ok=True)
    must("mount", "-t", "erofs", "-o", "ro,loop", f"{path}/image.erofs", where)
    try:
        return compare.differences(where, rootfs, START)
    finally:
        must("umount", where)


def built(image, arch=HERE, most=None, memory="1G"):
    """Puts an image's blobs in a folder and builds it, with no registry."""
    path = folder("corpus")
    image.write(path)
    return path, step("build", path, order("a.test/x@sha256:" + image.digest, arch, most=most or 20 << 30), memory=memory)


def hostile():
    section("hostile layers and documents, each with its Reason and nothing left behind")
    cases = [(n, layers.Image(l, HERE), w) for n, l, w in corpus.hostile_layers()] + list(corpus.hostile_documents(HERE))
    # As the registry's own answer too: what is wrong in a document ends the pull.
    for name, image, want in cases:
        started = time.time()
        path, answer = built(image)
        took = time.time() - started
        check(reason(answer) == want, name, f"wanted {want}, got {json.dumps(answer)[:300]}")
        check(not os.path.exists(f"{path}/image.erofs") and not strays(path), name, f"left behind: {os.listdir(path)}")
        if took > 5:
            print(f"      {name}: {took:.0f} s")
    path, answer = built(layers.Image([layers.end(layers.entry(b"x", body=bytes(9 << 20)))], HERE), most=8 << 20)
    check(reason(answer) == "NoRoom", "9 MiB where 8 are allowed", answer)
    # What a layer claims or repeats is not held in memory: these are larger than what there is.
    for name, layer in corpus.greedy_layers():
        path, answer = built(layers.Image([layer], HERE), memory="128M")
        check(reason(answer) == "Layer", f"{name}, in 128 MiB of memory", json.dumps(answer)[:300])
    # "Hide all below" again and again over a wide tree: work that must not multiply.
    wide = layers.end(*[layers.raw(b"%d/%d/f" % (i % 100, i)) for i in range(60_000)])
    marks = layers.end(*[layers.raw(b".wh..wh..opq") for _ in range(100_000)])
    started = time.time()
    _, answer = built(layers.Image([wide, marks], HERE))
    check("Built" in answer and time.time() - started < 60, "100,000 opaque marks over 60,000 files", f"{answer} {time.time() - started:.0f} s")


def odd():
    section("what the format allows and few images have, against umoci")
    for name, made in corpus.odd_layers():
        image = layers.Image(made, HERE)
        path, answer = built(image)
        # This umoci reads no zstd: it is given the same layers in gzip.
        plain = layers.Image([l[1] if isinstance(l, tuple) else l for l in made], HERE)
        tar = "old sparse" in name or "header for all" in name
        rootfs, said = by_tar(made, "odd") if tar else reference(layout(plain), "odd")
        if not check("Built" in answer, name, answer) or not check(rootfs, name, f"umoci: {said}"):
            continue
        n, differ = compared(path, rootfs)
        check(not differ, name, "; ".join(differ[:6]))


def equal():
    section("two makings of one image are one file, and another image's is not")
    made = [layers.end(layers.entry(b"a", body=b"1" * 5000), layers.entry(b"b"), layers.entry(b"c/d", body=b"2"))]
    first, again, other = layers.Image(made, HERE), layers.Image(made, HERE), layers.Image([*made, layers.end()], HERE)
    files = []
    for image, name in (first, "a.test/x"), (again, "b.test/other/name"), (other, "a.test/x"):
        path = folder("equal")
        image.write(path)
        answer = step("build", path, order(f"{name}@sha256:{image.digest}", HERE))
        if not check("Built" in answer, name, answer):
            return
        with open(f"{path}/image.erofs", "rb") as f:
            files.append(f.read())
        check(hashlib.sha256(files[-1]).hexdigest() == answer["Built"]["sha256"], f"{name}: the hash it answers is the file's")
        time.sleep(1.1)  # a file system says to the second when it was made
    check(files[0] == files[1], "one image, made twice, a second apart and under two names")
    check(files[0] != files[2], "two images with the same files")

    section("a mkfs.erofs that is too old is refused by its version, and does nothing")
    for said, status in ("mkfs.erofs 1.7.1", 1), ("mkfs.erofs (erofs-utils) 1.9.3", 0), ("something else", 0), ("", 0):
        tools = f"{WORK}/old"
        os.makedirs(tools, exist_ok=True)
        with open(f"{tools}/mkfs.erofs", "w") as f:
            f.write(f'#!/bin/sh\n[ "$1" = -V ] || {{ : >used; exit 0; }}\necho "{said}"\nexit {status}\n')
        os.chmod(f"{tools}/mkfs.erofs", 0o755)
        path = folder("equal")
        first.write(path)
        before = sorted(os.listdir(path))
        answer = step("build", path, order(f"a.test/x@sha256:{first.digest}", HERE), tools=f"{tools}:{os.environ['TOOLS']}")
        detail = answer.get("Failed", {}).get("detail") or ""
        check(reason(answer) == "Internal" and "1.9.4 or later" in detail and said in detail, repr(said), json.dumps(answer))
        check(sorted(os.listdir(path)) == before, f"{said!r}: nothing is made", os.listdir(path))


def randoms():
    section("random images, against umoci")
    n = collections.Counter()
    for seed in range(int(os.environ["RANDOM_IMAGES"])):
        made = [layers.end(*entries) for entries in corpus.random_layers(seed)]
        image = layers.Image(made, HERE)
        path, answer = built(image)
        rootfs, said = reference(layout(image), "random")
        n[("ours builds" if "Built" in answer else "ours refuses") + (", umoci too" if ("Built" in answer) == bool(rootfs) else ", umoci does not")] += 1
        if "Built" in answer and rootfs:
            entries, differ = compared(path, rootfs)
            n["entries compared"] += entries
            check(not differ, f"seed {seed}", "; ".join(differ[:6]))
        else:
            check(("Built" in answer) == bool(rootfs), f"seed {seed}", f"ours {json.dumps(answer)[:200]}, umoci {said or 'unpacks it'}")
    print("      " + ", ".join(f"{k}: {v}" for k, v in sorted(n.items())))


def lies(reg):
    section("a registry that lies about each blob in turn")
    a, b = layers.end(layers.entry(b"a", body=b"1" * 3000)), layers.end(layers.entry(b"b", body=b"2" * 3000))
    image = layers.Image([a, b], HERE)
    top = layers.index(image.manifest, arch=layers.ARCH[HERE], kind="manifest")
    for body in [top, *image.documents()]:
        reg.put(body)
    digest = layers.sha(top)
    reg.tags["lies/x", "t"] = digest
    here = f"registry.test:{PORT}/lies/x"
    path = folder("lies")
    check("Built" in both(path, order(f"{here}@sha256:{digest}"), **HOW), "the image, told truly")
    whole = len(image.config) + sum(map(len, image.blobs))
    for most, wants in (whole, "Pulled"), (whole - 1, "NoRoom"):
        path = folder("lies")
        answer = step("pull", path, order(f"{here}@sha256:{digest}", most=most), **HOW)
        got = [n for n in os.listdir(path) if n in map(layers.sha, image.blobs)]
        check(reason(answer) == wants and len(got) == (2 if wants == "Pulled" else 0), f"blobs of {whole} bytes where {most} are allowed", f"{answer} {got}")

    kinds = {"index": top, "manifest": image.manifest, "config": image.config, "layer 1": image.blobs[0], "layer 2": image.blobs[1]}
    for name, body in kinds.items():
        flipped = bytes([body[0], body[1] ^ 1]) + body[2:]
        for lie, sent, wants in [
            ("one bit", flipped, {"ImageDigest"}),
            ("a byte short", body[:-1], {"ImageDigest", "ImageUnreachable"}),
            ("a byte more", body + b"\n", {"ImageDigest", "Size"}),
            ("another blob", kinds["layer 2" if name != "layer 2" else "layer 1"], {"ImageDigest", "Size", "ImageUnreachable"}),
            ("nothing", b"", {"ImageDigest", "ImageUnreachable"}),
            ("a gibibyte more", registry.endless, {"Size"}),
        ]:
            for tell in (True, False):
                reg.how["lies/x"] = registry.How(lies={layers.sha(body): sent}, tell_digest=tell)
                path = folder("lies")
                answer = step("pull", path, order(f"{here}@sha256:{digest}"), **HOW)
                wrong = [n for n in os.listdir(path) if n not in map(layers.sha, kinds.values())]
                check(reason(answer) in wants and not wrong, f"{name}, {lie}", f"{json.dumps(answer)[:300]} {wrong}")
    reg.how["lies/x"] = registry.How(lies={digest: top[:-1] + b" }"})
    check(reason(step("pull", folder("lies"), order(f"{here}:t"), **HOW)) == "ImageDigest", "a tag's document that is not what its header says")

    section("a folder changed between pull and build")
    del reg.how["lies/x"]
    for name, body in kinds.items():
        for lie, change in ("one bit", lambda b: b[:-1] + bytes([b[-1] ^ 1])), ("a byte more", lambda b: b + b"\n"), ("nothing", lambda b: b""):
            path = folder("lies")
            step("pull", path, order(f"{here}@sha256:{digest}"), **HOW)
            with open(f"{path}/{layers.sha(body)}", "wb") as f:
                f.write(change(body))
            answer = step("build", path, order(f"{here}@sha256:{digest}"))
            check(reason(answer) == "ImageDigest" and not os.path.exists(f"{path}/image.erofs"), f"{name}, {lie}", json.dumps(answer)[:300])
    # The lie that only the blob's own hash can catch: a gzip header's time, which changes no byte
    # of what is unpacked, so the config's hash of the layer still holds.
    path = folder("lies")
    step("pull", path, order(f"{here}@sha256:{digest}"), **HOW)
    blob = image.blobs[0]
    with open(f"{path}/{layers.sha(blob)}", "wb") as f:
        f.write(blob[:4] + b"\7" + blob[5:])
    answer = step("build", path, order(f"{here}@sha256:{digest}"))
    check(reason(answer) == "ImageDigest", "a gzip header's time", json.dumps(answer)[:200])

    section("a pull that broke off goes on, and what is there is checked again")
    path = folder("lies")
    reg.how["lies/x"] = registry.How(lies={layers.sha(image.blobs[1]): registry.late})
    step("pull", path, order(f"{here}@sha256:{digest}"), **HOW)
    kept = f"{path}/{layers.sha(blob)}"
    check(os.path.exists(kept), "the whole layer is kept")
    del reg.how["lies/x"], reg.log[:]
    check("Pulled" in step("pull", path, order(f"{here}@sha256:{digest}"), **HOW), "the second pull")
    check(not any(layers.sha(blob) in p for _, p, _ in reg.log), "the kept layer is not fetched again", reg.log)
    with open(kept, "r+b") as f:
        f.write(b"\0")
    check("Built" in both(path, order(f"{here}@sha256:{digest}"), **HOW), "a kept layer that was changed is fetched again")
    return f"lies/x@sha256:{digest}", digest


def private(reg, away, there):
    """`away` is another registry on the same address, `there` its name and port."""
    image, digest = private.image
    here = f"registry.test:{PORT}"
    said = []
    login = ("tester", registry.PASSWORD)

    def pull(name, how, login=login, fresh=True):
        reg.how[name] = how
        reg.how[""] = registry.How(auth=how.auth, realm=how.realm)
        for r in (reg, away):
            r.log.clear()
        answer = step("pull", folder("private"), order(f"{here}/{name}@sha256:{digest}", login=login), **HOW)
        said.append(json.dumps(answer))
        return answer

    section("a private registry")
    for auth in "Basic", "Bearer":
        check("Pulled" in pull("private/x", registry.How(auth=auth)), f"{auth}, the right password", said[-1])
        check(reason(pull("private/x", registry.How(auth=auth), None)) == "ImageAuth", f"{auth}, no login", said[-1])
        check(reason(pull("private/x", registry.How(auth=auth), ("tester", "wrong horse"))) == "ImageAuth", f"{auth}, a wrong password", said[-1])
    answer = pull("private/x", registry.How(auth="Bearer", realm=f"https://{there}/token"))
    check(reason(answer) == "ImageAuth" and not away.log, "a token asked for at another host: not one request goes there", f"{said[-1]} {away.log}")
    away.gives_tokens = True
    answer = pull("private/x", registry.How(auth="Bearer", realm=f"https://{there}/token"), None)
    check("Pulled" in answer and away.log and not any(a for _, _, a in away.log), "with no login, a token from another host", f"{said[-1]} {away.log}")
    for realm in f"https://127.0.0.1:{OTHER}/token", f"http://{there}/token", f"https://loop.test:{OTHER}/token":
        answer = pull("private/x", registry.How(auth="Bearer", realm=realm), None)
        check("Failed" in answer and not away.log, f"with no login, a token from {realm}", f"{said[-1]} {away.log}")
    away.gives_tokens = False
    for status, want in (403, "ImageAuth"), (404, "ImageNotFound"), (429, "ImageUnreachable"), (500, "ImageUnreachable"):
        check(reason(pull("private/x", registry.How(status=status))) == want, f"status {status}", said[-1])

    section("redirects")
    for auth in "Basic", "Bearer":
        to = registry.How(auth=auth, redirect=lambda name: f"https://{there}/elsewhere/{name}?X-Key=a-key-to-it")
        answer = pull("private/x", to)
        check("Pulled" in answer and len(away.log) >= 2, f"{auth}: blobs from another host", said[-1])
        check(any(a for _, _, a in reg.log) and not any(a for _, _, a in away.log), f"{auth}: no login goes there", away.log)
    for name, to in {
        "to this machine": "https://127.0.0.1:%d/x?X-Key=a-key-to-it" % OTHER,
        "to this machine by IPv6": "https://[::1]:%d/x" % OTHER,
        "to this machine by a name": f"https://loop.test:{OTHER}/x",
        "to a machine's own secrets": "https://169.254.169.254/latest/meta-data/",
        "to http": f"http://{there}/x",
        "to a file": "file:///etc/passwd",
        "in a ring": f"https://{here}/loop/",
    }.items():
        answer = pull("private/x", registry.How(auth="Basic", redirect=lambda _: to))
        check(reason(answer) == "ImageUnreachable" and not away.log, name, f"{said[-1]} {away.log}")
    check(reason(step("pull", folder("private"), order(f"127.0.0.1:{PORT}/private/x@sha256:{digest}", login=login), **HOW)) == "ImageUnreachable", "a registry on this machine itself")
    check(reason(step("pull", folder("private"), order(f"stranger.test:{PORT}/private/x@sha256:{digest}", login=login), **HOW)) == "ImageUnreachable", "a certificate for another name")

    section("a password is in no answer and in no log")
    _, log = quiet("journalctl", "--since", f"@{START}", "--no-pager", "-o", "cat")
    log = subprocess.run(["journalctl", "--since", f"@{START}", "--no-pager", "-o", "cat"], capture_output=True, text=True).stdout
    plain = base64.b64encode(f"tester:{registry.PASSWORD}".encode()).decode()
    for secret in registry.PASSWORD, registry.PASSWORD.encode().hex(), plain, registry.TOKEN, "a-key-to-it", "the server says a secret":
        check(not any(secret in s for s in said), f"{secret[:8]}... in an answer")
        check(secret not in log, f"{secret[:8]}... in the journal")


def unlisted(reg):
    """A tenant names an image, and the root lists no registry for it."""
    section("a registry that the root does not list")
    _, digest = private.image
    count = PORT + 2
    listener = socket.create_server(("::", count), family=socket.AF_INET6, dualstack_ipv6=True, backlog=64)
    came = []

    def is_roots(port):
        """An open connection from there is one of root's, so not the fetcher's: a virtual machine's
        own agent looks at each new listener."""
        for table in "tcp", "tcp6":
            with open(f"/proc/net/{table}") as f:
                for line in f.readlines()[1:]:
                    _, mine, other, state, _, _, _, uid, *_ = line.split()
                    if [int(x.split(":")[1], 16) for x in (mine, other)] == [port, count]:
                        return (state, uid) == ("01", "0")
        return False

    def hear():
        while True:
            conn, peer = listener.accept()
            if not is_roots(peer[1]):
                came.append(peer[0])
            conn.close()
    threading.Thread(target=hear, daemon=True).start()

    def ask(where, mode="pull", homes=(), **how):
        came.clear()
        answer = step(mode, folder("unlisted"), order(f"{where}@sha256:{digest}", **how), homes=homes, **HOW)
        time.sleep(0.1)
        return answer
    sentence = "this name has no public address, and the root lists no registry of this name"
    login = ("tester", registry.PASSWORD)
    # `show` says that the registry was away, and of each of these alike.
    end = lambda mode: "Away" if mode == "show" else "Failed"
    for host in ADDRESS, "registry.test", "127.0.0.1", "localhost", "loop.test", "six.test", "link.test", "169.254.169.254", "168.63.129.16", "10.255.255.1", "there-is-none.invalid":
        for how in {}, {"login": login}, {"mode": "show"}:
            answer = ask(f"{host}:{count}/private/x", private=False, **how)
            want = {end(how.get("mode")): {"reason": "ImageUnreachable", "detail": f"{host}: {sentence}"}}
            check(answer == want and not came, f"{host} {' '.join(how)}: the one sentence, and no connection", f"{answer} {came}")
    home = {"reason": "ImageUnreachable", "detail": f"home.test: {sentence}"}
    for mode in "pull", "show":
        answer = ask(f"home.test:{count}/private/x", mode=mode, homes=["2001:db8:77::"], private=False)
        check(answer == {end(mode): home} and not came, f"{mode}: a public IPv6 address of the home's own network: the one sentence, and no connection", f"{answer} {came}")
    answer = ask(f"home.test:{count}/private/x", homes=["2001:db8:78::"], private=False)
    check(sentence not in str(answer) and came, "one of another's network: the listener counts", f"{answer} {came}")
    answer = ask(f"registry.test:{count}/private/x")
    check(reason(answer) == "ImageUnreachable" and sentence not in str(answer) and came, "one that is listed: the listener counts, and what is wrong is said", f"{answer} {came}")
    answer = ask(f"loop.test:{count}/private/x")
    check(reason(answer) == "ImageUnreachable" and not came, "one that is listed, at this machine itself: no connection", f"{answer} {came}")

    there = registry.Registry(PUBLIC, PORT, f"{WORK}/tls/cert.pem", f"{WORK}/tls/key.pem")
    there.blobs = reg.blobs
    for host in "public.test", "both.test":
        check("Pulled" in ask(f"{host}:{PORT}/private/x", private=False), f"{host}: a public one needs no list")
    inside = f"registry.test:{count}"
    for name, how in {
        "sends a blob to a private name": registry.How(redirect=lambda _: f"https://{inside}/x"),
        "sends a blob to a private address": registry.How(redirect=lambda _: f"https://{ADDRESS}:{count}/x"),
        "has its tokens there": registry.How(auth="Bearer", realm=f"https://{inside}/token"),
        "has its tokens at this machine": registry.How(auth="Bearer", realm=f"https://127.0.0.1:{count}/token"),
    }.items():
        there.how = {"private/x": how, "": registry.How(auth=how.auth, realm=how.realm)}
        for listed in False, True:
            answer = ask(f"public.test:{PORT}/private/x", private=listed)
            check("Failed" in answer and not came, f"a public one, {'' if listed else 'not '}listed, that {name}: no connection", f"{answer} {came}")
    listener.close()


def cached(image, arch, reg):
    """Fetches a public image once with skopeo, bytes unchanged. Gives (the name it is served by, the
    tag's digest, the manifest's digest, skopeo's folder)."""
    name, tag = image.rsplit(":", 1)
    known = f"{CACHE}/{re.sub('[^a-z0-9.]+', '-', image)}"
    os.makedirs(CACHE, exist_ok=True)
    if not os.path.exists(f"{known}.top"):
        asked = subprocess.run(["skopeo", "inspect", "--raw", f"docker://{image}"], capture_output=True)
        if asked.returncode:
            sys.exit(f"skopeo: {image}: {asked.stderr.decode()[-300:]}")
        top = asked.stdout
        with open(f"{known}.new", "wb") as f:
            f.write(top)
        os.rename(f"{known}.new", f"{known}.top")
    top = open(f"{known}.top", "rb").read()
    digest = layers.sha(top)
    entries = json.loads(top).get("manifests")
    if entries:
        digest = next(m["digest"][7:] for m in entries if m["platform"]["os"] == "linux" and m["platform"]["architecture"] == layers.ARCH[arch] and m["platform"].get("variant") in (None, "", "v8"))
    path = f"{CACHE}/{digest}"
    if not os.path.exists(path):
        shutil.rmtree(f"{path}.new", ignore_errors=True)
        must("skopeo", "copy", "--quiet", "--preserve-digests", f"docker://{name}@sha256:{digest}", f"dir:{path}.new")
        os.rename(f"{path}.new", path)
    reg.tags[name, tag] = reg.put(top)
    with open(f"{path}/manifest.json", "rb") as f:
        assert reg.put(f.read()) == digest
    for blob in os.listdir(path):
        if re.fullmatch("[0-9a-f]{64}", blob):
            reg.put(f"{path}/{blob}")
    return name, layers.sha(top), digest, path


def in_gzip(source):
    """The same image with its zstd layers packed again in gzip, which umoci reads. The config, and
    so the hash of each layer unpacked, stays as it is."""
    with open(f"{source}/manifest.json", "rb") as f:
        manifest = json.load(f)
    if not any("zstd" in l["mediaType"] for l in manifest["layers"]):
        return source
    path = f"{WORK}/gzip"
    shutil.rmtree(path, ignore_errors=True)
    os.makedirs(path)
    shutil.copy(f"{source}/{manifest['config']['digest'][7:]}", path)
    for l in manifest["layers"]:
        subprocess.run(["bash", "-o", "pipefail", "-c", 'zstd -dcf "$0" | gzip -1 >"$1"', f"{source}/{l['digest'][7:]}", f"{path}/new"], check=True)
        with open(f"{path}/new", "rb") as f:
            name = hashlib.file_digest(f, "sha256").hexdigest()
        os.rename(f"{path}/new", f"{path}/{name}")
        l.update(mediaType=layers.OCI + "layer.v1.tar+gzip", digest=f"sha256:{name}", size=os.path.getsize(f"{path}/{name}"))
    with open(f"{path}/manifest.json", "wb") as f:
        f.write(layers.text(manifest))
    shutil.copy(f"{source}/version", path)
    return path


def unpacked(source, name):
    """The reference for an image in skopeo's folder."""
    source = in_gzip(source)
    where = f"{WORK}/layout-{name}"
    shutil.rmtree(where, ignore_errors=True)
    must("skopeo", "copy", "--quiet", f"dir:{source}", f"oci:{where}:x")
    rootfs, said = reference(f"{where}:x", name)
    shutil.rmtree(where)
    shutil.rmtree(f"{WORK}/gzip", ignore_errors=True)
    if not rootfs:
        sys.exit(f"umoci: {name}: {said}")
    return rootfs


def one(label, ref, arch, rootfs):
    path = folder("public")
    started = time.time()
    answer = both(path, order(ref, arch), **HOW)
    took = time.time() - started
    if not check("Built" in answer, label, json.dumps(answer)[:300]):
        return None
    n, differ = compared(path, rootfs)
    check(not differ and not strays(path), label, f"{len(differ)} differ: " + "; ".join(differ[:6]) + f" {strays(path)}")
    return n, took, answer["Built"]


def public(reg):
    images = [line.split() for line in open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "public.txt")) if line.strip() and line[0] != "#"]
    section(f"{len(images)} public images, against umoci")
    for image, *ways in images:
        arch = AWAY if "other" in ways else HERE
        name, top, digest, source = cached(image, arch, reg)
        rootfs = unpacked(source, "public")
        here = f"registry.test:{PORT}/{name}"
        kind = json.loads(reg.body(top)).get("mediaType", "")
        kind = "a Docker list" if "manifest.list" in kind else "an OCI index" if "index" in kind else "a manifest"
        done = one(image, f"{here}:{image.rsplit(':', 1)[1]}", arch, rootfs)
        if done:
            n, took, first = done
            check(first["manifest"] == digest, f"{image}: the manifest that ran")
            print(f"      {image} ({layers.ARCH[arch]}, {len(json.loads(reg.body(digest))['layers'])} layers, by the tag of {kind}): {n} entries equal, {first['bytes'] >> 20} MiB, {took:.1f} s")
        if "digest" in ways:
            for what, d in ("its index or list", top), ("its manifest", digest):
                again = one(f"{image} by {what}'s digest", f"{here}@sha256:{d}", arch, rootfs)
                check(again and again[2]["manifest"] == digest, f"{image} by {what}'s digest: the manifest that ran")
                check(done and again and again[2]["sha256"] == first["sha256"], f"{image} by {what}'s digest: the same file as by its tag")
        if "zstd" in ways:
            where = f"{WORK}/zstd"
            shutil.rmtree(where, ignore_errors=True)
            must("skopeo", "copy", "--quiet", "--dest-compress", "--dest-compress-format", "zstd", f"dir:{source}", f"dir:{where}")
            with open(f"{where}/manifest.json", "rb") as f:
                manifest = f.read()
            for blob in os.listdir(where):
                if re.fullmatch("[0-9a-f]{64}", blob):
                    reg.put(f"{where}/{blob}")
            magic = {reg.body(l["digest"][7:])[:4] for l in json.loads(manifest)["layers"]}
            check(magic == {b"\x28\xb5\x2f\xfd"}, f"{image}: every layer is zstd", magic)
            done = one(f"{image} in zstd", f"{here}@sha256:{reg.put(manifest)}", arch, rootfs)
            if done:
                print(f"      the same in zstd: {done[0]} entries equal, {done[1]:.1f} s")
        if "direct" in ways:
            done = one(f"{image} from its own registry", f"{name}@sha256:{top}", arch, rootfs)
            if done:
                print(f"      the same from its own registry: {done[1]:.1f} s")
        shutil.rmtree(os.path.dirname(rootfs))
        shutil.rmtree(f"{fetcher.FOLDERS}/public", ignore_errors=True)


def outside():
    section("nothing outside its folder")
    found = subprocess.run(["find", "/", "-xdev", "-user", fetcher.USER, "-not", "-path", f"{fetcher.FOLDERS}/*"], capture_output=True, text=True).stdout.split("\n")
    # /proc and /sys are other file systems; /dev/shm and /run too, so each is looked through by itself.
    for where in "/dev/shm", "/run", "/tmp":
        found += subprocess.run(["find", where, "-user", fetcher.USER, "-not", "-path", f"{fetcher.FOLDERS}/*"], capture_output=True, text=True).stdout.split("\n")
    check(not [f for f in found if f], "files of its user elsewhere", found)
    _, left = quiet("pgrep", "-u", fetcher.USER)
    check(not left, "processes of its user", left)


def main():
    parts = os.environ.get("PARTS", "hostile odd equal random lies public").split()
    reg = registry.Registry(ADDRESS, PORT, f"{WORK}/tls/cert.pem", f"{WORK}/tls/key.pem")
    away = registry.Registry(ADDRESS, OTHER, f"{WORK}/tls/cert.pem", f"{WORK}/tls/key.pem")
    away.blobs = reg.blobs
    if "hostile" in parts:
        hostile()
    if "odd" in parts:
        odd()
    if "equal" in parts:
        equal()
    if "random" in parts:
        randoms()
    if "lies" in parts:
        private.image = lies(reg)
        private(reg, away, f"blobs.test:{OTHER}")
        unlisted(reg)
    if "public" in parts:
        public(reg)
    outside()
    section(None)
    print(f"{counts['ok']} checks passed, {counts['FAIL']} failed")
    sys.exit(1 if counts["FAIL"] else 0)


main()

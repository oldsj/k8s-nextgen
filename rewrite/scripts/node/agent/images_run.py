"""See ../images-run.sh."""
import json, os, re, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from node import FIRST_USER, MB, RANGE, STATE, W, Checks, Node, machine, read, run  # noqa: E402

RUNSC = os.environ.get("RUNSC", "/usr/local/bin/runsc")
GB = 1 << 30
SMALL = """
#include <stdio.h>
#include <unistd.h>
int main(void) { printf("user %d group %d\\n", getuid(), getgid()); return 0; }
"""
env = lambda **all_: [{"name": k, "value": v} for k, v in all_.items()]
# What each is expected to do, and what it is given beyond its name: `answers` on a port, `ends` with
# a status, `says` something and goes on or not.
EXPECTED = {
    "library/alpine": dict(ends=0),
    "library/busybox": dict(ends=0),
    "library/nginx": dict(answers=80, path="/", has="Welcome to nginx"),
    "library/postgres": dict(answers=5432, given="a password", env=env(POSTGRES_PASSWORD="only-a-test"), root_bytes=GB),
    "library/redis": dict(answers=6379),
    "library/mariadb": dict(answers=3306, given="a password", env=env(MARIADB_ROOT_PASSWORD="only-a-test"), root_bytes=GB),
    "library/nextcloud": dict(answers=80, path="/status.php", has="installed", root_bytes=2 * GB),
    "library/traefik": dict(answers=80, path="/", has="404"),
    "library/eclipse-mosquitto": dict(answers=1883, given="a listener: alone it takes only local clients",
                                      file=("/mosquitto/config/mosquitto.conf", b"listener 1883 ::\nallow_anonymous true\n")),
    "library/node": dict(ends=0),
    "library/python": dict(ends=0),
    "vaultwarden/server": dict(answers=80, path="/alive", given="an IPv6 address to listen on", env=env(ROCKET_ADDRESS="::")),
    "grafana/grafana": dict(answers=3000, path="/api/health", has="ok"),
    "prometheus/prometheus": dict(answers=9090, path="/-/healthy", has="Healthy", given="an IPv6 address to listen on", command=[
        "/bin/prometheus", "--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus", "--web.listen-address=[::]:9090"]),
    "prometheus/node-exporter": dict(answers=9100, path="/metrics", has="node_"),
    "jetstack/cert-manager-controller": dict(says="KUBERNETES_SERVICE_HOST|kubeconfig|in-cluster", given="nothing: it needs a Kubernetes API"),
    "distroless/static-debian12": dict(ends=0, says="user 65532 group 65532", given="a program, since it holds none", program="/app"),
    "linuxserver/sonarr": dict(answers=8989, path="/ping", has="OK", root_bytes=GB),
    "home-assistant/home-assistant": dict(answers=8123, path="/manifest.json", has="Home Assistant", memory=GB, root_bytes=GB),
    "immich-app/immich-server": dict(says="database|ENOTFOUND|EAI_AGAIN|ECONNREFUSED", given="nothing: it needs a database", memory=GB),
}


def http(node, name, port, path):
    """The status and the body, whatever the status."""
    out = run("curl", "-gsS", "-m", "5", "-w", "\n%{http_code}", f"http://[{node.address(name)}]:{port}{path}")
    return out.stdout if out.returncode == 0 else ""


def main():
    cache = os.environ.get("CACHE")
    if len(sys.argv) < 2 or not cache:
        sys.exit("usage: CACHE=FOLDER images-run.sh BIN [WORD...]")
    ok = Checks("IMAGES-RUN")
    node = Node(sys.argv[1], RUNSC, images=cache + "/images")
    print(f"images-run: {machine()}, {run(RUNSC, '--version').stdout.splitlines()[0]}")
    with open(W + "/small.c", "w") as f:
        f.write(SMALL)
    subprocess.run(["gcc", "-static", "-Os", "-s", "-o", W + "/small", W + "/small.c"], check=True)
    # By what digest each is here, beside the images: the agent removes what it does not know among them.
    seen = json.loads(read(cache + "/seen.txt") or "{}")
    rows = []
    for line in open(HERE + "/../images/public.txt"):
        reference = line.split()[0] if line.strip() and not line.startswith("#") else ""
        if not reference or (sys.argv[2:] and not any(w in reference for w in sys.argv[2:])):
            continue
        repository, tag = reference.rsplit(":", 1)
        name = next((k for k in EXPECTED if repository.endswith(k)), None)
        if not name:
            ok.is_so(f"{reference} is in the list of images_run.py", False)
            continue
        want = dict(EXPECTED[name])
        at = {"Digest": seen[reference]} if reference in seen else {"Tag": tag}
        more = {k: want[k] for k in ("env", "root_bytes") if k in want}
        if "file" in want:
            more["files"] = [node.file(*want["file"])]
        if "program" in want:
            with open(W + "/small", "rb") as f:
                more["files"] = [node.file(want["program"], f.read(), 0o755)]
        command = [want["program"]] if "program" in want else want.get("command", ())
        node.put(name, {"Oci": {"repository": repository, "at": at}}, command, ports=[want["answers"]] if "answers" in want else [],
                 memory=want.get("memory", 512 * MB), lifecycle="Service" if "answers" in want else "Job", stop_grace_ms=10000, **more)
        asked = time.monotonic()
        node.set()
        logged = len(read(W + "/agent.log"))
        # A registry that is busy is asked again by the node, so that is no answer yet.
        failed = lambda: (lambda f: f if f and (f["reason"] != "ImageUnreachable" or time.monotonic() > asked + 600) else None)(node.failure(name))
        node.until(f"{reference} neither starts nor fails", lambda: node.executions(name, "Running") or node.ends_of(name) or failed(), 1800)
        here = time.monotonic()
        fetched = re.search(r"(\d+) bytes, fetched in (\d+) ms", read(W + "/agent.log")[logged:])
        what, holds, fault = "", False, failed()
        if fault:
            what = f"did not start: {fault}"
        elif "answers" in want:
            end = time.monotonic() + 180
            while time.monotonic() < end and not node.ready(name) and not node.ends_of(name):
                time.sleep(0.05)
            holds = bool(node.ready(name))
            took = time.monotonic() - here
            if holds and "path" in want:
                got = ""
                while time.monotonic() < end and not (holds := want.get("has", "\n200") in got):
                    got = http(node, name, want["answers"], want["path"])
                    time.sleep(0.2)
                took = time.monotonic() - here
            what = f"answers on {want['answers']} after {took:.1f} s" if holds else "does not answer"
        else:
            # A job. One that needs another program may also wait for it.
            end = time.monotonic() + 60
            says = lambda: b"".join([node.output(e["id"], "End")[1] for e in node.executions(name)] + [bytes.fromhex(e["last_output"]) for e in node.ends_of(name)]).decode(errors="replace")
            while time.monotonic() < end and not (node.ends_of(name) if "ends" in want else re.search(want["says"], says())):
                time.sleep(0.1)
            ended = node.ends_of(name)
            how = f"ended with {ended[0]['exit']}" if ended else "goes on"
            holds = ("ends" not in want or bool(ended) and ended[0]["exit"] == {"Code": want["ends"]}) and ("says" not in want or bool(re.search(want["says"], says())))
            what = how + (f", says {re.search('.*(' + want['says'] + ').*', says()).group(0).strip()[:110]!r}" if holds and "says" in want else "")
        if not fault:
            node.until(f"{reference}: no report names its image", lambda: any(e["image"] for e in node.executions(name)))
        ran = node.executions(name)
        words, users = {}, set()
        if ran and ran[0]["image"]:
            seen[reference] = ran[0]["image"]
            words = json.loads(read(f"{STATE}/images/{ran[0]['image']}.json"))
            for p in node.processes(ran[0]["id"]):
                users |= {(int(l.split()[1]) - FIRST_USER) // RANGE for l in read(f"/proc/{p}/status").splitlines() if l.startswith("Uid")}
        ok.is_so(f"{reference}: {what}", holds and len(users) <= 1 and min(users, default=0) >= 0,
                 "" if holds else "its output ends " + repr(node.output(ran[0]["id"], "End", 600)[1].decode(errors="replace")) if ran else users)
        user = words.get("config", {}).get("user", {})
        rows.append((reference, words.get("bytes", 0) // MB, f"{int(fetched[2]) / 1000:.1f}" if fetched else "kept", f"{user.get('uid')}:{user.get('gid')}",
                     want.get("given", "nothing" if "env" not in want else ""), what))
        node.drop(name)
        node.set()
        node.until(f"{reference} does not go", lambda: not node.executions(name), 60)
        with open(cache + "/seen.txt", "w") as f:
            json.dump(seen, f)
        print(f"        {time.monotonic() - asked:.0f} s in all", flush=True)
    print("\n| Image | MiB | Fetched in s | User | Given | What it did |\n|---|---|---|---|---|---|")
    for r in rows:
        print("| " + " | ".join(str(c) for c in r) + " |")
    ok.end()


main()

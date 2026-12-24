"""A private registry on a machine of its own beside the node, and what is found of its password."""
import atexit, os, re, subprocess, sys, threading

sys.path.append(os.path.dirname(os.path.abspath(__file__)) + "/../images")
import layers, registry  # noqa: E402
from node import PRIVATE, W, read, run  # noqa: E402

AWAY, HOME, BESIDE = "registry-of-ng", "192.0.2.10", "192.0.2.1"
NAME = "registry.test:25443"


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
            self.registry.blobs, self.registry.how, self.registry.tags = before.blobs, before.how, before.tags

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

    def image(self, says=b"for some\n"):
        """Puts a small image on it, as a repository of any name has it: it serves, and it has a file."""
        shell = open("/usr/bin/busybox", "rb").read()
        links = [layers.symlink(f"bin/{applet}".encode(), b"busybox") for applet in ("sh", "sleep", "cat", "mkdir", "head", "hexdump", "httpd")]
        entries = [layers.folder(b"bin"), layers.entry(b"bin/busybox", body=shell, mode=0o755), *links, layers.folder(b"tmp", mode=0o1777), layers.entry(b"private", body=says)]
        made = layers.Image([layers.end(*entries)], {"aarch64": "Arm64", "x86_64": "Amd64"}[os.uname().machine], {"Env": ["PATH=/bin"]})
        for body in made.documents():
            self.registry.put(body)
        return made


def holds(value):
    """The files of that memory with this value in them, plain or in hex."""
    return run("grep", "-rlF", "-e", value, "-e", value.encode().hex(), PRIVATE).stdout.split()

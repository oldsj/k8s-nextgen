"""A registry over TLS that does as it is told: it serves what it was given, asks for a password,
sends blobs to another host, and lies. It logs each request, so a test can see where a password went."""
import base64, http.server, json, os, ssl, threading, time

INDEX = "application/vnd.oci.image.index.v1+json"
PASSWORD = "correct horse, battery-staple"
TOKEN = "a-token-for-one-repository"


class How:
    """How one repository behaves."""

    def __init__(self, auth=None, realm=None, redirect=None, lies=None, status=None, tell_digest=True):
        self.auth = auth  # "Basic" or "Bearer"
        self.realm = realm  # another host to send for a token to
        self.redirect = redirect  # a blob's path -> where to send for it
        self.lies = lies or {}  # hex -> the body sent in its place, or a function of the handler
        self.status = status
        self.tell_digest = tell_digest


class Registry:
    def __init__(self, address, port, certificate, key):
        self.blobs, self.tags, self.how, self.log = {}, {}, {}, []
        self.gives_tokens = False  # to whoever asks with no login
        registry = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def do_GET(self):
                registry.answer(self)

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True

            def handle_error(self, *_):
                pass  # A client that hangs up is part of the test.

        self.server = Server((address, port), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificate, key)
        self.server.socket = context.wrap_socket(self.server.socket, server_side=True, do_handshake_on_connect=False)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def put(self, body):
        """Holds a blob: bytes, or the path of a file named by its SHA-256. Gives its hash in hex."""
        import hashlib

        name = os.path.basename(body) if isinstance(body, str) else hashlib.sha256(body).hexdigest()
        self.blobs[name] = body
        return name

    def body(self, name):
        found = self.blobs.get(name)
        return open(found, "rb").read() if isinstance(found, str) else found

    def answer(self, h):
        host = h.headers.get("Host", "")
        self.log.append((host, h.path, h.headers.get("Authorization")))
        path = h.path.split("?")[0]
        if path == "/token":
            want = "Basic " + base64.b64encode(f"tester:{PASSWORD}".encode()).decode()
            if self.gives_tokens and h.headers.get("Authorization") is None:
                return self.send(h, 200, json.dumps({"token": TOKEN}).encode())
            if h.headers.get("Authorization") != want:
                # What a server says may hold what it was sent.
                return self.send(h, 401, f"wrong: {h.headers.get('Authorization')} {PASSWORD}".encode())
            return self.send(h, 200, json.dumps({"token": TOKEN}).encode())
        if path.startswith("/elsewhere/"):  # where redirects of blobs lead
            return self.send(h, 200, self.body(path.split("/")[-1]) or b"")
        if path.startswith("/loop/"):
            return self.send(h, 307, b"", {"Location": f"{path}x"})
        parts = path.split("/")
        if path == "/v2/" or len(parts) < 5:
            how, name = self.how.get("", How()), ""
        else:
            name = "/".join(parts[2:-2])
            how = self.how.get(name, How())
        if how.auth:
            basic = "Basic " + base64.b64encode(f"tester:{PASSWORD}".encode()).decode()
            if h.headers.get("Authorization") != (basic if how.auth == "Basic" else f"Bearer {TOKEN}"):
                realm = how.realm or f"https://{host}/token"
                ask = 'Basic realm="x"' if how.auth == "Basic" else f'Bearer realm="{realm}",service="x",scope="repository:{name}:pull"'
                return self.send(h, 401, f'{{"errors":[{{"code":"UNAUTHORIZED","message":"{PASSWORD}"}}]}}'.encode(), {"WWW-Authenticate": ask})
        if not name:
            return self.send(h, 200, b"{}")
        if how.status:
            return self.send(h, how.status, b'{"errors":[{"code":"X","message":"the server says a secret"}]}')
        kind, ref = parts[-2:]
        hexed = ref.removeprefix("sha256:") if ref.startswith("sha256:") else self.tags.get((name, ref))
        body = self.body(hexed) if hexed else None
        if body is None:
            return self.send(h, 404, b'{"errors":[{"code":"MANIFEST_UNKNOWN","message":"x"}]}')
        if kind == "blobs" and how.redirect:
            return self.send(h, 307, b"", {"Location": how.redirect(hexed)})
        lie = how.lies.get(hexed)
        if callable(lie):
            return lie(h, body)
        headers = {"Docker-Content-Digest": f"sha256:{hexed}"} if how.tell_digest else {}
        if kind == "manifests":
            try:
                headers["Content-Type"] = json.loads(body).get("mediaType") or INDEX
            except (ValueError, AttributeError, RecursionError):
                headers["Content-Type"] = INDEX
        self.send(h, 200, body if lie is None else lie, headers)

    @staticmethod
    def send(h, status, body, headers=None):
        h.send_response(status)
        for name, value in {"Content-Length": str(len(body)), **(headers or {})}.items():
            h.send_header(name, value)
        h.end_headers()
        h.wfile.write(body)


def endless(h, body):
    """More bytes than were declared, for as long as anyone reads."""
    h.send_response(200)
    h.send_header("Connection", "close")
    h.end_headers()
    h.wfile.write(body)
    for _ in range(1 << 14):
        h.wfile.write(bytes(1 << 16))


def silent(h, body):
    """The first half, and then nothing."""
    h.send_response(200)
    h.send_header("Content-Length", str(len(body)))
    h.end_headers()
    h.wfile.write(body[: len(body) // 2])
    h.wfile.flush()
    time.sleep(60)


def late(h, body):
    """Nothing, when all else has had its time to arrive."""
    time.sleep(2)
    Registry.send(h, 200, b"")

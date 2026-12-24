"""An identity provider for ../provider.sh: OpenID Connect's code flow and no more. No real one is asked.

Usage: provider_standin.py FOLDER ISSUER ADDRESS PORT

It signs in whom `FOLDER/says` names, without asking. That file is read at every request, and may say what
its next tokens have in place of the right claims. It holds a client to the protocol: the code is good
once, for the client, the address and the PKCE challenge that it was asked with. `FOLDER/told` has each
request to it, and `FOLDER/gave` every code and token, which must be in no log of ours.
"""
import base64, hashlib, http.server, json, os, secrets, ssl, subprocess, sys, time, urllib.parse

FOLDER, ISSUER, ADDRESS, PORT = sys.argv[1:]
CODES = {}


def b64(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def says():
    with open(FOLDER + "/says") as f:
        return json.load(f)


def note(name, line):
    with open(f"{FOLDER}/{name}", "a") as f:
        f.write(line + "\n")


def token(asked):
    """What is said to be wrong of it is; all else is as it must be."""
    now, about = int(time.time()), says()
    claims = {"iss": ISSUER, "aud": about["client"], "exp": now + 300, "iat": now, "nonce": asked["nonce"], **about["claims"], **about.get("wrong", {})}
    head = {"alg": about.get("alg", "RS256"), "kid": "one"}
    signed = ".".join(b64(json.dumps(part).encode()) for part in (head, claims))
    if head["alg"] == "none":
        return signed + "."
    done = subprocess.run(["openssl", "dgst", "-sha256", "-sign", FOLDER + "/signs.key"], input=signed.encode(), capture_output=True, check=True)
    return f"{signed}.{b64(done.stdout)}"


def exchanged(form, login):
    """The status and the answer."""
    about, asked = says(), CODES.pop(form.get("code"), None)
    said = base64.b64decode(login.removeprefix("Basic ")).decode().split(":") if login else []
    if [urllib.parse.unquote_plus(part) for part in said] != [about["client"], about["secret"]]:
        return 401, {"error": "invalid_client"}
    challenge = b64(hashlib.sha256(form.get("code_verifier", "").encode()).digest())
    if not asked or (form.get("grant_type"), form.get("redirect_uri"), challenge) != ("authorization_code", asked["redirect_uri"], asked["code_challenge"]):
        return 400, {"error": "invalid_grant"}
    time.sleep(about.get("slow", 0))
    gives = token(asked)
    note("gave", gives)
    return 200, {"access_token": secrets.token_hex(16), "token_type": "Bearer", "id_token": gives}


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def answer(self, status, said, **headers):
        body = json.dumps(said).encode()
        self.send_response(status)
        for name, value in {"Content-Type": "application/json", "Content-Length": str(len(body)), **headers}.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        note("told", path)
        if path == "/.well-known/openid-configuration":
            self.answer(200, {
                "issuer": ISSUER, "authorization_endpoint": ISSUER + "/auth", "token_endpoint": ISSUER + "/token", "jwks_uri": ISSUER + "/keys", "end_session_endpoint": ISSUER + "/out",
                "response_types_supported": ["code"], "id_token_signing_alg_values_supported": ["RS256"], "code_challenge_methods_supported": ["S256"], "scopes_supported": ["openid", "groups"],
            })
        elif path == "/keys":
            n = subprocess.run(["openssl", "rsa", "-in", FOLDER + "/signs.key", "-modulus", "-noout"], capture_output=True, text=True, check=True).stdout.strip().split("=")[1]
            self.answer(200, {"keys": [{"kty": "RSA", "use": "sig", "kid": "one", "n": b64(bytes.fromhex(n)), "e": "AQAB"}]})
        elif path == "/auth":
            asked = dict(urllib.parse.parse_qsl(query, strict_parsing=True))
            right = asked["client_id"] == says()["client"] and asked["response_type"] == "code" and asked["code_challenge_method"] == "S256" and "openid" in asked["scope"].split()
            if not right:
                return self.answer(400, {"error": "invalid_request"})
            code = secrets.token_urlsafe(24)
            CODES[code] = asked
            note("gave", code)
            self.answer(302, {}, Location=asked["redirect_uri"] + "?" + urllib.parse.urlencode({"code": code, "state": asked["state"], "iss": ISSUER}))
        else:
            self.answer(404, {})

    def do_POST(self):
        note("told", self.path)
        form = dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers["Content-Length"])).decode()))
        self.answer(*(exchanged(form, self.headers["Authorization"]) if self.path == "/token" else (404, {})))


server = http.server.ThreadingHTTPServer((ADDRESS, int(PORT)), Handler)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(FOLDER + "/server.pem", FOLDER + "/server.key")
server.socket = tls.wrap_socket(server.socket, server_side=True)
print("ready", flush=True)
server.serve_forever()

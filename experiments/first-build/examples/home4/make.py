# Writes web.json from this folder: a stock unprivileged web server, its config as a declared
# file, and the site's six files (one of them binary) as declared files, with a route.
# Run: python3 -I examples/home4/make.py
# The route's host is web.ZONE; a script puts its own zone in place of ZONE.
import base64, json, os

HERE = os.path.dirname(os.path.abspath(__file__))
# The image as it comes: it runs as 101 and listens on 8080. Nothing is built.
IMAGE = "docker.io/nginxinc/nginx-unprivileged:1.30.6-alpine-slim"
SITE = "/usr/share/nginx/html"


def declared(path, name):
    """One element of the files field: text when the file is UTF-8 text, else base64."""
    with open(os.path.join(HERE, name), "rb") as f:
        b = f.read()
    try:
        if b"\0" not in b:
            return {"path": path, "text": b.decode("utf-8")}
    except UnicodeDecodeError:
        pass
    return {"path": path, "base64": base64.b64encode(b).decode()}


files = []
# The config is read by the server's own user only: mode 0440, owned by the process's user
# (the default, 101 here).
conf = declared("/etc/nginx/conf.d/default.conf", "default.conf")
conf["mode"] = "0440"
files.append(conf)
for name in sorted(n for n in os.listdir(os.path.join(HERE, "site")) if not n.startswith(".")):
    f = declared(SITE + "/" + name, "site/" + name)
    if name == "app.js":
        f["user"] = 0  # owned by root, readable by all: the server reads it and cannot change it
    files.append(f)

changes = [
    {"op": "put", "kind": "workload", "name": "web", "fields": {
        "image": IMAGE, "ports": [{"port": 8080}], "memory": "128Mi", "files": files}},
    {"op": "put", "kind": "route", "name": "web", "fields": {
        "host": "web.ZONE", "to": "web", "port": 8080, "who": "public"}},
]
with open(os.path.join(HERE, "web.json"), "w") as f:
    f.write('{"changes": [\n  ' + ",\n  ".join(json.dumps(c) for c in changes) + "]}\n")

# Writes app.json from app.sh, so the workload's command is readable as a file.
# Run: python3 -I examples/home3/make.py
import json, os

HERE = os.path.dirname(os.path.abspath(__file__))
IMAGE = "docker.io/library/postgres:17.12-alpine3.25"  # the image Postgres runs: nothing to build

with open(os.path.join(HERE, "app.sh")) as f:
    script = f.read()

changes = [
    # The app runs as its own user, 1000:1000, a number the image does not name. The password
    # file is owned by it, mode 0400 (a secret's user defaults to the process's). It calls pg
    # and nothing else, and declares no outside entry.
    {"op": "put", "kind": "workload", "name": "app", "fields": {
        "image": IMAGE, "user": "1000:1000", "command": ["sh", "-c", script],
        "ports": [{"port": 8080}], "calls": ["pg"], "memory": "64Mi",
        "secrets": [{"secret": "pg", "field": "password", "path": "/run/secrets/pg-password"}]}},
    # The route: a new name under the domain, and nothing else set for it.
    {"op": "put", "kind": "route", "name": "app", "fields": {
        "host": "app.ZONE", "to": "app", "port": 8080, "who": "signed-in"}},
]
with open(os.path.join(HERE, "app.json"), "w") as f:
    f.write('{"changes": [\n  ' + ",\n  ".join(json.dumps(c) for c in changes) + "]}\n")

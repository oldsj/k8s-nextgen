# Writes postgres.json and writer.json from the shell scripts beside it, so each workload's
# command is one of them, readable as a file. Run: python3 -I examples/postgres/make.py
import json, os

HERE = os.path.dirname(os.path.abspath(__file__))
IMAGE = "docker.io/library/postgres:17.12-alpine3.25"
# Every workload runs as the image's postgres user by number, 70:70 (its /etc/passwd), with no
# root step: the entrypoint sees it is not root and runs Postgres as it is. The node makes each
# pinned volume's root owned by it, and the password file is owned by it, mode 0400 (a secret's
# user defaults to the process's).
USER = "70:70"
SECRET = [{"secret": "pg", "field": "password", "path": "/run/secrets/pg-password"}]


def sh(name):
    with open(os.path.join(HERE, name)) as f:
        return ["sh", "-c", f.read()]


def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}


def write(name, changes):
    with open(os.path.join(HERE, name), "w") as f:
        f.write('{"changes": [\n  ' + ",\n  ".join(json.dumps(c) for c in changes) + "]}\n")


write("postgres.json", [
    put("volume", "pg-data", {"class": "pinned", "size": "512Mi"}),
    put("volume", "pg-dumps", {"class": "pinned", "size": "256Mi"}),
    put("workload", "pg", {
        "image": IMAGE, "user": USER, "command": sh("pg.sh"), "ports": [{"port": 5432}],
        "memory": "512Mi", "stop_grace": "30s", "ready_within": "60s",
        "env": {"POSTGRES_PASSWORD_FILE": "/run/secrets/pg-password", "POSTGRES_DB": "app"},
        "secrets": SECRET, "mounts": [{"volume": "pg-data", "path": "/var/lib/postgresql/data"}]}),
    put("workload", "pg-backup", {
        "image": IMAGE, "user": USER, "command": sh("backup.sh"), "calls": ["pg"], "memory": "512Mi",
        "env": {"DB": "app", "DUMP_EVERY": "86400", "TEST_EVERY": "604800", "KEEP": "7"},
        "secrets": SECRET, "mounts": [{"volume": "pg-dumps", "path": "/dumps"}]}),
])
write("writer.json", [
    put("workload", "pg-writer", {
        "image": IMAGE, "user": USER, "command": sh("writer.sh"), "calls": ["pg"], "memory": "64Mi",
        "secrets": SECRET}),
])

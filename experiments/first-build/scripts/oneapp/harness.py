"""harness.py: the harness's own reads and writes of the cluster for the walk (plans/one-application.md).
scripts/oneapp/walk.sh copies it to the node and runs it there as root; none of it is the walker's.

    python3 -I harness.py find HOST              where the application is, found from its route
    python3 -I harness.py reput KIND NAME TENANT [FIELD=JSON | -call:NAME | +call:NAME]...
                                                 a changeset (JSON, on stdout) that puts the object
                                                 back as it is now, with those changes
    python3 -I harness.py probe TENANT DB IMAGE DBUSER DBNAME SECRET
                                                 the job that tries the database's old password
    python3 -I harness.py values OUTDIR TENANT...
                                                 every version of every field of every secret in
                                                 those tenants, one file each in OUTDIR; prints
                                                 only how many
    python3 -I harness.py scan VALUESDIR DIR... [allow=TENANT/SECRET:PLACE]...
                                                 every file under each DIR that holds one of the
                                                 values: prints where, never what; a value of
                                                 SECRET in the file PLACE (DIR's own name, then
                                                 the path in it) is printed as allowed, not found

values leaves out a field that names an account (user, username, login, ...): a user name is not
a secret. scan leaves out a value shorter than 12 bytes, which would match by chance.

The tool is called as NX (default nextgen) with the words in NX_AT after each command, such as
"--dir /var/lib/nextgen/server"; the token is NEXTGEN_TOKEN's. Nothing a secret holds is printed.

find prints KEY=VALUE lines a shell can read: TENANT, ROUTE, SERVER (the route's workload), DB (the
server's call whose workload mounts a volume, else its first call), FILES and DBVOL (the volumes
each mounts), DBSECRET and DBFIELD (the secret both run, and the field the database reads), APPSECRET
(the server's other secret), DBUSER and DBNAME (the server's database user and name, read from its
environment by the names the application documents, else the database's POSTGRES_USER and
POSTGRES_DB, else postgres). A value that is not found is printed empty.

reput reads the object with get and writes it back whole, as a put must: it leaves out
secret_versions, which the store records (P0505), and a null value; it refuses an object with a
declared file, whose content the store holds (P0409), since the walk's declaration has none.
"""

import json
import os
import re
import subprocess
import sys

NX = os.environ.get("NX", "nextgen")
AT = os.environ.get("NX_AT", "").split()
NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
# A field that names an account, not a secret: never looked for (the storage's user, "cluster",
# matched by chance in the declaration's files and the storage's address in the first walk).
USERNAME = re.compile(r"^(?:user|username|user_name|login|account)$", re.I)
# A value shorter than this is not looked for: it would match by chance. Every value the walk's
# cluster generates is 32 characters, and the storage's password is 32 less any / + = removed.
MIN_SECRET = 12


def nx(*args, check=True):
    p = subprocess.run([NX, *args, *AT], capture_output=True, text=True)
    if check and p.returncode != 0:
        raise SystemExit("harness.py: nextgen %s: %s" % (" ".join(args[:3]), (p.stdout + p.stderr).strip().splitlines()[-1:] or ["no output"]))
    return p.stdout


def fields(kind, name, tenant):
    out = nx("get", kind, name, "--tenant", tenant)
    got, on = {}, False
    for ln in out.splitlines():
        if ln.strip() == "fields":
            on = True
            continue
        if on:
            m = re.match(r"^\s+\d+ (\S+)\s+(.*)$", ln)
            if not m:
                break
            got[m.group(1)] = json.loads(m.group(2))
    if not got:
        raise SystemExit("harness.py: no fields read for %s %s in %s" % (kind, name, tenant))
    return got


def tenants():
    out = ["root"]
    for parent in ("root",):
        for ln in nx("list", "tenant", "--tenant", parent, check=False).splitlines():
            w = ln.split()
            if w and NAME.match(w[0]):
                child = parent + "/" + w[0]
                out.append(child)
                for ln2 in nx("list", "tenant", "--tenant", child, check=False).splitlines():
                    w2 = ln2.split()
                    if w2 and NAME.match(w2[0]):
                        out.append(child + "/" + w2[0])
    return out


def names(kind, tenant):
    return [ln.split()[0] for ln in nx("list", kind, "--tenant", tenant, check=False).splitlines() if ln.split() and NAME.match(ln.split()[0])]


def find(host):
    r = dict.fromkeys(["TENANT", "ROUTE", "SERVER", "DB", "FILES", "DBVOL", "DBSECRET", "DBFIELD", "APPSECRET", "DBUSER", "DBNAME"], "")
    for t in tenants():
        for rt in names("route", t):
            f = fields("route", rt, t)
            if f.get("host") == host:
                r["TENANT"], r["ROUTE"] = t, rt
                to = f.get("to")
                r["SERVER"] = to[0] if isinstance(to, list) else (to or "")
                break
        if r["TENANT"]:
            break
    if r["SERVER"]:
        t = r["TENANT"]
        s = fields("workload", r["SERVER"], t)
        mounts = s.get("mounts") or []
        r["FILES"] = mounts[0]["volume"] if mounts else ""
        dbs = s.get("calls") or []
        dbf = {}
        for c in dbs:
            try:
                f = fields("workload", c, t)
            except SystemExit:
                continue
            if f.get("mounts"):
                r["DB"], dbf = c, f
                break
        if not r["DB"] and dbs:
            r["DB"] = dbs[0]
            try:
                dbf = fields("workload", dbs[0], t)
            except SystemExit:
                dbf = {}
        if dbf.get("mounts"):
            r["DBVOL"] = dbf["mounts"][0]["volume"]
        ssec = {x["secret"]: x for x in (s.get("secrets") or [])}
        dsec = {x["secret"]: x for x in (dbf.get("secrets") or [])}
        both = [n for n in ssec if n in dsec]
        if both:
            r["DBSECRET"], r["DBFIELD"] = both[0], dsec[both[0]].get("field", "")
        rest = [n for n in ssec if n not in dsec]
        r["APPSECRET"] = rest[0] if rest else ""
        se, de = s.get("env") or {}, dbf.get("env") or {}
        r["DBUSER"] = se.get("VIKUNJA_DATABASE_USER") or de.get("POSTGRES_USER") or "postgres"
        r["DBNAME"] = se.get("VIKUNJA_DATABASE_DATABASE") or de.get("POSTGRES_DB") or r["DBUSER"]
    for k, v in r.items():
        if v and not NAME.match(v):
            v = ""
        print("%s=%s" % (k, v))
    return 0 if r["SERVER"] else 1


def reput(kind, name, tenant, ops):
    f = fields(kind, name, tenant)
    f.pop("secret_versions", None)
    if f.get("files"):
        raise SystemExit("harness.py: %s %s declares files, whose content the store holds: not put back" % (kind, name))
    f.pop("files", None)
    for k in [k for k, v in f.items() if v is None]:
        del f[k]
    for op in ops:
        if op.startswith("-call:"):
            f["calls"] = [c for c in f.get("calls") or [] if c != op[6:]]
        elif op.startswith("+call:"):
            if op[6:] not in (f.get("calls") or []):
                f["calls"] = (f.get("calls") or []) + [op[6:]]
        elif "=" in op:
            k, v = op.split("=", 1)
            f[k] = json.loads(v)
        else:
            raise SystemExit("harness.py: reput: %r is not FIELD=JSON, -call:NAME or +call:NAME" % op)
    json.dump({"changes": [{"op": "put", "kind": kind, "name": name, "fields": f}]}, sys.stdout, indent=1)
    print()
    return 0


def probe(tenant, db, image, dbuser, dbname, secret):
    for v in (tenant, db, dbuser, dbname, secret):
        if not NAME.match(v):
            raise SystemExit("harness.py: probe: %r is not a name" % v)
    # The old password is read from its file inside the instance; psql's own words say why it
    # failed, and they never hold the password. The job always exits 0 so that it ends once.
    sh = ("out=$(PGPASSWORD=\"$(cat /run/secrets/old)\" psql -w -h %s -U %s -d %s -tAc 'select 1' 2>&1); rc=$?; "
          "if [ $rc = 0 ]; then echo 'probe: the old password was ACCEPTED'; "
          "elif printf '%%s' \"$out\" | grep -q 'password authentication failed'; then echo 'probe: the old password was refused'; "
          "else echo \"probe: no answer: $(printf '%%s' \"$out\" | head -1)\"; fi" % (db, dbuser, dbname))
    ch = {"changes": [{"op": "put", "kind": "workload", "name": "oneapp-probe", "fields": {
        "image": image, "lifecycle": "job", "user": "70:70", "memory": "128Mi", "calls": [db],
        "command": ["sh", "-c", sh],
        "secrets": [{"secret": secret, "field": "password", "path": "/run/secrets/old", "mode": "0400"}]}}]}
    json.dump(ch, sys.stdout, indent=1)
    print()
    return 0


def values(outdir, tenants_):
    os.makedirs(outdir, mode=0o700, exist_ok=True)
    n = 0
    for t in tenants_:
        try:
            listed = json.loads(nx("secret", "list", "--tenant", t, "--json"))
        except (SystemExit, ValueError):
            continue
        for s in listed or []:
            try:
                show = json.loads(nx("secret", "show", s["name"], "--tenant", t, "--json"))
            except (SystemExit, ValueError):
                continue
            for v in show.get("versions") or []:
                for fld in v.get("fields") or []:
                    if USERNAME.match(fld):
                        continue  # a user name is not a secret, and a short one matches by chance
                    p = subprocess.run([NX, "secret", "reveal", s["name"], fld, "--tenant", t, "--version", str(v["n"]), *AT], capture_output=True)
                    if p.returncode != 0 or not p.stdout:
                        continue
                    val = p.stdout[:-1] if p.stdout.endswith(b"\n") else p.stdout
                    label = "%s/%s field %s v%d" % (t, s["name"], fld, v["n"])
                    fn = os.path.join(outdir, "%04d" % n)
                    with open(os.open(fn, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
                        f.write(val)
                    with open(fn + ".label", "w") as f:
                        f.write(label)
                    n += 1
    print("values: %d secret values set aside (none printed)" % n)
    return 0


def scan(valdir, args):
    dirs = [a for a in args if not a.startswith("allow=")]
    # allow=SECRET:PLACE: the values of the secret SECRET (TENANT/NAME) are allowed in the file
    # PLACE, written as the scan prints a place (the folder's own name, then the path in it).
    allow = []
    for a in args:
        if a.startswith("allow="):
            sec, _, place = a[6:].partition(":")
            allow.append((sec + " ", place))
    vals = []
    for fn in sorted(os.listdir(valdir)):
        if fn.endswith(".label"):
            continue
        v = open(os.path.join(valdir, fn), "rb").read()
        if len(v) >= MIN_SECRET:
            vals.append((open(os.path.join(valdir, fn + ".label")).read().strip(), v))
    found = allowed = 0
    for d in dirs:
        for root, _, files in os.walk(d):
            for name in files:
                p = os.path.join(root, name)
                try:
                    if not os.path.isfile(p) or os.path.islink(p) or os.path.getsize(p) > 64 << 20:
                        continue
                    data = open(p, "rb").read()
                except OSError:
                    continue
                place = os.path.join(os.path.basename(d.rstrip("/")), os.path.relpath(p, d))
                for label, v in vals:
                    i = data.find(v)
                    if i < 0:
                        continue
                    line = data.count(b"\n", 0, i) + 1
                    if any(label.startswith(sec) and place == pl for sec, pl in allow):
                        allowed += 1
                        print("allowed %s in %s, line %d: the storage's credential, where it was handed over or where the page says to copy it" % (label, place, line))
                    else:
                        found += 1
                        print("found %s in %s, line %d" % (label, place, line))
    print("scan: %d values looked for in %d places; %d found; %d allowed" % (len(vals), len(dirs), found, allowed))
    return 0


def main():
    a = sys.argv[1:]
    if len(a) == 2 and a[0] == "find":
        return find(a[1])
    if len(a) >= 4 and a[0] == "reput":
        return reput(a[1], a[2], a[3], a[4:])
    if len(a) == 7 and a[0] == "probe":
        return probe(*a[1:])
    if len(a) >= 3 and a[0] == "values":
        return values(a[1], a[2:])
    if len(a) >= 3 and a[0] == "scan":
        return scan(a[1], a[2:])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())

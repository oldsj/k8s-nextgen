# dump.py DB OUT: the schema of the SQLite database DB, then every table's rows, sorted, one a
# line, written to OUT. Each table gets a line with its row count and the start of a SHA-256 of
# its rows, so two dumps compare with diff. DB is opened read-only: as immutable when it has no
# write-ahead log left, or an empty one, as after a clean stop; through its log otherwise.
import hashlib
import os
import pathlib
import sqlite3
import sys

path = pathlib.Path(sys.argv[1]).resolve()
wal = str(path) + "-wal"
mode = "mode=ro" if os.path.exists(wal) and os.path.getsize(wal) > 0 else "mode=ro&immutable=1"
db = sqlite3.connect(path.as_uri() + "?" + mode, uri=True)
out = open(sys.argv[2], "w")
for name, sql in db.execute(
    "select name, sql from sqlite_schema where name not like 'sqlite_%' order by name"
):
    out.write("SCHEMA %s %s\n" % (name, " ".join((sql or "").split())))
tabs = [
    r[0]
    for r in db.execute(
        "select name from sqlite_schema where type='table' and name not like 'sqlite_%' order by name"
    )
]
for t in tabs:
    rows = sorted(
        repr(tuple(bytes(c).hex() if isinstance(c, (bytes, memoryview)) else c for c in r))
        for r in db.execute('select * from "%s"' % t)
    )
    h = hashlib.sha256("\n".join(rows).encode()).hexdigest()[:16]
    out.write("TABLE %s rows=%d sha=%s\n" % (t, len(rows), h))
    for r in rows:
        out.write("%s %s\n" % (t, r))

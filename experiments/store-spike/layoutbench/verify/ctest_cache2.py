# Does a commit by another connection empty the reader's cache in C SQLite? Time a full scan warm,
# after a commit, and the free of the cache (the first tiny query after the commit).
import sqlite3, time, sys
p = sys.argv[1]
w = sqlite3.connect(p, isolation_level=None); w.execute("create table if not exists vb_meta(k text primary key, v int)")
r = sqlite3.connect(p, isolation_level=None); r.execute("pragma cache_size=-1048576")
q = "select count(*), sum(length(pad)) from instance"
def t(sql):
    s = time.perf_counter(); r.execute(sql).fetchall(); return round((time.perf_counter()-s)*1000, 2)
print("sqlite", sqlite3.sqlite_version)
for i in range(3):
    print("scan cold-ish", t(q), "warm", t(q), "warm", t(q))
    w.execute("insert into vb_meta values('x',1) on conflict(k) do update set v=v+1")
    print("  after commit: tiny query", t("select 1 from vb_meta limit 1"), "then scan", t(q))

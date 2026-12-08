# First read after another connection's commit, C SQLite (Python sqlite3), by reader cache size.
import sqlite3, time, sys
p = sys.argv[1]
w = sqlite3.connect(p, isolation_level=None)
w.execute("create table if not exists vb_meta(k text primary key, v int)")
print("sqlite", sqlite3.sqlite_version)
for kib in (2000, 65536, 262144, 1048576):
    r = sqlite3.connect(p, isolation_level=None); r.execute(f"pragma cache_size=-{kib}")
    tabs = [x[0] for x in r.execute("select name from sqlite_schema where type in ('table','index') and name not like 'sqlite_%'")]
    firsts = []
    for i in range(4):
        r.execute("begin")
        for t in tabs:
            try: r.execute(f'select count(*) from (select * from "{t}")').fetchall()
            except Exception: pass
        r.execute("commit")
        w.execute("insert into vb_meta values('x',1) on conflict(k) do update set v=v+1")
        t = time.perf_counter(); r.execute("select 1 from vb_meta limit 1").fetchall(); firsts.append((time.perf_counter()-t)*1000)
    print(f"reader cache {kib} KiB: first query after a commit ms", [round(x,2) for x in firsts])
    r.close()

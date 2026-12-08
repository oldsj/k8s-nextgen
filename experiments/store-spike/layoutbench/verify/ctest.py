import sqlite3, time, threading, sys
p = sys.argv[1]
print("sqlite", sqlite3.sqlite_version)
def openq():
    t = time.perf_counter(); c = sqlite3.connect(p, isolation_level=None, check_same_thread=False)
    c.execute('select * from kind00000 where id=?', ('o1',)).fetchall(); return c, (time.perf_counter()-t)*1000
ts = [openq()[1] for _ in range(5)]; print("open+first query ms", sorted(ts)[2])
w = sqlite3.connect(p, isolation_level=None)
readers = [openq()[0] for _ in range(8)]
for i in range(3):
    t = time.perf_counter(); w.execute('begin immediate'); w.execute(f'alter table k_kind00001_r1 add column cx{i} text'); w.execute('commit'); print("alter tx ms", round((time.perf_counter()-t)*1000,1))
    t = time.perf_counter(); readers[0].execute('select * from kind00000 where id=?', ('o1',)).fetchall(); print(" one reader after DDL ms", round((time.perf_counter()-t)*1000,1))
w.execute('begin immediate'); w.execute('alter table k_kind00001_r1 add column cz text'); w.execute('commit')
res = []
def rd(c):
    t = time.perf_counter(); c.execute('select * from kind00000 where id=?', ('o1',)).fetchall(); res.append((time.perf_counter()-t)*1000)
th = [threading.Thread(target=rd, args=(c,)) for c in readers[1:]]
t = time.perf_counter(); [x.start() for x in th]; [x.join() for x in th]
print("7 readers concurrently after DDL: each ms", [round(x) for x in sorted(res)], "wall", round((time.perf_counter()-t)*1000))

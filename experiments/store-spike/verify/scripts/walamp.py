#!/usr/bin/env python3
"""WAL pages written per decision, by batch size and index set. Same schema and row shape as the harness apply.
usage: walamp.py SEED.db WORKDIR   (copies the seed, applies decisions with autocheckpoint off, reads the WAL frame count)"""
import sqlite3, shutil, sys, random, os, string
seed, wd = sys.argv[1], sys.argv[2]
os.makedirs(wd, exist_ok=True)
def facts(r): return '{"pad":"' + ''.join(r.choice('0123456789abcdef') for _ in range(690)) + '"}'
def run(batch, variant, n=4000, page=None):
    db = os.path.join(wd, 'w.db')
    for s in ('', '-wal', '-shm'):
        if os.path.exists(db + s): os.remove(db + s)
    if page:
        src = sqlite3.connect(seed); src.execute(f"VACUUM INTO '{db}.tmp'"); src.close()
        c = sqlite3.connect(db + '.tmp', isolation_level=None); c.execute(f'PRAGMA page_size={page}'); c.execute('PRAGMA journal_mode=DELETE'); c.execute('VACUUM'); c.close()
        os.rename(db + '.tmp', db)
    else:
        shutil.copy(seed, db)
    c = sqlite3.connect(db, isolation_level=None)
    c.execute('PRAGMA journal_mode=WAL'); c.execute('PRAGMA synchronous=NORMAL'); c.execute('PRAGMA wal_autocheckpoint=0'); c.execute('PRAGMA cache_size=-1048576')
    c.execute('CREATE TABLE IF NOT EXISTS h_instance_r1_p0001(id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, PRIMARY KEY(id, rev))')
    if variant in ('full',):
        c.execute('CREATE INDEX IF NOT EXISTS h1_tr ON h_instance_r1_p0001(tenant, rev)')
    if variant == 'noidx':  # no secondary indexes on the current table, history without the tenant index
        for ix in ('k_instance_r1_tenant', 'k_instance_r1_node', 'k_instance_r1_workload'):
            c.execute(f'DROP INDEX IF EXISTS {ix}')
    if variant == 'hist-append':  # history keyed by revision (append-only), no other history index
        c.execute('DROP TABLE h_instance_r1_p0001')
        c.execute('CREATE TABLE h_instance_r1_p0001(rev INTEGER PRIMARY KEY, id TEXT, tenant TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT)')
    c.execute('SELECT count(*) FROM k_instance_r1 INDEXED BY k_instance_r1_tenant WHERE tenant > ""') if variant != 'noidx' else None
    c.execute('PRAGMA wal_checkpoint(TRUNCATE)')
    r = random.Random(1); fp = [facts(r) for _ in range(64)]
    rev = 1
    for b0 in range(0, n, batch):
        c.execute('BEGIN')
        for _ in range(batch):
            i = r.randrange(150000); w = i % 10000; t = f't-{w % 50:03d}'; req = f'd-1-{rev}'
            row = (f'i-{i:06d}', rev, t, f'w-{w:05d}', f'n-{r.randrange(5000):05d}', 250, 512, 'placement', fp[r.randrange(64)], 'scheduler', req)
            c.execute('INSERT OR IGNORE INTO requests(req_id, rev) VALUES(?,?)', (req, rev))
            c.execute('INSERT INTO k_instance_r1(id,rev,tenant,workload,node,cpu_milli,mem_mib,reason,facts,actor,req_id) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev,tenant=excluded.tenant,workload=excluded.workload,node=excluded.node,cpu_milli=excluded.cpu_milli,mem_mib=excluded.mem_mib,reason=excluded.reason,facts=excluded.facts,actor=excluded.actor,req_id=excluded.req_id', row)
            if variant == 'hist-append':
                c.execute('INSERT INTO h_instance_r1_p0001(rev,id,tenant,workload,node,cpu_milli,mem_mib,reason,facts,actor,req_id) VALUES(?,?,?,?,?,?,?,?,?,?,?)', (rev,) + row[:1] + row[2:])
            else:
                c.execute('INSERT OR REPLACE INTO h_instance_r1_p0001(id,rev,tenant,workload,node,cpu_milli,mem_mib,reason,facts,actor,req_id) VALUES(?,?,?,?,?,?,?,?,?,?,?)', row)
            rev += 1
        c.execute("INSERT OR REPLACE INTO meta VALUES('applied_index', ?)", (rev,))
        c.execute('COMMIT')
    busy, frames, ck = c.execute('PRAGMA wal_checkpoint(PASSIVE)').fetchone()
    ps = c.execute('PRAGMA page_size').fetchone()[0]
    c.close()
    print(f"{variant:12s} page {ps:5d} batch {batch:5d}: {frames/n:6.2f} WAL pages per decision = {frames*(ps+24)/n/1024:6.1f} KB; "
          f"distinct pages per checkpoint of 4,096 frames would be fewer (re-dirtied pages are copied once)", flush=True)
for b in (1, 5, 50, 500):
    run(b, 'full')
for b in (5, 500):
    run(b, 'noidx'); run(b, 'hist-append')
run(5, 'full', page=1024)

//! Readers: four read-only connections for the system and four for tenants. A reader holds one
//! read transaction at one read point and answers every call as of that point's index, by
//! range tests on `history` and `ref_history`. A reader ends, and every later call returns
//! `Expired`, when its budget is found spent at a call; when the write-ahead log has passed its
//! bound with readers open (`HOLDS_END`), so a reader that holds still cannot hold the log for
//! ever; and at the member's clean stop. A wait for a connection fails after 1.5 s.

use crate::start::{Wal, WalView};
use crate::{
    class_of, decode_changed, decode_fields, obligation_of, op_of, state_of, verdict_of,
};
use ng_model::{
    Body, Budget, Caller, Change, EntryRow, FieldId, Hash, Id, Index, Page, Paged, Point, Ref,
    RefRow, RequestRow, Row,
};
use ng_storeapi::{ReadError, Reader};
use rusqlite::{Connection, InterruptHandle, OpenFlags, OptionalExtension, params};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError, TryLockError, Weak};
use std::time::{Duration, Instant};

/// How long a reader waits for a connection before `Busy`.
pub const WAIT: Duration = Duration::from_millis(1500);
const PAGE_DEFAULT: u32 = 100;
const PAGE_MAX: u32 = 1000;

struct Pool {
    conns: Mutex<Vec<Connection>>,
    cv: Condvar,
}

impl Pool {
    fn put(&self, c: Connection) {
        if let Ok(mut g) = self.conns.lock() {
            g.push(c);
        }
        self.cv.notify_one();
    }

    fn take(&self, wait: Duration) -> Option<Connection> {
        let deadline = Instant::now() + wait;
        let mut g = self.conns.lock().ok()?;
        loop {
            if let Some(c) = g.pop() {
                return Some(c);
            }
            let now = Instant::now();
            if now >= deadline {
                return None;
            }
            g = self.cv.wait_timeout(g, deadline - now).ok()?.0;
        }
    }
}

fn open_ro(path: &Path) -> rusqlite::Result<Connection> {
    let c = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX)?;
    c.execute_batch("PRAGMA cache_size=-2048; PRAGMA mmap_size=268435456; PRAGMA query_only=1; PRAGMA busy_timeout=5000;")?;
    c.set_prepared_statement_cache_capacity(32);
    Ok(c)
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A reader's connection, which its reader and the applier both reach: the applier takes it back
/// when the write-ahead log has passed its bound, and at the clean stop.
struct Held {
    conn: Mutex<Option<Connection>>,
    /// Emptied before the connection goes back to its pool, so an interrupt meant for this
    /// reader never reaches the connection's next one.
    interrupt: Mutex<Option<InterruptHandle>>,
    pool: Arc<Pool>,
}

impl Held {
    /// Rolls the reader's transaction back and gives the connection back to its pool, unless
    /// that is done already.
    fn give_back(&self, mut conn: MutexGuard<'_, Option<Connection>>) {
        if let Some(c) = conn.take() {
            *lock(&self.interrupt) = None;
            let _ = c.execute_batch("ROLLBACK");
            self.pool.put(c);
        }
    }

    /// Ends the reader from another thread, its call in progress interrupted. A call may run
    /// several statements, and an interrupt ends only one that is running, so it is sent until
    /// the call lets go.
    fn end(&self) {
        loop {
            match self.conn.try_lock() {
                Ok(g) => return self.give_back(g),
                Err(TryLockError::Poisoned(e)) => return self.give_back(e.into_inner()),
                Err(TryLockError::WouldBlock) => {}
            }
            if let Some(h) = lock(&self.interrupt).as_ref() {
                h.interrupt();
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
}

/// The readers open now, for the applier, which may have to end them.
#[derive(Default)]
pub(crate) struct OpenReaders(Mutex<Open>);

#[derive(Default)]
struct Open {
    held: Vec<Weak<Held>>,
    closed: bool,
}

impl OpenReaders {
    /// Notes a new reader. `false` once closed.
    fn add(&self, h: &Arc<Held>) -> bool {
        let mut g = lock(&self.0);
        g.held.retain(|w| w.strong_count() > 0);
        g.held.push(Arc::downgrade(h));
        !g.closed
    }

    /// Those with a connection: one whose call is running has one.
    fn list(&self) -> Vec<Arc<Held>> {
        let open = |h: &Arc<Held>| h.conn.try_lock().map_or(true, |g| g.is_some());
        lock(&self.0).held.iter().filter_map(Weak::upgrade).filter(open).collect()
    }

    /// Ends every open reader; returns how many.
    pub(crate) fn end(&self) -> usize {
        let held = self.list();
        for h in &held {
            h.end();
        }
        held.len()
    }
}

/// Why a reader could not be opened.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenReadError {
    Busy,
    NotYet { applied: Option<u64> },
    /// The member is stopping.
    Closed,
    Engine(String),
}

/// The pools of read-only connections.
pub struct Readers {
    system: Arc<Pool>,
    tenant: Arc<Pool>,
    wal: Arc<Wal>,
}

impl Readers {
    /// Opens `each` read-only connections for the system and as many for tenants, on the
    /// database whose write-ahead log `wal` counts.
    pub fn open(path: &Path, each: usize, wal: &WalView) -> Result<Readers, String> {
        let mk = || -> Result<Arc<Pool>, String> {
            let mut v = Vec::with_capacity(each);
            for _ in 0..each {
                v.push(open_ro(path).map_err(|e| e.to_string())?);
            }
            Ok(Arc::new(Pool { conns: Mutex::new(v), cv: Condvar::new() }))
        };
        Ok(Readers { system: mk()?, tenant: mk()?, wal: wal.0.clone() })
    }

    /// A reader at `at`, or at the newest applied index when `at` is `None`. Blocks up to
    /// 1.5 s for a connection.
    pub fn reader(&self, at: Option<u64>, budget: &Budget) -> Result<SqlReader, OpenReadError> {
        let pool = match budget.caller {
            Caller::System => self.system.clone(),
            Caller::Tenant(_) => self.tenant.clone(),
        };
        let conn = pool.take(WAIT).ok_or(OpenReadError::Busy)?;
        let r = begin(conn, pool, at, Duration::from_millis(u64::from(budget.millis)))?;
        if self.wal.readers.add(&r.held) { Ok(r) } else { Err(OpenReadError::Closed) }
    }

    /// The clean stop, before the database is closed: no reader opens from here on; those open
    /// have `wait` to finish, and the rest are ended. Returns how many it ended. A reader left
    /// open would keep the write-ahead log, and the stop could not write its marker.
    pub fn close(&self, wait: Duration) -> usize {
        let open = &self.wal.readers;
        lock(&open.0).closed = true;
        let deadline = Instant::now() + wait;
        while !open.list().is_empty() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(5));
        }
        open.end()
    }
}

fn begin(conn: Connection, pool: Arc<Pool>, at: Option<u64>, budget: Duration) -> Result<SqlReader, OpenReadError> {
    let interrupt = Mutex::new(Some(conn.get_interrupt_handle()));
    let mut reader = SqlReader {
        held: Arc::new(Held { conn: Mutex::new(Some(conn)), interrupt, pool }),
        point: Point { index: Index(0), change: Index(0), time: 0, running: 0, cluster_version: 0 },
        at: 0,
        deadline: Instant::now() + budget,
    };
    // An error drops the reader, which gives its connection back.
    let (applied, change, time, running, cluster_version) = reader
        .with(|c| {
            c.execute_batch("BEGIN").map_err(engine)?;
            c.query_row("SELECT applied_index, change, time, running, cluster_version FROM meta WHERE one = 1", [], |r| {
                Ok((r.get::<_, Option<i64>>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?, r.get::<_, i64>(3)?, r.get::<_, u32>(4)?))
            })
            .map_err(engine)
        })
        .map_err(|e| OpenReadError::Engine(format!("{e:?}")))?;
    let applied = applied.map(|a| a as u64);
    match (at, applied) {
        (None, a) => {
            let a = a.unwrap_or(0);
            reader.at = a as i64;
            reader.point = Point { index: Index(a), change: Index(change as u64), time, running, cluster_version };
        }
        (Some(at), Some(a)) if at <= a => {
            reader.at = at as i64;
            reader.point = if at == a {
                Point { index: Index(a), change: Index(change as u64), time, running, cluster_version }
            } else {
                let p = reader.point_at(at).map_err(|e| OpenReadError::Engine(format!("{e:?}")))?;
                Point { cluster_version, ..p }
            };
        }
        (Some(_), a) => return Err(OpenReadError::NotYet { applied: a }),
    }
    Ok(reader)
}

/// A reader over a state database file, for the store's tools: one connection, at the
/// newest applied index, with an hour's budget.
pub fn file_reader(path: &Path) -> Result<SqlReader, String> {
    if !path.exists() {
        return Err(format!("{} does not exist", path.display()));
    }
    let conn = open_ro(path).map_err(|e| e.to_string())?;
    let pool = Arc::new(Pool { conns: Mutex::new(Vec::new()), cv: Condvar::new() });
    begin(conn, pool, None, Duration::from_secs(3600)).map_err(|e| format!("{e:?}"))
}

/// The store at one read point.
pub struct SqlReader {
    held: Arc<Held>,
    point: Point,
    at: i64,
    deadline: Instant,
}

impl Drop for SqlReader {
    fn drop(&mut self) {
        self.held.give_back(lock(&self.held.conn));
    }
}

/// An interrupted call is one the applier ended (`Held::end`).
fn engine(e: rusqlite::Error) -> ReadError {
    if e.sqlite_error_code() == Some(rusqlite::ErrorCode::OperationInterrupted) {
        return ReadError::Expired;
    }
    ReadError::Engine(e.to_string())
}

fn id_of(v: Vec<u8>) -> rusqlite::Result<Id> {
    v.try_into().map(Id).map_err(|_| rusqlite::Error::ToSqlConversionFailure("an identity is not 16 bytes".into()))
}

fn opt_id_of(v: Option<Vec<u8>>) -> rusqlite::Result<Option<Id>> {
    v.map(id_of).transpose()
}

const ROW_COLS: &str = "id, tenant, kind, kind_rev, class, state, name, rev, written_at, writer, target, fields";

fn row_of(r: &rusqlite::Row<'_>) -> rusqlite::Result<Row> {
    let fields: Vec<u8> = r.get(11)?;
    Ok(Row {
        id: id_of(r.get(0)?)?,
        tenant: id_of(r.get(1)?)?,
        kind: id_of(r.get(2)?)?,
        kind_rev: r.get::<_, i64>(3)? as u64,
        class: class_of(r.get(4)?)?,
        state: state_of(r.get(5)?)?,
        name: r.get(6)?,
        rev: r.get::<_, i64>(7)? as u64,
        index: Index(r.get::<_, i64>(8)? as u64),
        writer: id_of(r.get(9)?)?,
        target: opt_id_of(r.get(10)?)?,
        fields: decode_fields(&fields).map_err(|e| rusqlite::Error::ToSqlConversionFailure(e.into()))?,
    })
}

const REF_COLS: &str = "holder, field, pos, kind, tenant, name, target, obligation, since";

fn ref_of(r: &rusqlite::Row<'_>) -> rusqlite::Result<RefRow> {
    Ok(RefRow {
        from: id_of(r.get(0)?)?,
        field: FieldId(r.get(1)?),
        r: Ref {
            pos: r.get(2)?,
            kind: id_of(r.get(3)?)?,
            tenant: id_of(r.get(4)?)?,
            name: r.get(5)?,
            target: opt_id_of(r.get(6)?)?,
            obligation: obligation_of(r.get(7)?)?,
        },
        since: Index(r.get::<_, i64>(8)? as u64),
    })
}

fn limit(p: &Page) -> u32 {
    match p.limit {
        0 => PAGE_DEFAULT,
        n => n.min(PAGE_MAX),
    }
}

fn paged<T>(items: Vec<T>, lim: u32, key: impl Fn(&T) -> Vec<u8>) -> Paged<T> {
    let next = if items.len() as u32 == lim { items.last().map(key) } else { None };
    Paged { items, next }
}

/// A page position of a name and an identity: the name's bytes, then 16 bytes of identity.
fn name_key(name: &str, id: &Id) -> Vec<u8> {
    let mut k = name.as_bytes().to_vec();
    k.extend_from_slice(&id.0);
    k
}

fn split_name_key(k: &[u8]) -> Result<(String, Vec<u8>), ReadError> {
    if k.len() < 16 {
        return Err(ReadError::Engine("a page position shorter than an identity".into()));
    }
    let (n, id) = k.split_at(k.len() - 16);
    Ok((String::from_utf8(n.to_vec()).map_err(|e| ReadError::Engine(e.to_string()))?, id.to_vec()))
}

/// The live object of a name (`Reader::find`).
fn find_sql() -> String {
    format!(
        "SELECT {ROW_COLS} FROM history WHERE tenant = ?1 AND kind = ?2 AND name = ?3 AND state = 0
         AND written_at <= ?4 AND replaced_at > ?4"
    )
}

impl SqlReader {
    /// Runs `f` on the reader's connection, or answers `Expired` once the reader has ended.
    fn with<T>(&self, f: impl FnOnce(&Connection) -> Result<T, ReadError>) -> Result<T, ReadError> {
        let g = lock(&self.held.conn);
        match g.as_ref() {
            Some(c) if Instant::now() <= self.deadline => f(c),
            Some(_) => {
                self.held.give_back(g);
                Err(ReadError::Expired)
            }
            None => Err(ReadError::Expired),
        }
    }

    fn point_at(&self, at: u64) -> Result<Point, ReadError> {
        let (change, tr) = self.with(|c| {
            let change: Option<i64> = c
                .query_row("SELECT max(idx) FROM entries WHERE verdict = 0 AND idx <= ?1", [at as i64], |r| r.get(0))
                .map_err(engine)?;
            let tr: Option<(i64, i64)> = c
                .query_row("SELECT time, running FROM entries WHERE idx <= ?1 ORDER BY idx DESC LIMIT 1", [at as i64], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .optional()
                .map_err(engine)?;
            Ok((change, tr))
        })?;
        let (time, running) = tr.unwrap_or((0, 0));
        Ok(Point { index: Index(at), change: Index(change.unwrap_or(0) as u64), time, running, cluster_version: 0 })
    }

    fn rows(&self, sql: &str, p: impl rusqlite::Params) -> Result<Vec<Row>, ReadError> {
        self.with(|c| {
            let mut q = c.prepare_cached(sql).map_err(engine)?;
            let it = q.query_map(p, row_of).map_err(engine)?;
            it.collect::<rusqlite::Result<Vec<_>>>().map_err(engine)
        })
    }

    fn refs(&self, sql: &str, p: impl rusqlite::Params) -> Result<Vec<RefRow>, ReadError> {
        self.with(|c| {
            let mut q = c.prepare_cached(sql).map_err(engine)?;
            let it = q.query_map(p, ref_of).map_err(engine)?;
            it.collect::<rusqlite::Result<Vec<_>>>().map_err(engine)
        })
    }
}

impl Reader for SqlReader {
    fn point(&self) -> Point {
        self.point.clone()
    }

    fn get(&self, id: Id) -> Result<Option<Row>, ReadError> {
        let sql = format!("SELECT {ROW_COLS} FROM history WHERE id = ?1 AND written_at <= ?2 AND replaced_at > ?2 ORDER BY rev DESC LIMIT 1");
        Ok(self.rows(&sql, params![&id.0[..], self.at])?.pop())
    }

    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, ReadError> {
        Ok(self.rows(&find_sql(), params![&tenant.0[..], &kind.0[..], name, self.at])?.pop())
    }

    fn list(&self, tenant: Id, kind: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let lim = limit(&page);
        let (an, aid) = match &page.after {
            Some(k) => {
                let (n, id) = split_name_key(k)?;
                (Some(n), Some(id))
            }
            None => (None, None),
        };
        let sql = format!(
            "SELECT {ROW_COLS} FROM history WHERE tenant = ?1 AND kind = ?2 AND state IN (0, 1)
             AND written_at <= ?3 AND replaced_at > ?3 AND (?4 IS NULL OR (name, id) > (?4, ?5))
             ORDER BY name, id LIMIT ?6"
        );
        let items = self.rows(&sql, params![&tenant.0[..], &kind.0[..], self.at, an, aid, lim])?;
        Ok(paged(items, lim, |r| name_key(&r.name, &r.id)))
    }

    fn history(&self, id: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let lim = limit(&page);
        let before: Option<i64> = match &page.after {
            Some(k) => Some(u64::from_le_bytes(k.as_slice().try_into().map_err(|_| ReadError::Engine("a page position".into()))?) as i64),
            None => None,
        };
        let sql = format!(
            "SELECT {ROW_COLS} FROM history WHERE id = ?1 AND written_at <= ?2 AND (?3 IS NULL OR rev < ?3)
             ORDER BY rev DESC LIMIT ?4"
        );
        let items = self.rows(&sql, params![&id.0[..], self.at, before, lim])?;
        Ok(paged(items, lim, |r| r.rev.to_le_bytes().to_vec()))
    }

    fn about(&self, target: Id, page: Page) -> Result<Paged<Row>, ReadError> {
        let lim = limit(&page);
        let sql = format!(
            "SELECT {ROW_COLS} FROM history WHERE target = ?1 AND class = 1 AND written_at <= ?2 AND replaced_at > ?2
             AND (?3 IS NULL OR id > ?3) ORDER BY id LIMIT ?4"
        );
        let items = self.rows(&sql, params![&target.0[..], self.at, page.after, lim])?;
        Ok(paged(items, lim, |r| r.id.0.to_vec()))
    }

    fn refs_from(&self, from: Id) -> Result<Vec<RefRow>, ReadError> {
        let sql = format!("SELECT {REF_COLS} FROM ref_history WHERE holder = ?1 AND since <= ?2 AND until > ?2 ORDER BY field, pos");
        self.refs(&sql, params![&from.0[..], self.at])
    }

    fn refs_to(&self, target: Id, page: Page) -> Result<Paged<RefRow>, ReadError> {
        let lim = limit(&page);
        let (h, f, p) = match &page.after {
            Some(k) if k.len() == 24 => (
                Some(k[0..16].to_vec()),
                Some(u32::from_le_bytes([k[16], k[17], k[18], k[19]])),
                Some(u32::from_le_bytes([k[20], k[21], k[22], k[23]])),
            ),
            Some(_) => return Err(ReadError::Engine("a page position of the wrong length".into())),
            None => (None, None, None),
        };
        let sql = format!(
            "SELECT {REF_COLS} FROM ref_history WHERE target = ?1 AND since <= ?2 AND until > ?2
             AND (?3 IS NULL OR (holder, field, pos) > (?3, ?4, ?5)) ORDER BY holder, field, pos LIMIT ?6"
        );
        let items = self.refs(&sql, params![&target.0[..], self.at, h, f, p, lim])?;
        Ok(paged(items, lim, |r| {
            let mut k = r.from.0.to_vec();
            k.extend_from_slice(&r.field.0.to_le_bytes());
            k.extend_from_slice(&r.r.pos.to_le_bytes());
            k
        }))
    }

    fn refs_waiting(&self, tenant: Id, kind: Id, name: &str) -> Result<Vec<RefRow>, ReadError> {
        let sql = format!(
            "SELECT {REF_COLS} FROM ref_history WHERE target IS NULL AND tenant = ?1 AND kind = ?2 AND name = ?3
             AND since <= ?4 AND until > ?4 ORDER BY holder, field, pos"
        );
        self.refs(&sql, params![&tenant.0[..], &kind.0[..], name, self.at])
    }

    fn request(&self, actor: Id, id: Id) -> Result<Option<RequestRow>, ReadError> {
        self.with(|c| {
            let mut q = c.prepare_cached("SELECT content, idx, reply FROM requests WHERE actor = ?1 AND id = ?2 AND idx <= ?3").map_err(engine)?;
            q.query_row(params![&actor.0[..], &id.0[..], self.at], |r| {
                let content: Vec<u8> = r.get(0)?;
                Ok(RequestRow {
                    content: Hash(content.try_into().map_err(|_| rusqlite::Error::ToSqlConversionFailure("a content hash".into()))?),
                    index: Index(r.get::<_, i64>(1)? as u64),
                    reply: r.get(2)?,
                })
            })
            .optional()
            .map_err(engine)
        })
    }

    fn entry(&self, at: Index) -> Result<Option<EntryRow>, ReadError> {
        let row = self.with(|c| {
            let mut q = c
                .prepare_cached("SELECT idx, time, running, tenant, actor, body, verdict, bytes, request FROM entries WHERE idx = ?1 AND idx <= ?2")
                .map_err(engine)?;
            q.query_row(params![at.0 as i64, self.at], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    id_of(r.get(3)?)?,
                    id_of(r.get(4)?)?,
                    r.get::<_, Vec<u8>>(5)?,
                    verdict_of(r.get(6)?)?,
                    r.get::<_, i64>(7)?,
                    opt_id_of(r.get(8)?)?,
                ))
            })
            .optional()
            .map_err(engine)
        })?;
        match row {
            None => Ok(None),
            Some((idx, time, running, tenant, actor, body, verdict, bytes, request)) => {
                let body: Body = serde_json::from_slice(&body).map_err(|e| ReadError::Engine(e.to_string()))?;
                Ok(Some(EntryRow { index: Index(idx as u64), time, running, tenant, actor, body, verdict, bytes: bytes as u32, request }))
            }
        }
    }

    fn count(&self, tenant: Id, changesets_only: bool) -> Result<u64, ReadError> {
        let n: i64 = self.with(|c| {
            c.prepare_cached("SELECT count(*) FROM entries WHERE tenant = ?1 AND verdict = 0 AND idx <= ?2 AND (?3 = 0 OR body_type = 1)")
                .and_then(|mut q| q.query_row(params![&tenant.0[..], self.at, i64::from(changesets_only)], |r| r.get(0)))
                .map_err(engine)
        })?;
        Ok(n as u64)
    }

    fn index_at(&self, time: i64) -> Result<Option<Index>, ReadError> {
        let v: Option<i64> = self.with(|c| {
            c.prepare_cached("SELECT max(idx) FROM entries WHERE time <= ?1 AND idx <= ?2")
                .and_then(|mut q| q.query_row(params![time, self.at], |r| r.get(0)))
                .map_err(engine)
        })?;
        Ok(v.map(|v| Index(v as u64)))
    }

    fn changed(&self, after: Index, limit: u32) -> Result<Vec<Change>, ReadError> {
        let lim = match limit {
            0 => PAGE_DEFAULT,
            n => n.min(PAGE_MAX),
        };
        self.with(|c| {
            let mut q = c
                .prepare_cached(
                    "SELECT written_at, op, id, tenant, kind, changed FROM history WHERE written_at > ?1 AND written_at <= ?2
                     ORDER BY written_at, id LIMIT ?3",
                )
                .map_err(engine)?;
            let it = q
                .query_map(params![after.0 as i64, self.at, lim], |r| {
                    Ok(Change {
                        index: Index(r.get::<_, i64>(0)? as u64),
                        op: op_of(r.get(1)?)?,
                        id: id_of(r.get(2)?)?,
                        tenant: id_of(r.get(3)?)?,
                        kind: id_of(r.get(4)?)?,
                        fields: decode_changed(&r.get::<_, Vec<u8>>(5)?),
                    })
                })
                .map_err(engine)?;
            it.collect::<rusqlite::Result<Vec<_>>>().map_err(engine)
        })
    }

    /// SHA-256 over the objects, the references and the requests held at the read point, each
    /// in identity order, every field length-prefixed.
    fn digest(&self) -> Result<Hash, ReadError> {
        self.with(|c| digest_at(c, self.at))
    }
}

fn digest_at(c: &Connection, at: i64) -> Result<Hash, ReadError> {
    let mut h = Sha256::new();
    let put = |h: &mut Sha256, b: &[u8]| {
        h.update((b.len() as u32).to_le_bytes());
        h.update(b);
    };
    h.update(b"objects");
    {
        let mut q = c
            .prepare("SELECT id, rev, state, written_at, tenant, kind, kind_rev, class, name, writer, target, fields
                      FROM history WHERE written_at <= ?1 AND replaced_at > ?1 ORDER BY id")
            .map_err(engine)?;
        let mut rows = q.query([at]).map_err(engine)?;
        while let Some(r) = rows.next().map_err(engine)? {
            put(&mut h, &r.get::<_, Vec<u8>>(0).map_err(engine)?);
            for n in [1usize, 2, 3] {
                h.update(r.get::<_, i64>(n).map_err(engine)?.to_le_bytes());
            }
            put(&mut h, &r.get::<_, Vec<u8>>(4).map_err(engine)?);
            put(&mut h, &r.get::<_, Vec<u8>>(5).map_err(engine)?);
            h.update(r.get::<_, i64>(6).map_err(engine)?.to_le_bytes());
            h.update(r.get::<_, i64>(7).map_err(engine)?.to_le_bytes());
            put(&mut h, r.get::<_, String>(8).map_err(engine)?.as_bytes());
            put(&mut h, &r.get::<_, Vec<u8>>(9).map_err(engine)?);
            put(&mut h, &r.get::<_, Option<Vec<u8>>>(10).map_err(engine)?.unwrap_or_default());
            put(&mut h, &r.get::<_, Vec<u8>>(11).map_err(engine)?);
        }
    }
    h.update(b"refs");
    {
        let mut q = c
            .prepare("SELECT holder, field, pos, kind, tenant, name, target, obligation, since
                      FROM ref_history WHERE since <= ?1 AND until > ?1 ORDER BY holder, field, pos")
            .map_err(engine)?;
        let mut rows = q.query([at]).map_err(engine)?;
        while let Some(r) = rows.next().map_err(engine)? {
            put(&mut h, &r.get::<_, Vec<u8>>(0).map_err(engine)?);
            h.update(r.get::<_, i64>(1).map_err(engine)?.to_le_bytes());
            h.update(r.get::<_, i64>(2).map_err(engine)?.to_le_bytes());
            put(&mut h, &r.get::<_, Vec<u8>>(3).map_err(engine)?);
            put(&mut h, &r.get::<_, Vec<u8>>(4).map_err(engine)?);
            put(&mut h, r.get::<_, String>(5).map_err(engine)?.as_bytes());
            put(&mut h, &r.get::<_, Option<Vec<u8>>>(6).map_err(engine)?.unwrap_or_default());
            h.update(r.get::<_, i64>(7).map_err(engine)?.to_le_bytes());
            h.update(r.get::<_, i64>(8).map_err(engine)?.to_le_bytes());
        }
    }
    h.update(b"requests");
    {
        let mut q = c
            .prepare("SELECT actor, id, content, idx, reply FROM requests WHERE idx <= ?1 ORDER BY actor, id")
            .map_err(engine)?;
        let mut rows = q.query([at]).map_err(engine)?;
        while let Some(r) = rows.next().map_err(engine)? {
            put(&mut h, &r.get::<_, Vec<u8>>(0).map_err(engine)?);
            put(&mut h, &r.get::<_, Vec<u8>>(1).map_err(engine)?);
            put(&mut h, &r.get::<_, Vec<u8>>(2).map_err(engine)?);
            h.update(r.get::<_, i64>(3).map_err(engine)?.to_le_bytes());
            put(&mut h, &r.get::<_, Vec<u8>>(4).map_err(engine)?);
        }
    }
    Ok(Hash(h.finalize().into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// `find` runs for every name a request gives. Its search is by the index of live rows, on
    /// the name and on `replaced_at`, so an object's old revisions are not read.
    #[test]
    fn find_uses_the_index_of_live_names() {
        let dir = std::env::temp_dir().join(format!("ng-sqlstate-plan-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = crate::Db::open(&dir.join("state.db"), [8; 16]).unwrap();
        let c = open_ro(&dir.join("state.db")).unwrap();
        let id = [0u8; 16];
        let plan: Vec<String> = c
            .prepare(&format!("EXPLAIN QUERY PLAN {}", find_sql()))
            .unwrap()
            .query_map(params![&id[..], &id[..], "a", 1], |r| r.get(3))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(plan, ["SEARCH history USING INDEX history_by_name_live (tenant=? AND kind=? AND name=? AND replaced_at>?)"]);
        drop(db);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#!/usr/bin/env python3
"""A passive checkpoint from a connection that has run only PRAGMA busy_timeout (the
checkpointer's connection of ng-sqlstate, start.rs) beside one that has read the database once.
Calls SQLite's C API as the member does: sqlite3_wal_checkpoint_v2(db, "main", PASSIVE, &log, &done).
Uses the system's SQLite, not the build's bundled one. Standard library only."""
import ctypes, ctypes.util, os, sqlite3, tempfile

d = tempfile.mkdtemp()
p = os.path.join(d, "t.db")
w = sqlite3.connect(p, isolation_level=None)
w.execute("PRAGMA journal_mode=WAL")
w.execute("PRAGMA wal_autocheckpoint=0")
w.execute("CREATE TABLE t(x)")
for i in range(2000):
    w.execute("INSERT INTO t VALUES (?)", ("x" * 500,))

lib = ctypes.CDLL(ctypes.util.find_library("sqlite3"))
lib.sqlite3_open_v2.argtypes = [ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p), ctypes.c_int, ctypes.c_char_p]
lib.sqlite3_exec.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
lib.sqlite3_wal_checkpoint_v2.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int)]
lib.sqlite3_close.argtypes = [ctypes.c_void_p]
lib.sqlite3_libversion.restype = ctypes.c_char_p


def sizes():
    return "db=%d wal=%d" % (os.path.getsize(p), os.path.getsize(p + "-wal"))


def checkpoint(read_first):
    db = ctypes.c_void_p()
    assert lib.sqlite3_open_v2(p.encode(), ctypes.byref(db), 0x2 | 0x8000, None) == 0  # READWRITE | NOMUTEX
    assert lib.sqlite3_exec(db, b"PRAGMA busy_timeout=1000;", None, None, None) == 0
    if read_first:
        assert lib.sqlite3_exec(db, b"SELECT count(*) FROM sqlite_schema;", None, None, None) == 0
    log, done = ctypes.c_int(7), ctypes.c_int(7)
    out = []
    for _ in range(2):  # twice, as a long-lived checkpointer would
        rc = lib.sqlite3_wal_checkpoint_v2(db, b"main", 0, ctypes.byref(log), ctypes.byref(done))
        out.append("rc=%d log=%d done=%d" % (rc, log.value, done.value))
    lib.sqlite3_close(db)
    return "; ".join(out)


print("sqlite", lib.sqlite3_libversion().decode(), "before:", sizes())
print("a connection that ran only PRAGMA busy_timeout:", checkpoint(False), "->", sizes())
print("a connection that read the database once:      ", checkpoint(True), "->", sizes())

// Package sqlite is the only package that imports a SQLite driver. It opens
// connections with the store's pragmas and tells the storage's faults from
// a statement's errors.
package sqlite

import (
	"database/sql"
	"errors"
	"fmt"
	"net/url"
	"runtime"
	"strings"

	driver "modernc.org/sqlite"
	lib "modernc.org/sqlite/lib"
)

// pragma is one setting: the value set and the value read back.
type pragma struct{ name, set, want string }

func pragmas(background bool) []pragma {
	p := []pragma{
		{"journal_mode", "WAL", "wal"},
		{"synchronous", "NORMAL", "1"},
		{"wal_autocheckpoint", "0", "0"},
		{"journal_size_limit", "67108864", "67108864"},
		{"busy_timeout", "5000", "5000"},
	}
	if !background {
		p = append(p, pragma{"cache_size", "-65536", "-65536"})
	}
	// On macOS, fsync reaches only the drive's cache. These make SQLite's
	// syncs F_FULLFSYNC, as the Raft log's are.
	if runtime.GOOS == "darwin" {
		p = append(p, pragma{"fullfsync", "1", "1"}, pragma{"checkpoint_fullfsync", "1", "1"})
	}
	return p
}

// Open opens the database at path on one connection with the store's
// pragmas, reads each back and checks it. The writer has a large page
// cache; the background connection, for checkpoints and copies, does not.
// Transactions begin IMMEDIATE.
func Open(path string, background bool) (*sql.DB, error) {
	q := url.Values{"_txlock": {"immediate"}}
	ps := pragmas(background)
	for _, p := range ps {
		q.Add("_pragma", p.name+"="+p.set)
	}
	db, err := sql.Open("sqlite", "file:"+path+"?"+q.Encode())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)
	db.SetConnMaxIdleTime(0)
	for _, p := range ps {
		var got string
		if err := db.QueryRow("PRAGMA " + p.name).Scan(&got); err != nil {
			db.Close()
			return nil, fmt.Errorf("%s: read back pragma %s: %w", path, p.name, err)
		}
		if !strings.EqualFold(got, p.want) {
			db.Close()
			return nil, fmt.Errorf("%s: pragma %s is %s, want %s", path, p.name, got, p.want)
		}
	}
	return db, nil
}

// OpenReader opens a pool of n read-only connections on the database at
// path, for snapshot reads beside the apply loop: query_only, an 8 MiB page
// cache each, and transactions that begin DEFERRED, so a read-only
// transaction's snapshot starts at its first read. Each connection gets the
// pragmas as it opens, and the first is read back and checked.
func OpenReader(path string, n int) (*sql.DB, error) {
	ps := []pragma{
		{"query_only", "1", "1"},
		{"busy_timeout", "5000", "5000"},
		{"cache_size", "-8192", "-8192"},
	}
	q := url.Values{}
	for _, p := range ps {
		q.Add("_pragma", p.name+"="+p.set)
	}
	db, err := sql.Open("sqlite", "file:"+path+"?"+q.Encode())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(n)
	db.SetMaxIdleConns(n)
	db.SetConnMaxLifetime(0)
	db.SetConnMaxIdleTime(0)
	for _, p := range ps {
		var got string
		if err := db.QueryRow("PRAGMA " + p.name).Scan(&got); err != nil {
			db.Close()
			return nil, fmt.Errorf("%s: read back pragma %s: %w", path, p.name, err)
		}
		if !strings.EqualFold(got, p.want) {
			db.Close()
			return nil, fmt.Errorf("%s: pragma %s is %s, want %s", path, p.name, got, p.want)
		}
	}
	return db, nil
}

// OpenCopy opens a database copy read-only, without locks, a write-ahead
// log or any change to the file, to check it before it is published.
func OpenCopy(path string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?mode=ro&immutable=1")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

// IsFault reports whether err is the storage's fault rather than the
// statement's: the disk, the file, memory or a lock.
func IsFault(err error) bool {
	var e *driver.Error
	if !errors.As(err, &e) {
		return false
	}
	switch e.Code() & 0xff {
	case lib.SQLITE_IOERR, lib.SQLITE_FULL, lib.SQLITE_CORRUPT, lib.SQLITE_NOTADB,
		lib.SQLITE_NOMEM, lib.SQLITE_BUSY, lib.SQLITE_LOCKED, lib.SQLITE_READONLY,
		lib.SQLITE_CANTOPEN:
		return true
	}
	return false
}

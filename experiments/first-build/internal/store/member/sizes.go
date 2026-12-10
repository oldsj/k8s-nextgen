package member

import (
	"os"
	"path/filepath"
)

// Sizes are the member's files in bytes, for display (plans/write-budgets.md, slice 1): the
// database and its write-ahead log, the live log (raft/), the sealed log (raft/history/) and
// the log snapshots (snap/). Each is read from the directory when asked, outside any lock, so
// a file that comes or goes meanwhile may be counted or not.
type Sizes struct {
	DB, WAL, LogLive, LogSealed, Snapshots int64
}

// Sizes reads the member's file sizes. A file or folder that cannot be read counts 0.
func (m *Member) Sizes() Sizes {
	size := func(p string) int64 {
		fi, err := os.Stat(p)
		if err != nil {
			return 0
		}
		return fi.Size()
	}
	// files sums the regular files directly in dir, not those in folders below it.
	files := func(dir string) int64 {
		ents, err := os.ReadDir(dir)
		if err != nil {
			return 0
		}
		var n int64
		for _, e := range ents {
			if !e.Type().IsRegular() {
				continue
			}
			if fi, err := e.Info(); err == nil {
				n += fi.Size()
			}
		}
		return n
	}
	db := filepath.Join(m.dir, "state.db")
	return Sizes{
		DB: size(db), WAL: size(db + "-wal"),
		LogLive:   files(filepath.Join(m.dir, "raft")),
		LogSealed: files(filepath.Join(m.dir, "raft", "history")),
		Snapshots: files(filepath.Join(m.dir, "snap")),
	}
}

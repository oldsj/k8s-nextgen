package member

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
)

// The clean-stop marker. Close writes it after the connections have closed
// and SQLite has copied its write-ahead log into state.db, and after
// state.db is synced: the applied index and term, the file's size and its
// SHA-256 as the member wrote it. Open reads the marker and removes it,
// syncing the directory, before state.db is opened, so from then on any stop
// that is not a clean Close leaves no marker.
//
// With the database check "rebuild", Open trusts state.db only if the marker
// is there, there is no write-ahead log left, and the file's size and SHA-256
// are the marker's; the applied index and term are then compared too. Any
// other start does not read state.db's pages at all: it rebuilds it from the
// newest log snapshot, whose copy is checked against its own SHA-256, and the
// log. The hash, not the marker, is what makes a lying disk visible: a page
// lost, reordered or returned stale changes it, whether or not the marker
// survived.
//
// What a disk that lies about flushes can still do here:
//   - Lose the marker's removal at a start and also every later write to
//     state.db, its growth included. state.db is then exactly as it was at the
//     clean stop, a state the log made, and the member replays from its
//     applied index. That is correct. If any later write survived, the hash
//     differs and the member rebuilds.
//   - Lose the marker: the next start rebuilds when it need not. That costs
//     time, not correctness.
//   - Lose entries of the log, or the snapshot's metadata. The marker cannot
//     help with those; the log's own checksums and the one-member log are
//     what stands there.

const cleanName = "CLEAN"

type cleanMarker struct {
	V            int    `json:"v"`
	AppliedIndex uint64 `json:"applied_index"`
	AppliedTerm  uint64 `json:"applied_term"`
	DBSize       int64  `json:"db_size"`
	DBSHA256     string `json:"db_sha256"`
}

// peekCleanIndex is the applied index a clean-stop marker in dir records, or 0.
// It reads the marker without taking it, for opening the log.
func peekCleanIndex(dir string) uint64 {
	b, err := os.ReadFile(filepath.Join(dir, cleanName))
	var c cleanMarker
	if err != nil || json.Unmarshal(b, &c) != nil || c.V != 1 {
		return 0
	}
	return c.AppliedIndex
}

// takeCleanMarker reads the marker and removes it, syncing the directory. It
// returns nil if there was none, or if it cannot be parsed.
func (m *Member) takeCleanMarker() (*cleanMarker, error) {
	p := filepath.Join(m.dir, cleanName)
	b, err := os.ReadFile(p)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if err := os.Remove(p); err != nil {
		return nil, err
	}
	if err := syncDir(m.dir); err != nil {
		return nil, err
	}
	var c cleanMarker
	if json.Unmarshal(b, &c) != nil || c.V != 1 {
		return nil, nil
	}
	return &c, nil
}

// whyUnclean says why the files do not show a clean stop, or "" if they do.
// The applied index and term are compared once the database is open.
func whyUnclean(c *cleanMarker, path string) string {
	if c == nil {
		return "no clean-stop marker"
	}
	fi, err := os.Stat(path)
	if err != nil {
		return err.Error()
	}
	if fi.Size() != c.DBSize {
		return fmt.Sprintf("state.db is %d bytes, but the clean-stop marker says %d", fi.Size(), c.DBSize)
	}
	if wi, err := os.Stat(path + "-wal"); err == nil && wi.Size() > 0 {
		return fmt.Sprintf("state.db-wal holds %d bytes", wi.Size())
	}
	return ""
}

// fileSHA256 reads the file whole and returns its SHA-256 in hex.
func fileSHA256(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// writeCleanMarker syncs state.db and writes the marker for the applied
// index and term. Close calls it once every connection has closed.
func (m *Member) writeCleanMarker(index, term uint64) error {
	path := filepath.Join(m.dir, "state.db")
	if wi, err := os.Stat(path + "-wal"); err == nil && wi.Size() > 0 {
		return fmt.Errorf("member: no clean-stop marker: state.db-wal still holds %d bytes after close, with %d reader connections still open",
			wi.Size(), m.readers.Stats().InUse)
	}
	if err := syncFile(path); err != nil {
		return err
	}
	fi, err := os.Stat(path)
	if err != nil {
		return err
	}
	sum, err := fileSHA256(path)
	if err != nil {
		return err
	}
	b, err := json.Marshal(cleanMarker{V: 1, AppliedIndex: index, AppliedTerm: term, DBSize: fi.Size(), DBSHA256: sum})
	if err != nil {
		return err
	}
	p := filepath.Join(m.dir, cleanName)
	tmp := p + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, p); err != nil {
		return err
	}
	return syncDir(m.dir)
}

// Package restore holds the file side of `nextgen restore`: a backup's MANIFEST, the copy
// into place, and the marker a restored store carries (plans/home-trial.md, "Build log:
// restore as a command"). It opens no store and reads no secret: the command does both on a
// copy it throws away, before anything is put in place.
package restore

import (
	"bufio"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// MarkerName is the marker's file in a restored store's directory.
const MarkerName = "restored"

// Marker says a store's directory was put in place by `nextgen restore`. It is written into
// the copy before the copy is renamed into place, so a restored store is never without it.
type Marker struct {
	At            time.Time `json:"at"`             // when the store was put in place
	Backup        string    `json:"backup"`         // the backup directory's own name
	Made          string    `json:"made"`           // the MANIFEST's "made"
	SnapshotIndex uint64    `json:"snapshot_index"` // the MANIFEST's, a log index
	LogLast       uint64    `json:"log_last"`       // the MANIFEST's, a log index
	// Index is the store's index once the backup's log was applied: the backup's last
	// revision. Nothing decided at or before it was decided by the restored control plane.
	Index string `json:"index"`
	// NodesLost are the nodes the owner said are gone with their machines. The session each
	// had recorded in the backup is counted as ended at At.
	NodesLost []string `json:"nodes_lost"`
}

// ReadMarker reads dir's marker. A store that was not restored has none: nil, nil.
func ReadMarker(dir string) (*Marker, error) {
	b, err := os.ReadFile(filepath.Join(dir, MarkerName))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var m Marker
	if err := json.Unmarshal(b, &m); err != nil || m.At.IsZero() {
		return nil, fmt.Errorf("%s is not a restore marker: remove it only if this store was never restored", filepath.Join(dir, MarkerName))
	}
	return &m, nil
}

// WriteMarker writes the marker into dir, synced.
func WriteMarker(dir string, m Marker) error {
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	return writeFile(filepath.Join(dir, MarkerName), append(b, '\n'))
}

// Manifest is a backup's MANIFEST, as scripts/home-trial/backup.sh writes it.
type Manifest struct {
	SnapshotIndex uint64
	LogLast       uint64
	Made          string
	Files         map[string]string // path under the backup, slash separated -> SHA-256 in hex
}

// ReadManifest reads from/MANIFEST. Every file line must name a path inside the backup.
func ReadManifest(from string) (Manifest, error) {
	m := Manifest{Files: map[string]string{}}
	f, err := os.Open(filepath.Join(from, "MANIFEST"))
	if err != nil {
		return m, fmt.Errorf("%s is not a backup made by backup.sh: it has no MANIFEST", from)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for n := 1; sc.Scan(); n++ {
		line := sc.Text()
		switch {
		case strings.HasPrefix(line, "snapshot_index "):
			m.SnapshotIndex, err = strconv.ParseUint(strings.TrimPrefix(line, "snapshot_index "), 10, 64)
		case strings.HasPrefix(line, "log_last "):
			m.LogLast, err = strconv.ParseUint(strings.TrimPrefix(line, "log_last "), 10, 64)
		case strings.HasPrefix(line, "made "):
			m.Made = strings.TrimPrefix(line, "made ")
		case len(line) > 66 && line[64:66] == "  ":
			p := filepath.ToSlash(filepath.Clean(line[66:]))
			if _, herr := hex.DecodeString(line[:64]); herr != nil || !fs.ValidPath(p) {
				err = fmt.Errorf("not a file's line")
				break
			}
			m.Files[p] = line[:64]
		case strings.TrimSpace(line) == "":
		default:
			err = fmt.Errorf("not a line backup.sh writes")
		}
		if err != nil {
			return m, fmt.Errorf("%s line %d: %v", filepath.Join(from, "MANIFEST"), n, err)
		}
	}
	if err := sc.Err(); err != nil {
		return m, err
	}
	if m.Made == "" || len(m.Files) == 0 {
		return m, fmt.Errorf("%s names no files or no time: not a whole MANIFEST", filepath.Join(from, "MANIFEST"))
	}
	return m, nil
}

// Under lists the manifest's files under prefix ("server/"), sorted, without the prefix.
func (m Manifest) Under(prefix string) []string {
	var out []string
	for p := range m.Files {
		if rest, ok := strings.CutPrefix(p, prefix); ok {
			out = append(out, rest)
		}
	}
	sort.Strings(out)
	return out
}

// CopyVerified copies the manifest's file rel from the backup to dst, mode 0600, synced, and
// returns an error unless the bytes written have the SHA-256 the manifest records. The copy is
// what is checked, so what is put in place is what the manifest names.
func CopyVerified(from string, m Manifest, rel, dst string) error {
	want, ok := m.Files[rel]
	if !ok {
		return fmt.Errorf("the backup's MANIFEST does not name %s", rel)
	}
	src := filepath.Join(from, filepath.FromSlash(rel))
	fi, err := os.Lstat(src)
	if err != nil {
		return fmt.Errorf("the backup lacks %s, which its MANIFEST names", rel)
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("%s in the backup is not a regular file", rel)
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return err
	}
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	h := sha256.New()
	_, err = io.Copy(io.MultiWriter(out, h), in)
	if err == nil {
		err = out.Sync()
	}
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if got := hex.EncodeToString(h.Sum(nil)); got != want {
		return fmt.Errorf("%s in the backup does not match its MANIFEST (sha256 %s…, recorded %s…): the backup is damaged", rel, got[:12], want[:12])
	}
	return nil
}

// CopyTree copies every manifest file under prefix into dst, verified, and syncs the
// directories it made.
func CopyTree(from string, m Manifest, prefix, dst string) (int, error) {
	files := m.Under(prefix)
	if err := os.MkdirAll(dst, 0o700); err != nil {
		return 0, err
	}
	dirs := map[string]bool{dst: true}
	for _, rel := range files {
		to := filepath.Join(dst, filepath.FromSlash(rel))
		if err := CopyVerified(from, m, prefix+rel, to); err != nil {
			return 0, err
		}
		for d := filepath.Dir(to); len(d) >= len(dst); d = filepath.Dir(d) {
			dirs[d] = true
			if d == dst {
				break
			}
		}
	}
	for d := range dirs {
		if err := SyncDir(d); err != nil {
			return 0, err
		}
	}
	return len(files), nil
}

// Holds describes what a store's directory holds now, one line per thing; none for a
// directory that is missing or empty.
func Holds(dir string) []string {
	es, err := os.ReadDir(dir)
	if err != nil || len(es) == 0 {
		return nil
	}
	var out []string
	snaps, _ := filepath.Glob(filepath.Join(dir, "snap", "*.snap"))
	sort.Strings(snaps)
	if len(snaps) > 0 {
		name := strings.TrimSuffix(filepath.Base(snaps[len(snaps)-1]), ".snap")
		line := "a store with a snapshot"
		if idx, err := strconv.ParseUint(name, 16, 64); err == nil {
			line += fmt.Sprintf(" at log index %d", idx)
		}
		if fi, err := os.Stat(snaps[len(snaps)-1]); err == nil {
			line += ", written " + fi.ModTime().UTC().Format(time.RFC3339)
		}
		out = append(out, line)
	}
	if segs, _ := filepath.Glob(filepath.Join(dir, "raft", "*.seg")); len(segs) > 0 {
		newest := time.Time{}
		for _, s := range segs {
			if fi, err := os.Stat(s); err == nil && fi.ModTime().After(newest) {
				newest = fi.ModTime()
			}
		}
		out = append(out, fmt.Sprintf("a log, last written %s", newest.UTC().Format(time.RFC3339)))
	}
	if fi, err := os.Stat(filepath.Join(dir, "secrets.sealed")); err == nil {
		out = append(out, fmt.Sprintf("sealed secrets (%d bytes, written %s)", fi.Size(), fi.ModTime().UTC().Format(time.RFC3339)))
	}
	if m, err := ReadMarker(dir); err == nil && m != nil {
		out = append(out, fmt.Sprintf("a marker: restored %s from backup %s", m.At.UTC().Format(time.RFC3339), m.Backup))
	}
	if len(out) == 0 {
		out = append(out, fmt.Sprintf("%d files or directories that are not a store's", len(es)))
	}
	return out
}

// InUse says whether a server holds dir's lock, the one the store's member takes at start.
func InUse(dir string) bool {
	f, err := os.OpenFile(filepath.Join(dir, "LOCK"), os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	if err := syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return true
	}
	syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
	return false
}

// SameFile says whether two files hold the same bytes. A missing file is not the same.
func SameFile(a, b string) bool {
	x, err := os.ReadFile(a)
	if err != nil {
		return false
	}
	y, err := os.ReadFile(b)
	return err == nil && string(x) == string(y)
}

// PlaceFile puts src's bytes at dst, mode 0600 and owned by this process's user: written
// beside dst, synced, then renamed over it. A file already at dst is first renamed to aside.
func PlaceFile(src, dst, aside string) error {
	b, err := os.ReadFile(src)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o700); err != nil {
		return err
	}
	if _, err := os.Lstat(dst); err == nil {
		if err := os.Rename(dst, aside); err != nil {
			return err
		}
	}
	tmp := dst + ".restoring"
	os.Remove(tmp)
	if err := writeFile(tmp, b); err != nil {
		return err
	}
	if err := os.Rename(tmp, dst); err != nil {
		return err
	}
	return SyncDir(filepath.Dir(dst))
}

func writeFile(path string, b []byte) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(b)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	return err
}

// SyncDir syncs a directory, so a rename or a new file in it survives a power cut.
func SyncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

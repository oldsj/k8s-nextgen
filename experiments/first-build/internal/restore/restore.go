// Package restore holds the file side of `nextgen restore`: a backup's MANIFEST, the copy
// into place, and the marker a restored store carries (plans/home-trial.md, "Build log:
// restore as a command"). It opens no store and reads no secret: the command does both on a
// copy it throws away, before anything is put in place.
package restore

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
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
	// Authenticated is false for a backup restored with --accept-unauthenticated.
	Authenticated bool `json:"authenticated"`
	// Tokens is the token file the restore placed. A server that reads another file says so
	// at its start: the tokens in force are then that file's, not the backup's.
	Tokens string `json:"tokens"`
	// Held is true from the restore until a person says this control plane is the live one
	// (`nextgen restore live`). While it is true nothing is written outside the machine: a
	// copy of a control plane shares its cluster's identity and root key, so nothing outside
	// can tell the two apart. LiftedAt and LiftedBy record the lift.
	Held     bool       `json:"held"`
	LiftedAt *time.Time `json:"lifted_at,omitempty"`
	LiftedBy string     `json:"lifted_by,omitempty"`
}

// TokenFileRecord is the file in the store's directory where a server writes, at each start,
// the path of the token file it reads. Restore reads it from the directory it replaces, so a
// restore with no --tokens writes the file the server reads. It is never in a backup.
const TokenFileRecord = "token-file"

// RecordTokens writes the record. The server calls it once the store's directory is its own.
func RecordTokens(dir, tokens string) error {
	path := filepath.Join(dir, TokenFileRecord)
	if b, err := os.ReadFile(path); err == nil && strings.TrimSpace(string(b)) == tokens {
		return nil
	}
	os.Remove(path + ".tmp")
	if err := writeFile(path+".tmp", []byte(tokens+"\n")); err != nil {
		return err
	}
	return os.Rename(path+".tmp", path)
}

// RecordedTokens is the token file the server that last ran on dir read, or "".
func RecordedTokens(dir string) string {
	b, err := os.ReadFile(filepath.Join(dir, TokenFileRecord))
	if err != nil {
		return ""
	}
	p := strings.TrimSpace(string(b))
	if !filepath.IsAbs(p) || strings.ContainsAny(p, "\n\x00") {
		return ""
	}
	return p
}

// UnitTokens is the token file an installed unit starts the server of dir with: the --tokens
// of the ExecStart line of the unit file, when that line's --dir is dir and both are plain
// paths (no variable). "" if the unit is not there, is for another directory, or names none.
func UnitTokens(unit, dir string) string {
	b, err := os.ReadFile(unit)
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(b), "\n") {
		rest, ok := strings.CutPrefix(strings.TrimSpace(line), "ExecStart=")
		if !ok {
			continue
		}
		var d, t string
		f := strings.Fields(rest)
		for i := 0; i+1 < len(f); i++ {
			switch f[i] {
			case "--dir":
				d = f[i+1]
			case "--tokens":
				t = f[i+1]
			}
		}
		if d == dir && filepath.IsAbs(t) && !strings.ContainsAny(t, "$%") {
			return t
		}
	}
	return ""
}

// The hold, for this process: set once by the server at its start, asked by the controllers.
var (
	holdMu   sync.Mutex
	holdDir  string
	holdMark *Marker
	holdNow  atomic.Pointer[string] // the sentence while held; nil when not
	onLift   []func()
)

// SetHold tells this process what the store's marker says. The server calls it once, before
// any controller starts. m is nil for a store that was never restored.
func SetHold(dir string, m *Marker) {
	holdMu.Lock()
	defer holdMu.Unlock()
	holdDir, holdMark = dir, m
	holdNow.Store(nil)
	if m != nil && m.Held {
		why := fmt.Sprintf("this control plane was restored from backup %s at %s and holds every write outside this machine (DNS records, certificate orders and their challenges) until a person says it is the live one: nextgen restore live",
			m.Backup, m.At.UTC().Format(time.RFC3339))
		holdNow.Store(&why)
	}
}

// Held says whether this control plane holds its outward writes, and why, in one sentence
// that ends with the command that lifts the hold. It is true from a restore until a person
// lifts it, and false for a store that was never restored. It is safe from any goroutine and
// costs one atomic load: a controller asks it before every write, removal, order or
// challenge outside the machine, and does none of them while it is true.
func Held() (held bool, why string) {
	if w := holdNow.Load(); w != nil {
		return true, *w
	}
	return false, ""
}

// OnLift registers f to be called once, on its own goroutine, when the hold is lifted: a
// controller's way to run its pass again at once.
func OnLift(f func()) {
	holdMu.Lock()
	defer holdMu.Unlock()
	onLift = append(onLift, f)
}

// HoldState gives the marker as this process knows it, for status; nil if never restored.
func HoldState() *Marker {
	holdMu.Lock()
	defer holdMu.Unlock()
	if holdMark == nil {
		return nil
	}
	m := *holdMark
	return &m
}

// Lift ends the hold: by is the person, at the time. The marker is rewritten first, through
// a file beside it and a rename, so the lift survives a restart; then this process stops
// holding. It is an error when nothing is held.
func Lift(by string, at time.Time) (Marker, error) {
	holdMu.Lock()
	defer holdMu.Unlock()
	switch {
	case holdMark == nil:
		return Marker{}, errors.New("this control plane was not restored: it holds nothing")
	case !holdMark.Held && holdMark.LiftedAt != nil:
		return *holdMark, fmt.Errorf("nothing is held: %s said this control plane is the live one at %s", holdMark.LiftedBy, holdMark.LiftedAt.UTC().Format(time.RFC3339))
	case !holdMark.Held:
		return *holdMark, errors.New("nothing is held")
	}
	m := *holdMark
	at = at.UTC().Truncate(time.Millisecond)
	m.Held, m.LiftedAt, m.LiftedBy = false, &at, by
	b, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return Marker{}, err
	}
	path := filepath.Join(holdDir, MarkerName)
	os.Remove(path + ".tmp")
	if err := writeFile(path+".tmp", append(b, '\n')); err != nil {
		return Marker{}, err
	}
	if err := os.Rename(path+".tmp", path); err != nil {
		return Marker{}, err
	}
	if err := SyncDir(holdDir); err != nil {
		return Marker{}, err
	}
	holdMark = &m
	holdNow.Store(nil)
	for _, f := range onLift {
		go f()
	}
	return m, nil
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

// Manifest is a backup's MANIFEST, as scripts/home-trial/backup.sh writes it: three facts, one
// line per file with its SHA-256, and last the id of the root key and a MAC under a key
// derived from it (`nextgen backup mac`). The MAC covers every byte before its own line, so
// every file's name and hash is covered, and with them every byte restore reads or places.
type Manifest struct {
	SnapshotIndex uint64
	LogLast       uint64
	Made          string
	Files         map[string]string // path under the backup, slash separated -> SHA-256 in hex
	KeyID         string            // the root key the MAC was made under; "" with no MAC
	MAC           []byte            // nil for a MANIFEST with no MAC line
	Body          []byte            // the bytes the MAC covers
}

// macLine starts the MANIFEST's last line.
const macLine = "mac hmac-sha256 "

// allowed are the only files a backup may name: what backup.sh writes. Restore places the
// ones under server/ and reads tokens; a MANIFEST that names anything else is refused, so no
// stray file, directory or database reaches the store's directory.
var allowed = regexp.MustCompile(`^(server/snap/[0-9a-f]{16}\.(snap|data)|server/raft/(history/)?[0-9a-f]{16}\.seg|server/raft/retained|server/secrets\.sealed|tokens|agent/key|agent/incarnation)$`)

// Backup is one backup's directory, opened as a root: no name read through it leaves the
// directory, and a symbolic link that points out of it is refused by the operating system
// (os.Root, Go's own; the agent's internal/agent/beneath does the same for the node and is
// not imported here).
type Backup struct {
	Root *os.Root
	M    Manifest
}

// OpenBackup opens from and parses its MANIFEST. It does not check the MAC: the caller does,
// with the key, before it reads anything else.
func OpenBackup(from string) (*Backup, error) {
	root, err := os.OpenRoot(from)
	if err != nil {
		return nil, fmt.Errorf("%s is not a backup's directory: %v", from, err)
	}
	b, err := root.ReadFile("MANIFEST")
	if err != nil {
		root.Close()
		return nil, fmt.Errorf("%s is not a backup made by backup.sh: it has no MANIFEST", from)
	}
	m, err := ParseManifest(b)
	if err != nil {
		root.Close()
		return nil, fmt.Errorf("%s: %v", filepath.Join(from, "MANIFEST"), err)
	}
	return &Backup{Root: root, M: m}, nil
}

// ParseManifest parses a MANIFEST's bytes. Every file line must name a file backup.sh writes.
func ParseManifest(b []byte) (Manifest, error) {
	m := Manifest{Files: map[string]string{}, Body: b}
	if i := bytes.LastIndex(b, []byte("\n"+macLine)); i >= 0 {
		last := strings.TrimSuffix(string(b[i+1+len(macLine):]), "\n")
		mac, err := hex.DecodeString(last)
		if err != nil || len(mac) != sha256.Size {
			return m, fmt.Errorf("the MAC line is not %d hex digits, or is not the last line", 2*sha256.Size)
		}
		m.MAC, m.Body = mac, b[:i+1]
	}
	var err error
	for n, line := range strings.Split(strings.TrimSuffix(string(m.Body), "\n"), "\n") {
		switch {
		case strings.HasPrefix(line, "snapshot_index "):
			m.SnapshotIndex, err = strconv.ParseUint(strings.TrimPrefix(line, "snapshot_index "), 10, 64)
		case strings.HasPrefix(line, "log_last "):
			m.LogLast, err = strconv.ParseUint(strings.TrimPrefix(line, "log_last "), 10, 64)
		case strings.HasPrefix(line, "made "):
			m.Made = strings.TrimPrefix(line, "made ")
		case strings.HasPrefix(line, "key_id "):
			m.KeyID = strings.TrimPrefix(line, "key_id ")
		case len(line) > 66 && line[64:66] == "  ":
			p := strings.TrimPrefix(line[66:], "./")
			if _, herr := hex.DecodeString(line[:64]); herr != nil {
				err = fmt.Errorf("not a file's line")
				break
			}
			if !allowed.MatchString(p) {
				err = fmt.Errorf("names %q, which is not a file backup.sh writes: nothing but a store's snapshot, log and sealed secrets, the token file and a node's key is taken from a backup", p)
				break
			}
			if _, dup := m.Files[p]; dup {
				err = fmt.Errorf("names %q twice", p)
				break
			}
			m.Files[p] = line[:64]
		case strings.TrimSpace(line) == "":
		default:
			err = fmt.Errorf("not a line backup.sh writes")
		}
		if err != nil {
			return m, fmt.Errorf("line %d: %v", n+1, err)
		}
	}
	if m.Made == "" || len(m.Files) == 0 {
		return m, fmt.Errorf("names no files or no time: not a whole MANIFEST")
	}
	return m, nil
}

// Seal returns the two lines `nextgen backup mac` appends to a MANIFEST that has none: the
// key's id, then the MAC over everything before the MAC's line, the key's id included.
func Seal(manifest []byte, keyID string, mac func(body []byte) ([]byte, error)) ([]byte, error) {
	m, err := ParseManifest(manifest)
	if err != nil {
		return nil, err
	}
	if m.MAC != nil || m.KeyID != "" {
		return nil, fmt.Errorf("the MANIFEST already carries a MAC")
	}
	if len(manifest) == 0 || manifest[len(manifest)-1] != '\n' {
		return nil, fmt.Errorf("the MANIFEST does not end with a newline")
	}
	body := append(bytes.Clone(manifest), []byte("key_id "+keyID+"\n")...)
	sum, err := mac(body)
	if err != nil {
		return nil, err
	}
	return append(body, []byte(macLine+hex.EncodeToString(sum)+"\n")...), nil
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

// ReadVerified reads the manifest's file rel from the backup, once, and returns its bytes
// only if they have the SHA-256 the manifest records. What the caller then uses is what was
// checked, whatever happens to the file afterwards.
func (b *Backup) ReadVerified(rel string) ([]byte, error) {
	want, ok := b.M.Files[rel]
	if !ok {
		return nil, fmt.Errorf("the backup's MANIFEST does not name %s", rel)
	}
	fi, err := b.Root.Lstat(rel)
	if err != nil {
		return nil, fmt.Errorf("the backup lacks %s, which its MANIFEST names (%v)", rel, err)
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("%s in the backup is not a regular file", rel)
	}
	data, err := b.Root.ReadFile(rel)
	if err != nil {
		return nil, fmt.Errorf("%s in the backup does not read: %v", rel, err)
	}
	sum := sha256.Sum256(data)
	if got := hex.EncodeToString(sum[:]); got != want {
		return nil, fmt.Errorf("%s in the backup does not match its MANIFEST (sha256 %s…, recorded %s…): the backup is damaged", rel, got[:12], want[:12])
	}
	return data, nil
}

// CopyTree copies every manifest file under prefix into dst/under, each read once and
// checked (ReadVerified), mode 0600 in directories 0700, synced. dst is a root too: nothing
// is written outside it.
func (b *Backup) CopyTree(prefix string, dst *os.Root, under string) (int, error) {
	files := b.M.Under(prefix)
	if err := dst.MkdirAll(under, 0o700); err != nil {
		return 0, err
	}
	dirs := map[string]bool{under: true}
	for _, rel := range files {
		data, err := b.ReadVerified(prefix + rel)
		if err != nil {
			return 0, err
		}
		to := path.Join(under, rel)
		if err := dst.MkdirAll(path.Dir(to), 0o700); err != nil {
			return 0, err
		}
		for d := path.Dir(to); len(d) >= len(under); d = path.Dir(d) {
			dirs[d] = true
		}
		f, err := dst.OpenFile(to, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return 0, err
		}
		_, err = f.Write(data)
		if err == nil {
			err = f.Sync()
		}
		if cerr := f.Close(); err == nil {
			err = cerr
		}
		if err != nil {
			return 0, err
		}
	}
	for d := range dirs {
		f, err := dst.Open(d)
		if err != nil {
			return 0, err
		}
		err = f.Sync()
		f.Close()
		if err != nil {
			return 0, err
		}
	}
	return len(files), nil
}

// Lock takes the lock that a restore and a server of one store's directory exclude each
// other by: the file DIR.lock beside the directory, since a restore renames the directory
// itself. A restore holds it exclusively from its first check to its last line; a server
// holds it shared for as long as it runs. Neither waits: the error says who holds it. The
// lock goes when the returned file is closed or the process ends.
func Lock(dir string, exclusive bool) (*os.File, error) {
	if err := os.MkdirAll(filepath.Dir(dir), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(dir+".lock", os.O_RDWR|os.O_CREATE, 0o600)
	if err != nil {
		return nil, err
	}
	how := syscall.LOCK_SH
	if exclusive {
		how = syscall.LOCK_EX
	}
	if err := syscall.Flock(int(f.Fd()), how|syscall.LOCK_NB); err != nil {
		f.Close()
		if exclusive {
			return nil, fmt.Errorf("a server, or another restore, holds %s.lock: stop the server first (on a machine set up by install.sh: systemctl stop nextgen-agent nextgen-gateway nextgen-server)", dir)
		}
		return nil, fmt.Errorf("a restore of %s is at work (it holds %s.lock): start the server when it has ended", dir, dir)
	}
	return f, nil
}

// ScratchPrefix names a restore's scratch directories beside the store's directory.
func ScratchPrefix(dir string) string {
	return filepath.Join(filepath.Dir(dir), "."+filepath.Base(dir)+".restore-")
}

// Sweep removes the scratch directories earlier restores of dir left behind: a restore that
// was killed or lost power. The caller holds the exclusive lock, so none is in use. It
// returns the ones it removed.
func Sweep(dir string) ([]string, error) {
	old, _ := filepath.Glob(ScratchPrefix(dir) + "*")
	var gone []string
	for _, d := range old {
		if err := os.RemoveAll(d); err != nil {
			return gone, fmt.Errorf("%s, left by an earlier restore, could not be removed: %v", d, err)
		}
		gone = append(gone, d)
	}
	return gone, nil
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

// PlaceBytes puts b at dst, mode 0600 and owned by this process's user: written beside dst,
// synced, then renamed over it. A file already at dst is first renamed to aside.
func PlaceBytes(b []byte, dst, aside string) error {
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

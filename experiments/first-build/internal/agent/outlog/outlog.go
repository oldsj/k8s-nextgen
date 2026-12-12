// Package outlog reads an execution's output as the node holds it (plans/home-cluster.md,
// 1.1). The supervisor copies the instance's output to the execution's log and, when log would
// pass its limit, moves it to log.1 and starts log again (package sandbox); when the execution
// ends, the agent cuts log to its last bytes and removes log.1 (Cut). So the node holds a
// window of the output: log.1, then log.
//
// Each byte of the output has a position: how many bytes the execution wrote before it. A
// cursor is a position, in decimal. It names no file, so a file number used again cannot move
// it: on ext4 the new log takes the inode number the rotation just freed. The position of log's
// first byte, its base, is in a note, log.pos, which the supervisor writes each time it starts a
// log (Mark) and Cut writes again; log.1 ends where log begins. A cursor before the window's
// first byte says how many bytes were lost, and the read goes on from the first byte held.
//
// An execution whose supervisor kept no note (one of an earlier release) and whose log has
// rotated has no positions: it can be read from its end, and a cursor into it is refused.
package outlog

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
)

// The files of an execution's directory this package reads.
const (
	Log   = "log"
	Older = "log.1"
	Note  = "log.pos"
)

// unplaced is the cursor of a read of an execution without positions.
const unplaced = "unplaced"

// ErrUnplaced is returned for a cursor into an execution without positions.
var ErrUnplaced = errors.New("this execution's output was rotated by a supervisor that kept no positions (one of an earlier release): it can be read from its end, not followed")

// note is log.pos. Inode names the log it describes and Older the log.1 beside it (0 for
// none), so a reader that opened its files around a rotation sees that they do not match and
// opens them again. While the reader holds a file open, its number is not given to another.
type note struct {
	Inode uint64 `json:"inode"`
	Base  int64  `json:"base"`
	Older uint64 `json:"older"`
}

// inodeOf is a file's number. A variable, so a test can give every file the same number.
var inodeOf = func(st os.FileInfo) uint64 {
	if s, ok := st.Sys().(*syscall.Stat_t); ok {
		return uint64(s.Ino)
	}
	return 0
}

// Reader reads at most the size asked of an execution's output, from the files as they were
// when it opened: a rotation after that does not move what it reads.
type Reader struct {
	f     [2]*os.File // log.1 and log; nil when absent
	size  [2]int64
	base  [2]int64 // the position of each file's first byte
	pos   int64
	end   int64
	known bool // positions are known
	// Held is how many bytes the node holds for the execution: log.1's and log's.
	Held int64
	// Lost is how many bytes after the cursor the node no longer holds.
	Lost int64
}

// Open opens the window of dir's output and places the read: the last size bytes with
// fromEnd, else from cursor ("" is the oldest byte held).
func Open(dir, cursor string, fromEnd bool, size int64) (*Reader, error) {
	if size < 0 {
		return nil, fmt.Errorf("a read of %d bytes", size)
	}
	r := &Reader{}
	// log first, then log.1, then the note; again when they do not describe one moment, as
	// between a rotation (or a cut) and its note. No note at all is not waited for.
	for try := 0; ; try++ {
		r.Close()
		ino, err := r.open(dir)
		if err != nil {
			return nil, err
		}
		n, hasNote := readNote(dir)
		switch {
		case hasNote && r.f[1] != nil && n.Inode == ino[1] && (r.f[0] == nil || n.Older == ino[0]):
			r.base[1], r.known = n.Base, true
		case !hasNote && r.f[0] == nil:
			r.base[1], r.known = 0, true // no rotation and no note: the log starts at 0
		}
		if r.known || !hasNote || try == 8 {
			break
		}
		time.Sleep(time.Duration(1<<try) * time.Millisecond) // a quarter second in all
	}
	if !r.known {
		r.base[1] = r.size[0] // positions of this read only
	}
	r.base[0] = r.base[1] - r.size[0]
	start, end := r.base[1], r.base[1]+r.size[1]
	if r.f[0] != nil {
		start = r.base[0]
	}
	r.Held = end - start
	switch {
	case fromEnd:
		r.pos = max(start, end-size)
	case cursor == "":
		r.pos = start
	default:
		c, err := strconv.ParseInt(cursor, 10, 64)
		switch {
		case cursor == unplaced || (err == nil && !r.known):
			r.Close()
			return nil, ErrUnplaced
		case err != nil || c < 0:
			r.Close()
			return nil, fmt.Errorf("cursor %q is not a position", cursor)
		case c < start:
			r.Lost, r.pos = start-c, start
		default:
			r.pos = min(c, end) // a cursor past the end reads nothing
		}
	}
	r.end = min(end, r.pos+size)
	return r, nil
}

// open opens log, then log.1, and gives their numbers.
func (r *Reader) open(dir string) ([2]uint64, error) {
	var ino [2]uint64
	var err error
	if r.f[1], ino[1], r.size[1], err = open(filepath.Join(dir, Log)); err != nil {
		return ino, err
	}
	if r.f[0], ino[0], r.size[0], err = open(filepath.Join(dir, Older)); err != nil {
		r.Close()
		return ino, err
	}
	return ino, nil
}

// open opens p if it is a regular file: a link is not followed, and a FIFO or a device is not
// waited on. Anything else reads as absent: the node holds no output there.
func open(p string) (*os.File, uint64, int64, error) {
	f, err := os.OpenFile(p, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		if os.IsNotExist(err) || errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.ENXIO) {
			return nil, 0, 0, nil
		}
		return nil, 0, 0, err
	}
	st, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, 0, 0, err
	}
	if !st.Mode().IsRegular() {
		f.Close()
		return nil, 0, 0, nil
	}
	return f, inodeOf(st), st.Size(), nil
}

func readNote(dir string) (note, bool) {
	var n note
	f, _, size, err := open(filepath.Join(dir, Note))
	if err != nil || f == nil {
		return n, false
	}
	defer f.Close()
	if size > 1024 {
		return n, false
	}
	b, err := io.ReadAll(io.LimitReader(f, 1024))
	return n, err == nil && json.Unmarshal(b, &n) == nil
}

// Read reads the next bytes of the read into p, and io.EOF after the last.
func (r *Reader) Read(p []byte) (int, error) {
	if r.pos >= r.end {
		return 0, io.EOF
	}
	i := 1
	if r.pos < r.base[1] {
		i = 0
	}
	off := r.pos - r.base[i]
	k := min(int64(len(p)), r.end-r.pos, r.size[i]-off)
	n, err := r.f[i].ReadAt(p[:k], off)
	r.pos += int64(n)
	if err == io.EOF && n > 0 {
		err = nil
	}
	if err == io.EOF {
		// The file is shorter than it was when the read opened: nothing more to read.
		r.end = r.pos
	}
	return n, err
}

// Cursor is the cursor after the bytes read so far.
func (r *Reader) Cursor() string {
	if !r.known {
		return unplaced
	}
	return strconv.FormatInt(r.pos, 10)
}

// Close closes the files.
func (r *Reader) Close() {
	for i := range r.f {
		if r.f[i] != nil {
			r.f[i].Close()
			r.f[i] = nil
		}
	}
}

// Base is the position of the first byte of dir's log, and whether it is known: from the
// note, which may still describe the log just moved to log.1 if a rotation stopped before its
// note was written; 0 with no note and no log.1; unknown with no note and a log.1.
func Base(dir string) (int64, bool) {
	_, ino1, _, _ := stat(filepath.Join(dir, Log))
	ok0, ino0, size0, _ := stat(filepath.Join(dir, Older))
	n, hasNote := readNote(dir)
	switch {
	case hasNote && n.Inode == ino1 && ino1 != 0:
		return n.Base, true
	case hasNote && ok0 && n.Inode == ino0:
		return n.Base + size0, true
	case !hasNote && !ok0:
		return 0, true
	}
	return 0, false
}

func stat(p string) (bool, uint64, int64, error) {
	st, err := os.Lstat(p)
	if err != nil || !st.Mode().IsRegular() {
		return false, 0, 0, err
	}
	return true, inodeOf(st), st.Size(), nil
}

// Mark writes the note for dir's log as it is now: its first byte is at position base, and the
// log.1 beside it, if any, is the one before it. The supervisor calls it each time it starts a
// log.
func Mark(dir string, base int64) error {
	_, ino1, _, err := stat(filepath.Join(dir, Log))
	if err != nil {
		return err
	}
	_, ino0, _, _ := stat(filepath.Join(dir, Older))
	b, _ := json.Marshal(note{Inode: ino1, Base: base, Older: ino0})
	// Replaced whole, without a sync: readers wait for the note while it lags its log, and
	// after a crash Base finds the base from the log.1 the note still describes.
	p := filepath.Join(dir, Note)
	if err := os.WriteFile(p+".tmp", b, 0o600); err != nil {
		return err
	}
	return os.Rename(p+".tmp", p)
}

// Cut keeps the last limit bytes of dir's log and removes log.1. The execution has ended:
// nothing writes the log any more. The note is written again with the cut log's base, so a
// cursor keeps its place, and one into what was cut says how much was lost.
func Cut(dir string, limit int64) {
	base, known := Base(dir)
	os.Remove(filepath.Join(dir, Older))
	p := filepath.Join(dir, Log)
	f, _, size, err := open(p)
	if err != nil || f == nil {
		return
	}
	defer f.Close()
	if size > limit {
		b := make([]byte, limit)
		n, _ := f.ReadAt(b, size-limit)
		if state.WriteFile(p, b[:n], 0o600) != nil {
			return
		}
		base += size - int64(n)
	}
	if known {
		Mark(dir, base)
	}
}

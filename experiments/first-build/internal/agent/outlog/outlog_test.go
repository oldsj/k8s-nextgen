package outlog

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func read(t *testing.T, dir, cursor string, fromEnd bool, size int64) (string, *Reader) {
	t.Helper()
	r, err := Open(dir, cursor, fromEnd, size)
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	b, err := io.ReadAll(r)
	if err != nil {
		t.Fatal(err)
	}
	return string(b), r
}

// node plays the supervisor on dir: it appends to log, and rotates as the supervisor does.
type node struct {
	t    *testing.T
	dir  string
	base int64 // the position of log's first byte
}

func (n *node) write(s string) {
	f, err := os.OpenFile(filepath.Join(n.dir, Log), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		n.t.Fatal(err)
	}
	f.WriteString(s)
	f.Close()
}

func (n *node) start() {
	n.write("")
	if err := Mark(n.dir, 0); err != nil {
		n.t.Fatal(err)
	}
}

func (n *node) rotate() {
	st, err := os.Stat(filepath.Join(n.dir, Log))
	if err != nil {
		n.t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(n.dir, Log), filepath.Join(n.dir, Older)); err != nil {
		n.t.Fatal(err)
	}
	n.write("")
	n.base += st.Size()
	if err := Mark(n.dir, n.base); err != nil {
		n.t.Fatal(err)
	}
}

// lines is "line N\n" for N from a to b, each 10 bytes.
func lines(a, b int) string {
	var s strings.Builder
	for i := a; i <= b; i++ {
		fmt.Fprintf(&s, "line %04d\n", i)
	}
	return s.String()
}

// A cursor keeps its place across rotations and the cut, and a cursor the node no longer
// holds says how many bytes were lost. Run twice: with the files' own numbers, and with every
// file given the same number, as ext4 gives the new log the number the rotation just freed (a
// cursor that named a file by its number then read the wrong file and lost nothing).
func TestCursor(t *testing.T) {
	for _, same := range []bool{false, true} {
		t.Run(fmt.Sprintf("same number %v", same), func(t *testing.T) {
			if same {
				old := inodeOf
				inodeOf = func(os.FileInfo) uint64 { return 7 }
				defer func() { inodeOf = old }()
			}
			cursor(t)
		})
	}
}

func cursor(t *testing.T) {
	n := &node{t: t, dir: t.TempDir()}
	if got, r := read(t, n.dir, "", false, 10); got != "" || r.Held != 0 || r.Cursor() != "0" {
		t.Fatalf("no log: %q held %d cursor %q", got, r.Held, r.Cursor())
	}
	n.start()
	n.write(lines(1, 10)) // positions 0 to 100
	got, r := read(t, n.dir, "", true, 20)
	if got != lines(9, 10) || r.Held != 100 || r.Cursor() != "100" {
		t.Fatalf("from the end: %q held %d cursor %s", got, r.Held, r.Cursor())
	}
	got, r = read(t, n.dir, "30", false, 20)
	if got != lines(4, 5) || r.Lost != 0 || r.Cursor() != "50" {
		t.Fatalf("from 30: %q lost %d cursor %s", got, r.Lost, r.Cursor())
	}
	keep := r.Cursor() // 50, in the first log
	n.rotate()
	n.write(lines(11, 20))
	got, r = read(t, n.dir, keep, false, 1000)
	if got != lines(6, 20) || r.Lost != 0 || r.Held != 200 {
		t.Fatalf("across one rotation: %q lost %d held %d", got, r.Lost, r.Held)
	}
	// Two rotations more: the file the cursor was in is gone, and log and log.1 are files
	// that came after it. 50 bytes of the first log and the whole second are lost.
	n.rotate()
	n.write(lines(21, 30))
	n.rotate()
	n.write(lines(31, 35))
	got, r = read(t, n.dir, keep, false, 1000)
	if got != lines(21, 35) || r.Lost != 150 || r.Held != 150 || r.Cursor() != "350" {
		t.Fatalf("after three rotations: %q lost %d held %d cursor %s", got, r.Lost, r.Held, r.Cursor())
	}
	// A cursor past the end reads nothing.
	if got, r = read(t, n.dir, "999999", false, 1000); got != "" || r.Lost != 0 {
		t.Fatalf("past the end: %q lost %d", got, r.Lost)
	}
	// The end: the log is cut to its last 20 bytes and log.1 goes.
	at := "330"
	end := "350"
	Cut(n.dir, 20)
	got, r = read(t, n.dir, at, false, 1000)
	if got != lines(34, 35) || r.Lost != 0 || r.Held != 20 {
		t.Fatalf("a cursor in what the cut kept: %q lost %d held %d", got, r.Lost, r.Held)
	}
	got, r = read(t, n.dir, end, false, 1000)
	if got != "" || r.Lost != 0 {
		t.Fatalf("a cursor at the end after the cut: %q lost %d", got, r.Lost)
	}
	got, r = read(t, n.dir, "300", false, 1000)
	if got != lines(34, 35) || r.Lost != 30 {
		t.Fatalf("a cursor into what the cut dropped: %q lost %d", got, r.Lost)
	}
}

// A follow that had read all of a log when it rotated holds the position where the new log
// begins; when the execution ends under the limit and log.1 is removed, nothing after that
// position is lost (the first round's cursor named the removed file and said lost).
func TestCaughtUpAtTheEnd(t *testing.T) {
	n := &node{t: t, dir: t.TempDir()}
	n.start()
	n.write(lines(1, 10))
	_, r := read(t, n.dir, "", false, 1000)
	at := r.Cursor() // 100: all of the first log
	n.rotate()
	n.write(lines(11, 12))
	Cut(n.dir, 1000)
	if _, err := os.Stat(filepath.Join(n.dir, Older)); !os.IsNotExist(err) {
		t.Fatalf("log.1 after the cut: %v", err)
	}
	if got, r := read(t, n.dir, at, false, 1000); got != lines(11, 12) || r.Lost != 0 {
		t.Fatalf("from %s after the end: %q lost %d", at, got, r.Lost)
	}
}

// An execution whose supervisor kept no note: before a rotation its positions start at 0;
// after one it reads from its end, and a cursor into it is refused rather than misplaced.
func TestNoNote(t *testing.T) {
	dir := t.TempDir()
	n := &node{t: t, dir: dir}
	n.write(lines(1, 3))
	if got, r := read(t, dir, "10", false, 100); got != lines(2, 3) || r.Cursor() != "30" {
		t.Fatalf("no note, no rotation: %q cursor %s", got, r.Cursor())
	}
	os.Rename(filepath.Join(dir, Log), filepath.Join(dir, Older))
	n.write(lines(4, 5))
	got, r := read(t, dir, "", true, 20)
	if got != lines(4, 5) || r.Cursor() != unplaced {
		t.Fatalf("no note, rotated, from the end: %q cursor %s", got, r.Cursor())
	}
	for _, c := range []string{"30", unplaced} {
		if _, err := Open(dir, c, false, 100); !errors.Is(err, ErrUnplaced) {
			t.Fatalf("cursor %s into a rotated log without a note: %v", c, err)
		}
	}
}

// A link or a FIFO at log is no output held, answered at once.
func TestNotAFile(t *testing.T) {
	dir := t.TempDir()
	secret := filepath.Join(t.TempDir(), "secret")
	os.WriteFile(secret, []byte("not output\n"), 0o600)
	if err := os.Symlink(secret, filepath.Join(dir, Log)); err != nil {
		t.Fatal(err)
	}
	if got, r := read(t, dir, "", false, 100); got != "" || r.Held != 0 {
		t.Fatalf("a link: %q held %d", got, r.Held)
	}
	os.Remove(filepath.Join(dir, Log))
	if err := syscall.Mkfifo(filepath.Join(dir, Log), 0o600); err != nil {
		t.Fatal(err)
	}
	t0 := time.Now()
	if got, r := read(t, dir, "", false, 100); got != "" || r.Held != 0 || time.Since(t0) > time.Second {
		t.Fatalf("a FIFO: %q held %d after %s", got, r.Held, time.Since(t0))
	}
}

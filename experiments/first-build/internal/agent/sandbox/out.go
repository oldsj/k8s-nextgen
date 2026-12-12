//go:build linux

package sandbox

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"

	"github.com/oldsj/k8s-nextgen/internal/agent/outlog"
)

// An instance's output goes through a FIFO in its execution's directory, not straight into
// the log: the supervisor copies it to `log` and moves `log` to `log.1` when it would pass the
// limit, so the two files together stay under twice the limit however fast the instance
// writes. runsc gets the FIFO opened for reading and writing, so the FIFO always has a reader:
// with the supervisor dead, a write blocks once the pipe's 64 KiB buffer is full, and does not
// fail, until `supervise --wait` reads again.
const outName = "out"

// openOut makes the FIFO, opens its reading end for the copier, then the end runsc writes to.
func openOut(execDir string) (r, w *os.File, err error) {
	p := filepath.Join(execDir, outName)
	if err := unix.Mkfifo(p, 0o600); err != nil && !errors.Is(err, unix.EEXIST) {
		return nil, nil, err
	}
	if r, err = openReader(p); err != nil {
		return nil, nil, err
	}
	if w, err = os.OpenFile(p, os.O_RDWR, 0); err != nil {
		r.Close()
		return nil, nil, err
	}
	return r, w, nil
}

// openReader opens a FIFO for reading without waiting for a writer, then reads it blocking.
// With no writer left, a read returns end of file.
func openReader(p string) (*os.File, error) {
	fd, err := unix.Open(p, unix.O_RDONLY|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	if err := unix.SetNonblock(fd, false); err != nil {
		unix.Close(fd)
		return nil, err
	}
	return os.NewFile(uintptr(fd), p), nil
}

// copyOut copies r into execDir/log until end of file, rotating at limit bytes. Each log it
// starts gets a note of the position of its first byte (outlog.Mark), so a reader's cursor is
// a position that no rotation moves. It closes done when it returns.
func copyOut(r io.ReadCloser, execDir string, limit int64, done chan<- struct{}) {
	defer close(done)
	defer r.Close()
	p := filepath.Join(execDir, "log")
	var f *os.File
	var size int64
	open := func() {
		f, _ = os.OpenFile(p, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		size = 0
		if st, err := os.Stat(p); err == nil {
			size = st.Size()
		}
	}
	open()
	// A copier started again on a running execution (supervise --wait) carries on the note;
	// one whose execution rotated under a supervisor that kept none keeps none either.
	base, known := outlog.Base(execDir)
	if known {
		outlog.Mark(execDir, base)
	}
	buf := make([]byte, 64<<10)
	for {
		n, err := r.Read(buf)
		if n > 0 {
			if limit > 0 && size > 0 && size+int64(n) > limit {
				if f != nil {
					f.Close()
				}
				os.Rename(p, p+".1")
				base += size
				open()
				if known {
					outlog.Mark(execDir, base)
				}
			}
			if f != nil {
				f.Write(buf[:n])
			}
			size += int64(n)
		}
		if err != nil {
			break
		}
	}
	if f != nil {
		f.Close()
	}
}

// outFor starts the copier on an execution's FIFO for `supervise --wait`. An execution with no
// FIFO wrote its log directly; there is nothing to copy.
func outFor(execDir string, limit int64) chan struct{} {
	done := make(chan struct{})
	r, err := openReader(filepath.Join(execDir, outName))
	if err != nil {
		close(done)
		return done
	}
	go copyOut(r, execDir, limit, done)
	return done
}

// drained waits for the copier to read the last of the output, at most 2 s: a process that
// outlives the sandbox and still holds the FIFO must not hold up the exit record.
func drained(done <-chan struct{}) {
	select {
	case <-done:
	case <-time.After(2 * time.Second):
	}
}

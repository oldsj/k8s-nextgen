package store

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
)

// One read at a time. A goroutine that holds a view and opens a second read can stop every
// read of the store: when as many goroutines as there are reader connections each hold one
// and ask for another, none is given back until the views' budgets end. That happened in
// controller:outcomes, where four workers each held a view and asked for an object's history
// from a pool of four connections.
//
// The check is always on. Every read notes its goroutine and the place that opened it. A read
// begun by a goroutine that still holds a view fails at once with ErrNestedRead, naming both
// places. Go cannot make the nesting a compile error, so this is the nearest: it fails on the
// first run of the path, not only when the pool happens to be full. Nesting across goroutines
// (a view held on one, a read begun on another that the first waits for) is not seen here; it
// fails after the connection wait instead (readers.go).
//
// Each pair of places is also reported once on standard error, and appended to the file
// NEXTGEN_READ_CHECK names, if any: the stage scripts set it and fail when the file is not
// empty. A view that is never closed is found the same way, at its goroutine's next read.
//
// Cost: finding the goroutine and the caller takes a few microseconds per read (inference;
// not measured).
var ErrNestedRead = errors.New("store: nested read")

type heldRead struct {
	g    uint64
	site string
}

var (
	heldMu   sync.Mutex
	heldBy   = map[uint64][]*heldRead{}
	heldSaid = map[string]bool{}
)

// noteRead records a read about to begin on this goroutine. If the goroutine already holds a
// view it records nothing and returns ErrNestedRead, naming both places.
func noteRead() (*heldRead, error) {
	h := &heldRead{g: goid(), site: readSite()}
	heldMu.Lock()
	defer heldMu.Unlock()
	if open := heldBy[h.g]; len(open) > 0 {
		first := open[len(open)-1].site
		if key := first + "|" + h.site; !heldSaid[key] {
			heldSaid[key] = true
			line := fmt.Sprintf("store: nested read: a goroutine that holds a view opened at %s opens another read at %s; when every reader connection is held this way all reads stop until a budget ends\n", first, h.site)
			os.Stderr.WriteString(line)
			if p := os.Getenv("NEXTGEN_READ_CHECK"); p != "" {
				if f, err := os.OpenFile(p, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0o600); err == nil {
					f.WriteString(line)
					f.Close()
				}
			}
		}
		return nil, fmt.Errorf("%w: this goroutine holds a view opened at %s and opens another read at %s; close the view first, or read through it", ErrNestedRead, first, h.site)
	}
	heldBy[h.g] = append(heldBy[h.g], h)
	return h, nil
}

// forgetRead ends a record: the view closed, or the read never opened. Twice is harmless.
func forgetRead(h *heldRead) {
	if h == nil {
		return
	}
	heldMu.Lock()
	defer heldMu.Unlock()
	open := heldBy[h.g]
	for i, x := range open {
		if x == h {
			open = append(open[:i], open[i+1:]...)
			break
		}
	}
	if len(open) == 0 {
		delete(heldBy, h.g)
	} else {
		heldBy[h.g] = open
	}
}

// goid is the calling goroutine's number, read from its stack's first line. The runtime
// offers no other way.
func goid() uint64 {
	var b [40]byte
	s := strings.TrimPrefix(string(b[:runtime.Stack(b[:], false)]), "goroutine ")
	if i := strings.IndexByte(s, ' '); i > 0 {
		s = s[:i]
	}
	id, _ := strconv.ParseUint(s, 10, 64)
	return id
}

// readSite is the first caller outside this package and its member: "controllers/outcomes.go:150".
// The conformance package counts as outside, so its checks name their own lines.
func readSite() string {
	var pcs [24]uintptr
	fr := runtime.CallersFrames(pcs[:runtime.Callers(2, pcs[:])])
	for {
		f, more := fr.Next()
		if !strings.Contains(f.Function, "/internal/store.") && !strings.Contains(f.Function, "/internal/store/member.") &&
			!strings.Contains(f.Function, "/internal/store/internal/") {
			return filepath.Base(filepath.Dir(f.File)) + "/" + filepath.Base(f.File) + ":" + strconv.Itoa(f.Line)
		}
		if !more {
			return "?"
		}
	}
}

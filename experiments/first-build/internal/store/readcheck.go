package store

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
)

// A check for one defect: a goroutine that holds a view and opens a second read. The store
// has a fixed number of reader connections (four by default). When that many goroutines each
// hold one and ask for another, every read of the store stops until the views' budgets end.
// That happened in controller:outcomes, where four workers each held a view and asked for an
// object's history.
//
// With NEXTGEN_TEST_HOOKS=1 every read notes its goroutine and the place that opened it, and a
// read begun by a goroutine that still holds a view is reported once for each pair of places,
// on standard error, and appended to the file NEXTGEN_READ_CHECK names, if any. The stages run
// with the hooks, so they find the shape without having to hit the stall. Without the hooks
// nothing is noted and a read costs what it did. A view that is never closed is reported the
// same way, at its goroutine's next read.
var readCheck = os.Getenv("NEXTGEN_TEST_HOOKS") == "1"

type heldRead struct {
	g    uint64
	site string
}

var (
	heldMu   sync.Mutex
	heldBy   = map[uint64][]*heldRead{}
	heldSaid = map[string]bool{}
)

// noteRead reports a nested read, then records this one. It returns nil without the hooks.
func noteRead() *heldRead {
	if !readCheck {
		return nil
	}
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
	}
	heldBy[h.g] = append(heldBy[h.g], h)
	return h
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
// offers no other way; this runs under the test hooks only.
func goid() uint64 {
	var b [40]byte
	s := strings.TrimPrefix(string(b[:runtime.Stack(b[:], false)]), "goroutine ")
	if i := strings.IndexByte(s, ' '); i > 0 {
		s = s[:i]
	}
	id, _ := strconv.ParseUint(s, 10, 64)
	return id
}

// readSite is the first caller outside this package: "controllers/outcomes.go:150".
func readSite() string {
	var pcs [24]uintptr
	fr := runtime.CallersFrames(pcs[:runtime.Callers(2, pcs[:])])
	for {
		f, more := fr.Next()
		if !strings.Contains(f.Function, "/internal/store.") && !strings.Contains(f.Function, "/internal/store/") {
			return filepath.Base(filepath.Dir(f.File)) + "/" + filepath.Base(f.File) + ":" + strconv.Itoa(f.Line)
		}
		if !more {
			return "?"
		}
	}
}

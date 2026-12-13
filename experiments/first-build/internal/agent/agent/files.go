//go:build linux

package agent

// Declared files by digest: the node's half of node protocol 15 (plans/release-11.md, decision 9
// and slice F3; "Build log: F2", "For slice F3").
//
// Since release 11 a session at 15 sends a stored file by its SHA-256 and size, with no content.
// The node keeps a copy of each content it was given, under its state directory, in one folder
// for each tenant (contentsDir): only root reaches it. An execution that needs a content the node
// does not hold asks for it on the session the set came on, after the set came: one FileRequest
// for each tenant and digest, however many instances use it, naming an instance of that tenant
// that the last set sent that digest. The control plane answers each request with one
// FileContent, in the order of the requests; an answer names only its digest, so the requests
// for one digest are matched to their answers in order. The bytes are checked against the digest
// and the size before anything is written. Bytes that do not match are not written, and every
// execution that waits for the content fails before its process runs, naming the file (R0114,
// in the node's words). An answer with an error and no bytes is not a failure: the control plane
// gives one when the set the request was made under is no longer its last (a content retired, an
// instance moved), so a newer set is coming or has come. The node asks again under the newer
// set, if an instance of it still uses the content, and meanwhile fails nothing. While it waits
// the execution is reported pulling, as for an image, so the control plane does not count it
// lost. A content no instance of the last
// set uses is removed from the node's copy. A file sent with its bytes (carried inline from
// release 10, or to a session below 15) is written as before. The parts that touch no session
// are in filecontent.go.

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// contentUser is the first instance of the last set that is sent a content, and its size.
type contentUser struct {
	inst ident.ID
	name string
	gen  int64
	size int64
}

// contentWait is the executions waiting for one content: done closes when it is written, or
// when it cannot be, with err saying why.
type contentWait struct {
	done chan struct{}
	err  string
}

// fetcher holds the node's copy and the fetches of one agent process. Its maps are guarded by
// mu; the session loop alone sends requests, so they go out in the order they are recorded.
type fetcher struct {
	ag   *Agent
	dir  string
	kick chan struct{} // a new wait: the session loop asks for what is missing

	mu      sync.Mutex
	c       *nodeproto.Conn             // the session's connection; nil with none
	setSeen bool                        // a set came on this session: requests may go
	sets    int64                       // how many sets came, on any session
	users   map[contentKey]contentUser  // each content the last set sends by digest
	insts   []ident.ID                  // the instances of the last set, for testAskAs
	pending requests                    // the requests on this session awaiting answers
	asked   map[contentKey]bool         // a request on this session awaits its answer
	refused map[contentKey]int64        // refused under that set: asked again only under a newer one
	waits   map[contentKey]*contentWait // contents an execution waits for
}

func newFetcher(ag *Agent) *fetcher {
	return &fetcher{ag: ag, dir: filepath.Join(ag.o.Dir, contentsDir), kick: make(chan struct{}, 1),
		users: map[contentKey]contentUser{}, pending: requests{}, asked: map[contentKey]bool{},
		refused: map[contentKey]int64{}, waits: map[contentKey]*contentWait{}}
}

// begin starts a session: nothing is asked on it until its first set came.
func (f *fetcher) begin(c *nodeproto.Conn) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.c, f.setSeen = c, false
	f.pending, f.asked, f.refused = requests{}, map[contentKey]bool{}, map[contentKey]int64{}
}

// end ends the session: its requests will not be answered. The waits stay, and the next
// session's first set asks again for what they need.
func (f *fetcher) end(c *nodeproto.Conn) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.c == c {
		f.c, f.setSeen = nil, false
		f.pending, f.asked, f.refused = requests{}, map[contentKey]bool{}, map[contentKey]int64{}
	}
}

func (f *fetcher) poke() {
	select {
	case f.kick <- struct{}{}:
	default:
	}
}

func (f *fetcher) path(k contentKey) string { return contentPath(f.dir, k) }

// read is the node's copy of k, checked against its digest and size; the caller holds mu. A copy
// that does not match is removed and reported as missing, so it is fetched again.
func (f *fetcher) read(k contentKey, size int64) ([]byte, error) {
	r, err := os.Open(f.path(k))
	if err != nil {
		return nil, err
	}
	b, err := io.ReadAll(io.LimitReader(r, nodeproto.MaxFilesBytes+1))
	r.Close()
	if err != nil {
		return nil, err
	}
	if ok, got := matches(k, size, b); !ok {
		os.Remove(f.path(k))
		f.ag.logf("the node's copy of %s did not match it (%d bytes, sha256 %s): removed, to be fetched again", k, len(b), got)
		return nil, fs.ErrNotExist
	}
	return b, nil
}

// write keeps b as the node's copy of k; the caller holds mu and has checked b.
func (f *fetcher) write(k contentKey, b []byte) error { return writeContent(f.dir, k, b) }

// resolve gives an execution's files with their bytes: a file sent with its bytes as it came, a
// file sent by digest from the node's copy, fetched first when the node lacks it. It blocks until
// every content is there, one cannot be had (a FileError naming the first file that needs it),
// or the execution is told to stop (stopped).
func (f *fetcher) resolve(a nodeproto.Assignment, stopc <-chan struct{}) (out []nodeproto.File, stopped bool, ferr *sandbox.FileError) {
	out = make([]nodeproto.File, len(a.Files))
	copy(out, a.Files)
	got := map[contentKey][]byte{}
	for i := range out {
		d := out[i].Digest
		if d == nil {
			continue
		}
		k, err := keyOf(a.Tenant, d)
		if err != nil {
			return nil, false, &sandbox.FileError{Path: out[i].Path, Err: fmt.Errorf("the node refuses this file: %v", err)}
		}
		b, ok := got[k]
		if !ok {
			var stop bool
			if b, stop, err = f.content(k, d.Size, stopc); stop {
				return nil, true, nil
			} else if err != nil {
				return nil, false, &sandbox.FileError{Path: out[i].Path, Err: err}
			}
			got[k] = b
		}
		out[i].Content = b
	}
	return out, false, nil
}

// content is the bytes of k from the node's copy, waiting for its fetch when the node lacks it.
func (f *fetcher) content(k contentKey, size int64, stopc <-chan struct{}) ([]byte, bool, error) {
	for try := 0; ; try++ {
		f.mu.Lock()
		b, err := f.read(k, size)
		if err == nil {
			f.mu.Unlock()
			return b, false, nil
		}
		if !errors.Is(err, fs.ErrNotExist) {
			f.mu.Unlock()
			return nil, false, fmt.Errorf("reading the node's copy of content sha256 %s: %v", k.sum, err)
		}
		if try == 3 {
			// Written and gone again three times: each set in between dropped every user.
			f.mu.Unlock()
			return nil, false, fmt.Errorf("the node's copy of content sha256 %s was removed each time it came", k.sum)
		}
		w := f.waits[k]
		if w == nil {
			w = &contentWait{done: make(chan struct{})}
			f.waits[k] = w
		}
		f.mu.Unlock()
		f.poke()
		select {
		case <-w.done:
			if w.err != "" {
				return nil, false, errors.New(w.err)
			}
		case <-stopc:
			return nil, true, nil
		}
	}
}

// assign takes a new set on the session c: it records the first instance that is sent each
// content by digest, and removes from the node's copy every content no instance of it uses.
func (f *fetcher) assign(c *nodeproto.Conn, set []nodeproto.Assignment) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.c != c {
		return
	}
	f.setSeen = true
	f.sets++
	clear(f.refused) // each was refused under an older set: asked again under this one
	f.users, f.insts = map[contentKey]contentUser{}, nil
	for _, a := range set {
		f.insts = append(f.insts, a.Instance)
		for _, fl := range a.Files {
			if fl.Digest == nil {
				continue
			}
			k, err := keyOf(a.Tenant, fl.Digest)
			if err != nil {
				continue // the execution refuses the file itself
			}
			if _, ok := f.users[k]; !ok {
				f.users[k] = contentUser{inst: a.Instance, name: a.Name, gen: a.Generation, size: fl.Digest.Size}
			}
		}
	}
	f.clean()
}

// clean removes each content no instance of the last set uses, and anything else in the node's
// copy that is not a content, such as a write cut short; the caller holds mu.
func (f *fetcher) clean() {
	cleanContents(f.dir, func(k contentKey) bool { _, ok := f.users[k]; return ok }, func(k contentKey) {
		f.ag.logf("file %s: removed from the node's copy: no instance of the set uses it", k)
	})
}

// ask sends a FileRequest on c for each content an execution waits for that the node lacks and
// that no request on c awaits. It names the first instance of the last set that is sent the
// content. It returns false when a send fails.
func (f *fetcher) ask(c *nodeproto.Conn) bool {
	f.mu.Lock()
	if f.c != c || !f.setSeen {
		f.mu.Unlock()
		return true
	}
	var keys []contentKey
	for k, w := range f.waits {
		if _, wait := f.refused[k]; f.asked[k] || wait {
			continue
		}
		if _, err := os.Stat(f.path(k)); err == nil {
			close(w.done) // written since the wait began; the reader checks it
			delete(f.waits, k)
			continue
		}
		if _, ok := f.users[k]; ok {
			keys = append(keys, k)
		}
	}
	sort.Slice(keys, func(i, j int) bool {
		return keys[i].tenant < keys[j].tenant || keys[i].tenant == keys[j].tenant && keys[i].sum < keys[j].sum
	})
	var qs []nodeproto.FileRequest
	for _, k := range keys {
		u := f.users[k]
		inst := testAskAs(k.sum, u.inst, f.insts, f.ag)
		f.asked[k] = true
		f.pending.push(request{key: k, size: u.size, inst: inst, set: f.sets})
		qs = append(qs, nodeproto.FileRequest{Instance: inst, Generation: u.gen, SHA256: k.sum})
		f.ag.logf("file %s: asked, as instance %s generation %d", k, u.name, u.gen)
	}
	f.mu.Unlock()
	for i := range qs {
		if err := c.Send(nodeproto.Msg{FileRequest: &qs[i]}); err != nil {
			return false
		}
	}
	return true
}

// answer takes one FileContent: the oldest request for its digest on this session. The bytes are
// checked against the digest and the size the set gave before anything is written; on a
// mismatch nothing is written, and the executions waiting for the content fail with the node's
// words. An error, with no bytes, fails nothing: it is asked again under a newer set.
func (f *fetcher) answer(m *nodeproto.FileContent) {
	f.mu.Lock()
	defer f.mu.Unlock()
	r, ok := f.pending.pop(m.SHA256)
	if !ok {
		f.ag.logf("file content sha256 %s came, and was not asked for: not kept", m.SHA256)
		return
	}
	delete(f.asked, r.key)
	b := testLie(m.SHA256, m.Content, f.ag)
	_, used := f.users[r.key]
	w := f.waits[r.key]
	why := ""
	switch v, got := judge(m, b, r, used, f.sets); v {
	case vRefusedUnused:
		// No instance of the last set uses the content: whatever waits for it is being stopped.
		f.ag.logf("file %s: refused (%s), and no instance of the set uses it now", r.key, m.Error)
		return
	case vRefusedOlder:
		// A newer set came after the request: ask again under it.
		f.ag.logf("file %s: refused under an older set (%s); asked again under the newer one", r.key, m.Error)
		f.poke()
		return
	case vRefusedWait:
		// The control plane's last set is newer than this node's: it is on its way. Nothing
		// fails; the executions that need the content wait, reported pulling.
		f.refused[r.key] = r.set
		f.ag.logf("file %s: refused (%s): a newer set is coming, and it is asked again then", r.key, m.Error)
		return
	case vMismatch:
		why = fmt.Sprintf("the bytes the control plane sent for content sha256 %s do not match it: %d bytes, sha256 %s, where the set says %d bytes; nothing was written", r.key.sum, len(b), got, r.size)
	case vUnused:
		f.ag.logf("file %s: fetched, %d bytes, and not kept: no instance of the set uses it now", r.key, len(b))
		return
	default:
		if err := f.write(r.key, b); err != nil {
			why = fmt.Sprintf("writing the node's copy of content sha256 %s: %v", r.key.sum, err)
		} else {
			f.ag.logf("file %s: fetched, %d bytes, checked and kept", r.key, len(b))
		}
	}
	if why != "" {
		f.ag.logf("file %s: not kept: %s", r.key, why)
	}
	if w != nil {
		w.err = why
		close(w.done)
		delete(f.waits, r.key)
	}
}

// testLie is a test hook for scripts/files.sh (plans/release-11.md, F3): with NEXTGEN_TEST_HOOKS=1
// and NEXTGEN_TEST_FILE_LIE=FILE, the content whose SHA-256 FILE holds comes with its first byte
// changed, as from a control plane that sends other bytes of the same size. The bytes are changed
// as they come, before any check. It is off unless both are set and FILE names the digest.
func testLie(sum string, b []byte, ag *Agent) []byte {
	p := os.Getenv("NEXTGEN_TEST_FILE_LIE")
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" || p == "" || len(b) == 0 {
		return b
	}
	if w, err := os.ReadFile(p); err != nil || strings.TrimSpace(string(w)) != sum {
		return b
	}
	out := append([]byte(nil), b...)
	out[0] ^= 0xff
	ag.logf("test hook: content sha256 %s came with its first byte changed", sum)
	return out
}

// testAskAs is a test hook for scripts/files.sh (F3): with NEXTGEN_TEST_HOOKS=1 and
// NEXTGEN_TEST_FILE_ASK_AS=FILE, a request for the content whose SHA-256 FILE holds names another
// instance of the set than the one sent it, so the control plane refuses it with an error and no
// bytes, as it does for a set it has replaced. It is off unless both are set, FILE names the
// digest, and the set has another instance.
func testAskAs(sum string, inst ident.ID, set []ident.ID, ag *Agent) ident.ID {
	p := os.Getenv("NEXTGEN_TEST_FILE_ASK_AS")
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" || p == "" {
		return inst
	}
	if w, err := os.ReadFile(p); err != nil || strings.TrimSpace(string(w)) != sum {
		return inst
	}
	for _, o := range set {
		if o != inst {
			ag.logf("test hook: content sha256 %s asked for as instance %s, which the set does not send it", sum, o)
			return o
		}
	}
	return inst
}

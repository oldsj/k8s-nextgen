package agent

// The parts of the node's copy of declared files that touch no session and no sandbox (files.go):
// what a content is called and where it lies, whether bytes are the content a digest names, which
// request an answer is for, and what is done with an answer. They carry no build tag, so their
// test runs on any machine.

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// contentsDir is the node's copy of declared files' contents, in the agent's state directory:
// DIR/file-contents/TENANT/SHA256, where TENANT is the tenant's path with "." for "/" ("root",
// "root.a", "root.a.b"). The folders are 0700 and each content 0400, all root's.
const contentsDir = "file-contents"

// contentKey is one content as one tenant holds it on the node.
type contentKey struct {
	tenant string // the tenant's folder: "root", "root.a"
	sum    string // the SHA-256 of the bytes, 64 lower-case hex digits
}

func (k contentKey) String() string {
	return "content sha256 " + k.sum + " of tenant " + strings.ReplaceAll(k.tenant, ".", "/")
}

// keyOf is the content a file sent by digest names, in the instance's tenant. Both go into a
// path on the node, so each is checked to be what it says: a tenant name of letters, digits and
// hyphens, and a SHA-256 in lower-case hex.
func keyOf(tenant []string, d *nodeproto.FileDigest) (contentKey, error) {
	for _, t := range tenant {
		if !nameLike(t) {
			return contentKey{}, fmt.Errorf("the tenant path %q is not one of names", strings.Join(tenant, "/"))
		}
	}
	if !hexSum(d.SHA256) {
		return contentKey{}, fmt.Errorf("the digest %q is not a SHA-256, 64 lower-case hex digits", d.SHA256)
	}
	if d.Size < 0 || d.Size > nodeproto.MaxFilesBytes {
		return contentKey{}, fmt.Errorf("the content's size %d is not 0 to %d bytes", d.Size, nodeproto.MaxFilesBytes)
	}
	return contentKey{tenant: strings.Join(append([]string{"root"}, tenant...), "."), sum: d.SHA256}, nil
}

func nameLike(s string) bool {
	if s == "" || len(s) > 63 || s[0] == '-' || s[len(s)-1] == '-' {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

func hexSum(s string) bool {
	if len(s) != 2*sha256.Size {
		return false
	}
	for _, c := range s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// matches says whether b is the content k names at the size the set gives, and the SHA-256 of b.
func matches(k contentKey, size int64, b []byte) (bool, string) {
	s := sha256.Sum256(b)
	got := hex.EncodeToString(s[:])
	return got == k.sum && int64(len(b)) == size, got
}

func contentPath(dir string, k contentKey) string { return filepath.Join(dir, k.tenant, k.sum) }

// writeContent keeps b as the node's copy of k under dir; the caller has checked b.
func writeContent(dir string, k contentKey, b []byte) error {
	for _, d := range []string{dir, filepath.Join(dir, k.tenant)} {
		if err := os.Mkdir(d, 0o700); err != nil && !errors.Is(err, fs.ErrExist) {
			return err
		}
		if err := os.Chmod(d, 0o700); err != nil { // the umask does not apply
			return err
		}
	}
	return state.WriteFile(contentPath(dir, k), b, 0o400)
}

// cleanContents removes from dir each content used does not keep, and anything else that is not
// a content, such as a write cut short; removed is told each content it removed.
func cleanContents(dir string, used func(contentKey) bool, removed func(contentKey)) {
	tenants, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	for _, t := range tenants {
		td := filepath.Join(dir, t.Name())
		if !t.IsDir() {
			os.Remove(td)
			continue
		}
		es, _ := os.ReadDir(td)
		left := 0
		for _, e := range es {
			k := contentKey{tenant: t.Name(), sum: e.Name()}
			if hexSum(e.Name()) && e.Type().IsRegular() && used(k) {
				left++
				continue
			}
			if os.RemoveAll(filepath.Join(td, e.Name())) == nil && hexSum(e.Name()) {
				removed(k)
			}
		}
		if left == 0 {
			os.Remove(td)
		}
	}
}

// request is one FileRequest awaiting its answer: the content it asks for, the size the set
// gives it, the instance it named, and the set it was made under (fetcher.sets).
type request struct {
	key  contentKey
	size int64
	inst ident.ID
	set  int64
}

// requests are the requests on one session awaiting their answers, for each SHA-256 oldest
// first. An answer names only its digest, and the control plane answers in the order it is
// asked, so an answer is for the oldest request for its digest.
type requests map[string][]request

func (q requests) push(r request) { q[r.key.sum] = append(q[r.key.sum], r) }

// pop is the request an answer for sum is for, and false when none awaits one.
func (q requests) pop(sum string) (request, bool) {
	l := q[sum]
	if len(l) == 0 {
		return request{}, false
	}
	if q[sum] = l[1:]; len(l) == 1 {
		delete(q, sum)
	}
	return l[0], true
}

// verdict is what the node does with one answer.
type verdict int

const (
	vRefusedUnused verdict = iota // an error, and no instance of the last set uses the content
	vRefusedOlder                 // an error under a set older than the last: asked again at once
	vRefusedWait                  // an error under the last set: a newer is coming, asked again then
	vMismatch                     // bytes that are not the content: not written, the waiters fail
	vUnused                       // the content, and no instance of the last set uses it now
	vKeep                         // the content: written
)

// judge is what the node does with the answer m, whose bytes as they came are b, to the request
// r. used says whether an instance of the last set uses r's content, and sets is how many sets
// came. An error with no bytes never fails anything: the control plane refuses a request made
// under a set it has replaced, so a newer set is coming or has come. Bytes fail the waiters only
// when they are not the content. got is the SHA-256 of b.
func judge(m *nodeproto.FileContent, b []byte, r request, used bool, sets int64) (v verdict, got string) {
	ok, got := matches(r.key, r.size, b)
	switch {
	case m.Error != "" && !used:
		return vRefusedUnused, got
	case m.Error != "" && sets > r.set:
		return vRefusedOlder, got
	case m.Error != "":
		return vRefusedWait, got
	case !ok:
		return vMismatch, got
	case !used:
		return vUnused, got
	}
	return vKeep, got
}

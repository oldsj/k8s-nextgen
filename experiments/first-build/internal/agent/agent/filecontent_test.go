package agent

// The node's copy of declared files, the parts that touch no session (filecontent.go): bytes
// that are not the content are never kept, an answer is for the oldest request for its digest,
// and a refusal fails nothing. The real agent with a control plane is scripts/files.sh's.

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"sort"
	"testing"

	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

func sum(b []byte) string { s := sha256.Sum256(b); return hex.EncodeToString(s[:]) }

func TestAnswerIsJudgedByItsBytes(t *testing.T) {
	body := []byte("listen 8080\n")
	k := contentKey{tenant: "root", sum: sum(body)}
	r := request{key: k, size: int64(len(body)), set: 3}
	other := append([]byte(nil), body...)
	other[0] ^= 0xff
	for _, c := range []struct {
		name string
		m    nodeproto.FileContent
		used bool
		sets int64
		want verdict
	}{
		{"the content", nodeproto.FileContent{SHA256: k.sum, Content: body}, true, 3, vKeep},
		{"one byte changed", nodeproto.FileContent{SHA256: k.sum, Content: other}, true, 3, vMismatch},
		{"one byte short", nodeproto.FileContent{SHA256: k.sum, Content: body[:len(body)-1]}, true, 3, vMismatch},
		{"no bytes and no error", nodeproto.FileContent{SHA256: k.sum}, true, 3, vMismatch},
		{"the content, no longer used", nodeproto.FileContent{SHA256: k.sum, Content: body}, false, 4, vUnused},
		{"refused under the last set", nodeproto.FileContent{SHA256: k.sum, Error: "content sha256 x could not be read: not found"}, true, 3, vRefusedWait},
		{"refused after a newer set", nodeproto.FileContent{SHA256: k.sum, Error: "no instance of this node's assignment set is sent content"}, true, 4, vRefusedOlder},
		{"refused, no longer used", nodeproto.FileContent{SHA256: k.sum, Error: "x"}, false, 4, vRefusedUnused},
		// An error is a refusal whatever bytes come with it: it never fails an execution.
		{"refused with other bytes", nodeproto.FileContent{SHA256: k.sum, Content: other, Error: "x"}, true, 3, vRefusedWait},
	} {
		if v, _ := judge(&c.m, c.m.Content, r, c.used, c.sets); v != c.want {
			t.Errorf("%s: verdict %d, want %d", c.name, v, c.want)
		}
	}
	// The empty content is a content like any other.
	e := contentKey{tenant: "root", sum: sum(nil)}
	if v, _ := judge(&nodeproto.FileContent{SHA256: e.sum}, nil, request{key: e}, true, 0); v != vKeep {
		t.Errorf("the empty content: verdict %d, want %d", v, vKeep)
	}
}

func TestAnswersMatchRequestsInOrder(t *testing.T) {
	a := contentKey{tenant: "root", sum: sum([]byte("a"))}
	a2 := contentKey{tenant: "root.t", sum: a.sum} // the same bytes in another tenant
	b := contentKey{tenant: "root", sum: sum([]byte("b"))}
	q := requests{}
	q.push(request{key: a, set: 1})
	q.push(request{key: b, set: 1})
	q.push(request{key: a2, set: 2})
	if r, ok := q.pop(a.sum); !ok || r.key != a || r.set != 1 {
		t.Fatalf("first answer for a: %+v %v", r, ok)
	}
	if r, ok := q.pop(a.sum); !ok || r.key != a2 || r.set != 2 {
		t.Fatalf("second answer for a: %+v %v", r, ok)
	}
	if _, ok := q.pop(a.sum); ok {
		t.Fatal("a third answer for a matched a request")
	}
	if r, ok := q.pop(b.sum); !ok || r.key != b {
		t.Fatalf("answer for b: %+v %v", r, ok)
	}
	if len(q) != 0 {
		t.Fatalf("requests left: %v", q)
	}
}

func TestKeyOfRefusesWhatIsNotAName(t *testing.T) {
	s := sum([]byte("x"))
	k, err := keyOf([]string{"a", "b"}, &nodeproto.FileDigest{SHA256: s, Size: 1})
	if err != nil || k.tenant != "root.a.b" || k.sum != s {
		t.Fatalf("keyOf: %+v %v", k, err)
	}
	for _, c := range []struct {
		tenant []string
		d      nodeproto.FileDigest
	}{
		{[]string{".."}, nodeproto.FileDigest{SHA256: s, Size: 1}},
		{[]string{"a/b"}, nodeproto.FileDigest{SHA256: s, Size: 1}},
		{[]string{""}, nodeproto.FileDigest{SHA256: s, Size: 1}},
		{nil, nodeproto.FileDigest{SHA256: "../" + s[3:], Size: 1}},
		{nil, nodeproto.FileDigest{SHA256: "ABCDEF" + s[6:], Size: 1}},
		{nil, nodeproto.FileDigest{SHA256: s[1:], Size: 1}},
		{nil, nodeproto.FileDigest{SHA256: s, Size: -1}},
		{nil, nodeproto.FileDigest{SHA256: s, Size: nodeproto.MaxFilesBytes + 1}},
	} {
		if k, err := keyOf(c.tenant, &c.d); err == nil {
			t.Errorf("keyOf(%q, %+v) = %+v, want an error", c.tenant, c.d, k)
		}
	}
}

func TestCopyLayoutAndCleaning(t *testing.T) {
	dir := filepath.Join(t.TempDir(), contentsDir)
	one, two := []byte("one\n"), []byte("two\n")
	k1 := contentKey{tenant: "root", sum: sum(one)}
	k2 := contentKey{tenant: "root.t", sum: sum(two)}
	k3 := contentKey{tenant: "root.t", sum: sum(one)} // the same bytes, held again by tenant t
	for k, b := range map[contentKey][]byte{k1: one, k2: two, k3: one} {
		if err := writeContent(dir, k, b); err != nil {
			t.Fatal(err)
		}
	}
	for p, want := range map[string]os.FileMode{
		dir:                        0o700 | os.ModeDir,
		filepath.Join(dir, "root"): 0o700 | os.ModeDir,
		contentPath(dir, k2):       0o400,
	} {
		if fi, err := os.Stat(p); err != nil || fi.Mode() != want {
			t.Errorf("%s: %v %v, want %v", p, fi.Mode(), err, want)
		}
	}
	if b, _ := os.ReadFile(contentPath(dir, k3)); string(b) != "one\n" {
		t.Errorf("tenant t's copy: %q", b)
	}
	// A write cut short, a stray file, and a folder that is not a content.
	os.WriteFile(filepath.Join(dir, "root", "."+k1.sum+".tmp123"), []byte("o"), 0o600)
	os.WriteFile(filepath.Join(dir, "stray"), nil, 0o600)
	os.Mkdir(filepath.Join(dir, "root.t", sum([]byte("dir"))), 0o700)

	var removed []string
	keep := map[contentKey]bool{k1: true, k3: true}
	cleanContents(dir, func(k contentKey) bool { return keep[k] }, func(k contentKey) { removed = append(removed, k.String()) })
	sort.Strings(removed)
	want := []string{
		"content sha256 " + sum([]byte("dir")) + " of tenant root/t",
		"content sha256 " + k2.sum + " of tenant root/t",
	}
	sort.Strings(want)
	if len(removed) != len(want) || removed[0] != want[0] || removed[1] != want[1] {
		t.Errorf("removed %q, want %q", removed, want)
	}
	left := map[string]bool{}
	filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			rel, _ := filepath.Rel(dir, p)
			left[rel] = true
		}
		return nil
	})
	if len(left) != 2 || !left[filepath.Join("root", k1.sum)] || !left[filepath.Join("root.t", k3.sum)] {
		t.Errorf("left after cleaning: %v", left)
	}

	// Nothing used: every content and every tenant's folder goes.
	cleanContents(dir, func(contentKey) bool { return false }, func(contentKey) {})
	if es, err := os.ReadDir(dir); err != nil || len(es) != 0 {
		t.Errorf("left after cleaning all: %v %v", es, err)
	}
}

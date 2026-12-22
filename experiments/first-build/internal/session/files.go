package session

import (
	"fmt"
	"slices"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Declared files in the assignment (plans/home-cluster.md, 1.2). An instance runs with every
// file its workload's revision declares, or does not start. Two cases send an instance
// without its files, and each sends in their place a secret delivery whose Error says why:
// every agent since protocol version 7 refuses to start an instance with such a delivery, and
// reports the error as its start error (R0109), so the instance does not run without them.

// filesWithheld is the name of the delivery sent in place of an instance's files. It names no
// secret of the store: plan refuses a file at or below the secrets' place, and the delivery
// holds no value.
const filesWithheld = "declared-files"

// withhold replaces a's files with the delivery that refuses its start, saying why.
func withhold(a *nodeproto.Assignment, why string) {
	n := len(a.Files)
	a.Files = []nodeproto.File{}
	a.Secrets = append(a.Secrets, nodeproto.SecretDelivery{Secret: filesWithheld, Deliver: "file",
		Path: nodeproto.SecretPlace + filesWithheld, Mode: 0o400, User: -1, Values: []nodeproto.SecretValue{},
		Error: fmt.Sprintf("the instance's %d declared files were not sent: %s", n, why)})
}

// filesForVersion leaves out every file for a session below nodeproto.FilesSince, whose agent
// would ignore them and start the instance without them.
func filesForVersion(set []nodeproto.Assignment, protocol int) {
	if protocol >= nodeproto.FilesSince {
		return
	}
	for i := range set {
		if len(set[i].Files) > 0 {
			withhold(&set[i], fmt.Sprintf("the node's agent speaks protocol version %d, below %d, and cannot deliver them; the instance starts once the agent is upgraded", protocol, nodeproto.FilesSince))
		}
	}
}

// Framed is an instance whose declared files the node's last assignment set withheld because,
// with them, the set would pass one frame: the node, what the set would encode to with every
// file, and what one set may encode to. The diagnoses controller opens R0115 on its workload
// while it is so (plans/home-cluster.md, 1.2, fix round).
type Framed struct {
	Node       string
	Generation int64
	Total, Cap int
}

// fitFrame withholds files, one instance at a time, until size() fits nodeproto.AssignBudget.
// A set over the frame would not be sent at all and the session would end, with every instance
// on the node; this way only the instances whose files do not fit stay unstarted, each saying
// why. The newcomer loses: an instance whose files this node's incarnation was already sent
// (held) keeps them while an instance that is new to it, or a new generation, gives them up;
// within each, the most file bytes first, and among equals the first in the set, which is in
// name order. It returns the positions in set of the instances withheld, and the size with
// every file.
func fitFrame(set []nodeproto.Assignment, size func() int, held func(nodeproto.Assignment) bool) ([]int, int) {
	var out []int
	total := size()
	for n := total; n > nodeproto.AssignBudget; n = size() {
		best, most, kept := -1, 0, true
		for i := range set {
			b := 0
			for _, f := range set[i].Files {
				b += len(f.Content)
			}
			if b == 0 {
				continue
			}
			h := held(set[i])
			if best < 0 || kept && !h || kept == h && b > most {
				best, most, kept = i, b, h
			}
		}
		if best < 0 {
			break
		}
		withhold(&set[best], fmt.Sprintf("the node's assignment set, with them, would pass the %d-byte frame the node protocol carries (R0115); place the workload on another node, or put the files in its image or on a volume", nodeproto.MaxFrame))
		out = append(out, best)
	}
	return out, total
}

// Declared files by digest (node protocol 15; plans/release-11.md, decision 9, slice F2). Since
// release 11 a file's content is stored once in its workload's tenant, and the assignment names
// it by its SHA-256 and size (view, nodeFiles). An agent at 15 keeps each content it was given,
// one folder for each tenant, and asks for one it lacks with a FileRequest. The session answers
// only when the instance the request names is in the set last sent on that same session and was
// sent that digest, and reads the bytes in that instance's tenant: a node is given only content
// its own instances use, and each content once, however many sets carry its digest. A session
// below 15 is sent each content's bytes inline, read here, as release 10 sent them, so its frames
// and its R0115 are as before. A file stored before release 11 holds its bytes and goes inline
// at every version.

// fileKey is one content as one tenant holds it.
type fileKey struct {
	tenant ident.ID
	sum    string
}

// sentFiles is what one instance of a set was sent by digest: its workload's tenant, its
// generation, and each content's SHA-256.
type sentFiles struct {
	tenant     ident.ID
	generation int64
	sums       map[string]bool
}

func byDigest(a nodeproto.Assignment) bool {
	return slices.ContainsFunc(a.Files, func(f nodeproto.File) bool { return f.Digest != nil })
}

// fileTenants is the tenant of each workload in the set with a file sent by digest.
func fileTenants(v store.View, set []nodeproto.Assignment) (map[ident.ID]ident.ID, error) {
	out := map[ident.ID]ident.ID{}
	for _, a := range set {
		if _, ok := out[a.Workload]; ok || !byDigest(a) {
			continue
		}
		w, err := v.ObjectByID(a.Workload)
		if err != nil {
			return nil, err
		}
		out[a.Workload] = w.Tenant
	}
	return out, nil
}

// inlineFiles readies a set for a session below nodeproto.FileDigestSince: each file sent by
// digest gets its content's bytes, read in its workload's tenant, and loses the digest, so the
// frame is the one release 10 sent. A content that cannot be read, such as one that is gone, is
// sent as a file that does not decode (view, nodeFiles), which the node refuses. A content the
// last set carried (kept) is not read again (plans/release-11.md, "What could go wrong", 6). It
// returns the contents this set carries, up to one frame's bytes of them.
func inlineFiles(v store.View, root ident.ID, set []nodeproto.Assignment, tenants map[ident.ID]ident.ID, kept map[fileKey][]byte) map[fileKey][]byte {
	now, size := map[fileKey][]byte{}, 0
	for i := range set {
		for j := range set[i].Files {
			f := &set[i].Files[j]
			if f.Digest == nil {
				continue
			}
			k := fileKey{tenants[set[i].Workload], f.Digest.SHA256}
			b, ok := now[k]
			if !ok {
				if b, ok = kept[k]; !ok {
					var err error
					if b, err = view.StoredContent(v, root, k.tenant, view.ContentOf(k.sum)); err != nil {
						f.Mode, f.Digest = -1, nil
						continue
					}
				}
				if size+len(b) <= nodeproto.MaxFrame {
					now[k], size = b, size+len(b)
				}
			}
			f.Content, f.Digest = b, nil
		}
	}
	return now
}

// filesByDigest is, for each instance of the set with a file sent by digest, what it was sent:
// the only contents a FileRequest on the session is answered for until the next set is sent.
func filesByDigest(set []nodeproto.Assignment, tenants map[ident.ID]ident.ID) map[ident.ID]sentFiles {
	out := map[ident.ID]sentFiles{}
	for _, a := range set {
		for _, f := range a.Files {
			if f.Digest == nil {
				continue
			}
			s, ok := out[a.Instance]
			if !ok {
				s = sentFiles{tenant: tenants[a.Workload], generation: a.Generation, sums: map[string]bool{}}
				out[a.Instance] = s
			}
			s.sums[f.Digest.SHA256] = true
		}
	}
	return out
}

// fileRequest answers one FileRequest with one FileContent of the same digest. It holds the
// bytes when the instance the request names is in the set last sent on this session and was
// sent that digest, read in that instance's workload's tenant. Otherwise it holds an error and
// no bytes, and the log names the node; the error is the same whether or not a content of that
// digest exists anywhere. The generation the request names is logged, not checked: a set sent
// while the node asked may have moved the instance to a new generation with the same file.
func (r *Registry) fileRequest(n *node, c *conn, q *nodeproto.FileRequest) bool {
	ans := nodeproto.FileContent{SHA256: q.SHA256, Content: []byte{}}
	r.mu.Lock()
	s, ok := c.files[q.Instance]
	r.mu.Unlock()
	switch {
	case view.ContentOf(q.SHA256) == "":
		ans.Error = "the request names no SHA-256, 64 lower-case hex digits"
		r.logf("node %s: file request refused: %q is not a SHA-256 (instance %s generation %d)", n.name, q.SHA256, q.Instance, q.Generation)
	case !ok || !s.sums[q.SHA256]:
		ans.Error = fmt.Sprintf("no instance of this node's assignment set is sent content sha256 %s as instance %s", q.SHA256, q.Instance)
		r.logf("node %s: file request refused: content sha256 %s for instance %s generation %d, and no instance of the node's assignment set is sent that content as that instance", n.name, q.SHA256, q.Instance, q.Generation)
	default:
		b, err := r.content(s.tenant, q.SHA256)
		if err != nil {
			ans.Error = fmt.Sprintf("content sha256 %s could not be read: %v", q.SHA256, err)
			r.logf("node %s: file request for content sha256 %s (instance %s generation %d) not answered: %v", n.name, q.SHA256, q.Instance, q.Generation, err)
			break
		}
		ans.Content = b
		r.logf("node %s: file content sha256 %s sent, %d bytes, for instance %s generation %d", n.name, q.SHA256, len(b), q.Instance, q.Generation)
	}
	return c.nc.Send(nodeproto.Msg{FileContent: &ans}) == nil
}

// content is the bytes of the live content of digest sum in the tenant.
func (r *Registry) content(tenant ident.ID, sum string) ([]byte, error) {
	v, err := r.o.Store.Read(r.ctx, r.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	return view.StoredContent(v, r.k.Root, tenant, view.ContentOf(sum))
}

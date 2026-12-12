package api

import (
	"context"
	"net/http"
	"net/url"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// A tenant's stored file contents (plans/release-11.md, decision 7; slice F1): each content's
// digest, size and the workloads whose files use it, from one read, and never a content's
// bytes. A content is held in one tenant and read only by a token that may read it: another
// tenant's, and one that does not exist, get H0101 (decision 2).

// FilesReply is the answer to GET /v1/files.
type FilesReply struct {
	Tenant   string        `json:"tenant"`
	Index    rev.Index     `json:"index"`
	Quota    int64         `json:"quota"` // the tenant's files quota, in bytes
	Held     int64         `json:"held"`  // the bytes of its live contents, each once
	Contents []FileContent `json:"contents"`
}

// FileContent is one stored content of the tenant.
type FileContent struct {
	Name      string   `json:"name"` // the object's name: the digest in base32
	SHA256    string   `json:"sha256"`
	Size      int64    `json:"size"`
	State     string   `json:"state"`     // live, or retiring while a deleted workload holds it
	Workloads []string `json:"workloads"` // the workloads whose files use it, by name
	Files     int      `json:"files"`     // how many files use it
}

// files answers GET /v1/files?tenant=T.
func (s *Server) files(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	t, err := tenantIn(v, r, r.URL.Query().Get("tenant"))
	if err != nil {
		return err
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return err
	}
	kr, err := v.Kind(root.ID, "file_content")
	if err != nil {
		return hide(r, false, err)
	}
	out := FilesReply{Tenant: t.Path, Index: v.Index(), Contents: []FileContent{}}
	if out.Quota, err = admission.FilesQuota(v, t); err != nil {
		return err
	}
	for pos := (store.Position{}); ; {
		page, next, err := v.List(t.ID, kr.Kind, pos, 0)
		if err != nil {
			return err
		}
		for _, o := range page {
			if o.State != store.Live && o.State != store.Retiring {
				continue
			}
			sum, size := view.ContentFacts(kr, o)
			c := FileContent{Name: o.Name, SHA256: sum, Size: size, State: o.State.String(), Workloads: []string{}}
			if o.State == store.Live {
				out.Held += size
			}
			refs, err := v.Referrers(o.ID)
			if err != nil {
				return err
			}
			for _, ref := range refs {
				c.Files++
				if !slices.Contains(c.Workloads, ref.From.Name) {
					c.Workloads = append(c.Workloads, ref.From.Name)
				}
			}
			slices.Sort(c.Workloads)
			out.Contents = append(out.Contents, c)
		}
		if next.Done() {
			break
		}
		pos = next
	}
	slices.SortFunc(out.Contents, func(a, b FileContent) int { return strings.Compare(a.SHA256, b.SHA256) })
	return writeJSON(w, out)
}

// Files asks for a tenant's stored file contents.
func (c *Client) Files(ctx context.Context, tenant string) (FilesReply, error) {
	var out FilesReply
	err := c.get(ctx, "/v1/files", url.Values{"tenant": {tenant}}, &out)
	return out, err
}

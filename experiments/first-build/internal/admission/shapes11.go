package admission

import (
	"encoding/json"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Release 11's shapes (plans/release-11.md, slice S0). Release 11's seed lands whole, ahead of
// the slices that build it: the kind file_content, the file record's content and size, and a
// tenant's files quota. Plan refuses each one that is declared and not built, by name, so
// nothing half-built is applied; the slice that builds it changes its refusal here.
//
// The codes given out with release 11 for later slices are listed with the slice that raises
// them, so the numbers are on record in the code as well as in the plan.
const (
	// CodeFileContentWriter refuses a person's put or delete of a file_content, and a declared
	// file that sets content or size: only the turn writes a content, from a workload's declared
	// files, and sets a file's reference to it (plans/release-11.md, decision 6). It is the
	// rule for good, not a refusal until built: F1 lets the turn's own rows through.
	CodeFileContentWriter = "P0409"

	// Given out, raised by a later slice.
	CodeFilesQuota = "Q0203" // release 11 F1: the changeset passes the tenant's files quota
)

// DefaultTenantFiles is tenant.files's default in the seed, 64Mi: the quota a tenant is given
// when it sets none.
const DefaultTenantFiles = 64 << 20

// checkShapes11 refuses what release 11 declares and does not build. root is the root tenant.
func checkShapes11(root store.Tenant, objs []*pending, add func(kinds.Rejection)) {
	for _, pd := range objs {
		if pd.newKR != nil || pd.kr.Tenant != root.ID {
			continue // a kind of a tenant's own, not the seed's
		}
		name := pd.row.Name
		switch pd.kr.Name {
		case "file_content":
			what := "put"
			if pd.row.Op == entry.Retire {
				what = "delete"
			}
			add(kinds.Rejection{Code: CodeFileContentWriter, Object: name,
				Message: fmt.Sprintf("a file_content is written only from a workload's declared files, and removed with its last use; a person's %s of one is refused", what),
				Help:    "declare the file's text or base64 in the workload: its content is stored once, by digest (plans/release-11.md, decision 6)"})
		case "workload":
			if pd.row.Op == entry.Retire {
				continue
			}
			// Each sub-field is read as it is held, whatever its form: a reference is more than
			// a name once resolved.
			var fs []struct {
				Content json.RawMessage `json:"content"`
				Size    json.RawMessage `json:"size"`
			}
			view.FJSON(pd.kr, pd.object(), kinds.WorkloadFiles, &fs)
			for i, f := range fs {
				for _, set := range []struct {
					field string
					v     json.RawMessage
				}{{"content", f.Content}, {"size", f.Size}} {
					if len(set.v) > 0 && string(set.v) != "null" {
						add(kinds.Rejection{Code: CodeFileContentWriter, Object: name, Field: fmt.Sprintf("files[%d].%s", i, set.field),
							Message: fmt.Sprintf("a declared file's %s is set from its text or base64 when its content is stored, never by a person", set.field),
							Help:    "give the file's text or base64, and leave content and size out"})
					}
				}
			}
		case "tenant":
			if pd.row.Op == entry.Retire {
				continue
			}
			o := pd.object()
			if q := view.FInt(pd.kr, o, kinds.TenantFiles); view.FHas(pd.kr, o, kinds.TenantFiles) && q != DefaultTenantFiles {
				add(kinds.Rejection{Code: CodeNotBuilt, Object: name, Field: "files",
					Message: fmt.Sprintf("files %d: a tenant's files quota is declared and not built in release 11; until it is, only the default, 64Mi, is accepted (plans/release-11.md, F1)", q)})
			}
		}
	}
}

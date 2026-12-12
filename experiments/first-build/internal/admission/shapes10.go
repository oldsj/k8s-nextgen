package admission

import (
	"fmt"
	"net/url"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Release 10's shapes (plans/release-10-shapes.md). Release 10 declares, for three plans at
// once, kinds, fields and values that it does not run. Plan refuses each one that is declared
// and not built, by name, so nothing half-built is applied; the slice that builds it removes
// its refusal here. What is accepted is inert: a tenant's hostnames and memory (two-tenants,
// decision 15) and a volume's backup, backup_every and backup_keep, which nothing reads yet.
//
// The codes given out with release 10 for later slices are listed with the slice that raises
// them, so the numbers are on record in the code as well as in the plans.
const (
	// CodeNotBuilt refuses a value that release 10 declares and does not build.
	CodeNotBuilt = "P0525"
	// CodeSignInWriter refuses a person's write of a sign_in: only `sign-in admit` writes one
	// (plans/first-fifteen-minutes.md, decisions 4 and 6), and release 10 has no admit path.
	CodeSignInWriter = "P0408"

	// Given out, raised by a later slice.
	CodeSecretWriter  = "P0407" // two-tenants G2: an object refers to a secret another actor wrote
	CodeMemoryQuota   = "Q0201" // two-tenants G4: the plan passes the tenant's memory quota
	CodeMemoryParent  = "Q0202" // two-tenants G4: a child's quota is more than its parent has left
	CodeNoBackupWarn  = "W0302" // lose-the-machine L2: a volume with no target is on one disk only
	MaxTenantHostname = 16      // the most names a tenant is given (two-tenants, decision 11)
)

// checkShapes10 refuses what release 10 declares and does not build, and checks the form of
// a tenant's hostnames, which G3's rules will read. root is the root tenant.
func checkShapes10(root store.Tenant, objs []*pending, add func(kinds.Rejection)) {
	for _, pd := range objs {
		if pd.newKR != nil {
			continue
		}
		name := pd.row.Name
		switch pd.kr.Name {
		case "sign_in":
			if pd.kr.Tenant == root.ID {
				add(kinds.Rejection{Code: CodeSignInWriter, Object: name,
					Message: "a sign_in is written only by `nextgen sign-in admit`, and release 10 has no admit path: a gateway's built-in sign-in is declared and not built (plans/first-fifteen-minutes.md, slice 7)"})
			}
			continue
		}
		if pd.row.Op == entry.Retire {
			continue
		}
		o := pd.object()
		switch pd.kr.Name {
		case "domain":
			if view.FStr(pd.kr, o, kinds.DomainCertificates) == "cluster" {
				refuseDeclared(pd.kr, name, "certificates", "R0403", map[string]string{"setting": "certificates", "value": "cluster",
					"ability": "a cluster authority that issues certificates for names under the cluster's own domain"}, add)
			}
		case "volume":
			if from := view.FStr(pd.kr, o, kinds.VolumeFromBackup); from != "" {
				add(kinds.Rejection{Code: CodeNotBuilt, Object: name, Field: "from_backup",
					Message: fmt.Sprintf("from_backup %q is declared and not built in release 10: no node makes a volume from a backup until plans/lose-the-machine.md, L6; leave it empty", from)})
			}
		case "tenant":
			var hs []string
			view.FJSON(pd.kr, o, kinds.TenantHostnames, &hs)
			if len(hs) > MaxTenantHostname {
				add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "hostnames",
					Message: fmt.Sprintf("%d names, and a tenant is given at most %d", len(hs), MaxTenantHostname)})
			}
			seen := map[string]bool{}
			for i, h := range hs {
				switch {
				case !derive.ValidHost(h):
					add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: fmt.Sprintf("hostnames[%d]", i),
						Message: fmt.Sprintf("%q is not a DNS name: lower-case labels, two or more", h)})
				case seen[h]:
					add(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: fmt.Sprintf("hostnames[%d]", i),
						Message: fmt.Sprintf("%q is listed twice", h)})
				}
				seen[h] = true
			}
		case "backup_target":
			if pd.kr.Tenant != root.ID {
				continue
			}
			refused := false
			if pd.row.Tenant != root.ID {
				add(kinds.Rejection{Code: CodeRootOnly, Object: name,
					Message: "a backup_target lives in the root tenant: one target holds the backups of every tenant's volumes"})
				refused = true
			}
			if name != "default" {
				refuseDeclared(pd.kr, name, "", "R0902", map[string]string{"name": name}, add)
				refused = true
			}
			if addr := view.FStr(pd.kr, o, kinds.BackupTargetAddress); !httpsAddress(addr) {
				refuseDeclared(pd.kr, name, "address", "R0903", map[string]string{"address": addr}, add)
				refused = true
			}
			if !refused {
				add(kinds.Rejection{Code: CodeNotBuilt, Object: name,
					Message: "a backup target is declared and not built in release 10: nothing backs a volume up until controller:backups runs (plans/lose-the-machine.md, L1), so a target is refused rather than accepted and left silent"})
			}
		}
	}
}

// httpsAddress says whether s is an https URL with a host, and no user or password in it.
func httpsAddress(s string) bool {
	u, err := url.Parse(s)
	return err == nil && u.Scheme == "https" && u.Host != "" && u.User == nil && u.Opaque == ""
}

// refuseDeclared refuses with one of the kind's declared diagnoses, rendered with its facts.
func refuseDeclared(kr kinds.KindRev, object, field, code string, facts map[string]string, add func(kinds.Rejection)) {
	d, _ := kr.Diagnosis(code)
	r := diag.Render(d, facts)
	add(kinds.Rejection{Code: code, Object: object, Field: field, Message: withHints(r.First, r.More), Help: r.Help, Facts: facts})
}

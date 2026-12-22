package cli

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

const ProblemsUsage = "problems [--tenant T]   (exits 0 when no diagnosis is open in the tenant, 5 when any is)"

// problem is one open diagnosis, ready to print.
type problem struct {
	code, object, since, first, help string
	opened                           rev.Index
}

// Problems prints what is wrong now in one tenant: each open diagnosis, one line each, with its
// code, the object it is about, since when it has been open, its first line and its help
// (plans/one-application.md, decision 8). It is made only of reads the caller may already
// make: the tenant's diagnoses, the kinds the tenant sees, and each open diagnosis's history
// and target. So a token scoped to one tenant is refused another's as every read is. It
// exits 0 when none is open and 5 when any is.
func Problems(args []string) int {
	fs := flag.NewFlagSet("problems", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root); default: the credential's tenant")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err == nil {
		err = cf.defaultTenant(tenant)
	}
	if err != nil || len(pos) != 0 || *tenant == "" {
		return usageErr("problems", "usage: "+ProblemsUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	t := TenantPath(*tenant)
	ps, err := problems(cx, c, t)
	if err != nil {
		return fail(err)
	}
	if len(ps) == 0 {
		fmt.Fprintf(Out, "no problems in %s: no diagnosis is open\n", t)
		return ExitOK
	}
	for _, p := range ps {
		line := fmt.Sprintf("%s %s, open since %s: %s", p.code, p.object, p.since, p.first)
		if p.help != "" {
			line += "; help: " + p.help
		}
		fmt.Fprintln(Out, line)
	}
	return ExitNotConverged
}

// problems reads the tenant's open diagnoses, oldest first.
func problems(cx context.Context, c *api.Client, tenant string) ([]problem, error) {
	ds, err := c.Objects(cx, tenant, "diagnosis")
	if err != nil {
		return nil, err
	}
	var decls map[string]kinds.KindRev // read once, at the first open diagnosis
	var out []problem
	for _, d := range ds {
		if diagStr(d, "state") != "open" {
			continue
		}
		if decls == nil {
			kr, err := c.Kinds(cx, tenant)
			if err != nil {
				return nil, err
			}
			decls = map[string]kinds.KindRev{}
			for _, k := range kr.Kinds {
				decls[k.Name] = k
			}
		}
		p := problem{code: diagStr(d, "code"), object: "the object " + diagStr(d, "target"), opened: d.Index}
		kind := ""
		if o, err := c.ObjectByID(cx, diagStr(d, "target"), ""); err == nil {
			kind, p.object = o.Kind, o.Kind+" "+o.Name
		}
		// Since: the commit time of the diagnosis's first revision. A controller may update an
		// open diagnosis (a certificate's, a sign-in's), so its present index is not always when
		// it opened.
		if hist, err := c.History(cx, d.ID.String()); err == nil {
			for _, h := range hist {
				if h.Index.Compare(p.opened) < 0 {
					p.opened = h.Index
				}
			}
		}
		p.since = "index " + p.opened.String()
		if o, err := c.ObjectByID(cx, d.ID.String(), p.opened.String()); err == nil && o.ReadPoint != nil {
			p.since = o.ReadPoint.Time
		}
		var facts map[string]string
		_ = json.Unmarshal(diagRaw(d, "facts"), &facts)
		if decl, ok := decls[kind].Diagnosis(p.code); ok {
			r := diag.Render(decl, facts)
			p.first, p.help = r.First, r.Help
		} else {
			p.first = "facts " + strings.TrimSpace(string(diagRaw(d, "facts")))
		}
		out = append(out, p)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].opened.Compare(out[j].opened) < 0 })
	return out, nil
}

// diagRaw is an object's field's value as stored, or nil.
func diagRaw(o api.Object, name string) json.RawMessage {
	for _, f := range o.Fields {
		if f.Name == name {
			return f.Value
		}
	}
	return nil
}

// diagStr is a string field's value, or "".
func diagStr(o api.Object, name string) string {
	var s string
	_ = json.Unmarshal(diagRaw(o, name), &s)
	return s
}

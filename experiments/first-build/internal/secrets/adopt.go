package secrets

import (
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Adoption of people's secrets by a fresh store (plans/recoverable.md, A2 and decision 5). An
// earlier store's sealed file, placed in the fresh store's directory as AdoptName, is opened
// under the same root key at start. Its values are sealed to the earlier store's tenant
// identities, which the fresh store does not have; the file's sealed map of tenants says which
// path each identity was. `secret adopt` takes a value by tenant path and name and writes it as
// version 1 of a new secret, how "imported", by whoever ran it. No reply holds a value.

// AdoptRequest is `secret adopt`: the names to take from the earlier store's file for one
// tenant, by path. With no name, every name the file offers for the tenant but the reserved
// ones. Version, with exactly one name, takes that version; otherwise the highest held.
type AdoptRequest struct {
	Names   []string `json:"names,omitempty"`
	Version int64    `json:"version,omitempty"`
}

// Offer is one secret the earlier store's file holds for the tenant: its name, the versions
// whose values it holds, the version adopt takes, and that version's field names. Refused says
// why adopt would not take it. It never holds a value.
type Offer struct {
	Name     string   `json:"name"`
	Versions []int64  `json:"versions"`
	Take     int64    `json:"take"`
	Fields   []string `json:"fields"`
	Refused  string   `json:"refused,omitempty"`
	// Here says the store has this name already as an adopted secret: its version 1 was
	// imported. Adopt with no name passes over it, so a second run takes only the names left.
	Here bool `json:"here,omitempty"`
}

// AdoptReply is what `secret adopt` answers: what the earlier store's file offers for the
// tenant, and each secret written, or with plan that would be. It never holds a value.
type AdoptReply struct {
	Tenant  string  `json:"tenant"`
	From    string  `json:"from"` // the earlier file and the key it is sealed under
	Offers  []Offer `json:"offers"`
	Adopted []Reply `json:"adopted"`
	Taken   []int64 `json:"taken"` // for each of Adopted, the earlier store's version
	// Tenants are the tenant paths the earlier file holds values for, so that a fresh store
	// can declare them before it adopts (scripts/home-trial/install.sh fresh). No value.
	Tenants []string `json:"tenants"`
	// Stopped is set when a write was refused or failed after an earlier name of the same
	// request was written: the refusal, and Left, the names not written, the refused one
	// first. Each of Adopted that has a Result was written. Adopt with no name, run again,
	// takes the names left.
	Stopped string   `json:"stopped,omitempty"`
	Left    []string `json:"left,omitempty"`
}

// Adopting says whether this start found an earlier store's file, whether it made the provider
// file new under the kept key, and how many values and tenants the earlier file holds.
func (f *File) Adopting() (found, made bool, values, tenants int) {
	if f.adopt == nil {
		return false, false, 0, 0
	}
	return true, f.made, len(f.adopt.data.Values), len(f.adopt.tenants)
}

// tenantPaths are the tenant paths the earlier file holds a value for, sorted, each once.
func (f *File) tenantPaths() []string {
	a := f.adopt
	seen := map[string]bool{}
	out := []string{}
	for addr := range a.data.Values {
		i := strings.IndexByte(addr, '/')
		if i < 0 {
			continue
		}
		if p, ok := a.tenants[addr[:i]]; ok && !seen[p] {
			seen[p] = true
			out = append(out, p)
		}
	}
	slices.Sort(out)
	return out
}

// offered is one name the earlier file holds under one tenant identity.
type offered struct {
	tenant   ident.ID
	versions []int64
	twice    bool // the name is held under two identities that both had this path
}

// offers lists what the earlier file holds for a tenant path, by name. It opens no value.
func (f *File) offers(path string) (map[string]*offered, error) {
	a := f.adopt
	if len(a.tenants) == 0 {
		return nil, refused(CodeBadRequest, "%s holds no map of tenants: a build before this one wrote it last, so nothing says which tenant path each value was. Start the earlier store once with this build, which fills the map, and take its sealed file again; or restore the earlier store from a backup", AdoptName)
	}
	out := map[string]*offered{}
	for addr := range a.data.Values {
		i, j := strings.IndexByte(addr, '/'), strings.LastIndexByte(addr, '/')
		if i < 0 || j <= i {
			continue
		}
		if a.tenants[addr[:i]] != path {
			continue
		}
		id, err := ident.Parse(addr[:i])
		n, nerr := strconv.ParseInt(addr[j+1:], 10, 64)
		if err != nil || nerr != nil {
			continue
		}
		name := addr[i+1 : j]
		o := out[name]
		switch {
		case o == nil:
			out[name] = &offered{tenant: id, versions: []int64{n}}
		case o.tenant != id:
			o.twice = true
		default:
			o.versions = append(o.versions, n)
		}
	}
	for _, o := range out {
		slices.Sort(o.versions)
	}
	return out, nil
}

// Adopt plans, and unless planOnly writes, each named secret from the earlier store's file as
// version 1 of a new secret in tenant (a path). Every name is checked before anything is
// written, and any refusal writes nothing: a reserved name in the root tenant (the control
// plane's own, plans/recoverable.md A3), a name the file does not offer, a name the store
// already has, a version the file does not hold.
func (s *Service) Adopt(ctx context.Context, p authz.Principal, tenant string, r AdoptRequest, planOnly bool) (AdoptReply, error) {
	rep := AdoptReply{Tenant: tenant, Offers: []Offer{}, Adopted: []Reply{}, Taken: []int64{}, Tenants: []string{}}
	f := s.Provider
	if f.adopt == nil {
		return rep, refused(CodeBadRequest, "this store's directory holds no %s, so there is nothing to adopt. A fresh store adopts from an earlier store's sealed file placed beside it as %s, under the earlier store's root key", AdoptName, AdoptName)
	}
	rep.From = fmt.Sprintf("%s, sealed under key %s", AdoptName, f.adopt.keyID)
	rep.Tenants = f.tenantPaths()
	for i, n := range r.Names {
		if slices.Contains(r.Names[:i], n) {
			return rep, refused(CodeBadRequest, "secret %s is named twice; name each secret once", n)
		}
	}
	if r.Version != 0 && len(r.Names) != 1 {
		return rep, refused(CodeBadRequest, "--version takes one name; %d were given", len(r.Names))
	}
	if r.Version < 0 {
		return rep, refused(CodeBadRequest, "--version is a number from 1")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return rep, err
	}
	t, err := v.Tenant(tenant)
	if err != nil {
		v.Close()
		return rep, fmt.Errorf("tenant %s: %w", tenant, err)
	}
	root := t.ID == t.Parent
	reserved := func(name string) string {
		if root {
			return derive.ReservedSecret(name)
		}
		return ""
	}
	for _, n := range r.Names {
		if c := reserved(n); c != "" {
			v.Close()
			return rep, refused(admission.CodeOwnSecret, "secret %s in the root tenant is reserved for %s, the control plane's own: nobody adopts it, and %s makes its own", n, c, c)
		}
	}
	offers, err := f.offers(t.Path)
	if err != nil {
		v.Close()
		return rep, err
	}
	curs := map[string]current{}
	names := make([]string, 0, len(offers))
	for n := range offers {
		names = append(names, n)
	}
	slices.Sort(names)
	for _, n := range names {
		o := offers[n]
		c, err := readCurrent(v, tenant, n)
		if err != nil {
			v.Close()
			return rep, err
		}
		curs[n] = c
		take := o.versions[len(o.versions)-1]
		if len(r.Names) == 1 && r.Names[0] == n && r.Version != 0 {
			take = r.Version
		}
		of := Offer{Name: n, Versions: o.versions, Take: take, Fields: []string{}}
		switch {
		case reserved(n) != "":
			of.Refused = "reserved for " + reserved(n) + ", the control plane's own"
		case o.twice:
			of.Refused = "held under two tenants that both had this path"
		case c.exists:
			of.Refused = fmt.Sprintf("this store has a secret %s already (latest version %d, writer %s)", n, c.latest, c.writer)
			if v1, ok := c.version(1); ok && v1.How == "imported" {
				of.Here = true
				of.Refused += ", adopted"
			}
		case !slices.Contains(o.versions, take):
			of.Refused = fmt.Sprintf("version %d is not held; held: %s", take, joinInts(o.versions))
		default:
			fields, err := f.adopt.Get(o.tenant, n, take)
			if err != nil {
				of.Refused = err.Error() // never a value
				break
			}
			for k := range fields {
				of.Fields = append(of.Fields, k)
			}
			slices.Sort(of.Fields)
			clearAll(fields)
		}
		rep.Offers = append(rep.Offers, of)
	}
	v.Close()

	byName := map[string]Offer{}
	for _, of := range rep.Offers {
		byName[of.Name] = of
	}
	targets := r.Names
	if len(targets) == 0 {
		if planOnly {
			// The plan of every name: what the file offers, and the plan of each that adopt takes.
			for _, of := range rep.Offers {
				if of.Refused == "" {
					targets = append(targets, of.Name)
				}
			}
		} else {
			for _, of := range rep.Offers {
				switch {
				case reserved(of.Name) != "":
				case of.Here: // adopted by an earlier run: a second run takes the names left
				case of.Refused != "":
					return rep, refused(CodeBadRequest, "secret %s is not adopted: %s; name the secrets to adopt", of.Name, of.Refused)
				default:
					targets = append(targets, of.Name)
				}
			}
		}
	}
	for _, n := range targets {
		of, ok := byName[n]
		switch {
		case !ok:
			c, err := s.current(ctx, tenant, n)
			if err == nil && c.exists {
				return rep, refused(CodeBadRequest, "this store has a secret %s already, and %s offers none of that name for tenant %s", n, AdoptName, tenant)
			}
			return rep, refused(CodeBadRequest, "%s offers no secret %s for tenant %s; it offers: %s", AdoptName, n, tenant, offerNames(rep.Offers))
		case of.Refused != "":
			return rep, refused(CodeBadRequest, "secret %s is not adopted: %s", n, of.Refused)
		}
	}
	// stop ends the writes at targets[i]. Before any name was written its refusal is the
	// reply, as for any refusal; after one was, the reply says what was written and what was
	// not, since the earlier changesets are committed (plans/recoverable.md, C1a: the check's
	// F1). A refusal's own words say "nothing was written" of its changeset alone.
	written := 0
	stop := func(i int, err error) (AdoptReply, error) {
		if written == 0 {
			return rep, err
		}
		msg := strings.TrimPrefix(err.Error(), ErrRefused.Error()+": ")
		rep.Stopped = fmt.Sprintf("secret %s was not written: %s", targets[i], strings.Replace(msg, "nothing was written", "nothing of this changeset was written", 1))
		rep.Left = append([]string{}, targets[i:]...)
		return rep, nil
	}
	for i, n := range targets {
		of, o := byName[n], offers[n]
		fields, err := f.adopt.Get(o.tenant, n, of.Take)
		if err != nil {
			return stop(i, err)
		}
		named := map[string]string{}
		total := 0
		for k, b := range fields {
			named[k] = "set"
			total += len(b)
		}
		sr := SetRequest{Tenant: tenant, Name: n, Set: fields, Imported: true}
		one, err := s.setLocked(ctx, p, sr, planOnly, Reply{Tenant: tenant, Secret: n, Fields: []FieldNote{}}, named, total, curs[n])
		clearAll(fields)
		if err != nil {
			return stop(i, err)
		}
		for j := range one.Fields {
			if one.Fields[j].Action == "set" {
				one.Fields[j].Action, one.Fields[j].Bytes = "adopted", 0
			}
		}
		rep.Adopted = append(rep.Adopted, one)
		rep.Taken = append(rep.Taken, of.Take)
		if len(one.Plan.Rejections) > 0 {
			if written > 0 && !planOnly {
				rep.Stopped = fmt.Sprintf("secret %s was not written: its plan was rejected (above)", n)
				rep.Left = append([]string{}, targets[i:]...)
			}
			return rep, nil
		}
		if one.Result != nil {
			written++
		}
	}
	return rep, nil
}

func joinInts(ns []int64) string {
	s := make([]string, len(ns))
	for i, n := range ns {
		s[i] = strconv.FormatInt(n, 10)
	}
	return strings.Join(s, ", ")
}

func offerNames(os []Offer) string {
	if len(os) == 0 {
		return "nothing"
	}
	s := make([]string, len(os))
	for i, o := range os {
		s[i] = o.Name
	}
	return strings.Join(s, ", ")
}

// KeepTenants fills the sealed map of tenants from the store: every live tenant's identity and
// path. The server runs it at start, so a file written by an older build gains the map, and a
// tenant with no secret yet is in it too.
func (s *Service) KeepTenants(ctx context.Context) error {
	v, err := s.Store.Read(ctx, s.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	ts, err := view.Tenants(v, k)
	if err != nil {
		return err
	}
	m := make(map[ident.ID]string, len(ts))
	for _, t := range ts {
		m[t.ID] = t.Path
	}
	return s.Provider.KeepTenants(m)
}

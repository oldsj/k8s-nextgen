package kinds

import (
	"encoding/json"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// Assumed choice 5 lives here, in one place: the first entry after Raft's voter entry writes
// the whole seed, and the same applier applies it as every other entry. A bug in the seed is
// therefore a corrupt store, not a rejected plan, so CheckKind's own code checks every seed
// kind below (as a release) and the stage's script checks the result. To overturn the choice,
// split Seed into a genesis set (the kind that describes kinds, the tenant kind and the root
// tenant) and a seed changeset admitted like any other.
//
// Until v0.1.0, a seed change needs a fresh store. There is no upgrade path.

// ReleaseWriter is the writer of everything the seed writes.
const ReleaseWriter = "release"

// RootTenant is the root tenant's name, and its path.
const RootTenant = "root"

// SeedObject is one object the bootstrap entry inserts at revision 1.
type SeedObject struct {
	KindRev ident.ID
	ID      ident.ID
	Tenant  ident.ID
	Name    string
	Fields  map[FieldID]Value
}

// SeedSet is what the bootstrap entry writes: the kind revisions, whose tables the applier
// creates, and the objects. The root tenant's tenant is itself.
type SeedSet struct {
	Gen      rev.Gen
	Writer   string
	Root     ident.ID
	KindRevs []KindRev
	Objects  []SeedObject
}

// seedKinds are the kinds the seed holds after the kind that describes kinds, as a person
// would author them. Field identities are assigned in order from 1.
var seedKinds = []struct{ name, def string }{
	{"tenant", `{"class":"declared","converges":"commit","fields":[
		{"name":"description","type":{"base":"string","max_len":1024},"effect":"live"}]}`},
	{"workload", `{"class":"declared","converges":"controller","fields":[
		{"name":"image","type":{"base":"string","max_len":512},"required":true,"effect":"replace"},
		{"name":"command","type":{"base":"list","elem":{"base":"string"}},"effect":"replace"},
		{"name":"port","type":{"base":"int","min":1,"max":65535},"effect":"replace"},
		{"name":"calls","type":{"base":"list","elem":{"base":"ref","ref":"workload"}},"default":[],"effect":"live"},
		{"name":"isolation","type":{"base":"enum","values":["sandbox"]},"default":"sandbox","effect":"replace"},
		{"name":"lifecycle","type":{"base":"enum","values":["service","job"]},"default":"service","effect":"replace"},
		{"name":"memory","type":{"base":"quantity","unit":"bytes","min":16777216,"max":68719476736},"default":"256Mi","effect":"restart"},
		{"name":"ready_within","type":{"base":"quantity","unit":"duration","min":1000,"max":600000},"default":"10s","effect":"live"},
		{"name":"env","type":{"base":"map","elem":{"base":"string"}},"default":{},"effect":"restart"},
		{"name":"stop_grace","type":{"base":"quantity","unit":"duration","max":300000},"default":"10s","effect":"live"}]}`},
	// The decision kinds. Each has its one index, and names the facts it copies (ADR 0003).
	// placement, instance and diagnosis hold stage 2's first fields.
	{"placement", `{"class":"decision","converges":"commit",
		"copies":["workload.image","workload.memory","workload.isolation"],"fields":[
		{"name":"workload","type":{"base":"ref","ref":"workload"},"required":true,"indexed":true,"effect":"live"},
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"generation","type":{"base":"int","min":1},"required":true,"effect":"live"},
		{"name":"image","type":{"base":"string","max_len":512},"effect":"live"},
		{"name":"memory","type":{"base":"quantity","unit":"bytes"},"effect":"live"},
		{"name":"isolation","type":{"base":"enum","values":["sandbox"]},"effect":"live"}]}`},
	{"instance", `{"class":"decision","converges":"commit",
		"copies":["workload.ready_within","workload.stop_grace"],"fields":[
		{"name":"workload","type":{"base":"ref","ref":"workload"},"required":true,"effect":"live"},
		{"name":"placement","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"indexed":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["starting","ready","exited","failed"]},"required":true,"effect":"live"},
		{"name":"failures","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"ready_within","type":{"base":"quantity","unit":"duration"},"effect":"live"},
		{"name":"stop_grace","type":{"base":"quantity","unit":"duration"},"effect":"live"}]}`},
	{"outcome", `{"class":"decision","converges":"commit","fields":[
		{"name":"changeset","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"target","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"target_rev","type":{"base":"string","max_len":32},"required":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["progressing","converged","failed","superseded"]},"required":true,"effect":"live"},
		{"name":"superseded_by","type":{"base":"string","max_len":36},"effect":"live"},
		{"name":"reason","type":{"base":"string","max_len":1024},"effect":"live"}]}`},
	{"diagnosis", `{"class":"decision","converges":"commit","fields":[
		{"name":"target","type":{"base":"ref","ref":"workload"},"required":true,"indexed":true,"effect":"live"},
		{"name":"code","type":{"base":"string","max_len":16},"required":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["open","ended"]},"required":true,"effect":"live"},
		{"name":"facts","type":{"base":"map","elem":{"base":"string"}},"default":{},"effect":"live"},
		{"name":"root_cause","type":{"base":"string","max_len":1024},"effect":"live"},
		{"name":"fix","type":{"base":"string","max_len":1024},"effect":"live"}]}`},
}

// seedDefs compiles the seed's kinds without identities: the kind that describes kinds first,
// then the rest through the same code that checks a tenant's kind. It panics on a bug in the
// seed.
func seedDefs() []KindRev {
	out := []KindRev{kindKind()}
	for _, k := range seedKinds {
		kr, rej := compile(json.RawMessage(k.def), nil, true)
		if len(rej) > 0 {
			panic(fmt.Sprintf("the seed's kind %s does not check: %v", k.name, rej))
		}
		kr.Name = k.name
		out = append(out, kr)
	}
	return out
}

// Seed builds what the bootstrap entry writes: seven kind objects in the root tenant, each
// with kind revision 1, and the root tenant object. Its writer is the release.
func Seed(gen rev.Gen) SeedSet {
	s := SeedSet{Gen: gen, Writer: ReleaseWriter, Root: ident.New()}
	byName := map[string]*KindRev{}
	for _, kr := range seedDefs() {
		kr.ID, kr.Kind, kr.Tenant = ident.New(), ident.New(), s.Root
		s.KindRevs = append(s.KindRevs, kr)
	}
	for i := range s.KindRevs {
		byName[s.KindRevs[i].Name] = &s.KindRevs[i]
	}
	for _, kr := range s.KindRevs {
		s.Objects = append(s.Objects, SeedObject{
			KindRev: byName["kind"].ID, ID: kr.Kind, Tenant: s.Root, Name: kr.Name, Fields: kr.Values(),
		})
	}
	tenant := byName["tenant"]
	root, rej := Validate(*tenant, nil)
	if len(rej) > 0 {
		panic(fmt.Sprintf("the root tenant does not check: %v", rej))
	}
	s.Objects = append(s.Objects, SeedObject{KindRev: tenant.ID, ID: s.Root, Tenant: s.Root, Name: RootTenant, Fields: root})
	return s
}

// Kind returns the seed's kind revision named name, from s.
func (s SeedSet) Kind(name string) (KindRev, bool) {
	for _, kr := range s.KindRevs {
		if kr.Name == name {
			return kr, true
		}
	}
	return KindRev{}, false
}

// KindRevByID returns the seed's kind revision with identity id, from s.
func (s SeedSet) KindRevByID(id ident.ID) (KindRev, bool) {
	for _, kr := range s.KindRevs {
		if kr.ID == id {
			return kr, true
		}
	}
	return KindRev{}, false
}

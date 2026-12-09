package view

import (
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// SecretVersion is one element of a secret's versions field: what the store knows of a
// version. It never holds a value.
type SecretVersion struct {
	N           int64  `json:"n"`
	By          string `json:"by"`    // the writer's identity, or a controller's name
	Agent       string `json:"agent"` // the agent's identity when one acted for the writer
	At          string `json:"at"`    // RFC 3339, UTC
	How         string `json:"how"`   // set | generated | imported
	Fields      string `json:"fields"`
	DestroyedAt string `json:"destroyed_at"`
	DestroyedBy string `json:"destroyed_by"`
	RevealedAt  string `json:"revealed_at"`
	RevealedBy  string `json:"revealed_by"`
}

// FieldNames are the version's field names, sorted.
func (s SecretVersion) FieldNames() []string {
	if s.Fields == "" {
		return []string{}
	}
	return strings.Split(s.Fields, ",")
}

// Has says whether the version has the field.
func (s SecretVersion) Has(field string) bool { return slices.Contains(s.FieldNames(), field) }

// JoinFields is the stored form of a version's field names.
func JoinFields(names []string) string {
	names = slices.Clone(names)
	slices.Sort(names)
	return strings.Join(names, ",")
}

// SecretVersions reads a secret object's latest version number and its versions, in order.
func SecretVersions(kr kinds.KindRev, o store.Object) (latest int64, versions []SecretVersion) {
	versions = []SecretVersion{}
	FJSON(kr, o, kinds.SecretVersions, &versions)
	return FInt(kr, o, kinds.SecretVersion), versions
}

// SecretRef is one secret reference: the secret, one field or the whole secret (Field ""),
// where it lands, and a hold (Version 0: none). Any kind that uses a secret carries this
// shape, with the version the store recorded beside it in secret_versions.
type SecretRef struct {
	Secret   string `json:"secret"`
	Field    string `json:"field"`
	Version  int64  `json:"version"`
	Deliver  string `json:"deliver"` // file | environment
	Path     string `json:"path"`
	Variable string `json:"variable"`
	Mode     string `json:"mode"`
	User     *int64 `json:"user"`
}

// FSecretRefs reads a workload's secret references and its recorded versions; SecretRefs
// reads a placement's copies, by name.
func FSecretRefs(kr kinds.KindRev, o store.Object) ([]SecretRef, map[string]int64) {
	refs, rec := []SecretRef{}, map[string]int64{}
	FJSON(kr, o, kinds.WorkloadSecrets, &refs)
	FJSON(kr, o, kinds.WorkloadSecretVers, &rec)
	return refs, rec
}

func SecretRefs(kr kinds.KindRev, o store.Object) ([]SecretRef, map[string]int64) {
	refs, rec := []SecretRef{}, map[string]int64{}
	JSON(kr, o, "secrets", &refs)
	JSON(kr, o, "secret_versions", &rec)
	return refs, rec
}

// DomainSecretVersions reads the versions recorded for the secrets a domain names: its
// credentials. A domain made before its secret exists has none recorded until the secret
// is set.
func DomainSecretVersions(kr kinds.KindRev, o store.Object) map[string]int64 {
	rec := map[string]int64{}
	FJSON(kr, o, kinds.DomainSecretVers, &rec)
	return rec
}

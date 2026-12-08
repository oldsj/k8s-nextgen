package kinds

import (
	"encoding/json"
	"sort"
)

// RefUse is one reference a value holds: the field, its position (the list index, or the map
// key's place in sorted order; 0 for a single reference), and the target's kind and name.
type RefUse struct {
	Field FieldID
	Pos   int
	Kind  string
	Name  string
	Key   string // the map key, for a map of references
}

// Refs returns the references in vals, the fields of kr, in field then position order. Fields
// not in vals, and absent values, hold none.
func Refs(kr KindRev, vals map[FieldID]Value) []RefUse {
	var out []RefUse
	for _, f := range kr.Fields {
		v, ok := vals[f.ID]
		if !ok || v.Absent {
			continue
		}
		switch {
		case f.Type.Base == "ref" && v.Str != nil:
			out = append(out, RefUse{Field: f.ID, Kind: f.Type.Ref, Name: *v.Str})
		case f.Type.Base == "list" && f.Type.Elem != nil && f.Type.Elem.Base == "ref":
			var names []string
			json.Unmarshal(v.JSON, &names)
			for i, n := range names {
				out = append(out, RefUse{Field: f.ID, Pos: i, Kind: f.Type.Elem.Ref, Name: n})
			}
		case f.Type.Base == "map" && f.Type.Elem != nil && f.Type.Elem.Base == "ref":
			var m map[string]string
			json.Unmarshal(v.JSON, &m)
			keys := make([]string, 0, len(m))
			for k := range m {
				keys = append(keys, k)
			}
			sort.Strings(keys)
			for i, k := range keys {
				out = append(out, RefUse{Field: f.ID, Pos: i, Kind: f.Type.Elem.Ref, Name: m[k], Key: k})
			}
		}
	}
	return out
}

// HoldsRefs reports whether field f can hold references.
func HoldsRefs(f Field) bool {
	return f.Type.Base == "ref" || (f.Type.Elem != nil && f.Type.Elem.Base == "ref")
}

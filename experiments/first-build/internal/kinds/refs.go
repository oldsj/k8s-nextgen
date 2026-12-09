package kinds

import (
	"encoding/json"
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// RefUse is one reference a value holds: the field, its position (the list index, or the map
// key's place in sorted order; 0 for a single reference), and the target's kind and name.
// For a reference inside a list of records, Field is the sub-field's identity and Pos the
// record's index in the list (plans/typed-references.md, decision 1): fields and sub-fields
// share one identity space in a kind, so (object, Field, Pos) still names one reference.
type RefUse struct {
	Field FieldID
	Pos   int
	Kind  string
	Name  string
	Key   string // the map key, for a map of references
}

// Refs returns the references in vals, the fields of kr, in field then position order; a list
// of records gives its sub-fields' references in sub-field identity order, each by record
// index. Fields not in vals, and absent values, hold none.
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
		case IsRecordList(f.Type) && v.JSON != nil:
			// Stored records are keyed by sub-field identity. An absent sub-field holds none, so
			// a sub-field's positions may have gaps.
			var xs []map[string]json.RawMessage
			json.Unmarshal(v.JSON, &xs)
			for _, s := range refSubFields(f) {
				key := strconv.Itoa(int(s.ID))
				for i, x := range xs {
					var n string
					if raw, ok := x[key]; ok && json.Unmarshal(raw, &n) == nil {
						out = append(out, RefUse{Field: s.ID, Pos: i, Kind: s.Type.Ref, Name: n})
					}
				}
			}
		}
	}
	return out
}

// refSubFields is a record list's reference sub-fields, in identity order.
func refSubFields(f Field) []SubField {
	if !IsRecordList(f.Type) {
		return nil
	}
	var out []SubField
	for _, s := range f.Type.Elem.Fields {
		if s.Type.Base == "ref" {
			out = append(out, s)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].ID < out[j].ID })
	return out
}

// HoldsRefs reports whether field f can hold references: a reference, a list or map of them,
// or a list of records with a reference sub-field.
func HoldsRefs(f Field) bool {
	return f.Type.Base == "ref" || (f.Type.Elem != nil && f.Type.Elem.Base == "ref") || len(refSubFields(f)) > 0
}

// RefFieldIDs gives the identities whose reference sets field f owns: f's own for a field
// that holds references itself, each reference sub-field's for a list of records, and none
// for a field that holds no references. Every place that clears or rewrites a field's
// references goes through it, so a record's sets are never missed.
func RefFieldIDs(f Field) []FieldID {
	if subs := refSubFields(f); len(subs) > 0 {
		out := make([]FieldID, len(subs))
		for i, s := range subs {
			out[i] = s.ID
		}
		return out
	}
	if HoldsRefs(f) {
		return []FieldID{f.ID}
	}
	return nil
}

// RefFieldName names the field a reference set is stored under, for people and the API: the
// field's name, or "field.sub" for a record's sub-field. For an identity kr does not have it
// returns "field N" and false.
func RefFieldName(kr KindRev, id FieldID) (string, bool) {
	for _, f := range kr.Fields {
		if f.ID == id {
			return f.Name, true
		}
		if IsRecordList(f.Type) {
			for _, s := range f.Type.Elem.Fields {
				if s.ID == id {
					return f.Name + "." + s.Name, true
				}
			}
		}
	}
	return fmt.Sprintf("field %d", id), false
}

// RefAt is a reference's place for people, from RefFieldName's name and the position:
// "calls[1]", or "mounts[0].volume" for a sub-field named "mounts.volume". A field's name
// holds no ".", so the split is exact.
func RefAt(name string, pos int) string {
	if f, sub, ok := strings.Cut(name, "."); ok {
		return fmt.Sprintf("%s[%d].%s", f, pos, sub)
	}
	return fmt.Sprintf("%s[%d]", name, pos)
}

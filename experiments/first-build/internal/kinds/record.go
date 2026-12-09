package kinds

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"sort"
	"strconv"
)

// Records (stage 4, slice 2), built minimally as the foundation's decision 2 says:
//   - one level deep, with scalar sub-fields (a reference among them), and only inside a list;
//   - stored as a JSON object keyed by sub-field identity, so a sub-field's rename changes no
//     stored value;
//   - sub-field identities come from the kind's one identity space and are never reused;
//   - a list of records is one value, replaced whole, like any list. Plan shows a changed
//     element as replaced.
//
// The authored and displayed form is keyed by sub-field name.

// SubField is one field of a record.
type SubField struct {
	ID       FieldID `json:"id"`
	Name     string  `json:"name"`
	Type     Type    `json:"type"` // a scalar
	Required bool    `json:"required,omitempty"`
	Default  *Value  `json:"default,omitempty"`
}

type subFieldInput struct {
	ID       *FieldID        `json:"id"`
	Name     string          `json:"name"`
	Type     json.RawMessage `json:"type"`
	Required bool            `json:"required"`
	Default  json.RawMessage `json:"default"`
}

// IsRecordList says whether t is a list of records with declared sub-fields. The kind that
// describes kinds holds its fields and diagnoses as records with none: plain JSON, as before.
func IsRecordList(t Type) bool {
	return t.Base == "list" && t.Elem != nil && t.Elem.Base == "record" && len(t.Elem.Fields) > 0
}

// SubFieldByName returns a record's sub-field named name.
func (t Type) SubFieldByName(name string) (SubField, bool) {
	for _, s := range t.Fields {
		if s.Name == name {
			return s, true
		}
	}
	return SubField{}, false
}

// record converts one authored record, keyed by sub-field name, to its stored form keyed by
// sub-field identity. It returns the code and message of the first problem.
func record(t Type, raw json.RawMessage) (map[string]any, string, string) {
	var m map[string]json.RawMessage
	if json.Unmarshal(raw, &m) != nil || bytes.HasPrefix(bytes.TrimSpace(raw), []byte("null")) {
		return nil, CodeType, " must be a record {" + recordShape(t) + "}, got " + string(raw)
	}
	out := map[string]any{}
	for _, s := range t.Fields {
		x, ok := m[s.Name]
		if !ok || bytes.Equal(bytes.TrimSpace(x), []byte("null")) {
			switch {
			case s.Required:
				return nil, CodeRequired, fmt.Sprintf(".%s is required", s.Name)
			case s.Default != nil:
				out[strconv.Itoa(int(s.ID))] = scalarOf(*s.Default, s.Type)
			}
			continue
		}
		e, code, msg := scalar(s.Type, x)
		if code != "" {
			return nil, code, "." + s.Name + " " + msg
		}
		out[strconv.Itoa(int(s.ID))] = e
	}
	for _, k := range sortedKeys(m) {
		if _, ok := t.SubFieldByName(k); !ok {
			return nil, CodeUnknown, fmt.Sprintf(" has no sub-field %q; a record here is {%s}", k, recordShape(t))
		}
	}
	return out, "", ""
}

// scalarOf is a stored scalar value as the JSON a record holds.
func scalarOf(v Value, t Type) any {
	switch {
	case v.Int != nil && t.Base == "bool":
		return *v.Int != 0
	case v.Int != nil:
		return *v.Int
	case v.Str != nil:
		return *v.Str
	}
	return nil
}

func recordShape(t Type) string {
	s := ""
	for i, f := range t.Fields {
		if i > 0 {
			s += ", "
		}
		s += f.Name + ": " + describe(f.Type)
	}
	return s
}

// RecordsByName re-keys a stored list of records from sub-field identities to names: the
// authored and displayed form. Any other value is returned as it is.
func RecordsByName(t Type, v Value) Value {
	return rekey(t, v, func(s SubField) string { return strconv.Itoa(int(s.ID)) }, func(s SubField) string { return s.Name })
}

// RecordsByID re-keys a list of records from sub-field names to t's identities.
func RecordsByID(t Type, v Value) Value {
	return rekey(t, v, func(s SubField) string { return s.Name }, func(s SubField) string { return strconv.Itoa(int(s.ID)) })
}

// Recopy carries a value from a field of one kind to the same-named field of another, as a
// decision kind's copied facts are: a list of records is re-keyed by sub-field name, since
// each kind has its own identities.
func Recopy(from, to Type, v Value) Value {
	if !IsRecordList(from) || !IsRecordList(to) {
		return v
	}
	return RecordsByID(to, RecordsByName(from, v))
}

func rekey(t Type, v Value, from, to func(SubField) string) Value {
	if !IsRecordList(t) || v.JSON == nil {
		return v
	}
	var xs []map[string]json.RawMessage
	if json.Unmarshal(v.JSON, &xs) != nil {
		return v
	}
	out := make([]map[string]json.RawMessage, 0, len(xs))
	for _, x := range xs {
		y := map[string]json.RawMessage{}
		for _, s := range t.Elem.Fields {
			if e, ok := x[from(s)]; ok {
				y[to(s)] = e
			}
		}
		out = append(out, y)
	}
	b, _ := json.Marshal(out) // keys sorted
	return JSONValue(b)
}

// ElementChanges describes how a list of records changed, element by element, for the plan:
// a changed element is replaced, never edited in place. Old and new are stored values.
func ElementChanges(f Field, old, new Value) []string {
	if !IsRecordList(f.Type) {
		return nil
	}
	elems := func(v Value) []json.RawMessage {
		var xs []json.RawMessage
		if b := RecordsByName(f.Type, v).JSON; b != nil {
			json.Unmarshal(b, &xs)
		}
		return xs
	}
	a, b := elems(old), elems(new)
	var out []string
	for i := 0; i < max(len(a), len(b)); i++ {
		switch {
		case i >= len(a):
			out = append(out, fmt.Sprintf("%s[%d] added: %s", f.Name, i, b[i]))
		case i >= len(b):
			out = append(out, fmt.Sprintf("%s[%d] removed: %s", f.Name, i, a[i]))
		case !bytes.Equal(a[i], b[i]):
			out = append(out, fmt.Sprintf("%s[%d] replaced: %s -> %s", f.Name, i, a[i], b[i]))
		}
	}
	return out
}

// checkRecord reads a record's sub-fields. Identities are given, or left 0 for compile to
// assign once the kind's top-level fields have theirs.
func checkRecord(raw json.RawMessage, path string, add func(code, field, format string, a ...any)) ([]SubField, bool) {
	var ins []subFieldInput
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if len(raw) == 0 || d.Decode(&ins) != nil || len(ins) == 0 {
		add(CodeType, path+".fields", "a record needs a list of sub-fields, each {name, type}")
		return nil, false
	}
	ok := true
	names := map[string]bool{}
	var out []SubField
	for i, in := range ins {
		p := fmt.Sprintf("%s.fields[%d]", path, i)
		s := SubField{Name: in.Name, Required: in.Required}
		if in.ID != nil {
			s.ID = *in.ID
		}
		if !fieldName.MatchString(in.Name) || names[in.Name] {
			add(CodeType, p+".name", "%q is not a field name, or is named twice", in.Name)
			ok = false
		}
		names[in.Name] = true
		t, tok := checkType(in.Type, p+".type", true, add)
		if !tok {
			ok = false
			continue
		}
		// A ref sub-field needs nothing more here: its references are stored under its own
		// identity and the record's index (plans/typed-references.md, slice 1). A record inside
		// a record would need a second position, so it is not built (decision 1).
		if t.Base == "record" {
			add(CodeNotBuilt, p+".type", "a record inside a record is not built yet")
			ok = false
			continue
		}
		s.Type = t
		if len(in.Default) > 0 && string(in.Default) != "null" {
			e, code, msg := scalar(t, in.Default)
			if code != "" {
				// A kind read back holds a sub-field's default in the stored form ({"s": "tcp"}),
				// so that form is taken too, as a field's default is (compile).
				var tv Value
				if json.Unmarshal(in.Default, &tv) == nil {
					if e2, c2, _ := scalar(t, Display(Field{Type: t}, tv)); c2 == "" {
						e, code = e2, ""
					}
				}
			}
			switch {
			case in.Required:
				add(CodeType, p+".default", "a required sub-field takes no default")
				ok = false
			case code != "":
				add(code, p+".default", "the default %s", msg)
				ok = false
			default:
				v, _, _ := convert(t, mustJSON(e))
				s.Default = &v
			}
		}
		out = append(out, s)
	}
	return out, ok
}

func mustJSON(x any) json.RawMessage {
	b, _ := json.Marshal(x)
	return b
}

// givenSubIDs lists the sub-field identities a field's authored type gives.
func givenSubIDs(raw json.RawMessage) []FieldID {
	var t struct {
		Elem *struct {
			Fields []struct {
				ID *FieldID `json:"id"`
			} `json:"fields"`
		} `json:"elem"`
	}
	if json.Unmarshal(raw, &t) != nil || t.Elem == nil {
		return nil
	}
	var out []FieldID
	for _, f := range t.Elem.Fields {
		if f.ID != nil {
			out = append(out, *f.ID)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

// SameShape says whether two types are the same apart from their records' sub-field
// identities, which each kind assigns from its own space: a copied field's test.
func SameShape(a, b Type) bool {
	strip := func(t Type) Type {
		if t.Elem != nil && len(t.Elem.Fields) > 0 {
			e := *t.Elem
			e.Fields = append([]SubField(nil), e.Fields...)
			for i := range e.Fields {
				e.Fields[i].ID = 0
			}
			t.Elem = &e
		}
		return t
	}
	return reflect.DeepEqual(strip(a), strip(b))
}

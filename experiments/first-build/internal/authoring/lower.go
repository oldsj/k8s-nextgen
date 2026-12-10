package authoring

import (
	"bytes"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// Object is one object a source file declared, lowered to what the server takes: each field as
// JSON, a reference as its target's name, at the position of the call that declared it.
type Object struct {
	Kind   string                     `json:"kind"`
	Name   string                     `json:"name"`
	Fields map[string]json.RawMessage `json:"fields"`
	At     Position                   `json:"at"`
	// FieldAt holds, for each field an override() wrote, the position of that override. A
	// mistake in such a field is reported there; At stays the declaring call's.
	FieldAt map[string]Position `json:"field_at,omitempty"`
}

// PositionOf is where the value of a field was written: the override that wrote it last, or
// the declaring call. field is a path as a rejection names it, such as "ports[0].port" or
// "host (field 1)". The object's field is the longest name an override wrote that the path
// is, or starts with before a ".", "[" or " ", so a field named "a.b" is found whole. An
// empty path names no field, and is the declaring call's.
func (o Object) PositionOf(field string) (at Position, overridden bool) {
	best := -1
	for k, p := range o.FieldAt {
		if k == "" || len(k) <= best || !strings.HasPrefix(field, k) {
			continue
		}
		if len(field) == len(k) || strings.IndexByte(".[ ", field[len(k)]) >= 0 {
			best, at = len(k), p
		}
	}
	if best < 0 {
		return o.At, false
	}
	return at, true
}

// lower turns each declared object into what the server takes. For each field the kind says
// holds a reference, a handle or ref() becomes the target's name, after decision 2's check: a
// reference is a handle or ref() of the kind the field refers to, never a bare name (T0105).
// A handle where the field holds no reference is refused too. A handle in a field the kind
// does not have becomes a name, and the server answers for the field. Every other value is
// sent as written: the server judges it.
func lower(objs []*declared, krs []kinds.KindRev) ([]Object, []Refusal) {
	byName := map[string]kinds.KindRev{}
	for _, kr := range krs {
		byName[kr.Name] = kr
	}
	var out []Object
	var refusals []Refusal
	for _, d := range objs {
		kr := byName[d.kind]
		o := Object{Kind: d.kind, Name: d.name, Fields: map[string]json.RawMessage{}, At: d.at, FieldAt: d.fieldAt}
		for _, k := range sortedKeys(d.fields) {
			var t *kinds.Type
			if f, ok := kr.FieldByName(k); ok {
				t = &f.Type
			}
			v := lowerValue(t, d.fields[k], k, func(path, problem string) {
				at, over := o.PositionOf(path)
				r := refuse("T0105", map[string]string{"field": path, "problem": problem}, at)
				r.Object, r.Kind, r.Field = d.name, d.kind, path
				if over {
					r.More = append(r.More, "declared at "+d.at.String())
				}
				refusals = append(refusals, r)
			})
			raw, err := marshal(v)
			if err != nil {
				r := refuse("T0103", map[string]string{"error": fmt.Sprintf("%s.%s: %v", d.name, k, err)}, d.at)
				r.Object, r.Kind = d.name, d.kind
				refusals = append(refusals, r)
				continue
			}
			o.Fields[k] = raw
		}
		out = append(out, o)
	}
	return out, refusals
}

func lowerValue(t *kinds.Type, v any, path string, bad func(path, problem string)) any {
	switch x := v.(type) {
	case Ref:
		switch {
		case t == nil:
		case t.Base == "ref" && x.Kind == t.Ref:
		case t.Base == "ref":
			bad(path, fmt.Sprintf("this field holds a reference to a %s; it was given %s", t.Ref, describeRef(x)))
		default:
			bad(path, fmt.Sprintf("this field holds no reference; it was given %s", describeRef(x)))
		}
		return x.Name
	case string:
		if t != nil && t.Base == "ref" {
			bad(path, fmt.Sprintf("a reference to a %s is written as a handle or ref(%q, NAME); it was given the bare name %q", t.Ref, t.Ref, x))
		}
		return x
	case []any:
		var et *kinds.Type
		if t != nil && t.Base == "list" {
			et = t.Elem
		}
		out := make([]any, len(x))
		for i, e := range x {
			out[i] = lowerValue(et, e, fmt.Sprintf("%s[%d]", path, i), bad)
		}
		return out
	case map[string]any:
		out := make(map[string]any, len(x))
		for _, k := range sortedKeys(x) {
			var et *kinds.Type
			switch {
			case t != nil && t.Base == "map":
				et = t.Elem
			case t != nil && t.Base == "record":
				if sf, ok := t.SubFieldByName(k); ok {
					et = &sf.Type
				}
			}
			out[k] = lowerValue(et, x[k], path+"."+k, bad)
		}
		return out
	}
	return v
}

func describeRef(r Ref) string {
	if r.Declared {
		return fmt.Sprintf("the handle of %s %s", r.Kind, r.Name)
	}
	return fmt.Sprintf("ref(%q, %q)", r.Kind, r.Name)
}

// marshal writes JSON as written: no HTML escapes, numbers in JavaScript's form.
func marshal(v any) (json.RawMessage, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return json.RawMessage(bytes.TrimRight(b.Bytes(), "\n")), nil
}

func jsonUnmarshal(s string, v any) error { return json.Unmarshal([]byte(s), v) }

func sortedKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

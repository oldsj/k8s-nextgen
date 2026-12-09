package main

// validate.go: the judgement, in Go.
//
// The config ran and left a log: declare this, override that. Nothing in the
// JavaScript engine decided whether any of it was valid. This file replays
// the log, then checks every object against its kind: unknown fields, types,
// constraints, defaults, and whether every reference has a target.
//
// The checks and the wording follow ../config-bakeoff/check.go so that the
// messages can be compared across languages.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strings"
)

// Object is one evaluated object in the neutral output form.
type Object struct {
	Kind   string         `json:"kind"`
	Name   string         `json:"name"`
	Fields map[string]any `json:"fields"`

	declaredAt string            // where it was declared, e.g. base.ts:12
	writtenAt  map[string]string // field -> where its current value was written
}

// Ref is a typed reference. It prints as {"ref": {"kind":..,"name":..,"key":..}}.
type Ref struct {
	Kind string
	Name string
	Key  string
}

func (r Ref) MarshalJSON() ([]byte, error) {
	inner := map[string]string{"kind": r.Kind, "name": r.Name}
	if r.Key != "" {
		inner["key"] = r.Key
	}
	return json.Marshal(map[string]any{"ref": inner})
}

// FieldError is one rejection as structured data: where, which object, which
// field, which rule, and a suggested fix, with a sentence on top (Error).
type FieldError struct {
	At      string `json:"at"`    // file:line:column in the .ts source
	Kind    string `json:"kind"`  // the object
	Name    string `json:"name"`  //
	Field   string `json:"field"` // possibly a path such as env.DB_PASSWORD
	Rule    string `json:"rule"`  // unknown-field | required | type | contains | min | max | enum | ref-kind | ref-key | duplicate | unresolved-ref
	Message string `json:"message"`
	Fix     string `json:"fix,omitempty"`
}

func (e *FieldError) Error() string {
	var b strings.Builder
	if e.At != "" {
		b.WriteString(e.At + ": ")
	}
	fmt.Fprintf(&b, "%s %q: ", e.Kind, e.Name)
	if e.Field != "" {
		fmt.Fprintf(&b, "field %q: ", e.Field)
	}
	fmt.Fprintf(&b, "%s [rule: %s]", e.Message, e.Rule)
	if e.Fix != "" {
		b.WriteString("\n  fix: " + e.Fix)
	}
	return b.String()
}

// entry is one line of the log the prelude recorded.
type entry struct {
	Op     string         `json:"op"` // declare | override
	Kind   string         `json:"kind"`
	Name   string         `json:"name"`
	Fields map[string]any `json:"fields"`
	At     string         `json:"at"`
}

// validate turns the log into checked objects. It reports every problem it
// finds, not only the first.
func validate(s *Schema, logJSON string, allowUnresolved bool) ([]*Object, []*FieldError) {
	dec := json.NewDecoder(strings.NewReader(logJSON))
	dec.UseNumber() // keep 3 and 3.5 apart
	var log []entry
	if err := dec.Decode(&log); err != nil {
		return nil, []*FieldError{{Rule: "type", Message: "the evaluator returned something that is not a list of declarations: " + err.Error()}}
	}

	var errs []*FieldError
	var objs []*Object
	byID := map[string]*Object{}

	// 1. Replay. A second declaration of the same object is an error; an
	// override replaces fields and remembers where the new value came from.
	raw := map[string]map[string]any{}
	for _, e := range log {
		id := e.Kind + "/" + e.Name
		o := byID[id]
		switch {
		case e.Op == "declare" && o != nil:
			msg := fmt.Sprintf("declared twice: at %s and at %s", o.declaredAt, e.At)
			if d := disagreements(raw[id], e.Fields); d != "" {
				msg += "; the two disagree on " + d
			}
			errs = append(errs, &FieldError{At: e.At, Kind: e.Kind, Name: e.Name, Rule: "duplicate", Message: msg,
				Fix: "keep one declaration, or change the first one from a layer with .Override()"})
		case e.Op == "declare":
			o = &Object{Kind: e.Kind, Name: e.Name, Fields: map[string]any{}, declaredAt: e.At, writtenAt: map[string]string{}}
			byID[id], raw[id] = o, map[string]any{}
			objs = append(objs, o)
			fallthrough
		default: // override, or the first declaration
			if o == nil {
				continue // the prelude refuses to override an undeclared object
			}
			for field, v := range e.Fields {
				raw[id][field] = v
				o.writtenAt[field] = e.At
			}
		}
	}

	// 2. Check each object's final fields against its kind.
	for _, o := range objs {
		k := s.kind(o.Kind)
		written := raw[o.Kind+"/"+o.Name]
		fields := make([]string, 0, len(written))
		for f := range written {
			fields = append(fields, f)
		}
		sort.Strings(fields)            // so the errors always come in the same order
		misspelled := map[string]bool{} // real fields that an unknown field was probably meant to be
		for _, field := range fields {
			f, ok := k.Fields[field]
			if !ok {
				meant, fix := suggest(field, k.fieldNames())
				misspelled[meant] = true
				errs = append(errs, &FieldError{o.writtenAt[field], o.Kind, o.Name, field, "unknown-field",
					fmt.Sprintf("a %s has no field %q", k.Name, field), fix})
				continue
			}
			checked, p := f.check(written[field])
			if p != nil {
				errs = append(errs, &FieldError{o.writtenAt[field], o.Kind, o.Name, field, p.rule, p.msg, p.fix})
				continue
			}
			o.Fields[field] = checked
		}
		// Defaults, and required fields that were never written.
		for _, field := range k.fieldNames() {
			f := k.Fields[field]
			if _, written := written[field]; written {
				continue
			}
			if d, ok := f.defaultValue(); ok {
				o.Fields[field] = d
			} else if f.Required && !misspelled[field] { // "imge" is already reported; do not also say "image" is missing
				errs = append(errs, &FieldError{o.declaredAt, o.Kind, o.Name, field, "required",
					fmt.Sprintf("a %s must set %q", k.Name, field), ""})
			}
		}
	}

	// 3. Every reference must have a target in this configuration.
	// ADR 0008 lets a reference stay unresolved until its target exists, and
	// leaves it to policy to forbid that; -allow-unresolved is that policy
	// switched off. The experiment's default is the strict one.
	if !allowUnresolved {
		names := map[string][]string{}
		for _, o := range objs {
			names[o.Kind] = append(names[o.Kind], o.Name)
		}
		for _, o := range objs {
			for _, field := range s.kind(o.Kind).fieldNames() {
				walkRefs(o.Fields[field], field, func(path string, r Ref) {
					if byID[r.Kind+"/"+r.Name] == nil {
						_, fix := suggest(r.Name, names[r.Kind])
						errs = append(errs, &FieldError{o.writtenAt[field], o.Kind, o.Name, path, "unresolved-ref",
							fmt.Sprintf("there is no %s %q in this configuration", r.Kind, r.Name), fix})
					}
				})
			}
		}
	}
	return objs, errs
}

// disagreements names the fields two declarations of one object set differently.
func disagreements(a, b map[string]any) string {
	var out []string
	for field, av := range a {
		if bv, ok := b[field]; ok {
			aj, _ := json.Marshal(av)
			bj, _ := json.Marshal(bv)
			if !bytes.Equal(aj, bj) {
				out = append(out, fmt.Sprintf("%q (%s and %s)", field, aj, bj))
			}
		}
	}
	sort.Strings(out)
	return strings.Join(out, ", ")
}

// walkRefs calls fn for every reference inside a checked value.
func walkRefs(v any, path string, fn func(path string, r Ref)) {
	switch v := v.(type) {
	case Ref:
		fn(path, v)
	case []any:
		for i, item := range v {
			walkRefs(item, fmt.Sprintf("%s[%d]", path, i), fn)
		}
	case map[string]any:
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			walkRefs(v[k], path+"."+k, fn)
		}
	}
}

// problem is a FieldError before it knows which object and field it is about.
type problem struct{ rule, msg, fix string }

func typeProblem(want string, got any) *problem {
	return &problem{"type", fmt.Sprintf("expected %s, got %s", want, describe(got)), ""}
}

// asRef recognises the data form of a reference: {"ref": {"kind", "name", "key"?}}.
func asRef(v any) (Ref, bool) {
	m, ok := v.(map[string]any)
	if !ok || len(m) != 1 {
		return Ref{}, false
	}
	inner, ok := m["ref"].(map[string]any)
	if !ok {
		return Ref{}, false
	}
	kind, ok1 := inner["kind"].(string)
	name, ok2 := inner["name"].(string)
	key, _ := inner["key"].(string)
	return Ref{kind, name, key}, ok1 && ok2
}

func describe(v any) string {
	switch v := v.(type) {
	case nil:
		return "nothing"
	case string:
		return fmt.Sprintf("the string %q", v)
	case json.Number:
		return "the number " + v.String()
	case int64:
		return fmt.Sprintf("the integer %d", v)
	case bool:
		return fmt.Sprintf("the boolean %v", v)
	case []any:
		return "a list"
	case Ref:
		if v.Key != "" {
			return fmt.Sprintf("a reference to key %q of %s %q", v.Key, v.Kind, v.Name)
		}
		return fmt.Sprintf("a reference to %s %q", v.Kind, v.Name)
	case map[string]any:
		if r, ok := asRef(v); ok {
			return describe(r)
		}
		return "a map"
	}
	return fmt.Sprintf("%T", v)
}

// check validates one value against a field description and returns it in
// output form (a size becomes a number of bytes, a reference becomes a Ref).
// Values arrive as decoded JSON: string, json.Number, bool, []any, map[string]any.
func (f *Field) check(v any) (any, *problem) {
	switch f.Type {
	case "string":
		s, ok := v.(string)
		if !ok {
			return nil, typeProblem("a string", v)
		}
		if f.Contains != "" && !strings.Contains(s, f.Contains) {
			return nil, &problem{"contains", fmt.Sprintf("%q does not contain %q", s, f.Contains), ""}
		}
		return s, nil

	case "int":
		num, ok := v.(json.Number)
		if !ok {
			return nil, typeProblem("an integer", v)
		}
		n, err := num.Int64()
		if err != nil {
			return nil, typeProblem("an integer", v)
		}
		if min, ok := f.Min.(float64); ok && n < int64(min) {
			return nil, &problem{"min", fmt.Sprintf("%d is less than the minimum %d", n, int64(min)), ""}
		}
		if max, ok := f.Max.(float64); ok && n > int64(max) {
			return nil, &problem{"max", fmt.Sprintf("%d is more than the maximum %d", n, int64(max)), ""}
		}
		return n, nil

	case "size":
		s, ok := v.(string)
		if !ok {
			return nil, typeProblem(`a size such as "512Mi"`, v)
		}
		n, err := parseSize(s)
		if err != nil {
			return nil, &problem{"type", err.Error(), ""}
		}
		if min, ok := f.Min.(string); ok {
			if m, _ := parseSize(min); n < m {
				return nil, &problem{"min", fmt.Sprintf("%s is less than the minimum %s", formatSize(n), min), ""}
			}
		}
		return n, nil

	case "enum":
		s, ok := v.(string)
		if !ok {
			return nil, typeProblem("one of "+strings.Join(f.enum, ", "), v)
		}
		for _, allowed := range f.enum {
			if s == allowed {
				return s, nil
			}
		}
		_, fix := suggest(s, f.enum)
		return nil, &problem{"enum", fmt.Sprintf("%q is not one of %s", s, strings.Join(f.enum, ", ")), fix}

	case "ref":
		r, ok := asRef(v)
		if !ok {
			return nil, typeProblem("a reference to a "+f.Kind, v)
		}
		if r.Kind != f.Kind {
			return nil, &problem{"ref-kind", fmt.Sprintf("expected a reference to a %s, got %s", f.Kind, describe(r)), ""}
		}
		if f.Key && r.Key == "" {
			return nil, &problem{"ref-key", fmt.Sprintf("the reference to %s %q must name a key", r.Kind, r.Name), ""}
		}
		if !f.Key && r.Key != "" {
			return nil, &problem{"ref-key", fmt.Sprintf("expected a reference to a whole %s, got %s", f.Kind, describe(r)), ""}
		}
		return r, nil

	case "list":
		items, ok := v.([]any)
		if !ok {
			return nil, typeProblem("a list", v)
		}
		out := make([]any, len(items))
		for i, item := range items {
			checked, p := f.Items.check(item)
			if p != nil {
				p.msg = fmt.Sprintf("item %d: %s", i, p.msg)
				return nil, p
			}
			out[i] = checked
		}
		return out, nil

	case "map":
		m, ok := v.(map[string]any)
		if _, isRef := asRef(v); !ok || isRef {
			return nil, typeProblem("a map", v)
		}
		out := make(map[string]any, len(m))
		keys := make([]string, 0, len(m))
		for k := range m {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			checked, p := f.elem.check(m[k])
			if p != nil {
				p.msg = fmt.Sprintf("entry %q: %s", k, p.msg)
				return nil, p
			}
			out[k] = checked
		}
		return out, nil

	case "union":
		// Try each alternative. If exactly the shape matched but a rule
		// failed (a reference of the wrong kind, say), report that rule
		// rather than a vague "expected a or b".
		var wants []string
		var best *problem
		for _, alt := range f.Of {
			checked, p := alt.check(v)
			if p == nil {
				return checked, nil
			}
			if p.rule != "type" {
				best = p
			}
			wants = append(wants, alt.describe())
		}
		if best != nil {
			return nil, best
		}
		return nil, typeProblem(strings.Join(wants, " or "), v)
	}
	return nil, &problem{"type", "the schema uses an unknown type " + f.Type, ""}
}

func (f *Field) describe() string {
	switch f.Type {
	case "ref":
		if f.Key {
			return "a reference to a key of a " + f.Kind
		}
		return "a reference to a " + f.Kind
	case "string":
		return "a string"
	}
	return "a " + f.Type
}

// defaultValue returns the field's default in output form, or false when
// there is none. The default goes through the same check as a written value.
func (f *Field) defaultValue() (any, bool) {
	if f.Default == nil {
		return nil, false
	}
	// Re-read the default the way a written value arrives (numbers as json.Number).
	raw, _ := json.Marshal(f.Default)
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var d any
	_ = dec.Decode(&d)
	checked, p := f.check(d)
	if p != nil {
		panic(fmt.Sprintf("schema default %s is invalid: %s", raw, p.msg))
	}
	return checked, true
}

// suggest returns the nearest candidate and a "did you mean" sentence for it,
// or two empty strings when nothing is near.
func suggest(got string, candidates []string) (best, fix string) {
	bestDist := 3 // accept at most two edits
	for _, c := range candidates {
		if d := editDistance(got, c); d < bestDist {
			best, bestDist = c, d
		}
	}
	if best == "" {
		return "", ""
	}
	return best, fmt.Sprintf("did you mean %q?", best)
}

// editDistance is the Levenshtein distance between two strings.
func editDistance(a, b string) int {
	prev := make([]int, len(b)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(a); i++ {
		cur := make([]int, len(b)+1)
		cur[0] = i
		for j := 1; j <= len(b); j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
		}
		prev = cur
	}
	return prev[len(b)]
}

// emit prints the objects sorted by kind then name, the same way the other
// arm does, so the outputs can be compared with diff.
func emit(objs []*Object) error {
	sort.Slice(objs, func(i, j int) bool {
		if objs[i].Kind != objs[j].Kind {
			return objs[i].Kind < objs[j].Kind
		}
		return objs[i].Name < objs[j].Name
	})
	if objs == nil {
		objs = []*Object{}
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(objs)
}

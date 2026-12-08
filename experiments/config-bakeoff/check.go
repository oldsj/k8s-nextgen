package main

// check.go: the validation the HOST has to supply for Starlark and HCL,
// because neither language knows what a kind is. It applies defaults, checks
// types and constraints, and words the rejections. CUE does not use the
// checks here; it only borrows defaultValue (see cue.go for why).

import (
	"fmt"
	"sort"
	"strings"

	"github.com/agext/levenshtein"
)

// FieldError is one rejection as structured data: object, field, rule and a
// suggested fix, with a sentence on top (Error).
type FieldError struct {
	Kind, Name string // the object
	Field      string // the field, possibly with a path such as env.DB_PASSWORD
	Rule       string // unknown-field | required | type | contains | min | max | enum | ref-kind | ref-key | duplicate
	Message    string
	Fix        string
}

func (e *FieldError) Error() string {
	where := fmt.Sprintf("%s %q", e.Kind, e.Name)
	if e.Field != "" {
		where += fmt.Sprintf(": field %q", e.Field)
	}
	s := fmt.Sprintf("%s: %s [rule: %s]", where, e.Message, e.Rule)
	if e.Fix != "" {
		s += "\n  fix: " + e.Fix
	}
	return s
}

// problem is a FieldError before it knows which object and field it is about.
type problem struct{ rule, msg, fix string }

func typeProblem(want string, got any) *problem {
	return &problem{"type", fmt.Sprintf("expected %s, got %s", want, describe(got)), ""}
}

func describe(v any) string {
	switch v := v.(type) {
	case nil:
		return "nothing"
	case string:
		return fmt.Sprintf("the string %q", v)
	case int64:
		return fmt.Sprintf("the integer %d", v)
	case float64:
		return fmt.Sprintf("the number %v", v)
	case bool:
		return fmt.Sprintf("the boolean %v", v)
	case []any:
		return "a list"
	case map[string]any:
		return "a map"
	case Ref:
		if v.Key != "" {
			return fmt.Sprintf("a reference to key %q of %s %q", v.Key, v.Kind, v.Name)
		}
		return fmt.Sprintf("a reference to %s %q", v.Kind, v.Name)
	}
	return fmt.Sprintf("%T", v)
}

// check validates one value against a field description and returns it in
// output form (a size becomes a number of bytes).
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
		n, ok := v.(int64)
		if !ok {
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
		// Written as a string with a unit; an already-checked size (a number
		// of bytes, read back through an override) is accepted too.
		var n int64
		switch v := v.(type) {
		case string:
			var err error
			if n, err = parseSize(v); err != nil {
				return nil, &problem{"type", err.Error(), ""}
			}
		case int64:
			n = v
		default:
			return nil, typeProblem(`a size such as "512Mi"`, v)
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
		return nil, &problem{"enum", fmt.Sprintf("%q is not one of %s", s, strings.Join(f.enum, ", ")), suggest(s, f.enum)}

	case "ref":
		r, ok := v.(Ref)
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
		if !ok {
			return nil, typeProblem("a map", v)
		}
		out := make(map[string]any, len(m))
		keys := make([]string, 0, len(m))
		for k := range m {
			keys = append(keys, k)
		}
		sort.Strings(keys) // so that the first error reported is always the same one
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
		var wants []string
		for _, alt := range f.Of {
			if checked, p := alt.check(v); p == nil {
				return checked, nil
			}
			wants = append(wants, alt.describe())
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
// there is none. Defaults arrive from JSON, so whole numbers are float64.
func (f *Field) defaultValue() (any, bool) {
	if f.Default == nil {
		return nil, false
	}
	d := f.Default
	if n, ok := d.(float64); ok && f.Type == "int" {
		d = int64(n)
	}
	checked, p := f.check(d)
	if p != nil {
		panic(fmt.Sprintf("schema default %v is invalid: %s", f.Default, p.msg))
	}
	return checked, true
}

// checkField validates one written field of one object.
func (k *Kind) checkField(objName, field string, v any) (any, *FieldError) {
	f, ok := k.Fields[field]
	if !ok {
		return nil, &FieldError{k.Name, objName, field, "unknown-field",
			fmt.Sprintf("a %s has no field %q", k.Name, field), suggest(field, k.fieldNames())}
	}
	checked, p := f.check(v)
	if p != nil {
		return nil, &FieldError{k.Name, objName, field, p.rule, p.msg, p.fix}
	}
	return checked, nil
}

// complete fills in defaults and reports required fields that are missing.
// It runs after every written field has been through checkField.
func (k *Kind) complete(objName string, fields map[string]any) *FieldError {
	for _, name := range k.fieldNames() {
		f := k.Fields[name]
		if _, written := fields[name]; written {
			continue
		}
		if d, ok := f.defaultValue(); ok {
			fields[name] = d
		} else if f.Required {
			return &FieldError{k.Name, objName, name, "required",
				fmt.Sprintf("a %s must set %q", k.Name, name), ""}
		}
	}
	return nil
}

// suggest returns a "did you mean" for a near miss, or "".
func suggest(got string, candidates []string) string {
	best, bestDist := "", 3 // accept at most two edits
	for _, c := range candidates {
		if d := levenshtein.Distance(got, c, nil); d < bestDist {
			best, bestDist = c, d
		}
	}
	if best == "" {
		return ""
	}
	return fmt.Sprintf("did you mean %q?", best)
}

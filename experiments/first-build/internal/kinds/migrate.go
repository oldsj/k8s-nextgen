package kinds

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// A tenant's change to a kind it declared (plans/stage3.md, slice 3; decisions 15 to 17). A
// compatible change makes a revision that extends the kind's tables and rewrites nothing. An
// incompatible one carries declared steps, and makes a revision with tables of its own: each
// live and retiring object is rewritten into it by a move row, with all its new values. The
// steps run here, over values, before the entry is built; the entry carries their results
// and never the steps to run.

// CodeStep refuses a migration step that cannot apply: an unknown step, a field it names that
// is not there, a conversion outside the table, or a fallback or value of the wrong type.
const CodeStep = "P0518"

// quotedInt says raw is a JSON string given for an int: a write's value decodes "0" as 0, but a
// step's fallback or value is checked as written, so a string is not an int (slice 3's
// verification, L3).
func quotedInt(t Type, raw json.RawMessage) bool {
	return t.Base == "int" && bytes.HasPrefix(bytes.TrimSpace(raw), []byte(`"`))
}

// CodeSeedField refuses a person's change to a field of a kind the release seeds.
const CodeSeedField = "P0519"

// CheckSeedChange refuses, in a person's change ch to prev, a kind of the root tenant whose
// name the release's seed holds, any change to a field the seed gives it, matched by name:
// a rename, a drop, a convert or other step, or a change to its type, constraints, default,
// requiredness, effect or index, whether this release's code reads the field or not. The
// release owns those fields' shapes. Its next start compares them with its seed, and a store
// whose seed fields differ is one the same release refuses (P0507; found by slice 3's
// verification). A person may add fields to a seed kind, and change the fields they added.
func CheckSeedChange(prev KindRev, ch *Change) []Rejection {
	var seed *KindRev
	for _, kr := range seedDefs() {
		if kr.Name == prev.Name {
			seed = &kr
			break
		}
	}
	if seed == nil || ch == nil {
		return nil
	}
	var rej []Rejection
	// The kind's own shape: the release compares these at every start, so a change to one
	// makes the same binary refuse the store (P0507; found by slice 3's verification).
	to := ch.To
	for _, d := range []struct {
		name string
		same bool
	}{
		{"class", prev.Class == to.Class},
		{"converges", prev.Converges == to.Converges},
		{"copies", slices.Equal(prev.Copies, to.Copies)},
		{"diagnoses", len(prev.Diagnoses)+len(to.Diagnoses) == 0 || sameJSON(prev.Diagnoses, to.Diagnoses)},
	} {
		if !d.same {
			rej = append(rej, Rejection{Code: CodeSeedField, Object: prev.Name, Field: d.name,
				Message: fmt.Sprintf("this change changes the %s of the seed kind %s: the release owns its seed kinds' shapes, so a person may only add fields to a seed kind",
					d.name, prev.Name)})
		}
	}
	for _, sf := range seed.Fields {
		pf, ok := prev.FieldByName(sf.Name)
		if !ok {
			continue
		}
		nf, kept := ch.To.Field(pf.ID)
		what := ""
		switch s := ch.steps[pf.ID]; {
		case !kept:
			what = "drops it"
		case nf.Name != pf.Name:
			what = "renames it to " + nf.Name
		case s.Step == "convert":
			what = "converts it"
		case s.Step != "":
			what = "gives it a " + s.Step + " step"
		case !sameJSON(pf, nf):
			what = "changes its type, constraints, default, requiredness, effect or index"
		}
		if what != "" {
			rej = append(rej, Rejection{Code: CodeSeedField, Object: prev.Name, Field: fmt.Sprintf("%s (field %d)", pf.Name, pf.ID),
				Message: fmt.Sprintf("this change %s, and it is a field of the seed kind %s: the release owns the shapes of its seed kinds' fields, so a person may only add fields to a seed kind",
					what, prev.Name)})
		}
	}
	return rej
}

// MigrationStep is one declared step, as authored in the kind object's migration field.
//   - rename: field is the older revision's name, to the newer's. The field keeps its
//     identity, so a rename alone rewrites nothing.
//   - default: field is the newer revision's; value is set where an object has none.
//   - drop: field is the older revision's, which the newer one no longer has.
//   - convert: field is in both. The conversion is from a fixed table: string to int, int to
//     string, string to enum, enum to enum (by map, else by the same value), a value to a list
//     of one, and within one type to narrower constraints. A value that does not convert, or
//     does not fit the new type, takes the fallback, which must be of the new type.
type MigrationStep struct {
	Step     string            `json:"step"`
	Field    string            `json:"field"`
	To       string            `json:"to,omitempty"`
	Value    json.RawMessage   `json:"value,omitempty"`
	Map      map[string]string `json:"map,omitempty"`
	Fallback json.RawMessage   `json:"fallback,omitempty"`
}

func (s MigrationStep) String() string {
	switch s.Step {
	case "rename":
		return fmt.Sprintf("rename %s to %s", s.Field, s.To)
	case "default":
		return fmt.Sprintf("default %s %s", s.Field, s.Value)
	case "convert":
		return fmt.Sprintf("convert %s (fallback %s)", s.Field, s.Fallback)
	}
	return s.Step + " " + s.Field
}

// parseMigration reads a kind input's migration field. Steps equal to prev's are the steps
// that made prev, read back with the kind and put again: they are not run a second time, and
// the new revision has none. renames maps each renamed field's new name to its old one.
func parseMigration(raw json.RawMessage, prev *KindRev, add func(code, field, format string, a ...any)) ([]MigrationStep, map[string]string) {
	if len(raw) == 0 || string(raw) == "null" || string(raw) == "[]" {
		return nil, nil
	}
	var steps []MigrationStep
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(&steps); err != nil {
		add(CodeType, "migration", "not a list of migration steps: %v", err)
		return nil, nil
	}
	for i := range steps {
		for _, p := range []*json.RawMessage{&steps[i].Value, &steps[i].Fallback} {
			if len(*p) > 0 {
				if c, err := Canonical(*p); err == nil {
					*p = c
				}
			}
		}
	}
	if prev == nil {
		add(CodeStep, "migration", "a new kind has no objects to migrate; declare it without steps")
		return nil, nil
	}
	if sameJSON(steps, prev.Migration) {
		return nil, nil
	}
	renames := map[string]string{}
	for i, s := range steps {
		path := fmt.Sprintf("migration[%d]", i)
		bad := func(format string, a ...any) { add(CodeStep, path, "%s: %s", s.Step, fmt.Sprintf(format, a...)) }
		switch s.Step {
		case "rename", "default", "drop", "convert":
		default:
			add(CodeStep, path, "a step is one of rename, default, drop and convert, got %q", s.Step)
			continue
		}
		if s.Field == "" {
			bad("names no field")
			continue
		}
		if (s.To != "") != (s.Step == "rename") || (len(s.Value) > 0) != (s.Step == "default") ||
			(len(s.Fallback) > 0) != (s.Step == "convert") || (s.Map != nil && s.Step != "convert") {
			bad("a rename takes to, a default takes value, a convert takes fallback and may take map, and a drop takes only its field")
			continue
		}
		if s.Step == "rename" {
			if !fieldName.MatchString(s.To) {
				bad("%q is not a field name", s.To)
				continue
			}
			renames[s.To] = s.Field
		}
	}
	return steps, renames
}

// Change is a tenant's change to a kind, checked and ready to apply.
type Change struct {
	From KindRev
	// To is the new revision, without its identity: N one above From's, and Extends set to
	// From when nothing is rewritten.
	To KindRev
	// Rewrite says the objects take new values: To has tables of its own, and each live and
	// retiring object gets a move row. Scan says each object is checked against To, which a
	// rewrite and a narrowing both need.
	Rewrite, Scan bool
	Lines         []PlanLine // the kind's part of the plan, each change compatible or carried by a step
	steps         map[FieldID]MigrationStep
}

// CheckKindChange checks a tenant's put of an existing kind, compiled against prev. It returns
// nil and no rejection when nothing changes. It refuses: a change to what this release's own
// code reads (P0501, naming the reader); the kind's class, converges or copies (P0512); a
// type change without a convert step (P0508), a removed field without a drop step (P0509), a
// new required field without a default step (P0510), a change to a record's sub-fields
// (P0516); and a step that cannot apply (P0518). A narrowing, or a field made required, is
// accepted here and checked against every object by Migrate.
func CheckKindChange(in json.RawMessage, prev KindRev) (*Change, []Rejection) {
	kr, rej := compile(in, &prev, false)
	if len(rej) > 0 {
		return nil, rej
	}
	if unchanged(prev, kr) && len(kr.Migration) == 0 {
		return nil, nil
	}
	c := &Change{From: prev, steps: map[FieldID]MigrationStep{}}
	add := func(code, field, format string, a ...any) {
		rej = append(rej, Rejection{Code: code, Object: prev.Name, Field: field, Message: fmt.Sprintf(format, a...)})
	}
	line := func(format string, a ...any) {
		c.Lines = append(c.Lines, PlanLine{Text: "    " + fmt.Sprintf(format, a...)})
	}

	// Each step against the two revisions.
	var touched []FieldID
	for i, s := range kr.Migration {
		path := fmt.Sprintf("migration[%d]", i)
		bad := func(format string, a ...any) { add(CodeStep, path, "%s: %s", s, fmt.Sprintf(format, a...)) }
		var id FieldID
		switch s.Step {
		case "rename":
			pf, ok := prev.FieldByName(s.Field)
			if !ok {
				bad("the kind has no field %s", s.Field)
				continue
			}
			if o, ok := prev.FieldByName(s.To); ok && o.ID != pf.ID {
				bad("%s is the name of another field (field %d); rename onto an existing name is refused", s.To, o.ID)
				continue
			}
			nf, ok := kr.FieldByName(s.To)
			if !ok || nf.ID != pf.ID {
				bad("the new revision has no field %s with %s's identity (field %d)", s.To, s.Field, pf.ID)
				continue
			}
			id = pf.ID
		case "drop":
			pf, ok := prev.FieldByName(s.Field)
			if !ok {
				bad("the kind has no field %s", s.Field)
				continue
			}
			if _, ok := kr.Field(pf.ID); ok {
				bad("the new revision keeps field %d", pf.ID)
				continue
			}
			id = pf.ID
		case "default":
			nf, ok := kr.FieldByName(s.Field)
			if !ok {
				bad("the new revision has no field %s", s.Field)
				continue
			}
			if HoldsRefs(nf) {
				bad("%s holds references; setting references by a step is not built in this stage", s.Field)
				continue
			}
			if _, code, msg := convert(nf.Type, s.Value); code != "" {
				bad("the value %s is not of the field's type: it %s", s.Value, msg)
				continue
			}
			if quotedInt(nf.Type, s.Value) {
				bad("the value %s is not of the field's type %s: it is a string; write the number without quotes", s.Value, shortType(nf.Type))
				continue
			}
			id = nf.ID
		case "convert":
			nf, ok := kr.FieldByName(s.Field)
			if !ok {
				bad("the new revision has no field %s", s.Field)
				continue
			}
			pf, ok := prev.Field(nf.ID)
			if !ok {
				bad("%s is a new field; a convert changes a field the kind has", s.Field)
				continue
			}
			if HoldsRefs(pf) || HoldsRefs(nf) {
				bad("%s holds references; converting references is not built in this stage", s.Field)
				continue
			}
			if why := convertible(pf.Type, nf.Type, s.Map); why != "" {
				bad("%s", why)
				continue
			}
			if _, code, msg := convert(nf.Type, s.Fallback); code != "" {
				bad("the fallback %s is not of the new type %s: it %s", s.Fallback, shortType(nf.Type), msg)
				continue
			}
			if quotedInt(nf.Type, s.Fallback) {
				bad("the fallback %s is not of the new type %s: it is a string; write the number without quotes", s.Fallback, shortType(nf.Type))
				continue
			}
			id = nf.ID
		}
		if o, ok := c.steps[id]; ok {
			bad("field %d has another step (%s); one step per field", id, o)
			continue
		}
		c.steps[id] = s
		touched = append(touched, id)
	}
	// What this release's own code reads: by name, as CheckKind always has.
	rej = append(rej, releaseReads(prev, kr, touched)...)
	if len(rej) > 0 {
		return nil, rej
	}

	if prev.Class != kr.Class {
		add(CodeKindShape, "class", "class changes from %s to %s; a kind's class does not change", prev.Class, kr.Class)
	}
	if prev.Converges != kr.Converges {
		add(CodeKindShape, "converges", "converges changes from %s to %s; it does not change", prev.Converges, kr.Converges)
	}
	if !sameJSON(prev.Copies, kr.Copies) {
		add(CodeKindShape, "copies", "copies change; they do not change")
	}
	for _, pf := range prev.Fields {
		name := fmt.Sprintf("%s (field %d)", pf.Name, pf.ID)
		nf, has := kr.Field(pf.ID)
		s, stepped := c.steps[pf.ID]
		if !has {
			if s.Step != "drop" {
				add(CodeFieldRemoved, pf.Name, "%s is removed, and the change carries no migration step for it: a removed field needs a drop step", name)
				continue
			}
			line("- %s: dropped", name)
			c.Rewrite = true
			continue
		}
		if nf.Name != pf.Name {
			line("~ %s: renamed to %s", name, nf.Name)
		}
		switch {
		case !sameKind(pf.Type, nf.Type) && !(stepped && s.Step == "convert"):
			add(CodeFieldType, pf.Name, "%s: its type changes from %s to %s, and the change carries no migration step for it: a type change needs a convert step with a fallback",
				name, shortType(pf.Type), shortType(nf.Type))
			continue
		case IsRecordList(pf.Type) && IsRecordList(nf.Type) && !sameJSON(pf.Type.Elem.Fields, nf.Type.Elem.Fields):
			add(CodeNotCompatible, pf.Name, "%s: its records' sub-fields change; not built in this stage", name)
			continue
		}
		if stepped && s.Step == "convert" {
			line("~ %s: converted from %s to %s, fallback %s", name, shortType(pf.Type), shortType(nf.Type), s.Fallback)
			c.Rewrite = true
		} else if w, n := widening(pf.Type, nf.Type); n != "" {
			line("~ %s: narrowed (%s); every object is checked", name, n)
			c.Scan = true
		} else if w != "" {
			line("~ %s: widened (%s)", name, w)
		}
		switch {
		case !pf.Required && nf.Required:
			line("~ %s: becomes required; every object is checked", name)
			c.Scan = true
		case pf.Required && !nf.Required:
			line("~ %s: no longer required", name)
		}
		if !sameJSON(pf.Default, nf.Default) && !nf.Required {
			line("~ %s: its default changes to %s; objects keep their values", name, defaultText(nf))
		}
		if pf.Effect != nf.Effect {
			line("~ %s: its effect changes from %s to %s", name, pf.Effect, nf.Effect)
		}
		switch {
		case !pf.Indexed && nf.Indexed:
			line("+ index on %s", name)
		case pf.Indexed && !nf.Indexed:
			line("- index on %s", name)
		}
		if stepped && s.Step == "default" {
			line("~ %s: set to %s where an object has none", name, s.Value)
			c.Rewrite = true
		}
	}
	for _, nf := range kr.Fields {
		if _, had := prev.Field(nf.ID); had {
			continue
		}
		name := fmt.Sprintf("%s (field %d)", nf.Name, nf.ID)
		s := c.steps[nf.ID]
		switch {
		case s.Step == "default":
			line("+ %s: %s, set to %s on every object", name, shortType(nf.Type), s.Value)
			c.Rewrite = true
		case nf.Required:
			add(CodeFieldRequired, nf.Name, "+ %s: required, and the change carries no default step: objects made before it would have no value", name)
			continue
		case nf.Default != nil && len(Refs(KindRev{Fields: []Field{nf}}, map[FieldID]Value{nf.ID: *nf.Default})) > 0:
			add(CodeNotCompatible, nf.Name, "+ %s: a new reference field with a default would give every object a reference nothing resolved; add it without one", name)
			continue
		default:
			line("+ %s: %s, %s", name, shortType(nf.Type), defaultText(nf))
		}
		if nf.Indexed {
			line("+ index on %s", name)
		}
	}
	if len(rej) > 0 {
		return nil, rej
	}
	if c.Rewrite {
		c.Scan = true
	}
	kr.ID, kr.N = ident.ID{}, prev.N+1
	if !c.Rewrite {
		kr.Extends = prev.ID
	}
	c.To = kr
	return c, nil
}

func defaultText(f Field) string {
	if f.Default == nil {
		return "no default"
	}
	return "default " + string(Display(f, *f.Default))
}

// convertible says why a convert from type a to type b is outside the table, or "".
func convertible(a, b Type, m map[string]string) string {
	scalarBase := func(t Type) bool { return t.Elem == nil && t.Base != "record" && t.Base != "list" && t.Base != "map" }
	ok := false
	switch {
	case sameKind(a, b):
		ok = true // narrower constraints, or enum to enum
	case a.Base == "string" && b.Base == "int", a.Base == "int" && b.Base == "string", a.Base == "string" && b.Base == "enum":
		ok = true
	case scalarBase(a) && b.Base == "list" && b.Elem != nil && sameKind(a, *b.Elem):
		ok = true // a value to a list of one
	}
	if !ok {
		return fmt.Sprintf("%s to %s is not in the conversion table (string to int, int to string, string to enum, enum to enum, a value to a list of one)",
			shortType(a), shortType(b))
	}
	if m == nil {
		return ""
	}
	if a.Base != "enum" || b.Base != "enum" {
		return "a map converts enum to enum only"
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		if !contains(a.Values, k) {
			return fmt.Sprintf("the map's key %q is not one of the old values (%s)", k, strings.Join(a.Values, ", "))
		}
		if !contains(b.Values, m[k]) {
			return fmt.Sprintf("the map's value %q is not one of the new values (%s)", m[k], strings.Join(b.Values, ", "))
		}
	}
	return ""
}

// Migrate gives one object's values under c.To, from its values under c.From: each field
// carried by its identity, then the steps. A convert that fails, or gives a value the new
// type refuses, takes the fallback. The result is validated as any write is, so a narrowing
// an object breaks, or a required field it lacks, is refused here, naming the field: that is
// the totality check, run over every object before anything is proposed.
func (c *Change) Migrate(old map[FieldID]Value) (map[FieldID]Value, []Rejection) {
	raw := map[string]json.RawMessage{}
	for _, nf := range c.To.Fields {
		pf, had := c.From.Field(nf.ID)
		s := c.steps[nf.ID]
		var v json.RawMessage
		if had {
			if ov, ok := old[nf.ID]; ok && !ov.Absent {
				v = Display(pf, ov)
			}
		}
		if s.Step == "convert" {
			if v != nil {
				v = convertValue(pf, nf, v, s)
				if _, code, _ := convert(nf.Type, v); code != "" {
					v = s.Fallback
				}
			} else if nf.Required {
				v = s.Fallback
			}
		}
		if s.Step == "default" && v == nil {
			v = s.Value
		}
		if v != nil {
			raw[nf.Name] = v
		}
	}
	return Validate(c.To, raw)
}

// convertValue is one value, in its authored form under pf, converted toward nf by the table.
// What it gives is checked against nf by the caller, which falls back on a refusal.
func convertValue(pf, nf Field, v json.RawMessage, s MigrationStep) json.RawMessage {
	a, b := pf.Type, nf.Type
	switch {
	case a.Base == "string" && b.Base == "int":
		var str string
		if json.Unmarshal(v, &str) != nil {
			return v
		}
		n, err := strconv.ParseInt(strings.TrimSpace(str), 10, 64)
		if err != nil {
			return v
		}
		return json.RawMessage(strconv.FormatInt(n, 10))
	case a.Base == "int" && b.Base == "string":
		out, _ := json.Marshal(string(v))
		return out
	case a.Base == "enum" && b.Base == "enum":
		var str string
		if json.Unmarshal(v, &str) == nil {
			if to, ok := s.Map[str]; ok {
				out, _ := json.Marshal(to)
				return out
			}
		}
		return v
	case b.Base == "list" && a.Base != "list":
		return json.RawMessage("[" + string(v) + "]")
	}
	return v // string to enum, and within one type: kept, if the new type takes it
}

// Diff is an object's values that a migration changes, each as "name: old -> new", for the
// plan. A dropped field shows as "name: old -> (dropped)".
func (c *Change) Diff(old, nw map[FieldID]Value) []string {
	var out []string
	for _, pf := range c.From.Fields {
		if _, has := c.To.Field(pf.ID); !has {
			out = append(out, fmt.Sprintf("%s: %s -> (dropped)", pf.Name, clip(Display(pf, old[pf.ID]))))
		}
	}
	for _, nf := range c.To.Fields {
		nv := Display(nf, nw[nf.ID])
		pf, had := c.From.Field(nf.ID)
		if !had {
			if !nw[nf.ID].Absent {
				out = append(out, fmt.Sprintf("%s: (none) -> %s", nf.Name, clip(nv)))
			}
			continue
		}
		if ov := Display(pf, old[pf.ID]); !bytes.Equal(ov, nv) || !Equal(old[pf.ID], nw[nf.ID]) {
			out = append(out, fmt.Sprintf("%s: %s -> %s", nf.Name, clip(ov), clip(nv)))
		}
	}
	return out
}

// clip shortens a value for a plan line: a migration's plan lists every object, and a long
// value would make it unreadable. The entry carries each value whole.
func clip(b []byte) string {
	const max = 120
	if len(b) <= max {
		return string(b)
	}
	return fmt.Sprintf("%s... (%d bytes)", b[:max], len(b))
}

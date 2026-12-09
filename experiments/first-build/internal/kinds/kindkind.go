package kinds

import (
	"bytes"
	"encoding/json"
	"fmt"
	"reflect"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// Rejection codes from CheckKind.
const (
	CodeReleaseRead = "P0501" // a field or kind this release's own code reads
	CodeDecision    = "P0502" // a decision kind
	CodeKindKind    = "P0503" // the kind that describes kinds
	CodeKindChange  = "P0504" // deleting a kind, or the objects of a kind delete is not built for
	CodeNotBuilt    = "P0505" // a construct the kind that describes kinds names but this release does not build
)

// The kind that describes kinds is compiled code. These are its fields' identities.
const (
	KindFieldClass     FieldID = 1
	KindFieldConverges FieldID = 2
	KindFieldFields    FieldID = 3
	KindFieldCopies    FieldID = 4
	KindFieldNext      FieldID = 5
	KindFieldDiagnoses FieldID = 6
	KindFieldMigration FieldID = 7 // release 2 (plans/stage3.md, decision 14)
)

// systemColumns are the names every kind's table already uses. A tenant's kind may not take
// them. The release's own decision kinds do: outcome has changeset and state fields. Columns
// are f<id>, so nothing clashes in SQL; the query layer (stage 3) must tell the two apart.
var systemColumns = []string{"id", "tenant", "name", "gen", "rev", "writer", "changeset", "log_index", "state", "kind_rev"}

// notBuilt are the constructs ADR 0011 names that stage 1 refuses.
var notBuilt = map[string]string{
	"union": "tagged unions", "label": "labels", "secret": "secrets",
}

// kindKind describes the kind objects themselves. It is never checked by CheckKind: it is the
// code that does the checking, and it changes only with a release (ADR 0001).
// The store's engine's limits on a kind, named as the engine's, and checked here so that a
// kind admission accepts always gets its tables (ADR 0009: a committed entry always applies).
// Another engine brings its own values; nothing else in the kind rules depends on SQLite.
const (
	// EngineMaxFields keeps a kind's table (9 system columns and one per field) and its
	// statements well under SQLite's 2,000 columns (SQLITE_MAX_COLUMN), with room for
	// system columns later.
	EngineMaxFields = 1000
	// EngineMaxFieldID keeps the next identity from wrapping, and column names (f<id>) short.
	EngineMaxFieldID FieldID = 1_000_000
)

func kindKind() KindRev {
	return KindRev{
		Name: "kind", N: 1, Class: Declared, Converges: "commit",
		Fields: []Field{
			{ID: KindFieldClass, Name: "class", Type: Type{Base: "enum", Values: []string{"declared", "decision"}}, Required: true, Effect: "live"},
			{ID: KindFieldConverges, Name: "converges", Type: Type{Base: "enum", Values: []string{"commit", "controller"}}, Default: ptr(StrValue("commit")), Effect: "live"},
			{ID: KindFieldFields, Name: "fields", Type: Type{Base: "list", Elem: &Type{Base: "record"}}, Required: true, Effect: "live"},
			{ID: KindFieldCopies, Name: "copies", Type: Type{Base: "list", Elem: &Type{Base: "string"}}, Default: ptr(JSONValue([]byte("[]"))), Effect: "live"},
			{ID: KindFieldNext, Name: "next_field", Type: Type{Base: "int", Min: i64(1)}, Effect: "live"},
			{ID: KindFieldDiagnoses, Name: "diagnoses", Type: Type{Base: "list", Elem: &Type{Base: "record"}}, Default: ptr(JSONValue([]byte("[]"))), Effect: "live"},
			{ID: KindFieldMigration, Name: "migration", Type: Type{Base: "list", Elem: &Type{Base: "record"}}, Default: ptr(JSONValue([]byte("[]"))), Effect: "live"},
		},
		NextField: 8,
	}
}

// Values renders a kind revision as the field values of its kind object, keyed by the field
// identities of the kind that describes kinds.
func (kr KindRev) Values() map[FieldID]Value {
	fields, _ := json.Marshal(kr.Fields)
	fields, _ = Canonical(fields)
	copies := kr.Copies
	if copies == nil {
		copies = []string{}
	}
	cp, _ := json.Marshal(copies)
	diags := kr.Diagnoses
	if diags == nil {
		diags = []DiagnosisDecl{}
	}
	dg, _ := json.Marshal(diags)
	dg, _ = Canonical(dg)
	// No steps render exactly as the field's default, [], so the finalize entry that adds the
	// field writes no update to a kind object that has none.
	steps := kr.Migration
	if steps == nil {
		steps = []MigrationStep{}
	}
	mg, _ := json.Marshal(steps)
	mg, _ = Canonical(mg)
	return map[FieldID]Value{
		KindFieldMigration: JSONValue(mg),
		KindFieldDiagnoses: JSONValue(dg),
		KindFieldClass:     StrValue(string(kr.Class)),
		KindFieldConverges: StrValue(kr.Converges),
		KindFieldFields:    JSONValue(fields),
		KindFieldCopies:    JSONValue(cp),
		KindFieldNext:      IntValue(int64(kr.NextField)),
	}
}

// ObjectValues is the row of kr's kind object under kindKR, the revision of the kind that
// describes kinds it is written with: Values, and every other field of kindKR filled
// (WithDefaults). A field the kind that describes kinds gains in a release is written with its
// default until Values is taught it, so the insert has every field the applier requires.
func (kr KindRev) ObjectValues(kindKR KindRev) map[FieldID]Value {
	return WithDefaults(kindKR, kr.Values())
}

// WithDefaults is vals with every field of kr that vals lacks set as Validate sets an omitted
// field: its default, or absent where it has none. A required field with no default stays
// missing, so the applier refuses the insert. vals is not changed.
func WithDefaults(kr KindRev, vals map[FieldID]Value) map[FieldID]Value {
	out := make(map[FieldID]Value, len(kr.Fields))
	for id, v := range vals {
		out[id] = v
	}
	for _, f := range kr.Fields {
		if _, ok := out[f.ID]; ok {
			continue
		}
		switch {
		case f.Default != nil:
			out[f.ID] = *f.Default
		case !f.Required:
			out[f.ID] = AbsentValue()
		}
	}
	return out
}

type kindInput struct {
	Class       string          `json:"class"`
	Converges   string          `json:"converges"`
	Fields      json.RawMessage `json:"fields"`
	Copies      []string        `json:"copies"`
	NextField   json.RawMessage `json:"next_field"` // accepted so a kind read back can be put again; the server sets it
	Diagnoses   json.RawMessage `json:"diagnoses"`
	Migration   json.RawMessage `json:"migration"`
	Labels      json.RawMessage `json:"labels"`
	Constraints json.RawMessage `json:"constraints"`
}

type fieldInput struct {
	ID          *FieldID        `json:"id"`
	Name        string          `json:"name"`
	Type        json.RawMessage `json:"type"`
	Required    bool            `json:"required"`
	Default     json.RawMessage `json:"default"`
	Effect      string          `json:"effect"`
	Indexed     bool            `json:"indexed"`
	Constraints json.RawMessage `json:"constraints"`
}

type typeInput struct {
	Type
	Elem        *typeInput      `json:"elem,omitempty"`
	Fields      json.RawMessage `json:"fields,omitempty"`   // records
	Variants    json.RawMessage `json:"variants,omitempty"` // tagged unions
	Constraints json.RawMessage `json:"constraints,omitempty"`
}

// CheckKind is the compiled code that checks objects of the kind that describes kinds. in is
// the kind object's fields as authored; prev is the kind's current revision, or nil for a new
// kind. It assigns field identities: a field keeps its identity by its "id" or, without one,
// by its name; a new field gets the next identity, and none is reused.
//
// A change to an existing kind is CheckKindChange's (migrate.go): CheckKind gives its new
// revision. If nothing changes, it returns prev and no rejection: the put is unchanged.
// Rejections carry prev's name, or no name for a new kind.
func CheckKind(in json.RawMessage, prev *KindRev) (KindRev, []Rejection) {
	if prev == nil {
		return compile(in, nil, false)
	}
	c, rej := CheckKindChange(in, *prev)
	switch {
	case len(rej) > 0:
		return KindRev{}, rej
	case c == nil:
		return *prev, nil
	}
	return c.To, nil
}

func compile(in json.RawMessage, prev *KindRev, release bool) (KindRev, []Rejection) {
	obj := ""
	if prev != nil {
		obj = prev.Name
		if prev.Name == "kind" {
			return KindRev{}, []Rejection{{Code: CodeKindKind, Object: "kind",
				Message: "the kind that describes kinds changes only with a release"}}
		}
		if prev.Class == Decision && !release {
			return KindRev{}, []Rejection{{Code: CodeDecision, Object: prev.Name,
				Message: "a decision kind changes only with a release"}}
		}
	}
	var rej []Rejection
	add := func(code, field, format string, a ...any) {
		rej = append(rej, Rejection{Code: code, Object: obj, Field: field, Message: fmt.Sprintf(format, a...)})
	}

	var keys map[string]json.RawMessage
	if err := json.Unmarshal(in, &keys); err != nil {
		add(CodeType, "", "a kind's fields must be an object: %v", err)
		return KindRev{}, rej
	}
	var known []string
	for _, f := range reflect.VisibleFields(reflect.TypeOf(kindInput{})) {
		known = append(known, strings.Split(f.Tag.Get("json"), ",")[0])
	}
	for _, k := range sortedKeys(keys) {
		if !contains(known, k) {
			add(CodeUnknown, k, "the kind that describes kinds has no field %q", k)
		}
	}
	var ki kindInput
	if err := json.Unmarshal(in, &ki); err != nil {
		add(CodeType, "", "not a kind: %v", err)
		return KindRev{}, rej
	}
	if len(ki.Labels) > 0 {
		add(CodeNotBuilt, "labels", "labels are not built yet")
	}
	if len(ki.Constraints) > 0 {
		add(CodeNotBuilt, "constraints", "CEL constraints are not built yet")
	}
	var diags []DiagnosisDecl
	if len(ki.Diagnoses) > 0 && string(ki.Diagnoses) != "null" && string(ki.Diagnoses) != "[]" {
		err := json.Unmarshal(ki.Diagnoses, &diags)
		switch {
		case err != nil:
			add(CodeType, "diagnoses", "not a list of diagnosis declarations: %v", err)
		case release:
			checkDiagnoses(diags, add)
		case prev == nil || !sameJSON(diags, prev.Diagnoses):
			// A kind read back carries the diagnoses its release declared; putting those back
			// unchanged declares nothing.
			add(CodeNotBuilt, "diagnoses", "a tenant kind cannot declare diagnoses until tenant controllers are built")
		}
	}
	steps, renames := parseMigration(ki.Migration, prev, add)

	kr := KindRev{N: 1, Class: Class(ki.Class), Converges: ki.Converges, Copies: ki.Copies, Diagnoses: diags, Migration: steps}
	switch kr.Class {
	case Declared:
	case Decision:
		if !release && prev == nil {
			add(CodeDecision, "class", "decision kinds come only with a release")
		}
	case "":
		add(CodeRequired, "class", "the field \"class\" is required")
	default:
		add(CodeEnum, "class", "the field \"class\" must be one of declared, decision, got %q", ki.Class)
	}
	switch kr.Converges {
	case "":
		kr.Converges = "commit"
	case "commit":
	case "controller":
		if !release && prev == nil {
			add(CodeNotBuilt, "converges", "a kind whose outcomes a controller converges comes only with a release")
		}
	default:
		add(CodeEnum, "converges", "the field \"converges\" must be one of commit, controller, got %q", ki.Converges)
	}
	for i, c := range kr.Copies {
		k, f, ok := strings.Cut(c, ".")
		if kr.Class != Decision {
			add(CodeType, fmt.Sprintf("copies[%d]", i), "only a decision kind copies facts")
		} else if !ok || !fieldName.MatchString(k) || !fieldName.MatchString(f) {
			add(CodeType, fmt.Sprintf("copies[%d]", i), "%q is not kind.field", c)
		}
	}
	if len(kr.Copies) == 0 {
		kr.Copies = nil
	}

	var fis []fieldInput
	if len(ki.Fields) == 0 {
		add(CodeRequired, "fields", "the field \"fields\" is required")
	} else if err := json.Unmarshal(ki.Fields, &fis); err != nil {
		add(CodeType, "fields", "the field \"fields\" must be a list of field records: %v", err)
	}

	// Identities: given, kept by name from prev, or new.
	next := FieldID(1)
	if prev != nil {
		next = prev.NextField
	}
	used := map[FieldID]bool{}
	if len(fis) > EngineMaxFields {
		add(CodeRange, "fields", "the store's engine allows a kind at most %d fields, got %d", EngineMaxFields, len(fis))
		fis = nil
	}
	for i, fi := range fis {
		if fi.ID != nil && *fi.ID > EngineMaxFieldID {
			add(CodeRange, fmt.Sprintf("fields[%d].id", i), "the store's engine allows a field identity at most %d", EngineMaxFieldID)
			continue
		}
		if fi.ID != nil && *fi.ID >= next {
			next = *fi.ID + 1
		}
		for _, id := range givenSubIDs(fi.Type) {
			if id >= next && id <= EngineMaxFieldID {
				next = id + 1
			}
		}
	}
	var defaults []json.RawMessage // each kept field's authored default, converted once sub-fields have identities
	names := map[string]bool{}
	indexed := 0
	for i, fi := range fis {
		path := fmt.Sprintf("fields[%d]", i)
		f := Field{Name: fi.Name, Required: fi.Required, Effect: fi.Effect, Indexed: fi.Indexed}
		switch {
		case fi.ID != nil && *fi.ID == 0:
			add(CodeRange, path+".id", "a field identity starts at 1")
		case fi.ID != nil:
			f.ID = *fi.ID
			// An identity below prev's next one is prev's: a field may be given only one prev
			// holds as a field, so an identity a dropped field or sub-field held is never
			// given again (plans/typed-references.md, slice 1's check, finding 4).
			if prev != nil && f.ID < prev.NextField {
				if _, ok := prev.Field(f.ID); !ok {
					add(CodeType, path+".id", "the field identity %d is not a field of the kind's previous revision; an identity a field or sub-field has held is never given to another", f.ID)
				}
			}
		case prev != nil:
			// A field a rename step names keeps the identity of the field it renames.
			from := fi.Name
			if old, ok := renames[fi.Name]; ok {
				from = old
			}
			if pf, ok := prev.FieldByName(from); ok {
				f.ID = pf.ID
			}
		}
		if f.ID == 0 {
			if next > EngineMaxFieldID {
				add(CodeRange, path+".id", "the kind has used every field identity the store's engine allows, up to %d", EngineMaxFieldID)
				continue
			}
			f.ID = next
			next++
		}
		if used[f.ID] {
			add(CodeType, path+".id", "the field identity %d is used twice", f.ID)
		}
		used[f.ID] = true

		switch {
		case !fieldName.MatchString(fi.Name):
			add(CodeType, path+".name", "%q is not a field name (a lower-case letter, then letters, digits or _)", fi.Name)
		case names[fi.Name]:
			add(CodeType, path+".name", "the field %q is named twice", fi.Name)
		case !release && contains(systemColumns, fi.Name):
			add(CodeType, path+".name", "%q is a system column of every kind's table", fi.Name)
		}
		names[fi.Name] = true
		if len(fi.Constraints) > 0 {
			add(CodeNotBuilt, path+".constraints", "CEL constraints are not built yet")
		}
		switch f.Effect {
		case "":
			f.Effect = "replace"
		case "live", "restart", "replace":
		default:
			add(CodeEnum, path+".effect", "a change effect is one of live, restart, replace, got %q", fi.Effect)
		}
		if f.Indexed {
			indexed++
			if indexed > 1 {
				add(CodeType, path+".indexed", "a kind has at most one indexed field")
			}
		}
		t, ok := checkType(fi.Type, path+".type", false, add)
		if !ok {
			continue
		}
		f.Type = t
		if len(fi.Default) > 0 && string(fi.Default) != "null" && f.Required {
			add(CodeType, path+".default", "a required field takes no default")
		}
		kr.Fields = append(kr.Fields, f)
		defaults = append(defaults, fi.Default)
	}
	// Sub-field identities, after every top-level field has its own, so adding a record field
	// moves no other field's identity: given, kept by name from prev's same field, or new.
	for i := range kr.Fields {
		f := &kr.Fields[i]
		if !IsRecordList(f.Type) {
			continue
		}
		var pt *Type
		if prev != nil {
			if pf, ok := prev.Field(f.ID); ok && IsRecordList(pf.Type) {
				pt = pf.Type.Elem
			}
		}
		subs := append([]SubField(nil), f.Type.Elem.Fields...)
		for j := range subs {
			s := &subs[j]
			at := fmt.Sprintf("%s.type.elem.fields[%d].id", f.Name, j)
			if s.ID > EngineMaxFieldID {
				add(CodeRange, at, "the store's engine allows a field identity at most %d", EngineMaxFieldID)
				continue
			}
			// A given identity below prev's next one must be the same field's sub-field in
			// prev, as for a field above.
			if s.ID != 0 && prev != nil && s.ID < prev.NextField {
				held := false
				if pt != nil {
					for _, ps := range pt.Fields {
						held = held || ps.ID == s.ID
					}
				}
				if !held {
					add(CodeType, at, "the field identity %d is not a sub-field of %s in the kind's previous revision; an identity a field or sub-field has held is never given to another", s.ID, f.Name)
				}
			}
			if s.ID == 0 && pt != nil {
				if ps, ok := pt.SubFieldByName(s.Name); ok {
					s.ID = ps.ID
				}
			}
			if s.ID == 0 {
				if next > EngineMaxFieldID {
					add(CodeRange, fmt.Sprintf("fields[%d].type.elem.fields[%d].id", i, j), "the kind has used every field identity the store's engine allows")
					continue
				}
				s.ID = next
				next++
			}
			if used[s.ID] {
				add(CodeType, fmt.Sprintf("%s.type.elem.fields[%d].id", f.Name, j), "the field identity %d is used twice", s.ID)
			}
			used[s.ID] = true
		}
		elem := *f.Type.Elem
		elem.Fields = subs
		f.Type.Elem = &elem
	}
	for i := range kr.Fields {
		f := &kr.Fields[i]
		if d := defaults[i]; len(d) > 0 && string(d) != "null" && !f.Required {
			v, code, msg := convert(f.Type, d)
			if code != "" {
				// A kind read back holds its defaults in the stored form ({"s": "commit"}), so
				// that form is taken too, after the authored one, and a kind read back can be
				// put again.
				var tv Value
				if json.Unmarshal(d, &tv) == nil {
					if v2, c2, _ := convert(f.Type, Display(*f, tv)); c2 == "" {
						v, code = v2, ""
					}
				}
			}
			if code != "" {
				add(code, f.Name+".default", "the default %s", msg)
			} else {
				f.Default = &v
			}
		}
	}
	kr.NextField = next
	if len(rej) > 0 {
		return KindRev{}, rej
	}
	if prev != nil {
		// Compiled against a stored revision: the same kind, at the next revision. Its
		// identities are prev's by name, and a new field takes prev's next identity (decision
		// 4 of plans/stage3.md).
		kr.ID, kr.Kind, kr.Name, kr.Tenant, kr.N = prev.ID, prev.Kind, prev.Name, prev.Tenant, prev.N
		if kr.NextField < prev.NextField {
			kr.NextField = prev.NextField
		}
	}
	return kr, nil
}

// unchanged says whether kr, compiled against prev, changes nothing of it but its migration
// steps, which say how a revision was made and are not a change on their own.
func unchanged(prev, kr KindRev) bool {
	return len(changedFields(prev, kr)) == 0 && prev.Class == kr.Class && prev.Converges == kr.Converges &&
		reflect.DeepEqual(prev.Copies, kr.Copies) && sameJSON(prev.Diagnoses, kr.Diagnoses)
}

// releaseReads refuses a change to a kind or field this release's own code reads, naming the
// reader (P0501). stepped are the fields a migration step rewrites, changed or not.
func releaseReads(prev, kr KindRev, stepped []FieldID) []Rejection {
	var rej []Rejection
	add := func(code, field, format string, a ...any) {
		rej = append(rej, Rejection{Code: code, Object: prev.Name, Field: field, Message: fmt.Sprintf(format, a...)})
	}
	changed := changedFields(prev, kr)
	for _, id := range stepped {
		if !slices.Contains(changed, id) {
			changed = append(changed, id)
		}
	}
	// The release's reads are matched by name: a stored kind's identities can differ from the
	// compiled seed's (decision 4 of plans/stage3.md), and the stored ones are named here.
	name := func(id FieldID) string {
		if f, ok := prev.Field(id); ok {
			return f.Name
		}
		f, _ := kr.Field(id)
		return f.Name
	}
	for _, r := range ReleaseReads {
		if r.Kind != prev.Name {
			continue
		}
		if r.FieldName == "" {
			add(CodeReleaseRead, "", "read by this release (%s)", r.Reader)
			continue
		}
		for _, id := range changed {
			if name(id) == r.FieldName {
				add(CodeReleaseRead, fmt.Sprintf("%s (field %d)", r.FieldName, id), "read by this release (%s)", r.Reader)
			}
		}
	}
	return rej
}

// changedFields lists the identities of fields added, removed or changed between a and b.
func changedFields(a, b KindRev) []FieldID {
	var out []FieldID
	for _, fa := range a.Fields {
		fb, ok := b.Field(fa.ID)
		if !ok || !sameField(fa, fb) {
			out = append(out, fa.ID)
		}
	}
	for _, fb := range b.Fields {
		if _, ok := a.Field(fb.ID); !ok {
			out = append(out, fb.ID)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i] < out[j] })
	return out
}

func sameField(a, b Field) bool {
	ja, _ := json.Marshal(a)
	jb, _ := json.Marshal(b)
	return bytes.Equal(ja, jb)
}

// checkType reads one field's type. elem is true inside a list or a map.
func checkType(raw json.RawMessage, path string, elem bool, add func(code, field, format string, a ...any)) (Type, bool) {
	if len(raw) == 0 {
		add(CodeRequired, path, "a field needs a type")
		return Type{}, false
	}
	var ti typeInput
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if err := d.Decode(&ti); err != nil {
		add(CodeType, path, "not a type: %v", err)
		return Type{}, false
	}
	t := ti.Type
	t.Elem, t.Fields = nil, nil
	if name, ok := notBuilt[t.Base]; ok {
		add(CodeNotBuilt, path, "%s are not built yet", name)
		return Type{}, false
	}
	if len(ti.Constraints) > 0 {
		add(CodeNotBuilt, path+".constraints", "CEL constraints are not built yet")
		return Type{}, false
	}
	ok := true
	bad := func(format string, a ...any) { add(CodeType, path, format, a...); ok = false }
	switch t.Base {
	case "string", "int", "bool":
	case "enum":
		if len(t.Values) == 0 {
			bad("an enum needs values")
		}
		seen := map[string]bool{}
		for _, v := range t.Values {
			if !enumValue.MatchString(v) || seen[v] {
				bad("the enum value %q is not a lower-case identifier (inner hyphens allowed) or is repeated", v)
			}
			seen[v] = true
		}
	case "quantity":
		if t.Unit != "bytes" && t.Unit != "duration" {
			bad("a quantity's unit is bytes or duration, got %q", t.Unit)
		}
	case "ref":
		if !fieldName.MatchString(t.Ref) && !ValidName(t.Ref) {
			bad("a reference names the kind it refers to, got %q", t.Ref)
		}
	case "record":
		if !elem {
			add(CodeNotBuilt, path, "a record outside a list is not built yet")
			return Type{}, false
		}
		subs, sok := checkRecord(ti.Fields, path, add)
		if !sok {
			return Type{}, false
		}
		t.Fields = subs
	case "list", "map":
		if elem {
			add(CodeNotBuilt, path, "a %s inside a list, a map or a record is not built yet", t.Base)
			return Type{}, false
		}
		if ti.Elem == nil {
			bad("a %s needs an elem type", t.Base)
			break
		}
		eraw, _ := json.Marshal(ti.Elem)
		e, eok := checkType(eraw, path+".elem", true, add)
		if !eok {
			return Type{}, false
		}
		if e.Base == "record" && t.Base == "map" {
			add(CodeNotBuilt, path+".elem", "a record inside a map is not built yet")
			return Type{}, false
		}
		t.Elem = &e
	default:
		bad("%q is not a type (string, int, bool, enum, quantity, ref, list, map, record)", t.Base)
	}
	if t.Unit != "" && t.Base != "quantity" {
		bad("only a quantity has a unit")
	}
	if len(t.Values) > 0 && t.Base != "enum" {
		bad("only an enum has values")
	}
	if (t.Min != nil || t.Max != nil) && t.Base != "int" && t.Base != "quantity" {
		bad("only an int or a quantity has a min or a max")
	}
	if t.Min != nil && t.Max != nil && *t.Min > *t.Max {
		bad("min %d is above max %d", *t.Min, *t.Max)
	}
	if t.MaxLen != 0 && (t.Base != "string" || t.MaxLen < 0) {
		bad("only a string has a max_len, and it is positive")
	}
	if t.Ref != "" && t.Base != "ref" {
		bad("only a reference names a kind")
	}
	return t, ok
}

func sortedKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func ptr[T any](v T) *T  { return &v }
func i64(n int64) *int64 { return &n }

var (
	diagCode    = regexp.MustCompile(`^[A-Z][0-9]{4}$`)
	placeholder = regexp.MustCompile(`\{([a-z][a-z0-9_]*)\}`)
)

// checkDiagnoses checks a release kind's declarations: unique codes, typed facts, and
// placeholders that name declared facts.
func checkDiagnoses(ds []DiagnosisDecl, add func(code, field, format string, a ...any)) {
	codes := map[string]bool{}
	for i, d := range ds {
		path := fmt.Sprintf("diagnoses[%d]", i)
		if !diagCode.MatchString(d.Code) || codes[d.Code] {
			add(CodeType, path+".code", "%q is not a code such as R0101, or is declared twice", d.Code)
		}
		codes[d.Code] = true
		if d.Title == "" || d.Message == "" {
			add(CodeRequired, path, "a diagnosis needs a title and a message")
		}
		facts := map[string]bool{}
		for j, f := range d.Facts {
			fp := fmt.Sprintf("%s.facts[%d]", path, j)
			if !fieldName.MatchString(f.Name) || facts[f.Name] {
				add(CodeType, fp, "%q is not a fact name, or is named twice", f.Name)
			}
			facts[f.Name] = true
			switch {
			case f.Type.Base == "int" || f.Type.Base == "string":
			case f.Type.Base == "quantity" && (f.Type.Unit == "bytes" || f.Type.Unit == "duration"):
			case f.Type.Base == "list" && f.Type.Elem != nil && f.Type.Elem.Base == "string":
			default:
				add(CodeType, fp+".type", "a fact is an int, a quantity, a string or a list of strings")
			}
		}
		first, _, _ := strings.Cut(d.Message, "\n")
		for _, text := range []string{d.Message, d.Help} {
			for _, m := range placeholder.FindAllStringSubmatch(text, -1) {
				if !facts[m[1]] {
					add(CodeType, path, "{%s} names no declared fact", m[1])
				}
			}
		}
		for _, m := range placeholder.FindAllStringSubmatch(first, -1) {
			for _, f := range d.Facts {
				if f.Name == m[1] && !f.Required {
					add(CodeType, path+".message", "the first line names {%s}, which is optional; it names required facts only", m[1])
				}
			}
		}
	}
}

// CheckFacts checks a diagnosis's stored facts against its declaration: every required fact
// present, none undeclared, each parsing as its type. It returns one line per problem.
func CheckFacts(d DiagnosisDecl, facts map[string]string) []string {
	var out []string
	declared := map[string]FactDecl{}
	for _, f := range d.Facts {
		declared[f.Name] = f
		if _, ok := facts[f.Name]; !ok && f.Required {
			out = append(out, fmt.Sprintf("%s needs the fact %q", d.Code, f.Name))
		}
	}
	for _, k := range sortedKeys(facts) {
		f, ok := declared[k]
		if !ok {
			out = append(out, fmt.Sprintf("%s declares no fact %q", d.Code, k))
			continue
		}
		v := facts[k]
		var bad bool
		switch f.Type.Base {
		case "int":
			_, err := strconv.ParseInt(v, 10, 64)
			bad = err != nil
		case "quantity":
			if _, err := strconv.ParseInt(v, 10, 64); err != nil {
				_, err = quantity(f.Type.Unit, v)
				bad = err != nil
			}
		case "list":
			var xs []string
			bad = json.Unmarshal([]byte(v), &xs) != nil
		}
		if bad {
			out = append(out, fmt.Sprintf("%s's fact %s is %q, not %s", d.Code, k, v, describe(f.Type)))
		}
	}
	return out
}

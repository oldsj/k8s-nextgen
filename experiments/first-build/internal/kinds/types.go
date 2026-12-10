// Package kinds is the type system: values, field identities, the kind that describes kinds as
// compiled code, the seed and the release's list of reads. It imports no SQL.
package kinds

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"

	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// FieldID is a field's identity, never reused within its kind (assumed choice 2). Columns and
// log entries use it, so a rename changes no column. kinds.CheckKind assigns it.
type FieldID uint32

// Value is one field's value as stored and replicated.
//
// Assumed choice 4 lives here: a list or a map is one Value, replaced whole. There is no
// element-change form.
type Value struct {
	Absent bool
	Int    *int64          // int, bool (0/1), quantity in its base unit (bytes, milliseconds)
	Str    *string         // string, enum, single reference (the target's name)
	JSON   json.RawMessage // list or map, canonical JSON
	// trap marks a field left out of a controller's view because its declaration does not
	// list it (plans/controllers.md, slice 2). The value reads as absent. A reader that asks
	// for it calls Touch, which reports the read. It is never encoded.
	trap *Trap
}

// Trap stands in for a field a reader did not declare. Hit is called with the kind and the
// field each time the field is read.
type Trap struct {
	Kind, Field string
	Hit         func(kind, field string)
}

// Undeclared is the value a controller's view gives for a field outside its declaration.
func Undeclared(t *Trap) Value { return Value{Absent: true, trap: t} }

// Touch reports a read of v, and says whether v is a field outside the reader's declaration.
func (v Value) Touch() bool {
	if v.trap == nil {
		return false
	}
	if v.trap.Hit != nil {
		v.trap.Hit(v.trap.Kind, v.trap.Field)
	}
	return true
}

// Trapped says whether v stands in for an undeclared field, without reporting a read.
func (v Value) Trapped() bool { return v.trap != nil }

func IntValue(i int64) Value   { return Value{Int: &i} }
func StrValue(s string) Value  { return Value{Str: &s} }
func AbsentValue() Value       { return Value{Absent: true} }
func JSONValue(b []byte) Value { return Value{JSON: json.RawMessage(b)} }

// MarshalJSON writes the tagged form: {"i":8080}, {"s":"api"}, {"j":[...]} or {"a":true}.
// The applier needs no kind to decode it, and integers never pass through floats.
func (v Value) MarshalJSON() ([]byte, error) {
	switch {
	case v.Int != nil:
		return fmt.Appendf(nil, `{"i":%d}`, *v.Int), nil
	case v.Str != nil:
		s, err := json.Marshal(*v.Str)
		return append(append([]byte(`{"s":`), s...), '}'), err
	case v.JSON != nil:
		var b bytes.Buffer
		if err := json.Compact(&b, v.JSON); err != nil {
			return nil, err
		}
		return append(append([]byte(`{"j":`), b.Bytes()...), '}'), nil
	}
	return []byte(`{"a":true}`), nil
}

func (v *Value) UnmarshalJSON(b []byte) error {
	var t struct {
		I *int64          `json:"i"`
		S *string         `json:"s"`
		J json.RawMessage `json:"j"`
		A bool            `json:"a"`
	}
	if err := json.Unmarshal(b, &t); err != nil {
		return err
	}
	n := 0
	for _, set := range []bool{t.I != nil, t.S != nil, t.J != nil, t.A} {
		if set {
			n++
		}
	}
	if n != 1 {
		return errors.New("a value has exactly one of i, s, j or a")
	}
	*v = Value{Absent: t.A, Int: t.I, Str: t.S, JSON: t.J}
	return nil
}

// Equal compares two values as stored. JSON values are canonical, so bytes compare.
func Equal(a, b Value) bool {
	switch {
	case a.Absent || b.Absent:
		return a.Absent == b.Absent
	case a.Int != nil || b.Int != nil:
		return a.Int != nil && b.Int != nil && *a.Int == *b.Int
	case a.Str != nil || b.Str != nil:
		return a.Str != nil && b.Str != nil && *a.Str == *b.Str
	}
	return bytes.Equal(a.JSON, b.JSON)
}

// Type is one field's type. Tagged unions, labels and secrets are named by the kind that
// describes kinds and refused with P0505 until they are built. Records are built inside a list.
type Type struct {
	Base   string     `json:"base"`             // "string" | "int" | "bool" | "enum" | "quantity" | "ref" | "list" | "map" | "record"
	Unit   string     `json:"unit,omitempty"`   // quantity: "bytes" | "duration" (milliseconds)
	Values []string   `json:"values,omitempty"` // enum
	Min    *int64     `json:"min,omitempty"`    // int, quantity
	Max    *int64     `json:"max,omitempty"`
	MaxLen int        `json:"max_len,omitempty"` // string
	Ref    string     `json:"ref,omitempty"`     // ref: the target kind's name, in the same tenant tree
	Elem   *Type      `json:"elem,omitempty"`    // list and map elements: a scalar or a ref, or a record in a list; maps are keyed by name
	Fields []SubField `json:"fields,omitempty"`  // record: its sub-fields (record.go)
}

type Field struct {
	ID       FieldID `json:"id"`
	Name     string  `json:"name"`
	Type     Type    `json:"type"`
	Required bool    `json:"required,omitempty"`
	Default  *Value  `json:"default,omitempty"`
	Effect   string  `json:"effect"`            // "live" | "restart" | "replace"
	Indexed  bool    `json:"indexed,omitempty"` // at most one per kind
}

type Class string

const (
	Declared Class = "declared"
	Decision Class = "decision"
)

// KindRev is one revision of one kind. The identity of the first revision of its extends
// chain names its tables.
type KindRev struct {
	ID     ident.ID `json:"id"`
	Kind   ident.ID `json:"kind"` // the kind object
	Name   string   `json:"name"`
	Tenant ident.ID `json:"tenant"`
	N      int      `json:"n"` // 1, 2, ... in the order the kind's revisions were made
	// Extends is the revision this one extends (plans/stage3.md, decision 2), or zero. An
	// extending revision has no tables of its own: it adds columns, with the new fields'
	// defaults, to its predecessor's tables, and creates or drops their index. A release
	// writes one only in a finalize entry. Older binaries halt on it (strict decoding).
	Extends   ident.ID `json:"extends,omitzero"`
	Class     Class    `json:"class"`
	Converges string   `json:"converges"` // "commit" | "controller": when an object's outcome is converged
	Fields    []Field  `json:"fields"`
	NextField FieldID  `json:"next_field"`
	// Copies names the facts a decision kind copies from the declared object it is about, as
	// "kind.field" (ADR 0003). Empty for declared kinds.
	Copies []string `json:"copies,omitempty"`
	// Diagnoses are the failures this kind's controllers can report about its objects (ADR
	// 0017). Only the release's kinds declare any until tenant controllers exist.
	Diagnoses []DiagnosisDecl `json:"diagnoses,omitempty"`
	// Migration is the steps that made this revision from the one before it, as authored
	// (plans/stage3.md, decisions 14 and 15): field 7 of the kind that describes kinds. A
	// revision that no steps made has none.
	Migration []MigrationStep `json:"migration,omitempty"`
}

// DiagnosisDecl declares one diagnosis: a stable code, typed facts, and the message and help
// rendered from them when the diagnosis is read. {fact} in Message and Help is a placeholder.
// Message's first line names stored facts only; a later line whose placeholder names a fact
// the diagnosis lacks is left out when rendered.
type DiagnosisDecl struct {
	Code    string     `json:"code"` // "R0105"
	Title   string     `json:"title"`
	Facts   []FactDecl `json:"facts"`
	Message string     `json:"message"`
	Help    string     `json:"help"`
}

// FactDecl is one typed fact of a diagnosis. A diagnosis row stores every fact as text: an
// integer, a quantity in its base unit, a string, or a JSON list of strings.
type FactDecl struct {
	Name     string `json:"name"`
	Type     Type   `json:"type"`
	Required bool   `json:"required,omitempty"`
}

// Diagnosis returns the declaration of code.
func (kr KindRev) Diagnosis(code string) (DiagnosisDecl, bool) {
	for _, d := range kr.Diagnoses {
		if d.Code == code {
			return d, true
		}
	}
	return DiagnosisDecl{}, false
}

// Field returns the field with identity id.
func (kr KindRev) Field(id FieldID) (Field, bool) {
	for _, f := range kr.Fields {
		if f.ID == id {
			return f, true
		}
	}
	return Field{}, false
}

// FieldByName returns the field named name.
func (kr KindRev) FieldByName(name string) (Field, bool) {
	for _, f := range kr.Fields {
		if f.Name == name {
			return f, true
		}
	}
	return Field{}, false
}

// Rejection is one reason a change is refused. Object is the object's name; Field is a path
// inside it, such as "image" or "fields[2].type".
type Rejection struct {
	Code    string `json:"code"`
	Object  string `json:"object"`
	Field   string `json:"field,omitempty"`
	Message string `json:"message"`
	// A refusal that a kind declares as a diagnosis (an R code) carries its facts and its fix.
	Facts map[string]string `json:"facts,omitempty"`
	Help  string            `json:"help,omitempty"`
}

// String prints as "error[P0101] broken.image: the field "image" is required", with a help
// line when the refusal has one.
func (r Rejection) String() string {
	at := r.Object
	if r.Field != "" {
		if at != "" {
			at += "."
		}
		at += r.Field
	}
	out := fmt.Sprintf("error[%s] %s: %s", r.Code, at, r.Message)
	if at == "" {
		out = fmt.Sprintf("error[%s] %s", r.Code, r.Message)
	}
	if r.Help != "" {
		out += "\n  help: " + r.Help
	}
	return out
}

// Canonical re-encodes JSON with sorted keys and no spaces, keeping numbers exact.
func Canonical(raw []byte) ([]byte, error) {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var x any
	if err := d.Decode(&x); err != nil {
		return nil, err
	}
	return json.Marshal(x)
}

// Display renders a stored value in its authored form: null when absent, true or false for a
// bool, the number, the string, or the JSON.
func Display(f Field, v Value) json.RawMessage {
	switch {
	case v.Absent:
		return json.RawMessage("null")
	case v.Int != nil && f.Type.Base == "bool":
		if *v.Int != 0 {
			return json.RawMessage("true")
		}
		return json.RawMessage("false")
	case v.Int != nil:
		return json.RawMessage(strconv.FormatInt(*v.Int, 10))
	case v.Str != nil:
		b, _ := json.Marshal(*v.Str)
		return b
	case v.JSON != nil:
		return RecordsByName(f.Type, v).JSON
	}
	return json.RawMessage("null")
}

package nodeproto

import (
	"crypto/sha256"
	"encoding"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"reflect"
	"regexp"
	"strings"
)

var (
	snake       = regexp.MustCompile(`^[a-z][a-z0-9]*(_[a-z0-9]+)*$`)
	textMarshal = reflect.TypeFor[encoding.TextMarshaler]()
	rawMessage  = reflect.TypeFor[json.RawMessage]()
)

// Schema is the schema as text: each type reached from Msg, in field order, with each field's
// wire name and type. A type that encodes itself as text (an identity) is a leaf, named by its
// Go type. SchemaHash is over this text.
func Schema() string {
	var b strings.Builder
	seen := map[reflect.Type]bool{}
	var walk func(t reflect.Type)
	walk = func(t reflect.Type) {
		if seen[t] {
			return
		}
		seen[t] = true
		fmt.Fprintf(&b, "%s {\n", t.Name())
		var next []reflect.Type
		for f := range t.Fields() {
			name, _, _ := strings.Cut(f.Tag.Get("json"), ",")
			fmt.Fprintf(&b, "  %s %s\n", name, typeName(f.Type))
			next = append(next, structsIn(f.Type)...)
		}
		b.WriteString("}\n")
		for _, n := range next {
			walk(n)
		}
	}
	walk(reflect.TypeFor[Msg]())
	return b.String()
}

// SchemaHash is "sha256:" and the hex SHA-256 of Schema. The agent sends it in Hello, and the
// control plane refuses another with S0105.
func SchemaHash() string {
	s := sha256.Sum256([]byte(Schema()))
	return "sha256:" + hex.EncodeToString(s[:])
}

func typeName(t reflect.Type) string {
	if t.Implements(textMarshal) {
		return "text(" + t.String() + ")"
	}
	switch t.Kind() {
	case reflect.Pointer:
		return "*" + typeName(t.Elem())
	case reflect.Slice:
		return "[]" + typeName(t.Elem())
	case reflect.Array:
		return fmt.Sprintf("[%d]%s", t.Len(), typeName(t.Elem()))
	case reflect.Map:
		return "map[" + typeName(t.Key()) + "]" + typeName(t.Elem())
	case reflect.Struct:
		return t.Name()
	}
	return t.Kind().String() // the encoding, not the Go name: rev.Gen is uint32
}

func structsIn(t reflect.Type) []reflect.Type {
	if t.Implements(textMarshal) {
		return nil
	}
	switch t.Kind() {
	case reflect.Pointer, reflect.Slice, reflect.Array:
		return structsIn(t.Elem())
	case reflect.Map:
		return structsIn(t.Elem())
	case reflect.Struct:
		return []reflect.Type{t}
	}
	return nil
}

// Check returns the schema's violations of the four rules. Empty is ok.
//  1. Every exported field has a JSON tag in lower snake case.
//  2. No any, interface, json.RawMessage or map[string]any. Maps are keyed by string.
//  3. No omitempty on a scalar that is not a pointer.
//  4. Msg has exactly one pointer field per message, and no two share a type.
func Check() []string {
	var out []string
	bad := func(format string, a ...any) { out = append(out, fmt.Sprintf(format, a...)) }
	seen := map[reflect.Type]bool{}
	var walk func(t reflect.Type)
	walk = func(t reflect.Type) {
		if seen[t] {
			return
		}
		seen[t] = true
		for f := range t.Fields() {
			where := t.Name() + "." + f.Name
			if !f.IsExported() {
				bad("rule 1: %s is unexported; the schema has exported fields only", where)
				continue
			}
			tag, ok := f.Tag.Lookup("json")
			name, opts, _ := strings.Cut(tag, ",")
			if !ok || !snake.MatchString(name) {
				bad("rule 1: %s has JSON name %q, want lower snake case", where, name)
			}
			checkType(where, f.Type, bad)
			if strings.Contains(","+opts+",", ",omitempty,") && isScalar(f.Type) {
				bad("rule 3: %s is a %s with omitempty; false or 0 would read as absent", where, f.Type)
			}
			for _, s := range structsIn(f.Type) {
				walk(s)
			}
		}
	}
	walk(reflect.TypeFor[Msg]())

	types := map[reflect.Type]string{}
	for f := range reflect.TypeFor[Msg]().Fields() {
		if f.Type.Kind() != reflect.Pointer || f.Type.Elem().Kind() != reflect.Struct {
			bad("rule 4: Msg.%s is a %s, want a pointer to a message", f.Name, f.Type)
			continue
		}
		if other, dup := types[f.Type]; dup {
			bad("rule 4: Msg.%s and Msg.%s carry the same message %s", other, f.Name, f.Type.Elem().Name())
		}
		types[f.Type] = f.Name
	}
	return out
}

func checkType(where string, t reflect.Type, bad func(string, ...any)) {
	switch {
	case t == rawMessage:
		bad("rule 2: %s is json.RawMessage; every field is typed", where)
		return
	case t.Implements(textMarshal):
		return
	}
	switch t.Kind() {
	case reflect.Interface:
		bad("rule 2: %s is an interface (%s); every field is typed", where, t)
	case reflect.Pointer, reflect.Slice, reflect.Array:
		checkType(where, t.Elem(), bad)
	case reflect.Map:
		if t.Key().Kind() != reflect.String {
			bad("rule 2: %s is keyed by %s; maps are keyed by string", where, t.Key())
		}
		checkType(where, t.Elem(), bad)
	case reflect.Func, reflect.Chan, reflect.Complex64, reflect.Complex128, reflect.UnsafePointer, reflect.Uintptr:
		bad("rule 2: %s is a %s, which has no place on the wire", where, t)
	}
}

func isScalar(t reflect.Type) bool {
	switch t.Kind() {
	case reflect.Bool, reflect.String, reflect.Float32, reflect.Float64,
		reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		return true
	}
	return false
}

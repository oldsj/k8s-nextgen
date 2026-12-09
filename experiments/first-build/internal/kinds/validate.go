package kinds

import (
	"bytes"
	"encoding/json"
	"fmt"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

var (
	objectName = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`)
	fieldName  = regexp.MustCompile(`^[a-z][a-z0-9_]{0,62}$`)
	// enumValue is a field name that may also hold inner hyphens, as "signed-in" and
	// "built-in" do in the design's words.
	enumValue = regexp.MustCompile(`^[a-z]([a-z0-9_-]{0,61}[a-z0-9_])?$`)
	mapKey    = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_.-]{0,252}$`)
	byteQty   = regexp.MustCompile(`^([0-9]+)(Ki|Mi|Gi|Ti|k|M|G|T)?$`)
)

// ValidName reports whether s can name an object: lower-case letters, digits and hyphens, at
// most 63 characters.
func ValidName(s string) bool { return objectName.MatchString(s) }

// Rejection codes from Validate.
const (
	CodeRequired = "P0101" // a required field is missing
	CodeType     = "P0102" // a value has the wrong type
	CodeUnknown  = "P0103" // the kind has no such field
	CodeRange    = "P0104" // a value is out of its range or too long
	CodeEnum     = "P0105" // a value is not one of the enum's values
	CodeName     = "P0106" // a reference or map key is not a valid name
)

// Validate checks one object's fields against its kind revision and fills defaults. The result
// holds every field of the kind: its value, its default, or absent. Rejections leave Object
// empty for the caller to fill.
func Validate(kr KindRev, fields map[string]json.RawMessage) (map[FieldID]Value, []Rejection) {
	out := make(map[FieldID]Value, len(kr.Fields))
	var rej []Rejection
	for _, f := range kr.Fields {
		raw, ok := fields[f.Name]
		if !ok || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
			switch {
			case f.Required:
				rej = append(rej, Rejection{Code: CodeRequired, Field: f.Name,
					Message: fmt.Sprintf("the field %q is required", f.Name)})
			case f.Default != nil:
				out[f.ID] = *f.Default
			default:
				out[f.ID] = AbsentValue()
			}
			continue
		}
		v, code, msg := convert(f.Type, raw)
		if code != "" {
			rej = append(rej, Rejection{Code: code, Field: f.Name, Message: fmt.Sprintf("the field %q %s", f.Name, msg)})
			continue
		}
		out[f.ID] = v
	}
	var unknown []string
	for k := range fields {
		if _, ok := kr.FieldByName(k); !ok {
			unknown = append(unknown, k)
		}
	}
	sort.Strings(unknown)
	for _, k := range unknown {
		rej = append(rej, Rejection{Code: CodeUnknown, Field: k,
			Message: fmt.Sprintf("the kind %s has no field %q", kr.Name, k)})
	}
	return out, rej
}

// convert turns one authored value into its stored form. On failure it returns a code and the
// end of a sentence that starts with the field's name.
func convert(t Type, raw json.RawMessage) (Value, string, string) {
	switch t.Base {
	case "list":
		var xs []json.RawMessage
		if json.Unmarshal(raw, &xs) != nil {
			return Value{}, CodeType, "must be a list of " + describe(*t.Elem) + ", got " + string(raw)
		}
		out := make([]any, 0, len(xs))
		for i, x := range xs {
			if IsRecordList(t) {
				r, code, msg := record(*t.Elem, x)
				if code != "" {
					return Value{}, code, fmt.Sprintf("[%d]%s", i, msg)
				}
				out = append(out, r)
				continue
			}
			e, code, msg := scalar(*t.Elem, x)
			if code != "" {
				return Value{}, code, fmt.Sprintf("[%d] %s", i, msg)
			}
			out = append(out, e)
		}
		b, _ := json.Marshal(out)
		return JSONValue(b), "", ""
	case "map":
		var m map[string]json.RawMessage
		if json.Unmarshal(raw, &m) != nil || bytes.HasPrefix(bytes.TrimSpace(raw), []byte("null")) {
			return Value{}, CodeType, "must be a map of " + describe(*t.Elem) + " by name, got " + string(raw)
		}
		out := make(map[string]any, len(m))
		for k, x := range m {
			if !mapKey.MatchString(k) {
				return Value{}, CodeName, fmt.Sprintf("has the key %q, which is not a valid name", k)
			}
			e, code, msg := scalar(*t.Elem, x)
			if code != "" {
				return Value{}, code, fmt.Sprintf("[%q] %s", k, msg)
			}
			out[k] = e
		}
		b, _ := json.Marshal(out) // map keys are sorted
		return JSONValue(b), "", ""
	}
	e, code, msg := scalar(t, raw)
	if code != "" {
		return Value{}, code, msg
	}
	switch x := e.(type) {
	case string:
		return StrValue(x), "", ""
	case int64:
		return IntValue(x), "", ""
	case bool:
		if x {
			return IntValue(1), "", ""
		}
		return IntValue(0), "", ""
	}
	panic("unreachable")
}

// scalar checks one scalar and returns it as string, int64 or bool.
func scalar(t Type, raw json.RawMessage) (any, string, string) {
	got := ", got " + string(raw)
	switch t.Base {
	case "string", "enum", "ref":
		var s string
		if json.Unmarshal(raw, &s) != nil {
			return nil, CodeType, "must be " + describe(t) + got
		}
		switch {
		case t.Base == "string" && t.MaxLen > 0 && len(s) > t.MaxLen:
			return nil, CodeRange, fmt.Sprintf("must be at most %d bytes long, got %d", t.MaxLen, len(s))
		case t.Base == "enum" && !contains(t.Values, s):
			return nil, CodeEnum, fmt.Sprintf("must be one of %s, got %q", strings.Join(t.Values, ", "), s)
		case t.Base == "ref" && !ValidName(s):
			return nil, CodeName, fmt.Sprintf("refers to %q, which is not a valid %s name", s, t.Ref)
		}
		return s, "", ""
	case "bool":
		var b bool
		if json.Unmarshal(raw, &b) != nil {
			return nil, CodeType, "must be true or false" + got
		}
		return b, "", ""
	case "int", "quantity":
		n, ok := integer(raw)
		if !ok && t.Base == "quantity" {
			var s string
			if json.Unmarshal(raw, &s) == nil {
				var err error
				n, err = quantity(t.Unit, s)
				if err != nil {
					return nil, CodeType, "must be " + describe(t) + ": " + err.Error()
				}
				ok = true
			}
		}
		if !ok {
			return nil, CodeType, "must be " + describe(t) + got
		}
		if t.Base == "quantity" && n < 0 {
			return nil, CodeRange, "must not be negative" + got
		}
		if (t.Min != nil && n < *t.Min) || (t.Max != nil && n > *t.Max) {
			return nil, CodeRange, "must be " + bounds(t) + got
		}
		return n, "", ""
	}
	return nil, CodeType, "has a type this release cannot check (" + t.Base + ")"
}

// integer reads a JSON integer exactly; a fraction or exponent is not an integer.
func integer(raw json.RawMessage) (int64, bool) {
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	var n json.Number
	if d.Decode(&n) != nil {
		return 0, false
	}
	i, err := strconv.ParseInt(n.String(), 10, 64)
	return i, err == nil
}

// quantity reads "256Mi" or "1G" as bytes, and "10s" or "500ms" as milliseconds.
func quantity(unit, s string) (int64, error) {
	if unit == "duration" {
		d, err := time.ParseDuration(s)
		if err != nil {
			return 0, err
		}
		if d%time.Millisecond != 0 {
			return 0, fmt.Errorf("%q is finer than a millisecond", s)
		}
		return d.Milliseconds(), nil
	}
	m := byteQty.FindStringSubmatch(s)
	if m == nil {
		return 0, fmt.Errorf("%q is not a byte count such as 512Mi or 1G", s)
	}
	n, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil {
		return 0, err
	}
	mult := map[string]int64{"": 1, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12,
		"Ki": 1 << 10, "Mi": 1 << 20, "Gi": 1 << 30, "Ti": 1 << 40}[m[2]]
	if n > math.MaxInt64/mult {
		return 0, fmt.Errorf("%q is too large", s)
	}
	return n * mult, nil
}

func describe(t Type) string {
	switch t.Base {
	case "string":
		return "a string"
	case "int":
		return "an integer"
	case "bool":
		return "true or false"
	case "enum":
		return "one of " + strings.Join(t.Values, ", ")
	case "quantity":
		if t.Unit == "duration" {
			return "a duration such as \"10s\", or milliseconds"
		}
		return "a byte count such as \"256Mi\", or bytes"
	case "ref":
		return "the name of a " + t.Ref
	case "list":
		return "a list of " + describe(*t.Elem)
	case "map":
		return "a map of " + describe(*t.Elem) + " by name"
	case "record":
		return "records {" + recordShape(t) + "}"
	}
	return t.Base
}

func bounds(t Type) string {
	switch {
	case t.Min != nil && t.Max != nil:
		return fmt.Sprintf("between %d and %d", *t.Min, *t.Max)
	case t.Min != nil:
		return fmt.Sprintf("at least %d", *t.Min)
	}
	return fmt.Sprintf("at most %d", *t.Max)
}

func contains(xs []string, x string) bool {
	for _, y := range xs {
		if y == x {
			return true
		}
	}
	return false
}

// ValidateSome checks only the fields given, as an update to an existing object: each is
// converted to its stored form, null makes an optional field absent, and an unknown name is
// refused. Fields not given keep their values, so no default is filled.
func ValidateSome(kr KindRev, fields map[string]json.RawMessage) (map[FieldID]Value, []Rejection) {
	out := map[FieldID]Value{}
	var rej []Rejection
	for _, k := range sortedKeys(fields) {
		f, ok := kr.FieldByName(k)
		if !ok {
			rej = append(rej, Rejection{Code: CodeUnknown, Field: k, Message: fmt.Sprintf("the kind %s has no field %q", kr.Name, k)})
			continue
		}
		raw := fields[k]
		if bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
			if f.Required {
				rej = append(rej, Rejection{Code: CodeRequired, Field: f.Name, Message: fmt.Sprintf("the field %q is required", f.Name)})
				continue
			}
			out[f.ID] = AbsentValue()
			continue
		}
		v, code, msg := convert(f.Type, raw)
		if code != "" {
			rej = append(rej, Rejection{Code: code, Field: f.Name, Message: fmt.Sprintf("the field %q %s", f.Name, msg)})
			continue
		}
		out[f.ID] = v
	}
	return out, rej
}

// Defaulted says which values a field's default filled, for plan to show (principle 6):
// whole is true when the field was not given and its default was used; sub names the
// sub-fields of a list of records that some element left to their defaults.
func Defaulted(f Field, fields map[string]json.RawMessage) (whole bool, sub []string) {
	raw, ok := fields[f.Name]
	if !ok || bytes.Equal(bytes.TrimSpace(raw), []byte("null")) {
		return f.Default != nil, nil
	}
	if f.Type.Base != "list" || f.Type.Elem == nil || f.Type.Elem.Base != "record" {
		return false, nil
	}
	var elems []map[string]json.RawMessage
	if json.Unmarshal(raw, &elems) != nil {
		return false, nil
	}
	for _, sf := range f.Type.Elem.Fields {
		if sf.Default == nil {
			continue
		}
		for _, el := range elems {
			if v, ok := el[sf.Name]; !ok || bytes.Equal(bytes.TrimSpace(v), []byte("null")) {
				sub = append(sub, sf.Name)
				break
			}
		}
	}
	return false, sub
}

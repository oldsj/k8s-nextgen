package main

// common.go: what all three languages share.
//   - the schema, read from schema.json at run time (kinds are data)
//   - the neutral output form: a sorted list of {kind, name, fields}
//   - sizes ("512Mi") turned into a number of bytes

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
)

// Schema is the run-time description of the kinds. These Go types describe
// the *constructs* a kind may use (string, int, size, enum, ref, list, map,
// union); the kinds themselves (Secret, Workload) exist only in schema.json.
type Schema struct {
	Kinds []*Kind `json:"kinds"`
}

type Kind struct {
	Name   string            `json:"name"`
	Fields map[string]*Field `json:"fields"`
}

type Field struct {
	Type     string   `json:"type"`     // string | int | size | enum | ref | list | map | union
	Required bool     `json:"required"` // no default, must be written
	Default  any      `json:"default"`  // used when the field is not written
	Contains string   `json:"contains"` // string: must contain this text
	Min      any      `json:"min"`      // int: number; size: "64Mi"
	Max      any      `json:"max"`      // int: number
	Values   any      `json:"values"`   // enum: list of strings; map: a Field
	Kind     string   `json:"kind"`     // ref: kind of the target
	Key      bool     `json:"key"`      // ref: must name a key of the target
	Items    *Field   `json:"items"`    // list: element type
	Of       []*Field `json:"of"`       // union: alternatives
	enum     []string
	elem     *Field
}

func loadSchema(path string) (*Schema, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var s Schema
	if err := json.Unmarshal(data, &s); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	for _, k := range s.Kinds {
		for _, f := range k.Fields {
			if err := f.fixup(); err != nil {
				return nil, err
			}
		}
	}
	return &s, nil
}

// fixup sorts out "values", which is a list of names for an enum and a nested
// field description for a map.
func (f *Field) fixup() error {
	raw, _ := json.Marshal(f.Values)
	switch f.Type {
	case "enum":
		if err := json.Unmarshal(raw, &f.enum); err != nil {
			return err
		}
	case "map":
		f.elem = &Field{}
		if err := json.Unmarshal(raw, f.elem); err != nil {
			return err
		}
		return f.elem.fixup()
	case "list":
		return f.Items.fixup()
	case "union":
		for _, alt := range f.Of {
			if err := alt.fixup(); err != nil {
				return err
			}
		}
	}
	return nil
}

func (s *Schema) kind(name string) *Kind {
	for _, k := range s.Kinds {
		if k.Name == name {
			return k
		}
	}
	return nil
}

// fieldNames returns a kind's field names in a stable order.
func (k *Kind) fieldNames() []string {
	names := make([]string, 0, len(k.Fields))
	for n := range k.Fields {
		names = append(names, n)
	}
	sort.Strings(names)
	return names
}

// Object is one evaluated object. Fields holds plain JSON-like values:
// string, int64, []any, map[string]any and Ref.
type Object struct {
	Kind   string         `json:"kind"`
	Name   string         `json:"name"`
	Fields map[string]any `json:"fields"`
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

// emit prints the objects sorted by kind then name, so that the three
// languages can be compared with diff.
func emit(w io.Writer, objs []*Object) error {
	sort.Slice(objs, func(i, j int) bool {
		if objs[i].Kind != objs[j].Kind {
			return objs[i].Kind < objs[j].Kind
		}
		return objs[i].Name < objs[j].Name
	})
	if objs == nil {
		objs = []*Object{}
	}
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(objs)
}

var sizeUnits = []struct {
	suffix string
	factor int64
}{
	{"Ki", 1 << 10}, {"Mi", 1 << 20}, {"Gi", 1 << 30}, {"Ti", 1 << 40},
	{"K", 1e3}, {"M", 1e6}, {"G", 1e9}, {"T", 1e12},
}

// parseSize turns "512Mi" into bytes. A size without a unit is rejected:
// the point of the type is that the unit is always written.
func parseSize(s string) (int64, error) {
	for _, u := range sizeUnits {
		if num, ok := strings.CutSuffix(s, u.suffix); ok {
			n, err := strconv.ParseInt(num, 10, 64)
			if err != nil || n < 0 {
				break
			}
			return n * u.factor, nil
		}
	}
	return 0, fmt.Errorf("%q is not a size; write a whole number and a unit, such as 512Mi or 1Gi", s)
}

// formatSize is used in error messages only.
func formatSize(n int64) string {
	for _, i := range []int{3, 2, 1, 0} { // Ti, Gi, Mi, Ki
		if f := sizeUnits[i].factor; n >= f && n%f == 0 {
			return fmt.Sprintf("%d%s", n/f, sizeUnits[i].suffix)
		}
	}
	return fmt.Sprintf("%d bytes", n)
}

package main

// cue.go: the CUE host.
//
// The schema reaches CUE as CUE source text generated in memory from
// schema.json (see cueSchema). That text and the config files are parsed and
// built as one package, entirely in memory: no cue.mod, no file loader, no
// code generation step on disk. CUE then does the type checks, the
// constraints and the conflict detection itself.
//
// Defaults come in two modes, chosen with -cue-defaults:
//   native: the kind's defaults are written as CUE defaults (*2 | int).
//           This is the textbook way and it is where the experiment started.
//           It breaks as soon as a second layer gives the same field its own
//           default: CUE will not choose between two defaults that are both
//           still allowed, and reports the field as incomplete.
//   host:   the kind's fields are optional in CUE and the Go host fills in
//           the kind's defaults after CUE has finished. This is the mode the
//           results use.

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"

	"cuelang.org/go/cue"
	"cuelang.org/go/cue/build"
	"cuelang.org/go/cue/cuecontext"
	"cuelang.org/go/cue/errors"
	"cuelang.org/go/cue/parser"
)

// cueRefMode is set from the -cue-refs flag (lookup, or, hidden, unchecked); see cueType.
var cueRefMode = "lookup"

// cueSchema renders the kinds as CUE definitions.
func cueSchema(s *Schema, nativeDefaults bool) string {
	var b strings.Builder
	b.WriteString("// Generated in memory from schema.json. Not written to disk.\n")
	for _, k := range s.Kinds {
		fmt.Fprintf(&b, "\n#%s: {\n", k.Name)
		for _, name := range k.fieldNames() {
			f := k.Fields[name]
			typ := cueType(f)
			switch {
			case f.Required:
				fmt.Fprintf(&b, "\t%s!: %s\n", name, typ)
			case nativeDefaults && f.Default != nil:
				fmt.Fprintf(&b, "\t%s: *%s | (%s)\n", name, cueDefault(f), typ)
			default:
				fmt.Fprintf(&b, "\t%s?: %s\n", name, typ)
			}
		}
		b.WriteString("}\n")
	}
	b.WriteString("\n// Every object is written as <Kind>: <name>: {fields}.\n")
	for _, k := range s.Kinds {
		fmt.Fprintf(&b, "%s: [string]: #%s\n", k.Name, k.Name)
	}
	b.WriteString("\n// The names that exist, so that a reference can be checked against them.\n")
	for _, k := range s.Kinds {
		// Not "_names: Secret: ...": inside that struct the word Secret would
		// mean the new field itself, not the top-level one.
		switch cueRefMode {
		case "lookup", "hidden":
			fmt.Fprintf(&b, "_set%s: {for name, _ in %s {(name): name}}\n", k.Name, k.Name)
		case "or":
			fmt.Fprintf(&b, "_names%s: [for name, _ in %s {name}]\n", k.Name, k.Name)
		}
	}
	return b.String()
}

func cueType(f *Field) string {
	switch f.Type {
	case "string":
		if f.Contains != "" {
			return "string & =~" + strconv.Quote(regexp.QuoteMeta(f.Contains))
		}
		return "string"
	case "int":
		t := "int"
		if min, ok := f.Min.(float64); ok {
			t += fmt.Sprintf(" & >=%d", int64(min))
		}
		if max, ok := f.Max.(float64); ok {
			t += fmt.Sprintf(" & <=%d", int64(max))
		}
		return t
	case "size":
		// CUE reads 64Mi as a number, so the schema's own text can be used.
		t := "int"
		if min, ok := f.Min.(string); ok {
			t += " & >=" + min
		}
		return t
	case "enum":
		quoted := make([]string, len(f.enum))
		for i, v := range f.enum {
			quoted[i] = strconv.Quote(v)
		}
		return strings.Join(quoted, " | ")
	case "ref":
		key := ""
		if f.Key {
			key = ", key!: string"
		}
		// name must be the name of an object that exists. Three ways to say
		// so were tried (-cue-refs); the write-up has what each one cost.
		name := "string"
		switch cueRefMode {
		case "hidden":
			// The second way tried: the lookup sits in a hidden field beside
			// the reference. Kept because it is silently wrong (see write-up).
			return fmt.Sprintf("{ref: {kind: %q, name!: string%s}, _target: _set%s[ref.name]}", f.Kind, key, f.Kind)
		case "lookup":
			// Look the name up in a struct keyed by the names that exist.
			// A missing key is an error; a present one gives the name back.
			name = fmt.Sprintf("string, name: _set%s[name]", f.Kind)
		case "or":
			// A disjunction of every name that exists.
			name = fmt.Sprintf("or(_names%s)", f.Kind)
		}
		return fmt.Sprintf("{ref: {kind: %q, name!: %s%s}}", f.Kind, name, key)
	case "list":
		return "[..." + cueType(f.Items) + "]"
	case "map":
		return "{[string]: " + cueType(f.elem) + "}"
	case "union":
		alts := make([]string, len(f.Of))
		for i, alt := range f.Of {
			alts[i] = cueType(alt)
		}
		return strings.Join(alts, " | ")
	}
	return "_"
}

func cueDefault(f *Field) string {
	if s, ok := f.Default.(string); ok && f.Type == "size" {
		return s // 512Mi is a CUE number literal
	}
	out, _ := json.Marshal(f.Default)
	return string(out)
}

func evalCUE(s *Schema, files []string, nativeDefaults bool) ([]*Object, error) {
	// One in-memory package made of the generated schema and the config files.
	inst := build.NewContext().NewInstance("", nil)
	sources := map[string]any{"<schema generated from schema.json>": cueSchema(s, nativeDefaults)}
	order := []string{"<schema generated from schema.json>"}
	for _, path := range files {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		sources[path] = data
		order = append(order, path)
	}
	for _, name := range order {
		f, err := parser.ParseFile(name, sources[name], parser.ParseComments)
		if err != nil {
			return nil, err
		}
		if err := inst.AddSyntax(f); err != nil {
			return nil, err
		}
	}

	root := cuecontext.New().BuildInstance(inst)
	if err := root.Err(); err != nil {
		return nil, err
	}
	// Concrete(true): every field must have ended up with one definite value.
	if err := root.Validate(cue.Concrete(true)); err != nil {
		return nil, err
	}

	var objs []*Object
	for _, k := range s.Kinds {
		byName := root.LookupPath(cue.MakePath(cue.Str(k.Name)))
		if !byName.Exists() {
			continue
		}
		raw, err := byName.MarshalJSON()
		if err != nil {
			return nil, err
		}
		// A reference is already written in output form ({"ref": {...}}), so
		// the JSON CUE exports is the output; only whole numbers need care.
		named := map[string]map[string]any{}
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.UseNumber()
		if err := dec.Decode(&named); err != nil {
			return nil, err
		}
		for name, fields := range named {
			if !nativeDefaults {
				// The host applies the kind's defaults (see the file comment).
				for fname, f := range k.Fields {
					if _, written := fields[fname]; !written {
						if d, ok := f.defaultValue(); ok {
							fields[fname] = d
						}
					}
				}
			}
			objs = append(objs, &Object{Kind: k.Name, Name: name, Fields: fields})
		}
	}
	return objs, nil
}

// printCUEError prints every error CUE reported, with positions, the way the
// cue command does.
func printCUEError(err error) {
	cwd, _ := os.Getwd()
	errors.Print(os.Stderr, err, &errors.Config{Cwd: cwd})
}

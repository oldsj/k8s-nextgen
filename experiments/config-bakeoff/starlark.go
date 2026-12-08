package main

// starlark.go: the Starlark host.
//
// Starlark knows nothing about kinds. The host reads schema.json and offers
// the config one function per kind (secret(...), workload(...)), plus
// objects(kind) and override(object, ...) for layering. Each call is checked
// by check.go as it happens, so a rejection carries the Starlark call stack.
//
// A reference is the value a kind function returns: `calls = [ledger]`.
// Starlark itself therefore rejects a reference to a name that was never
// assigned, but it also means an object can only refer to one defined
// earlier in the file.

import (
	"fmt"
	"os"
	"sort"
	"strings"

	"go.starlark.net/starlark"
	"go.starlark.net/syntax"
)

// starObject is an object as the config sees it: fields readable as
// attributes, and .key("name") to refer to one key of it.
type starObject struct {
	obj  *Object
	kind *Kind
}

func (o *starObject) String() string       { return fmt.Sprintf("<%s %q>", o.obj.Kind, o.obj.Name) }
func (o *starObject) Type() string         { return o.obj.Kind }
func (o *starObject) Freeze()              {}
func (o *starObject) Truth() starlark.Bool { return true }
func (o *starObject) Hash() (uint32, error) {
	return starlark.String(o.obj.Kind + "/" + o.obj.Name).Hash()
}
func (o *starObject) AttrNames() []string { return append(o.kind.fieldNames(), "key", "name") }

func (o *starObject) Attr(name string) (starlark.Value, error) {
	switch name {
	case "name":
		return starlark.String(o.obj.Name), nil
	case "key":
		return starlark.NewBuiltin("key", func(_ *starlark.Thread, b *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
			var key string
			if err := starlark.UnpackPositionalArgs("key", args, kwargs, 1, &key); err != nil {
				return nil, err
			}
			return starRef{Ref{o.obj.Kind, o.obj.Name, key}}, nil
		}), nil
	}
	if v, ok := o.obj.Fields[name]; ok {
		return toStarlark(v), nil
	}
	return nil, nil // "no such attribute"; Starlark words the error
}

// starRef is a reference to a key of an object.
type starRef struct{ Ref }

func (r starRef) String() string        { return describe(r.Ref) }
func (r starRef) Type() string          { return "ref" }
func (r starRef) Freeze()               {}
func (r starRef) Truth() starlark.Bool  { return true }
func (r starRef) Hash() (uint32, error) { return starlark.String(r.String()).Hash() }

// fromStarlark turns a Starlark value into the neutral form check.go expects.
func fromStarlark(v starlark.Value) (any, error) {
	switch v := v.(type) {
	case starlark.NoneType:
		return nil, nil
	case starlark.String:
		return string(v), nil
	case starlark.Bool:
		return bool(v), nil
	case starlark.Int:
		n, ok := v.Int64()
		if !ok {
			return nil, fmt.Errorf("integer %s is too large", v)
		}
		return n, nil
	case starlark.Float:
		return float64(v), nil
	case *starObject:
		return Ref{Kind: v.obj.Kind, Name: v.obj.Name}, nil
	case starRef:
		return v.Ref, nil
	case *starlark.List, starlark.Tuple:
		var out []any
		iter := v.(starlark.Iterable).Iterate()
		defer iter.Done()
		var item starlark.Value
		for iter.Next(&item) {
			x, err := fromStarlark(item)
			if err != nil {
				return nil, err
			}
			out = append(out, x)
		}
		if out == nil {
			out = []any{}
		}
		return out, nil
	case *starlark.Dict:
		out := map[string]any{}
		for _, item := range v.Items() {
			key, ok := item[0].(starlark.String)
			if !ok {
				return nil, fmt.Errorf("map key %s is not a string", item[0])
			}
			x, err := fromStarlark(item[1])
			if err != nil {
				return nil, err
			}
			out[string(key)] = x
		}
		return out, nil
	}
	return nil, fmt.Errorf("a %s cannot be used as a field value", v.Type())
}

// toStarlark is the other direction, for reading a field back (w.replicas).
func toStarlark(v any) starlark.Value {
	switch v := v.(type) {
	case string:
		return starlark.String(v)
	case int64:
		return starlark.MakeInt64(v)
	case Ref:
		return starRef{v}
	case []any:
		items := make([]starlark.Value, len(v))
		for i, x := range v {
			items[i] = toStarlark(x)
		}
		return starlark.NewList(items)
	case map[string]any:
		d := starlark.NewDict(len(v))
		keys := make([]string, 0, len(v))
		for k := range v {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			d.SetKey(starlark.String(k), toStarlark(v[k]))
		}
		return d
	}
	return starlark.None
}

func evalStarlark(s *Schema, files []string, maxSteps uint64) ([]*Object, error) {
	var objs []*Object
	defined := map[string]string{} // "Kind/name" -> where it was defined

	// setFields checks the written fields and stores them on the object.
	setFields := func(k *Kind, o *Object, kwargs []starlark.Tuple) error {
		for _, kw := range kwargs {
			field := string(kw[0].(starlark.String))
			v, err := fromStarlark(kw[1])
			if err != nil {
				return &FieldError{k.Name, o.Name, field, "type", err.Error(), ""}
			}
			checked, ferr := k.checkField(o.Name, field, v)
			if ferr != nil {
				return ferr
			}
			o.Fields[field] = checked
		}
		return nil
	}

	predeclared := starlark.StringDict{}

	// One function per kind, named after it: secret(name, ...), workload(name, ...).
	for _, k := range s.Kinds {
		k := k
		fn := strings.ToLower(k.Name)
		predeclared[fn] = starlark.NewBuiltin(fn, func(t *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
			var name string
			if err := starlark.UnpackPositionalArgs(fn, args, nil, 1, &name); err != nil {
				return nil, err
			}
			// Where the object is defined: the outermost frame, which is the
			// line in the file itself and not a helper such as web_service.
			here := t.CallStack()[0].Pos.String()
			if first, dup := defined[k.Name+"/"+name]; dup {
				return nil, &FieldError{k.Name, name, "", "duplicate",
					fmt.Sprintf("already defined at %s", first),
					"keep one definition, or use override() in a later layer"}
			}
			o := &Object{Kind: k.Name, Name: name, Fields: map[string]any{}}
			if err := setFields(k, o, kwargs); err != nil {
				return nil, err
			}
			if err := k.complete(name, o.Fields); err != nil {
				return nil, err
			}
			defined[k.Name+"/"+name] = here
			objs = append(objs, o)
			return &starObject{o, k}, nil
		})
	}

	// objects("Workload") lists what has been defined so far, for layers.
	predeclared["objects"] = starlark.NewBuiltin("objects", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		var kindName string
		if err := starlark.UnpackPositionalArgs("objects", args, kwargs, 1, &kindName); err != nil {
			return nil, err
		}
		k := s.kind(kindName)
		if k == nil {
			return nil, fmt.Errorf("objects: there is no kind %q", kindName)
		}
		var out []starlark.Value
		for _, o := range objs {
			if o.Kind == kindName {
				out = append(out, &starObject{o, k})
			}
		}
		return starlark.NewList(out), nil
	})

	// override(obj, field=value, ...) replaces fields of an existing object.
	// The last writer wins; that is the whole layering mechanism.
	predeclared["override"] = starlark.NewBuiltin("override", func(_ *starlark.Thread, _ *starlark.Builtin, args starlark.Tuple, kwargs []starlark.Tuple) (starlark.Value, error) {
		if len(args) != 1 {
			return nil, fmt.Errorf("override: want exactly one object, then field=value pairs")
		}
		target, ok := args[0].(*starObject)
		if !ok {
			return nil, fmt.Errorf("override: got %s, want an object", args[0].Type())
		}
		return starlark.None, setFields(target.kind, target.obj, kwargs)
	})

	// The language options are the host's choice. Recursion and while loops
	// stay off (the default), so every program terminates. Top-level for/if
	// is switched on so that a layer can loop over objects without wrapping
	// the loop in a function.
	opts := &syntax.FileOptions{TopLevelControl: true}

	thread := &starlark.Thread{Name: "config"} // Load is nil: load() is refused
	if maxSteps > 0 {
		thread.SetMaxExecutionSteps(maxSteps)
	}
	for _, path := range files {
		src, err := os.ReadFile(path)
		if err != nil {
			return nil, err
		}
		if _, err := starlark.ExecFileOptions(opts, thread, path, src, predeclared); err != nil {
			return nil, err
		}
	}
	return objs, nil
}

// printStarlarkError prints the backtrace when Starlark supplies one.
func printStarlarkError(err error) {
	if evalErr, ok := err.(*starlark.EvalError); ok {
		fmt.Fprintln(os.Stderr, evalErr.Backtrace())
		return
	}
	fmt.Fprintln(os.Stderr, err)
}

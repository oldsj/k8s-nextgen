package authoring

import (
	"errors"
	"fmt"
	"net/url"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/dop251/goja"
	jsast "github.com/dop251/goja/ast"
	"github.com/dop251/goja/file"
	"github.com/dop251/goja/parser"
)

// scriptName is the joined script's name. Its source map's paths are relative to its folder.
const scriptName = "source.js"

// Ref is a reference a source file wrote as a handle or with ref().
type Ref struct {
	Kind, Name string
	Declared   bool // a handle a declaring call returned, not ref()
}

// declared is one object as the source file declared it: its fields as written, then each
// override's fields in order, before lowering.
type declared struct {
	kind, name string
	fields     map[string]any
	at         Position
	fieldAt    map[string]Position // the last override() that wrote each field, if one did
}

type engine struct {
	vm       *goja.Runtime
	sc       script
	file     *file.File // the joined script as parsed, with its source map
	refs     map[*goja.Object]Ref
	objs     []*declared
	byID     map[string]*declared
	refusals []Refusal
	lim      Limits
	bytes    int64     // what the file has declared so far, counted as it declares
	started  time.Time // when the run began
	onRun    func(vm *goja.Runtime)
}

// memoryStop is the interrupt the heap watchdog sends: the heap grew by more than the run's
// limit. grown is what it measured.
type memoryStop struct{ grown int64 }

// spend counts n bytes the file declared. Past the result's limit the evaluation is refused
// T0204 at the declaring call, before the value is copied out of the engine: a string doubled
// 31 times is 2 GiB the engine has not built yet, and the tool never builds it.
func (e *engine) spend(n int64) error {
	e.bytes += n
	if e.bytes <= e.lim.Bytes {
		return nil
	}
	r := refuse("T0204", map[string]string{"what": "the bytes it declared", "stage": "run",
		"limit": mib(e.lim.Bytes), "measured": "at least " + mib(e.bytes), "enforced": "the child, as the file declares"}, e.here())
	e.refusals = append(e.refusals, r)
	return errors.New("it declared more bytes than a changeset may hold")
}

// at is the position of the source file's innermost frame: a frame inside the seal, the
// prelude or generated code is skipped. When no frame maps to the person's file, the nearest
// mapped token on the innermost frame's line of the joined script stands in: the engine records
// some instructions, such as `throw null` at the end of a file, at an offset the source map
// does not cover.
func (e *engine) at(stack []goja.StackFrame) Position {
	var unmapped *file.Position
	for _, f := range stack {
		if f.SrcName() != scriptName {
			continue
		}
		p := f.Position()
		if p.Filename == scriptName && unmapped == nil && p.Line > 0 {
			unmapped = &p
		}
		if p.Filename == "" || p.Filename == scriptName || p.Line <= 0 {
			continue
		}
		name, err := url.PathUnescape(p.Filename)
		if err != nil {
			name = p.Filename
		}
		return Position{File: e.sc.typedPath(name), Line: p.Line, Column: p.Column}
	}
	if unmapped != nil {
		return e.nearest(unmapped.Line, unmapped.Column)
	}
	return Position{}
}

// nearest is the position in the person's file of the first mapped offset at or after line
// and column of the joined script (both counted from 1), on the same line, or before it on
// that line when none follows.
func (e *engine) nearest(line, column int) Position {
	if e.file == nil {
		return Position{}
	}
	js := e.sc.js
	start := 0
	for l := 1; l < line; l++ {
		i := strings.IndexByte(js[start:], '\n')
		if i < 0 {
			return Position{}
		}
		start += i + 1
	}
	end := len(js)
	if i := strings.IndexByte(js[start:], '\n'); i >= 0 {
		end = start + i
	}
	o := min(start+column-1, end)
	for p := o; p < end; p++ {
		if at := e.mapped(e.file, p); at.File != "" {
			return at
		}
	}
	for p := o - 1; p >= start; p-- {
		if at := e.mapped(e.file, p); at.File != "" {
			return at
		}
	}
	return Position{}
}

func (e *engine) here() Position { return e.at(e.vm.CaptureCallStack(0, nil)) }

func (e *engine) throw(msg string) { panic(e.vm.NewTypeError(msg)) }

// run evaluates the joined script.
func (e *engine) run(pk []PreludeKind, lim Limits) error {
	vm := e.vm
	// The engine's parser reads a file a "sourceMappingURL" comment names; the map here is
	// inline, which needs no loader, so the loader refuses every file.
	vm.SetParserOptions(parser.WithSourceMapLoader(noFileMaps))
	vm.SetTimeSource(func() time.Time { return time.Unix(0, 0).UTC() })
	vm.SetRandSource(func() float64 { return 0 })
	vm.SetMaxCallStackSize(lim.Depth)
	if _, err := vm.RunScript("<seal>", sealSource); err != nil {
		return fmt.Errorf("seal: %w", err)
	}
	host := vm.NewObject()
	host.Set("refOf", func(c goja.FunctionCall) goja.Value {
		o, ok := c.Argument(0).(*goja.Object)
		if !ok {
			return goja.Null()
		}
		r, ok := e.refs[o]
		if !ok {
			return goja.Null()
		}
		x := vm.NewObject()
		x.Set("kind", r.Kind)
		x.Set("name", r.Name)
		x.Set("declared", r.Declared)
		return x
	})
	host.Set("mark", func(c goja.FunctionCall) goja.Value {
		if o, ok := c.Argument(0).(*goja.Object); ok {
			e.refs[o] = Ref{Kind: c.Argument(1).String(), Name: c.Argument(2).String(), Declared: c.Argument(3).ToBoolean()}
		}
		return goja.Undefined()
	})
	host.Set("declare", func(c goja.FunctionCall) goja.Value {
		// The name is counted before it is built: it may be a string joined from others.
		if s, ok := c.Argument(1).(goja.String); ok {
			if err := e.spend(int64(s.Length())); err != nil {
				e.throw(err.Error())
			}
		}
		kind, name := c.Argument(0).String(), c.Argument(1).String()
		at := e.here()
		if len(e.objs) >= lim.Objects {
			r := refuse("T0204", map[string]string{"what": "the objects it declared", "stage": "run",
				"limit": count(lim.Objects, "objects"), "measured": count(len(e.objs)+1, "objects"), "enforced": "the child, as the file declares"}, at)
			e.refusals = append(e.refusals, r)
			e.throw("more objects than a changeset may hold")
		}
		id := kind + "/" + name
		if first, ok := e.byID[id]; ok {
			r := refuse("T0104", map[string]string{"kind": kind, "name": name, "first": first.at.String()}, at)
			r.Object, r.Kind = name, kind
			e.refusals = append(e.refusals, r)
			e.throw(kind + " " + name + " is declared twice")
		}
		fields, err := e.value(c.Argument(2))
		if err != nil {
			e.throw(err.Error())
		}
		m, _ := fields.(map[string]any)
		d := &declared{kind: kind, name: name, fields: m, at: at, fieldAt: map[string]Position{}}
		e.objs = append(e.objs, d)
		e.byID[id] = d
		return goja.Undefined()
	})
	host.Set("override", func(c goja.FunctionCall) goja.Value {
		d := e.byID[c.Argument(0).String()+"/"+c.Argument(1).String()]
		fields, err := e.value(c.Argument(2))
		if err != nil {
			e.throw(err.Error())
		}
		if m, ok := fields.(map[string]any); ok && d != nil {
			// A field an override writes is reported at the override, which may be in a layer;
			// the object's own position stays the declaring call's, which the row keeps.
			at := e.here()
			for k, v := range m {
				d.fields[k] = v
				d.fieldAt[k] = at
			}
		}
		return goja.Undefined()
	})
	pv, err := vm.RunScript("<prelude>", preludeSource)
	if err != nil {
		return fmt.Errorf("prelude: %w", err)
	}
	install, _ := goja.AssertFunction(pv)
	var ks any
	if err := jsonUnmarshal(preludeKinds(pk), &ks); err != nil {
		return err
	}
	if _, err := install(goja.Undefined(), host, vm.ToValue(ks)); err != nil {
		return fmt.Errorf("prelude: %w", err)
	}

	// The script is parsed first, on its own, so that a parse failure keeps its offset, which
	// the inline source map turns into a position in the person's file.
	ast, err := goja.Parse(scriptName, e.sc.js, parser.WithSourceMapLoader(noFileMaps))
	if err != nil {
		return err
	}
	e.file = ast.File
	// A source file runs once, to its end. An await is refused before anything runs: the code
	// after it would run after the file's own statements, or never, if what it waits for never
	// settles, and nothing would say so. Without await nothing suspends: an async function runs
	// to its end when called, and a promise's callbacks run before the run ends, so the one
	// error left to catch is a rejected promise nobody handled, below.
	if idx, ok := asyncAt(ast); ok {
		at := e.mapped(ast.File, int(idx)-ast.File.Base())
		e.refusals = append(e.refusals, refuse("T0101", map[string]string{"problem": "await; a source file runs once, to its end, and waits for nothing"}, at))
		return nil
	}
	prg, err := goja.CompileAST(ast, false)
	if err != nil {
		return err
	}
	// A promise rejected with no handler at the end of the run is an error, as a throw is.
	unhandled := map[*goja.Promise]bool{}
	var order []*goja.Promise // so the refusal names the first, the same one every run
	vm.SetPromiseRejectionTracker(func(p *goja.Promise, op goja.PromiseRejectionOperation) {
		if op == goja.PromiseRejectionReject {
			unhandled[p] = true
			order = append(order, p)
		} else {
			delete(unhandled, p)
		}
	})
	// The engine checks for an interrupt between instructions of the script, never inside a
	// built-in call: the tool ends the child when the interrupt does not land (child.go).
	e.started = time.Now()
	timer := time.AfterFunc(lim.Time, func() { vm.Interrupt(errTime) })
	defer timer.Stop()
	if e.onRun != nil {
		e.onRun(vm)
	}
	if _, err = vm.RunProgram(prg); err != nil {
		return err
	}
	for _, p := range order {
		if !unhandled[p] {
			continue
		}
		v := p.Result()
		msg := "an error"
		if v != nil {
			msg = v.String()
		}
		e.refusals = append(e.refusals, refuse("T0103", map[string]string{"error": msg + " (in a promise nobody handled)"}, e.stackAt(v)))
		break
	}
	return nil
}

// asyncAt finds the first await, or for await, in the script.
func asyncAt(prg *jsast.Program) (file.Idx, bool) {
	var found file.Idx
	var walk func(v reflect.Value) bool
	walk = func(v reflect.Value) bool {
		switch v.Kind() {
		case reflect.Interface:
			return !v.IsNil() && walk(v.Elem())
		case reflect.Pointer:
			if v.IsNil() {
				return false
			}
			switch n := v.Interface().(type) {
			case *jsast.AwaitExpression:
				found = n.Await
				return true
			case *jsast.ForOfStatement:
				if n.Await {
					found = n.For
					return true
				}
			}
			return walk(v.Elem())
		case reflect.Struct:
			if v.Type().PkgPath() != astPkg {
				return false
			}
			for i := 0; i < v.NumField(); i++ {
				if f := v.Field(i); f.CanInterface() && walk(f) {
					return true
				}
			}
		case reflect.Slice:
			for i := 0; i < v.Len(); i++ {
				if walk(v.Index(i)) {
					return true
				}
			}
		}
		return false
	}
	return found, walk(reflect.ValueOf(prg))
}

var astPkg = reflect.TypeOf(jsast.Program{}).PkgPath()

// stackRE is one frame of an error's stack: name:line:column.
var stackRE = regexp.MustCompile(`([^\s()]+):(\d+):(\d+)`)

// stackAt is the position of the innermost frame in the person's files that an error
// object's stack names, or none.
func (e *engine) stackAt(v goja.Value) Position {
	o, ok := v.(*goja.Object)
	if !ok {
		return Position{}
	}
	st := o.Get("stack")
	if st == nil || goja.IsUndefined(st) {
		return Position{}
	}
	for _, m := range stackRE.FindAllStringSubmatch(st.String(), -1) {
		name, err := url.PathUnescape(m[1])
		if err != nil {
			name = m[1]
		}
		if name == scriptName || strings.HasPrefix(name, "<") {
			continue
		}
		line, _ := strconv.Atoi(m[2])
		col, _ := strconv.Atoi(m[3])
		return Position{File: e.sc.typedPath(name), Line: line, Column: col}
	}
	return Position{}
}

func noFileMaps(string) ([]byte, error) { return nil, errors.New("sealed: no source maps from files") }

// syntaxAt is the position of a parse failure in the person's file.
func (e *engine) syntaxAt(ce *goja.CompilerSyntaxError) Position {
	return e.mapped(ce.File, ce.Offset)
}

// mapped is the position in the person's file of an offset in the joined script, through the
// source map the tool made.
func (e *engine) mapped(f *file.File, offset int) Position {
	if f == nil {
		return Position{}
	}
	p := f.Position(offset)
	if p.Filename == "" || p.Filename == scriptName || p.Line <= 0 {
		return Position{}
	}
	name, err := url.PathUnescape(p.Filename)
	if err != nil {
		name = p.Filename
	}
	return Position{File: e.sc.typedPath(name), Line: p.Line, Column: p.Column}
}

var errTime = errors.New("time limit")

// value turns a value the prelude copied into Go data: nil, string, bool, int64, float64,
// []any, map[string]any or Ref. The prelude's copies hold their own data properties only.
func (e *engine) value(v goja.Value) (any, error) {
	if v == nil || goja.IsUndefined(v) || goja.IsNull(v) {
		return nil, nil
	}
	o, ok := v.(*goja.Object)
	if !ok {
		// A string's length is known without building it: a rope is counted, not copied.
		if s, ok := v.(goja.String); ok {
			if err := e.spend(int64(s.Length())); err != nil {
				return nil, err
			}
		} else if err := e.spend(8); err != nil {
			return nil, err
		}
		switch x := v.Export().(type) {
		case string, bool, int64:
			return x, nil
		case float64:
			return x, nil
		default:
			return nil, fmt.Errorf("a %T cannot be a field value", x)
		}
	}
	if r, ok := e.refs[o]; ok {
		return r, nil
	}
	if o.ClassName() == "Array" {
		n := int(o.Get("length").ToInteger())
		out := make([]any, n)
		for i := range n {
			x, err := e.value(o.Get(strconv.Itoa(i)))
			if err != nil {
				return nil, err
			}
			out[i] = x
		}
		return out, nil
	}
	out := map[string]any{}
	for _, k := range o.Keys() {
		if err := e.spend(int64(len(k))); err != nil {
			return nil, err
		}
		x, err := e.value(o.Get(k))
		if err != nil {
			return nil, err
		}
		out[k] = x
	}
	return out, nil
}

// failure turns the engine's error into a refusal with the position in the source file.
func (e *engine) failure(err error, lim Limits) Refusal {
	var ie *goja.InterruptedError
	var so *goja.StackOverflowError
	var ex *goja.Exception
	var ce *goja.CompilerSyntaxError
	switch {
	case errors.As(err, &ie):
		if m, ok := ie.Value().(memoryStop); ok {
			return refuse("T0202", map[string]string{"stage": "run", "limit": strconv.FormatInt(lim.Heap, 10),
				"measured": "heap grown by " + mib(m.grown) + " (the Go heap's count of allocated objects, garbage not yet collected included; not resident memory)", "enforced": "the engine, on the child's heap watchdog"}, e.at(ie.Stack()))
		}
		return refuse("T0201", map[string]string{"stage": "run", "limit": strconv.FormatInt(lim.Time.Milliseconds(), 10),
			"measured": secs(time.Since(e.started)), "enforced": "the engine"}, e.at(ie.Stack()))
	case errors.As(err, &so):
		return refuse("T0203", map[string]string{"stage": "run", "limit": strconv.Itoa(lim.Depth),
			"measured": "deeper than " + strconv.Itoa(lim.Depth) + " calls", "enforced": "the engine"}, e.at(so.Stack()))
	case errors.As(err, &ex):
		msg := "an error"
		if v := ex.Value(); v != nil {
			msg = v.String()
		}
		return refuse("T0103", map[string]string{"error": msg}, e.at(ex.Stack()))
	case errors.As(err, &ce):
		// The joined script parsed for esbuild and not for the engine: a construct the engine
		// does not run. A dynamic import() is the one a person meets; it is an import refused.
		at := e.syntaxAt(ce)
		if strings.HasPrefix(strings.TrimSpace(lineFrom(at)), "import") {
			return refuse("T0102", map[string]string{"import": "with import()", "why": "an import is a static import of a file by relative path"}, at)
		}
		return refuse("T0101", map[string]string{"problem": "the engine cannot run it: " + strings.TrimSpace(ce.Message)}, at)
	}
	return refuse("T0103", map[string]string{"error": err.Error()}, Position{})
}

// evaluate reads and runs the source file at entry, the path as typed on the command line,
// in this process, with the kinds' names and nothing else about them. It returns what the
// file declared, in the order declared, before lowering, or the refusals that stop it. The
// child process calls it (child.go); onRun is called as the run starts.
func evaluate(entry string, pk []PreludeKind, lim Limits, onRun func(vm *goja.Runtime)) ([]*declared, []Refusal) {
	sc, refusals := bundle(entry, lim)
	if len(refusals) > 0 {
		return nil, refusals
	}
	e := &engine{vm: goja.New(), sc: sc, refs: map[*goja.Object]Ref{}, byID: map[string]*declared{}, lim: lim, onRun: onRun}
	err := e.run(pk, lim)
	if len(e.refusals) > 0 {
		return nil, e.refusals
	}
	if err != nil {
		return nil, []Refusal{e.failure(err, lim)}
	}
	return e.objs, nil
}

// count writes n and a noun with thousands marked: "1,001 objects".
func count(n int, noun string) string {
	s := strconv.Itoa(n)
	for i := len(s) - 3; i > 0; i -= 3 {
		s = s[:i] + "," + s[i:]
	}
	return s + " " + noun
}

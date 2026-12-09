package main

// engine.go: evaluating a configuration written in Go, with yaegi.
//
// The configuration folder (the one holding go.mod, module "cfg") is copied
// into an in-memory file system laid out as a GOPATH, with the kinds package
// generated fresh from schema.json. The interpreter is given no compiled
// packages at all: no i.Use(stdlib.Symbols). Interpreted code can import only
// the source packages in that file system.

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"testing/fstest"
	"time"

	"github.com/traefik/yaegi/interp"
)

const (
	gopath = "gopath"
	module = "cfg"
	prefix = gopath + "/src/" + module + "/"
)

type Limits struct {
	Time   time.Duration
	Memory int64 // bytes of Go heap growth for the whole process
	Stdlib bool  // expose yaegi's stdlib symbols (only for the sealing comparison)
	NoReap bool  // leave goroutines the configuration started running
}

// reap stops every goroutine the configuration left running. yaegi stops
// interpreted code only when a context ends during EvalWithContext, so the
// host evaluates something that blocks forever under a context that is
// already cancelled.
func reap(i *interp.Interpreter) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, _ = i.EvalWithContext(ctx, "select {}")
}

// loadTree copies the configuration folder into the in-memory GOPATH,
// rewriting each call to the kinds package so that it carries its position.
func loadTree(root string, s *Schema) (fstest.MapFS, error) { return readTree(root, s, true) }

// loadTreeRaw is the same tree without positions added, for type checking.
func loadTreeRaw(root string, s *Schema) (fstest.MapFS, error) { return readTree(root, s, false) }

func readTree(root string, s *Schema, positions bool) (fstest.MapFS, error) {
	mfs := fstest.MapFS{}
	err := filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(p, ".go") {
			return nil
		}
		rel, _ := filepath.Rel(root, p)
		rel = filepath.ToSlash(rel)
		if strings.HasPrefix(rel, "kinds/") {
			return nil // the generated package is replaced below
		}
		src, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		out := src
		if positions {
			out, _ = withPositions(rel, src)
		}
		mfs[prefix+rel] = &fstest.MapFile{Data: out}
		return nil
	})
	mfs[prefix+"kinds/kinds.go"] = &fstest.MapFile{Data: []byte(gen(s))}
	return mfs, err
}

// withPositions rewrites kinds.NewX(...) to kinds.NewXAt("file:line:col", ...)
// and x.Override(...) to x.OverrideAt("file:line:col", ...). Text is only
// inserted inside a line, so line numbers in the interpreter's own errors
// stay right; columns after the insertion shift.
func withPositions(name string, src []byte) ([]byte, error) {
	fset := token.NewFileSet()
	f, err := parser.ParseFile(fset, name, src, parser.SkipObjectResolution)
	if err != nil {
		return src, nil // let the interpreter report the syntax error
	}
	alias := ""
	for _, im := range f.Imports {
		if p, _ := strconv.Unquote(im.Path.Value); p == module+"/kinds" {
			alias = "kinds"
			if im.Name != nil {
				alias = im.Name.Name
			}
		}
	}
	type edit struct {
		off  int
		text string
	}
	var edits []edit
	ast.Inspect(f, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok {
			return true
		}
		sel, ok := call.Fun.(*ast.SelectorExpr)
		if !ok {
			return true
		}
		id, isIdent := sel.X.(*ast.Ident)
		isNew := isIdent && alias != "" && id.Name == alias && strings.HasPrefix(sel.Sel.Name, "New")
		if !isNew && sel.Sel.Name != "Override" {
			return true
		}
		pos := fset.Position(call.Pos())
		at := fmt.Sprintf("%q, ", fmt.Sprintf("%s:%d:%d", name, pos.Line, pos.Column))
		edits = append(edits,
			edit{fset.Position(sel.Sel.End()).Offset, "At"},
			edit{fset.Position(call.Lparen).Offset + 1, at})
		return true
	})
	sort.SliceStable(edits, func(i, j int) bool { return edits[i].off < edits[j].off })
	out := make([]byte, 0, len(src)+len(edits)*32)
	last := 0
	for _, e := range edits {
		out = append(out, src[last:e.off]...)
		out = append(out, e.text...)
		last = e.off
	}
	out = append(out, src[last:]...)
	return out, nil
}

type BudgetError struct{ Msg string }

func (e *BudgetError) Error() string { return e.Msg }

// evaluate runs the package at importPath (e.g. cfg/plain/prod) and returns
// the recorded log as JSON.
func evaluate(mfs fstest.MapFS, importPath string, lim Limits) (string, error) {
	opts := interp.Options{
		GoPath:               gopath,
		SourcecodeFilesystem: mfs,
		Env:                  []string{}, // os.Getenv would see nothing even if "os" were exposed
		Args:                 []string{"config"},
		Stdout:               os.Stderr,
		Stderr:               os.Stderr,
	}
	i := interp.New(opts)
	if lim.Stdlib {
		if err := useStdlib(i); err != nil {
			return "", err
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), lim.Time)
	defer cancel()

	// The memory watchdog: yaegi has no memory accounting, so read the
	// process heap and cancel the context past the limit. A single native
	// call (make of a huge slice) cannot be interrupted; past four times the
	// limit, or two seconds after cancelling, end the process.
	var memErr error
	stopWatch := make(chan struct{})
	defer close(stopWatch)
	base := heapBytes()
	go func() {
		t := time.NewTicker(time.Millisecond)
		defer t.Stop()
		var cancelledAt time.Time
		for {
			select {
			case <-stopWatch:
				return
			case <-t.C:
			}
			grew := heapBytes() - base
			if grew > lim.Memory && memErr == nil {
				memErr = &BudgetError{fmt.Sprintf("evaluation stopped: it used more than the limit of %d MiB of memory", lim.Memory>>20)}
				cancelledAt = time.Now()
				cancel()
			}
			if grew > 4*lim.Memory || (!cancelledAt.IsZero() && time.Since(cancelledAt) > 2*time.Second) {
				fmt.Fprintf(os.Stderr, "budget: memory grew by %d MiB and the evaluation did not stop; ending the process\n", grew>>20)
				os.Exit(3)
			}
		}
	}()

	_, err := i.EvalWithContext(ctx, fmt.Sprintf("import _ %q", importPath))
	if memErr != nil {
		return "", memErr
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return "", &BudgetError{fmt.Sprintf("evaluation stopped: it ran for longer than the limit of %s", lim.Time)}
	}
	if err != nil {
		return "", errors.New(clean(err.Error()))
	}
	if _, err := i.EvalWithContext(ctx, "import kinds_ \""+module+"/kinds\""); err != nil {
		return "", errors.New(clean(err.Error()))
	}
	v, err := i.EvalWithContext(ctx, "kinds_.Log()")
	if err != nil {
		return "", errors.New(clean(err.Error()))
	}
	data, err := json.Marshal(v.Interface())
	if !lim.NoReap {
		reap(i)
	}
	return string(data), err
}

// clean removes the in-memory GOPATH prefix from interpreter messages.
func clean(s string) string { return strings.ReplaceAll(s, prefix, "") }

// importPathOf turns a folder under the configuration root into an import path.
func importPathOf(root, dir string) (string, error) {
	rel, err := filepath.Rel(root, dir)
	if err != nil || strings.HasPrefix(rel, "..") {
		return "", fmt.Errorf("%s is not inside %s", dir, root)
	}
	return path.Join(module, filepath.ToSlash(rel)), nil
}

func heapBytes() int64 {
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	return int64(m.HeapAlloc)
}

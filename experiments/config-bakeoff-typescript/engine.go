package main

// engine.go: from a .ts file to the log of what it declared.
//
//	bundle()   esbuild (a Go library) strips the types and joins the entry
//	           file and the files it imports into one script. No Node, no tsc.
//	evaluate() goja (a JavaScript engine written in Go) runs that script in a
//	           sealed runtime, under a budget.
//
// Neither step type-checks anything: esbuild deletes type annotations without
// reading them. Type checking is a separate, optional step (see the write-up).

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime/metrics"
	"strings"
	"sync/atomic"
	"time"

	"github.com/dop251/goja"
	"github.com/dop251/goja/parser"
	"github.com/evanw/esbuild/pkg/api"
)

// Limits is the budget for one evaluation.
type Limits struct {
	Timeout  time.Duration // wall time for the script; enforced with goja's Interrupt
	MaxStack int           // call depth; enforced natively by goja
	MaxHeap  uint64        // bytes the process heap may grow by; enforced by a watchdog, see evaluate
}

// ---------------------------------------------------------------- bundle

// bundle turns the entry file and everything it imports into one script.
// An import may only name another file under root, by relative path: there
// are no packages and no host modules ("fs", "node:os", ...) to import.
func bundle(entry, root string) (js string, problems []string) {
	seal := api.Plugin{
		Name: "sealed-imports",
		Setup: func(b api.PluginBuild) {
			b.OnResolve(api.OnResolveOptions{Filter: `.*`}, func(a api.OnResolveArgs) (api.OnResolveResult, error) {
				if a.Kind == api.ResolveEntryPoint {
					return api.OnResolveResult{}, nil
				}
				if !strings.HasPrefix(a.Path, "./") && !strings.HasPrefix(a.Path, "../") {
					return api.OnResolveResult{}, fmt.Errorf("%q cannot be imported: a configuration may only import its own files, by relative path. There are no packages and no host modules.", a.Path)
				}
				target := filepath.Join(a.ResolveDir, a.Path)
				if rel, err := filepath.Rel(root, target); err != nil || strings.HasPrefix(rel, "..") {
					return api.OnResolveResult{}, fmt.Errorf("%q is outside the configuration folder %s", a.Path, root)
				}
				return api.OnResolveResult{}, nil // inside root: let esbuild find the file
			})
		},
	}
	result := api.Build(api.BuildOptions{
		EntryPoints:    []string{entry},
		AbsWorkingDir:  root,
		Outfile:        filepath.Join(root, "config.js"), // never written; it anchors the paths in the source map
		Write:          false,
		Bundle:         true,
		Format:         api.FormatIIFE,
		Platform:       api.PlatformNeutral, // not "node", not "browser": no built-in modules
		Target:         api.ES2020,
		Sourcemap:      api.SourceMapInline, // so errors point at the .ts line, not at the bundle
		SourcesContent: api.SourcesContentExclude,
		TsconfigRaw:    `{}`, // do not let a tsconfig.json on disk change the output
		LogLevel:       api.LogLevelSilent,
		Plugins:        []api.Plugin{seal},
	})
	format := func(kind api.MessageKind, msgs []api.Message) {
		problems = append(problems, api.FormatMessages(msgs, api.FormatMessagesOptions{Kind: kind})...)
	}
	// Warnings are treated as errors: esbuild warns about things that are
	// always mistakes in configuration, such as the same key twice in one
	// object literal.
	format(api.ErrorMessage, result.Errors)
	format(api.WarningMessage, result.Warnings)
	if len(problems) > 0 || len(result.OutputFiles) == 0 {
		return "", problems
	}
	return string(result.OutputFiles[0].Contents), nil
}

// ---------------------------------------------------------------- seal

// sealSource runs first in every runtime. goja starts with no file, network,
// process, timer, console or module API at all (those live in a separate
// package this program does not import), so the list of what has to be taken
// away is short: the clock, randomness, and code built from strings.
const sealSource = `(function () {
  "use strict";
  function sealed(what, why) {
    return function () { throw new Error(what + " is not available: " + why); };
  }
  var same = "a configuration must evaluate to the same result every time";
  var DateStub = sealed("Date", same + ", so it has no clock");
  DateStub.now = sealed("Date.now()", same + ", so it has no clock");
  DateStub.parse = DateStub.UTC = DateStub;
  Object.defineProperty(globalThis, "Date", { value: DateStub, writable: false, configurable: false });
  Object.defineProperty(Math, "random", { value: sealed("Math.random()", same + ", so it has no randomness"), writable: false, configurable: false });

  // Code built from strings would slip past any check made on the source text.
  var noEval = sealed("eval / new Function", "configuration cannot build code from strings");
  var functionKinds = [function () {}, function* () {}, async function () {}];
  functionKinds.forEach(function (f) {
    Object.defineProperty(Object.getPrototypeOf(f), "constructor", { value: noEval, writable: false, configurable: false });
  });
  Object.defineProperty(globalThis, "eval", { value: noEval, writable: false, configurable: false });
  Object.defineProperty(globalThis, "Function", { value: noEval, writable: false, configurable: false });

  // Things whose behaviour depends on the garbage collector, if present.
  ["WeakRef", "FinalizationRegistry"].forEach(function (name) {
    if (name in globalThis) Object.defineProperty(globalThis, name, { value: sealed(name, same), writable: false, configurable: false });
  });
})();
`

// ---------------------------------------------------------------- evaluate

// BudgetError says which limit stopped the evaluation.
type BudgetError struct {
	Limit string // time | memory
	Msg   string
}

func (e *BudgetError) Error() string { return e.Msg }

// evaluate runs the bundle and returns the log the prelude recorded, as JSON.
func evaluate(s *Schema, js string, lim Limits) (string, error) { return run(s, js, lim, false) }

// evaluateRaw runs a script and returns the string it left in globalThis.__names.
// It exists for "tsconf globals".
func evaluateRaw(s *Schema, js string, lim Limits) (string, error) { return run(s, js, lim, true) }

func run(s *Schema, js string, lim Limits, raw bool) (string, error) {
	vm := goja.New()

	// goja's parser will read a file named in a "//# sourceMappingURL=" comment.
	// Inline maps (what esbuild gave us) are decoded without this loader, so
	// the loader can refuse everything.
	vm.SetParserOptions(parser.WithSourceMapLoader(func(path string) ([]byte, error) {
		return nil, errors.New("sealed: no source maps from files")
	}))
	// Belt and braces: Date and Math.random are replaced below, and if anything
	// inside the engine still asks, the answers are constants.
	vm.SetTimeSource(func() time.Time { return time.Unix(0, 0).UTC() })
	vm.SetRandSource(func() float64 { return 0 })
	vm.SetMaxCallStackSize(lim.MaxStack)

	if _, err := vm.RunScript("<seal>", sealSource); err != nil {
		return "", fmt.Errorf("seal: %w", err)
	}

	// at() tells the prelude where in the .ts source the current declaration
	// is: the first stack frame that is not the prelude itself. goja maps the
	// position back through esbuild's source map.
	at := func(goja.FunctionCall) goja.Value {
		for _, frame := range vm.CaptureCallStack(8, nil) {
			if pos := frame.Position(); pos.Filename != "" && pos.Filename != "<prelude>" {
				return vm.ToValue(fmt.Sprintf("%s:%d:%d", pos.Filename, pos.Line, pos.Column))
			}
		}
		return vm.ToValue("")
	}
	preludeFn, err := vm.RunScript("<prelude>", prelude(s))
	if err != nil {
		return "", fmt.Errorf("prelude: %w", err)
	}
	install, _ := goja.AssertFunction(preludeFn)
	resultFn, err := install(goja.Undefined(), vm.ToValue(at))
	if err != nil {
		return "", fmt.Errorf("prelude: %w", err)
	}
	result, _ := goja.AssertFunction(resultFn)

	// The budget. goja can be interrupted from another goroutine, and it
	// checks for the interrupt between instructions of the script.
	//
	//   time:   a timer calls Interrupt.
	//   memory: goja has no memory accounting, so a watchdog reads the Go
	//           heap size of the whole process every millisecond and calls
	//           Interrupt when it has grown past the limit.
	//
	// Neither can stop a single built-in call that is already running (for
	// example "x".repeat(2**30)): the interrupt is only seen when that call
	// returns. As a last resort the watchdog ends the process if the
	// interrupt has not landed after a grace period or the heap is at four
	// times the limit. A command-line tool can do that; a server evaluating
	// in its own process cannot.
	var stopped atomic.Pointer[BudgetError]
	done := make(chan struct{})
	interrupt := func(e *BudgetError) {
		if stopped.CompareAndSwap(nil, e) {
			vm.Interrupt(e)
			go func() {
				select {
				case <-done:
				case <-time.After(2 * time.Second):
					fmt.Fprintln(os.Stderr, "budget: "+e.Msg+"; the engine did not stop within 2s of being interrupted, ending the process")
					os.Exit(3)
				}
			}()
		}
	}
	timer := time.AfterFunc(lim.Timeout, func() {
		interrupt(&BudgetError{"time", fmt.Sprintf("evaluation stopped: it ran for longer than the limit of %s", lim.Timeout)})
	})
	base := heapBytes()
	go func() {
		tick := time.NewTicker(time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-done:
				return
			case <-tick.C:
				grown := heapBytes() - base
				if grown > 4*int64(lim.MaxHeap) {
					fmt.Fprintf(os.Stderr, "budget: memory grew by %d MiB, more than four times the limit of %d MiB, before the engine could be interrupted; ending the process\n", grown>>20, lim.MaxHeap>>20)
					os.Exit(3)
				}
				if grown > int64(lim.MaxHeap) {
					interrupt(&BudgetError{"memory", fmt.Sprintf("evaluation stopped: it used more than the limit of %d MiB of memory", lim.MaxHeap>>20)})
				}
			}
		}
	}()

	var out goja.Value
	_, err = vm.RunScript("config.js", js) // the name the source map is relative to
	if err == nil {
		out, err = result(goja.Undefined())
	}
	timer.Stop()
	close(done)
	if b := stopped.Load(); b != nil && err != nil {
		// Keep goja's stack trace: it says where the script was when it was stopped.
		var ie *goja.InterruptedError
		if errors.As(err, &ie) {
			return "", fmt.Errorf("%w\n%s", b, strings.Trim(strings.TrimPrefix(ie.String(), fmt.Sprint(ie.Value())), "\n"))
		}
		return "", b
	}
	if err != nil {
		return "", err
	}
	if raw {
		return vm.Get("__names").String(), nil
	}
	return out.String(), nil
}

// heapBytes is the size of live and not-yet-collected Go heap objects.
// Unlike runtime.ReadMemStats it does not stop the world, so it is cheap
// enough to read every millisecond.
func heapBytes() int64 {
	sample := []metrics.Sample{{Name: "/memory/classes/heap/objects:bytes"}}
	metrics.Read(sample)
	return int64(sample[0].Value.Uint64())
}

// explain turns an engine error into what the user is shown.
func explain(err error) string {
	var ex *goja.Exception
	var so *goja.StackOverflowError
	switch {
	case errors.As(err, &so):
		return "evaluation stopped: the call stack went deeper than the limit (unbounded recursion?)\n" + trimStack(so.String(), 6)
	case errors.As(err, &ex):
		return "the configuration threw an error:\n" + trimStack(ex.String(), 12)
	}
	return err.Error()
}

// trimStack keeps the first n lines of a stack trace.
func trimStack(s string, n int) string {
	lines := strings.Split(strings.TrimRight(s, "\n"), "\n")
	if len(lines) > n {
		lines = append(lines[:n], fmt.Sprintf("\t... %d more frames", len(lines)-n))
	}
	return strings.Join(lines, "\n")
}

// spike-quickjs-wasm: the other engine. QuickJS compiled to WebAssembly and
// run by wazero (pure Go, no cgo), through github.com/fastschema/qjs.
//
// goja has no memory limit and cannot be interrupted inside a built-in call.
// QuickJS has a memory limit, a stack limit and an interrupt handler of its
// own, and a WebAssembly module cannot touch memory outside its sandbox. This
// spike runs the SAME prelude and the SAME esbuild output as the main program
// and prints the log, to see whether those limits hold and what they cost.
// It does no sealing of its own and no validation.
//
//	../tsconf prelude > /tmp/prelude.js
//	../tsconf js ../configs/plain/prod.ts > /tmp/bundle.js
//	go run . /tmp/prelude.js /tmp/bundle.js
package main

import (
	"context"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/fastschema/qjs"
)

// startAllowance covers loading the engine, which the deadline also counts.
const startAllowance = 500 * time.Millisecond

func main() {
	prelude, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	bundle, err := os.ReadFile(os.Args[2])
	if err != nil {
		panic(err)
	}

	t0 := time.Now()
	// The time limit is a context deadline that wazero enforces on the
	// WebAssembly module itself. (The package also has a MaxExecutionTime
	// option, but in v0.0.6 the QuickJS interrupt handler behind it is
	// commented out in qjswasm/helpers.c, and an infinite loop ran for three
	// minutes with it set before I stopped it.)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second+startAllowance)
	defer cancel()
	rt, err := qjs.New(qjs.Option{
		Context:            ctx,
		CloseOnContextDone: true,
		MemoryLimit:        256 << 20, // bytes; QuickJS's own allocator enforces it
		MaxStackSize:       1 << 20,   // bytes of native stack
	})
	if err != nil {
		panic(err)
	}
	t1 := time.Now()

	// When wazero closes the module at the deadline, this version of the
	// package panics (several times over) instead of returning an error.
	// Show the first line of the panic and leave.
	defer func() {
		if r := recover(); r != nil {
			first, _, _ := strings.Cut(fmt.Sprint(r), "\n")
			fmt.Fprintf(os.Stderr, "[spike] stopped after %s: panic: %s\n", time.Since(t1).Round(time.Millisecond), first)
			os.Exit(1)
		}
	}()

	// The prelude is a function expression; call it with a stub for at().
	script := "globalThis.__result = (" + string(prelude) + ")(function () { return \"\"; });\n" +
		string(bundle) + "\n__result();"
	v, err := rt.Eval("config.js", qjs.Code(script))
	t2 := time.Now()
	fmt.Fprintf(os.Stderr, "[spike] start engine %s, run %s\n", t1.Sub(t0).Round(time.Millisecond), t2.Sub(t1).Round(time.Millisecond))
	if err != nil {
		first, _, _ := strings.Cut(err.Error(), "\n")
		fmt.Fprintln(os.Stderr, "error:", first)
		os.Exit(1)
	}
	out := v.String()
	if len(os.Args) > 3 && os.Args[3] == "-quiet" {
		fmt.Fprintf(os.Stderr, "[spike] log is %d bytes\n", len(out))
		return
	}
	fmt.Println(out)
}

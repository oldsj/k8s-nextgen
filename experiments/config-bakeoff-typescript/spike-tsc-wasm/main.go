// spike-tsc-wasm: can the TypeScript type checker run INSIDE a Go program,
// with no Node and no separate tsc binary?
//
// The TypeScript 7 compiler is written in Go but every package is internal,
// so it cannot be imported. It does compile to WebAssembly (GOOS=wasip1), and
// wazero is a WebAssembly runtime written in pure Go. This program loads
// tsc.wasm with wazero and runs it against a folder, which is mounted
// read-only as /cfg. That is the whole spike.
//
//	go run . ../.bin/tsc.wasm ../configs
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/tetratelabs/wazero"
	"github.com/tetratelabs/wazero/api"
	"github.com/tetratelabs/wazero/imports/wasi_snapshot_preview1"
	"github.com/tetratelabs/wazero/sys"
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: spike-tsc-wasm <tsc.wasm> <config folder> [tsc args...]")
		os.Exit(2)
	}
	wasm, err := os.ReadFile(os.Args[1])
	if err != nil {
		panic(err)
	}
	ctx := context.Background()

	// The compilation cache keeps the machine code wazero makes from the
	// 54 MB module, so only the first run pays for compiling it.
	cacheDir := os.Getenv("WAZERO_CACHE")
	rc := wazero.NewRuntimeConfig()
	if cacheDir != "" {
		cache, err := wazero.NewCompilationCacheWithDir(cacheDir)
		if err != nil {
			panic(err)
		}
		rc = rc.WithCompilationCache(cache)
	}
	rt := wazero.NewRuntimeWithConfig(ctx, rc)
	defer rt.Close(ctx)
	wasi_snapshot_preview1.MustInstantiate(ctx, rt)

	t0 := time.Now()
	compiled, err := rt.CompileModule(ctx, wasm)
	if err != nil {
		panic(err)
	}
	t1 := time.Now()

	args := append([]string{"tsc", "-p", "/cfg"}, os.Args[3:]...)
	cfg := wazero.NewModuleConfig().
		WithArgs(args...).
		WithStdout(os.Stdout).WithStderr(os.Stderr).
		WithSysWalltime().WithSysNanotime(). // tsc wants a clock for its own timing
		WithFSConfig(wazero.NewFSConfig().WithReadOnlyDirMount(os.Args[2], "/cfg")).
		WithEnv("PWD", "/cfg")

	var mod api.Module
	mod, err = rt.InstantiateModule(ctx, compiled, cfg) // runs _start, i.e. tsc's main
	t2 := time.Now()
	code := uint32(0)
	if exit, ok := err.(*sys.ExitError); ok {
		code = exit.ExitCode()
	} else if err != nil {
		panic(err)
	}
	if mod != nil {
		mod.Close(ctx)
	}
	fmt.Fprintf(os.Stderr, "[spike] load module %s, type check %s, tsc exit code %d\n",
		t1.Sub(t0).Round(time.Millisecond), t2.Sub(t1).Round(time.Millisecond), code)
	os.Exit(int(code))
}

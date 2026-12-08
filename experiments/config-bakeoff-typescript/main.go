package main

// tsconf: the TypeScript arm of the configuration-language bake-off.
//
//	tsconf eval <entry.ts>     evaluate; JSON on stdout, errors on stderr
//	tsconf init <dir>          write kinds.d.ts and tsconfig.json into dir, for editors and type checkers
//	tsconf types               print the generated .d.ts
//	tsconf prelude             print the generated JavaScript prelude
//	tsconf js <entry.ts>       print what esbuild hands to the engine
//	tsconf lint <entry.ts>     sketch of a restricted subset: report loops, functions, classes, mutation
//	tsconf gen <plain|loop> n  print a synthetic config of n workloads
//	tsconf globals             list what a config can see on globalThis after sealing
//
// A layer is a file that imports its base: `tsconf eval prod.ts`.

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"
)

func main() {
	schemaPath := flag.String("schema", "../config-bakeoff/schema.json", "the kinds, as data")
	timeout := flag.Duration("timeout", 2*time.Second, "budget: wall time for running the config")
	maxStack := flag.Int("max-stack", 2000, "budget: call depth")
	maxHeapMiB := flag.Uint64("max-heap", 256, "budget: MiB the heap may grow by while running the config")
	root := flag.String("root", "", "folder imports may not leave (default: the entry file's folder)")
	allowUnresolved := flag.Bool("allow-unresolved", false, "accept references to objects this configuration does not declare")
	jsonErrors := flag.Bool("json-errors", false, "print rejections as JSON")
	intRanges := flag.Bool("int-ranges", false, "types/init: write small integer ranges as unions of literals")
	timing := flag.Bool("time", false, "print the time each step took to stderr")
	quiet := flag.Bool("quiet", false, "evaluate but do not print the JSON")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: tsconf [flags] eval <entry.ts> | init <dir> | types | prelude | js <entry.ts> | lint <entry.ts> | gen <plain|loop> <n> | globals")
		flag.PrintDefaults()
	}
	flag.Parse()
	args := flag.Args()
	if len(args) == 0 {
		flag.Usage()
		os.Exit(2)
	}

	schema, err := loadSchema(*schemaPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	genOpt := GenOptions{IntRanges: *intRanges}
	limits := Limits{Timeout: *timeout, MaxStack: *maxStack, MaxHeap: *maxHeapMiB << 20}

	// entryAndRoot makes the entry path absolute and picks the import root.
	entryAndRoot := func(path string) (string, string) {
		entry, _ := filepath.Abs(path)
		r := filepath.Dir(entry)
		if *root != "" {
			r, _ = filepath.Abs(*root)
		}
		return entry, r
	}

	switch {
	case args[0] == "types":
		fmt.Print(declarations(schema, genOpt))

	case args[0] == "prelude":
		fmt.Println(prelude(schema))

	case args[0] == "init" && len(args) == 2:
		must(os.WriteFile(filepath.Join(args[1], "kinds.d.ts"), []byte(declarations(schema, genOpt)), 0o644))
		must(os.WriteFile(filepath.Join(args[1], "tsconfig.json"), []byte(tsconfig), 0o644))

	case args[0] == "gen" && len(args) == 3:
		n, _ := strconv.Atoi(args[2])
		fmt.Print(synthetic(args[1], n))

	case args[0] == "globals":
		out, err := evaluateRaw(schema, `globalThis.__names = Object.getOwnPropertyNames(globalThis).sort().join(" ");`, limits)
		if err != nil {
			fmt.Fprintln(os.Stderr, explain(err))
			os.Exit(1)
		}
		fmt.Println(out)

	case args[0] == "js" && len(args) == 2:
		js, problems := bundle(entryAndRoot(args[1]))
		printAll(problems)
		fmt.Print(js)

	case args[0] == "lint" && len(args) == 2:
		js, problems := bundle(entryAndRoot(args[1]))
		if len(problems) > 0 {
			printAll(problems)
			os.Exit(1)
		}
		findings, err := lint(js)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		printAll(findings)
		if len(findings) > 0 {
			os.Exit(1)
		}

	case args[0] == "eval" && len(args) == 2:
		t0 := time.Now()
		js, problems := bundle(entryAndRoot(args[1]))
		if len(problems) > 0 {
			printAll(problems)
			os.Exit(1)
		}
		t1 := time.Now()
		log, err := evaluate(schema, js, limits)
		if err != nil {
			fmt.Fprintln(os.Stderr, explain(err))
			os.Exit(1)
		}
		t2 := time.Now()
		objs, errs := validate(schema, log, *allowUnresolved)
		t3 := time.Now()
		if *timing {
			fmt.Fprintf(os.Stderr, "strip types and bundle (esbuild) %s, run (goja) %s, validate (Go) %s, total %s\n",
				t1.Sub(t0).Round(time.Microsecond), t2.Sub(t1).Round(time.Microsecond), t3.Sub(t2).Round(time.Microsecond), t3.Sub(t0).Round(time.Microsecond))
		}
		if len(errs) > 0 {
			if *jsonErrors {
				enc := json.NewEncoder(os.Stderr)
				enc.SetIndent("", "  ")
				must(enc.Encode(errs))
			} else {
				for _, e := range errs {
					fmt.Fprintln(os.Stderr, e.Error())
				}
			}
			os.Exit(1)
		}
		if !*quiet {
			must(emit(objs))
		}

	default:
		flag.Usage()
		os.Exit(2)
	}
}

func printAll(lines []string) {
	for _, l := range lines {
		fmt.Fprintln(os.Stderr, l)
	}
}

func must(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

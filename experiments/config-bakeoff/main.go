package main

// bakeoff: evaluate one scenario in CUE, Starlark and HCL.
//
//	bakeoff eval <cue|starlark|hcl> <file>...   evaluate; JSON on stdout, errors on stderr
//	bakeoff schema-cue                          print the CUE generated from schema.json
//	bakeoff gen <cue|starlark|hcl> <n>          print a synthetic config of n workloads
//
// Several files form layers: the base first, overrides after it.

import (
	"flag"
	"fmt"
	"os"
	"strconv"
	"time"
)

func main() {
	schemaPath := flag.String("schema", "schema.json", "the kinds, as data")
	cueDefaults := flag.String("cue-defaults", "host", "CUE only: who applies the kind's defaults, host or native")
	cueRefs := flag.String("cue-refs", "lookup", "CUE only: how a reference's target is checked to exist: lookup, or, hidden, unchecked")
	maxSteps := flag.Uint64("steps", 0, "Starlark only: stop after this many execution steps (0 = no limit)")
	timing := flag.Bool("time", false, "print evaluation time to stderr")
	quiet := flag.Bool("quiet", false, "evaluate but do not print the JSON")
	outPath := flag.String("o", "", "write the JSON to this file instead of stdout")
	timeout := flag.Duration("timeout", 0, "give up after this long by exiting the process (0 = never)")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: bakeoff [flags] eval <cue|starlark|hcl> <file>... | schema-cue | gen <lang> <n>")
		flag.PrintDefaults()
	}
	flag.Parse()
	args := flag.Args()
	cueRefMode = *cueRefs
	if len(args) == 0 {
		flag.Usage()
		os.Exit(2)
	}

	schema, err := loadSchema(*schemaPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}

	switch {
	case args[0] == "schema-cue":
		fmt.Print(cueSchema(schema, *cueDefaults == "native"))

	case args[0] == "gen" && len(args) == 3:
		n, _ := strconv.Atoi(args[2])
		fmt.Print(generate(args[1], n))

	case args[0] == "eval" && len(args) >= 3:
		lang, files := args[1], args[2:]
		start := time.Now()
		if *timeout > 0 {
			// A watchdog. None of the three libraries takes a context, and
			// only Starlark can be interrupted from outside (Thread.Cancel),
			// so the one thing that works for all of them is to exit.
			time.AfterFunc(*timeout, func() {
				fmt.Fprintf(os.Stderr, "bakeoff: still evaluating after %s; the host is exiting the process\n", *timeout)
				os.Exit(3)
			})
		}
		var objs []*Object
		failed := false
		switch lang {
		case "cue":
			if objs, err = evalCUE(schema, files, *cueDefaults == "native"); err != nil {
				printCUEError(err)
				failed = true
			}
		case "starlark":
			if objs, err = evalStarlark(schema, files, *maxSteps); err != nil {
				printStarlarkError(err)
				failed = true
			}
		case "hcl":
			var diags interface{ HasErrors() bool }
			o, d, parser := evalHCL(schema, files)
			objs, diags = o, d
			if len(d) > 0 {
				printHCLDiags(d, parser)
			}
			failed = diags.HasErrors()
		default:
			flag.Usage()
			os.Exit(2)
		}
		if *timing {
			fmt.Fprintf(os.Stderr, "evaluated in %s\n", time.Since(start).Round(time.Microsecond))
		}
		if failed {
			os.Exit(1)
		}
		if !*quiet {
			out := os.Stdout
			if *outPath != "" {
				if out, err = os.Create(*outPath); err != nil {
					fmt.Fprintln(os.Stderr, err)
					os.Exit(1)
				}
				defer out.Close()
			}
			if err := emit(out, objs); err != nil {
				fmt.Fprintln(os.Stderr, err)
				os.Exit(1)
			}
		}

	default:
		flag.Usage()
		os.Exit(2)
	}
}

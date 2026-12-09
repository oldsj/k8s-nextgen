package main

// goconf: the Go arm of the configuration-language bake-off.
//
//	goconf eval <package dir>   evaluate; JSON on stdout, errors on stderr
//	goconf check <package dir>  type-check with go/types, inside the binary
//	goconf init <root>          write <root>/kinds/kinds.go for editors and the Go toolchain
//	goconf types                print the generated package
//	goconf gen <n>              print a synthetic configuration of n workloads, written out
//
// The configuration root is the folder with go.mod (module "cfg"). A layer is
// a package that imports its base: goconf eval configs/plain/prod.

import (
	"crypto/sha256"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func main() {
	schemaPath := flag.String("schema", "../config-bakeoff/schema.json", "the kinds, as data")
	timeout := flag.Duration("timeout", 2*time.Second, "budget: wall time for running the config")
	maxHeapMiB := flag.Int64("max-heap", 256, "budget: MiB the heap may grow by while running the config")
	root := flag.String("root", "", "the configuration root, holding go.mod (default: nearest go.mod above the package)")
	allowUnresolved := flag.Bool("allow-unresolved", false, "accept references to objects this configuration does not declare")
	jsonErrors := flag.Bool("json-errors", false, "print rejections as JSON")
	withStdlib := flag.Bool("stdlib", false, "expose yaegi's standard library symbols (to show what sealing removes)")
	timing := flag.Bool("time", false, "print the time each step took to stderr")
	quiet := flag.Bool("quiet", false, "evaluate but do not print the JSON")
	noTypecheck := flag.Bool("no-typecheck", false, "eval: skip the go/types check and hand the source straight to yaegi")
	noReap := flag.Bool("no-reap", false, "do not stop goroutines the configuration left running")
	linger := flag.Duration("linger", 0, "after evaluating, wait this long and report the CPU time the process used meanwhile")
	maxStackMiB := flag.Int("max-stack", 64, "budget: MiB of Go stack per goroutine; past it the Go runtime ends the process")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "usage: goconf [flags] eval <dir> | check <dir> | init <root> | types | gen <n>")
		flag.PrintDefaults()
	}
	flag.Parse()
	args := flag.Args()
	if len(args) == 0 {
		flag.Usage()
		os.Exit(2)
	}
	schema, err := loadSchema(*schemaPath)
	must(err)
	limits := Limits{Time: *timeout, Memory: *maxHeapMiB << 20, Stdlib: *withStdlib, NoReap: *noReap}
	debug.SetMaxStack(*maxStackMiB << 20)

	switch {
	case args[0] == "types":
		fmt.Print(gen(schema))

	case args[0] == "init" && len(args) == 2:
		must(os.MkdirAll(filepath.Join(args[1], "kinds"), 0o755))
		must(os.WriteFile(filepath.Join(args[1], "kinds", "kinds.go"), []byte(gen(schema)), 0o644))

	case args[0] == "gen" && len(args) == 2:
		n, _ := strconv.Atoi(args[1])
		fmt.Print(synthetic(n))

	case args[0] == "check" && len(args) == 2:
		dir, _ := filepath.Abs(args[1])
		r := *root
		if r == "" {
			r = findRoot(dir)
		}
		r, _ = filepath.Abs(r)
		ip, err := importPathOf(r, dir)
		must(err)
		t0 := time.Now()
		problems, err := typeCheck(r, ip, schema)
		must(err)
		if *timing {
			fmt.Fprintf(os.Stderr, "type check (go/types) %s\n", time.Since(t0).Round(time.Microsecond))
		}
		for _, p := range problems {
			fmt.Fprintln(os.Stderr, p)
		}
		if len(problems) > 0 {
			os.Exit(1)
		}

	case args[0] == "eval" && len(args) == 2:
		dir, _ := filepath.Abs(args[1])
		r := *root
		if r == "" {
			r = findRoot(dir)
		}
		r, _ = filepath.Abs(r)
		ip, err := importPathOf(r, dir)
		must(err)
		t0 := time.Now()
		var tc time.Duration
		if !*noTypecheck {
			problems, err := typeCheck(r, ip, schema)
			must(err)
			for _, p := range problems {
				fmt.Fprintln(os.Stderr, p)
			}
			if len(problems) > 0 {
				os.Exit(1)
			}
			tc = time.Since(t0)
			t0 = time.Now()
		}
		mfs, err := loadTree(r, schema)
		must(err)
		t1 := time.Now()
		log, err := evaluate(mfs, ip, limits)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		t2 := time.Now()
		if *linger > 0 {
			before := cpuTime()
			time.Sleep(*linger)
			fmt.Fprintf(os.Stderr, "linger: the process used %s of CPU in %s after the evaluation returned\n", (cpuTime() - before).Round(time.Millisecond), *linger)
		}
		objs, errs := validate(schema, log, *allowUnresolved)
		t3 := time.Now()
		if *timing {
			fmt.Fprintf(os.Stderr, "type check (go/types) %s, read and rewrite %s, run (yaegi) %s, validate (Go) %s, total %s\n",
				tc.Round(time.Microsecond), t1.Sub(t0).Round(time.Microsecond), t2.Sub(t1).Round(time.Microsecond), t3.Sub(t2).Round(time.Microsecond), (tc + t3.Sub(t0)).Round(time.Microsecond))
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

func cpuTime() time.Duration {
	var r syscall.Rusage
	_ = syscall.Getrusage(syscall.RUSAGE_SELF, &r)
	return time.Duration(r.Utime.Nano() + r.Stime.Nano())
}

func findRoot(dir string) string {
	for d := dir; ; d = filepath.Dir(d) {
		if _, err := os.Stat(filepath.Join(d, "go.mod")); err == nil {
			return d
		}
		if filepath.Dir(d) == d {
			return dir
		}
	}
}

// synthetic writes the TypeScript arm's "plain" shape (and so the other
// arms'): n/10 secrets, n workloads on the shared default, every third with
// its own memory, each calling the one before it.
func synthetic(n int) string {
	var b strings.Builder
	secrets := max(n/10, 1)
	b.WriteString("package big\n\nimport \"cfg/kinds\"\n\nvar webService = kinds.WorkloadFields{Priority: kinds.PriorityStandard, Memory: 768 * kinds.Mi}\n\n")
	for i := 0; i < secrets; i++ {
		fmt.Fprintf(&b, "var secret_%05d = kinds.NewSecret(\"secret-%05d\", kinds.SecretFields{})\n", i, i)
	}
	for i := 0; i < n; i++ {
		name := fmt.Sprintf("svc-%05d", i)
		fmt.Fprintf(&b, "\nvar svc_%05d = kinds.NewWorkload(%q, webService.With(kinds.WorkloadFields{\n\tImage: \"registry.example/%s@sha256:%x\",\n\tReplicas: %d,\n", i, name, name, sha256.Sum256([]byte(name)), 1+i%5)
		if i%3 == 0 {
			b.WriteString("\tMemory: 1 * kinds.Gi,\n")
		}
		fmt.Fprintf(&b, "\tEnv: map[string]kinds.WorkloadEnvValue{\n\t\t\"DB_PASSWORD\": secret_%05d.Key(\"password\"),\n\t\t\"LOG_LEVEL\": kinds.Str(\"info\"),\n\t},\n", i%secrets)
		if i > 0 {
			fmt.Fprintf(&b, "\tCalls: []*kinds.Workload{svc_%05d},\n", i-1)
		}
		b.WriteString("}))\n")
	}
	return b.String()
}

func must(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

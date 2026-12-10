package cli

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
)

// Test arms a crash point in the server: test crash POINT[@N]. The server must run with
// NEXTGEN_TEST_HOOKS=1.
func Test(args []string) int {
	fs := flag.NewFlagSet("test", flag.ContinueOnError)
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 2 || pos[0] != "crash" {
		return usageErr("test", "usage: test crash POINT[@N]")
	}
	point, nstr, _ := strings.Cut(pos[1], "@")
	n := 1
	if nstr != "" {
		if n, err = strconv.Atoi(nstr); err != nil || n < 1 {
			return usageErr("test", "N must be a positive integer")
		}
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	if err := c.TestCrash(cx, point, n); err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "armed %s at its hit %d from now\n", point, n)
	return ExitOK
}

// Check prints the store's consistency checks: check outcomes.
func Check(args []string) int {
	fs := flag.NewFlagSet("check", flag.ContinueOnError)
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 1 || pos[0] != "outcomes" {
		return usageErr("check", "usage: check outcomes")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	r, err := c.CheckOutcomes(cx)
	if err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "changesets: %d\nchangesets without outcomes: %d\n", r.Changesets, r.WithoutOutcomes)
	if r.WithoutOutcomes > 0 {
		return ExitError
	}
	return ExitOK
}

var retryAfter = regexp.MustCompile(`retry after (\d+) ms`)

// Load is the runaway writer: --concurrency writers, each applying a new workload at a time
// for --duration. Over-share refusals wait the time they name, then go on.
func Load(args []string) int {
	fs := flag.NewFlagSet("load", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	conc := fs.Int("concurrency", 32, "concurrent writers")
	dur := fs.Duration("duration", 6*time.Second, "how long to write")
	prefix := fs.String("prefix", "load", "the workloads' name prefix")
	pause := fs.Duration("pause", 0, "each writer waits this long after each reply, as a client's round trip")
	kind := fs.String("kind", "workload", "the kind to write; one other than workload is written with no fields")
	nchurn := fs.Int("churn", 0, "instead: delete and put again N objects named PREFIX-I, each once every --every (probe.go)")
	every := fs.Duration("every", 5*time.Second, "with --churn: each object's period")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil || *tenant == "" || *nchurn < 0 || (*nchurn > 0 && *every <= 0) {
		return usageErr("load", "usage: load --tenant T --concurrency N --duration D --prefix P [--pause D] | load --tenant T --churn N --every D --duration D --prefix P")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	if *nchurn > 0 {
		c.Conns(*nchurn * 2)
		return churn(c, TenantPath(*tenant), *kind, *prefix, *nchurn, *every, *dur)
	}
	c.Conns(*conc * 2) // keeps Dial's transport and its redirect rule
	var committed, refused, others atomic.Int64
	var mu sync.Mutex
	var firstRefusal, firstOther string
	deadline := time.Now().Add(*dur)
	var wg sync.WaitGroup
	for w := 0; w < *conc; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for i := 0; time.Now().Before(deadline); i++ {
				cs := admission.Changeset{Changes: []admission.Change{{Op: "put", Kind: *kind,
					Name: fmt.Sprintf("%s-%d-%d", *prefix, w, i), Fields: map[string]json.RawMessage{}}}}
				if *kind == "workload" {
					cs.Changes[0].Fields["image"] = []byte(`"docker.io/library/busybox:1.37"`)
				}
				_, err := c.Apply(context.Background(), admission.ApplyRequest{Tenant: TenantPath(*tenant), Changeset: &cs})
				var se *api.StatusError
				switch {
				case err == nil:
					committed.Add(1)
					time.Sleep(*pause)
				case errors.As(err, &se) && se.Code == http.StatusTooManyRequests:
					refused.Add(1)
					mu.Lock()
					if firstRefusal == "" {
						firstRefusal = se.Msg
					}
					mu.Unlock()
					wait := 10 * time.Millisecond
					if m := retryAfter.FindStringSubmatch(se.Msg); m != nil {
						ms, _ := strconv.Atoi(m[1])
						wait = time.Duration(ms) * time.Millisecond
					}
					time.Sleep(wait)
					i-- // the same name again
				default:
					others.Add(1)
					mu.Lock()
					if firstOther == "" {
						firstOther = err.Error()
					}
					mu.Unlock()
				}
			}
		}(w)
	}
	wg.Wait()
	fmt.Fprintf(Out, "load in %s: %d writers for %v\n", TenantPath(*tenant), *conc, *dur)
	fmt.Fprintf(Out, "committed %d\n", committed.Load())
	fmt.Fprintf(Out, "over-share refusals %d\n", refused.Load())
	fmt.Fprintf(Out, "other errors %d\n", others.Load())
	if firstRefusal != "" {
		fmt.Fprintf(Out, "first refusal: %s\n", firstRefusal)
	}
	if firstOther != "" {
		fmt.Fprintf(Out, "first other error: %s\n", firstOther)
	}
	return ExitOK
}

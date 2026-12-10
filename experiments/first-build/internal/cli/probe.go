package cli

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
)

// The runaway writer's two tools (plans/write-budgets.md, slice 1): load --churn, which
// deletes and puts the same objects again on a period, and probe, the other tenant's
// requests and their times.

var refusalCode = regexp.MustCompile(`error\[(Q\d{4})\]`)

// refusals counts 429 refusals by their code.
type refusals struct {
	mu      sync.Mutex
	by      map[string]int
	first   string
	firstBy map[string]string // the first refusal of each code
}

// note counts a 429 and returns how long it says to wait.
func (r *refusals) note(msg string) time.Duration {
	code := "no code"
	if m := refusalCode.FindStringSubmatch(msg); m != nil {
		code = m[1]
	}
	r.mu.Lock()
	if r.by == nil {
		r.by = map[string]int{}
		r.firstBy = map[string]string{}
	}
	r.by[code]++
	if r.first == "" {
		r.first = msg
	}
	if _, ok := r.firstBy[code]; !ok {
		r.firstBy[code] = msg
	}
	r.mu.Unlock()
	wait := 10 * time.Millisecond
	if m := retryAfter.FindStringSubmatch(msg); m != nil {
		ms, _ := strconv.Atoi(m[1])
		wait = time.Duration(ms) * time.Millisecond
	}
	return wait
}

func (r *refusals) print(label string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.by) == 0 {
		fmt.Fprintf(Out, "%s refusals: none\n", label)
		return
	}
	var codes []string
	for c := range r.by {
		codes = append(codes, c)
	}
	sort.Strings(codes)
	for _, c := range codes {
		fmt.Fprintf(Out, "%s refusals %s: %d\n", label, c, r.by[c])
	}
	fmt.Fprintf(Out, "first refusal: %s\n", r.first)
	if len(codes) > 1 {
		for _, c := range codes {
			fmt.Fprintf(Out, "first refusal %s: %s\n", c, r.firstBy[c])
		}
	}
}

func too(err error) (*api.StatusError, bool) {
	var se *api.StatusError
	if errors.As(err, &se) && se.Code == http.StatusTooManyRequests {
		return se, true
	}
	return nil, false
}

// churn deletes and puts n objects of kind, named PREFIX-I, each once every period, for dur.
// The objects are spread across the period. A tick that finds its object missing only puts
// it. A refused request waits the time it names and is sent again, so a cycle is never
// dropped silently: until its put lands, the object is missing. A cycle counts once its delete
// and its put have both committed. The objects should exist before it starts.
func churn(c *api.Client, tenant, kind, prefix string, n int, every, dur time.Duration) int {
	var cycles, puts, deletes, missing, late, others atomic.Int64
	var ref refusals
	var mu sync.Mutex
	var firstOther string
	other := func(err error) {
		others.Add(1)
		mu.Lock()
		if firstOther == "" {
			firstOther = err.Error()
		}
		mu.Unlock()
	}
	start := time.Now()
	deadline := start.Add(dur)
	// send applies one change until it commits or meets an error other than a refusal. It
	// gives up on refusals only 30 s past the deadline, and then says so.
	send := func(ch admission.Change) (bool, error) {
		for {
			cs := admission.Changeset{Changes: []admission.Change{ch}}
			_, err := c.Apply(context.Background(), admission.ApplyRequest{Tenant: tenant, Changeset: &cs})
			if err == nil {
				return true, nil
			}
			se, ok := too(err)
			if !ok {
				return false, err
			}
			if time.Now().After(deadline.Add(30 * time.Second)) {
				return false, fmt.Errorf("still refused 30 s after the churn's end: %s", se.Msg)
			}
			time.Sleep(ref.note(se.Msg))
		}
	}
	var wg sync.WaitGroup
	for i := 0; i < n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			name := fmt.Sprintf("%s-%d", prefix, i)
			put := admission.Change{Op: "put", Kind: kind, Name: name, Fields: map[string]json.RawMessage{}}
			if kind == "workload" {
				put.Fields["image"] = []byte(`"docker.io/library/busybox:1.37"`)
			}
			next := start.Add(every * time.Duration(i) / time.Duration(n))
			for next.Before(deadline) {
				time.Sleep(time.Until(next))
				deleted := false
				ok, err := send(admission.Change{Op: "delete", Kind: kind, Name: name})
				switch {
				case ok:
					deletes.Add(1)
					deleted = true
				case err != nil && strings.Contains(err.Error(), "error["+admission.CodeNoObject+"]"):
					missing.Add(1)
				default:
					other(err)
				}
				if ok, err := send(put); ok {
					puts.Add(1)
					if deleted {
						cycles.Add(1)
					}
				} else {
					other(err)
				}
				next = next.Add(every)
				if now := time.Now(); next.Before(now) {
					late.Add(1)
					next = now
				}
			}
		}(i)
	}
	wg.Wait()
	fmt.Fprintf(Out, "churn in %s: %d %s objects, each deleted and put again every %v, for %v\n", tenant, n, kind, every, dur)
	fmt.Fprintf(Out, "cycles %d\n", cycles.Load())
	fmt.Fprintf(Out, "deletes %d, puts %d, ticks that found the object missing %d, ticks late %d\n", deletes.Load(), puts.Load(), missing.Load(), late.Load())
	ref.print("churn")
	fmt.Fprintf(Out, "other errors %d\n", others.Load())
	if firstOther != "" {
		fmt.Fprintf(Out, "first other error: %s\n", firstOther)
	}
	fmt.Fprintf(Out, "took %.1f s\n", time.Since(start).Seconds())
	return ExitOK
}

const ProbeUsage = "probe --tenant T --duration D [--objects N] [--prefix P] [--write-every D] [--read-every D]"

// Probe is the other tenant beside a runaway writer: it puts --objects workloads, then for
// --duration applies a small update to one of them every --write-every (alternating
// ready_within between 10s and 11s, so each is a real write), and every --read-every gets one
// and lists them all. It prints each request kind's count, median, 99th percentile and
// maximum time, and its refusals and errors.
func Probe(args []string) int {
	fs := flag.NewFlagSet("probe", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	dur := fs.Duration("duration", 60*time.Second, "how long to probe")
	nobj := fs.Int("objects", 10, "workloads to put and probe")
	prefix := fs.String("prefix", "probe", "the workloads' name prefix")
	wevery := fs.Duration("write-every", 500*time.Millisecond, "one update this often")
	revery := fs.Duration("read-every", 200*time.Millisecond, "one get and one list this often")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil || *tenant == "" || *nobj < 1 || *wevery <= 0 || *revery <= 0 {
		return usageErr("probe", "usage: "+ProbeUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	c.Conns(8)
	t := TenantPath(*tenant)
	spec := func(i int, ready string) admission.Change {
		return admission.Change{Op: "put", Kind: "workload", Name: fmt.Sprintf("%s-%d", *prefix, i), Fields: map[string]json.RawMessage{
			"image": []byte(`"docker.io/library/busybox:1.37"`), "ready_within": []byte(`"` + ready + `"`)}}
	}
	all := admission.Changeset{}
	for i := 0; i < *nobj; i++ {
		all.Changes = append(all.Changes, spec(i, "10s"))
	}
	cx, cancel := ctx()
	_, err = c.Apply(cx, admission.ApplyRequest{Tenant: t, Changeset: &all})
	cancel()
	if err != nil {
		return fail(fmt.Errorf("putting the probe's workloads: %w", err))
	}
	type series struct {
		mu     sync.Mutex
		ms     []float64
		errs   int
		first  string
		refuse refusals
	}
	var apply, get, list series
	timed := func(s *series, f func() error) {
		t0 := time.Now()
		err := f()
		d := float64(time.Since(t0).Microseconds()) / 1000
		if se, ok := too(err); ok {
			s.refuse.note(se.Msg)
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		if err != nil {
			s.errs++
			if s.first == "" {
				s.first = err.Error()
			}
			return
		}
		s.ms = append(s.ms, d)
	}
	start := time.Now()
	deadline := start.Add(*dur)
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		for k := 0; time.Now().Before(deadline); k++ {
			ready := "10s"
			if (k / *nobj)%2 == 0 {
				ready = "11s"
			}
			cs := admission.Changeset{Changes: []admission.Change{spec(k%*nobj, ready)}}
			timed(&apply, func() error {
				_, err := c.Apply(context.Background(), admission.ApplyRequest{Tenant: t, Changeset: &cs})
				return err
			})
			time.Sleep(time.Until(start.Add(*wevery * time.Duration(k+1))))
		}
	}()
	go func() {
		defer wg.Done()
		for k := 0; time.Now().Before(deadline); k++ {
			name := fmt.Sprintf("%s-%d", *prefix, k%*nobj)
			timed(&get, func() error { _, err := c.Object(context.Background(), t, "workload", name); return err })
			timed(&list, func() error { _, err := c.Objects(context.Background(), t, "workload"); return err })
			time.Sleep(time.Until(start.Add(*revery * time.Duration(k+1))))
		}
	}()
	wg.Wait()
	fmt.Fprintf(Out, "probe in %s for %v: %d workloads, an update every %v, a get and a list every %v\n", t, *dur, *nobj, *wevery, *revery)
	for _, x := range []struct {
		name string
		s    *series
	}{{"apply", &apply}, {"get", &get}, {"list", &list}} {
		ms := x.s.ms
		sort.Float64s(ms)
		q := func(p float64) float64 {
			if len(ms) == 0 {
				return 0
			}
			i := int(p*float64(len(ms))+0.5) - 1
			return ms[min(max(i, 0), len(ms)-1)]
		}
		fmt.Fprintf(Out, "%s: count %d, median %.1f ms, p99 %.1f ms, max %.1f ms, errors %d\n", x.name, len(ms), q(0.5), q(0.99), q(1), x.s.errs)
		x.s.refuse.print(x.name)
		if x.s.first != "" {
			fmt.Fprintf(Out, "%s first error: %s\n", x.name, x.s.first)
		}
	}
	return ExitOK
}

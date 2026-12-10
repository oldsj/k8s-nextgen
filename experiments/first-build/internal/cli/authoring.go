package cli

// Authoring in TypeScript (plans/stage5.md, slice 1): plan, apply and approve take a .ts source
// file where they take a changeset as JSON; `types` writes kinds.d.ts from the server's kinds;
// `evaluate` prints the changeset a source file evaluates to. The tool evaluates the file
// against the kinds the server holds and sends the changeset as it sends JSON: the server
// judges it. The tool adds, under each rejection that names a declared object, the position of
// the call that declared it.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/authoring"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// isSource says whether a file is a TypeScript source file rather than a changeset as JSON.
func isSource(path string) bool { return strings.HasSuffix(path, ".ts") }

// evaluated is a source file evaluated against the kinds a tenant sees.
type evaluated struct {
	objs []authoring.Object
}

// evalFlags are the two flags of the budget (plans/stage5.md, slice 4), on plan, apply,
// approve and evaluate. Each may only lower a limit.
func evalFlags(fs *flag.FlagSet) (evalTime, evalMemory *string) {
	return fs.String("eval-time", "", "the run's time limit, at most the default 2s; the evaluating process's deadline is five times it"),
		fs.String("eval-memory", "", "the run's memory limit, such as 64Mi, at most the default 256Mi; the evaluating process's limit is twice it")
}

// evaluateSource reads the kinds the tenant sees, evaluates the file in a child process under
// the budget, and prints the tool's refusals. ok is false when it printed refusals or an
// error; code is then the exit code.
func evaluateSource(c *api.Client, file, tenant string, jsonOut bool, evalTime, evalMemory string) (ev evaluated, code int, ok bool) {
	lim, err := authoring.WithFlags(evalTime, evalMemory)
	if err != nil {
		fmt.Fprintln(Err, "nextgen: "+err.Error())
		return ev, ExitError, false
	}
	cx, cancel := ctx()
	ks, err := c.Kinds(cx, TenantPath(tenant))
	cancel()
	if err != nil {
		return ev, fail(err), false
	}
	staleTypes(file, ks)
	// Ctrl-C or SIGTERM while the file is evaluated ends the evaluating process, then the tool.
	// Nothing has been sent yet.
	run, release := stopOnSignal()
	objs, refusals, err := authoring.Evaluate(run, file, ks.Kinds, lim)
	release(err)
	if err != nil {
		return ev, fail(err), false
	}
	if len(refusals) > 0 {
		if jsonOut {
			printSourceJSON(Out, refusals)
		} else {
			for _, r := range refusals {
				fmt.Fprintln(Err, r.Text())
			}
		}
		return ev, ExitRejected, false
	}
	return evaluated{objs: objs}, ExitOK, true
}

// stopOnSignal ends the process on SIGINT or SIGTERM, with 128 and the signal's number as the
// exit code, as a shell reports a process the signal killed. It is called once the kinds are
// read and before the file runs; nothing is written before the changeset is sent. On a
// signal it ends the context it returns, which ends the evaluating process and removes its
// cgroup, waits up to 2 s for that, and exits. The function it returns is called with what
// the evaluation returned: it hands the two signals back, or, when a signal ended the
// evaluation, waits for the exit.
func stopOnSignal() (context.Context, func(error)) {
	run, cancel := context.WithCancel(context.Background())
	ch := make(chan os.Signal, 1)
	done := make(chan struct{})
	signal.Notify(ch, os.Interrupt, syscall.SIGTERM)
	go func() {
		s, ok := <-ch
		if !ok {
			return
		}
		name, code := "SIGINT", 130
		if s == syscall.SIGTERM {
			name, code = "SIGTERM", 143
		}
		cancel()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
		fmt.Fprintf(Err, "stopped by %s while the source file ran; nothing was sent\n", name)
		os.Exit(code)
	}()
	return run, func(err error) {
		if err != nil && errors.Is(err, context.Canceled) {
			close(done)
			select {} // the signal's goroutine exits the process
		}
		signal.Stop(ch)
		close(ch)
		cancel()
	}
}

// changeset is the source file's changeset: a put for each object, in the order declared.
// sourced marks each change with the file and line of its declaring call, which the row keeps.
func (ev evaluated) changeset(sourced bool) admission.Changeset {
	cs := admission.Changeset{Changes: []admission.Change{}}
	for _, o := range ev.objs {
		ch := admission.Change{Op: "put", Kind: o.Kind, Name: o.Name, Fields: o.Fields}
		if sourced {
			ch.Source = &entry.Source{Path: o.At.File, Line: o.At.Line}
		}
		cs.Changes = append(cs.Changes, ch)
	}
	return cs
}

// rejections renders the server's rejections, each with the position of every declared object
// it names under its first line. When an override() wrote the field the rejection names, the
// position is that override's, and the declaring call's follows it.
func (ev evaluated) rejections(rs []kinds.Rejection) string {
	var b strings.Builder
	for i, r := range rs {
		if i > 0 {
			b.WriteByte('\n')
		}
		first, rest, more := strings.Cut(authoring.Printable(r.String()), "\n")
		b.WriteString(first)
		for _, o := range ev.objs {
			if o.Name != r.Object {
				continue
			}
			p, over := o.PositionOf(r.Field)
			b.WriteString("\n" + authoring.PointerLine(p))
			if over {
				b.WriteString("\n  declared at " + o.At.String())
			}
		}
		if more {
			b.WriteString("\n" + rest)
		}
	}
	return b.String()
}

// withPositions turns a refused write's error into one whose text carries the positions; its
// status, and so the exit code, stay.
func (ev evaluated) withPositions(err error) error {
	var se *api.StatusError
	if errors.As(err, &se) && len(se.Rejections) > 0 {
		return &api.StatusError{Code: se.Code, Msg: ev.rejections(se.Rejections), Rejections: se.Rejections}
	}
	return err
}

// staleTypes prints a note when a kinds.d.ts beside the entry file was generated from other
// kinds than the ones just read (decision 5). It is a note, not a refusal.
func staleTypes(file string, ks api.KindsReply) {
	p := filepath.Join(filepath.Dir(file), "kinds.d.ts")
	b, err := authoring.ReadRegular(p, authoring.DefaultLimits.ReadBytes)
	if err != nil {
		return
	}
	if authoring.TypesHash(string(b)) != authoring.TypesHash(authoring.Types(ks.Tenant, ks.Kinds)) {
		fmt.Fprintf(Err, "note: %s was generated from other kinds; run nextgen types\n", p)
	}
}

// planSource is Plan for a source file.
func planSource(wf writeFlags) int {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	start := time.Now()
	ev, code, ok := evaluateSource(c, *wf.file, *wf.tenant, false, *wf.evalTime, *wf.evalMemory)
	if !ok {
		return code
	}
	cx, cancel := ctx()
	defer cancel()
	pl, err := c.Plan(cx, admission.PlanRequest{Tenant: TenantPath(*wf.tenant), Changeset: ev.changeset(false)})
	if err != nil {
		return fail(ev.withPositions(err))
	}
	rs := pl.Rejections
	pl.Rejections = nil
	PrintPlan(Out, TenantPath(*wf.tenant), pl)
	if len(rs) > 0 {
		fmt.Fprintln(Out, ev.rejections(rs))
	}
	timing(*wf.timing, start)
	if len(rs) > 0 {
		return ExitRejected
	}
	return ExitOK
}

// applySource is Apply for a source file: req holds the tenant and the request's identity.
func applySource(wf writeFlags, req admission.ApplyRequest) int {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	ev, code, ok := evaluateSource(c, *wf.file, *wf.tenant, false, *wf.evalTime, *wf.evalMemory)
	if !ok {
		return code
	}
	cs := ev.changeset(true)
	req.Changeset = &cs
	return send(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) {
		res, err := c.Apply(ctx, req)
		return res, ev.withPositions(err)
	})
}

// approveSource is Approve for a source file.
func approveSource(wf writeFlags, req admission.ApproveRequest) int {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	ev, code, ok := evaluateSource(c, *wf.file, *wf.tenant, false, *wf.evalTime, *wf.evalMemory)
	if !ok {
		return code
	}
	req.Changeset = ev.changeset(true)
	return send(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) {
		res, err := c.Approve(ctx, req)
		return res, ev.withPositions(err)
	})
}

const TypesUsage = "types --tenant T [--out DIR]"

// Types writes DIR/kinds.d.ts from the kinds the tenant sees, and DIR/tsconfig.json when DIR
// has none. Neither is meant to be committed: the tool writes the declarations, never a person.
func Types(args []string) int {
	fs := flag.NewFlagSet("types", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	out := fs.String("out", ".", "the folder to write kinds.d.ts in")
	cf := connFlags(fs)
	if pos, err := Parse(fs, args); err != nil || len(pos) > 0 || *tenant == "" {
		return usageErr("types", "usage: "+TypesUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	ks, err := c.Kinds(cx, TenantPath(*tenant))
	if err != nil {
		return fail(err)
	}
	if err := os.MkdirAll(*out, 0o755); err != nil {
		return fail(err)
	}
	p := filepath.Join(*out, "kinds.d.ts")
	if err := os.WriteFile(p, []byte(authoring.Types(ks.Tenant, ks.Kinds)), 0o644); err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "wrote %s: %d kinds as %s sees them, read at index %s\n", p, len(ks.Kinds), ks.Tenant, ks.Index)
	tc := filepath.Join(*out, "tsconfig.json")
	if _, err := os.Stat(tc); errors.Is(err, os.ErrNotExist) {
		if err := os.WriteFile(tc, []byte(authoring.Tsconfig), 0o644); err != nil {
			return fail(err)
		}
		fmt.Fprintf(Out, "wrote %s\n", tc)
	}
	return ExitOK
}

const EvaluateUsage = "evaluate -f FILE.ts --tenant T [--json] [--eval-time D] [--eval-memory M]"

// Evaluate prints the changeset a source file evaluates to, as JSON that plan and apply take.
// With --json a refusal is printed as data too. `evaluate --child` is the evaluating process
// the tool starts for every evaluation (plans/stage5.md, slice 4): it takes its request on
// standard input and no other argument.
func Evaluate(args []string) int {
	if len(args) == 1 && args[0] == "--child" {
		return authoring.ServeChild(os.Stdin, os.Stdout)
	}
	fs := flag.NewFlagSet("evaluate", flag.ContinueOnError)
	file := fs.String("f", "", "the source file")
	tenant := fs.String("tenant", "", "the tenant's path, whose kinds the file is evaluated against")
	jsonOut := fs.Bool("json", false, "print refusals as JSON")
	evalTime, evalMemory := evalFlags(fs)
	cf := connFlags(fs)
	if pos, err := Parse(fs, args); err != nil || len(pos) > 0 || *file == "" || *tenant == "" {
		return usageErr("evaluate", "usage: "+EvaluateUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	ev, code, ok := evaluateSource(c, *file, *tenant, *jsonOut, *evalTime, *evalMemory)
	if !ok {
		return code
	}
	printSourceJSON(Out, ev.changeset(true))
	return ExitOK
}

// printSourceJSON prints v indented, without HTML escapes, so the same value prints the same bytes.
func printSourceJSON(w io.Writer, v any) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		fmt.Fprintln(Err, err)
		return
	}
	w.Write(b.Bytes())
}

package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// writeFlags are the flags plan, apply, approve and delete share.
type writeFlags struct {
	file, tenant, requestID, approval *string
	timing                            *bool
	evalTime, evalMemory              *string // the budget of a source file's evaluation: plan, apply and approve
	abandon                           *time.Duration
	conn                              conn
}

func newWriteFlags(fs *flag.FlagSet) writeFlags {
	return writeFlags{
		file:      fs.String("f", "", "the changeset, as JSON, or a TypeScript source file (.ts)"),
		tenant:    fs.String("tenant", "", "the tenant's path"),
		requestID: fs.String("request-id", "", "the request's identity, from nextgen id; a retry with it replays"),
		approval:  fs.String("approval", "", "apply the changeset this approval holds"),
		timing:    fs.Bool("timing", false, "print the request's time"),
		abandon:   fs.Duration("abandon-after", 0, "drop the connection after this long, as a client that goes away (a test of disconnects)"),
		conn:      connFlags(fs),
	}
}

// credErr is a failed credential lookup met while parsing: printed as itself, not as usage.
type credErr struct{ error }

// parse is Parse, then fills an empty --tenant from the credential found
// (first-fifteen-minutes.md, slice 3).
func (wf writeFlags) parse(fs *flag.FlagSet, args []string) ([]string, error) {
	pos, err := Parse(fs, args)
	if err == nil {
		if cerr := wf.conn.defaultTenant(wf.tenant); cerr != nil {
			return pos, credErr{cerr}
		}
	}
	return pos, err
}

// usage prints a failed credential lookup as it is, and anything else as the command's usage.
func (wf writeFlags) usage(name string, err error, msg string) int {
	if ce, ok := err.(credErr); ok {
		return fail(ce.error)
	}
	return usageErr(name, msg)
}

func readChangeset(path string) (admission.Changeset, error) {
	var cs admission.Changeset
	b, err := os.ReadFile(path)
	if err != nil {
		return cs, err
	}
	if err := json.Unmarshal(b, &cs); err != nil {
		return cs, fmt.Errorf("%s is not a changeset: %v", path, err)
	}
	return cs, nil
}

// readSourced reads a changeset and marks each change with the file and the line it starts
// on, which the row keeps as its source.
func readSourced(path string) (admission.Changeset, error) {
	cs, err := readChangeset(path)
	if err != nil {
		return cs, err
	}
	b, _ := os.ReadFile(path)
	lines := changeLines(b)
	for i := range cs.Changes {
		if i < len(lines) {
			cs.Changes[i].Source = &entry.Source{Path: path, Line: lines[i]}
		}
	}
	return cs, nil
}

// changeLines finds the line each element of the top-level "changes" array starts on.
func changeLines(b []byte) []int {
	dec := json.NewDecoder(bytes.NewReader(b))
	lineAt := func(off int64) int {
		for off < int64(len(b)) && strings.ContainsRune(" \t\r\n,:", rune(b[off])) {
			off++
		}
		return bytes.Count(b[:off], []byte("\n")) + 1
	}
	if t, err := dec.Token(); err != nil || t != json.Delim('{') {
		return nil
	}
	for dec.More() {
		k, err := dec.Token()
		if err != nil {
			return nil
		}
		if k != "changes" {
			var skip json.RawMessage
			if dec.Decode(&skip) != nil {
				return nil
			}
			continue
		}
		if t, err := dec.Token(); err != nil || t != json.Delim('[') {
			return nil
		}
		var out []int
		for dec.More() {
			out = append(out, lineAt(dec.InputOffset()))
			var skip json.RawMessage
			if dec.Decode(&skip) != nil {
				return out
			}
		}
		return out
	}
	return nil
}

func parseID(s, what string) (ident.ID, error) {
	if s == "" {
		return ident.ID{}, nil
	}
	id, err := ident.Parse(s)
	if err != nil {
		return id, fmt.Errorf("--%s: %v", what, err)
	}
	return id, nil
}

// Plan prints what a changeset would do, and its rejections. It exits 2 if there are any.
func Plan(args []string) int {
	fs := flag.NewFlagSet("plan", flag.ContinueOnError)
	wf := newWriteFlags(fs)
	wf.evalTime, wf.evalMemory = evalFlags(fs)
	if _, err := wf.parse(fs, args); err != nil || *wf.file == "" || *wf.tenant == "" {
		return wf.usage("plan", err, "usage: plan -f FILE --tenant T (apply -f FILE --tenant T --plan prints the same)")
	}
	return planOnly(wf)
}

// planOnly is plan once its flags are read: what plan -f and apply --plan print, and their exit
// status. It writes nothing.
func planOnly(wf writeFlags) int {
	if isSource(*wf.file) {
		return planSource(wf)
	}
	cs, err := readChangeset(*wf.file)
	if err != nil {
		return fail(err)
	}
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	start := time.Now()
	pl, err := c.Plan(cx, admission.PlanRequest{Tenant: TenantPath(*wf.tenant), Changeset: cs})
	if err != nil {
		return fail(err)
	}
	PrintPlan(Out, TenantPath(*wf.tenant), pl)
	timing(*wf.timing, start)
	if len(pl.Rejections) > 0 {
		return ExitRejected
	}
	return ExitOK
}

func PrintPlan(w io.Writer, tenant string, pl admission.Plan) {
	fmt.Fprintf(w, "plan for %s, read at index %s\n", tenant, pl.ReadAt)
	for _, o := range pl.Objects {
		switch o.Op {
		case "insert":
			fmt.Fprintf(w, "+ %s %s (new)\n", o.Kind, o.Name)
		case "update":
			fmt.Fprintf(w, "~ %s %s %s\n", o.Kind, o.Name, o.ID)
		case "retire":
			fmt.Fprintf(w, "- %s %s %s\n", o.Kind, o.Name, o.ID)
		default:
			fmt.Fprintf(w, "= %s %s %s (unchanged)\n", o.Kind, o.Name, o.ID)
		}
		for _, d := range o.Derives {
			fmt.Fprintf(w, "    %s\n", d)
		}
		for _, f := range o.Fields {
			effect := ""
			if f.Effect != "" {
				effect = "    " + f.Effect
			}
			switch {
			case f.Default:
				effect += "    (default)"
			case len(f.DefaultIn) > 0:
				effect += "    (default " + strings.Join(f.DefaultIn, ", ") + ")"
			}
			var under []string // what the change is, under the field's line (imageLines, envLines)
			switch {
			case f.Old == nil:
				fmt.Fprintf(w, "    %s (field %d) = %s%s\n", f.Name, f.ID, Plain(f.New), effect)
			case o.Kind == "workload" && f.Name == "env":
				if sum, lines, ok := envLines(f.Old, f.New); ok {
					fmt.Fprintf(w, "    %s (field %d): %s%s\n", f.Name, f.ID, sum, effect)
					under = lines
					break
				}
				fmt.Fprintf(w, "    %s (field %d): %s -> %s%s\n", f.Name, f.ID, Plain(f.Old), Plain(f.New), effect)
			default:
				fmt.Fprintf(w, "    %s (field %d): %s -> %s%s\n", f.Name, f.ID, Plain(f.Old), Plain(f.New), effect)
				if o.Kind == "workload" && f.Name == "image" {
					under = imageLines(f.Old, f.New)
				}
			}
			for _, e := range append(under, f.Elements...) {
				fmt.Fprintf(w, "      %s\n", e)
			}
		}
	}
	for _, m := range pl.Migrations {
		how := "tables of its own"
		if m.Extends {
			how = fmt.Sprintf("extends revision %d's tables", m.From)
		}
		fmt.Fprintf(w, "migration of kind %s: revision %d -> %d, %s\n", m.Kind, m.From, m.To, how)
		for _, l := range m.Lines {
			fmt.Fprintf(w, "    %s\n", l)
		}
		for _, tr := range m.Tenants {
			fmt.Fprintf(w, "  tenant %s: %d objects rewritten\n", tr.Tenant, len(tr.Objects))
			for _, o := range tr.Objects {
				st := ""
				if o.Retiring {
					st = ", retiring"
				}
				fmt.Fprintf(w, "    %s %s %s (writer %s%s): %s\n", m.Kind, o.Name, o.ID, o.Writer, st, strings.Join(o.Changes, "; "))
			}
		}
		for _, x := range m.Told {
			fmt.Fprintf(w, "  %s\n", x)
		}
		if m.Checked > 0 {
			fmt.Fprintf(w, "  %d objects checked against revision %d\n", m.Checked, m.To)
		}
		fmt.Fprintf(w, "  %d objects rewritten\n", m.Rewritten)
		if m.Limit > 0 {
			fmt.Fprintf(w, "  entry size %d bytes, of a migration limit of %d\n", m.EntryBytes, m.Limit)
		}
	}
	for _, x := range pl.Warnings {
		fmt.Fprintln(w, x)
	}
	// A delete that is accepted and waits: what for (plans/controllers.md, slice 1).
	for _, x := range pl.Waits {
		fmt.Fprintln(w, x)
	}
	if len(pl.References) > 0 {
		fmt.Fprintln(w, "references")
		for _, r := range pl.References {
			fmt.Fprintf(w, "  %s\n", r)
		}
	}
	if pl.DiffHash != "" {
		fmt.Fprintf(w, "diff %s\n", pl.DiffHash)
	}
	for _, r := range pl.Rejections {
		fmt.Fprintln(w, r)
	}
}

// Apply admits a changeset, or an approved one with --approval.
func Apply(args []string) int {
	fs := flag.NewFlagSet("apply", flag.ContinueOnError)
	wf := newWriteFlags(fs)
	wf.evalTime, wf.evalMemory = evalFlags(fs)
	waitF := fs.Bool("wait", false, "wait for each outcome, as when standard output is a terminal")
	noWait := fs.Bool("no-wait", false, "return at the commit, as when standard output is not a terminal")
	planF := fs.Bool("plan", false, "print what nextgen plan -f FILE prints with the same arguments, exit as it does, and write nothing")
	recov := fs.Bool("recover", false, "a saved file applied to a fresh store: each backed-up volume is made from its newest backup, and each workload --run does not name is held (recover.go)")
	var run runNames
	fs.Var(&run, "run", "with --recover, a workload that starts; once for each")
	const use = "usage:apply -f FILE --tenant T [--request-id ID] [--wait|--no-wait] [--recover [--run NAME]...] | apply -f FILE --tenant T --plan | apply --approval A --tenant T [--request-id ID] [--wait|--no-wait]; " + ApplyExits
	_, err := wf.parse(fs, args)
	if err == nil && *planF {
		// The plan alone, by plan -f's own code: the same output and the same exit.
		switch {
		case *waitF || *noWait:
			return usageErr("apply", "--plan writes nothing, so there is nothing to wait for: leave out --wait and --no-wait")
		case *recov || len(run) > 0:
			return usageErr("apply", "--plan does not take --recover or --run: apply --recover prints its plan before it writes")
		case *wf.approval != "":
			return usageErr("apply", "--plan takes -f FILE, not --approval: plan -f the file the approval was made from")
		case *wf.file == "" || *wf.tenant == "":
			return usageErr("apply", "usage: apply -f FILE --tenant T --plan")
		}
		return planOnly(wf)
	}
	if err != nil || *wf.tenant == "" || (*wf.file == "") == (*wf.approval == "") ||
		(*recov && (*wf.file == "" || isSource(*wf.file))) || (len(run) > 0 && !*recov) {
		return wf.usage("apply", err, use+"; --recover reads a changeset as JSON (nextgen evaluate prints a source file's)")
	}
	wait, err := waitChosen(*waitF, *noWait)
	if err != nil {
		return usageErr("apply", err.Error()+"; "+use)
	}
	req := admission.ApplyRequest{Tenant: TenantPath(*wf.tenant)}
	if req.RequestID, err = parseID(*wf.requestID, "request-id"); err != nil {
		return usageErr("apply", err.Error())
	}
	if req.Approval, err = parseID(*wf.approval, "approval"); err != nil {
		return usageErr("apply", err.Error())
	}
	if *wf.file != "" && isSource(*wf.file) {
		if wait {
			return applySourceAndWait(wf, req)
		}
		return applySource(wf, req)
	}
	if *wf.file != "" {
		cs, err := readSourced(*wf.file)
		if err != nil {
			return fail(err)
		}
		if *recov {
			lines, err := recoverRewrite(&cs, run, *wf.file)
			if err != nil {
				return usageErr("apply", err.Error())
			}
			for _, l := range lines {
				fmt.Fprintln(Out, l)
			}
			if !wait { // the wait plans first itself
				if code, ok := planShown(wf, cs); !ok {
					return code
				}
			}
		}
		req.Changeset = &cs
	}
	call := func(ctx context.Context, c clientAPI) (admission.Result, error) { return c.Apply(ctx, req) }
	if !wait {
		return send(wf, call)
	}
	return sendAndWait(wf, req.Changeset, call)
}

// sendAndWait is apply with the wait (first-fifteen-minutes.md, slice 8): the plan when there
// is a changeset to plan, the commit, then the outcomes (applywait.go).
func sendAndWait(wf writeFlags, cs *admission.Changeset, call func(context.Context, clientAPI) (admission.Result, error)) int {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err)
	}
	var pl planned
	if cs != nil {
		plain := *cs
		plain.Changes = append([]admission.Change(nil), cs.Changes...)
		for i := range plain.Changes {
			plain.Changes[i].Source = nil
		}
		var stopped bool
		if pl, stopped = planFirst(c, *wf.tenant, plain); stopped {
			return 130
		}
	}
	res, code, ok := commit(wf, call)
	if !ok {
		return code
	}
	return waitOutcomes(c, *wf.tenant, res, pl)
}

// Delete retires one object: a changeset with one delete.
func Delete(args []string) int {
	fs := flag.NewFlagSet("delete", flag.ContinueOnError)
	wf := newWriteFlags(fs)
	pos, err := wf.parse(fs, args)
	if err != nil || len(pos) != 2 || *wf.tenant == "" {
		return wf.usage("delete", err, "usage:delete KIND NAME --tenant T [--request-id ID]")
	}
	req := admission.ApplyRequest{Tenant: TenantPath(*wf.tenant),
		Changeset: &admission.Changeset{Changes: []admission.Change{{Op: "delete", Kind: pos[0], Name: pos[1]}}}}
	if req.RequestID, err = parseID(*wf.requestID, "request-id"); err != nil {
		return usageErr("delete", err.Error())
	}
	return send(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) { return c.Apply(ctx, req) })
}

// Approve records an approval of a changeset's diff, to apply later with --approval.
func Approve(args []string) int {
	fs := flag.NewFlagSet("approve", flag.ContinueOnError)
	wf := newWriteFlags(fs)
	wf.evalTime, wf.evalMemory = evalFlags(fs)
	forP := fs.String("for", "", "the person the approval is for, who alone applies it (default: the approver)")
	if _, err := wf.parse(fs, args); err != nil || *wf.file == "" || *wf.tenant == "" {
		return wf.usage("approve", err, "usage:approve -f FILE --tenant T [--for PERSON] [--request-id ID]")
	}
	if isSource(*wf.file) {
		req := admission.ApproveRequest{Tenant: TenantPath(*wf.tenant), For: *forP}
		var err error
		if req.RequestID, err = parseID(*wf.requestID, "request-id"); err != nil {
			return usageErr("approve", err.Error())
		}
		return approveSource(wf, req)
	}
	cs, err := readChangeset(*wf.file)
	if err != nil {
		return fail(err)
	}
	req := admission.ApproveRequest{Tenant: TenantPath(*wf.tenant), Changeset: cs, For: *forP}
	if req.RequestID, err = parseID(*wf.requestID, "request-id"); err != nil {
		return usageErr("approve", err.Error())
	}
	return send(wf, func(ctx context.Context, c clientAPI) (admission.Result, error) { return c.Approve(ctx, req) })
}

type clientAPI interface {
	Apply(ctx context.Context, r admission.ApplyRequest) (admission.Result, error)
	Approve(ctx context.Context, r admission.ApproveRequest) (admission.Result, error)
}

// send runs one write and prints its result.
func send(wf writeFlags, call func(context.Context, clientAPI) (admission.Result, error)) int {
	_, code, _ := commit(wf, call)
	return code
}

// commit runs one write and prints its result; ok says it was written, replayed or unchanged.
func commit(wf writeFlags, call func(context.Context, clientAPI) (admission.Result, error)) (admission.Result, int, bool) {
	c, err := wf.conn.client()
	if err != nil {
		return admission.Result{}, fail(err), false
	}
	ctx := context.Background()
	if *wf.abandon > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, *wf.abandon)
		defer cancel()
	}
	start := time.Now()
	res, err := call(ctx, c)
	if err != nil {
		code := fail(err)
		timing(*wf.timing, start)
		return res, code, false
	}
	PrintResult(Out, res)
	timing(*wf.timing, start)
	return res, ExitOK, true
}

func PrintResult(w io.Writer, r admission.Result) {
	switch {
	case r.Unchanged:
		fmt.Fprintln(w, "unchanged: nothing to propose")
	case r.Replayed:
		fmt.Fprintf(w, "replayed: the stored reply of index %s\n", r.Index)
	default:
		fmt.Fprintf(w, "committed at index %s\n", r.Index)
	}
	if !r.Approval.IsZero() {
		fmt.Fprintf(w, "approval %s\n", r.Approval)
	}
	if !r.Changeset.IsZero() {
		fmt.Fprintf(w, "changeset %s, %s\n", r.Changeset, plural(r.Outcomes, "outcome"))
	}
	for _, o := range r.Objects {
		fmt.Fprintf(w, "  %s %s %s %s rev %s\n", o.Op, o.Kind, o.Name, o.ID, o.Rev)
	}
	if r.Rewritten > 0 {
		fmt.Fprintf(w, "%d objects rewritten into the kind's new revision, with no outcome each\n", r.Rewritten)
	}
	for _, x := range r.Warnings {
		fmt.Fprintln(w, x)
	}
	for _, x := range r.Waits {
		fmt.Fprintln(w, x)
	}
}

func timing(on bool, start time.Time) {
	if on {
		fmt.Fprintf(Out, "timing: %.1f ms\n", float64(time.Since(start).Microseconds())/1000)
	}
}

// Plain prints JSON without the HTML escapes encoding/json adds (\u0026 for &, and so on).
// imageLines say what a change of a workload's image is (plans/one-application.md, slice U,
// decision 9): the old and the new digest on lines of their own, and for a reference by tag,
// which names no digest, what that costs. Nothing records which image a tag gave: the node
// pulls what the tag names when an instance starts, and only its report says what that was.
func imageLines(old, new json.RawMessage) []string {
	var o, n string
	if json.Unmarshal(old, &o) != nil || json.Unmarshal(new, &n) != nil {
		return nil
	}
	tagged := false
	side := func(which, ref string) string {
		if _, d, ok := strings.Cut(ref, "@"); ok {
			return which + " digest " + d
		}
		tagged = true
		return which + " digest none: by tag " + imageTag(ref)
	}
	out := []string{side("old", o), side("new", n)}
	if tagged {
		out = append(out, "by tag: nothing records which image ran; the node pulls what the tag names when an instance starts. Name the image NAME@sha256:... to fix it")
	}
	return out
}

// imageTag is a reference's tag: "latest" when it names none.
func imageTag(ref string) string {
	last := ref[strings.LastIndex(ref, "/")+1:]
	if _, t, ok := strings.Cut(last, ":"); ok {
		return t
	}
	return "latest"
}

// envLines say what a change of a workload's environment is: a count, and one line for each
// value added, removed or changed, so one changed value is not the whole map printed twice. ok
// is false when each side holds one value at most, which the field's own line shows whole.
func envLines(old, new json.RawMessage) (sum string, lines []string, ok bool) {
	var o, n map[string]string
	if json.Unmarshal(old, &o) != nil || json.Unmarshal(new, &n) != nil || len(o) <= 1 && len(n) <= 1 {
		return "", nil, false
	}
	q := func(s string) string {
		b, _ := json.Marshal(s)
		return Plain(b)
	}
	keys := map[string]bool{}
	for k := range o {
		keys[k] = true
	}
	for k := range n {
		keys[k] = true
	}
	for _, k := range slices.Sorted(maps.Keys(keys)) {
		ov, inOld := o[k]
		nv, inNew := n[k]
		switch {
		case !inOld:
			lines = append(lines, fmt.Sprintf("%s added: %s", k, q(nv)))
		case !inNew:
			lines = append(lines, fmt.Sprintf("%s removed: was %s", k, q(ov)))
		case ov != nv:
			lines = append(lines, fmt.Sprintf("%s: %s -> %s", k, q(ov), q(nv)))
		}
	}
	return fmt.Sprintf("%s -> %s, %d changed", plural(len(o), "value"), plural(len(n), "value"), len(lines)), lines, true
}

func Plain(raw json.RawMessage) string {
	if !bytes.Contains(raw, []byte(`\u00`)) {
		return string(raw)
	}
	var v any
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	if d.Decode(&v) != nil {
		return string(raw)
	}
	var b bytes.Buffer
	e := json.NewEncoder(&b)
	e.SetEscapeHTML(false)
	if e.Encode(v) != nil {
		return string(raw)
	}
	return strings.TrimSpace(b.String())
}

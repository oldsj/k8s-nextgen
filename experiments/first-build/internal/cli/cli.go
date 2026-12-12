// Package cli holds the command-line tool's client commands. Each returns the process's exit
// code: 0 ok, 1 error, 2 rejected, 3 over its share, 4 connection lost; apply's wait adds 5 and 6
// (applywait.go, ApplyExits).
package cli

import (
	"cmp"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"text/tabwriter"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/restore"
)

const (
	ExitOK         = 0
	ExitError      = 1
	ExitRejected   = 2
	ExitOverShare  = 3
	ExitConnection = 4
)

// Out and Err are where commands print.
var (
	Out io.Writer = os.Stdout
	Err io.Writer = os.Stderr
)

// Parse parses flags and positional arguments in any order, as the plan writes commands
// ("get workload web --tenant demo --field id").
func Parse(fs *flag.FlagSet, args []string) ([]string, error) {
	fs.SetOutput(io.Discard)
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos, nil
		}
		if args[0] == "--" {
			return append(pos, args[1:]...), nil
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

// conn holds the flags every client command takes. Where the token and the server come from
// is credential.go's lookup.
type conn struct {
	dir, server, authority *string
	tokenGiven             *bool
	res                    *resolved
}

func connFlags(fs *flag.FlagSet) conn {
	given := new(bool)
	// --token is still parsed, so that it is refused by name and its value is never echoed
	// back as an unknown argument (plans/two-tenants.md, decision 7).
	fs.Func("token", "refused: give the token in a credential file (NEXTGEN_CREDENTIAL), in NEXTGEN_TOKEN, or in the default credential file", func(string) error {
		*given = true
		return nil
	})
	return conn{
		dir:        fs.String("dir", "", "the server's directory; its nextgen.addr names the server"),
		server:     fs.String("server", "", "the server's URL: https://IP:PORT with --authority, or http:// to a loopback IP"),
		authority:  fs.String("authority", "", "the cluster's authority pin, sha256:HEX[,sha256:HEX], as `nextgen authority --dir DIR` prints it (default $NEXTGEN_AUTHORITY); https:// needs it"),
		tokenGiven: given,
		res:        &resolved{},
	}
}

func (c conn) client() (*api.Client, error) {
	r, err := c.resolve()
	if err != nil {
		return nil, err
	}
	return api.Dial(r.dir, r.server, r.token, r.pins)
}

// defaultTenant fills an empty --tenant with the tenant of the credential found, when it is
// known (first-fifteen-minutes.md, slice 3: a first-day command names no tenant). A lookup
// that fails is returned, so that a person with no credential is told that, not the usage.
func (c conn) defaultTenant(t *string) error {
	if *t != "" {
		return nil
	}
	r, err := c.resolve()
	if err != nil {
		return err
	}
	*t = r.tenant
	return nil
}

// fail prints err and returns its exit code.
func fail(err error) int {
	fmt.Fprintln(Err, err)
	var se *api.StatusError
	switch {
	case errors.Is(err, api.ErrConnection):
		return ExitConnection
	case errors.As(err, &se) && se.Code == 429:
		return ExitOverShare
	case errors.As(err, &se) && (se.Code == 409 || se.Code == 403 || se.Code == 401 || se.Code == 422):
		return ExitRejected
	}
	return ExitError
}

func usageErr(name, msg string) int {
	fmt.Fprintf(Err, "nextgen %s: %s\n", name, msg)
	return ExitError
}

func ctx() (context.Context, context.CancelFunc) {
	return signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
}

// Get prints one object, or one of its values with --field.
func Get(args []string) int {
	fs := flag.NewFlagSet("get", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path, root/... (a bare name is under root)")
	field := fs.String("field", "", "print this value alone: a field's name, or id, writer, writer_id, source, rev, index, kind_rev, changeset, state")
	id := fs.String("id", "", "the object's identity")
	at := fs.String("at", "", "the object as of this log index (1.42, or 42 in the current generation) or commit time (RFC 3339)")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil {
		return usageErr("get", err.Error())
	}
	if *id == "" {
		if err := cf.defaultTenant(tenant); err != nil {
			return fail(err)
		}
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	var o api.Object
	switch {
	case *id != "" && len(pos) == 0:
		o, err = c.ObjectByID(cx, *id, *at)
	case *id == "" && len(pos) == 2:
		o, err = c.ObjectAt(cx, TenantPath(*tenant), pos[0], pos[1], *at)
	default:
		return usageErr("get", "usage: get KIND NAME --tenant T [--at INDEX|TIME] [--field F] | get --id ID [--at INDEX|TIME]")
	}
	if err != nil {
		return fail(err)
	}
	if *field != "" {
		if strings.HasSuffix(*field, ".resolved") && o.RefsUnknown != "" {
			// Never a guess: with the references at the read point not known, there is no
			// target to print, not "none" (decision 9).
			return fail(fmt.Errorf("%s %s: references not known: %s", o.Kind, o.Name, o.RefsUnknown))
		}
		v, ok := Value(o, *field)
		if !ok {
			return usageErr("get", fmt.Sprintf("%s %s has no field %q", o.Kind, o.Name, *field))
		}
		fmt.Fprintln(Out, v)
		return ExitOK
	}
	if o.ReadPoint != nil {
		fmt.Fprintln(Out, o.ReadPoint)
	}
	PrintObject(Out, o)
	return ExitOK
}

// TenantPath turns "demo" into "root/demo". A path that starts at root is kept.
func TenantPath(t string) string {
	if t == "" || t == "root" || strings.HasPrefix(t, "root/") {
		return t
	}
	return "root/" + t
}

// tenantPathOK checks a tenant path that starts at root: each name below the root follows the
// rule for an object's name, as a tenant's does, and there are at most 64 of them (the depth
// the store resolves). A path that can never name a tenant is refused here rather than left
// to wait at every enrolment.
func tenantPathOK(path string) error {
	parts := strings.Split(path, "/")
	if parts[0] != kinds.RootTenant {
		return fmt.Errorf("tenant %q: a path starts at root", path)
	}
	if len(parts)-1 > 64 {
		return fmt.Errorf("tenant %q: more than 64 tenants below the root", path)
	}
	for _, n := range parts[1:] {
		if !kinds.ValidName(n) {
			return fmt.Errorf("tenant %q: %q is not a tenant's name (lower-case letters, digits and '-', starting and ending with a letter or digit, at most 63)", path, n)
		}
	}
	return nil
}

// Value is one value of an object, as text.
func Value(o api.Object, name string) (string, bool) {
	switch name {
	case "id":
		return o.ID.String(), true
	case "writer":
		return o.Writer, true
	case "writer_id":
		return o.WriterID.String(), true
	case "source":
		if o.Source == "" {
			return "none", true
		}
		return o.Source, true
	case "rev":
		return o.Rev.String(), true
	case "index":
		return o.Index.String(), true
	case "kind_rev":
		return o.KindRev.String(), true
	case "changeset":
		if o.Changeset.IsZero() {
			return "none", true
		}
		return o.Changeset.String(), true
	case "state":
		return o.State, true
	case "tenant":
		return o.Tenant, true
	case "name":
		return o.Name, true
	}
	if field, ok := strings.CutSuffix(name, ".resolved"); ok {
		var out []string
		for _, r := range o.Refs {
			if r.Field != field {
				continue
			}
			if r.Withheld {
				out = append(out, "withheld")
			} else if r.Target.IsZero() {
				out = append(out, "unresolved")
			} else {
				out = append(out, r.Target.String())
			}
		}
		if len(out) == 0 {
			return "none", true
		}
		return strings.Join(out, " "), true
	}
	for _, f := range o.Fields {
		if f.Name == name {
			return strings.Trim(Plain(f.Value), `"`), true
		}
	}
	return "", false
}

func PrintObject(w io.Writer, o api.Object) {
	fmt.Fprintf(w, "%s %s in %s\n", o.Kind, o.Name, o.Tenant)
	fmt.Fprintf(w, "  id         %s\n", o.ID)
	fmt.Fprintf(w, "  kind       %s (kind revision %s)\n", o.KindID, o.KindRev)
	if o.KindRevNow != 0 {
		fmt.Fprintf(w, "  shape      kind revision %d, as it was written; the kind was at revision %d at this read point\n", o.KindRevN, o.KindRevNow)
	}
	fmt.Fprintf(w, "  rev        %s at index %s\n", o.Rev, o.Index)
	cs := "none"
	if !o.Changeset.IsZero() {
		cs = o.Changeset.String()
	}
	fmt.Fprintf(w, "  writer     %s, changeset %s\n", o.Writer, cs)
	fmt.Fprintf(w, "  state      %s\n", o.State)
	if o.Held != "" {
		fmt.Fprintf(w, "  held       %s\n", o.Held)
	}
	for _, h := range o.HeldBy {
		fmt.Fprintf(w, "  held by    %s\n", h)
	}
	if o.Describes != nil {
		fmt.Fprintf(w, "  describes  kind revision %d (%s)\n", o.Describes.N, o.Describes.ID)
	}
	if o.RefsUnknown != "" {
		fmt.Fprintf(w, "  references not known: %s\n", o.RefsUnknown)
	}
	if len(o.Refs) > 0 {
		fmt.Fprintln(w, "  references")
		for _, r := range o.Refs {
			to := "unresolved"
			switch {
			case !r.Target.IsZero():
				to = r.Target.String()
			case r.Withheld:
				to = "resolved (its identity is outside this token's scope)"
			}
			in := ""
			if r.Tenant != "" {
				in = " in " + r.Tenant
			}
			fmt.Fprintf(w, "    %s -> %s %s%s\n", kinds.RefAt(r.Field, r.Pos), r.Name, to, in)
		}
	}
	fmt.Fprintln(w, "  fields")
	for _, f := range o.Fields {
		if o.Kind == "kind" && f.Name == "fields" {
			printKindFields(w, f.Value)
			continue
		}
		fmt.Fprintf(w, "    %2d %-12s %s\n", f.ID, f.Name, Plain(f.Value))
	}
}

// printKindFields prints a kind's own fields, one per line, by identity.
func printKindFields(w io.Writer, raw json.RawMessage) {
	var fs []kinds.Field
	if err := json.Unmarshal(raw, &fs); err != nil {
		fmt.Fprintf(w, "    fields       %s\n", raw)
		return
	}
	fmt.Fprintf(w, "     3 fields       %d, by identity:\n", len(fs))
	for _, f := range fs {
		t := f.Type.Base
		if f.Type.Unit != "" {
			t += " (" + f.Type.Unit + ")"
		}
		if f.Type.Elem != nil {
			t += " of " + f.Type.Elem.Base
			if f.Type.Elem.Ref != "" {
				t += " " + f.Type.Elem.Ref
			}
			if subs := f.Type.Elem.Fields; len(subs) > 0 {
				var ss []string
				for _, s := range subs {
					ss = append(ss, fmt.Sprintf("%d %s %s", s.ID, s.Name, s.Type.Base))
				}
				t += " {" + strings.Join(ss, ", ") + "}"
			}
		}
		if f.Type.Ref != "" {
			t += " " + f.Type.Ref
		}
		var extra []string
		if f.Required {
			extra = append(extra, "required")
		}
		if f.Default != nil {
			d, _ := json.Marshal(f.Default)
			extra = append(extra, "default "+string(d))
		}
		if f.Indexed {
			extra = append(extra, "indexed")
		}
		extra = append(extra, "effect "+string(f.Effect))
		fmt.Fprintf(w, "       %2d %-14s %s; %s\n", f.ID, f.Name, t, strings.Join(extra, ", "))
	}
}

// List prints one line per object, starting with its name.
func List(args []string) int {
	fs := flag.NewFlagSet("list", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	at := fs.String("at", "", "the objects as of this log index (1.42, or 42 in the current generation) or commit time (RFC 3339), each with its fields")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err == nil {
		if err := cf.defaultTenant(tenant); err != nil {
			return fail(err)
		}
	}
	if err != nil || len(pos) != 1 || *tenant == "" {
		return usageErr("list", "usage: list KIND --tenant T [--at INDEX|TIME]")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	objs, err := c.ObjectsAt(cx, TenantPath(*tenant), pos[0], *at)
	if err != nil {
		return fail(err)
	}
	if *at != "" && len(objs) > 0 {
		fmt.Fprintln(Out, objs[0].ReadPoint)
	}
	for _, o := range objs {
		extra := ""
		if o.Describes != nil {
			extra = fmt.Sprintf("  kind revision %d", o.Describes.N)
		}
		fmt.Fprintf(Out, "%s  %s  rev %s  %s  %s%s\n", o.Name, o.ID, o.Rev, o.Writer, o.State, extra)
		if *at != "" {
			for _, f := range o.Fields {
				fmt.Fprintf(Out, "    %s = %s\n", f.Name, Plain(f.Value))
			}
		}
	}
	return ExitOK
}

// Diff prints what changed between two read points, for one object or one tenant's declared
// objects, in the plan's form: + new, ~ changed with each field, - retired.
func Diff(args []string) int {
	fs := flag.NewFlagSet("diff", flag.ContinueOnError)
	from := fs.String("from", "", "the first read point: a log index (1.42, or 42) or a commit time (RFC 3339)")
	to := fs.String("to", "", "the second read point, at or after the first")
	id := fs.String("id", "", "one object's identity")
	tenant := fs.String("tenant", "", "a tenant's path: its own declared objects, not its children's")
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 0 || *from == "" || *to == "" || (*id == "") == (*tenant == "") {
		return usageErr("diff", "usage: diff --from A --to B (--id ID | --tenant T)")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	t := ""
	if *tenant != "" {
		t = TenantPath(*tenant)
	}
	d, err := c.Diff(cx, *from, *to, *id, t)
	if err != nil {
		return fail(err)
	}
	what := "object " + *id
	if d.Tenant != "" {
		what = "tenant " + d.Tenant
	}
	fmt.Fprintf(Out, "diff of %s from index %s (commit time %s) to index %s (commit time %s)\n", what, d.From.Index, d.From.Time, d.To.Index, d.To.Time)
	for _, o := range d.Objects {
		switch o.Op {
		case "insert":
			fmt.Fprintf(Out, "+ %s %s %s (new)\n", o.Kind, o.Name, o.ID)
		case "retire":
			fmt.Fprintf(Out, "- %s %s %s (retired)\n", o.Kind, o.Name, o.ID)
		case "update":
			if o.FromRev != 0 {
				fmt.Fprintf(Out, "~ %s %s %s (kind revision %d -> %d)\n", o.Kind, o.Name, o.ID, o.FromRev, o.ToRev)
			} else {
				fmt.Fprintf(Out, "~ %s %s %s\n", o.Kind, o.Name, o.ID)
			}
		default:
			fmt.Fprintf(Out, "~ %s %s %s\n", o.Kind, o.Name, o.ID)
		}
		for _, f := range o.Fields {
			if f.Old != nil {
				old, nw := Plain(f.Old), Plain(f.New)
				if f.OldAbsent {
					old = "(absent)"
				}
				if f.NewAbsent {
					nw = "(absent)"
				}
				fmt.Fprintf(Out, "    %s (field %d): %s -> %s\n", f.Name, f.ID, old, nw)
			} else {
				fmt.Fprintf(Out, "    %s (field %d) = %s\n", f.Name, f.ID, Plain(f.New))
			}
		}
	}
	if len(d.Objects) == 0 {
		fmt.Fprintln(Out, "no changes")
	}
	return ExitOK
}

// History prints every revision of one object, oldest first.
func History(args []string) int {
	fs := flag.NewFlagSet("history", flag.ContinueOnError)
	id := fs.String("id", "", "the object's identity")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil || *id == "" {
		return usageErr("history", "usage: history --id ID")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	objs, err := c.History(cx, *id)
	if err != nil {
		return fail(err)
	}
	for _, o := range objs {
		if m := o.Migration; m != nil {
			// A migration's move: its own entry, applied by the kind change's actor, with the
			// object's writer kept.
			fmt.Fprintf(Out, "rev %s at index %s by the migration of kind %s to revision %d (changeset %s, applied by %s), writer %s kept, %s\n",
				o.Rev, o.Index, m.Kind, m.To, m.Changeset, m.By, o.Writer, o.State)
		} else {
			fmt.Fprintf(Out, "rev %s at index %s by %s, %s\n", o.Rev, o.Index, o.Writer, o.State)
		}
		for _, f := range o.Fields {
			fmt.Fprintf(Out, "  %s = %s\n", f.Name, Plain(f.Value))
		}
	}
	return ExitOK
}

// Changesets prints one line per changeset, with its outcome count and actor.
func Changesets(args []string) int {
	fs := flag.NewFlagSet("changesets", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil || *tenant == "" {
		return usageErr("changesets", "usage: changesets --tenant T")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	cs, err := c.Changesets(cx, TenantPath(*tenant))
	if err != nil {
		return fail(err)
	}
	for _, x := range cs {
		fmt.Fprintf(Out, "%s  index %s  %d changes  %d of %d outcomes  by %s\n", x.ID, x.Index, x.Changes, x.Outcomes, x.Changes, x.Actor)
	}
	return ExitOK
}

// Decisions prints controller decisions after a log index, one line each, in log order.
func Decisions(args []string) int {
	const usage = "usage: decisions --from INDEX [--tenant T] [--workload NAME | --target ID] [--kind K] [--controller C] [--count] [--cause]"
	fs := flag.NewFlagSet("decisions", flag.ContinueOnError)
	var q api.DecisionQuery
	fs.StringVar(&q.After, "from", "0", "print decisions after this log index: 57 (status --field last) or 1.57")
	fs.StringVar(&q.Tenant, "tenant", "", "only decisions about this tenant's objects")
	fs.StringVar(&q.Workload, "workload", "", "only decisions about this live workload (needs --tenant)")
	fs.StringVar(&q.Target, "target", "", "only decisions about the object with this identity")
	fs.StringVar(&q.Kind, "kind", "", "only decisions that write a row of this kind")
	fs.StringVar(&q.Controller, "controller", "", "only this controller's decisions, as controller:instances")
	count := fs.Bool("count", false, "print the number of decisions alone")
	withCause := fs.Bool("cause", false, "print each decision's cause on a line below it: its trigger, the index it read at, its declaration's revision")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil || (q.Workload != "" && q.Tenant == "") {
		return usageErr("decisions", usage)
	}
	if q.Tenant != "" {
		q.Tenant = TenantPath(q.Tenant)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	ds, err := c.Decisions(cx, q)
	if err != nil {
		return fail(err)
	}
	if *count {
		fmt.Fprintln(Out, len(ds))
		return ExitOK
	}
	for _, d := range ds {
		fmt.Fprintln(Out, d)
		if *withCause {
			c := d.Cause
			if c == "" {
				c = "none recorded"
			}
			fmt.Fprintf(Out, "    cause: %s\n", c)
		}
	}
	return ExitOK
}

// Subscribe prints each change as it is applied, until interrupted.
func Subscribe(args []string) int {
	fs := flag.NewFlagSet("subscribe", flag.ContinueOnError)
	from := fs.String("from", "1.0", "print changes after this log index")
	kind := fs.String("kind", "", "only this kind")
	tenant := fs.String("tenant", "", "only this tenant")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("subscribe", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	t := ""
	if *tenant != "" {
		t = TenantPath(*tenant)
	}
	err = c.Subscribe(cx, *from, *kind, t, func(ch api.Change) bool {
		fmt.Fprintf(Out, "%s %s %s %s in %s rev %s\n", ch.Index, ch.Op, ch.Object.Kind, ch.Object.Name, ch.Object.Tenant, ch.Object.Rev)
		return true
	})
	if err != nil && cx.Err() == nil {
		return fail(err)
	}
	return ExitOK
}

// Status prints the server's figures, or one alone with --field.
func Status(args []string) int {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	field := fs.String("field", "", "print this figure's value alone")
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("status", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	figs, err := c.Status(cx)
	if err != nil {
		return fail(err)
	}
	for _, f := range figs {
		if *field == "" {
			fmt.Fprintf(Out, "%-24s %v\n", f.Name, f.Value)
		} else if f.Name == *field {
			fmt.Fprintln(Out, f.Value)
			return ExitOK
		}
	}
	if *field != "" {
		return usageErr("status", fmt.Sprintf("no figure %q", *field))
	}
	return ExitOK
}

// Snapshot asks the server for a log snapshot and prints its index.
func Snapshot(args []string) int {
	fs := flag.NewFlagSet("snapshot", flag.ContinueOnError)
	cf := connFlags(fs)
	if _, err := Parse(fs, args); err != nil {
		return usageErr("snapshot", err.Error())
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	r, err := c.Snapshot(cx)
	if err != nil {
		return fail(err)
	}
	fmt.Fprintf(Out, "snapshot at index %d\n", r.Index.I)
	return ExitOK
}

// ID prints one new identity, for a request ID.
func ID(args []string) int {
	fmt.Fprintln(Out, ident.New())
	return ExitOK
}

// Token adds a token to a token file and prints it, alone, as its last line; or removes an
// actor's lines. Enrolment at the next start makes the store's actors and grants match.
func Token(args []string) int {
	if len(args) > 0 && args[0] == "remove" {
		return tokenRemove(args[1:])
	}
	if len(args) > 0 && args[0] == "list" {
		return tokenList(args[1:])
	}
	if len(args) == 0 || args[0] != "add" {
		return usageErr("token", "usage: token add --file F (--person P [--agent A] --role ROLE [--expires D] | --node NAME [--expires D]) | token list --file F | token remove --file F (--person P [--agent A] | --node NAME | --hash PREFIX)")
	}
	fs := flag.NewFlagSet("token add", flag.ContinueOnError)
	file := fs.String("file", "", "the token file (0600)")
	person := fs.String("person", "", "the person the token stands for")
	agent := fs.String("agent", "", "an agent acting for the person")
	node := fs.String("node", "", "a node agent's token, for this node; its role is node")
	dir := fs.String("dir", "", "the store's directory, to see whether the node was given as lost at a restore (default: looked for beside the token file and where install.sh puts it)")
	tenant := fs.String("tenant", "", "a person's roles hold on this tenant (default root). Below the root the token reads and writes, as its role allows, within that tenant and the ones below it, and nowhere else, whatever other tokens the person holds")
	out := fs.String("out", "", "write a credential file here (new, mode 0600: the server, its pin and the token) and print no token (plans/two-tenants.md, decision 7)")
	server := fs.String("server", "", "with --out: the server the credential is for (default: --dir's nextgen.addr, else the install's)")
	pin := fs.String("authority", "", "with --out and an https:// server: the cluster authority's pin, as `nextgen authority --dir DIR` prints it")
	expires := fs.String("expires", "", "a person's or an agent's token expires after this long: Ns, Nm, Nh or Nd, or never, which must be typed (default 90d; plans/two-tenants.md, decision 9). A node's token does not expire: with --node it is the time a first enrolment must happen within (default none; plans/second-node.md, decision 2)")
	var roles []string
	fs.Func("role", "a role: admin, or reader, which reads and writes nothing (repeatable)", func(s string) error {
		roles = append(roles, s)
		return nil
	})
	if _, err := Parse(fs, args[1:]); err != nil || *file == "" || (*person == "") == (*node == "") {
		return usageErr("token", "usage: token add --file F (--person P [--agent A] --role ROLE [--expires D] | --node NAME [--expires D]) [--out CREDENTIAL [--server URL] [--authority PIN]]")
	}
	var until, enrolBy time.Time
	switch {
	case *node != "" && *expires != "":
		// A node's token never expires; --expires on it is the time it must enrol a first key
		// within. Past it, it opens no session for a node with no recorded key.
		d, err := tokenLife(*expires)
		if err != nil {
			return usageErr("token", err.Error())
		}
		if d > 0 {
			enrolBy = time.Now().Add(d)
		}
	case *node == "":
		d, err := tokenLife(cmp.Or(*expires, "90d"))
		if err != nil {
			return usageErr("token", err.Error())
		}
		if d > 0 {
			until = time.Now().Add(d)
		}
	}
	var cred Credential
	if *out != "" {
		// Everything the file needs is checked before a line is added, so that a refusal
		// leaves no token behind.
		if _, err := os.Lstat(*out); err == nil {
			return fail(fmt.Errorf("%s is there already: a credential file is never overwritten. Remove it first, or give another --out", *out))
		}
		srv, err := credentialServer(*server, *dir)
		if err != nil {
			return usageErr("token", err.Error())
		}
		if strings.HasPrefix(srv, "https://") && *pin == "" {
			return usageErr("token", "--out for an https:// server needs --authority PIN: the file carries the pin, so that the token is sent only to that cluster")
		}
		cred = Credential{Server: srv, Authority: *pin}
	} else if *server != "" || *pin != "" {
		return usageErr("token", "--server and --authority go with --out")
	}
	if *node != "" && len(roles) == 0 {
		roles = []string{"node"}
	}
	p := authz.Principal{Person: *person, Agent: *agent, Node: *node, Roles: roles, Expires: until, EnrolBy: enrolBy}
	if *tenant != "" {
		p.Tenant = TenantPath(*tenant)
		if err := tenantPathOK(p.Tenant); err != nil {
			return usageErr("token", err.Error())
		}
	}
	if *node != "" {
		// A node given as lost at a restore: its lines from before the restore are refused by
		// the server, and a line added beside one would take its actor, which the restore
		// ended. They are removed first, so the new line is a new node's and the only one.
		at, where, asked := lostAt(*file, *dir, *node)
		if !at.IsZero() {
			if n, err := authz.LostNodeLines(*file, *node, at); err != nil {
				return fail(err)
			} else if n > 0 {
				k, err := authz.RemoveTokens(*file, authz.Principal{Node: *node})
				if err != nil {
					return fail(err)
				}
				fmt.Fprintf(Out, "removed %d line(s) of node %s first: the store at %s was restored at %s with %s given as lost, and its server refuses them. The token below enrols %s as a new node\n",
					k, *node, where, at.UTC().Format(time.RFC3339), *node, *node)
			}
		} else if !asked {
			// No store to ask, and the file already has a line for the node: if the node was
			// given as lost, the server refuses the old line and the new one beside it. Say so
			// here, where the person is, and not only in the server's log.
			if n, err := authz.LostNodeLines(*file, *node, time.Now().Add(time.Hour)); err != nil {
				return fail(err)
			} else if n > 0 {
				fmt.Fprintf(Out, "note: could not tell whether %s was given as lost at a restore: no store whose server reads %s was found, and the file already holds %d line(s) for %s. If it was, the server refuses the token below: run again with --dir D (the store's directory), or remove its old line first with nextgen token remove --file %s --node %s\n",
					*node, *file, n, *node, *file, *node)
			}
		}
	}
	tok, id, err := authz.AddToken(*file, p)
	if err != nil {
		return fail(err)
	}
	on := ""
	if p.Below() {
		on = " on " + p.Tenant + ", acting as its roles allow within that tenant and those below it only"
	}
	switch {
	case !until.IsZero():
		on += ", expires " + until.UTC().Format(authz.ShowTime)
	case !enrolBy.IsZero():
		on += ", to enrol by " + enrolBy.UTC().Format(authz.ShowTime) + " (a first enrolment after it is refused; a node enrolled by then keeps its sessions)"
	case *node == "":
		on += ", never expires"
	}
	if *out != "" {
		cred.Token, cred.Actor, cred.Roles, cred.Made = tok, p.Actor(), roles, madeNow()
		if !until.IsZero() {
			cred.Expires = until.UTC().Format(time.RFC3339Nano)
		}
		cred.Tenant = "root"
		if p.Below() {
			cred.Tenant = p.Tenant
		}
		if *node != "" {
			cred.Node, cred.Arch = *node, runtime.GOARCH
			if !enrolBy.IsZero() {
				cred.EnrolBy = enrolBy.UTC().Format(time.RFC3339)
			}
		}
		owner, err := writeCredential(*out, cred)
		if err != nil {
			return fail(fmt.Errorf("the token line for %s was added to %s, but %s could not be written: %v. Remove the line with nextgen token remove --file %s, then try again", p.Actor(), *file, *out, err, *file))
		}
		fmt.Fprintf(Out, "token for %s, actor %s, roles %v%s, for %s: written to %s (mode 0600%s); the token is in that file only, and the token file keeps its SHA-256. Use it with NEXTGEN_CREDENTIAL=%s, or save it as %s\n",
			p.Actor(), id, roles, on, cred.Server, *out, owner, *out, personCredentialPath())
		return ExitOK
	}
	fmt.Fprintf(Out, "token for %s, actor %s, roles %v%s (shown once; the file keeps its SHA-256):\n%s\n", p.Actor(), id, roles, on, tok)
	return ExitOK
}

// lostAt looks for a restored store whose server reads the token file and whose marker gives
// the node as lost, and returns the restore's time and the store's directory. It looks in dir
// if given, else beside the token file (DIR/tokens is the server's default), in a directory
// named server beside it, and where install.sh puts the store. A store counts when it is dir,
// when the token file is its DIR/tokens, or when its server recorded that it reads this file.
// The zero time means none was found: the add goes on as ever, and a server that refuses the
// new line says why in its log.
//
// asked says whether there was a store to ask: dir, if given and a directory, or a place
// looked in that holds a store (its state, a restore marker or the server's record of its
// token file) whose server reads this file. Without one the caller cannot tell a node that
// was never lost from one whose restored store is somewhere else, and says so.
func lostAt(file, dir, node string) (at time.Time, where string, asked bool) {
	abs, err := filepath.Abs(file)
	if err != nil {
		return time.Time{}, "", false
	}
	cands := []string{dir}
	if dir == "" {
		cands = []string{filepath.Dir(abs), filepath.Join(filepath.Dir(abs), "server"), "/var/lib/nextgen/server"}
	}
	for _, d := range cands {
		reads := dir != "" || abs == filepath.Join(d, "tokens") || restore.RecordedTokens(d) == abs
		m, err := restore.ReadMarker(d)
		if err != nil || !reads {
			continue
		}
		if m != nil && slices.Contains(m.NodesLost, node) {
			return m.At, d, true
		}
		if dir != "" {
			if st, err := os.Stat(d); err == nil && st.IsDir() {
				asked = true
			}
			continue
		}
		_, serr := os.Stat(filepath.Join(d, "state.db"))
		if m != nil || serr == nil || restore.RecordedTokens(d) != "" {
			asked = true
		}
	}
	return time.Time{}, "", asked
}

// tokenLife reads --expires: Ns, Nm, Nh or Nd (a Go duration is taken too), or never, which
// is 0.
func tokenLife(s string) (time.Duration, error) {
	if s == "never" {
		return 0, nil
	}
	d, err := time.ParseDuration(s)
	if n, ok := strings.CutSuffix(s, "d"); ok {
		var days int
		if _, serr := fmt.Sscanf(n, "%d", &days); serr == nil && fmt.Sprint(days) == n {
			d, err = time.Duration(days)*24*time.Hour, nil
		}
	}
	if err != nil || d <= 0 {
		return 0, fmt.Errorf("--expires %q: give how long the token lasts, such as 3s, 12h or 90d, or never", s)
	}
	return d, nil
}

// tokenList prints each line of a token file: the first digits of its token's SHA-256, its
// actor, tenant, roles, when it was added and when it expires. The file holds no token, and
// none is printed (plans/two-tenants.md, decision 9).
func tokenList(args []string) int {
	fs := flag.NewFlagSet("token list", flag.ContinueOnError)
	file := fs.String("file", "", "the token file")
	if _, err := Parse(fs, args); err != nil || *file == "" {
		return usageErr("token", "usage: token list --file F")
	}
	lines, err := authz.FileLines(*file)
	if err != nil {
		return fail(err)
	}
	now := time.Now()
	show := func(s string) string {
		if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
			return t.UTC().Format(authz.ShowTime)
		}
		return cmp.Or(s, "-")
	}
	w := tabwriter.NewWriter(Out, 0, 0, 2, ' ', 0)
	fmt.Fprintln(w, "HASH\tTYPE\tACTOR\tTENANT\tROLES\tADDED\tEXPIRES")
	for _, l := range lines {
		actor := l.Name
		if l.Type == "agent" {
			actor = l.Person + " via " + l.Name
		}
		exp := "never"
		if l.Expires != "" {
			exp = show(l.Expires)
			if l.Expired(now) {
				exp += " (expired)"
			}
		}
		if l.EnrolBy != "" {
			exp += ", enrol by " + show(l.EnrolBy)
			if t, err := time.Parse(time.RFC3339Nano, l.EnrolBy); err == nil && !now.Before(t) {
				exp += " (passed)"
			}
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", hex.EncodeToString(l.Hash[:])[:authz.HashPrefixLen], l.Type, actor,
			cmp.Or(l.Tenant, "root"), strings.Join(l.Roles, ","), show(l.Added), exp)
	}
	w.Flush()
	fmt.Fprintf(Out, "%d line(s) in %s; remove one with nextgen token remove --file %s --hash HASH\n", len(lines), *file, *file)
	return ExitOK
}

func tokenRemove(args []string) int {
	fs := flag.NewFlagSet("token remove", flag.ContinueOnError)
	file := fs.String("file", "", "the token file")
	person := fs.String("person", "", "remove the person's own tokens, or with --agent their agent's")
	agent := fs.String("agent", "", "an agent acting for the person")
	node := fs.String("node", "", "remove a node agent's tokens")
	hash := fs.String("hash", "", "remove the one line whose token's SHA-256 starts so (at least 8 hex digits, as token list shows them); the actor's other lines stay")
	_, perr := Parse(fs, args)
	byHash := *hash != "" && *person == "" && *node == "" && *agent == ""
	if perr != nil || *file == "" || (!byHash && (*hash != "" || (*person == "") == (*node == "") || (*agent != "" && *person == ""))) {
		return usageErr("token", "usage: token remove --file F (--person P [--agent A] | --node NAME | --hash PREFIX)")
	}
	if byHash {
		l, err := authz.RemoveHash(*file, *hash)
		if err != nil {
			return fail(err)
		}
		actor := l.Name
		if l.Type == "agent" {
			actor = l.Person + " via " + l.Name
		}
		fmt.Fprintf(Out, "removed the line %s of %s %s; a running server refuses its token from its next request, and retires the actor if no line of it is left\n",
			hex.EncodeToString(l.Hash[:])[:authz.HashPrefixLen], l.Type, actor)
		return ExitOK
	}
	p := authz.Principal{Person: *person, Agent: *agent, Node: *node}
	n, err := authz.RemoveTokens(*file, p)
	if err != nil {
		return fail(err)
	}
	if n == 0 {
		return fail(fmt.Errorf("%s holds no token for %s", *file, p.Actor()))
	}
	fmt.Fprintf(Out, "removed %d token(s) for %s; a running server refuses them from its next request, and retires an actor with no token left\n", n, p.Actor())
	return ExitOK
}

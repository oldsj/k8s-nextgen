package cli

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// Stdin is where the secret commands read a value given as FIELD=- or piped in.
var Stdin io.Reader = os.Stdin

// SecretUsage is the secret commands' usage.
const SecretUsage = `secret set NAME [FIELD | FIELD=@FILE | FIELD=- ...] --tenant T [--exact] [--stage] [--plan] [--json]
secret unset NAME FIELD... --tenant T [--stage] [--plan] [--json]
secret generate NAME [FIELD] --tenant T [--stage] [--plan] [--json]
secret import NAME --env-file F --tenant T [--stage] [--plan] [--json]
secret adopt [NAME...] --tenant T [--version N] [--plan] [--json]
secret roll NAME --tenant T [--plan] [--json]
secret destroy NAME --version N --tenant T [--plan] [--json]
secret show NAME --tenant T [--json]
secret list --tenant T [--json]
secret reveal NAME [FIELD] --tenant T [--version N] [--json]`

// Secret is the secret commands (design.md, "Secrets"). A secret is a set of named fields; a
// one-value secret has the one field "value". No command but reveal prints a value, and no
// command takes a value as an argument: a value comes from a file (FIELD=@FILE), from stdin
// (FIELD=-, or a bare `secret set NAME` with stdin piped), or from a hidden prompt on a
// terminal. One trailing newline is removed unless --exact, and the reply says so.
func Secret(args []string) int {
	if len(args) == 0 {
		return usageErr("secret", "usage:\n"+SecretUsage)
	}
	verb := args[0]
	fs := flag.NewFlagSet("secret", flag.ContinueOnError)
	tenant := fs.String("tenant", "", "the tenant's path")
	planOnly := fs.Bool("plan", false, "show what the command would do, and write nothing")
	stage := fs.Bool("stage", false, "write the version and move no workload; secret roll moves them later")
	exact := fs.Bool("exact", false, "keep every byte of each value, a trailing newline included")
	asJSON := fs.Bool("json", false, "print the reply as JSON")
	envFile := fs.String("env-file", "", "import: a file of KEY=value lines")
	version := fs.Int64("version", 0, "destroy, reveal: the version; adopt: the earlier store's version to take")
	cf := connFlags(fs)
	pos, err := Parse(fs, args[1:])
	if err != nil || *tenant == "" {
		return usageErr("secret", "usage:\n"+SecretUsage)
	}
	tp := TenantPath(*tenant)
	need := func(min, max int) bool { return len(pos) >= min && (max < 0 || len(pos) <= max) }
	op := api.SecretOp{Op: "set", Set: secrets.SetRequest{Stage: *stage}}
	var stripped []string
	defer func() {
		for _, b := range op.Set.Set {
			clear(b)
		}
	}()
	switch verb {
	case "set":
		if !need(1, -1) {
			return usageErr("secret", "usage: secret set NAME [FIELD | FIELD=@FILE | FIELD=- ...] --tenant T")
		}
		if op.Set.Set, stripped, err = readFields(pos[0], pos[1:], *exact); err != nil {
			return usageErr("secret", err.Error())
		}
	case "unset":
		if !need(2, -1) {
			return usageErr("secret", "usage: secret unset NAME FIELD... --tenant T")
		}
		op.Set.Unset = pos[1:]
	case "generate":
		if !need(1, 2) {
			return usageErr("secret", "usage: secret generate NAME [FIELD] --tenant T")
		}
		op.Set.Generate = []string{secrets.Value}
		if len(pos) == 2 {
			op.Set.Generate = []string{pos[1]}
		}
	case "import":
		if !need(1, 1) || *envFile == "" {
			return usageErr("secret", "usage: secret import NAME --env-file F --tenant T")
		}
		if op.Set.Set, err = readEnvFile(*envFile); err != nil {
			return usageErr("secret", err.Error())
		}
		op.Set.Imported = true
	case "roll":
		if !need(1, 1) {
			return usageErr("secret", "usage: secret roll NAME --tenant T")
		}
		op = api.SecretOp{Op: "roll"}
	case "destroy":
		if !need(1, 1) || *version < 1 {
			return usageErr("secret", "usage: secret destroy NAME --version N --tenant T")
		}
		op = api.SecretOp{Op: "destroy", Version: *version}
	case "show", "list", "reveal", "adopt":
	default:
		return usageErr("secret", "usage:\n"+SecretUsage)
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	switch verb {
	case "adopt":
		if *version < 0 || *version > 0 && len(pos) != 1 {
			return usageErr("secret", "usage: secret adopt [NAME...] --tenant T [--version N] [--plan]; --version takes one name")
		}
		rep, err := c.SecretAdopt(cx, tp, secrets.AdoptRequest{Names: pos, Version: *version}, *planOnly)
		if err != nil {
			return fail(err)
		}
		rejected := rep.Stopped != ""
		for _, a := range rep.Adopted {
			rejected = rejected || len(a.Plan.Rejections) > 0
		}
		if *asJSON {
			code := printJSON(rep)
			if rejected {
				return ExitRejected
			}
			return code
		}
		printAdopt(Out, rep, *planOnly)
		if rejected {
			return ExitRejected
		}
		return ExitOK
	case "show":
		if !need(1, 1) {
			return usageErr("secret", "usage: secret show NAME --tenant T")
		}
		in, err := c.SecretShow(cx, tp, pos[0])
		if err != nil {
			return fail(err)
		}
		if *asJSON {
			return printJSON(in)
		}
		printSecret(Out, in, true)
		return ExitOK
	case "list":
		if !need(0, 0) {
			return usageErr("secret", "usage: secret list --tenant T")
		}
		is, err := c.SecretList(cx, tp)
		if err != nil {
			return fail(err)
		}
		if *asJSON {
			return printJSON(is)
		}
		if len(is) == 0 {
			fmt.Fprintf(Out, "tenant %s has no secrets\n", tp)
		}
		for _, in := range is {
			printSecret(Out, in, false)
		}
		return ExitOK
	case "reveal":
		if !need(1, 2) {
			return usageErr("secret", "usage: secret reveal NAME [FIELD] --tenant T [--version N]")
		}
		field := ""
		if len(pos) == 2 {
			field = pos[1]
		}
		r, err := c.SecretReveal(cx, tp, pos[0], field, *version)
		if err != nil {
			return fail(err)
		}
		defer clear(r.Value)
		if *asJSON {
			// A value that is text is given as text; one that is not, as base64.
			out := map[string]any{"tenant": r.Tenant, "secret": r.Secret, "field": r.Field, "version": r.Version, "recorded": true}
			if utf8.Valid(r.Value) {
				out["value"] = string(r.Value)
			} else {
				out["value_base64"] = r.Value
			}
			return printJSON(out)
		}
		// The value alone on stdout, every byte and nothing added; the sentence on stderr.
		Out.Write(r.Value)
		fmt.Fprintf(Err, "revealed: secret %s/%s field %s version %d, %d bytes; the reveal is recorded\n", r.Tenant, r.Secret, r.Field, r.Version, len(r.Value))
		return ExitOK
	}

	rep, err := c.Secret(cx, tp, pos[0], op, *planOnly)
	if err != nil {
		return fail(err)
	}
	if *asJSON {
		code := printJSON(struct {
			secrets.Reply
			Stripped  []string `json:"trailing_newline_removed"`
			Generated string   `json:"generated,omitempty"`
		}{rep, append([]string{}, stripped...), generatedNote(rep)})
		if len(rep.Plan.Rejections) > 0 {
			return ExitRejected
		}
		return code
	}
	if *planOnly || len(rep.Plan.Rejections) > 0 {
		PrintPlan(Out, tp, rep.Plan)
		if len(rep.Plan.Rejections) > 0 {
			return ExitRejected
		}
	}
	printSecretReply(Out, verb, rep, stripped, *planOnly)
	if rep.Result != nil {
		PrintResult(Out, *rep.Result)
	}
	printSecretEnd(Out, verb, rep, *planOnly)
	return ExitOK
}

// printSecretEnd ends a command that writes a version, or moves workloads to one, with what a
// person looks for after it (plans/one-application.md, slice C): each workload that restarted and
// the version it now runs, each other object that moved, and each earlier version that the
// change left behind, which is kept, with the command that destroys it. With --plan it says the
// same in the conditional and that nothing was written. It never prints a value.
func printSecretEnd(w io.Writer, verb string, rep secrets.Reply, planOnly bool) {
	if verb == "destroy" {
		return
	}
	sp := rep.Plan.Secret
	restarted, moved, now := "restarted", "moved", "now runs"
	if planOnly {
		restarted, moved, now = "would restart", "would move", "would run"
	}
	if sp != nil {
		for _, m := range sp.Moves {
			if m.Kind == "workload" {
				fmt.Fprintf(w, "%s: workload %s, which %s version %d of secret %s\n", restarted, m.Name, now, m.To, rep.Secret)
			} else {
				fmt.Fprintf(w, "%s: %s %s, which %s version %d of secret %s\n", moved, m.Kind, m.Name, now, m.To, rep.Secret)
			}
		}
	}
	kept, destroys, nothing := "kept", "destroys", "nothing runs it now"
	if planOnly {
		kept, destroys, nothing = "would be kept", "would destroy", "nothing would run it then"
	}
	left := map[int64]bool{}
	var olds []int64
	if sp != nil {
		for _, m := range sp.Moves {
			if m.From > 0 && m.From != m.To && !left[m.From] {
				left[m.From] = true
				olds = append(olds, m.From)
			}
		}
	}
	for _, v := range olds {
		var still []string
		for _, s := range sp.Stays {
			if s.Version == v {
				still = append(still, s.Kind+" "+s.Name)
			}
		}
		if len(still) > 0 {
			fmt.Fprintf(w, "%s: version %d of secret %s, with its value: %s still runs it\n", kept, v, rep.Secret, strings.Join(still, ", "))
			continue
		}
		fmt.Fprintf(w, "%s: version %d of secret %s, with its value; %s. nextgen secret destroy %s --version %d --tenant %s %s its value\n",
			kept, v, rep.Secret, nothing, rep.Secret, v, rep.Tenant, destroys)
	}
	if len(olds) == 0 && rep.Version > 1 && verb != "roll" {
		fmt.Fprintf(w, "%s: the earlier versions of secret %s, each with its value. nextgen secret show %s --tenant %s lists them; nextgen secret destroy %s --version N --tenant %s destroys one that nothing runs\n",
			kept, rep.Secret, rep.Secret, rep.Tenant, rep.Secret, rep.Tenant)
	}
	if planOnly {
		fmt.Fprintln(w, "nothing was written: this is the plan; the same command without --plan does it")
	}
}

func generatedNote(rep secrets.Reply) string {
	for _, f := range rep.Fields {
		if f.Action == "generated" {
			return secrets.Generated
		}
	}
	return ""
}

func printJSON(v any) int {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return fail(err)
	}
	fmt.Fprintln(Out, string(b))
	return ExitOK
}

// printSecretReply prints what a secret command did, or with plan would do: the version,
// each field named, and each object that moves or stays. It never prints a value.
func printSecretReply(w io.Writer, verb string, rep secrets.Reply, stripped []string, planOnly bool) {
	would := ""
	if planOnly {
		would = "would be "
	}
	name := rep.Tenant + "/" + rep.Secret
	switch verb {
	case "roll":
		if !rep.Changed {
			fmt.Fprintf(w, "secret %s: nothing to move; every workload that runs it is at version %d or holds its own\n", name, rep.Version)
		} else {
			fmt.Fprintf(w, "secret %s: version %d; workloads %smoved\n", name, rep.Version, would)
		}
	case "destroy":
		fmt.Fprintf(w, "secret %s: the value of version %d %sdestroyed; its record stays\n", name, rep.Version, would)
	default:
		fmt.Fprintf(w, "secret %s: %sversion %d\n", name, would, rep.Version)
		for _, f := range rep.Fields {
			switch f.Action {
			case "set":
				note := ""
				for _, s := range stripped {
					if s == f.Field {
						note = ", 1 trailing newline removed (--exact keeps it)"
					}
				}
				fmt.Fprintf(w, "  field %s: set, %d bytes%s\n", f.Field, f.Bytes, note)
			case "generated":
				fmt.Fprintf(w, "  field %s: generated, %s; shown to nobody; revealed: never\n", f.Field, secrets.Generated)
			case "carried":
				fmt.Fprintf(w, "  field %s: carried forward\n", f.Field)
			case "removed":
				fmt.Fprintf(w, "  field %s: removed\n", f.Field)
			}
		}
		if rep.Staged {
			fmt.Fprintf(w, "  staged: no workload moves; nextgen secret roll %s --tenant %s moves them\n", rep.Secret, rep.Tenant)
		}
	}
	if sp := rep.Plan.Secret; sp != nil {
		for _, m := range sp.Moves {
			fmt.Fprintf(w, "  %s %s: version %d -> %d; %s\n", m.Kind, m.Name, m.From, m.To, m.Effect)
		}
		for _, s := range sp.Stays {
			if s.Held {
				fmt.Fprintf(w, "  %s %s: held at %d (declared), latest is %d; does not move\n", s.Kind, s.Name, s.Version, sp.To)
			}
		}
	}
}

// printAdopt prints what `secret adopt` found and did, or with plan would do. It never prints
// a value: names, version numbers and field names only.
func printAdopt(w io.Writer, rep secrets.AdoptReply, planOnly bool) {
	fmt.Fprintf(w, "the earlier store's file (%s) offers %d secrets for tenant %s:\n", rep.From, len(rep.Offers), rep.Tenant)
	for _, o := range rep.Offers {
		vs := make([]string, len(o.Versions))
		for i, n := range o.Versions {
			vs[i] = fmt.Sprint(n)
		}
		line := fmt.Sprintf("  %s/%s: versions held %s; takes %d", rep.Tenant, o.Name, strings.Join(vs, ", "), o.Take)
		if len(o.Fields) > 0 {
			line += "; fields " + strings.Join(o.Fields, ", ")
		}
		if o.Refused != "" {
			line += "; not adopted: " + o.Refused
		}
		fmt.Fprintln(w, line)
	}
	would := ""
	if planOnly {
		would = "would be "
	}
	for i, a := range rep.Adopted {
		if len(a.Plan.Rejections) > 0 {
			PrintPlan(w, rep.Tenant, a.Plan)
			continue
		}
		fmt.Fprintf(w, "secret %s/%s: %sadopted as version %d, imported, from the earlier store's version %d\n", a.Tenant, a.Secret, would, a.Version, rep.Taken[i])
		for _, f := range a.Fields {
			fmt.Fprintf(w, "  field %s: %s\n", f.Field, f.Action)
		}
		if a.Result != nil {
			PrintResult(w, *a.Result)
		}
	}
	if rep.Stopped != "" {
		// Part of the request was written (plans/recoverable.md, C1a): say which, and how to
		// take the rest.
		var done []string
		for _, a := range rep.Adopted {
			if a.Result != nil {
				done = append(done, a.Secret)
			}
		}
		fmt.Fprintf(w, "stopped: %s\n", rep.Stopped)
		fmt.Fprintf(w, "written: %s; not written: %s. Run secret adopt --tenant %s again with no name to take the names left\n",
			strings.Join(done, ", "), strings.Join(rep.Left, ", "), rep.Tenant)
		return
	}
	if len(rep.Adopted) == 0 {
		fmt.Fprintln(w, "nothing "+would+"adopted")
	}
}

// printSecret prints one secret for show (every version) or list (one line and its uses).
func printSecret(w io.Writer, in secrets.Info, versions bool) {
	use := "unused since " + in.Created
	if !in.Unused {
		n := 0
		for _, v := range in.Versions {
			n += len(v.UsedBy)
		}
		use = fmt.Sprintf("used by %d", n)
	}
	fmt.Fprintf(w, "secret %s/%s   fields: %s   latest: v%d   writer: %s   %s   revealed: %s\n",
		in.Tenant, in.Name, strings.Join(in.Fields, ", "), in.Latest, in.Writer, use, in.Revealed)
	switch {
	case in.Own != "":
		fmt.Fprintf(w, "  made by %s: the control plane's own. No workload is given it, and nobody else sets, rolls, reveals or destroys it\n", in.Own)
	case in.Reserved != "":
		fmt.Fprintf(w, "  not made by %s, which this name is reserved for: it is not used. Destroy its versions and %s makes its own\n", in.Reserved, in.Reserved)
	}
	if !versions {
		return
	}
	fmt.Fprintf(w, "  provider: %s (%s)\n", in.Provider, in.Limit)
	for _, v := range in.Versions {
		by := v.By
		if v.Agent != "" {
			by += " via " + v.Agent
		}
		var users []string
		for _, u := range v.UsedBy {
			s := u.Kind + " " + u.Name
			if u.Held {
				s += " (held)"
			}
			users = append(users, s)
		}
		used := "used by: nothing"
		if len(users) > 0 {
			used = "used by: " + strings.Join(users, ", ")
		}
		rev := "revealed: never"
		if v.Revealed != nil {
			rev = fmt.Sprintf("revealed: %s by %s", v.Revealed.At, v.Revealed.By)
		}
		gone := ""
		if v.Destroyed != nil {
			gone = fmt.Sprintf("   value destroyed: %s by %s", v.Destroyed.At, v.Destroyed.By)
		}
		fmt.Fprintf(w, "  v%d  %s  %s  %s  fields: %s   %s   %s%s\n", v.N, v.At, by, v.How, strings.Join(v.Fields, ", "), used, rev, gone)
	}
}

// literalRefusal is S0401: a value typed on the command line. It names the field and never
// repeats what was typed.
func literalRefusal(secret, field string) error {
	return fmt.Errorf("error[S0401] secret %s, field %s: a value on the command line stays in shell history and the process list, so it is refused.\n  help: give it one of three ways: %s=@FILE (a file), %s=- (standard input), or `secret set %s %s` to be asked with no echo",
		secret, field, field, field, secret, field)
}

// readFields reads each field's value for `secret set`. With no field named, the secret is a
// one-value secret: its field is "value". A bare FIELD is asked for on the terminal with no
// echo; with stdin piped and nobody to ask, one bare field is read from stdin. It returns the
// values and the fields that lost a trailing newline.
func readFields(secret string, args []string, exact bool) (map[string][]byte, []string, error) {
	if len(args) == 0 {
		args = []string{secrets.Value}
	}
	out := map[string][]byte{}
	var stripped []string
	fail := func(err error) (map[string][]byte, []string, error) {
		for _, b := range out {
			clear(b)
		}
		return nil, nil, err
	}
	usedStdin := false
	stdin := func(field string) ([]byte, error) {
		if usedStdin {
			return nil, fmt.Errorf("standard input can give one field's value; field %s is the second to ask for it", field)
		}
		usedStdin = true
		return readLimited(Stdin, "standard input")
	}
	for _, a := range args {
		field, src, has := strings.Cut(a, "=")
		if !secrets.ValidField(field) {
			if has {
				return fail(fmt.Errorf("the argument before '=' is not a field's name (letters, digits, '_', '.' and '-'); the rest is not repeated here"))
			}
			return fail(fmt.Errorf("%q is not a field's name (letters, digits, '_', '.' and '-')", field))
		}
		if _, dup := out[field]; dup {
			return fail(fmt.Errorf("field %s is named twice", field))
		}
		var b []byte
		var err error
		trim := !exact
		switch {
		case !has:
			if f, ok := Stdin.(*os.File); ok && !isTerminal(f) || !ok {
				b, err = stdin(field)
			} else {
				b, err = readHidden(fmt.Sprintf("Value for %s field %s (hidden): ", secret, field))
				trim = false // the line's own newline is not part of what was typed
			}
		case src == "-":
			b, err = stdin(field)
		case strings.HasPrefix(src, "@") && len(src) > 1:
			var f *os.File
			if f, err = os.Open(src[1:]); err == nil {
				b, err = readLimited(f, src[1:])
				f.Close()
			}
		default:
			return fail(literalRefusal(secret, field))
		}
		if err != nil {
			return fail(fmt.Errorf("field %s: %v", field, err))
		}
		if trim {
			if n := len(b); n > 0 && b[n-1] == '\n' {
				b = b[:n-1]
				if n := len(b); n > 0 && b[n-1] == '\r' {
					b = b[:n-1]
				}
				stripped = append(stripped, field)
			}
		}
		if len(b) == 0 {
			return fail(fmt.Errorf("field %s: the value is empty", field))
		}
		out[field] = b
	}
	return out, stripped, nil
}

func readLimited(r io.Reader, what string) ([]byte, error) {
	b, err := io.ReadAll(io.LimitReader(r, secrets.MaxValue+2))
	if err != nil {
		return nil, fmt.Errorf("reading %s: %v", what, err)
	}
	if len(b) > secrets.MaxValue+1 {
		clear(b)
		return nil, fmt.Errorf("%s holds over %d bytes", what, secrets.MaxValue)
	}
	return b, nil
}

// readEnvFile turns a file of KEY=value lines into fields. Blank lines and lines starting
// with '#' are skipped, a leading "export " is dropped, and one pair of matching quotes
// around a value is removed. Nothing else is interpreted: no escapes, no ${...}. A key named
// twice is refused. Its errors name the line and the key, never the value.
func readEnvFile(path string) (map[string][]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	out := map[string][]byte{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64<<10), secrets.MaxValue+1024)
	for n := 1; sc.Scan(); n++ {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		line = bytes.TrimPrefix(line, []byte("export "))
		k, v, ok := bytes.Cut(line, []byte("="))
		key := strings.TrimSpace(string(k))
		switch {
		case !ok:
			return nil, fmt.Errorf("%s line %d is not KEY=value", path, n)
		case !secrets.ValidField(key):
			return nil, fmt.Errorf("%s line %d: the key is not a field's name (letters, digits, '_', '.' and '-')", path, n)
		}
		if _, dup := out[key]; dup {
			return nil, fmt.Errorf("%s line %d: %s is set twice", path, n, key)
		}
		v = bytes.TrimSpace(v)
		if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v)-1] == v[0] {
			v = v[1 : len(v)-1]
		}
		if len(v) == 0 {
			return nil, fmt.Errorf("%s line %d: %s has no value", path, n, key)
		}
		out[key] = bytes.Clone(v)
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("reading %s: %v", path, err)
	}
	if len(out) == 0 {
		return nil, errors.New(path + " holds no KEY=value line")
	}
	return out, nil
}

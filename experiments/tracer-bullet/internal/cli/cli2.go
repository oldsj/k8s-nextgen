package cli

// Round 2: query, rollback, and the plan for a kind change.

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"regexp"
	"sort"
	"strings"
)

func clientFlags(fs *flag.FlagSet) *client {
	c := &client{}
	def := os.Getenv("TB_SERVER")
	if def == "" {
		def = "http://127.0.0.1:7480"
	}
	fs.StringVar(&c.server, "server", def, "control plane URL")
	fs.StringVar(&c.actor, "actor", "owner", "actor")
	fs.StringVar(&c.tenant, "tenant", "root/demo", "tenant")
	return c
}

func parseAnywhere(fs *flag.FlagSet, args []string) []string {
	var pos []string
	for len(args) > 0 {
		fs.Parse(args)
		args = fs.Args()
		if len(args) > 0 {
			pos = append(pos, args[0])
			args = args[1:]
		}
	}
	return pos
}

// Query: tb query [--as-of N | --at TIME] [--from N] "SELECT ..."
func Query(args []string) error {
	fs := flag.NewFlagSet("query", flag.ExitOnError)
	c := clientFlags(fs)
	asOf := fs.Uint64("as-of", 0, "log index to read as of")
	at := fs.String("at", "", "time to read as of (RFC 3339)")
	from := fs.Uint64("from", 0, "start of a span (with --as-of or now as its end): adds <kind>_history tables")
	schema := fs.Bool("schema", false, "print every table's columns")
	tsv := fs.Bool("tsv", false, "print only the rows, tab-separated")
	pos := parseAnywhere(fs, args)
	if len(pos) != 1 {
		return fmt.Errorf(`usage: tb query [--as-of N | --at TIME] [--from N] "SELECT ..."`)
	}
	var res struct {
		ReadIndex uint64 `json:"read_index"`
		AsOf      uint64 `json:"as_of"`
		AsOfTime  string `json:"as_of_time"`
		From      uint64 `json:"from"`
		Schema    []struct {
			Name    string   `json:"name"`
			Schema  string   `json:"schema"`
			Columns []string `json:"columns"`
			Rows    int      `json:"rows"`
		} `json:"schema"`
		Coverage  []string `json:"coverage"`
		Columns   []string `json:"columns"`
		Rows      [][]any  `json:"rows"`
		Truncated bool     `json:"truncated"`
		Absent    int      `json:"absent_cells"`
		Error     string   `json:"error"`
	}
	req := map[string]any{"sql": pos[0], "as_of": *asOf, "at": *at, "from": *from}
	if _, err := c.do("POST", "/v1/query", req, &res); err != nil {
		return err
	}
	if res.Error != "" {
		return fmt.Errorf("%s", res.Error)
	}
	if *tsv {
		for _, r := range res.Rows {
			var cs []string
			for _, v := range r {
				cs = append(cs, cell(v))
			}
			fmt.Println(strings.Join(cs, "\t"))
		}
		return nil
	}
	when := "now"
	if res.AsOf < res.ReadIndex {
		when = "as of the past"
	}
	fmt.Printf("query for %s at log index %d (%s, %s); the store is at %d\n", c.tenant, res.AsOf, res.AsOfTime, when, res.ReadIndex)
	if res.From > 0 {
		fmt.Printf("  span: log %d to %d\n", res.From, res.AsOf)
	}
	// The schema of every table the query names.
	q := strings.ToLower(pos[0])
	for _, t := range res.Schema {
		if *schema || regexp.MustCompile(`\b`+regexp.QuoteMeta(t.Name)+`\b`).MatchString(q) {
			fmt.Printf("  schema   %-17s %s\n", t.Name, t.Schema)
			if *schema {
				fmt.Printf("           %-17s columns: %s\n", "", strings.Join(t.Columns, ", "))
			}
		}
	}
	printTable(res.Columns, res.Rows)
	if res.Truncated {
		fmt.Println("  (truncated at 500 rows)")
	}
	if res.Absent > 0 {
		fmt.Printf("  %d cells are absent: the row's kind revision has no such column (not null, not filled in)\n", res.Absent)
	}
	for _, cv := range res.Coverage {
		if strings.HasPrefix(cv, "observations") && !strings.Contains(q, "observation") && res.AsOf == res.ReadIndex {
			continue
		}
		fmt.Printf("  coverage %s\n", cv)
	}
	return nil
}

func cell(v any) string {
	switch x := v.(type) {
	case nil:
		return "null"
	case map[string]any:
		if x["absent"] == true {
			return "(absent)"
		}
	case float64:
		if x == float64(int64(x)) {
			return fmt.Sprint(int64(x))
		}
		return fmt.Sprintf("%.1f", x)
	case string:
		if len(x) > 60 {
			return x[:57] + "..."
		}
		return x
	}
	b, _ := json.Marshal(v)
	return string(b)
}

func printTable(cols []string, rows [][]any) {
	w := make([]int, len(cols))
	cells := make([][]string, len(rows))
	for i, c := range cols {
		w[i] = len(c)
	}
	for r, row := range rows {
		cells[r] = make([]string, len(row))
		for i, v := range row {
			cells[r][i] = cell(v)
			if len(cells[r][i]) > w[i] {
				w[i] = len(cells[r][i])
			}
		}
	}
	line := func(xs []string) {
		var parts []string
		for i, x := range xs {
			parts = append(parts, fmt.Sprintf("%-*s", w[i], x))
		}
		fmt.Println("  | " + strings.Join(parts, " | ") + " |")
	}
	line(cols)
	var sep []string
	for i := range cols {
		sep = append(sep, strings.Repeat("-", w[i]))
	}
	fmt.Println("  |-" + strings.Join(sep, "-|-") + "-|")
	for _, r := range cells {
		line(r)
	}
	fmt.Printf("  (%d rows)\n", len(rows))
}

// Rollback: tb rollback --to N [--out file]: the plan for rolling a tenant back.
func Rollback(args []string) error {
	fs := flag.NewFlagSet("rollback", flag.ExitOnError)
	c := clientFlags(fs)
	to := fs.Uint64("to", 0, "log index to roll the tenant back to")
	out := fs.String("out", "", "write the computed changeset to this file")
	parseAnywhere(fs, args)
	var rp struct {
		Tenant        string          `json:"tenant"`
		ToIndex       uint64          `json:"to_index"`
		ToTime        string          `json:"to_time"`
		Changeset     json.RawMessage `json:"changeset"`
		Notes         []string        `json:"notes"`
		NotRestorable []string        `json:"not_restorable"`
		Plan          json.RawMessage `json:"plan"`
		Error         string          `json:"error"`
	}
	if _, err := c.do("POST", "/v1/rollback", map[string]any{"to_index": *to}, &rp); err != nil {
		return err
	}
	if rp.Error != "" {
		return fmt.Errorf("%s", rp.Error)
	}
	fmt.Printf("rollback of %s to log index %d (%s), as a new changeset of current shapes\n", rp.Tenant, rp.ToIndex, rp.ToTime)
	for _, n := range rp.Notes {
		fmt.Printf("  note: %s\n", n)
	}
	if len(rp.NotRestorable) == 0 {
		fmt.Println("  not restorable: nothing (every migration since is lossless for these objects)")
	}
	for _, n := range rp.NotRestorable {
		fmt.Printf("  not restorable: %s\n", n)
	}
	if *out != "" {
		os.WriteFile(*out, rp.Changeset, 0o644)
		fmt.Printf("  changeset written to %s (apply it with tb apply -f)\n", *out)
	}
	return printPlan(c.tenant, rp.Plan)
}

type kindChangePlan struct {
	Kind           string         `json:"kind"`
	FromRevision   int            `json:"from_revision"`
	ToRevision     int            `json:"to_revision"`
	Compatibility  string         `json:"compatibility"`
	FieldChanges   []string       `json:"field_changes"`
	Migration      []string       `json:"migration"`
	MigrationActor string         `json:"migration_actor"`
	Checks         []string       `json:"checks"`
	Rewrites       []struct {
		Tenant, Name, ID, Writer string
		FromRev                  int `json:"from_revision"`
		ToRev                    int `json:"to_revision"`
		Fields                   map[string]struct{ Old, New json.RawMessage }
		Lost                     []string
	} `json:"rewrites"`
	Untouched []string       `json:"untouched"`
	ByTenant  map[string]int `json:"by_tenant"`
	OldShape  []struct {
		Actor     string   `json:"actor"`
		KindRev   int      `json:"kind_revision"`
		LastIndex int64    `json:"last_log_index"`
		Tenants   []string `json:"tenants"`
		Objects   []string `json:"objects"`
	} `json:"old_shape_writers"`
	AcceptFrom     int      `json:"accept_from"`
	ReferringKinds []string `json:"referring_kinds"`
	CodeReaders    []string `json:"code_readers"`
	Lossy          []string `json:"lossy"`
	OneEntry       string   `json:"one_entry"`
}

func printKindChange(k *kindChangePlan) {
	fmt.Printf("  kind change: %s revision %d -> %d, %s\n", k.Kind, k.FromRevision, k.ToRevision, k.Compatibility)
	for _, f := range k.FieldChanges {
		fmt.Printf("      field %s\n", f)
	}
	if len(k.Migration) > 0 {
		fmt.Printf("    migration (recorded as actor %s):\n", k.MigrationActor)
		for i, s := range k.Migration {
			fmt.Printf("      %d. %s\n", i+1, s)
		}
	} else {
		fmt.Printf("    migration: none\n")
	}
	for _, c := range k.Checks {
		fmt.Printf("    check: %s\n", c)
	}
	if k.Compatibility == "new" {
		return
	}
	fmt.Printf("    rewrites %d objects", len(k.Rewrites))
	if len(k.ByTenant) > 0 {
		var ts []string
		for t, n := range k.ByTenant {
			ts = append(ts, fmt.Sprintf("%s: %d", t, n))
		}
		sort.Strings(ts)
		fmt.Printf(" (%s)", strings.Join(ts, ", "))
	}
	fmt.Println(":")
	for _, r := range k.Rewrites {
		var fs []string
		keys := make([]string, 0, len(r.Fields))
		for f := range r.Fields {
			keys = append(keys, f)
		}
		sort.Strings(keys)
		for _, f := range keys {
			d := r.Fields[f]
			o, n := "absent", "absent"
			if d.Old != nil {
				o = string(d.Old)
			}
			if d.New != nil {
				n = string(d.New)
			}
			fs = append(fs, fmt.Sprintf("%s %s -> %s", f, o, n))
		}
		fmt.Printf("      ~ %s/%s rev %d -> %d, writer stays %s: %s\n", r.Tenant, r.Name, r.FromRev, r.ToRev, r.Writer, strings.Join(fs, ", "))
	}
	if len(k.Untouched) > 0 {
		fmt.Printf("    valid as they are, not rewritten: %s\n", strings.Join(k.Untouched, ", "))
	}
	if len(k.Lossy) == 0 {
		fmt.Printf("    lossy: nothing is lost\n")
	}
	for _, l := range k.Lossy {
		fmt.Printf("    lossy: %s\n", l)
	}
	if k.Compatibility != "compatible" {
		if len(k.OldShape) == 0 {
			fmt.Printf("    writers still on the old shape: none\n")
		}
		for _, w := range k.OldShape {
			fmt.Printf("    writer still on the old shape: %s (last wrote kind revision %d at log %d; tenants %s; objects %s)\n",
				w.Actor, w.KindRev, w.LastIndex, strings.Join(w.Tenants, ","), strings.Join(w.Objects, ","))
		}
		if k.AcceptFrom > 0 {
			fmt.Printf("    old shapes accepted and converted from kind revision %d until a later change contracts\n", k.AcceptFrom)
		} else {
			fmt.Printf("    old shapes are refused after this change (accept_from not set)\n")
		}
	}
	if len(k.ReferringKinds) > 0 {
		fmt.Printf("    kinds that refer to %s: %s\n", k.Kind, strings.Join(k.ReferringKinds, ", "))
	}
	for _, c := range k.CodeReaders {
		fmt.Printf("    built-in code: %s\n", c)
	}
	fmt.Printf("    %s\n", k.OneEntry)
}

func printPlan(tenant string, raw json.RawMessage) error {
	var p struct {
		ReadIndex uint64 `json:"read_index"`
		Diff      []struct {
			Op, Kind, Name, ID string
			FromRevision       int `json:"from_revision"`
			Fields             map[string]struct{ Old, New json.RawMessage }
		}
		Refs       []struct{ From, Path, To, State string }
		Rejections []rejection
		Warnings   []string
		KindChange *kindChangePlan `json:"kind_change"`
		Converted  []struct {
			Name      string          `json:"name"`
			Input     json.RawMessage `json:"input"`
			Converted json.RawMessage `json:"converted"`
		} `json:"converted"`
	}
	if err := json.Unmarshal(raw, &p); err != nil {
		return err
	}
	fmt.Printf("plan for %s (read at log index %d)\n", tenant, p.ReadIndex)
	if p.KindChange != nil {
		printKindChange(p.KindChange)
	}
	for _, d := range p.Diff {
		if d.Op == "migrate" || d.Kind == "kind" {
			continue // shown above
		}
		sym := map[string]string{"create": "+", "update": "~", "retire": "-", "unchanged": "="}[d.Op]
		what := "new"
		if d.Op != "create" {
			what = fmt.Sprintf("%s, from rev %d", d.Op, d.FromRevision)
		}
		fmt.Printf("  %s %s %s (%s)\n", sym, d.Kind, d.Name, what)
		keys := make([]string, 0, len(d.Fields))
		for k := range d.Fields {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			f := d.Fields[k]
			if f.Old != nil {
				fmt.Printf("      %-12s %s -> %s\n", k, show(f.Old), show(f.New))
			} else {
				fmt.Printf("      %-12s %s\n", k, show(f.New))
			}
		}
	}
	for _, cv := range p.Converted {
		fmt.Printf("  converted %s: as written %s\n", cv.Name, string(cv.Input))
		fmt.Printf("  %s   as stored  %s\n", strings.Repeat(" ", len(cv.Name)), string(cv.Converted))
	}
	rej := "none"
	if len(p.Rejections) > 0 {
		rej = fmt.Sprint(len(p.Rejections))
	}
	fmt.Printf("  rejections: %s\n", rej)
	printRejections(p.Rejections)
	for _, w := range p.Warnings {
		fmt.Printf("  warning: %s\n", w)
	}
	return nil
}

// PlanKind prints any plan through printPlan (used for kind changes and old shapes).
func Plan2(args []string) error {
	_, c, file, _, _, _ := flags("plan", args)
	cs, err := readChangeset(*file)
	if err != nil {
		return err
	}
	var raw json.RawMessage
	if _, err := c.do("POST", "/v1/plan", cs, &raw); err != nil {
		return err
	}
	return printPlan(c.tenant, raw)
}

package main

// qs bench: abort latency for exhaustion queries, and the cost of each piece
// of machinery on the design's three queries. Short runs; the laptop may be
// on battery.

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"sort"
	"strings"
	"time"
)

var designQueries = []struct {
	name, actor, asOf, sql string
}{
	{"Q1 R0102 since Tue", "alice", "", "SELECT w.name, d.code, d.started_at FROM diagnosis d JOIN workload w ON d.target = w.id WHERE d.code = 'R0102' AND d.started_at >= '2026-12-01T00:00:00Z' AND d.ended_at IS NULL ORDER BY w.name"},
	{"Q2 depends on orders", "alice", "", "SELECT w.name FROM workload w JOIN reference r ON r.from_id = w.id JOIN database db ON r.to_id = db.id WHERE db.name = 'orders'"},
	{"Q3 rev 7 at 03:00", "alice", "2026-12-03T03:00:00Z", "SELECT i.name, i.revision, i.node FROM instance i WHERE i.revision = 7 AND i.state = 'running'"},
}

// Exhaustion queries. mode "raw" runs the tenant's SQL with an allow-all
// authorizer but the limits and the deadline on: the budget machinery alone.
var exhaustion = []struct{ name, mode, sql string }{
	{"recursive CTE, unbounded", "raw", "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT count(*) FROM r"},
	{"recursive CTE, unbounded", "v", "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT count(*) FROM r"},
	{"cross join 50k x 50k, count", "v", "SELECT count(*) FROM instance a, instance b"},
	{"cross join 50k x 50k, count", "gv", "SELECT count(*) FROM instance a JOIN instance b ON a.tenant = b.tenant"},
	{"cross join, ORDER BY random()", "raw", "SELECT a.name FROM instance a, instance b ORDER BY random() LIMIT 1"},
	{"cross join, ORDER BY computed text", "v", "SELECT a.name, b.name FROM instance a, instance b ORDER BY substr(a.name || b.name, 3) LIMIT 1"},
	{"first row fast, then a long step", "v", "SELECT 1 UNION ALL SELECT count(*) FROM instance a, instance b WHERE a.name = b.name || ''"},
	{"zeroblob near LENGTH per row", "raw", "SELECT zeroblob(999999) FROM instance a, instance b"},
	{"printf('%.*c') 1 MB per row", "v", "SELECT printf('%.*c', 999999, 'x') FROM instance a, instance b"},
	{"printf('%.*c') over LENGTH", "v", "SELECT printf('%.*c', 2000000, 'x')"},
	{"replace amplification", "v", "SELECT length(replace(replace(replace(printf('%.*c', 2000, 'x'), 'x', 'xxxxxxxxxx'), 'x', 'xxxxxxxxxx'), 'x', 'xxxxxxxxxx'))"},
	{"group_concat growth", "v", "SELECT length(group_concat(a.name)) FROM instance a, instance b"},
	{"LIKE with many %", "v", "SELECT count(*) FROM instance a, instance b WHERE a.name || b.name LIKE '%a%b%c%d%e%f%g%h%'"},
	{"GLOB with many *", "v", "SELECT count(*) FROM instance a, instance b WHERE a.name || b.name GLOB '*a*b*c*d*e*f*g*h*'"},
	{"LIKE with many %", "gv", "SELECT count(*) FROM instance a JOIN instance b ON a.tenant = b.tenant WHERE a.name LIKE '%a%b%c%d%e%f%g%h%'"},
	{"1,000-deep parentheses", "v", "SELECT " + strings.Repeat("(", 1000) + "1" + strings.Repeat(")", 1000)},
	{"1,000-deep parentheses", "gv", "SELECT name FROM widget WHERE " + strings.Repeat("(", 1000) + "size = 1" + strings.Repeat(")", 1000)},
	{"1,000-deep CASE", "v", "SELECT " + strings.Repeat("CASE WHEN 1 THEN ", 1000) + "1" + strings.Repeat(" END", 1000)},
	{"sort of 50k 900 kB keys (heap)", "v", "SELECT length(k) FROM (SELECT printf('%.*c', 900000, 'x') || name AS k FROM instance ORDER BY k)"},
}

func pct(xs []time.Duration, p float64) time.Duration {
	if len(xs) == 0 {
		return 0
	}
	s := append([]time.Duration(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	i := int(p * float64(len(s)-1))
	return s[i]
}

func cmdBench(argv []string) {
	what := "all"
	if len(argv) > 0 {
		what = argv[0]
	}
	meta := openMeta()
	defer meta.Close()
	if what == "budget" || what == "all" {
		benchBudget(meta, 20)
	}
	if what == "overhead" || what == "all" {
		n := 500
		if len(argv) > 1 {
			fmt.Sscan(argv[1], &n)
		}
		benchOverhead(meta, n)
	}
}

func mustV() *vconn {
	v, err := openV(dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	return v
}

func benchBudget(meta *sql.DB, runs int) {
	fmt.Printf("## budget: deadline %v, %d runs each, actor alice\n", defaultBudget.deadline, runs)
	fmt.Println("| query | mode | outcome | elapsed p50 | elapsed max | past deadline p50 | past deadline max | within +50 ms |")
	fmt.Println("|---|---|---|---|---|---|---|---|")
	for _, e := range exhaustion {
		var el, late []time.Duration
		outcomes := map[string]int{}
		for i := 0; i < runs; i++ {
			v := mustV()
			mode := e.mode
			rq := request{actor: "alice", mode: mode, sql: e.sql, guarded: true}
			if mode == "raw" {
				rq.mode = "g" // allow-all authorizer; the SQL is the tenant's own
			}
			var r *result
			_, sqlText, args, _, err := func() (*scope, string, []any, []string, error) {
				if mode == "raw" {
					s, _, _, _, err := prepare(meta, v, request{actor: "alice", mode: "g", sql: "SELECT id FROM widget", guarded: true})
					return s, e.sql, nil, nil, err
				}
				return prepare(meta, v, rq)
			}()
			start := time.Now()
			if err != nil {
				r = &result{err: err, elapsed: time.Since(start)}
			} else {
				r = v.exec(sqlText, args, defaultBudget, nil)
			}
			v.close()
			o := "ok"
			switch {
			case r.over != "":
				o = "over:" + r.over
			case r.err != nil:
				o = "rejected: " + firstWords(r.err.Error())
			}
			outcomes[o]++
			el = append(el, r.elapsed)
			if r.over == "time" {
				late = append(late, r.late)
			}
		}
		var os []string
		for k, n := range outcomes {
			os = append(os, fmt.Sprintf("%s (%d)", k, n))
		}
		sort.Strings(os)
		within := "n/a"
		if len(late) > 0 {
			within = fmt.Sprint(pct(late, 1) <= 50*time.Millisecond)
		} else if pct(el, 1) <= defaultBudget.deadline+50*time.Millisecond {
			within = "true"
		} else {
			within = "false"
		}
		fmt.Printf("| %s | %s | %s | %s | %s | %s | %s | %s |\n", e.name, e.mode, strings.Join(os, ", "),
			ms(pct(el, 0.5)), ms(pct(el, 1)), ms(pct(late, 0.5)), ms(pct(late, 1)), within)
	}
}

func firstWords(s string) string {
	if len(s) > 60 {
		s = s[:60]
	}
	return strings.ReplaceAll(s, "|", "/")
}

type ohCfg struct {
	name                                     string
	auth, limits, deadline, guarded, rebuild bool
}

func benchOverhead(meta *sql.DB, n int) {
	cfgs := []ohCfg{
		{name: "baseline: cached unguarded views, no authorizer, no limits, no deadline"},
		{name: "+ authorizer", auth: true},
		{name: "+ limits", limits: true},
		{name: "+ deadline (context + watchdog timer)", deadline: true},
		{name: "+ guarded columns", guarded: true},
		{name: "all on, views cached", auth: true, limits: true, deadline: true, guarded: true},
		{name: "all on, views rebuilt per query (uncached)", auth: true, limits: true, deadline: true, guarded: true, rebuild: true},
	}
	fmt.Printf("## overhead: %d runs per query per row (Q3: n/5), times are per query\n", n)
	fmt.Println("| configuration | Q1 p50 | Q1 p99 | Q2 p50 | Q2 p99 | Q3 p50 | Q3 p99 |")
	fmt.Println("|---|---|---|---|---|---|---|")
	for _, c := range cfgs {
		fmt.Printf("| %s ", c.name)
		for qi, dq := range designQueries {
			runs := n
			if qi == 2 {
				runs = n / 5
			}
			asOf, _ := parseAsOf(dq.asOf)
			now := time.Now().UTC().Format(time.RFC3339)
			s, err := resolve(meta, dq.actor, "", asOf, now)
			if err != nil {
				panic(err)
			}
			v := mustV()
			b := defaultBudget
			if !c.deadline {
				b.deadline = 0
			}
			var ts []time.Duration
			for i := 0; i < runs; i++ {
				start := time.Now()
				if c.rebuild || i == 0 {
					v.built = ""
					if err := v.build(context.Background(), s, c.guarded); err != nil {
						panic(err)
					}
					if err := v.arm(c.auth, c.limits); err != nil {
						panic(err)
					}
				}
				r := v.exec(dq.sql, nil, b, nil)
				if r.err != nil || r.over != "" {
					panic(fmt.Sprint(r.err, r.over))
				}
				if i > 0 || c.rebuild {
					ts = append(ts, time.Since(start))
				}
			}
			v.close()
			fmt.Printf("| %s | %s ", ms(pct(ts, 0.5)), ms(pct(ts, 0.99)))
		}
		fmt.Println("|")
	}
	// G's parse and compile, and the per-request scope resolution, alone.
	fmt.Println()
	fmt.Println("| step alone | Q1 p50 | Q1 p99 | Q2 p50 | Q2 p99 | Q3 p50 | Q3 p99 |")
	fmt.Println("|---|---|---|---|---|---|---|")
	for _, step := range []string{"G parse + compile", "resolve scope (grants, kinds)"} {
		fmt.Printf("| %s ", step)
		for _, dq := range designQueries {
			asOf, _ := parseAsOf(dq.asOf)
			now := time.Now().UTC().Format(time.RFC3339)
			s, _ := resolve(meta, dq.actor, "", asOf, now)
			var ts []time.Duration
			for i := 0; i < n; i++ {
				start := time.Now()
				if step[0] == 'G' {
					sel, err := gParse(dq.sql)
					if err != nil {
						panic(err)
					}
					if _, err := gCompile(sel, s); err != nil {
						panic(err)
					}
				} else {
					resolve(meta, dq.actor, "", asOf, now)
				}
				ts = append(ts, time.Since(start))
			}
			fmt.Printf("| %s | %s ", us(pct(ts, 0.5)), us(pct(ts, 0.99)))
		}
		fmt.Println("|")
	}
}

func us(d time.Duration) string { return fmt.Sprintf("%dus", d.Microseconds()) }

// qs: the query-security spike. See README.md.
package main

import (
	"bufio"
	"context"
	"database/sql"
	"flag"
	"io"
	"fmt"
	"os"
	"strings"
	"time"
)

func usage() {
	fmt.Fprintln(os.Stderr, `usage:
  qs seed
  qs query --actor A [--tenant T] [--as-of RFC3339] [--mode v|g|gv] "SELECT ..."
  qs auth-log --actor A [--tenant T] [--as-of ...] [--mode v|gv] "SELECT ..."
  qs bench [overhead|budget|all]`)
	os.Exit(2)
}

var dbPath = "run/qs.db"

func main() {
	if p := os.Getenv("QS_DB"); p != "" {
		dbPath = p
	}
	if len(os.Args) < 2 {
		usage()
	}
	heapMB := int64(64)
	if h := os.Getenv("QS_HEAP_MB"); h != "" {
		fmt.Sscan(h, &heapMB)
	}
	if heapMB > 0 {
		setupHeap(heapMB << 20)
	}
	if d := os.Getenv("QS_EXPR_DEPTH"); d != "" {
		fmt.Sscan(d, &exprDepth)
	}
	switch os.Args[1] {
	case "seed":
		os.MkdirAll("run", 0o755)
		if err := seed(dbPath); err != nil {
			fmt.Fprintln(os.Stderr, "seed:", err)
			os.Exit(1)
		}
		fmt.Println("seeded", dbPath)
	case "query", "auth-log":
		os.Exit(cmdQuery(os.Args[1], os.Args[2:]))
	case "bench":
		cmdBench(os.Args[2:])
	default:
		usage()
	}
}

func openMeta() *sql.DB {
	db, err := sql.Open("sqlite", "file:"+dbPath+"?mode=ro")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	return db
}

func cmdQuery(cmd string, argv []string) int {
	fs := flag.NewFlagSet(cmd, flag.ExitOnError)
	actor := fs.String("actor", "", "actor")
	tenant := fs.String("tenant", "", "context tenant (default: the actor's home)")
	asOf := fs.String("as-of", "", "RFC 3339 time")
	mode := fs.String("mode", "v", "v, g or gv")
	fs.Parse(argv)
	if *actor == "" || fs.NArg() != 1 {
		usage()
	}
	meta := openMeta()
	defer meta.Close()
	v, err := openV(dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "open:", err)
		return 1
	}
	defer v.close()
	rq := request{actor: *actor, tenant: *tenant, asOf: *asOf, mode: *mode, sql: fs.Arg(0), guarded: true}
	if cmd == "auth-log" {
		v.logOn = true
	}
	s, sqlText, args, header, err := prepare(meta, v, rq)
	if err != nil {
		fmt.Fprintln(os.Stderr, v.scrub(err.Error()))
		return 1
	}
	v.log = nil // keep only the tenant query's calls
	if os.Getenv("QS_DEBUG_EQP") != "" { // server-side diagnosis only
		v.setAuthorizer(nil)
		rows, err := v.c.QueryContext(context.Background(), "EXPLAIN QUERY PLAN "+sqlText, args...)
		if err == nil {
			for rows.Next() {
				var a, b, c any
				var d string
				rows.Scan(&a, &b, &c, &d)
				fmt.Println("EQP", d)
			}
			rows.Close()
		}
		v.arm(rq.mode != "g", true)
	}
	b := defaultBudget
	if os.Getenv("QS_NO_WATCHDOG") != "" {
		b.watchdog = false
	}
	if d, ok := actorDeadline[*actor]; ok {
		b.deadline = d
	}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	var w io.Writer
	if cmd == "query" {
		w = out
	}
	if header != nil && w != nil {
		// G knows its own column names; print them instead of c0, c1.
		r := v.exec(sqlText, args, b, nil)
		r.header = header
		fmt.Fprintln(w, strings.Join(header, "\t"))
		for _, row := range r.rows {
			fmt.Fprintln(w, strings.Join(row, "\t"))
		}
		return finishQuery(out, r, s, *mode)
	}
	r := v.exec(sqlText, args, b, w)
	if cmd == "auth-log" {
		if rq.mode != "v" {
			fmt.Fprintf(out, "# compiled: %s  args=%v\n", v.scrub(sqlText), args)
		}
		for _, c := range v.log {
			fmt.Fprintf(out, "%-4s %-10s %q %q db=%q view=%q\n", c.Result, actionName(int(c.Action)), c.A, c.B, c.DB, v.scrub(c.View))
		}
	}
	return finishQuery(out, r, s, *mode)
}

func finishQuery(out *bufio.Writer, r *result, s *scope, mode string) int {
	switch {
	case r.over != "":
		out.Flush()
		fmt.Fprintf(os.Stderr, "over budget: %s\n", r.over)
		fmt.Fprintf(out, "# rows=%d elapsed=%s mode=%s over=%s\n", len(r.rows), ms(r.elapsed), mode, r.over)
		return 3
	case r.err != nil:
		out.Flush()
		fmt.Fprintln(os.Stderr, r.err)
		return 1
	}
	fmt.Fprintf(out, "# rows=%d elapsed=%s mode=%s coverage=%s\n", len(r.rows), ms(r.elapsed), mode, coverage(s.AsOf))
	return 0
}

func ms(d time.Duration) string { return fmt.Sprintf("%.2fms", float64(d.Microseconds())/1000) }

func actionName(a int) string {
	names := map[int]string{1: "CREATE_INDEX", 2: "CREATE_TABLE", 3: "CREATE_TEMP_INDEX", 4: "CREATE_TEMP_TABLE", 5: "CREATE_TEMP_TRIGGER",
		6: "CREATE_TEMP_VIEW", 7: "CREATE_TRIGGER", 8: "CREATE_VIEW", 9: "DELETE", 10: "DROP_INDEX", 11: "DROP_TABLE", 12: "DROP_TEMP_INDEX",
		13: "DROP_TEMP_TABLE", 14: "DROP_TEMP_TRIGGER", 15: "DROP_TEMP_VIEW", 16: "DROP_TRIGGER", 17: "DROP_VIEW", 18: "INSERT", 19: "PRAGMA",
		20: "READ", 21: "SELECT", 22: "TRANSACTION", 23: "UPDATE", 24: "ATTACH", 25: "DETACH", 26: "ALTER_TABLE", 27: "REINDEX", 28: "ANALYZE",
		29: "CREATE_VTABLE", 30: "DROP_VTABLE", 31: "FUNCTION", 32: "SAVEPOINT", 33: "RECURSIVE"}
	if n, ok := names[a]; ok {
		return n
	}
	return fmt.Sprint(a)
}


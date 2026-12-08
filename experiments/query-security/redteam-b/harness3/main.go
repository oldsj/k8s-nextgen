// qs: the query-security spike. See README.md.
package main

import (
	"bufio"
	"context"
	"database/sql"
	"flag"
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
	legacy = os.Getenv("QS_LEGACY") != ""
	viewSet = envOr("QS_VIEWS", viewSet)
	if l := os.Getenv("QS_LENGTH"); l != "" {
		fmt.Sscan(l, &lengthLimit)
	}
	switch os.Args[1] {
	case "worker":
		os.Exit(cmdWorker(os.Args[2:]))
	case "pair":
		os.Exit(cmdPair(os.Args[2:]))
	case "seedt":
		os.Exit(cmdSeedT(os.Args[2:]))
	case "storehold":
		os.Exit(cmdStoreHold(os.Args[2:]))
	case "wbench":
		os.Exit(cmdWBench(os.Args[2:]))
	case "ckpt":
		os.Exit(cmdCkpt(os.Args[2:]))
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
	db, err := sql.Open("sqlite", "file:"+dbPath+"?mode=ro"+immutableParam())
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
	execMode := fs.String("exec", envOr("QS_EXEC", "proc"), "proc (worker process per query, the fix round) or inproc (the first construction)")
	fs.Parse(argv)
	if *actor == "" || fs.NArg() != 1 {
		usage()
	}
	if cmd == "auth-log" {
		return cmdAuthLog(request{actor: *actor, tenant: *tenant, asOf: *asOf, mode: *mode, sql: fs.Arg(0), guarded: true})
	}
	rq := wreq{ID: newRef(), Actor: *actor, Tenant: *tenant, AsOf: *asOf, Mode: *mode, SQL: fs.Arg(0)}
	var res *wres
	switch *execMode {
	case "inproc":
		meta := openMeta()
		defer meta.Close()
		v, err := openV(dbPath)
		if err != nil {
			fmt.Fprintln(os.Stderr, "open:", err)
			return 1
		}
		defer v.close()
		res = runRequest(meta, v, rq)
	case "proc":
		cfg := supervisorConfigFromEnv()
		if os.Getenv("QS_READ_COPY") == "" {
			cfg.readCopy = 0 // one query per process: a copy would cost more than the query
		}
		sup := newSupervisor("proc", cfg)
		defer sup.close()
		res = sup.run(rq)
	default:
		usage()
	}
	if res.Detail != "" {
		serverLog(rq, res.Detail)
	}
	out := bufio.NewWriter(os.Stdout)
	defer out.Flush()
	if res.Header != nil {
		fmt.Fprintln(out, strings.Join(res.Header, "\t"))
	}
	for _, row := range res.Rows {
		fmt.Fprintln(out, strings.Join(row, "\t"))
	}
	el := ms(time.Duration(res.ElapsedUS) * time.Microsecond)
	switch {
	case res.Over != "":
		out.Flush()
		fmt.Fprintf(os.Stderr, "over budget: %s\n", res.Over)
		fmt.Fprintf(out, "# rows=%d elapsed=%s mode=%s exec=%s over=%s\n", len(res.Rows), el, *mode, *execMode, res.Over)
		return 3
	case res.Err != "":
		out.Flush()
		fmt.Fprintln(os.Stderr, res.Err)
		return 1
	}
	fmt.Fprintf(out, "# rows=%d elapsed=%s mode=%s exec=%s coverage=%s\n", len(res.Rows), el, *mode, *execMode, res.Coverage)
	return 0
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

// cmdAuthLog is the server-side diagnosis tool, in process.
func cmdAuthLog(rq request) int {
	meta := openMeta()
	defer meta.Close()
	v, err := openV(dbPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "open:", err)
		return 1
	}
	defer v.close()
	v.logOn = true
	_, sqlText, args, _, err := prepare(meta, v, rq)
	if err != nil {
		fmt.Fprintln(os.Stderr, v.scrub(err.Error()))
		return 1
	}
	v.log = nil
	if os.Getenv("QS_DEBUG_EQP") != "" {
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
		v.log = nil
	}
	r := v.exec(sqlText, args, defaultBudget, nil)
	if rq.mode != "v" {
		fmt.Printf("# compiled: %s  args=%v\n", v.scrub(sqlText), args)
	}
	for _, c := range v.log {
		fmt.Printf("%-4s %-10s %q %q db=%q view=%q\n", c.Result, actionName(int(c.Action)), c.A, c.B, c.DB, v.scrub(c.View))
	}
	fmt.Printf("# rows=%d over=%s err=%v\n", len(r.rows), r.over, r.err)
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

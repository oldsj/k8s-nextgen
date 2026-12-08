// Minimal checks of modernc.org/sqlite: the CTE-named-like-a-view authorizer
// spoof, the progress-handler slot, the heap limit and compiled-in vtables.
// Usage: go run ./probes/modernc [spoof|progress|heap|heap-memstatus|vtabs]
package main

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"reflect"
	"time"
	"unsafe"

	"modernc.org/libc"
	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"
)

func must(err error) {
	if err != nil {
		fmt.Println("ERR", err)
		os.Exit(1)
	}
}

func open() (*sql.DB, *sql.Conn) {
	db, err := sql.Open("sqlite", "file:"+os.TempDir()+"/qs-probe.db?_defensive=1")
	must(err)
	c, err := db.Conn(context.Background())
	must(err)
	return db, c
}

func main() {
	what := "spoof"
	if len(os.Args) > 1 {
		what = os.Args[1]
	}
	switch what {
	case "spoof":
		spoof()
	case "progress":
		progress()
	case "heap", "heap-memstatus":
		heap(what == "heap-memstatus")
	case "vtabs":
		vtabs()
	}
}

func spoof() {
	_, c := open()
	ctx := context.Background()
	for _, s := range []string{"DROP TABLE IF EXISTS obj", "CREATE TABLE obj(name, secret)", "INSERT INTO obj VALUES('a','s')",
		"CREATE TEMP VIEW w AS SELECT name FROM main.obj"} {
		_, err := c.ExecContext(ctx, s)
		must(err)
	}
	var log []string
	must(c.Raw(func(dc any) error {
		return dc.(sqlite.AuthorizerRegisterer).RegisterAuthorizer(func(a sqlite.AuthorizerActionCode, x, y, db, view string) sqlite.AuthorizerReturnCode {
			if a == sqlite.AuthRead {
				log = append(log, fmt.Sprintf("READ %s.%s db=%q view=%q", x, y, db, view))
			}
			return sqlite.AuthorizerOK
		})
	}))
	for _, q := range []string{
		"SELECT name FROM w",
		"WITH w AS (SELECT secret AS name FROM main.obj) SELECT name FROM w",
		"SELECT name FROM (SELECT secret AS name FROM main.obj) AS w",
	} {
		log = nil
		rows, err := c.QueryContext(ctx, q)
		must(err)
		rows.Close()
		fmt.Printf("%s\n   %v\n", q, log)
	}
}

// handle reads the unexported sqlite3* and TLS out of the driver connection.
func handle(dc any) (*libc.TLS, uintptr) {
	v := reflect.ValueOf(dc).Elem()
	db := uintptr(v.FieldByName("db").Uint())
	tls := (*libc.TLS)(unsafe.Pointer(v.FieldByName("tls").Pointer()))
	return tls, db
}

var ours int

func progressCB(_ *libc.TLS, _ uintptr) int32 { ours++; return 0 }

func progress() {
	_, c := open()
	q := "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r WHERE i < 2000000) SELECT count(*) FROM r"
	must(c.Raw(func(dc any) error {
		tls, db := handle(dc)
		cb := *(*uintptr)(unsafe.Pointer(&struct {
			f func(*libc.TLS, uintptr) int32
		}{progressCB}))
		sqlite3.Xsqlite3_progress_handler(tls, db, 1000, cb, 0)
		return nil
	}))
	var n int
	// No context deadline: our handler should be the one installed.
	must(c.QueryRowContext(context.Background(), q).Scan(&n))
	fmt.Println("after query without deadline: our progress callbacks =", ours)
	ours = 0
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	must(c.QueryRowContext(ctx, q).Scan(&n))
	cancel()
	fmt.Println("query with deadline: our progress callbacks =", ours)
	ours = 0
	must(c.QueryRowContext(context.Background(), q).Scan(&n))
	fmt.Println("next query without deadline: our progress callbacks =", ours)
	for _, d := range []time.Duration{10 * time.Millisecond, 50 * time.Millisecond} {
		ctx, cancel := context.WithTimeout(context.Background(), d)
		t := time.Now()
		err := c.QueryRowContext(ctx, "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT count(*) FROM r").Scan(&n)
		cancel()
		fmt.Printf("deadline %v: returned after %v err=%v\n", d, time.Since(t).Round(100*time.Microsecond), err)
	}
}

func heap(memstatus bool) {
	tls := libc.NewTLS()
	if memstatus {
		va := libc.Xmalloc(tls, 8)
		rc := sqlite3.Xsqlite3_config(tls, sqlite3.SQLITE_CONFIG_MEMSTATUS, libc.VaList(va, int32(1)))
		fmt.Println("sqlite3_config(MEMSTATUS,1) rc =", rc)
	}
	prev := sqlite3.Xsqlite3_hard_heap_limit64(tls, 64<<20)
	fmt.Println("hard_heap_limit64(64MB) previous =", prev, " now =", sqlite3.Xsqlite3_hard_heap_limit64(tls, -1))
	_, c := open()
	var n int64
	err := c.QueryRowContext(context.Background(), "SELECT length(randomblob(200000000))").Scan(&n)
	fmt.Println("randomblob(200MB):", n, err, " memory_used =", sqlite3.Xsqlite3_memory_used(tls))
	var s string
	err = c.QueryRowContext(context.Background(), "PRAGMA hard_heap_limit").Scan(&s)
	fmt.Println("PRAGMA hard_heap_limit =", s, err)
}

func vtabs() {
	_, c := open()
	ctx := context.Background()
	for _, q := range []string{"SELECT count(*) FROM sqlite_dbpage", "SELECT count(*) FROM dbstat",
		"SELECT group_concat(name) FROM pragma_module_list", "SELECT load_extension('x')"} {
		var s sql.NullString
		err := c.QueryRowContext(ctx, q).Scan(&s)
		fmt.Printf("%s -> %v %v\n", q, s.String, err)
	}
}

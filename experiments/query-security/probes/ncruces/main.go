// The same four checks as ../modernc against github.com/ncruces/go-sqlite3
// (SQLite compiled to WASM, run by wazero, no cgo).
package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/ncruces/go-sqlite3"
	_ "github.com/ncruces/go-sqlite3/embed"
)

func must(err error) {
	if err != nil {
		fmt.Println("ERR", err)
		os.Exit(1)
	}
}

func one(c *sqlite3.Conn, q string) (out string, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("PANIC recovered: %v", r)
		}
	}()
	st, _, err := c.Prepare(q)
	if err != nil {
		return "", err
	}
	defer st.Close()
	if st.Step() {
		return st.ColumnText(0), nil
	}
	return "", st.Err()
}

func main() {
	_ = 0
	c, err := sqlite3.Open(os.TempDir() + "/qs-probe-ncruces.db")
	must(err)
	_, err = c.Config(sqlite3.DBCONFIG_DEFENSIVE, true)
	must(err)
	for _, s := range []string{"DROP TABLE IF EXISTS obj", "CREATE TABLE obj(name, secret)", "INSERT INTO obj VALUES('a','s')",
		"CREATE TEMP VIEW w AS SELECT name FROM main.obj"} {
		must(c.Exec(s))
	}
	// 1. spoof
	var log []string
	v, _ := one(c, "SELECT sqlite_version()")
	fmt.Println("sqlite", v)
	must(c.SetAuthorizer(func(a sqlite3.AuthorizerActionCode, x, y, db, view string) sqlite3.AuthorizerReturnCode {
		if a == sqlite3.AUTH_READ {
			log = append(log, fmt.Sprintf("READ %s.%s db=%q view=%q", x, y, db, view))
		}
		return sqlite3.AUTH_OK
	}))
	for _, q := range []string{"SELECT name FROM w", "WITH w AS (SELECT secret AS name FROM main.obj) SELECT name FROM w"} {
		log = nil
		_, err := one(c, q)
		fmt.Printf("%s\n   %v err=%v\n", q, log, err)
	}
	// 2. interrupt latency (driver's own progress callback every 1000 ops)
	for _, d := range []time.Duration{10 * time.Millisecond, 50 * time.Millisecond} {
		ctx, cancel := context.WithTimeout(context.Background(), d)
		c.SetInterrupt(ctx)
		t := time.Now()
		_, err := one(c, "WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT count(*) FROM r")
		fmt.Printf("deadline %v: returned after %v err=%v\n", d, time.Since(t).Round(100*time.Microsecond), err)
		cancel()
		c.SetInterrupt(context.Background())
	}
	// 3. heap
	fmt.Println("HardHeapLimit(64MB) prev =", c.HardHeapLimit(64<<20))
	s, err := one(c, "SELECT length(randomblob(200000000))")
	fmt.Println("randomblob(200MB):", s, err)
	c.HardHeapLimit(0)
	s, err = one(c, "SELECT length(randomblob(200000000))")
	fmt.Println("randomblob(200MB), heap limit off (wasm memory cap only):", s, err)
	// 4. vtabs
	for _, q := range []string{"SELECT count(*) FROM sqlite_dbpage", "SELECT count(*) FROM dbstat",
		"SELECT group_concat(name) FROM pragma_module_list", "SELECT load_extension('x')"} {
		s, err := one(c, q)
		fmt.Printf("%s -> %v %v\n", q, s, err)
	}
}

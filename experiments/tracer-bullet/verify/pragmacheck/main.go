// Prints the pragmas the store's DSN really sets with modernc.org/sqlite.
package main

import (
	"database/sql"
	"fmt"
	"os"

	_ "modernc.org/sqlite"
)

func main() {
	d, _ := os.MkdirTemp("", "pc")
	for _, sync := range []string{"NORMAL", "FULL"} {
		db, err := sql.Open("sqlite", "file:"+d+"/x"+sync+".db?_journal_mode=WAL&_synchronous="+sync+"&_busy_timeout=5000")
		if err != nil {
			panic(err)
		}
		db.SetMaxOpenConns(1)
		var jm string
		var sy, bt int
		db.QueryRow("pragma journal_mode").Scan(&jm)
		db.QueryRow("pragma synchronous").Scan(&sy)
		db.QueryRow("pragma busy_timeout").Scan(&bt)
		fmt.Printf("asked synchronous=%s: journal_mode=%s synchronous=%d (0 OFF,1 NORMAL,2 FULL) busy_timeout=%d\n", sync, jm, sy, bt)
	}
}

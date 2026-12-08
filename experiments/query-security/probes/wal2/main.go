package main

import (
	"database/sql"
	"fmt"
	"os"

	_ "modernc.org/sqlite"
)

func main() {
	db, _ := sql.Open("sqlite", "file:"+os.TempDir()+"/qs-wal2.db")
	var m string
	err := db.QueryRow("PRAGMA journal_mode=wal2").Scan(&m)
	fmt.Println("journal_mode=wal2 ->", m, err)
	_, err = db.Exec("BEGIN CONCURRENT")
	fmt.Println("BEGIN CONCURRENT ->", err)
	rows, _ := db.Query("PRAGMA compile_options")
	for rows.Next() {
		var s string
		rows.Scan(&s)
		fmt.Print(s, " ")
	}
	fmt.Println()
}

package main

import (
	"flag"
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/store"
)

// debugDBCheck times the check a member runs on its database at every start, on a copy of a
// database file. It opens the file read-write, as a member does, so give it a copy.
func debugDBCheck(args []string) int {
	fs := flag.NewFlagSet("debug dbcheck", flag.ContinueOnError)
	db := fs.String("db", "", "the database file")
	how := fs.String("check", "full", "full (integrity_check) or quick (quick_check)")
	if err := fs.Parse(args); err != nil || *db == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen debug dbcheck --db FILE [--check full|quick]")
		return exitError
	}
	st, err := os.Stat(*db)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return exitError
	}
	took, err := store.CheckFile(*db, *how)
	fmt.Printf("%s check of %s (%.0f MB): %.0f ms", *how, *db, float64(st.Size())/1e6, float64(took.Microseconds())/1000)
	if err != nil {
		fmt.Printf("; %v\n", err)
		return exitError
	}
	fmt.Println("; ok")
	return exitOK
}

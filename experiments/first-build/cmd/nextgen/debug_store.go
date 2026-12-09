package main

import (
	"flag"
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/store"
)

const debugStoreUsage = "debug store --dir D --kind K"

// debugStore prints, for each revision of the kind K in the store in D, the live objects that
// read as it (plans/stage3.md, slice 3): "ticket revision 3: 500 live". It reads the database
// file only, and may run beside the server.
func debugStore(args []string) int {
	fs := flag.NewFlagSet("debug store", flag.ContinueOnError)
	dir := fs.String("dir", "nextgen-data", "the store's directory")
	kind := fs.String("kind", "", "the kind's name")
	if err := fs.Parse(args); err != nil || *kind == "" || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugStoreUsage)
		return exitError
	}
	counts, err := store.RevisionCounts(*dir, *kind)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug store:", err)
		return exitError
	}
	for _, c := range counts {
		how := "tables of its own"
		if c.Extends != 0 {
			how = fmt.Sprintf("extends revision %d", c.Extends)
		}
		fmt.Printf("%s revision %d: %d live (%s; tenant %s)\n", *kind, c.N, c.Live, how, c.Tenant)
	}
	return exitOK
}

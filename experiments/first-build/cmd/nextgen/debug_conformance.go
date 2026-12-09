package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/store/conformance"
)

const debugConformanceUsage = "debug conformance --dir D"

// debugConformance runs the store's conformance checks on a fresh store in --dir, printing
// "ok NAME" for each, or the first difference and exit 1. --child is the rebuild check's
// other process (hidden): it commits past a snapshot, prints the digest, and exits without
// closing the store.
func debugConformance(args []string) int {
	fs := flag.NewFlagSet("debug conformance", flag.ContinueOnError)
	dir := fs.String("dir", "", "a directory for a fresh store; empty or absent")
	child := fs.Bool("child", false, "")
	if fs.Parse(args) != nil || (*child && fs.NArg() != 1) || (!*child && (fs.NArg() > 0 || *dir == "")) {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugConformanceUsage)
		return exitError
	}
	ctx := context.Background()
	if *child {
		d, err := conformance.Child(ctx, fs.Arg(0))
		if err != nil {
			fmt.Fprintln(os.Stderr, "nextgen debug conformance --child:", err)
			os.Exit(exitError)
		}
		fmt.Println(d)
		os.Exit(exitOK) // without Close: the parent's Open rebuilds
	}
	self, err := os.Executable()
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug conformance:", err)
		return exitError
	}
	err = conformance.Run(ctx, *dir, []string{self, "debug", "conformance", "--child"}, os.Stdout)
	var f *conformance.Failure
	switch {
	case errors.As(err, &f):
		fmt.Println("FAIL", f.Check+":", f.What)
		return exitRejected
	case err != nil:
		fmt.Fprintln(os.Stderr, "nextgen debug conformance:", err)
		return exitError
	}
	return exitOK
}

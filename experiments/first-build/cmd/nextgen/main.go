// Command nextgen is the one binary: the server, the client commands, token, test and debug.
// Stage 1b slice 2 builds the debug mode only.
package main

import (
	"fmt"
	"os"
	"sort"
)

type mode struct {
	usage string
	run   func(args []string) int
}

// modes is the binary's mode table. Later slices add server, the client commands, token and
// test here.
var modes = map[string]mode{
	"debug": {debugUsage, runDebug},
}

// Exit codes: 0 ok, 1 error, 2 rejected, 3 over its share, 4 connection lost.
const (
	exitOK       = 0
	exitError    = 1
	exitRejected = 2
)

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(exitError)
	}
	m, ok := modes[os.Args[1]]
	if !ok {
		fmt.Fprintf(os.Stderr, "nextgen: no mode %q\n", os.Args[1])
		usage()
		os.Exit(exitError)
	}
	os.Exit(m.run(os.Args[2:]))
}

func usage() {
	var names []string
	for n := range modes {
		names = append(names, n)
	}
	sort.Strings(names)
	fmt.Fprintln(os.Stderr, "usage:")
	for _, n := range names {
		fmt.Fprintf(os.Stderr, "  nextgen %s\n", modes[n].usage)
	}
}

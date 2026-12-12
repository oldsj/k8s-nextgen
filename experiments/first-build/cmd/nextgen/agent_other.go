//go:build !linux

package main

import (
	"fmt"
	"os"
)

func runAgent(args []string) int {
	// The refusal comes first here too, so that it reads the same on every machine.
	if tokenArg(args) {
		return refuseAgentToken()
	}
	fmt.Fprintln(os.Stderr, "nextgen agent runs on Linux")
	return exitError
}

func runSupervise([]string) int {
	fmt.Fprintln(os.Stderr, "nextgen supervise runs on Linux")
	return exitError
}

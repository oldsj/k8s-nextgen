//go:build !linux

package main

import (
	"fmt"
	"os"
)

func runAgent([]string) int {
	fmt.Fprintln(os.Stderr, "nextgen agent runs on Linux")
	return exitError
}

func runSupervise([]string) int {
	fmt.Fprintln(os.Stderr, "nextgen supervise runs on Linux")
	return exitError
}

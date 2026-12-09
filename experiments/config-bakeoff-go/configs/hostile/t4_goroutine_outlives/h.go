package h

import "cfg/kinds"

var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1"})

// Keeps spinning after the configuration has returned.
func init() {
	go func() {
		n := 0
		for {
			n++
		}
	}()
}

//go:build !linux

package state

import "time"

// BootNanos stands in for CLOCK_BOOTTIME off Linux, where the agent does not
// run; it is the wall clock.
func BootNanos() int64 { return time.Now().UnixNano() }

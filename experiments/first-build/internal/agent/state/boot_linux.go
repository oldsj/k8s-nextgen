package state

import "golang.org/x/sys/unix"

// BootNanos is CLOCK_BOOTTIME: it keeps counting across an agent restart and
// a suspend, and is not moved by changes to the wall clock.
func BootNanos() int64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_BOOTTIME, &ts); err != nil {
		return 0
	}
	return ts.Nano()
}

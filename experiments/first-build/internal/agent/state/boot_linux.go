package state

import (
	"fmt"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// BootNanos is CLOCK_BOOTTIME: it keeps counting across an agent restart and
// a suspend, and is not moved by changes to the wall clock.
func BootNanos() int64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_BOOTTIME, &ts); err != nil {
		return 0
	}
	return ts.Nano()
}

// BootIDPath is the kernel's boot ID, new at every boot.
const BootIDPath = "/proc/sys/kernel/random/boot_id"

// BootID reads the boot ID from path, or from BootIDPath when path is "". A test reads
// another file in its place, to show a new boot without rebooting.
func BootID(path string) (string, error) {
	if path == "" {
		path = BootIDPath
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	id := strings.TrimSpace(string(b))
	if id == "" {
		return "", fmt.Errorf("%s is empty", path)
	}
	return id, nil
}

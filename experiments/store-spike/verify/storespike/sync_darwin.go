package main

import (
	"os"
	"syscall"
)

// raftSyncMode on macOS: "full" = F_FULLFSYNC (what Go's File.Sync does), "barrier" = F_BARRIERFSYNC,
// "fsync" = plain fsync (reaches the drive's cache only).
var raftSyncMode = os.Getenv("RAFT_SYNC")

func raftSync(f *os.File) error {
	switch raftSyncMode {
	case "barrier":
		_, _, e := syscall.Syscall(syscall.SYS_FCNTL, f.Fd(), 85, 0)
		if e != 0 {
			return e
		}
		return nil
	case "fsync":
		return syscall.Fsync(int(f.Fd()))
	}
	return f.Sync()
}

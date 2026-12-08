package main

import (
	"os"
	"syscall"
)

const fFULLFSYNC = 51

func datasync(f *os.File, mode string) error {
	if mode == "fullfsync" {
		_, _, e := syscall.Syscall(syscall.SYS_FCNTL, f.Fd(), fFULLFSYNC, 0)
		if e != 0 {
			return e
		}
		return nil
	}
	if mode == "barrier" {
		_, _, e := syscall.Syscall(syscall.SYS_FCNTL, f.Fd(), 85, 0) // F_BARRIERFSYNC
		if e != 0 {
			return e
		}
		return nil
	}
	return syscall.Fsync(int(f.Fd()))
}

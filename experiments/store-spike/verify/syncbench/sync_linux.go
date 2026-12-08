package main

import (
	"os"
	"syscall"
)

func datasync(f *os.File, mode string) error { return syscall.Fdatasync(int(f.Fd())) }

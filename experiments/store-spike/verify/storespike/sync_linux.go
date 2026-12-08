//go:build !darwin

package main

import "os"

func raftSync(f *os.File) error { return f.Sync() }

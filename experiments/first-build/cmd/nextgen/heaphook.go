package main

import (
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/pprof"
	"syscall"
	"time"
)

// heapDir is where a test hook writes heap profiles. With NEXTGEN_TEST_HOOKS=1, each SIGUSR2
// makes the process collect garbage, then write its live heap as a pprof profile and one line of
// memory statistics. Nothing listens: the signal and the file are the whole interface.
const heapDir = "/var/tmp/nextgen-heap"

func init() {
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return
	}
	c := make(chan os.Signal, 1)
	signal.Notify(c, syscall.SIGUSR2)
	go func() {
		n := 0
		for range c {
			n++
			writeHeap(n)
		}
	}()
}

func writeHeap(n int) {
	if os.MkdirAll(heapDir, 0o700) != nil {
		return
	}
	name := "nextgen"
	if len(os.Args) > 1 {
		name = os.Args[1]
	}
	base := filepath.Join(heapDir, fmt.Sprintf("%s-%d-%d", name, os.Getpid(), n))
	runtime.GC()
	f, err := os.OpenFile(base+".pprof", os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	pprof.WriteHeapProfile(f)
	f.Close()
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	line := fmt.Sprintf("%s heap_inuse_kib %d heap_alloc_kib %d heap_idle_kib %d heap_released_kib %d stack_kib %d sys_kib %d goroutines %d objects %d\n",
		time.Now().UTC().Format(time.RFC3339), m.HeapInuse>>10, m.HeapAlloc>>10, m.HeapIdle>>10, m.HeapReleased>>10, m.StackInuse>>10, m.Sys>>10, runtime.NumGoroutine(), m.HeapObjects)
	os.WriteFile(base+".txt", []byte(line), 0o600)
}

// syncbench: latency of small synchronous writes. Usage: syncbench DIR [n] [mode]
// mode: append (write 4 KB at end of file, then fdatasync; like a raft log),
//       overwrite (rewrite 4 KB blocks of a preallocated 64 MiB file, then fdatasync),
//       fullfsync (darwin only: append then F_FULLFSYNC).
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"time"
)

func main() {
	dir := os.Args[1]
	n := 10000
	if len(os.Args) > 2 {
		n, _ = strconv.Atoi(os.Args[2])
	}
	mode := "append"
	if len(os.Args) > 3 {
		mode = os.Args[3]
	}
	p := filepath.Join(dir, "syncbench.dat")
	os.Remove(p)
	f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		panic(err)
	}
	defer os.Remove(p)
	buf := make([]byte, 4096)
	for i := range buf {
		buf[i] = byte(i)
	}
	if mode == "overwrite" {
		big := make([]byte, 1<<20)
		for i := 0; i < 64; i++ {
			f.Write(big)
		}
		f.Sync()
	}
	lat := make([]time.Duration, 0, n)
	start := time.Now()
	for i := 0; i < n; i++ {
		buf[0] = byte(i)
		t := time.Now()
		var err error
		if mode == "overwrite" {
			_, err = f.WriteAt(buf, int64(i%16384)*4096)
		} else {
			_, err = f.Write(buf)
		}
		if err != nil {
			panic(err)
		}
		if err := datasync(f, mode); err != nil {
			panic(err)
		}
		lat = append(lat, time.Since(t))
	}
	el := time.Since(start)
	sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
	q := func(x float64) float64 { return float64(lat[int(x*float64(n-1))].Microseconds()) / 1000 }
	fmt.Printf("dir=%s mode=%s n=%d rate=%.0f/s p50=%.3fms p90=%.3fms p99=%.3fms p99.9=%.3fms max=%.3fms\n",
		dir, mode, n, float64(n)/el.Seconds(), q(.5), q(.9), q(.99), q(.999), float64(lat[n-1].Microseconds())/1000)
}

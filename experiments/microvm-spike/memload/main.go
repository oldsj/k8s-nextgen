// memload: fill, dirty or randomly read guest memory for the microvm spike.
package main

import (
	"flag"
	"fmt"
	"math/rand"
	"os"
	"time"
)

func main() {
	mode := flag.String("mode", "fill", "fill|dirty|touch")
	mib := flag.Int("mib", 512, "MiB of memory to use")
	rate := flag.Int("rate", 64, "dirty: MiB/s of pages to dirty")
	secs := flag.Int("s", 10, "touch: seconds to run")
	flag.Parse()
	n := *mib << 20
	b := make([]byte, n)
	for i := 0; i < n; i += 4096 {
		b[i] = 1
	}
	switch *mode {
	case "fill":
		fmt.Printf("filled %d MiB\n", *mib)
		for {
			time.Sleep(time.Hour)
		}
	case "dirty":
		pages := n / 4096
		perTick := (*rate << 20) / 4096 / 100 // 10 ms ticks
		if perTick < 1 {
			perTick = 1
		}
		p, v := 0, byte(0)
		t := time.NewTicker(10 * time.Millisecond)
		fmt.Printf("dirtying %d MiB at %d MiB/s\n", *mib, *rate)
		for range t.C {
			v++
			for j := 0; j < perTick; j++ {
				b[p*4096] = v
				p++
				if p == pages {
					p = 0
				}
			}
		}
	case "touch":
		r := rand.New(rand.NewSource(1))
		words := n / 8
		var sum, reads uint64
		end := time.Now().Add(time.Duration(*secs) * time.Second)
		for time.Now().Before(end) {
			for k := 0; k < 100000; k++ {
				sum += uint64(b[(r.Intn(words))*8])
			}
			reads += 100000
		}
		fmt.Printf("reads/s %.0f (sum %d)\n", float64(reads)/float64(*secs), sum)
	default:
		os.Exit(2)
	}
}

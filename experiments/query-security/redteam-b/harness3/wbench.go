package main

// qs wbench: the cost of running tenant queries in worker processes. For
// each design query and each way of running it, N sequential runs; reports
// the median end-to-end time seen by the supervisor, and for workers the
// median spawn-to-ready time and the median time SQLite spent.

import (
	"flag"
	"fmt"
	"os"
	"sort"
	"time"
)

func med(xs []int64) float64 {
	if len(xs) == 0 {
		return 0
	}
	s := append([]int64(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	return float64(s[len(s)/2]) / 1000
}

func cmdWBench(argv []string) int {
	fs := flag.NewFlagSet("wbench", flag.ExitOnError)
	n := fs.Int("n", 30, "runs per cell")
	execs := fs.String("exec", "inproc,proc,pool", "")
	mode := fs.String("mode", "v", "")
	fs.Parse(argv)
	cfg := supervisorConfigFromEnv()
	fmt.Printf("cgroup %q method %s, worker memory %d MB, SQLite heap %d MB, %d runs per cell, mode %s\n\n",
		cfg.cgRoot, cfg.cgMethod, cfg.workerMem>>20, cfg.workerHeap, *n, *mode)
	fmt.Println("| query | exec | end-to-end p50 ms | spawn-to-ready p50 ms | SQLite p50 ms | failures |")
	fmt.Println("|---|---|---|---|---|---|")
	for _, e := range splitComma(*execs) {
		var sup *supervisor
		if e != "inproc" {
			sup = newSupervisor(e, cfg)
		}
		for _, dq := range designQueries {
			var tot, spawn, sq []int64
			fail := 0
			for i := 0; i < *n; i++ {
				rq := wreq{ID: newRef(), Actor: dq.actor, AsOf: dq.asOf, Mode: *mode, SQL: dq.sql}
				var r *wres
				if sup == nil {
					t := time.Now()
					meta := openMeta()
					v, err := openV(dbPath)
					if err != nil {
						fmt.Fprintln(os.Stderr, err)
						return 1
					}
					r = runRequest(meta, v, rq)
					v.close()
					meta.Close()
					r.TotalUS = time.Since(t).Microseconds()
				} else {
					r = sup.run(rq)
				}
				if r.Err != "" || r.Over != "" {
					fail++
					continue
				}
				tot = append(tot, r.TotalUS)
				spawn = append(spawn, r.SpawnUS)
				sq = append(sq, r.ElapsedUS)
			}
			fmt.Printf("| %s | %s | %.2f | %.2f | %.2f | %d |\n", dq.name, e, med(tot), med(spawn), med(sq), fail)
		}
		if sup != nil {
			sup.close()
		}
	}
	return 0
}

func splitComma(s string) []string {
	var out []string
	cur := ""
	for _, c := range s {
		if c == ',' {
			out = append(out, cur)
			cur = ""
			continue
		}
		cur += string(c)
	}
	return append(out, cur)
}

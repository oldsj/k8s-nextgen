package main

// Second fix round tools.
//   qs seedt          add tenants root/u1..root/u8 (actor uN reads root/uN),
//                     each with 5,000 instances, for CPU contention runs (B5)
//   qs storehold      B7: red team B's walhold experiment (a writer inserts a
//                     4 kB row every 20 ms and runs a PASSIVE checkpoint after
//                     each, TRUNCATE every 25th; -k loops of alice's
//                     deadline-length query keep her slots busy), with a
//                     mechanism: -mech none | copy | gate.

import (
	"database/sql"
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

func cmdSeedT(argv []string) int {
	db, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	defer db.Close()
	for i := 1; i <= 8; i++ {
		t := fmt.Sprintf("root/u%d", i)
		stmts := []string{
			fmt.Sprintf(`INSERT INTO tenants VALUES('%s','root')`, t),
			fmt.Sprintf(`INSERT INTO grants VALUES('u%d','%s','2026-01-01T00:00:00Z','9999-01-01T00:00:00Z')`, i, t),
			fmt.Sprintf(`WITH RECURSIVE s(j) AS (SELECT 0 UNION ALL SELECT j+1 FROM s WHERE j<4999) INSERT INTO objects SELECT %d+j,'%s',2,1,'u%d-'||j,'{"node":"n1","state":"running","revision":7}','2026-11-30T00:00:00Z','9999-12-31T00:00:00Z' FROM s`, 1000000*i, t, i),
		}
		for _, s := range stmts {
			if _, err := db.Exec(s); err != nil {
				fmt.Println(err)
				return 1
			}
		}
	}
	fmt.Println("added tenants root/u1..root/u8 with 5,000 instances each")
	return 0
}

func dpct(xs []time.Duration, q float64) time.Duration {
	if len(xs) == 0 {
		return 0
	}
	s := append([]time.Duration(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	return s[int(q*float64(len(s)-1))]
}

func cmdStoreHold(argv []string) int {
	fs := flag.NewFlagSet("storehold", flag.ExitOnError)
	execM := fs.String("exec", "pool", "")
	k := fs.Int("k", 4, "attacker loops")
	attack := fs.String("attack", "SELECT count(*) FROM instance a, instance b", "")
	dur := fs.Duration("for", 10*time.Second, "")
	jmode := fs.String("journal", "wal", "wal or delete")
	mech := fs.String("mech", "none", "none, copy (workers read a copy refreshed every -period), gate (the store quiesces queries for a TRUNCATE every -period)")
	period := fs.Duration("period", time.Second, "")
	busy := fs.Int("busy", 0, "writer busy_timeout, ms")
	fs.Parse(argv)
	w, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	w.SetMaxOpenConns(1)
	var jm string
	w.QueryRow("PRAGMA journal_mode=" + *jmode).Scan(&jm)
	w.Exec("PRAGMA wal_autocheckpoint=0")
	w.Exec(fmt.Sprintf("PRAGMA busy_timeout=%d", *busy))
	w.Exec("PRAGMA wal_checkpoint(TRUNCATE)")
	cfg := supervisorConfigFromEnv()
	cfg.readCopy = 0
	if *mech == "copy" {
		cfg.readCopy = *period
	}
	sup := newSupervisor(*execM, cfg)
	defer sup.close()
	fmt.Printf("journal_mode=%s mech=%s period=%v exec=%s attacker loops=%d busy_timeout=%dms\n", jm, *mech, *period, *execM, *k, *busy)
	stop := time.Now().Add(*dur)
	var mu sync.Mutex
	aOut := map[string]int{}
	var vLat []time.Duration
	var wg sync.WaitGroup
	for i := 0; i < *k; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			time.Sleep(time.Duration(i) * 55 * time.Millisecond)
			for time.Now().Before(stop) {
				r := sup.run(wreq{ID: newRef(), Actor: "alice", Mode: "v", SQL: *attack})
				o := "ok"
				if r.Over != "" {
					o = "over:" + r.Over
				} else if r.Err != "" {
					o = "err"
				}
				mu.Lock()
				aOut[o]++
				mu.Unlock()
			}
		}(i)
	}
	// bob's ordinary query, to see what the mechanism costs other tenants
	wg.Add(1)
	go func() {
		defer wg.Done()
		for time.Now().Before(stop) {
			r := sup.run(wreq{ID: newRef(), Actor: "bob", Mode: "v", SQL: "SELECT name, node FROM instance ORDER BY node, name LIMIT 20"})
			mu.Lock()
			if r.Over == "" && r.Err == "" {
				vLat = append(vLat, time.Duration(r.TotalUS)*time.Microsecond)
			} else {
				aOut["bob failed:"+r.Over+r.Err]++
			}
			mu.Unlock()
			time.Sleep(50 * time.Millisecond)
		}
	}()
	var gateWg sync.WaitGroup
	var gateD []time.Duration
	gates, gateOK := 0, 0
	if *mech == "gate" {
		gateWg.Add(1)
		go func() {
			defer gateWg.Done()
			t := time.NewTicker(*period)
			defer t.Stop()
			for time.Now().Before(stop) {
				<-t.C
				d := sup.Quiesce(func() {
					var b2, l2, d2 int
					w.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&b2, &l2, &d2)
					gates++
					if b2 == 0 {
						gateOK++
					}
				})
				gateD = append(gateD, d)
			}
		}()
	}
	t0 := time.Now()
	resets, tries, insOK := 0, 0, 0
	insErr := map[string]int{}
	var insLat []time.Duration
	var maxWal int64
	payload := strings.Repeat("x", 4000)
	for i := 0; time.Now().Before(stop); i++ {
		ti := time.Now()
		_, err := w.Exec(`INSERT INTO tenants VALUES(?, 'root')`, fmt.Sprintf("w%d-%s", i, payload))
		insLat = append(insLat, time.Since(ti))
		if err != nil {
			insErr[firstWords(err.Error())]++
		} else {
			insOK++
		}
		var busy, logn, done int
		w.QueryRow("PRAGMA wal_checkpoint(PASSIVE)").Scan(&busy, &logn, &done)
		if i%25 == 0 && *mech != "gate" {
			var b2, l2, d2 int
			w.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&b2, &l2, &d2)
			tries++
			if b2 == 0 {
				resets++
			}
		}
		if st, _ := os.Stat(dbPath + "-wal"); st != nil && st.Size() > maxWal {
			maxWal = st.Size()
		}
		if i%50 == 0 {
			var sz int64
			if st, _ := os.Stat(dbPath + "-wal"); st != nil {
				sz = st.Size()
			}
			fmt.Printf("%6.0f ms  wal=%6.2f MB\n", ms64(time.Since(t0)), float64(sz)/(1<<20))
		}
		time.Sleep(20 * time.Millisecond)
	}
	wg.Wait()
	gateWg.Wait()
	var endWal int64
	if st, _ := os.Stat(dbPath + "-wal"); st != nil {
		endWal = st.Size()
	}
	var ks []string
	for k, v := range aOut {
		ks = append(ks, fmt.Sprintf("%s=%d", k, v))
	}
	sort.Strings(ks)
	fmt.Printf("attacker and bob: %s\n", strings.Join(ks, " "))
	fmt.Printf("bob latency p50=%s p99=%s max=%s (n=%d)\n", ms(dpct(vLat, .5)), ms(dpct(vLat, .99)), ms(dpct(vLat, 1)), len(vLat))
	if *mech == "gate" {
		fmt.Printf("gate: %d quiesces, TRUNCATE succeeded %d; quiesce time p50=%s max=%s\n", gates, gateOK, ms(dpct(gateD, .5)), ms(dpct(gateD, 1)))
	} else {
		fmt.Printf("TRUNCATE succeeded %d of %d tries\n", resets, tries)
	}
	if sup.copy != nil {
		var cd []time.Duration
		for _, u := range sup.copy.Stats.CopyUS {
			cd = append(cd, time.Duration(u)*time.Microsecond)
		}
		fmt.Printf("read copy: %d copies, copy time p50=%s max=%s\n", sup.copy.Stats.Copies, ms(dpct(cd, .5)), ms(dpct(cd, 1)))
	}
	fmt.Printf("inserts ok %d, failed %v; insert latency p50=%s p99=%s max=%s\n", insOK, insErr, ms(dpct(insLat, .5)), ms(dpct(insLat, .99)), ms(dpct(insLat, 1)))
	fmt.Printf("WAL max %.2f MB, at end %.2f MB\n", float64(maxWal)/(1<<20), float64(endWal)/(1<<20))
	return 0
}

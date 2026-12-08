package main

import (
	"database/sql"
	"fmt"
	"log"
	"math/rand"
	"os"
	"strings"
	"time"
)

func openWriter(path, sync string) *sql.DB {
	db, err := sql.Open(driverName, path)
	if err != nil {
		log.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)
	for _, p := range []string{"PRAGMA journal_mode=WAL", "PRAGMA synchronous=" + sync, "PRAGMA journal_size_limit=67108864", "PRAGMA cache_size=-1048576", "PRAGMA busy_timeout=10000"} {
		if _, err := db.Exec(p); err != nil {
			log.Fatalf("%s: %v", p, err)
		}
	}
	return db
}

func seedCmd(size, out string) {
	env, ok := envelopes[size]
	if !ok {
		log.Fatal("size homelab|5k")
	}
	os.Remove(out)
	os.Remove(out + "-wal")
	os.Remove(out + "-shm")
	db := openWriter(out, "OFF")
	createSchema(db)
	r := rand.New(rand.NewSource(42))
	start := time.Now()
	type ins struct {
		kind string
		rev  int
		vals [][]any
	}
	bulk := func(kind string, n int, gen func(i int) []any) {
		cols := "id,rev," + colList(kind, 1)
		ph := strings.TrimSuffix(strings.Repeat("?,", len(colsOf(kind, 1))+2), ",")
		qc := fmt.Sprintf("INSERT INTO %s(%s) VALUES(%s)", curTable(kind, 1), cols, ph)
		hp := histTable(kind, 1, 0)
		for _, q := range tableDDL(hp, kind, 1, true) {
			mustExec(db, q)
		}
		mustExec(db, `INSERT OR REPLACE INTO partitions VALUES(?,1,0,0,NULL)`, kind)
		qh := fmt.Sprintf("INSERT INTO %s(%s) VALUES(%s)", hp, cols, ph)
		for lo := 0; lo < n; lo += 50000 {
			tx, err := db.Begin()
			if err != nil {
				log.Fatal(err)
			}
			sc, _ := tx.Prepare(qc)
			sh, _ := tx.Prepare(qh)
			for i := lo; i < lo+50000 && i < n; i++ {
				v := gen(i)
				if _, err := sc.Exec(v...); err != nil {
					log.Fatal(err)
				}
				if _, err := sh.Exec(v...); err != nil {
					log.Fatal(err)
				}
			}
			if err := tx.Commit(); err != nil {
				log.Fatal(err)
			}
		}
		log.Printf("seeded %d %s in %v", n, kind, time.Since(start))
	}
	bulk("node", env.nodes, func(i int) []any { return []any{nodeID(i), 0, zoneOf(i), 64000, 262144} })
	bulk("workload", env.workloads, func(i int) []any {
		return []any{workloadID(i), 0, tenantID(env.wlTenant(i)), fmt.Sprintf("app-%d", i)}
	})
	bulk("instance", env.instances, func(i int) []any {
		w := env.instWorkload(i)
		return []any{instanceID(i), 0, tenantID(env.wlTenant(w)), workloadID(w), nodeID(r.Intn(env.nodes)), 250, 512, "initial", facts(r), "seed", ""}
	})
	bulk("scale", env.workloads, func(i int) []any {
		return []any{scaleID(i), 0, tenantID(env.wlTenant(i)), 3, "initial", facts(r), "seed", ""}
	})
	nf := env.total - env.nodes - 2*env.workloads - env.instances
	bulk("filler", nf, func(i int) []any {
		return []any{fmt.Sprintf("f-%07d", i), 0, tenantID(i % env.tenants), body(r, 300)}
	})
	mustExec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
	db.Close()
	st, _ := os.Stat(out)
	log.Printf("seed %s done: %d objects, %d bytes, %v", size, env.total, st.Size(), time.Since(start))
}

package main

import (
	"fmt"
	"os"
	"strings"
	"time"
)

// revs builds nk kinds with nr revisions each, as A would keep them after nr-1 incompatible migrations:
// every revision keeps its history tables (one per partition) and history view; only the last revision has
// a current table. B keeps two views per revision and nothing physical. One tx per kind.
func revs(path string, nk, nr, parts int) {
	for _, layout := range []string{"A", "B"} {
		p := fmt.Sprintf("%s-%s.db", path, layout)
		os.Remove(p)
		os.Remove(p + "-wal")
		os.Remove(p + "-shm")
		w := open(p, 65536, 0, "&_txlock=immediate")
		tx, _ := w.Begin()
		baseDDL(tx, layout, parts)
		must(tx.Commit())
		s := time.Now()
		for k := 0; k < nk; k++ {
			tx, _ := w.Begin()
			for r := 1; r <= nr; r++ {
				createKind(tx, layout, kname(k), r, parts, r == nr)
			}
			must(tx.Commit())
		}
		var objs, sqlLen int
		w.QueryRow(`SELECT count(*), sum(length(sql)) FROM sqlite_schema`).Scan(&objs, &sqlLen)
		ex(w, `PRAGMA wal_checkpoint(TRUNCATE)`)
		var tables int
		w.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE type='table'`).Scan(&tables)
		report("revsbuild layout=%s kinds=%d revisions=%d parts=%d tables=%d schema_objects=%d schema_sql_bytes=%d file=%.1f MiB build=%s",
			layout, nk, nr, parts, tables, objs, sqlLen, float64(fsize(p))/(1<<20), time.Since(s).Round(time.Millisecond))
		w.Close()
	}
}

// revsMeasure: one object's history across all revisions, and the whole kind as of R, on each file.
func revsMeasure(path string) {
	for _, layout := range []string{"A", "B"} {
		p := fmt.Sprintf("%s-%s.db", path, layout)
		db := open(p, 2000, 0, "")
		var nr, nk int
		db.QueryRow(`SELECT max(kind_rev), count(DISTINCT kind) FROM kind_revs`).Scan(&nr, &nk)
		var opens []time.Duration
		for i := 0; i < 5; i++ {
			s := time.Now()
			x := open(p, 2000, 0, "&_pragma=query_only(1)")
			runQ(x, fmt.Sprintf(`SELECT * FROM "%s" WHERE id = ?`, kname(0)), "o1")
			opens = append(opens, time.Since(s))
			x.Close()
		}
		k := kname(nk / 2)
		var arms []string
		for r := 1; r <= nr; r++ {
			arms = append(arms, fmt.Sprintf("SELECT %d AS kind_rev, rev, op, a FROM hv_%s_r%d WHERE id = ?1", r, k, r))
		}
		hist := strings.Join(arms, " UNION ALL ") + " ORDER BY rev"
		var asof []string
		for r := 1; r <= nr; r++ {
			asof = append(asof, fmt.Sprintf("SELECT id, rev, op, a FROM hv_%s_r%d WHERE rev <= ?1", k, r))
		}
		whole := `SELECT count(*) FROM (SELECT *, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn FROM (` + strings.Join(asof, " UNION ALL ") + `)) WHERE rn = 1 AND op = 'put'`
		for _, q := range []struct{ n, s string }{{"history of one object across all revisions", hist}, {"whole kind as of R across all revisions", whole}} {
			var prep, run []time.Duration
			var nodes int
			for i := 0; i < 50; i++ {
				s := time.Now()
				st, err := db.Prepare(q.s)
				if err != nil {
					report("revsm layout=%s %s: prepare error %v", layout, q.n, err)
					break
				}
				prep = append(prep, time.Since(s))
				s = time.Now()
				rows, err := st.Query("o1")
				must(err)
				for rows.Next() {
				}
				rows.Close()
				run = append(run, time.Since(s))
				st.Close()
			}
			rows, _ := db.Query("EXPLAIN QUERY PLAN "+q.s, "o1")
			for rows.Next() {
				nodes++
			}
			rows.Close()
			report("revsm layout=%s kinds=%d revisions=%d %s (%d arms): prepare %v | run (empty tables) %v | plan lines=%d", layout, nk, nr, q.n, nr, sum(prep), sum(run), nodes)
		}
		report("revsm layout=%s open+first query %v", layout, sum(opens))
		db.Close()
	}
}

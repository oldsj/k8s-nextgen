package main

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"time"
)

// kindRevAt is the translation layer's first step: which revision of a
// kind was current at store revision R, and what columns it had.
func kindRevAt(db *sql.DB, kind string, R int64) (int, []string) {
	var kr int
	var cj string
	must(db.QueryRow(`SELECT kind_rev, cols FROM kind_revs WHERE kind=? AND from_rev<=? AND (to_rev IS NULL OR to_rev>=?) ORDER BY kind_rev DESC LIMIT 1`, kind, R, R).Scan(&kr, &cj))
	var cols []string
	json.Unmarshal([]byte(cj), &cols)
	return kr, cols
}

func has(cols []string, c string) bool {
	for _, x := range cols {
		if x == c {
			return true
		}
	}
	return false
}

func dumpRows(db *sql.DB, q string, args ...any) string {
	rows, err := db.Query(q, args...)
	if err != nil {
		return "ERROR: " + err.Error()
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	var sb strings.Builder
	sb.WriteString("  columns: " + strings.Join(cols, ", ") + "\n")
	for rows.Next() {
		v := make([]any, len(cols))
		p := make([]any, len(cols))
		for i := range v {
			p[i] = &v[i]
		}
		rows.Scan(p...)
		var parts []string
		for _, x := range v {
			s := fmt.Sprint(x)
			if b, ok := x.([]byte); ok {
				s = string(b)
			}
			if x == nil {
				s = "NULL"
			}
			if len(s) > 40 {
				s = s[:37] + "..."
			}
			parts = append(parts, s)
		}
		sb.WriteString("  | " + strings.Join(parts, " | ") + "\n")
	}
	if err := rows.Err(); err != nil {
		sb.WriteString("  ERROR: " + err.Error() + "\n")
	}
	return sb.String()
}

func (b *benchCtx) timeQ(name, q string, runs int, args func() []any) {
	b.explain(name, q, args())
	var lat []time.Duration
	nr := 0
	for i := 0; i < runs; i++ {
		s := time.Now()
		n, _, err := runQuery(b.reader, q, args())
		if err != nil {
			report("asof layout=%s q=%s ERROR %v", b.l.name, name, err)
			return
		}
		lat = append(lat, time.Since(s))
		nr += n
	}
	st := summarize(lat)
	report("asof layout=%s q=%s runs=%d p50_ms=%s p99_ms=%s avg_rows=%.1f", b.l.name, name, runs, ms(st.p50), ms(st.p99), float64(nr)/float64(runs))
}

func pointAsOf(kr int) string {
	return fmt.Sprintf(`SELECT * FROM hv_instance_r%d WHERE id = ?1 AND rev <= ?2 ORDER BY rev DESC LIMIT 1`, kr)
}

func setAsOf(kr int) string {
	return fmt.Sprintf(`SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn FROM hv_instance_r%d WHERE rev <= ?1) WHERE rn = 1 AND op = 'put'`, kr)
}

func (b *benchCtx) asof() {
	var r1to, r2from int64
	must(b.l.db.QueryRow(`SELECT to_rev FROM kind_revs WHERE kind='instance' AND kind_rev=1`).Scan(&r1to))
	must(b.l.db.QueryRow(`SELECT from_rev FROM kind_revs WHERE kind='instance' AND kind_rev=2`).Scan(&r2from))
	Rb, Ra := r1to, getRev(b.l.db)
	x := instID(b.r.IntN(b.sz.inst))
	kb, colsB := kindRevAt(b.l.db, "instance", Rb)
	ka, colsA := kindRevAt(b.l.db, "instance", Ra)
	report("asof layout=%s X=%s R_before=%d (kind rev %d, cols %v) R_after=%d (kind rev %d, cols %v)", b.l.name, x, Rb, kb, colsB, Ra, ka, colsA)
	report("asof layout=%s Q1 point as of R_before:\n  SQL: %s\n%s", b.l.name, pointAsOf(kb), dumpRows(b.reader, pointAsOf(kb), x, Rb))
	report("asof layout=%s Q2 point as of R_after:\n  SQL: %s\n%s", b.l.name, pointAsOf(ka), dumpRows(b.reader, pointAsOf(ka), x, Ra))
	// History of X across the migration, column superset, absent columns marked by kind_rev.
	hist := `SELECT 1 AS kind_rev, rev, reason, cpu_milli, NULL AS explanation, NULL AS cpu, NULL AS zone FROM hv_instance_r1 WHERE id = ?1
UNION ALL
SELECT 2, rev, NULL, NULL, explanation, cpu, zone FROM hv_instance_r2 WHERE id = ?1
ORDER BY rev`
	report("asof layout=%s Q3 history of X across the migration:\n  SQL: %s\n%s", b.l.name, hist, dumpRows(b.reader, hist, x))
	// Spanning: count instances by zone at both revisions.
	for _, R := range []int64{Rb, Ra} {
		kr, cols := kindRevAt(b.l.db, "instance", R)
		zone := "zone"
		note := ""
		if !has(cols, "zone") {
			zone = "NULL"
			note = "  (translation: zone is absent at kind rev 1; the result carries absent=[zone], NULL is a placeholder)"
		}
		q := fmt.Sprintf(`SELECT %d AS as_of, %s AS zone, count(*) AS n FROM (%s) GROUP BY 2 ORDER BY 2`, R, zone, setAsOf(kr))
		report("asof layout=%s Q4 count by zone as of %d (kind rev %d)%s:\n  SQL: %s\n%s", b.l.name, R, kr, note, q, dumpRows(b.reader, q, R))
	}
	// What a translation layer that did NOT check kind_revs would get.
	naive := `SELECT zone, count(*) FROM hv_instance_r1 GROUP BY zone`
	if b.l.generic() {
		naive = `SELECT json_extract(f,'$.zone') AS zone, count(*) FROM hist_p0000 WHERE kind='instance' AND kind_rev=1 GROUP BY 1`
	}
	report("asof layout=%s Q5 unchecked zone at kind rev 1:\n  SQL: %s\n%s", b.l.name, naive, dumpRows(b.reader, naive))
	renamed := `SELECT explanation FROM hv_instance_r1 LIMIT 1`
	report("asof layout=%s Q6 renamed field (explanation) at kind rev 1 through the view:\n  SQL: %s\n%s", b.l.name, renamed, dumpRows(b.reader, renamed))
	// Timings across the migration.
	b.timeQ("point_asof_before", pointAsOf(kb), b.runs, func() []any { return []any{instID(b.r.IntN(b.sz.inst)), Rb} })
	b.timeQ("point_asof_after", pointAsOf(ka), b.runs, func() []any { return []any{instID(b.r.IntN(b.sz.inst)), Ra} })
	ten := func() string { return fmt.Sprintf("t%03d", b.r.IntN(b.sz.tenants)) }
	join2 := strings.ReplaceAll(asofJoinSQL, "hv_instance_r1", "hv_instance_r2")
	b.timeQ("asof_join_after", join2, b.runs, func() []any { return []any{ten(), Ra} })
	b.timeQ("asof_join_before", asofJoinSQL, b.runs, func() []any { return []any{ten(), Rb} })
	b.timeQ("zone_count_before", fmt.Sprintf(`SELECT NULL AS zone, count(*) FROM (%s) GROUP BY 1`, setAsOf(kb)), 5, func() []any { return []any{Rb} })
	b.timeQ("zone_count_after", fmt.Sprintf(`SELECT zone, count(*) FROM (%s) GROUP BY 1`, setAsOf(ka)), 5, func() []any { return []any{Ra} })
}

// ---------- schema size ----------

func schemaBench(layout, path string, nk int) {
	os.Remove(path)
	os.Remove(path + "-wal")
	os.Remove(path + "-shm")
	l := L{layout, openW(path)}
	const parts = 12
	pl := make([]int, parts)
	for i := range pl {
		pl[i] = i
	}
	tx, _ := l.db.Begin()
	l.ddlBase(tx, parts)
	must(tx.Commit())
	mk := func(i int) kindDef {
		return kindDef{fmt.Sprintf("kind%03d", i), 1, []col{{"a", "TEXT", true}, {"b", "TEXT", true}, {"c", "INTEGER", false}, {"d", "TEXT", false}, {"e", "INTEGER", false}, {"g", "TEXT", false}}}
	}
	s := time.Now()
	for i := 0; i < nk; i++ {
		tx, _ := l.db.Begin()
		l.createKind(tx, mk(i), pl, 1, true)
		must(tx.Commit())
	}
	report("schema layout=%s kinds=%d partitions=%d create_all_ms=%s schema_objects=%d file=%s", layout, nk, parts, ms(time.Since(s)), countSchema(l.db), mib(fsize(path)))
	// put a few rows in kind000 so queries return something
	w := l.newWriter(0)
	ws := time.Now()
	tx, _ = l.db.Begin()
	for i := 0; i < 1000; i++ {
		w.put(tx, row{mk(0), fmt.Sprintf("o%04d", i), "t1", []any{fmt.Sprint(i % 10), "x", int64(i), "d", int64(i), "g"}}, int64(i+1), "")
	}
	must(tx.Commit())
	report("schema layout=%s insert 1000 rows of one kind (one tx) ms=%s", layout, ms(time.Since(ws)))
	w.close()
	checkpoint(l.db)
	var opens []time.Duration
	for i := 0; i < 20; i++ {
		s := time.Now()
		r := openR(path)
		runQuery(r, `SELECT * FROM kind000 WHERE id = ?`, []any{"o0001"})
		opens = append(opens, time.Since(s))
		r.Close()
	}
	st := summarize(opens)
	report("schema layout=%s new_connection_first_query p50_ms=%s max_ms=%s", layout, ms(st.p50), ms(st.max))
	r := openR(path)
	defer r.Close()
	runQuery(r, `SELECT 1`, nil)
	for _, q := range []string{`SELECT * FROM kind000 WHERE id = ?`, `SELECT * FROM kind000 WHERE a = ?`} {
		var lat []time.Duration
		for i := 0; i < 200; i++ {
			s := time.Now()
			_, _, err := runQuery(r, q, []any{"o0001"})
			must(err)
			lat = append(lat, time.Since(s))
		}
		st := summarize(lat)
		report("schema layout=%s prepare+run %q p50_ms=%s p99_ms=%s", layout, q, ms(st.p50), ms(st.p99))
	}
	// one more kind while a reader is warm: cost of the reader's next query
	tx, _ = l.db.Begin()
	l.createKind(tx, mk(nk), pl, 1, true)
	must(tx.Commit())
	s = time.Now()
	runQuery(r, `SELECT * FROM kind000 WHERE id = ?`, []any{"o0001"})
	report("schema layout=%s reader first query after another kind is created ms=%s", layout, ms(time.Since(s)))
}

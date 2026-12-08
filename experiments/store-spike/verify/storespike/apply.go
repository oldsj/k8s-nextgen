package main

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"sort"
	"strings"
	"time"

	pb "go.etcd.io/raft/v3/raftpb"
)

type Row struct {
	Kind    string         `json:"kind"`
	KindRev int            `json:"kind_rev"`
	ID      string         `json:"id"`
	Op      string         `json:"op"`
	SrcRev  uint64         `json:"src_rev,omitempty"`
	Fields  map[string]any `json:"f"`
}

type Entry struct {
	V       uint16         `json:"v"`
	Op      string         `json:"op"`
	ReqID   string         `json:"req,omitempty"`
	Tenant  string         `json:"tenant,omitempty"`
	Actor   string         `json:"actor,omitempty"`
	Cause   string         `json:"cause,omitempty"`
	SimTime int64          `json:"sim,omitempty"`
	T0      int64          `json:"t0"`
	Ph      string         `json:"ph,omitempty"`
	Rows    []Row          `json:"rows,omitempty"`
	Arg     map[string]any `json:"arg,omitempty"`
}

type applied struct {
	idx   uint64
	e     *Entry
	bytes int
	dup   bool
}

type Applier struct {
	ctx      context.Context
	conn     *sql.Conn
	partSize uint64
	stmts    map[string]*sql.Stmt
	hist     map[string]bool
	curRev   map[string]int
	appliedQ *sql.Stmt
	reqQ     *sql.Stmt
	LastCommit time.Duration
	tDecoded, tExecd int64 // end of JSON decoding (cumulative point: decode time is summed into decodeNs), end of statements before COMMIT
	decodeNs int64
	onMig    func(op string, idx uint64, t0 int64, dur time.Duration, bytes int)
}

func NewApplier(db *sql.DB, partSize uint64) *Applier {
	ctx := context.Background()
	conn, err := db.Conn(ctx)
	if err != nil {
		log.Fatal(err)
	}
	a := &Applier{ctx: ctx, conn: conn, partSize: partSize, stmts: map[string]*sql.Stmt{}, hist: map[string]bool{}, curRev: map[string]int{}}
	rows, err := conn.QueryContext(ctx, `SELECT kind, kind_rev FROM kind_revs WHERE to_rev IS NULL`)
	if err != nil {
		log.Fatal(err)
	}
	for rows.Next() {
		var k string
		var r int
		rows.Scan(&k, &r)
		a.curRev[k] = r
	}
	rows.Close()
	rows, _ = conn.QueryContext(ctx, `SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'h\_%' ESCAPE '\'`)
	for rows.Next() {
		var n string
		rows.Scan(&n)
		a.hist[n] = true
	}
	rows.Close()
	a.appliedQ = a.prep(`INSERT OR REPLACE INTO meta VALUES('applied_index', ?)`)
	a.reqQ = a.prep(`INSERT OR IGNORE INTO requests(req_id, rev) VALUES(?, ?)`)
	return a
}

func (a *Applier) prep(q string) *sql.Stmt {
	if s, ok := a.stmts[q]; ok {
		return s
	}
	s, err := a.conn.PrepareContext(a.ctx, q)
	if err != nil {
		log.Fatalf("prepare %s: %v", q, err)
	}
	a.stmts[q] = s
	return s
}

func (a *Applier) exec(q string, args ...any) sql.Result {
	r, err := a.conn.ExecContext(a.ctx, q, args...)
	if err != nil {
		log.Fatalf("apply failed (member stops): %v: %s", err, q)
	}
	return r
}

func (a *Applier) partOf(rev uint64) uint64 { return 1 + rev/a.partSize }

func (a *Applier) ensureHist(kind string, kr int, p uint64) string {
	n := histTable(kind, kr, p)
	if !a.hist[n] {
		for _, q := range tableDDL(n, kind, kr, true) {
			a.exec(q)
		}
		a.exec(`INSERT OR REPLACE INTO partitions VALUES(?,?,?,?,NULL)`, kind, kr, p, (p-1)*a.partSize)
		a.hist[n] = true
	}
	return n
}

// putRow writes the current row and the history row.
func (a *Applier) putRow(r *Row, rev uint64) {
	keys := make([]string, 0, len(r.Fields))
	for k := range r.Fields {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	args := make([]any, 0, len(keys)+2)
	args = append(args, r.ID, rev)
	for _, k := range keys {
		args = append(args, r.Fields[k])
	}
	cols := "id,rev," + strings.Join(keys, ",")
	ph := strings.TrimSuffix(strings.Repeat("?,", len(keys)+2), ",")
	ct := curTable(r.Kind, r.KindRev)
	set := []string{"rev=excluded.rev"}
	for _, k := range keys {
		set = append(set, k+"=excluded."+k)
	}
	// Upsert, not REPLACE: REPLACE deletes and reinserts, touching every index.
	if _, err := a.prep(fmt.Sprintf("INSERT INTO %s(%s) VALUES(%s) ON CONFLICT(id) DO UPDATE SET %s", ct, cols, ph, strings.Join(set, ","))).ExecContext(a.ctx, args...); err != nil {
		log.Fatalf("apply failed (member stops): %v", err)
	}
	ht := a.ensureHist(r.Kind, r.KindRev, a.partOf(rev))
	if _, err := a.prep(fmt.Sprintf("INSERT OR REPLACE INTO %s(%s) VALUES(%s)", ht, cols, ph)).ExecContext(a.ctx, args...); err != nil {
		log.Fatalf("apply failed (member stops): %v", err)
	}
}

func (a *Applier) switchKind(kind string, to int, rev uint64) {
	a.exec(`UPDATE kind_revs SET to_rev=? WHERE kind=? AND to_rev IS NULL`, rev, kind)
	a.exec(`INSERT OR REPLACE INTO kind_revs VALUES(?,?,?,NULL,?)`, kind, to, rev, colList(kind, to))
	a.curRev[kind] = to
}

func argInt(m map[string]any, k string) int {
	if v, ok := m[k].(float64); ok {
		return int(v)
	}
	return 0
}

// Apply applies a batch of committed entries in one transaction.
func (a *Applier) Apply(ents []*pb.Entry) ([]applied, time.Duration) {
	t := time.Now()
	a.exec("BEGIN")
	a.decodeNs = 0
	out := make([]applied, 0, len(ents))
	var last uint64
	for _, pe := range ents {
		last = pe.GetIndex()
		if pe.GetType() != pb.EntryNormal || len(pe.GetData()) == 0 {
			continue
		}
		e := &Entry{}
		td := time.Now()
		if err := json.Unmarshal(pe.GetData(), e); err != nil {
			log.Fatalf("decode entry %d: %v", last, err)
		}
		a.decodeNs += int64(time.Since(td))
		ap := applied{idx: last, e: e, bytes: len(pe.GetData())}
		if e.ReqID != "" {
			r, err := a.reqQ.ExecContext(a.ctx, e.ReqID, last)
			if err != nil {
				log.Fatalf("apply failed: %v", err)
			}
			if n, _ := r.RowsAffected(); n == 0 {
				ap.dup = true
				out = append(out, ap)
				continue
			}
		}
		ts := time.Now()
		switch e.Op {
		case "decide", "changeset", "mig_chunk":
			for i := range e.Rows {
				a.putRow(&e.Rows[i], last)
			}
		case "mig_one":
			for i := range e.Rows {
				a.putRow(&e.Rows[i], last)
			}
			a.switchKind(e.Arg["kind"].(string), argInt(e.Arg, "to"), last)
		case "mig_switch":
			for i := range e.Rows { // catch-up rows (chunk-same variant)
				a.putRow(&e.Rows[i], last)
			}
			a.switchKind(e.Arg["kind"].(string), argInt(e.Arg, "to"), last)
		case "mig_cmd":
			a.migCmd(e, last)
		case "part_drop":
			a.partDrop(uint64(argInt(e.Arg, "p")))
		case "end", "noop":
		default:
			log.Fatalf("unknown op %q", e.Op)
		}
		if strings.HasPrefix(e.Op, "mig_") && a.onMig != nil {
			a.onMig(e.Op+"_rows", last, e.T0, time.Since(ts), ap.bytes)
		}
		out = append(out, ap)
	}
	if _, err := a.appliedQ.ExecContext(a.ctx, last); err != nil {
		log.Fatal(err)
	}
	tc := time.Now()
	a.tExecd = tc.UnixNano()
	a.tDecoded = a.decodeNs // decode nanoseconds summed over the batch (not a timestamp)
	a.exec("COMMIT")
	a.LastCommit = time.Since(tc)
	return out, time.Since(t)
}

// migCmd: each member converts its own rows (transform instance_r1_r2).
func (a *Applier) migCmd(e *Entry, rev uint64) {
	if e.Arg["transform"] != "instance_r1_r2" {
		log.Fatalf("unknown transform %v", e.Arg["transform"])
	}
	cols := "id,rev," + colList("instance", 2)
	a.exec(fmt.Sprintf(`INSERT OR REPLACE INTO k_instance_r2(%s)
	 SELECT i.id, ?, i.tenant, i.workload, i.node, n.zone, CAST(i.cpu_milli AS TEXT)||'m', i.mem_mib, i.reason, i.facts, i.actor, i.req_id
	 FROM k_instance_r1 i LEFT JOIN k_node_r1 n ON n.id = i.node`, cols), rev)
	ht := a.ensureHist("instance", 2, a.partOf(rev))
	a.exec(fmt.Sprintf(`INSERT OR REPLACE INTO %s(%s) SELECT %s FROM k_instance_r2 WHERE rev = ?`, ht, cols, cols), rev)
	a.switchKind("instance", 2, rev)
}

func (a *Applier) partDrop(p uint64) {
	rows, err := a.conn.QueryContext(a.ctx, `SELECT kind, kind_rev FROM partitions WHERE p = ?`, p)
	if err != nil {
		log.Fatal(err)
	}
	type kr struct {
		k string
		r int
	}
	var l []kr
	for rows.Next() {
		var x kr
		rows.Scan(&x.k, &x.r)
		l = append(l, x)
	}
	rows.Close()
	for _, x := range l {
		n := histTable(x.k, x.r, p)
		a.exec("DROP TABLE IF EXISTS " + n)
		delete(a.hist, n)
		for q := range a.stmts {
			if strings.Contains(q, " "+n+"(") {
				a.stmts[q].Close()
				delete(a.stmts, q)
			}
		}
	}
	a.exec(`DELETE FROM partitions WHERE p = ?`, p)
	a.exec(`DELETE FROM requests WHERE rev < ?`, p*a.partSize)
}

// Digest hashes the current rows of a table, sorted by id.
func digest(db *sql.DB, table string) string {
	rows, err := db.Query(fmt.Sprintf("SELECT * FROM %s ORDER BY id", table))
	if err != nil {
		return "err:" + err.Error()
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	h := sha256.New()
	vals := make([]any, len(cols))
	ptrs := make([]any, len(cols))
	for i := range vals {
		ptrs[i] = &vals[i]
	}
	n := 0
	for rows.Next() {
		rows.Scan(ptrs...)
		for _, v := range vals {
			fmt.Fprintf(h, "%v|", v)
		}
		h.Write([]byte{'\n'})
		n++
	}
	return fmt.Sprintf("%s:%d:%s", table, n, hex.EncodeToString(h.Sum(nil))[:16])
}

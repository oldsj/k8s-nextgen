package main

import (
	"context"
	"database/sql"
	"fmt"
	"log"
	"math/rand"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var stopLoad atomic.Bool
var migStartRev uint64

func (m *Member) buildMigRows() []Row {
	rows, err := m.rdb.Query(`SELECT i.id, i.tenant, i.workload, i.node, n.zone, i.cpu_milli, i.mem_mib, i.reason, i.facts, i.actor, i.req_id
		FROM k_instance_r1 i LEFT JOIN k_node_r1 n ON n.id = i.node ORDER BY i.id`)
	if err != nil {
		log.Fatal(err)
	}
	defer rows.Close()
	var out []Row
	for rows.Next() {
		var id, tenant, wl, node, zone, reason, facts, actor, req string
		var cpu, mem int64
		var zn sql.NullString
		if err := rows.Scan(&id, &tenant, &wl, &node, &zn, &cpu, &mem, &reason, &facts, &actor, &req); err != nil {
			log.Fatal(err)
		}
		zone = zn.String
		out = append(out, Row{Kind: "instance", KindRev: 2, ID: id, Op: "put", SrcRev: 1, Fields: map[string]any{
			"tenant": tenant, "workload": wl, "node": node, "zone": zone, "cpu": fmt.Sprintf("%dm", cpu), "mem_mib": mem,
			"explanation": reason, "facts": facts, "actor": actor, "req_id": req}})
	}
	return out
}

func (m *Member) runB3(g *gen) {
	var phase atomic.Value
	phase.Store("pre")
	m.phase.Store("pre")
	done := make(chan struct{})
	go func() {
		m.openLoop(m.o.Rate, time.Hour, func() string { return phase.Load().(string) }, g.decision)
		close(done)
	}()
	time.Sleep(20 * time.Second)
	phase.Store("mig")
	m.phase.Store("mig")
	t := time.Now()
	switch m.o.Mig {
	case "one":
		rows := m.buildMigRows()
		m.setExtra("mig_build_ms", ms(time.Since(t)))
		e := &Entry{V: 1, Op: "mig_one", ReqID: "mig-one", T0: time.Now().UnixNano(), Rows: rows, Arg: map[string]any{"kind": "instance", "from": 1, "to": 2}}
		t1 := time.Now()
		ok := m.proposeWaitBytes(e, 15*time.Minute)
		m.setExtra("mig_ok", ok)
		m.setExtra("mig_propose_to_leader_applied_ms", ms(time.Since(t1)))
	case "cmd":
		e := &Entry{V: 1, Op: "mig_cmd", ReqID: "mig-cmd", T0: time.Now().UnixNano(), Arg: map[string]any{"kind": "instance", "from": 1, "to": 2, "transform": "instance_r1_r2", "binary": "storespike-0.1"}}
		ok := m.proposeWaitBytes(e, 15*time.Minute)
		m.setExtra("mig_ok", ok)
		m.setExtra("mig_propose_to_leader_applied_ms", ms(time.Since(t)))
	case "chunk", "chunk-same":
		migStartRev = m.applied.Load()
		rows := m.buildMigRows()
		m.setExtra("mig_build_ms", ms(time.Since(t)))
		t1 := time.Now()
		var wg sync.WaitGroup
		sem := make(chan struct{}, 8)
		var total int64
		for i := 0; i*1000 < len(rows); i++ {
			hi := (i + 1) * 1000
			if hi > len(rows) {
				hi = len(rows)
			}
			e := &Entry{V: 1, Op: "mig_chunk", ReqID: fmt.Sprintf("mig-chunk-%d", i), T0: time.Now().UnixNano(), Rows: rows[i*1000 : hi], Arg: map[string]any{"kind": "instance", "to": 2, "chunk": i}}
			sem <- struct{}{}
			wg.Add(1)
			go func() {
				defer wg.Done()
				n := m.proposeWaitBytes(e, 5*time.Minute)
				_ = n
				<-sem
			}()
			total++
		}
		wg.Wait()
		m.setExtra("mig_chunks", total)
		m.setExtra("mig_chunks_applied_ms", ms(time.Since(t1)))
		e := &Entry{V: 1, Op: "mig_switch", ReqID: "mig-switch", T0: time.Now().UnixNano(), Arg: map[string]any{"kind": "instance", "to": 2}}
		var hold time.Time
		if m.o.Mig == "chunk-same" {
			// Rule: block decisions on the migrating kind, drain them (barrier), then
			// catch up every instance changed since the migration started, inside the switch entry.
			hold = time.Now()
			holdMu.Lock()
			m.proposeWaitBytes(&Entry{V: 1, Op: "noop", ReqID: "barrier", T0: 0}, time.Minute)
			tc := time.Now()
			rs, err := m.rdb.Query(`SELECT i.id, i.tenant, i.workload, i.node, n.zone, i.cpu_milli, i.mem_mib, i.reason, i.facts, i.actor, i.req_id
				FROM k_instance_r1 i LEFT JOIN k_node_r1 n ON n.id = i.node WHERE i.rev > ?`, migStartRev)
			if err != nil {
				log.Fatal(err)
			}
			for rs.Next() {
				var id, tenant, wl, node, reason, facts, actor, req string
				var zn sql.NullString
				var cpu, mem int64
				rs.Scan(&id, &tenant, &wl, &node, &zn, &cpu, &mem, &reason, &facts, &actor, &req)
				e.Rows = append(e.Rows, Row{Kind: "instance", KindRev: 2, ID: id, Op: "put", SrcRev: 1, Fields: map[string]any{
					"tenant": tenant, "workload": wl, "node": node, "zone": zn.String, "cpu": fmt.Sprintf("%dm", cpu), "mem_mib": mem,
					"explanation": reason, "facts": facts, "actor": actor, "req_id": req}})
			}
			rs.Close()
			m.setExtra("catchup_rows", len(e.Rows))
			m.setExtra("catchup_query_ms", ms(time.Since(tc)))
		}
		ok := m.proposeWaitBytes(e, 5*time.Minute)
		if m.o.Mig == "chunk-same" {
			curGenKR.Store(2)
			holdMu.Unlock()
			m.setExtra("decisions_blocked_ms", ms(time.Since(hold)))
		}
		m.setExtra("mig_ok", ok)
		m.setExtra("mig_propose_to_leader_applied_ms", ms(time.Since(t1)))
	}
	m.setExtra("mig_total_ms", ms(time.Since(t)))
	if m.o.Subs > 0 {
		// Every subscriber re-reads its node's instances from the new kind revision at once.
		phase.Store("resub")
		m.phase.Store("resub")
		tr := time.Now()
		var wg sync.WaitGroup
		sem := make(chan struct{}, 16)
		var rows atomic.Int64
		for i := 0; i < m.o.Subs && i < m.env.nodes; i++ {
			wg.Add(1)
			sem <- struct{}{}
			go func(node string) {
				defer wg.Done()
				defer func() { <-sem }()
				rs, err := m.rdb.Query(`SELECT id, rev, zone, cpu FROM k_instance_r2 WHERE node = ?`, node)
				if err != nil {
					log.Printf("resub: %v", err)
					return
				}
				for rs.Next() {
					rows.Add(1)
				}
				rs.Close()
			}(nodeID(i))
		}
		wg.Wait()
		m.setExtra("resub_all_ms", ms(time.Since(tr)))
		m.setExtra("resub_rows", rows.Load())
	}
	phase.Store("post")
	m.phase.Store("post")
	time.Sleep(30 * time.Second)
	stopLoad.Store(true)
	<-done
}

// proposeWaitBytes records the entry size too.
func (m *Member) proposeWaitBytes(e *Entry, timeout time.Duration) bool {
	c := make(chan struct{})
	m.mu.Lock()
	m.waiters[e.ReqID] = c
	m.mu.Unlock()
	b := m.propose(e)
	m.mu.Lock()
	m.extra["entry_bytes_"+e.Op] = len(b)
	m.mu.Unlock()
	select {
	case <-c:
		return true
	case <-time.After(timeout):
		return false
	}
}

func (m *Member) runB6(g *gen) {
	var lastDrop atomic.Int64
	done := make(chan struct{})
	m.phase.Store("b6")
	go func() {
		m.openLoop(m.o.Rate, m.o.Dur, func() string {
			if time.Now().UnixNano()-lastDrop.Load() < int64(3*time.Second) {
				return "drop"
			}
			return "base"
		}, g.decision)
		close(done)
	}()
	low := uint64(1)
	var series []string
	tk := time.NewTicker(time.Second)
	defer tk.Stop()
	for {
		select {
		case <-done:
			m.setExtra("b6_series", series)
			return
		case <-tk.C:
			cur := m.ap.partOf(m.applied.Load())
			if cur > low && cur-low >= uint64(m.o.Keep) {
				lastDrop.Store(time.Now().UnixNano())
				series = append(series, fmt.Sprintf("p%d:db=%d:wal=%d:t=%.0f", cur, fileSize(m.o.DB), fileSize(m.o.DB+"-wal"), time.Since(m.start).Seconds()))
				m.propose(&Entry{V: 1, Op: "part_drop", ReqID: fmt.Sprintf("drop-%d", low), T0: 0, Arg: map[string]any{"p": low}})
				low++
			}
		}
	}
}

// ---- B4: readers ----

type Hub struct {
	byNode map[string]chan int64
	lag    *LockedHist
	all    *Hist
	mu     sync.Mutex
	drops  atomic.Int64
	deliv  atomic.Int64
	byKR   sync.Map // "kind/rev" -> *atomic.Int64
}

func NewHub(n int, env envelope) *Hub {
	h := &Hub{byNode: map[string]chan int64{}, lag: NewLockedHist(), all: &Hist{}}
	for i := 0; i < n && i < env.nodes; i++ {
		c := make(chan int64, 1024)
		h.byNode[nodeID(i)] = c
		go func() {
			for t0 := range c {
				us := float64(time.Now().UnixNano()-t0) / 1000
				h.mu.Lock()
				h.all.Add(us)
				h.mu.Unlock()
				h.deliv.Add(1)
			}
		}()
	}
	return h
}

func (h *Hub) Publish(res []applied, now time.Time) {
	for _, r := range res {
		for _, row := range r.e.Rows {
			if n, ok := row.Fields["node"].(string); ok {
				if c := h.byNode[n]; c != nil {
					v, _ := h.byKR.LoadOrStore(fmt.Sprintf("%s/r%d/%s", row.Kind, row.KindRev, r.e.Op), new(atomic.Int64))
					v.(*atomic.Int64).Add(1)
					select {
					case c <- r.e.T0:
					default:
						h.drops.Add(1)
					}
				}
			}
		}
	}
}

func (h *Hub) Summary() map[string]any {
	h.mu.Lock()
	defer h.mu.Unlock()
	kr := map[string]int64{}
	h.byKR.Range(func(k, v any) bool { kr[k.(string)] = v.(*atomic.Int64).Load(); return true })
	return map[string]any{"events_by_kind_rev_op": kr, "subscribers": len(h.byNode), "delivered": h.deliv.Load(), "dropped": h.drops.Load(),
		"lag_p50_ms": h.all.Q(.5), "lag_p99_ms": h.all.Q(.99), "lag_max_ms": h.all.MaxMs()}
}

func (m *Member) runB4(g *gen) {
	done := make(chan struct{})
	m.phase.Store("b4")
	go func() {
		m.openLoop(m.o.Rate, m.o.Dur, func() string { return "b4" }, g.decision)
		close(done)
	}()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	asof := &Hist{}
	var amu sync.Mutex
	var asofErr atomic.Int64
	// as-of queries
	if m.o.AsOfRate > 0 {
		go func() {
			tk := time.NewTicker(time.Duration(float64(time.Second) / m.o.AsOfRate))
			r := rand.New(rand.NewSource(9))
			for {
				select {
				case <-ctx.Done():
					return
				case <-tk.C:
				}
				go func(id string, rev uint64) {
					t := time.Now()
					if !m.pointAsOf(ctx, id, rev) {
						asofErr.Add(1)
					}
					amu.Lock()
					asof.Add(float64(time.Since(t).Microseconds()))
					amu.Unlock()
				}(instanceID(r.Intn(m.env.instances)), m.applied.Load()-uint64(r.Intn(20000)))
			}
		}()
	}
	// long reader
	var readerOpens atomic.Int64
	if m.o.LongRead > 0 {
		go func() {
			time.Sleep(10 * time.Second)
			end := time.Now().Add(m.o.LongRead)
			for time.Now().Before(end) && ctx.Err() == nil {
				hold := time.Until(end)
				if m.o.ReaderCap > 0 && m.o.ReaderCap < hold {
					hold = m.o.ReaderCap
				}
				readGate.RLock()
				c, err := m.rdb.Conn(ctx)
				if err != nil {
					readGate.RUnlock()
					return
				}
				rctx, rcancel := context.WithTimeout(ctx, hold)
				tx, err := c.BeginTx(rctx, &sql.TxOptions{ReadOnly: true})
				if err == nil {
					var n int
					tx.QueryRowContext(rctx, `SELECT count(*) FROM k_instance_r1`).Scan(&n)
					readerOpens.Add(1)
					<-rctx.Done()
					tx.Rollback()
				}
				rcancel()
				c.Close()
				readGate.RUnlock()
			}
		}()
	}
	// checkpoint every 10 s; track full checkpoints
	var walPeak int64
	var lastFull = time.Now()
	var maxGap time.Duration
	var fulls, partial int
	var backupMs float64 = -1
	tk := time.NewTicker(time.Second)
	defer tk.Stop()
	i := 0
	for {
		select {
		case <-done:
			cancel()
			if g := time.Since(lastFull); g > maxGap {
				maxGap = g
			}
			amu.Lock()
			_, _, _, _ = maxGap, fulls, partial, lastFull
			m.setExtra("b4", map[string]any{"wal_peak_bytes": walPeak,
				"asof_p50_ms": asof.Q(.5), "asof_p99_ms": asof.Q(.99), "asof_n": asof.n, "asof_err": asofErr.Load(), "reader_opens": readerOpens.Load(), "backup_ms": backupMs,
				"reader_cap_s": m.o.ReaderCap.Seconds(), "long_read_s": m.o.LongRead.Seconds()})
			amu.Unlock()
			return
		case <-tk.C:
		}
		i++
		if w := fileSize(m.o.DB + "-wal"); w > walPeak {
			walPeak = w
		}
		if m.o.Backup && i == 60 {
			go func() {
				p := "/data/run/backup.db"
				os.Remove(p)
				readGate.RLock()
				t := time.Now()
				_, err := m.rdb.Exec(`VACUUM INTO '` + p + `'`)
				readGate.RUnlock()
				if err != nil {
					log.Printf("backup: %v", err)
				}
				amu.Lock()
				backupMs = ms(time.Since(t))
				amu.Unlock()
				os.Remove(p)
			}()
		}
	}
}

func (m *Member) pointAsOf(ctx context.Context, id string, rev uint64) bool {
	for p := m.ap.partOf(rev); ; p-- {
		var r int64
		err := m.rdb.QueryRowContext(ctx, fmt.Sprintf(`SELECT rev FROM %s WHERE id = ? AND rev <= ? ORDER BY rev DESC LIMIT 1`, histTable("instance", 1, p)), id, rev).Scan(&r)
		if err == nil {
			return true
		}
		if p == 0 {
			return false
		}
	}
}

// ---- drop timing, single member ----

func dropTimeCmd(path, sync, sizes string) {
	r := rand.New(rand.NewSource(1))
	for _, s := range strings.Split(sizes, ",") {
		n, _ := strconv.Atoi(s)
		os.Remove(path)
		os.Remove(path + "-wal")
		db := openWriter(path, sync)
		for _, q := range tableDDL("h_instance_r1_p0001", "instance", 1, true) {
			mustExec(db, q)
		}
		t := time.Now()
		for lo := 0; lo < n; lo += 50000 {
			tx, _ := db.Begin()
			st, _ := tx.Prepare(`INSERT INTO h_instance_r1_p0001(id,rev,` + colList("instance", 1) + `) VALUES(?,?,?,?,?,?,?,?,?,?,?)`)
			for i := lo; i < lo+50000 && i < n; i++ {
				st.Exec(instanceID(i%150000), i, tenantID(i%50), workloadID(i%10000), nodeID(r.Intn(5000)), 250, 512, "placement", facts(r), "scheduler", fmt.Sprintf("d-%d", i))
			}
			tx.Commit()
		}
		mustExec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
		fill := time.Since(t)
		size := fileSize(path)
		t = time.Now()
		mustExec(db, "DROP TABLE h_instance_r1_p0001")
		drop := time.Since(t)
		t = time.Now()
		mustExec(db, "PRAGMA wal_checkpoint(TRUNCATE)")
		ck := time.Since(t)
		var fl int64
		db.QueryRow("PRAGMA freelist_count").Scan(&fl)
		fmt.Printf("droptime rows=%d file_bytes=%d fill_s=%.1f drop_ms=%.1f ckpt_after_ms=%.1f freelist_pages=%d sync=%s\n", n, size, fill.Seconds(), ms(drop), ms(ck), fl, sync)
		db.Close()
	}
	os.Remove(path)
	os.Remove(path + "-wal")
}

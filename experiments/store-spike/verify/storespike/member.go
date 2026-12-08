package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log"
	"math/rand"
	"net/http"
	_ "net/http/pprof"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"go.etcd.io/raft/v3"
	pb "go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
)

var contextBG = context.Background()

type Opts struct {
	ID       uint64
	Peers    []string
	DB       string
	RaftDir  string
	Sync     string
	Scenario string
	Steps    string
	Rate     float64
	Dur      time.Duration
	Run      string
	Size     string
	PartSize uint64
	Keep     int
	Mig      string
	DKind    string
	Deadline time.Duration
	Subs     int
	Gen      uint64
	AsOfRate float64
	LongRead time.Duration
	ReaderCap time.Duration
	Backup   bool
	Ckpt     string
	Trace    string
}

type PhaseStat struct {
	H                     Hist
	Applied, Offered, Dup int64
	FirstApply, LastApply time.Time
	FirstT0, LastT0       int64
}

type migEvent struct {
	Op         string  `json:"op"`
	Index      uint64  `json:"index"`
	Bytes      int     `json:"bytes"`
	ApplyMs    float64 `json:"rows_apply_ms"`
	AppliedAtS float64 `json:"applied_at_s"`
	SinceT0Ms  float64 `json:"since_propose_ms"`
}

type Member struct {
	o     Opts
	env   envelope
	n     raft.Node
	st    *raft.MemoryStorage
	slog  *SegLog
	tr    *Transport
	db    *sql.DB
	rdb   *sql.DB
	ap    *Applier
	start time.Time

	applyc   chan []*pb.Entry
	conf     atomic.Pointer[pb.ConfState]
	lead     atomic.Uint64
	term     atomic.Uint64
	isLeader atomic.Bool
	leadChg  atomic.Int64
	applied  atomic.Uint64

	offered  atomic.Int64
	appliedN atomic.Int64
	lat      *LockedHist
	fsyncH   *LockedHist
	fsyncAll *LockedHist
	ckMsSec  atomic.Int64
	commitMaxUs, commitSumUs atomic.Int64
	batchSum atomic.Int64
	batchCnt atomic.Int64
	txMaxUs  atomic.Int64
	phase    atomic.Value
	propErr  atomic.Int64

	mu       sync.Mutex
	phases   map[string]*PhaseStat
	phaseOrd []string
	migs     []migEvent
	waiters  map[string]chan struct{}
	pending  *sync.Map // b8: reqID -> *pendingEntry, deleted when applied here
	extra    map[string]any
	opBytes, opCount, opRows map[string]int64

	ckFull, ckPartial atomic.Int64
	ckMaxGapMs        atomic.Int64
	ckMaxMs           atomic.Int64
	ckRestart         atomic.Int64
	hub  *Hub
	done chan struct{}
}

func (m *Member) ph(name string) *PhaseStat {
	p := m.phases[name]
	if p == nil {
		p = &PhaseStat{}
		m.phases[name] = p
		m.phaseOrd = append(m.phaseOrd, name)
	}
	return p
}

func (m *Member) setExtra(k string, v any) { m.mu.Lock(); m.extra[k] = v; m.mu.Unlock() }

func memberCmd(o Opts) {
	log.Printf("storespike member id=%d GOMAXPROCS=%d driver=%s sync=%s scenario=%s", o.ID, runtime.GOMAXPROCS(0), driverLabel, o.Sync, o.Scenario)
	m := &Member{o: o, env: envelopes[o.Size], lat: NewLockedHist(), fsyncH: NewLockedHist(), fsyncAll: NewLockedHist(), phases: map[string]*PhaseStat{}, waiters: map[string]chan struct{}{}, extra: map[string]any{}, opBytes: map[string]int64{}, opCount: map[string]int64{}, opRows: map[string]int64{}, done: make(chan struct{}), start: time.Now()}
	m.phase.Store("")
	// The database was just copied from a checkpointed seed: stale WAL files from an earlier run must go.
	os.Remove(o.DB + "-wal")
	os.Remove(o.DB + "-shm")
	m.db = openWriter(o.DB, o.Sync)
	m.rdb = openReader(o.DB)
	if o.Trace != "" {
		openTracer(o.Trace)
	}
	if o.Ckpt == "smart" {
		// smart: no autocheckpoint; a background connection checkpoints (PASSIVE) in a loop, so its copy and
		// fsyncs run beside the apply loop; the apply goroutine runs a PASSIVE itself only when the background
		// has nearly caught up (few frames left), so its own copy and fsync are small, and the next write
		// transaction restarts the WAL from the beginning.
		mustExec(m.db, "PRAGMA wal_autocheckpoint=0")
		go m.smartCheckpointer()
	}
	if o.Ckpt == "app" || o.Ckpt == "bgonly" {
		// app: no autocheckpoint inside COMMIT; the apply goroutine runs the same PASSIVE checkpoint itself
		// right after a COMMIT that leaves 4,096 or more frames not yet backfilled (timed separately).
		// bgonly: no autocheckpoint, background PASSIVE every second, apply goroutine never checkpoints.
		mustExec(m.db, "PRAGMA wal_autocheckpoint=0")
	}
	if o.Ckpt == "bgonly" || o.Ckpt == "app+bg" {
		go m.checkpointer()
	}
	if o.Ckpt == "app+bg" {
		mustExec(m.db, "PRAGMA wal_autocheckpoint=0")
	}
	if o.Ckpt == "bg" {
		// The writer still checkpoints itself every 16 MiB of WAL (cheap: the background pass has
		// already copied most frames); that is what lets the WAL restart from the beginning.
		mustExec(m.db, "PRAGMA wal_autocheckpoint=4096")
		go m.checkpointer()
	}
	m.ap = NewApplier(m.db, o.PartSize)
	m.warm()
	m.ap.onMig = func(op string, idx uint64, t0 int64, dur time.Duration, bytes int) {
		now := time.Now()
		m.mu.Lock()
		m.migs = append(m.migs, migEvent{Op: op, Index: idx, Bytes: bytes, ApplyMs: ms(dur), AppliedAtS: now.Sub(m.start).Seconds(), SinceT0Ms: float64(now.UnixNano()-t0) / 1e6})
		m.mu.Unlock()
	}
	if o.Subs > 0 {
		m.hub = NewHub(o.Subs, m.env)
	}
	addrs := map[uint64]string{}
	var rpeers []raft.Peer
	for i, p := range o.Peers {
		addrs[uint64(i+1)] = p
		rpeers = append(rpeers, raft.Peer{ID: uint64(i + 1)})
	}
	m.slog = OpenSegLog(o.RaftDir)
	m.st = raft.NewMemoryStorage()
	listen := ":7000"
	if a := addrs[o.ID]; strings.HasPrefix(a, "127.") {
		listen = a
	}
	m.tr = NewTransport(o.ID, addrs, listen)
	m.n = raft.StartNode(&raft.Config{ID: o.ID, ElectionTick: 10, HeartbeatTick: 1, Storage: m.st,
		MaxSizePerMsg: 1 << 20, MaxCommittedSizePerReady: 8 << 20, MaxInflightMsgs: 256, MaxUncommittedEntriesSize: 2 << 30,
		CheckQuorum: true, PreVote: true}, rpeers)
	m.tr.Start(m.n)
	m.applyc = make(chan []*pb.Entry, 200000)
	go m.raftLoop()
	go m.applyLoop()
	go m.metricsLoop()
	go m.httpServe()
	if o.Deadline > 0 {
		go func() {
			time.Sleep(o.Deadline)
			log.Printf("deadline reached; writing summary and exiting")
			m.finish("deadline")
			os.Exit(2)
		}()
	}
	// wait for a leader
	for m.lead.Load() == 0 {
		time.Sleep(50 * time.Millisecond)
	}
	time.Sleep(3 * time.Second)
	if o.Scenario == "b8" {
		// the generator runs on member --gen, which must not be the leader (the leader is killed)
		if o.Gen == o.ID {
			for m.lead.Load() == o.ID {
				to := o.ID%3 + 1
				log.Printf("b8: generator is leader; transferring leadership to %d", to)
				m.n.TransferLeadership(contextBG, o.ID, to)
				time.Sleep(2 * time.Second)
			}
			log.Printf("b8: generator member %d, leader %d", o.ID, m.lead.Load())
			go m.runScenario()
		}
	} else if m.lead.Load() == o.ID {
		log.Printf("leader: running scenario %s", o.Scenario)
		go m.runScenario()
	}
	<-m.done
	time.Sleep(1500 * time.Millisecond)
}

func ms(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }

func (m *Member) raftLoop() {
	tk := time.NewTicker(100 * time.Millisecond)
	for {
		select {
		case <-tk.C:
			m.n.Tick()
		case rd := <-m.n.Ready():
			tReady := nowNano()
			if rd.SoftState != nil {
				if l := rd.SoftState.Lead; l != m.lead.Load() {
					if m.lead.Load() != 0 || l == 0 {
						m.leadChg.Add(1)
					}
					log.Printf("leader now %d (state %v) at %.1fs", l, rd.SoftState.RaftState, time.Since(m.start).Seconds())
					m.lead.Store(l)
				}
				m.isLeader.Store(rd.SoftState.RaftState == raft.StateLeader)
			}
			leaderNow := m.isLeader.Load()
			if applyFirst && len(rd.CommittedEntries) > 0 {
				// as etcd's server does: hand committed entries to the apply loop before persisting this Ready's new entries
				m.pushCommitted(rd.CommittedEntries, tReady)
			}
			if sendFirst && leaderNow {
				m.tr.Send(rd.Messages)
			}
			if d := m.slog.Save(rd.HardState, rd.Entries, rd.MustSync); d > 0 {
				m.fsyncH.Add(float64(d.Microseconds()))
				m.fsyncAll.Add(float64(d.Microseconds()))
			}
			if rd.HardState != nil && !raft.IsEmptyHardState(rd.HardState) {
				m.st.SetHardState(rd.HardState)
				m.term.Store(rd.HardState.GetTerm())
			}
			if rd.Snapshot != nil && !raft.IsEmptySnap(rd.Snapshot) {
				log.Fatalf("snapshot install requested at %d: not supported in this harness", rd.Snapshot.GetMetadata().GetIndex())
			}
			tSaved := nowNano()
			m.st.Append(rd.Entries)
			if !(sendFirst && leaderNow) {
				m.tr.Send(rd.Messages)
			}
			tSent := nowNano()
			for _, e := range rd.Entries {
				r := &ring[e.GetIndex()%ringN]
				*r = idxTimes{ready: tReady, saved: tSaved, sent: tSent, readyBatch: int32(len(rd.Entries))}
			}

			if !applyFirst && len(rd.CommittedEntries) > 0 {
				m.pushCommitted(rd.CommittedEntries, tReady)
			}
			m.n.Advance()
		}
	}
}

func (m *Member) pushCommitted(ents []*pb.Entry, tReady int64) {
	for _, e := range ents {
		if e.GetType() == pb.EntryConfChange {
			var cc pb.ConfChange
			if err := proto.Unmarshal(e.GetData(), &cc); err != nil {
				log.Fatal(err)
			}
			m.conf.Store(m.n.ApplyConfChange(&cc))
		}
	}
	now := nowNano()
	for _, e := range ents {
		r := &ring[e.GetIndex()%ringN]
		r.commit = tReady
		r.pushed = now
		r.commitBatch = int32(len(ents))
	}
	m.applyc <- ents
}

func (m *Member) applyLoop() {
	var lastSnap uint64
	shm, _ := os.Open(m.o.DB + "-shm")
	for ents := range m.applyc {
		tDeq := nowNano()
		if shm == nil {
			shm, _ = os.Open(m.o.DB + "-shm")
		}
		batch := ents
	drain:
		for len(batch) < 2000 {
			select {
			case more := <-m.applyc:
				batch = append(batch, more...)
			default:
				break drain
			}
		}
		res, dur := m.ap.Apply(batch)
		tCommitted := nowNano()
		ckRan := 0
		mx, bf := walFrames(shm)
		if m.o.Ckpt == "smart" && ((mx >= 4096 && mx-bf <= 256) || mx-bf >= 65536) {
			var busy, lg, ck int
			if err := m.ap.conn.QueryRowContext(contextBG, "PRAGMA wal_checkpoint(PASSIVE)").Scan(&busy, &lg, &ck); err != nil {
				log.Printf("smart checkpoint: %v", err)
			}
			ckRan = 1
		}
		if m.o.Ckpt == "app" || m.o.Ckpt == "app+bg" {
			if mx-bf >= 4096 || mx < bf {
				var busy, lg, ck int
				if err := m.ap.conn.QueryRowContext(contextBG, "PRAGMA wal_checkpoint(PASSIVE)").Scan(&busy, &lg, &ck); err != nil {
					log.Printf("app checkpoint: %v", err)
				}
				ckRan = 1
			}
		}
		tCk := nowNano()
		if c := m.ap.LastCommit.Microseconds(); c > m.commitMaxUs.Load() {
			m.commitMaxUs.Store(c)
		}
		m.commitSumUs.Add(m.ap.LastCommit.Microseconds())
		now := time.Now()
		tDone := now.UnixNano()
		leaderTrace := tr != nil && m.isLeader.Load()
		if leaderTrace {
			tr.mu.Lock()
			for _, r := range res {
				e := r.e
				if e.T0 <= 0 || e.Op != "decide" || r.dup {
					continue
				}
				it := ring[r.idx%ringN]
				var pt propTimes
				if v, ok := propMap.LoadAndDelete(e.ReqID); ok {
					pt = *v.(*propTimes)
				}
				fmt.Fprintf(tr.w, "%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d\n", r.idx, e.T0, pt.mk, pt.enc, pt.prop,
					it.ready, it.saved, it.sent, it.commit, it.pushed, tDeq, m.ap.tDecoded, m.ap.tExecd, tCommitted, tCk, tDone, len(batch), it.readyBatch, it.commitBatch, ckRan, mx-bf)
			}
			tr.mu.Unlock()
		}
		m.batchSum.Add(int64(len(batch)))
		m.batchCnt.Add(1)
		for {
			old := m.txMaxUs.Load()
			if dur.Microseconds() <= old || m.txMaxUs.CompareAndSwap(old, dur.Microseconds()) {
				break
			}
		}
		end := false
		m.mu.Lock()
		for _, r := range res {
			e := r.e
			if e.T0 > 0 {
				us := float64(now.UnixNano()-e.T0) / 1000
				m.lat.Add(us)
				p := m.ph(e.Ph)
				if r.dup {
					p.Dup++
				} else {
					p.H.Add(us)
					p.Applied++
				}
				if p.FirstApply.IsZero() {
					p.FirstApply, p.FirstT0 = now, e.T0
				}
				p.LastApply, p.LastT0 = now, e.T0
			}
			if m.pending != nil && e.ReqID != "" {
				m.pending.Delete(e.ReqID)
			}
			if c := m.waiters[e.ReqID]; c != nil && e.ReqID != "" {
				close(c)
				delete(m.waiters, e.ReqID)
			}
			if e.Op == "end" {
				end = true
			}
			m.opBytes[e.Op] += int64(r.bytes)
			m.opCount[e.Op]++
			m.opRows[e.Op] += int64(len(e.Rows))
		}
		m.mu.Unlock()
		m.appliedN.Add(int64(len(res)))
		if m.hub != nil {
			m.hub.Publish(res, now)
		}
		last := batch[len(batch)-1].GetIndex()
		m.applied.Store(last)
		if last-lastSnap >= 100000 && last > 60000 {
			if _, err := m.st.CreateSnapshot(last, m.conf.Load(), nil); err == nil {
				m.st.Compact(last - 50000)
				m.slog.Purge(last - 50000)
				lastSnap = last
			} else {
				log.Printf("snapshot: %v", err)
			}
		}
		if end {
			m.finish("end")
			close(m.done)
			return
		}
	}
}

var finishOnce sync.Once

func (m *Member) finish(why string) {
	finishOnce.Do(func() {
		out := map[string]any{"member": m.o.ID, "run": m.o.Run, "why": why, "sync": m.o.Sync, "driver": driverLabel,
			"leader_changes": m.leadChg.Load(), "term": m.term.Load(), "was_leader": m.isLeader.Load(),
			"applied_index": m.applied.Load(), "ckpt_mode": m.o.Ckpt, "ckpt_full": m.ckFull.Load(), "ckpt_partial": m.ckPartial.Load(), "ckpt_max_gap_ms": m.ckMaxGapMs.Load(), "ckpt_max_ms": m.ckMaxMs.Load(), "ckpt_restarts": m.ckRestart.Load(), "dropped_msgs": m.tr.dropped.Load(), "big_msgs": m.tr.bigMsgs.Load(), "propose_errors": m.propErr.Load()}
		m.mu.Lock()
		var phs []map[string]any
		for _, name := range m.phaseOrd {
			p := m.phases[name]
			span := p.LastApply.Sub(p.FirstApply).Seconds()
			phs = append(phs, map[string]any{"phase": name, "applied": p.Applied, "offered": p.Offered, "dup": p.Dup,
				"p50_ms": p.H.Q(.5), "p99_ms": p.H.Q(.99), "p999_ms": p.H.Q(.999), "max_ms": p.H.MaxMs(),
				"apply_span_s": span, "t0_span_s": float64(p.LastT0-p.FirstT0) / 1e9})
		}
		out["phases"] = phs
		for k, v := range gcSnapshot() {
			out[k] = v
		}
		out["rchar_bytes"] = procRchar()
		fa := m.fsyncAll.Swap()
		out["raftlog_fsync"] = map[string]any{"n": fa.n, "p50_ms": fa.Q(.5), "p90_ms": fa.Q(.9), "p99_ms": fa.Q(.99), "p999_ms": fa.Q(.999), "max_ms": fa.MaxMs()}
		out["migrations"] = m.migs
		eb := map[string]any{}
		for op, b := range m.opBytes {
			x := map[string]any{"entries": m.opCount[op], "bytes": b, "bytes_per_entry": b / m.opCount[op]}
			if m.opRows[op] > 0 {
				x["bytes_per_row"] = b / m.opRows[op]
			}
			eb[op] = x
		}
		out["entry_bytes"] = eb
		for k, v := range m.extra {
			out[k] = v
		}
		m.mu.Unlock()
		if m.hub != nil {
			out["subs"] = m.hub.Summary()
		}
		var dg []string
		for _, t := range []string{"k_instance_r1", "k_instance_r2", "k_scale_r1"} {
			dg = append(dg, digest(m.rdb, t))
		}
		out["digests"] = dg
		b, _ := json.MarshalIndent(out, "", " ")
		os.WriteFile(fmt.Sprintf(resultsDir()+"/%s-m%d-summary.json", m.o.Run, m.o.ID), b, 0o644)
		m.slog.RemoveAll()
		tr.flush()
		log.Printf("summary: %s", b)
	})
}

func fileSize(p string) int64 {
	st, err := os.Stat(p)
	if err != nil {
		return 0
	}
	return st.Size()
}

func rss() int64 {
	b, err := os.ReadFile("/proc/self/statm")
	if err != nil {
		return 0
	}
	f := strings.Fields(string(b))
	if len(f) < 2 {
		return 0
	}
	v, _ := strconv.ParseInt(f[1], 10, 64)
	return v * int64(os.Getpagesize())
}

func cpuSec() float64 {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	return float64(ru.Utime.Sec+ru.Stime.Sec) + float64(ru.Utime.Usec+ru.Stime.Usec)/1e6
}

func (m *Member) metricsLoop() {
	os.MkdirAll(resultsDir(), 0o755)
	f, err := os.Create(fmt.Sprintf(resultsDir()+"/%s-m%d.csv", m.o.Run, m.o.ID))
	if err != nil {
		log.Fatal(err)
	}
	fmt.Fprintln(f, "ts,role,term,phase,offered,applied,p50_ms,p99_ms,max_ms,batch_avg,apply_tx_ms_max,fsync_ms_p99,db_bytes,wal_bytes,raftlog_bytes,rss_bytes,cpu_s,dropped_msgs,leader_changes,applied_index,bg_ckpt_ms,dev_w_ios,dev_w_kb,dev_busy_ms,dev_wait_w_ms,own_w_kb,commit_ms_max,commit_ms_sum")
	var prev [4]int64
	var prevOwn int64
	tk := time.NewTicker(time.Second)
	for range tk.C {
		h := m.lat.Swap()
		fh := m.fsyncH.Swap()
		ds := diskStats()
		own := ownWriteKB()
		bs, bc := m.batchSum.Swap(0), m.batchCnt.Swap(0)
		ba := 0.0
		if bc > 0 {
			ba = float64(bs) / float64(bc)
		}
		role := "follower"
		if m.isLeader.Load() {
			role = "leader"
		}
		fmt.Fprintf(f, "%.0f,%s,%d,%s,%d,%d,%.2f,%.2f,%.2f,%.1f,%.1f,%.2f,%d,%d,%d,%d,%.2f,%d,%d,%d,%d,%d,%d,%d,%d,%d,%.1f,%.1f\n",
			time.Since(m.start).Seconds(), role, m.term.Load(), m.phase.Load().(string), m.offered.Swap(0), m.appliedN.Swap(0),
			h.Q(.5), h.Q(.99), h.MaxMs(), ba, float64(m.txMaxUs.Swap(0))/1000, fh.Q(.99),
			fileSize(m.o.DB), fileSize(m.o.DB+"-wal"), m.slog.total.Load(), rss(), cpuSec(), m.tr.dropped.Load(), m.leadChg.Load(), m.applied.Load(),
			m.ckMsSec.Swap(0), ds[0]-prev[0], ds[1]-prev[1], ds[2]-prev[2], ds[3]-prev[3], own-prevOwn, float64(m.commitMaxUs.Swap(0))/1000, float64(m.commitSumUs.Swap(0))/1000)
		prev = ds
		prevOwn = own
		f.Sync()
	}
}

func (m *Member) httpServe() {
	http.HandleFunc("/status", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(map[string]any{"id": m.o.ID, "leader": m.lead.Load(), "term": m.term.Load(), "applied": m.applied.Load(),
			"db_bytes": fileSize(m.o.DB), "wal_bytes": fileSize(m.o.DB + "-wal"), "raftlog_bytes": m.slog.total.Load()})
	})
	http.ListenAndServe(fmt.Sprintf(":%d", 8080+int(m.o.ID)), nil)
}

// ---- load generation (leader only) ----

type job struct {
	t0  int64
	seq int64
	ph  string
	mk  func(seq, t0 int64, ph string) *Entry
}

var holdMu sync.RWMutex // chunk-same: the switch blocks decisions on the migrating kind

func (m *Member) propose(e *Entry) []byte {
	var pt *propTimes
	if tr != nil && e.Op == "decide" && e.T0 > 0 {
		pt = &propTimes{mk: nowNano()}
	}
	b, _ := json.Marshal(e)
	if pt != nil {
		pt.enc = nowNano()
		propMap.Store(e.ReqID, pt)
		defer func() { pt.prop = nowNano() }()
	}
	if e.Op == "decide" && len(e.Rows) > 0 && e.Rows[0].Kind == "instance" {
		holdMu.RLock()
		defer holdMu.RUnlock()
		// rows built before the switch carry the old kind revision; rebuild them as of now
		if kr := curGenKR.Load(); kr != 0 && int(kr) != e.Rows[0].KindRev {
			e.Rows[0] = convertR1(e.Rows[0])
			b, _ = json.Marshal(e)
		}
	}
	if err := m.n.Propose(contextBG, b); err != nil {
		m.propErr.Add(1)
	}
	return b
}

var seqCounter atomic.Int64

// openLoop offers entries at rate per second for dur; phase is read per send.
func (m *Member) openLoop(rate float64, dur time.Duration, phase func() string, mk func(seq, t0 int64, ph string) *Entry) {
	jobs := make(chan job, 1<<20)
	var wg sync.WaitGroup
	for i := 0; i < 8; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := range jobs {
				m.propose(j.mk(j.seq, j.t0, j.ph))
			}
		}()
	}
	start := time.Now()
	tk := time.NewTicker(time.Millisecond)
	var sent int64
	for now := range tk.C {
		el := now.Sub(start)
		if el >= dur || stopLoad.Load() {
			break
		}
		due := int64(rate * el.Seconds())
		for ; sent < due; sent++ {
			t0 := start.Add(time.Duration(float64(sent) / rate * 1e9)).UnixNano()
			ph := phase()
			m.mu.Lock()
			m.ph(ph).Offered++
			m.mu.Unlock()
			m.offered.Add(1)
			jobs <- job{t0: t0, seq: seqCounter.Add(1), ph: ph, mk: mk}
		}
	}
	tk.Stop()
	close(jobs)
	wg.Wait()
}

type gen struct {
	env   envelope
	pool  []string
	id    uint64
	kind  string
	kr    func() int
}

func newGen(env envelope, id uint64, kind string) *gen {
	r := rand.New(rand.NewSource(int64(id) * 7))
	g := &gen{env: env, id: id, kind: kind, kr: func() int {
		if v := curGenKR.Load(); v != 0 {
			return int(v)
		}
		return 1
	}}
	for i := 0; i < 256; i++ {
		g.pool = append(g.pool, facts(r))
	}
	return g
}

func (g *gen) decision(seq, t0 int64, ph string) *Entry {
	r := rand.New(rand.NewSource(seq))
	req := fmt.Sprintf("d-%d-%d-%d", g.id, time.Now().UnixNano()/1e9, seq)
	var row Row
	if g.kind == "scale" {
		w := r.Intn(g.env.workloads)
		row = Row{Kind: "scale", KindRev: 1, ID: scaleID(w), Op: "put", Fields: map[string]any{
			"tenant": tenantID(g.env.wlTenant(w)), "count": r.Intn(20) + 1, "reason": "autoscale", "facts": g.pool[r.Intn(256)], "actor": "scaler", "req_id": req}}
	} else {
		i := r.Intn(g.env.instances)
		w := g.env.instWorkload(i)
		kr := g.kr()
		f := map[string]any{"tenant": tenantID(g.env.wlTenant(w)), "workload": workloadID(w), "node": nodeID(r.Intn(g.env.nodes)),
			"mem_mib": 512, "facts": g.pool[r.Intn(256)], "actor": "scheduler", "req_id": req}
		if kr == 1 {
			f["cpu_milli"] = 250
			f["reason"] = "placement"
		} else {
			n := r.Intn(g.env.nodes)
			f["node"] = nodeID(n)
			f["zone"] = zoneOf(n)
			f["cpu"] = "250m"
			f["explanation"] = "placement"
		}
		row = Row{Kind: "instance", KindRev: kr, ID: instanceID(i), Op: "put", Fields: f}
	}
	return &Entry{V: 1, Op: "decide", ReqID: req, Tenant: row.Fields["tenant"].(string), Actor: "scheduler", Cause: "bench", SimTime: t0, T0: t0, Ph: ph, Rows: []Row{row}}
}

// proposeWait proposes and waits until applied locally.
func (m *Member) proposeWait(e *Entry, timeout time.Duration) bool {
	c := make(chan struct{})
	m.mu.Lock()
	m.waiters[e.ReqID] = c
	m.mu.Unlock()
	m.propose(e)
	select {
	case <-c:
		return true
	case <-time.After(timeout):
		return false
	}
}

func parseSteps(s string) (out []struct {
	rate float64
	dur  time.Duration
}) {
	for _, p := range strings.Split(s, ",") {
		a := strings.Split(p, ":")
		r, _ := strconv.ParseFloat(a[0], 64)
		d, _ := strconv.Atoi(a[1])
		out = append(out, struct {
			rate float64
			dur  time.Duration
		}{r, time.Duration(d) * time.Second})
	}
	return
}

func (m *Member) end() {
	time.Sleep(2 * time.Second)
	m.propose(&Entry{V: 1, Op: "end", ReqID: fmt.Sprintf("end-%d", time.Now().UnixNano()), T0: 0})
}

func (m *Member) runScenario() {
	g := newGen(m.env, m.o.ID, m.o.DKind)
	switch m.o.Scenario {
	case "steps":
		for _, st := range parseSteps(m.o.Steps) {
			name := fmt.Sprintf("r%.0f", st.rate)
			m.phase.Store(name)
			m.openLoop(st.rate, st.dur, func() string { return name }, g.decision)
		}
	case "b2":
		m.phase.Store("b2")
		t := time.Now()
		var seq int64
		for time.Since(t) < m.o.Dur {
			seq++
			e := g.decision(seq, time.Now().UnixNano(), "b2")
			m.mu.Lock()
			m.ph("b2").Offered++
			m.mu.Unlock()
			m.offered.Add(1)
			m.proposeWait(e, 10*time.Second)
		}
	case "b3":
		m.runB3(g)
	case "b6":
		m.runB6(g)
	case "b4":
		m.runB4(g)
	case "b8":
		m.runB8(g)
	default:
		log.Fatalf("unknown scenario %s", m.o.Scenario)
	}
	m.phase.Store("")
	m.end()
}

func sortedKeys(mm map[string]any) []string {
	var k []string
	for x := range mm {
		k = append(k, x)
	}
	sort.Strings(k)
	return k
}

// warm reads the current tables and their indexes through the writer connection,
// so the working set sits in SQLite's own 1 GiB page cache (the node's OS cache is under pressure).
func (m *Member) warm() {
	t := time.Now()
	for _, q := range []string{
		`SELECT sum(length(facts)) FROM k_instance_r1`,
		`SELECT count(*) FROM k_instance_r1 INDEXED BY k_instance_r1_tenant WHERE tenant > ''`,
		`SELECT count(*) FROM k_instance_r1 INDEXED BY k_instance_r1_node WHERE node > ''`,
		`SELECT count(*) FROM k_instance_r1 INDEXED BY k_instance_r1_workload WHERE workload > ''`,
		`SELECT sum(length(facts)) FROM k_scale_r1`,
		`SELECT count(*) FROM k_scale_r1 INDEXED BY k_scale_r1_tenant WHERE tenant > ''`,
		`SELECT count(*) FROM k_node_r1`,
		`SELECT count(*) FROM requests`,
	} {
		var x sql.NullInt64
		if err := m.ap.conn.QueryRowContext(contextBG, q).Scan(&x); err != nil {
			log.Printf("warm %s: %v", q, err)
		}
	}
	log.Printf("warmed cache in %v", time.Since(t))
}

// checkpointer runs PASSIVE checkpoints every second on its own connection,
// so checkpoint fsyncs stay off the apply path (writer has wal_autocheckpoint=0).
func (m *Member) checkpointer() {
	c, err := m.rdb.Conn(contextBG)
	if err != nil {
		log.Fatal(err)
	}
	lastFull := time.Now()
	for range time.Tick(time.Second) {
		var busy, lg, ck int
		t := time.Now()
		mode := "PASSIVE"
		if err := c.QueryRowContext(contextBG, "PRAGMA wal_checkpoint("+mode+")").Scan(&busy, &lg, &ck); err != nil {
			log.Printf("checkpoint: %v", err)
			continue
		}
		m.ckMsSec.Store(time.Since(t).Milliseconds())
		if d := time.Since(t).Milliseconds(); d > m.ckMaxMs.Load() {
			m.ckMaxMs.Store(d)
		}
		if busy == 0 && lg == ck {
			m.ckFull.Add(1)
			lastFull = time.Now()
		} else {
			m.ckPartial.Add(1)
		}
		if g := time.Since(lastFull).Milliseconds(); g > m.ckMaxGapMs.Load() {
			m.ckMaxGapMs.Store(g)
		}
	}
}

func (m *Member) smartCheckpointer() {
	c, err := m.rdb.Conn(contextBG)
	if err != nil {
		log.Fatal(err)
	}
	for {
		var busy, lg, ck int
		t := time.Now()
		if err := c.QueryRowContext(contextBG, "PRAGMA wal_checkpoint(PASSIVE)").Scan(&busy, &lg, &ck); err != nil {
			log.Printf("checkpoint: %v", err)
		}
		d := time.Since(t)
		if d.Milliseconds() > m.ckMaxMs.Load() {
			m.ckMaxMs.Store(d.Milliseconds())
		}
		m.ckPartial.Add(1)
		if d < 50*time.Millisecond {
			time.Sleep(50*time.Millisecond - d)
		}
	}
}

var curGenKR atomic.Int64

func convertR1(r Row) Row {
	f := map[string]any{}
	for k, v := range r.Fields {
		f[k] = v
	}
	n, _ := strconv.Atoi(strings.TrimPrefix(f["node"].(string), "n-"))
	f["zone"] = zoneOf(n)
	f["cpu"] = fmt.Sprintf("%vm", f["cpu_milli"])
	f["explanation"] = f["reason"]
	delete(f, "cpu_milli")
	delete(f, "reason")
	return Row{Kind: r.Kind, KindRev: 2, ID: r.ID, Op: r.Op, Fields: f}
}

// diskStats returns cumulative [writes completed, KB written, io busy ms, write wait ms]
// for the block device behind /data (whole-node view: includes every pod's I/O on that disk).
var devName string

func diskStats() [4]int64 {
	if devName == "" {
		b, _ := os.ReadFile("/proc/self/mountinfo")
		for _, l := range strings.Split(string(b), "\n") {
			f := strings.Fields(l)
			if len(f) > 9 && f[4] == "/data" {
				for i, x := range f {
					if x == "-" && i+2 < len(f) {
						devName = strings.TrimPrefix(f[i+2], "/dev/")
					}
				}
			}
		}
		devName = strings.TrimRightFunc(devName, func(r rune) bool { return r >= '0' && r <= '9' })
	}
	b, _ := os.ReadFile("/proc/diskstats")
	for _, l := range strings.Split(string(b), "\n") {
		f := strings.Fields(l)
		if len(f) > 13 && f[2] == devName {
			p := func(i int) int64 { v, _ := strconv.ParseInt(f[i], 10, 64); return v }
			return [4]int64{p(7), p(9) / 2, p(12), p(10)}
		}
	}
	return [4]int64{}
}

func ownWriteKB() int64 {
	b, _ := os.ReadFile("/proc/self/io")
	for _, l := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(l, "write_bytes:") {
			v, _ := strconv.ParseInt(strings.TrimSpace(strings.TrimPrefix(l, "write_bytes:")), 10, 64)
			return v / 1024
		}
	}
	return 0
}

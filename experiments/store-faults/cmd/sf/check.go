package main

// sfcheck: run on a stopped member's directory, the generator's log and
// the observer file. See ../../PLAN.md, "The checker".

import (
	"bufio"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"

	"go.etcd.io/raft/v3/raftpb"
	_ "modernc.org/sqlite"

	"github.com/oldsj/k8s-nextgen/internal/store/member"
	"github.com/oldsj/k8s-nextgen/internal/store/raftlog"
)

const envelopeSize = 17

type checkReport struct {
	Dir                    string
	Pass                   bool
	Problems               []string
	Acked, Failed, Unknown int
	// C.1
	AckedLost        int
	AckedLostExample []string
	AckedNotInLog    int // the log entry at the acknowledged index carries another request
	AckedCompacted   int // index below the log's first: checked by the requests row only
	// C.2
	HistoryTwice   int
	RequestsNoHist int
	LoggedTwice    int // request IDs in two or more entries (retries)
	UnknownApplied int
	// observer
	ObsIndexReused   int
	ObsReusedExample []string
	ObsTermsByPid    map[string][]uint64
	TermsReused      int
	// C.3
	RebuildEqual bool
	ReplayEqual  bool
	ReplayFrom   uint64
	DigestA      string
	DigestB      string
	DigestReplay string
	AppliedA     uint64
	// C.4
	Integrity string
	// lost flush
	LostFlush          bool
	Prefix             bool
	PrefixViolations   int
	HighestSurvivedIdx uint64
	LowestLostIdx      uint64
	DBNotInLog         int
	HistoryWithoutInst int
	AppliedPastLog     bool
	OpenError          string
	RebuildOnly        string // when the member would not open: the result of a rebuild without state.db
	CheckSeconds       float64
}

func (r *checkReport) bad(format string, a ...any) {
	r.Problems = append(r.Problems, fmt.Sprintf(format, a...))
}

func checkMain(args []string) error {
	fs := flag.NewFlagSet("check", flag.ExitOnError)
	dir := fs.String("dir", "", "the stopped member's directory")
	reqlog := fs.String("reqlog", "", "generator log (gzipped CSV)")
	obs := fs.String("observer", "", "observer file")
	work := fs.String("work", "", "scratch directory (removed after)")
	out := fs.String("out", "", "report path (JSON)")
	lost := fs.Bool("lostflush", false, "a flush lied: report loss instead of failing on it")
	fs.Parse(args)
	rep := runCheck(*dir, *reqlog, *obs, *work, *lost)
	b, _ := json.MarshalIndent(rep, "", "  ")
	if *out != "" {
		os.WriteFile(*out, b, 0o644)
	}
	fmt.Printf("check: pass=%v problems=%d acked=%d lost=%d twice=%d rebuild=%v replay=%v integrity=%s\n",
		rep.Pass, len(rep.Problems), rep.Acked, rep.AckedLost, rep.HistoryTwice, rep.RebuildEqual, rep.ReplayEqual, rep.Integrity)
	for _, p := range rep.Problems {
		fmt.Println("  problem:", p)
	}
	return nil
}

func cpDir(src, dst string, skipDB bool) error {
	os.RemoveAll(dst)
	if err := exec.Command("cp", "-a", src, dst).Run(); err != nil {
		return fmt.Errorf("cp %s: %w", src, err)
	}
	if skipDB {
		for _, s := range []string{"", "-wal", "-shm", "-journal"} {
			os.Remove(filepath.Join(dst, "state.db"+s))
		}
	}
	return nil
}

func openDB(path string) (*sql.DB, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?_pragma=busy_timeout(5000)")
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	return db, nil
}

var digestTables = []string{"nodes", "instances", "history", "requests", "objects", "store_failed_entries"}

// digest hashes every applier table and the failed entries, in key order.
func digest(db *sql.DB) (string, error) {
	h := sha256.New()
	for _, t := range digestTables {
		rows, err := db.Query("SELECT * FROM " + t + " ORDER BY 1, 2")
		if err != nil {
			return "", fmt.Errorf("%s: %w", t, err)
		}
		cols, _ := rows.Columns()
		vals := make([]any, len(cols))
		ptrs := make([]any, len(cols))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		fmt.Fprintf(h, "[%s]", t)
		for rows.Next() {
			if err := rows.Scan(ptrs...); err != nil {
				rows.Close()
				return "", err
			}
			for _, v := range vals {
				fmt.Fprintf(h, "%v\x1f", v)
			}
			h.Write([]byte{'\n'})
		}
		rows.Close()
	}
	return hex.EncodeToString(h.Sum(nil))[:16], nil
}

// openCloseMember opens and closes the member in a child process: the
// member's fatal path exits the process, which must not end the checker.
func openCloseMember(dir string) (uint64, error) {
	self, _ := os.Executable()
	out, err := exec.Command(self, "openclose", dir).CombinedOutput()
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	last := lines[len(lines)-1]
	if err != nil {
		// keep the member's own message, not raft's log lines
		msg := []string{}
		for _, l := range lines {
			if strings.HasPrefix(l, "member:") || strings.HasPrefix(l, "openclose:") {
				msg = append(msg, l)
			}
		}
		return 0, fmt.Errorf("%v: %s", err, strings.Join(msg, " | "))
	}
	var a uint64
	if _, e := fmt.Sscanf(last, "applied %d", &a); e != nil {
		return 0, fmt.Errorf("openclose: unexpected output %q", last)
	}
	return a, nil
}

func openCloseMain(args []string) error {
	a, err := openCloseInProcess(args[0])
	if err != nil {
		return err
	}
	fmt.Printf("applied %d\n", a)
	return nil
}

func openCloseInProcess(dir string) (uint64, error) {
	m, err := member.Open(dir, decisions{}, member.Options{SnapshotEvery: 1 << 40})
	if err != nil {
		return 0, err
	}
	// Wait for the apply loop to reach the log's end.
	for i := 0; i < 600; i++ {
		st := m.Status()
		if st.Applied >= st.LastIndex {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	a := m.Applied()
	return a, m.Close()
}

func runCheck(dir, reqlog, obs, work string, lost bool) *checkReport {
	start := time.Now()
	rep := &checkReport{Dir: dir, LostFlush: lost, Integrity: "not run"}
	defer func() {
		rep.Pass = len(rep.Problems) == 0
		rep.CheckSeconds = time.Since(start).Seconds()
		os.RemoveAll(work)
	}()
	os.MkdirAll(work, 0o755)
	a := filepath.Join(work, "a")
	b := filepath.Join(work, "b")
	if err := cpDir(dir, a, false); err != nil {
		rep.bad("%v", err)
		return rep
	}
	if err := cpDir(dir, b, true); err != nil {
		rep.bad("%v", err)
		return rep
	}

	// C.4 on the database as the member left it.
	if db, err := openDB(filepath.Join(a, "state.db")); err == nil {
		var s string
		if err := db.QueryRow("PRAGMA integrity_check").Scan(&s); err != nil {
			s = "error: " + err.Error()
		}
		rep.Integrity = s
		db.Close()
	}
	if rep.Integrity != "ok" {
		rep.bad("integrity_check: %s", rep.Integrity)
	}

	// C.3 a: open the copy as is; b: the copy without its database, rebuilt
	// from the newest log snapshot plus the log suffix.
	appliedA, err := openCloseMember(a)
	if err != nil {
		rep.OpenError = err.Error()
		rep.bad("opening the member directory: %v", err)
		// Would the member's own rebuild (no state.db: newest log snapshot
		// plus the log suffix) have given a sound database?
		if ab, err := openCloseMember(b); err != nil {
			rep.RebuildOnly = "fails: " + err.Error()
		} else {
			rep.RebuildOnly = fmt.Sprintf("ok, applied %d", ab)
			if db, err := openDB(filepath.Join(b, "state.db")); err == nil {
				var s string
				db.QueryRow("PRAGMA integrity_check").Scan(&s)
				rep.RebuildOnly += ", integrity " + s
				db.Close()
			}
		}
		if reqlog != "" {
			if _, recs, err := readReqLog(reqlog); err == nil {
				for _, r := range recs {
					switch r.Outcome {
					case "applied":
						rep.Acked++
					case "failed":
						rep.Failed++
					default:
						rep.Unknown++
					}
				}
			}
		}
		return rep
	}
	rep.AppliedA = appliedA
	if _, err := openCloseMember(b); err != nil {
		rep.bad("rebuilding without state.db: %v", err)
	}
	dbA, err := openDB(filepath.Join(a, "state.db"))
	if err != nil {
		rep.bad("%v", err)
		return rep
	}
	defer dbA.Close()
	rep.DigestA, err = digest(dbA)
	if err != nil {
		rep.bad("digest a: %v", err)
	}
	if dbB, err := openDB(filepath.Join(b, "state.db")); err == nil {
		rep.DigestB, _ = digest(dbB)
		dbB.Close()
	}
	rep.RebuildEqual = rep.DigestA != "" && rep.DigestA == rep.DigestB
	if !rep.RebuildEqual {
		rep.bad("rebuilt database differs: %s vs %s", rep.DigestA, rep.DigestB)
	}

	// The log, as the reopened member left it.
	lg, err := raftlog.Open(a)
	if err != nil {
		rep.bad("raft log: %v", err)
		return rep
	}
	st := lg.Storage()
	first, _ := st.FirstIndex()
	last, _ := st.LastIndex()
	logReq := map[uint64]string{}
	reqIdx := map[string][]uint64{}
	var ents []*raftpb.Entry
	if last >= first {
		ents, err = st.Entries(first, last+1, 1<<62)
		if err != nil {
			rep.bad("reading log: %v", err)
		}
	}
	for _, e := range ents {
		d := e.GetData()
		if e.GetType() != raftpb.EntryNormal || len(d) <= envelopeSize {
			continue
		}
		var p payload
		if json.Unmarshal(d[envelopeSize:], &p) == nil && p.R != "" {
			logReq[e.GetIndex()] = p.R
			reqIdx[p.R] = append(reqIdx[p.R], e.GetIndex())
		}
	}
	for _, ix := range reqIdx {
		if len(ix) > 1 {
			rep.LoggedTwice++
		}
	}

	// C.3 replay: the newest snapshot's copy plus every later entry,
	// through this checker's own transaction loop.
	if snapPath, err := lg.SnapshotData(); err == nil {
		meta, _ := lg.LastSnapshot()
		rep.ReplayFrom = meta.GetIndex()
		d, err := replay(snapPath, filepath.Join(work, "replay.db"), ents, meta.GetIndex())
		if err != nil {
			rep.bad("replay: %v", err)
		}
		rep.DigestReplay = d
		rep.ReplayEqual = d == rep.DigestA
		if !rep.ReplayEqual {
			rep.bad("replayed database differs: %s vs %s", d, rep.DigestA)
		}
	} else {
		rep.bad("no log snapshot to replay from: %v", err)
	}
	lg.Close()

	// The database's own view.
	reqs := map[string]uint64{}
	if rows, err := dbA.Query("SELECT req_id, rev FROM requests"); err == nil {
		for rows.Next() {
			var r string
			var v uint64
			rows.Scan(&r, &v)
			reqs[r] = v
		}
		rows.Close()
	}
	hist := map[string]int{}
	if rows, err := dbA.Query("SELECT req_id, count(*) FROM history GROUP BY req_id"); err == nil {
		for rows.Next() {
			var r string
			var n int
			rows.Scan(&r, &n)
			hist[r] = n
		}
		rows.Close()
	}
	for r, n := range hist {
		if n > 1 {
			rep.HistoryTwice++
			if len(rep.Problems) < 50 {
				rep.bad("request %s has %d history rows", r, n)
			}
		}
	}
	for r := range reqs {
		if hist[r] != 1 {
			rep.RequestsNoHist++
		}
	}
	if rep.RequestsNoHist > 0 {
		rep.bad("%d requests rows without exactly one history row", rep.RequestsNoHist)
	}
	// A decision in the database that is not in the log.
	for r, v := range reqs {
		if v >= first && logReq[v] != r {
			rep.DBNotInLog++
		}
	}
	if rep.DBNotInLog > 0 {
		rep.bad("%d requests rows whose log entry carries another request", rep.DBNotInLog)
	}
	// A history row without its instance (not retired since).
	dbA.QueryRow(`SELECT count(*) FROM history h WHERE h.op != 'retire' AND NOT EXISTS (SELECT 1 FROM instances i WHERE i.id = h.id)
		AND NOT EXISTS (SELECT 1 FROM history r WHERE r.id = h.id AND r.op = 'retire' AND r.rev > h.rev)`).Scan(&rep.HistoryWithoutInst)
	if rep.HistoryWithoutInst > 0 {
		rep.bad("%d history rows without their instance", rep.HistoryWithoutInst)
	}

	// C.1 and C.2 against the generator's log.
	if reqlog != "" {
		_, recs, err := readReqLog(reqlog)
		if err != nil {
			rep.bad("reading %s: %v", reqlog, err)
		}
		type ack struct {
			req  string
			idx  uint64
			term uint64
		}
		var acks []ack
		for _, r := range recs {
			switch r.Outcome {
			case "applied":
				rep.Acked++
				acks = append(acks, ack{r.Req, r.Idx, r.Term})
			case "failed":
				rep.Failed++
			default:
				rep.Unknown++
				if _, ok := reqs[r.Req]; ok {
					rep.UnknownApplied++
				}
			}
		}
		sort.Slice(acks, func(i, j int) bool { return acks[i].idx < acks[j].idx })
		// The prefix rule is about the state one process left behind, so it
		// compares decisions acknowledged in the same term: after a restart
		// new decisions reuse the lost indexes in a later term.
		var lostIdx, lostTerm []uint64
		survMax := map[uint64]uint64{}
		for _, k := range acks {
			v, ok := reqs[k.req]
			survived := ok && v == k.idx
			if !survived {
				rep.AckedLost++
				lostIdx = append(lostIdx, k.idx)
				lostTerm = append(lostTerm, k.term)
				if len(rep.AckedLostExample) < 10 {
					rep.AckedLostExample = append(rep.AckedLostExample, fmt.Sprintf("%s@%d (db: %v %d)", k.req, k.idx, ok, v))
				}
				continue
			}
			if k.idx >= first {
				if logReq[k.idx] != k.req {
					rep.AckedNotInLog++
				}
			} else {
				rep.AckedCompacted++
			}
			if k.idx > rep.HighestSurvivedIdx {
				rep.HighestSurvivedIdx = k.idx
			}
			if k.idx > survMax[k.term] {
				survMax[k.term] = k.idx
			}
		}
		if len(lostIdx) > 0 {
			rep.LowestLostIdx = lostIdx[0]
		}
		for i, li := range lostIdx {
			if li < survMax[lostTerm[i]] {
				rep.PrefixViolations++
			}
		}
		rep.Prefix = rep.PrefixViolations == 0
		if !lost {
			if rep.AckedLost > 0 {
				rep.bad("C.1: %d acknowledged decisions lost, e.g. %v", rep.AckedLost, rep.AckedLostExample)
			}
		} else if !rep.Prefix {
			rep.bad("lost flush: survivors are not a prefix: %d lost below a survivor acknowledged in the same term", rep.PrefixViolations)
		}
		if rep.AckedNotInLog > 0 {
			rep.bad("C.1: %d acknowledged decisions whose log entry carries another request", rep.AckedNotInLog)
		}
	}

	// The observer: an index applied with two request IDs, and terms reused.
	if obs != "" {
		if f, err := os.Open(obs); err == nil {
			seen := map[uint64]string{}
			rep.ObsTermsByPid = map[string][]uint64{}
			termPid := map[uint64]string{}
			sc := bufio.NewScanner(f)
			for sc.Scan() {
				fl := strings.Fields(sc.Text())
				if len(fl) < 4 || strings.HasPrefix(fl[0], "#") {
					continue
				}
				idx, _ := strconv.ParseUint(fl[0], 10, 64)
				term, _ := strconv.ParseUint(fl[1], 10, 64)
				req, pid := fl[2], fl[3]
				if p, ok := termPid[term]; ok && p != pid {
					rep.TermsReused++
					termPid[term] = pid
				} else if !ok {
					termPid[term] = pid
					rep.ObsTermsByPid[pid] = append(rep.ObsTermsByPid[pid], term)
				}
				if s, ok := seen[idx]; ok && s != req {
					rep.ObsIndexReused++
					if len(rep.ObsReusedExample) < 5 {
						rep.ObsReusedExample = append(rep.ObsReusedExample, fmt.Sprintf("%d: %s then %s", idx, s, req))
					}
				}
				seen[idx] = req
			}
			f.Close()
			if !lost && rep.ObsIndexReused > 0 {
				rep.bad("C.2: the observer saw %d indexes applied with two request IDs", rep.ObsIndexReused)
			}
		}
	}
	return rep
}

// replay applies entries after `from` to a copy of the snapshot's database
// with savepoints per entry, as the member does, through the test applier.
func replay(snap, path string, ents []*raftpb.Entry, from uint64) (string, error) {
	os.Remove(path)
	if err := exec.Command("cp", snap, path).Run(); err != nil {
		return "", err
	}
	db, err := openDB(path)
	if err != nil {
		return "", err
	}
	defer db.Close()
	t, err := db.Begin()
	if err != nil {
		return "", err
	}
	for _, e := range ents {
		if e.GetIndex() <= from || e.GetType() != raftpb.EntryNormal || len(e.GetData()) == 0 {
			continue
		}
		d := e.GetData()
		if len(d) < envelopeSize {
			t.Exec(`INSERT INTO store_failed_entries VALUES(?, ?)`, e.GetIndex(), "envelope shorter than its header")
			continue
		}
		if _, err := t.Exec("SAVEPOINT e"); err != nil {
			return "", err
		}
		_, aerr := func() (res []byte, err error) {
			defer func() {
				if r := recover(); r != nil {
					err = fmt.Errorf("panic: %v", r)
				}
			}()
			return applyDecision(sqlTx{t}, e.GetIndex(), d[envelopeSize:])
		}()
		if aerr != nil {
			t.Exec("ROLLBACK TO e")
			t.Exec("RELEASE e")
			if _, err := t.Exec(`INSERT INTO store_failed_entries VALUES(?, ?)`, e.GetIndex(), aerr.Error()); err != nil {
				return "", err
			}
			continue
		}
		t.Exec("RELEASE e")
	}
	if err := t.Commit(); err != nil {
		return "", err
	}
	return digest(db)
}

type sqlTx struct{ t *sql.Tx }

func (s sqlTx) Exec(q string, args ...any) error { _, err := s.t.Exec(q, args...); return err }
func (s sqlTx) QueryRow(q string, args ...any) member.Row {
	return s.t.QueryRow(q, args...)
}

var _ = errors.New

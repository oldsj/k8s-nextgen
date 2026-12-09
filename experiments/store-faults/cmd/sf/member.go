package main

// sfmember: first-build's member (internal/store/member, unchanged, at the
// pinned commit) with a decision-shaped test applier, served on 127.0.0.1.

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/rand"
	"net"
	"net/http"
	"os"
	"os/signal"
	"reflect"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// payload is one log entry's content. A decision carries everything it
// writes, so applying it is deterministic.
type payload struct {
	R    string     `json:"r,omitempty"` // request ID
	O    string     `json:"o"`           // schema | seed | update | create | retire
	I    string     `json:"i,omitempty"` // instance ID
	N    string     `json:"n,omitempty"` // node
	F    string     `json:"f,omitempty"` // copied facts, about 700 bytes
	A    string     `json:"a,omitempty"` // actor
	Rows [][]string `json:"rows,omitempty"`
}

var schemaSQL = []string{
	`CREATE TABLE IF NOT EXISTS nodes(id TEXT PRIMARY KEY, zone TEXT, facts TEXT)`,
	`CREATE TABLE IF NOT EXISTS instances(id TEXT PRIMARY KEY, tenant TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, rev INTEGER)`,
	`CREATE INDEX IF NOT EXISTS instances_node ON instances(node)`,
	`CREATE TABLE IF NOT EXISTS history(id TEXT, rev INTEGER, op TEXT, node TEXT, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, PRIMARY KEY(id, rev)) WITHOUT ROWID`,
	`CREATE TABLE IF NOT EXISTS requests(req_id TEXT PRIMARY KEY, rev INTEGER, reply TEXT) WITHOUT ROWID`,
	`CREATE TABLE IF NOT EXISTS objects(id TEXT PRIMARY KEY, kind TEXT, facts TEXT)`,
}

// tx is what the applier needs; member.Tx satisfies it, and so does the
// checker's own replayer.
type tx interface {
	Exec(query string, args ...any) error
	QueryRow(query string, args ...any) member.Row
}

type decisions struct{}

func (decisions) Apply(t member.Tx, index uint64, b []byte) ([]byte, error) {
	return applyDecision(t, index, b)
}

func applyDecision(t tx, index uint64, b []byte) ([]byte, error) {
	var p payload
	if err := json.Unmarshal(b, &p); err != nil {
		return nil, err
	}
	switch p.O {
	case "schema":
		for _, q := range schemaSQL {
			if err := t.Exec(q); err != nil {
				return nil, err
			}
		}
		return []byte("ok"), nil
	case "seed":
		for _, r := range p.Rows {
			var err error
			switch r[0] {
			case "node":
				err = t.Exec(`INSERT INTO nodes VALUES(?,?,?)`, r[1], r[2], r[3])
			case "instance":
				err = t.Exec(`INSERT INTO instances VALUES(?,?,?,?,250,512,'initial',?,'seed','',0)`, r[1], r[2], r[3], r[4], r[5])
			default:
				err = t.Exec(`INSERT INTO objects VALUES(?,?,?)`, r[1], r[0], r[2])
			}
			if err != nil {
				return nil, err
			}
		}
		return []byte("ok"), nil
	}
	// A decision. A request ID already stored applies as a no-op and
	// returns the stored reply (ADR 0027).
	var reply string
	err := t.QueryRow(`SELECT reply FROM requests WHERE req_id = ?`, p.R).Scan(&reply)
	if err == nil {
		return []byte(reply), nil
	}
	if !errors.Is(err, member.ErrNoRows) {
		return nil, err
	}
	switch p.O {
	case "update", "create":
		err = t.Exec(`INSERT INTO instances(id, tenant, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id, rev)
			VALUES(?, 't-1', 'w-1', ?, 250, 512, 'placement', ?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET node=excluded.node, reason=excluded.reason, facts=excluded.facts, actor=excluded.actor, req_id=excluded.req_id, rev=excluded.rev`,
			p.I, p.N, p.F, p.A, p.R, index)
	case "retire":
		err = t.Exec(`DELETE FROM instances WHERE id = ?`, p.I)
	default:
		return nil, fmt.Errorf("unknown operation %q", p.O)
	}
	if err != nil {
		return nil, err
	}
	if err := t.Exec(`INSERT INTO history VALUES(?,?,?,?,?,?,?,?)`, p.I, index, p.O, p.N, "placement", p.F, p.A, p.R); err != nil {
		return nil, err
	}
	reply = fmt.Sprintf(`{"rev":%d}`, index)
	if err := t.Exec(`INSERT INTO requests VALUES(?,?,?)`, p.R, index, reply); err != nil {
		return nil, err
	}
	return []byte(reply), nil
}

// factsPool is about 700 bytes of copied facts per decision.
var factsPool = func() []string {
	r := rand.New(rand.NewSource(7))
	var out []string
	const letters = "abcdefghijklmnopqrstuvwxyz0123456789"
	for i := 0; i < 256; i++ {
		var b strings.Builder
		b.WriteString(`{"observed":"`)
		for b.Len() < 690 {
			b.WriteByte(letters[r.Intn(len(letters))])
		}
		b.WriteString(`"}`)
		out = append(out, b.String())
	}
	return out
}()

type seedSize struct{ nodes, instances, objects int }

var seedSizes = map[string]seedSize{
	"homelab": {100, 3000, 20000},
	"1k":      {1000, 30000, 200000},
	"tiny":    {10, 300, 1000},
}

func instanceID(i int) string { return fmt.Sprintf("i-%07d", i) }
func nodeID(i int) string     { return fmt.Sprintf("n-%05d", i) }

func seedMain(args []string) error {
	fs := flag.NewFlagSet("seed", flag.ExitOnError)
	dir := fs.String("dir", "", "member directory to create")
	size := fs.String("size", "homelab", "homelab | 1k")
	fs.Parse(args)
	sz, ok := seedSizes[*size]
	if !ok {
		return fmt.Errorf("unknown size %q", *size)
	}
	m, err := member.Open(*dir, decisions{}, member.Options{SnapshotEvery: 1 << 40})
	if err != nil {
		return err
	}
	ctx := context.Background()
	prop := func(p payload) error {
		b, _ := json.Marshal(p)
		r, err := m.Propose(ctx, b)
		if err == nil && r.Failed != "" {
			err = errors.New(r.Failed)
		}
		return err
	}
	if err := prop(payload{O: "schema"}); err != nil {
		return err
	}
	r := rand.New(rand.NewSource(1))
	var rows [][]string
	flush := func(force bool) error {
		if len(rows) >= 500 || (force && len(rows) > 0) {
			err := prop(payload{O: "seed", Rows: rows})
			rows = nil
			return err
		}
		return nil
	}
	for i := 0; i < sz.nodes; i++ {
		rows = append(rows, []string{"node", nodeID(i), fmt.Sprintf("z-%d", i%3), factsPool[r.Intn(256)][:200]})
		if err := flush(false); err != nil {
			return err
		}
	}
	for i := 0; i < sz.instances; i++ {
		rows = append(rows, []string{"instance", instanceID(i), fmt.Sprintf("t-%d", i%50), fmt.Sprintf("w-%d", i%(sz.instances/30)), nodeID(r.Intn(sz.nodes)), factsPool[r.Intn(256)]})
		if err := flush(false); err != nil {
			return err
		}
	}
	for i := 0; i < sz.objects-sz.nodes-sz.instances; i++ {
		rows = append(rows, []string{"filler", fmt.Sprintf("o-%07d", i), factsPool[r.Intn(256)]})
		if err := flush(false); err != nil {
			return err
		}
	}
	if err := flush(true); err != nil {
		return err
	}
	idx, err := m.Snapshot()
	if err != nil {
		return err
	}
	st := m.Status()
	fmt.Printf("seed %s: %d nodes, %d instances, %d objects; snapshot at %d; log %d..%d\n", *size, sz.nodes, sz.instances, sz.objects, idx, st.FirstIndex, st.LastIndex)
	return m.Close()
}

// memberMain serves the member on 127.0.0.1 until SIGTERM.
func memberMain(args []string) error {
	fs := flag.NewFlagSet("member", flag.ExitOnError)
	dir := fs.String("dir", "", "member directory")
	addr := fs.String("addr", "127.0.0.1:7070", "listen address")
	obs := fs.String("observer", "", "observer file, outside the emulated disk")
	every := fs.Uint64("snapshot-every", 0, "entries between log snapshots (0: the member's default, 10,000)")
	dbCheck := fs.String("db-check", "", "the start's database check, full | quick | off (commits that have one; empty: the member's default)")
	fs.Parse(args)
	if err := crashpoint.Check(member.CrashPoints); err != nil {
		return err
	}
	t0 := time.Now()
	fmt.Printf("%s member: starting pid %d\n", stamp(), os.Getpid())
	opts := member.Options{SnapshotEvery: *every}
	if err := setDBCheck(&opts, *dbCheck); err != nil {
		return err
	}
	m, err := member.Open(*dir, decisions{}, opts)
	if err != nil {
		fmt.Printf("%s member: open failed after %.3f s: %v\n", stamp(), time.Since(t0).Seconds(), err)
		return err
	}
	st := m.Status()
	term := st.Term
	fmt.Printf("%s member: leads at term %d after %.3f s; log %d..%d; applied %d; rebuilt from %d\n", stamp(), term, time.Since(t0).Seconds(), st.FirstIndex, st.LastIndex, st.Applied, st.RebuiltFrom)
	if b, err := json.Marshal(st); err == nil {
		var mm map[string]any
		json.Unmarshal(b, &mm)
		if c, ok := mm["DBCheck"]; ok {
			ls := ""
			if v, ok := mm["LastStop"]; ok {
				ls = fmt.Sprintf("last stop %q; ", v)
			}
			fmt.Printf("%s member: start check %v took %.3f s; %sdamage %q\n", stamp(), c, mm["DBCheckTime"].(float64)/1e9, ls, mm["DBDamage"])
		}
	}
	fmt.Printf("%s member: pragmas %s\n", stamp(), st.Pragmas)

	if *obs != "" {
		go observe(m, *obs, term)
	}
	ln, err := net.Listen("tcp", *addr)
	if err != nil {
		return err
	}
	mux := http.NewServeMux()
	mux.HandleFunc("POST /propose", func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
		if err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		var p payload
		if err := json.Unmarshal(body, &p); err != nil {
			http.Error(w, err.Error(), 400)
			return
		}
		// The leader's evaluation: copy the facts in.
		if p.O != "retire" && p.F == "" {
			p.F = factsPool[int(fnv32(p.R))%len(factsPool)]
		}
		b, _ := json.Marshal(p)
		reply, err := m.Propose(r.Context(), b)
		if err != nil {
			http.Error(w, err.Error(), 503)
			return
		}
		json.NewEncoder(w).Encode(map[string]any{"idx": reply.Index, "term": term, "result": string(reply.Result), "failed": reply.Failed})
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		json.NewEncoder(w).Encode(m.Status())
	})
	mux.HandleFunc("POST /snapshot", func(w http.ResponseWriter, r *http.Request) {
		t := time.Now()
		idx, err := m.Snapshot()
		if err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		fmt.Fprintf(w, "%d %.3f\n", idx, time.Since(t).Seconds())
	})
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	<-sig
	fmt.Printf("%s member: stopping\n", stamp())
	ln.Close()
	err = m.Close()
	fmt.Printf("%s member: closed: %v\n", stamp(), err)
	return err
}

func stamp() string { return time.Now().Format("15:04:05.000") }

func fnv32(s string) uint32 {
	h := uint32(2166136261)
	for i := 0; i < len(s); i++ {
		h ^= uint32(s[i])
		h *= 16777619
	}
	return h
}

// observe writes every applied entry's index, term and request ID to a
// file outside the emulated disk: the outside world, which remembers what
// it was told when the disk forgets.
func observe(m *member.Member, path string, term uint64) {
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		fmt.Fprintf(os.Stderr, "observer: %v\n", err)
		return
	}
	w := bufio.NewWriter(f)
	var mu sync.Mutex
	go func() {
		for range time.Tick(200 * time.Millisecond) {
			mu.Lock()
			w.Flush()
			mu.Unlock()
		}
	}()
	pid := os.Getpid()
	from := m.Status().FirstIndex
	for {
		ch, err := m.Subscribe(context.Background(), from)
		if err != nil {
			mu.Lock()
			fmt.Fprintf(w, "# gap from %d: %v\n", from, err)
			mu.Unlock()
			from = m.Status().FirstIndex
			time.Sleep(100 * time.Millisecond)
			continue
		}
		for e := range ch {
			from = e.Index + 1
			if e.Internal || len(e.Payload) == 0 {
				continue
			}
			var p payload
			if json.Unmarshal(e.Payload, &p) != nil || p.R == "" {
				continue
			}
			mu.Lock()
			fmt.Fprintf(w, "%d %d %s %d\n", e.Index, term, p.R, pid)
			mu.Unlock()
		}
		time.Sleep(50 * time.Millisecond) // closed: fell behind or member closing
	}
}

// setDBCheck sets Options.DBCheck on commits that have it (f285bcb on),
// by reflection, so one source builds against every pinned commit.
func setDBCheck(o *member.Options, v string) error {
	if v == "" {
		return nil
	}
	f := reflect.ValueOf(o).Elem().FieldByName("DBCheck")
	if !f.IsValid() {
		return fmt.Errorf("this commit's member has no database check; -db-check %s refused", v)
	}
	f.SetString(v)
	return nil
}

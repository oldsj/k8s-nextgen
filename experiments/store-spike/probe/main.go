// Probe: compiles against raft v3.7.0 and modernc sqlite, single-member loop.
package main

import (
	"context"
	"database/sql"
	"encoding/binary"
	"fmt"
	"os"
	"sort"
	"sync"
	"time"

	"go.etcd.io/raft/v3"
	pb "go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

func main() {
	dir := os.Args[1]
	db, err := sql.Open("sqlite", "file:"+dir+"/probe.db?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)")
	if err != nil { panic(err) }
	db.SetMaxOpenConns(1)
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS d(id INTEGER PRIMARY KEY, body BLOB); CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER)`); err != nil { panic(err) }
	logf, _ := os.OpenFile(dir+"/raft.log", os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	st := raft.NewMemoryStorage()
	n := raft.StartNode(&raft.Config{ID: 1, ElectionTick: 10, HeartbeatTick: 1, Storage: st, MaxSizePerMsg: 1 << 20, MaxInflightMsgs: 256, MaxUncommittedEntriesSize: 1 << 30}, []raft.Peer{{ID: 1}})
	var mu sync.Mutex
	waiters := map[uint64]chan struct{}{}
	go func() {
		t := time.NewTicker(100 * time.Millisecond)
		for {
			select {
			case <-t.C:
				n.Tick()
			case rd := <-n.Ready():
				for _, e := range rd.Entries {
					b, _ := proto.Marshal(e)
					logf.Write(b)
				}
				if len(rd.Entries) > 0 { logf.Sync() }
				if rd.HardState != nil && !raft.IsEmptyHardState(rd.HardState) { st.SetHardState(rd.HardState) }
				st.Append(rd.Entries)
				if len(rd.CommittedEntries) > 0 {
					tx, _ := db.Begin()
					var last uint64
					for _, e := range rd.CommittedEntries {
						last = e.GetIndex()
						if e.GetType() != pb.EntryNormal || len(e.GetData()) < 8 { continue }
						id := binary.BigEndian.Uint64(e.GetData())
						tx.Exec(`INSERT OR REPLACE INTO d(id, body) VALUES(?, ?)`, id, e.GetData())
						mu.Lock(); if c := waiters[id]; c != nil { close(c); delete(waiters, id) }; mu.Unlock()
					}
					tx.Exec(`INSERT OR REPLACE INTO meta VALUES('applied', ?)`, last)
					if err := tx.Commit(); err != nil { panic(err) }
				}
				n.Advance()
			}
		}
	}()
	time.Sleep(2 * time.Second)
	const total, workers = 20000, 64
	lat := make([]time.Duration, total)
	start := time.Now()
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func(w int) {
			defer wg.Done()
			for i := w; i < total; i += workers {
				buf := make([]byte, 1024)
				binary.BigEndian.PutUint64(buf, uint64(i+1))
				c := make(chan struct{})
				mu.Lock(); waiters[uint64(i+1)] = c; mu.Unlock()
				t0 := time.Now()
				if err := n.Propose(context.Background(), buf); err != nil { panic(err) }
				<-c
				lat[i] = time.Since(t0)
			}
		}(w)
	}
	wg.Wait()
	el := time.Since(start)
	sort.Slice(lat, func(a, b int) bool { return lat[a] < lat[b] })
	fmt.Printf("entries=%d secs=%.2f rate=%.0f/s p50=%v p99=%v\n", total, el.Seconds(), float64(total)/el.Seconds(), lat[total/2], lat[total*99/100])
}

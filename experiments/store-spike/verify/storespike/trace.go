package main

// Independent investigation: per-entry timing decomposition (leader side).
// Every timestamp is UnixNano on the leader's clock.

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"os"
	"runtime/metrics"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const ringN = 1 << 21

type idxTimes struct {
	ready, saved, sent, commit, pushed int64 // raft loop: Ready received, after Save (fsync), after Send, Ready that carried it as committed
	readyBatch, commitBatch int32   // entries in that Ready
}

var ring [ringN]idxTimes // written by the raft loop before the entries reach the apply loop through applyc

type propTimes struct{ mk, enc, prop int64 } // job dequeued and entry built, JSON encoded, Propose returned

var propMap sync.Map // reqID -> *propTimes (leader only)

// trace output: one line per applied decision on the leader
type tracer struct {
	mu sync.Mutex
	w  *bufio.Writer
	f  *os.File
}

var tr *tracer

func openTracer(path string) {
	f, err := os.Create(path)
	if err != nil {
		panic(err)
	}
	tr = &tracer{f: f, w: bufio.NewWriterSize(f, 1<<20)}
	fmt.Fprintln(tr.w, "idx,t0,mk,enc,prop,ready,saved,sent,commit,pushed,deq,decoded,execd,committed,ckpt_done,done,batch,ready_batch,commit_batch,ckpt_ran,wal_frames")
}

func (t *tracer) flush() {
	if t == nil {
		return
	}
	t.mu.Lock()
	t.w.Flush()
	t.f.Sync()
	t.mu.Unlock()
}

// walFrames reads mxFrame and nBackfill from the wal-index (-shm) header (native little-endian on amd64/arm64).
func walFrames(shm *os.File) (mx, backfill uint32) {
	if shm == nil {
		return 0, 0
	}
	var b [104]byte
	if _, err := shm.ReadAt(b[:], 0); err != nil {
		return 0, 0
	}
	return binary.LittleEndian.Uint32(b[16:]), binary.LittleEndian.Uint32(b[96:])
}

// gc stats
var gcPauseSamples = []metrics.Sample{{Name: "/gc/cycles/total:gc-cycles"}, {Name: "/sched/pauses/total/gc:seconds"}}

func gcSnapshot() map[string]any {
	metrics.Read(gcPauseSamples)
	out := map[string]any{"gc_cycles": gcPauseSamples[0].Value.Uint64()}
	h := gcPauseSamples[1].Value.Float64Histogram()
	var n uint64
	var maxEdge float64
	var over1ms, over10ms uint64
	for i, c := range h.Counts {
		if c == 0 {
			continue
		}
		n += c
		if h.Buckets[i+1] > maxEdge {
			maxEdge = h.Buckets[i+1]
		}
		if h.Buckets[i] >= 0.001 {
			over1ms += c
		}
		if h.Buckets[i] >= 0.01 {
			over10ms += c
		}
	}
	out["gc_pauses"] = n
	out["gc_pause_max_s_upper"] = maxEdge
	out["gc_pauses_over_1ms"] = over1ms
	out["gc_pauses_over_10ms"] = over10ms
	return out
}

func procRchar() int64 {
	b, _ := os.ReadFile("/proc/self/io")
	for _, l := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(l, "rchar:") {
			var v int64
			fmt.Sscanf(strings.TrimSpace(strings.TrimPrefix(l, "rchar:")), "%d", &v)
			return v
		}
	}
	return 0
}

var simFsync time.Duration // -fsyncsim: replace the raft log fsync by a sleep of this length
var applyFirst bool // -applyfirst: committed entries go to the apply loop before this Ready's fsync (as etcd does)
var sendFirst bool          // -sendfirst: leader sends MsgApp before its own fsync (as etcd does)
var nowNano = func() int64 { return time.Now().UnixNano() }
var traceOn atomic.Bool

func resultsDir() string {
	if d := os.Getenv("STORE_RESULTS"); d != "" {
		return d
	}
	return "/data/results"
}

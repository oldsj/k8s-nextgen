package main

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"io"
	"log"
	"net"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"go.etcd.io/raft/v3"
	pb "go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
)

// SegLog is the raft log on disk: records [len u32][crc32 u32][type u8][proto].
type SegLog struct {
	mu    sync.Mutex
	dir   string
	f     *os.File
	no    int
	size  int64
	segs  []segInfo // closed segments
	cur   segInfo
	total atomic.Int64
	buf   []byte
}

type segInfo struct {
	no     int
	maxIdx uint64
	size   int64
}

const segMax = 64 << 20

func OpenSegLog(dir string) *SegLog {
	os.MkdirAll(dir, 0o755)
	l := &SegLog{dir: dir}
	l.open()
	return l
}

func (l *SegLog) open() {
	f, err := os.OpenFile(filepath.Join(l.dir, fmt.Sprintf("%08d.log", l.no)), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		log.Fatal(err)
	}
	l.f = f
	l.size = 0
	l.cur = segInfo{no: l.no}
}

func (l *SegLog) rec(typ byte, b []byte) {
	var h [9]byte
	binary.BigEndian.PutUint32(h[0:], uint32(len(b)+1))
	c := crc32.NewIEEE()
	c.Write([]byte{typ})
	c.Write(b)
	binary.BigEndian.PutUint32(h[4:], c.Sum32())
	h[8] = typ
	l.buf = append(l.buf, h[:]...)
	l.buf = append(l.buf, b...)
}

// Save appends entries and hard state, fsyncs once if sync. Returns fsync time.
func (l *SegLog) Save(hs *pb.HardState, ents []*pb.Entry, sync bool) time.Duration {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.buf = l.buf[:0]
	for _, e := range ents {
		b, _ := proto.Marshal(e)
		l.rec(1, b)
		if e.GetIndex() > l.cur.maxIdx {
			l.cur.maxIdx = e.GetIndex()
		}
	}
	if hs != nil && !raft.IsEmptyHardState(hs) {
		b, _ := proto.Marshal(hs)
		l.rec(2, b)
	}
	if len(l.buf) == 0 {
		return 0
	}
	if _, err := l.f.Write(l.buf); err != nil {
		log.Fatal(err)
	}
	l.size += int64(len(l.buf))
	l.cur.size = l.size
	l.total.Add(int64(len(l.buf)))
	var d time.Duration
	if sync {
		t := time.Now()
		if simFsync > 0 {
			time.Sleep(simFsync)
		} else if err := raftSync(l.f); err != nil {
			log.Fatal(err)
		}
		d = time.Since(t)
	}
	if cap(l.buf) > 4<<20 {
		l.buf = nil
	}
	if l.size >= segMax {
		l.f.Close()
		l.segs = append(l.segs, l.cur)
		l.no++
		l.open()
	}
	return d
}

// Purge deletes closed segments whose entries are all below idx.
func (l *SegLog) Purge(idx uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	keep := l.segs[:0]
	for _, s := range l.segs {
		if s.maxIdx < idx {
			os.Remove(filepath.Join(l.dir, fmt.Sprintf("%08d.log", s.no)))
			l.total.Add(-s.size)
		} else {
			keep = append(keep, s)
		}
	}
	l.segs = keep
}

// Transport: one TCP connection per peer and direction.
type Transport struct {
	self    uint64
	n       raft.Node
	peers   map[uint64]*peer
	dropped atomic.Int64
	bigMsgs atomic.Int64
}

type peer struct {
	id   uint64
	addr string
	ch   chan *pb.Message
}

func NewTransport(self uint64, addrs map[uint64]string, listen string) *Transport {
	t := &Transport{self: self, peers: map[uint64]*peer{}}
	for id, a := range addrs {
		if id == self {
			continue
		}
		t.peers[id] = &peer{id: id, addr: a, ch: make(chan *pb.Message, 4096)}
	}
	ln, err := net.Listen("tcp", listen)
	if err != nil {
		log.Fatal(err)
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				log.Fatal(err)
			}
			go t.serve(c)
		}
	}()
	return t
}

func (t *Transport) Start(n raft.Node) {
	t.n = n
	for _, p := range t.peers {
		go t.writer(p)
	}
}

func (t *Transport) Send(msgs []*pb.Message) {
	for _, m := range msgs {
		p := t.peers[m.GetTo()]
		if p == nil {
			continue
		}
		select {
		case p.ch <- m:
		default:
			t.dropped.Add(1)
			t.n.ReportUnreachable(p.id)
		}
	}
}

func (t *Transport) writer(p *peer) {
	var hdr [4]byte
	for {
		c, err := net.DialTimeout("tcp", p.addr, time.Second)
		if err != nil {
			time.Sleep(200 * time.Millisecond)
			// drain to avoid stale backlog
			for len(p.ch) > 0 {
				<-p.ch
			}
			continue
		}
		if tc, ok := c.(*net.TCPConn); ok {
			tc.SetNoDelay(true)
		}
		w := bufio.NewWriterSize(c, 1<<20)
		for m := range p.ch {
			b, _ := proto.Marshal(m)
			if len(b) > 1<<20 {
				t.bigMsgs.Add(1)
			}
			binary.BigEndian.PutUint32(hdr[:], uint32(len(b)))
			_, err = w.Write(hdr[:])
			if err == nil {
				_, err = w.Write(b)
			}
			if err == nil && len(p.ch) == 0 {
				err = w.Flush()
			}
			if err != nil {
				if m.GetType() == pb.MessageType_MsgSnap {
					t.n.ReportSnapshot(p.id, raft.SnapshotFailure)
				}
				t.n.ReportUnreachable(p.id)
				break
			}
		}
		c.Close()
	}
}

func (t *Transport) serve(c net.Conn) {
	defer c.Close()
	r := bufio.NewReaderSize(c, 1<<20)
	var hdr [4]byte
	for {
		if _, err := io.ReadFull(r, hdr[:]); err != nil {
			return
		}
		b := make([]byte, binary.BigEndian.Uint32(hdr[:]))
		if _, err := io.ReadFull(r, b); err != nil {
			return
		}
		m := &pb.Message{}
		if err := proto.Unmarshal(b, m); err != nil {
			log.Printf("bad message: %v", err)
			return
		}
		if t.n != nil {
			t.n.Step(contextBG, m)
		}
	}
}

// RemoveAll deletes this run's segment files (throwaway runs keep disk use bounded).
func (l *SegLog) RemoveAll() {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, s := range l.segs {
		os.Remove(filepath.Join(l.dir, fmt.Sprintf("%08d.log", s.no)))
	}
	l.segs = nil
	os.Remove(filepath.Join(l.dir, fmt.Sprintf("%08d.log", l.no)))
	os.Remove(l.dir)
}

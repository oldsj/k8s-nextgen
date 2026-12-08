package main

// faultfs: a FUSE passthrough over a memory-backed base directory that
// delays syncs, shares one byte queue among all files, stalls, and keeps
// what a sync made durable so a cut can roll the files back to it.
// See ../../PLAN.md, "The emulator".

import (
	"bufio"
	"context"
	"flag"
	"fmt"
	"math"
	"math/rand"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/hanwen/go-fuse/v2/fs"
	"github.com/hanwen/go-fuse/v2/fuse"
)

const pageSize = 4096

// ---------- the sync-latency distribution ----------

type dist struct{ q, ms []float64 }

func loadDist(path string) (*dist, error) {
	d := &dist{}
	if path == "none" {
		return nil, nil
	}
	if strings.HasPrefix(path, "const:") {
		v, err := strconv.ParseFloat(strings.TrimPrefix(path, "const:"), 64)
		if err != nil {
			return nil, err
		}
		return &dist{q: []float64{0, 1}, ms: []float64{v, v}}, nil
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || line[0] == '#' {
			continue
		}
		f := strings.Fields(line)
		if len(f) < 2 {
			continue
		}
		q, err1 := strconv.ParseFloat(f[0], 64)
		ms, err2 := strconv.ParseFloat(f[1], 64)
		if err1 != nil || err2 != nil {
			continue // header
		}
		d.q = append(d.q, q)
		d.ms = append(d.ms, ms)
	}
	if len(d.q) < 2 || d.q[0] != 0 || d.q[len(d.q)-1] != 1 {
		return nil, fmt.Errorf("%s: need quantiles from 0 to 1", path)
	}
	return d, nil
}

// at returns the latency in ms at quantile u, log-linear between points.
func (d *dist) at(u float64) float64 {
	i := sort.SearchFloat64s(d.q, u)
	if i == 0 {
		return d.ms[0]
	}
	if i >= len(d.q) {
		return d.ms[len(d.ms)-1]
	}
	q0, q1, a, b := d.q[i-1], d.q[i], d.ms[i-1], d.ms[i]
	t := (u - q0) / (q1 - q0)
	return math.Exp(math.Log(a) + t*(math.Log(b)-math.Log(a)))
}

// phaseFactor: 1 at or below p50, rising log-linearly in log(1-q) to m at
// p99, m above.
func phaseFactor(u, m float64) float64 {
	if m == 1 || u <= 0.5 {
		return 1
	}
	t := (math.Log(0.5) - math.Log(1-u)) / (math.Log(0.5) - math.Log(0.01))
	t = math.Min(1, math.Max(0, t))
	return math.Exp(t * math.Log(m))
}

var phases = map[string]float64{"base": 1, "trim": 3.1, "dumps": 4.9, "qd32": 10.9, "starved": 6.3}

// ---------- durability records ----------

// rec is what a cut must restore for one file: the size at the last sync
// and the pre-image of every page written since.
type rec struct {
	size  int64
	pages map[int64][]byte
}

type inode struct {
	mu       sync.Mutex
	fd       int // O_RDWR on the base file, kept while records exist
	path     string
	cur      *rec
	inflight map[uint64]*rec // records handed to syncs still running
	drainAt  time.Time
	pend     []pendW
}

type pendW struct {
	at time.Time
	n  int64
}

type dentry struct {
	exists, isDir bool
	stash         string
}

type FFS struct {
	base, mnt, stash string
	opMu             sync.RWMutex
	refuse, frozen   atomic.Bool
	strict           bool

	imu    sync.Mutex
	inodes map[uint64]*inode
	syncID atomic.Uint64

	dmu  sync.Mutex
	dirs map[string]map[string]dentry // strict mode: names changed since the dir's last sync

	// device
	devMu    sync.Mutex
	free     time.Time
	bw       float64 // bytes per second
	syncFst  bool
	stallEnd time.Time
	stallAll bool
	armed    *armedStall

	cfgMu   sync.Mutex
	d       *dist
	scale   float64
	mult    float64
	phase   string
	floorMs float64
	// byteFloorMs is FUSE's own cost of carrying 1 MiB of writes, in ms,
	// credited against the byte queue.
	byteFloorMs float64
	slow        []float64 // one-shot sync lengths in ms
	rnd         *rand.Rand

	neighbour atomic.Int64 // bytes per second

	logMu sync.Mutex
	logw  *bufio.Writer
	t0    time.Time

	nSyncs, nWrites, wBytes atomic.Int64
}

type armedStall struct {
	secs float64
	glob string
	all  bool
}

func (f *FFS) logf(format string, a ...any) {
	f.logMu.Lock()
	fmt.Fprintf(f.logw, format, a...)
	f.logMu.Unlock()
}

func (f *FFS) rel(p string) string {
	r, err := filepath.Rel(f.base, p)
	if err != nil {
		return p
	}
	return r
}

// getInode returns the record holder for the base file open at fd. The
// holder's own descriptor is opened by ensureFd, under its lock.
func (f *FFS) getInode(fd int, path string) (*inode, error) {
	var st syscall.Stat_t
	if err := syscall.Fstat(fd, &st); err != nil {
		return nil, err
	}
	f.imu.Lock()
	defer f.imu.Unlock()
	in := f.inodes[st.Ino]
	if in == nil {
		in = &inode{fd: -1, inflight: map[uint64]*rec{}}
		f.inodes[st.Ino] = in
	}
	if path != "" {
		in.path = path
	}
	return in, nil
}

// ensureFd opens the holder's O_RDWR descriptor from src. Caller holds in.mu.
func (in *inode) ensureFd(src int) error {
	if in.fd >= 0 {
		return nil
	}
	nfd, err := syscall.Open(fmt.Sprintf("/proc/self/fd/%d", src), syscall.O_RDWR, 0)
	if err != nil {
		return err
	}
	in.fd = nfd
	return nil
}

// release closes the descriptor once nothing is left to restore, so a
// deleted file's memory is freed. Caller holds in.mu.
func (in *inode) release() {
	if in.cur == nil && len(in.inflight) == 0 && in.fd >= 0 {
		syscall.Close(in.fd)
		in.fd = -1
	}
}

func fsize(fd int) int64 {
	var st syscall.Stat_t
	if syscall.Fstat(fd, &st) != nil {
		return 0
	}
	return st.Size
}

// capture saves the pre-image of every page in [off, off+n) not yet saved
// since the last sync. Caller holds in.mu.
func (in *inode) capture(off, n int64) {
	if in.cur == nil {
		in.cur = &rec{size: fsize(in.fd), pages: map[int64][]byte{}}
	}
	if n <= 0 {
		return
	}
	for p := off / pageSize; p <= (off+n-1)/pageSize; p++ {
		if _, ok := in.cur.pages[p]; ok {
			continue
		}
		buf := make([]byte, pageSize)
		k, _ := syscall.Pread(in.fd, buf, p*pageSize)
		if k < 0 {
			k = 0
		}
		in.cur.pages[p] = buf[:k]
	}
}

// ---------- the device ----------

func (f *FFS) enqueue(in *inode, n int64) {
	f.devMu.Lock()
	now := time.Now()
	if f.free.Before(now) {
		f.free = now
	}
	if f.bw > 0 {
		// Less the time FUSE itself took to carry the bytes (calibration G4):
		// that time has already passed by the time the write arrives here.
		sec := float64(n)/f.bw - float64(n)/(1<<20)*f.byteFloorMs/1000
		if sec > 0 {
			f.free = f.free.Add(time.Duration(sec * 1e9))
		}
	}
	at := f.free
	f.devMu.Unlock()
	if in != nil {
		in.mu.Lock()
		in.drainAt = at
		if f.syncFst {
			in.pend = append(in.pend, pendW{at, n})
			if len(in.pend) > 4096 {
				in.pend = in.pend[len(in.pend)-4096:]
			}
		}
		in.mu.Unlock()
	}
}

func (f *FFS) neighbourLoop() {
	t := time.NewTicker(10 * time.Millisecond)
	for range t.C {
		if b := f.neighbour.Load(); b > 0 {
			f.enqueue(nil, b/100)
		}
	}
}

// waitStallAll holds writes and directory operations during an ops=all stall.
func (f *FFS) waitStallAll() {
	f.devMu.Lock()
	end, all := f.stallEnd, f.stallAll
	f.devMu.Unlock()
	if all {
		if d := time.Until(end); d > 0 {
			time.Sleep(d)
		}
	}
}

func (f *FFS) startStall(secs float64, all bool, why string) {
	f.devMu.Lock()
	now := time.Now()
	d := time.Duration(secs * float64(time.Second))
	f.stallEnd = now.Add(d)
	f.stallAll = all
	if f.free.Before(now) {
		f.free = now
	}
	f.free = f.free.Add(d)
	f.devMu.Unlock()
	f.logf("%.3f\tSTALL\t%s\t%.3f\tall=%v\n", sinceMs(f.t0), why, secs, all)
}

// preciseSleep sleeps for d to within a few microseconds. Go's timers on
// Linux can overshoot a short sleep by up to a millisecond (calibration G3
// showed the median 0.8 ms high), so it sleeps to 1.5 ms short of the end
// and spins the rest.
func preciseSleep(d time.Duration) {
	end := time.Now().Add(d)
	if d > 2*time.Millisecond {
		time.Sleep(d - 1500*time.Microsecond)
	}
	for time.Now().Before(end) {
		runtime.Gosched()
	}
}

func sinceMs(t0 time.Time) float64 { return float64(time.Since(t0).Microseconds()) / 1000 }

// sample draws one sync's own delay in ms, less the FUSE floor.
func (f *FFS) sample() (drawn float64) {
	f.cfgMu.Lock()
	defer f.cfgMu.Unlock()
	if len(f.slow) > 0 {
		v := f.slow[0]
		f.slow = f.slow[1:]
		return v
	}
	if f.d == nil {
		return 0
	}
	u := f.rnd.Float64()
	return f.d.at(u) * f.scale * phaseFactor(u, f.mult)
}

// syncDelay runs a sync's wait: its file's bytes, then its own delay, then
// any stall. It returns the bytes waited for and the drawn delay.
func (f *FFS) syncDelay(in *inode, name string) (waitB int64, queueMs, drawn float64) {
	// An armed stall begins at the next sync of a matching file.
	f.devMu.Lock()
	if a := f.armed; a != nil {
		if ok, _ := filepath.Match(a.glob, filepath.Base(name)); ok {
			f.armed = nil
			f.devMu.Unlock()
			f.startStall(a.secs, a.all, "on "+name)
			f.devMu.Lock()
		}
	}
	bw := f.bw
	f.devMu.Unlock()
	start := time.Now()
	if in != nil {
		in.mu.Lock()
		target := in.drainAt
		if f.syncFst {
			var pending float64
			now := time.Now()
			for _, p := range in.pend {
				if p.at.After(now) {
					pending += math.Min(float64(p.n), p.at.Sub(now).Seconds()*bw)
				}
			}
			in.pend = in.pend[:0]
			if bw > 0 {
				target = now.Add(time.Duration(pending / bw * 1e9))
			}
		}
		in.mu.Unlock()
		if d := time.Until(target); d > 0 {
			waitB = int64(d.Seconds() * bw)
			preciseSleep(d)
		}
	}
	queueMs = float64(time.Since(start).Microseconds()) / 1000
	drawn = f.sample()
	f.cfgMu.Lock()
	floor := f.floorMs
	f.cfgMu.Unlock()
	if d := drawn - floor; d > 0 {
		preciseSleep(time.Duration(d * float64(time.Millisecond)))
	}
	f.devMu.Lock()
	end := f.stallEnd
	f.devMu.Unlock()
	if d := time.Until(end); d > 0 {
		time.Sleep(d)
	}
	return
}

// ---------- nodes and handles ----------

type node struct {
	fs.LoopbackNode
	ffs *FFS
}

func (n *node) bpath() string { return filepath.Join(n.RootData.Path, n.Path(n.Root())) }

func (n *node) gate() syscall.Errno {
	if n.ffs.refuse.Load() {
		return syscall.EIO
	}
	return 0
}

type handle struct {
	lf   *fs.LoopbackFile
	fd   int
	path string
}

func (h *handle) Read(ctx context.Context, b []byte, off int64) (fuse.ReadResult, syscall.Errno) {
	return h.lf.Read(ctx, b, off)
}
func (h *handle) Release(ctx context.Context) syscall.Errno { return h.lf.Release(ctx) }
func (h *handle) Flush(ctx context.Context) syscall.Errno   { return h.lf.Flush(ctx) }
func (h *handle) Getattr(ctx context.Context, out *fuse.AttrOut) syscall.Errno {
	return h.lf.Getattr(ctx, out)
}
func (h *handle) Lseek(ctx context.Context, off uint64, whence uint32) (uint64, syscall.Errno) {
	return h.lf.Lseek(ctx, off, whence)
}

func (n *node) wrap(fh fs.FileHandle) fs.FileHandle {
	lf, ok := fh.(*fs.LoopbackFile)
	if !ok {
		return fh
	}
	fd, _ := lf.PassthroughFd() // only reads the descriptor; passthrough stays off
	return &handle{lf: lf, fd: fd, path: n.bpath()}
}

func (n *node) Open(ctx context.Context, flags uint32) (fs.FileHandle, uint32, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, 0, e
	}
	if flags&syscall.O_TRUNC != 0 {
		n.ffs.waitStallAll()
		n.ffs.opMu.RLock()
		if fd, err := syscall.Open(n.bpath(), syscall.O_RDONLY, 0); err == nil {
			if in, err := n.ffs.getInode(fd, n.bpath()); err == nil {
				in.mu.Lock()
				in.ensureFd(fd)
				in.capture(0, fsize(in.fd))
				in.mu.Unlock()
			}
			syscall.Close(fd)
		}
		n.ffs.opMu.RUnlock()
	}
	fh, fl, e := n.LoopbackNode.Open(ctx, flags)
	if e != 0 {
		return nil, 0, e
	}
	return n.wrap(fh), fl, 0
}

func (n *node) Create(ctx context.Context, name string, flags, mode uint32, out *fuse.EntryOut) (*fs.Inode, fs.FileHandle, uint32, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, nil, 0, e
	}
	n.ffs.waitStallAll()
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	p := filepath.Join(n.bpath(), name)
	n.ffs.recordName(n.bpath(), name)
	if flags&syscall.O_TRUNC != 0 {
		if fd, err := syscall.Open(p, syscall.O_RDONLY, 0); err == nil {
			if in, err := n.ffs.getInode(fd, p); err == nil {
				in.mu.Lock()
				in.ensureFd(fd)
				in.capture(0, fsize(in.fd))
				in.mu.Unlock()
			}
			syscall.Close(fd)
		}
	}
	ino, fh, fl, e := n.LoopbackNode.Create(ctx, name, flags, mode, out)
	if e != 0 {
		return nil, nil, 0, e
	}
	h := n.wrap(fh)
	if hh, ok := h.(*handle); ok {
		hh.path = p
		// A new file is durable as empty (eager) once created.
		if in, err := n.ffs.getInode(hh.fd, p); err == nil {
			in.mu.Lock()
			in.ensureFd(hh.fd)
			in.capture(0, 0)
			in.mu.Unlock()
		}
	}
	return ino, h, fl, 0
}

func (n *node) write(f fs.FileHandle, data []byte, off int64) (uint32, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return 0, e
	}
	h, ok := f.(*handle)
	if !ok {
		return 0, syscall.EBADF
	}
	ffs := n.ffs
	ffs.waitStallAll()
	ffs.opMu.RLock()
	if ffs.refuse.Load() {
		ffs.opMu.RUnlock()
		return 0, syscall.EIO
	}
	in, err := ffs.getInode(h.fd, "")
	if err != nil {
		ffs.opMu.RUnlock()
		return 0, fs.ToErrno(err)
	}
	in.mu.Lock()
	if in.path == "" {
		in.path = h.path
	}
	if err := in.ensureFd(h.fd); err != nil {
		in.mu.Unlock()
		ffs.opMu.RUnlock()
		return 0, fs.ToErrno(err)
	}
	in.capture(off, int64(len(data)))
	k, err := syscall.Pwrite(h.fd, data, off)
	in.mu.Unlock()
	ffs.opMu.RUnlock()
	if err != nil {
		return uint32(max(k, 0)), fs.ToErrno(err)
	}
	ffs.nWrites.Add(1)
	ffs.wBytes.Add(int64(k))
	ffs.enqueue(in, int64(k))
	return uint32(k), 0
}

func (n *node) Write(ctx context.Context, f fs.FileHandle, data []byte, off int64) (uint32, syscall.Errno) {
	return n.write(f, data, off)
}

func (n *node) Writev(ctx context.Context, f fs.FileHandle, data [][]byte, off int64) (uint32, syscall.Errno) {
	var all []byte
	for _, d := range data {
		all = append(all, d...)
	}
	return n.write(f, all, off)
}

func (n *node) CopyFileRange(ctx context.Context, fhIn fs.FileHandle, offIn uint64, out *fs.Inode, fhOut fs.FileHandle, offOut uint64, l uint64, flags uint64) (uint32, syscall.Errno) {
	return 0, syscall.ENOSYS // the kernel falls back to reads and writes, which are seen
}

func (n *node) Allocate(ctx context.Context, f fs.FileHandle, off, size uint64, mode uint32) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	h, ok := f.(*handle)
	if !ok {
		return syscall.EBADF
	}
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	if in, err := n.ffs.getInode(h.fd, h.path); err == nil {
		in.mu.Lock()
		in.ensureFd(h.fd)
		sz := fsize(in.fd)
		end := min(int64(off+size), sz)
		in.capture(int64(off), end-int64(off))
		in.mu.Unlock()
	}
	return h.lf.Allocate(ctx, off, size, mode)
}

func (n *node) Setattr(ctx context.Context, f fs.FileHandle, sin *fuse.SetAttrIn, out *fuse.AttrOut) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	var inner fs.FileHandle
	if h, ok := f.(*handle); ok {
		inner = h.lf
	}
	if sz, ok := sin.GetSize(); ok {
		n.ffs.waitStallAll()
		n.ffs.opMu.RLock()
		defer n.ffs.opMu.RUnlock()
		fd, err := syscall.Open(n.bpath(), syscall.O_RDONLY, 0)
		if err == nil {
			if in, err := n.ffs.getInode(fd, n.bpath()); err == nil {
				in.mu.Lock()
				in.ensureFd(fd)
				cur := fsize(in.fd)
				if int64(sz) < cur {
					in.capture(int64(sz), cur-int64(sz))
				} else {
					in.capture(0, 0)
				}
				in.mu.Unlock()
			}
			syscall.Close(fd)
		}
	}
	return n.LoopbackNode.Setattr(ctx, inner, sin, out)
}

func (n *node) Getattr(ctx context.Context, f fs.FileHandle, out *fuse.AttrOut) syscall.Errno {
	if h, ok := f.(*handle); ok {
		return h.lf.Getattr(ctx, out)
	}
	return n.LoopbackNode.Getattr(ctx, nil, out)
}

// Fsync serves both FSYNC and FSYNCDIR.
func (n *node) Fsync(ctx context.Context, f fs.FileHandle, flags uint32) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	ffs := n.ffs
	start := time.Now()
	p := n.bpath()
	isDir := n.StableAttr().Mode&syscall.S_IFMT == syscall.S_IFDIR
	var in *inode
	var id uint64
	if !isDir {
		h, ok := f.(*handle)
		var fd int
		if ok {
			fd = h.fd
		} else {
			var err error
			if fd, err = syscall.Open(p, syscall.O_RDONLY, 0); err != nil {
				return fs.ToErrno(err)
			}
			defer syscall.Close(fd)
		}
		var err error
		if in, err = ffs.getInode(fd, p); err != nil {
			return fs.ToErrno(err)
		}
		// What this sync covers is fixed at its start: later writes stay
		// unsynced. The record is handed to the sync and dropped once it
		// returns.
		if !ffs.frozen.Load() {
			in.mu.Lock()
			if in.cur != nil {
				id = ffs.syncID.Add(1)
				in.inflight[id] = in.cur
				in.cur = nil
			}
			in.mu.Unlock()
		}
	}
	waitB, queueMs, drawn := ffs.syncDelay(in, p)
	ffs.opMu.RLock()
	defer ffs.opMu.RUnlock()
	if ffs.refuse.Load() {
		return syscall.EIO
	}
	if isDir {
		if !ffs.frozen.Load() {
			ffs.dirSynced(p)
		}
	} else if id != 0 {
		in.mu.Lock()
		delete(in.inflight, id)
		in.release()
		in.mu.Unlock()
	}
	ffs.nSyncs.Add(1)
	kind := "fsync"
	if isDir {
		kind = "dir"
	} else if flags&1 != 0 {
		kind = "fdatasync"
	}
	ffs.logf("%.3f\t%s\t%s\t%d\t%.3f\t%.3f\t%.3f\n", float64(start.Sub(ffs.t0).Microseconds())/1000, kind, ffs.rel(p), waitB, queueMs, drawn, float64(time.Since(start).Microseconds())/1000)
	return 0
}

func (n *node) Mkdir(ctx context.Context, name string, mode uint32, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, e
	}
	n.ffs.waitStallAll()
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Mkdir(ctx, name, mode, out)
}

func (n *node) Mknod(ctx context.Context, name string, mode, rdev uint32, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, e
	}
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Mknod(ctx, name, mode, rdev, out)
}

func (n *node) Link(ctx context.Context, target fs.InodeEmbedder, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, e
	}
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Link(ctx, target, name, out)
}

func (n *node) Symlink(ctx context.Context, target, name string, out *fuse.EntryOut) (*fs.Inode, syscall.Errno) {
	if e := n.gate(); e != 0 {
		return nil, e
	}
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Symlink(ctx, target, name, out)
}

func (n *node) Unlink(ctx context.Context, name string) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	n.ffs.waitStallAll()
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Unlink(ctx, name)
}

func (n *node) Rmdir(ctx context.Context, name string) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	return n.LoopbackNode.Rmdir(ctx, name)
}

func (n *node) Rename(ctx context.Context, name string, newParent fs.InodeEmbedder, newName string, flags uint32) syscall.Errno {
	if e := n.gate(); e != 0 {
		return e
	}
	n.ffs.waitStallAll()
	n.ffs.opMu.RLock()
	defer n.ffs.opMu.RUnlock()
	n.ffs.recordName(n.bpath(), name)
	if np, ok := newParent.(*node); ok {
		n.ffs.recordName(np.bpath(), newName)
	}
	return n.LoopbackNode.Rename(ctx, name, newParent, newName, flags)
}

// ---------- strict directory operations ----------

// recordName keeps, in strict mode, what name in dir was at the dir's
// last sync. A file about to lose its name is kept aside by a hard link.
func (f *FFS) recordName(dir, name string) {
	if !f.strict {
		return
	}
	f.dmu.Lock()
	defer f.dmu.Unlock()
	m := f.dirs[dir]
	if m == nil {
		m = map[string]dentry{}
		f.dirs[dir] = m
	}
	if _, ok := m[name]; ok {
		return
	}
	p := filepath.Join(dir, name)
	var st syscall.Stat_t
	if err := syscall.Lstat(p, &st); err != nil {
		m[name] = dentry{}
		return
	}
	if st.Mode&syscall.S_IFMT == syscall.S_IFDIR {
		m[name] = dentry{exists: true, isDir: true}
		return
	}
	s := filepath.Join(f.stash, fmt.Sprintf("%d-%d", st.Ino, time.Now().UnixNano()))
	if err := os.Link(p, s); err != nil {
		fmt.Fprintf(os.Stderr, "faultfs: stash %s: %v\n", p, err)
	}
	m[name] = dentry{exists: true, stash: s}
}

func (f *FFS) dirSynced(dir string) {
	if !f.strict {
		return
	}
	f.dmu.Lock()
	defer f.dmu.Unlock()
	for _, e := range f.dirs[dir] {
		if e.stash != "" {
			os.Remove(e.stash)
		}
	}
	delete(f.dirs, dir)
}

// ---------- cut ----------

type cutReport struct {
	Mode                        string
	Seed                        int64
	Files, PagesBack, PagesKept int
	Truncated                   int
	Names                       int
}

// cut rolls every file (and in strict mode every name) back to its last
// synced state. torn: each unsynced page independently survives or not,
// and so does the size.
func (f *FFS) cut(mode string, seed int64) cutReport {
	f.refuse.Store(true)
	f.opMu.Lock()
	defer f.opMu.Unlock()
	r := rand.New(rand.NewSource(seed))
	rep := cutReport{Mode: mode, Seed: seed}
	random := mode == "torn" || mode == "unordered"

	if f.strict {
		f.dmu.Lock()
		dirs := make([]string, 0, len(f.dirs))
		for d := range f.dirs {
			dirs = append(dirs, d)
		}
		sort.Strings(dirs)
		for _, d := range dirs {
			for name, e := range f.dirs[d] {
				p := filepath.Join(d, name)
				if e.isDir {
					os.MkdirAll(p, 0o755)
					continue
				}
				os.RemoveAll(p)
				if e.exists && e.stash != "" {
					if err := os.Link(e.stash, p); err != nil {
						fmt.Fprintf(os.Stderr, "faultfs: restore %s: %v\n", p, err)
					}
				}
				rep.Names++
			}
		}
		f.dmu.Unlock()
	}

	f.imu.Lock()
	for _, in := range f.inodes {
		in.mu.Lock()
		// The effective record: the oldest pre-image of each page and the
		// oldest synced size, across syncs still running and the current one.
		var recs []*rec
		ids := make([]uint64, 0, len(in.inflight))
		for id := range in.inflight {
			ids = append(ids, id)
		}
		sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
		for _, id := range ids {
			recs = append(recs, in.inflight[id])
		}
		if in.cur != nil {
			recs = append(recs, in.cur)
		}
		if len(recs) == 0 || in.fd < 0 {
			in.mu.Unlock()
			continue
		}
		eff := &rec{size: recs[0].size, pages: map[int64][]byte{}}
		for _, rc := range recs {
			for p, b := range rc.pages {
				if _, ok := eff.pages[p]; !ok {
					eff.pages[p] = b
				}
			}
		}
		rep.Files++
		size := eff.size
		if random && r.Intn(2) == 0 {
			size = fsize(in.fd)
		}
		pages := make([]int64, 0, len(eff.pages))
		for p := range eff.pages {
			pages = append(pages, p)
		}
		sort.Slice(pages, func(i, j int) bool { return pages[i] < pages[j] })
		for _, p := range pages {
			if random && r.Intn(2) == 0 {
				rep.PagesKept++
				continue
			}
			b := eff.pages[p]
			full := make([]byte, pageSize)
			copy(full, b)
			syscall.Pwrite(in.fd, full, p*pageSize)
			rep.PagesBack++
		}
		syscall.Ftruncate(in.fd, size)
		rep.Truncated++
		in.cur, in.inflight = nil, map[uint64]*rec{}
		in.release()
		in.mu.Unlock()
	}
	f.imu.Unlock()
	return rep
}

// ---------- control ----------

func (f *FFS) control(line string, srv *fuse.Server) (string, bool) {
	fl := strings.Fields(line)
	if len(fl) == 0 {
		return "err empty", false
	}
	kv := map[string]string{}
	var pos []string
	for _, a := range fl[1:] {
		if k, v, ok := strings.Cut(a, "="); ok {
			kv[k] = v
		} else {
			pos = append(pos, a)
		}
	}
	num := func(i int) float64 {
		if i >= len(pos) {
			return 0
		}
		v, _ := strconv.ParseFloat(pos[i], 64)
		return v
	}
	switch fl[0] {
	case "stall":
		all := kv["ops"] == "all"
		if g, ok := kv["on"]; ok {
			f.devMu.Lock()
			f.armed = &armedStall{secs: num(0), glob: g, all: all}
			f.devMu.Unlock()
			f.logf("%.3f\tARM\t%s\t%.3f\tall=%v\n", sinceMs(f.t0), g, num(0), all)
			return "ok armed", false
		}
		f.startStall(num(0), all, "now")
		return "ok", false
	case "slow":
		f.cfgMu.Lock()
		f.slow = append(f.slow, num(0))
		f.cfgMu.Unlock()
		f.logf("%.3f\tSLOW\t%.3f\n", sinceMs(f.t0), num(0))
		return "ok", false
	case "phase":
		m, ok := phases[pos[0]]
		if !ok {
			return "err unknown phase", false
		}
		f.cfgMu.Lock()
		f.mult, f.phase = m, pos[0]
		f.cfgMu.Unlock()
		f.logf("%.3f\tPHASE\t%s\t%.2f\n", sinceMs(f.t0), pos[0], m)
		return "ok", false
	case "scale":
		f.cfgMu.Lock()
		f.scale = num(0)
		f.cfgMu.Unlock()
		return "ok", false
	case "floor":
		f.cfgMu.Lock()
		f.floorMs = num(0)
		f.cfgMu.Unlock()
		return "ok", false
	case "dist":
		d, err := loadDist(pos[0])
		if err != nil {
			return "err " + err.Error(), false
		}
		f.cfgMu.Lock()
		f.d = d
		f.cfgMu.Unlock()
		return "ok", false
	case "bw":
		f.devMu.Lock()
		f.bw = num(0) * 1024 * 1024
		f.devMu.Unlock()
		return "ok", false
	case "neighbour":
		f.neighbour.Store(int64(num(0) * 1024 * 1024))
		f.logf("%.3f\tNEIGHBOUR\t%.1f\n", sinceMs(f.t0), num(0))
		return "ok", false
	case "freeze":
		f.frozen.Store(true)
		f.logf("%.3f\tFREEZE\n", sinceMs(f.t0))
		return "ok", false
	case "stats":
		f.imu.Lock()
		dirty := 0
		for _, in := range f.inodes {
			in.mu.Lock()
			if in.cur != nil || len(in.inflight) > 0 {
				dirty++
			}
			in.mu.Unlock()
		}
		f.imu.Unlock()
		return fmt.Sprintf("ok syncs=%d writes=%d bytes=%d dirtyfiles=%d frozen=%v phase=%s", f.nSyncs.Load(), f.nWrites.Load(), f.wBytes.Load(), dirty, f.frozen.Load(), f.phase), false
	case "cut":
		mode := "honest"
		if len(pos) > 0 {
			mode = pos[0]
		}
		seed, _ := strconv.ParseInt(kv["seed"], 10, 64)
		if pid, _ := strconv.Atoi(kv["pid"]); pid > 0 {
			f.refuse.Store(true)
			syscall.Kill(pid, syscall.SIGKILL)
			waitGone(pid, 10*time.Second)
		}
		rep := f.cut(mode, seed)
		f.logf("%.3f\tCUT\t%s\tseed=%d\tfiles=%d\tpagesBack=%d\tpagesKept=%d\tnames=%d\n", sinceMs(f.t0), mode, seed, rep.Files, rep.PagesBack, rep.PagesKept, rep.Names)
		return fmt.Sprintf("ok cut %s seed=%d files=%d pagesBack=%d pagesKept=%d names=%d", mode, seed, rep.Files, rep.PagesBack, rep.PagesKept, rep.Names), true
	case "quit":
		return "ok", true
	}
	return "err unknown command", false
}

// waitGone waits until pid has exited (a zombie counts as gone).
func waitGone(pid int, limit time.Duration) {
	deadline := time.Now().Add(limit)
	for time.Now().Before(deadline) {
		b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
		if err != nil {
			return
		}
		s := string(b)
		if i := strings.LastIndexByte(s, ')'); i > 0 && len(s) > i+2 && (s[i+2] == 'Z' || s[i+2] == 'X') {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func faultfsMain(args []string) error {
	fset := flag.NewFlagSet("faultfs", flag.ExitOnError)
	base := fset.String("base", "", "memory-backed base directory")
	mnt := fset.String("mount", "", "mount point")
	ctl := fset.String("ctl", "", "control socket path")
	logp := fset.String("log", "", "per-sync log")
	distp := fset.String("dist", "none", "distribution table (.tsv), const:MS, or none")
	bw := fset.Float64("bw", 100, "device bandwidth, MiB/s (0: unlimited)")
	queue := fset.String("queue", "fifo", "fifo | syncfirst")
	meta := fset.String("meta", "eager", "eager | strict")
	floor := fset.Float64("floor", 0, "FUSE floor in ms, subtracted from each drawn delay")
	byteFloor := fset.Float64("bytefloor", 0, "FUSE's cost of carrying 1 MiB of writes, in ms, credited against the byte queue")
	scale := fset.Float64("scale", 1, "multiply every delay")
	phase := fset.String("phase", "base", "starting phase")
	neigh := fset.Float64("neighbour", 0, "neighbour write load, MiB/s")
	seed := fset.Int64("seed", 1, "random seed for delays")
	fset.Parse(args)
	d, err := loadDist(*distp)
	if err != nil {
		return err
	}
	f := &FFS{base: *base, mnt: *mnt, inodes: map[uint64]*inode{}, dirs: map[string]map[string]dentry{},
		bw: *bw * 1024 * 1024, syncFst: *queue == "syncfirst", strict: *meta == "strict",
		d: d, scale: *scale, mult: phases[*phase], phase: *phase, floorMs: *floor, byteFloorMs: *byteFloor, rnd: rand.New(rand.NewSource(*seed)), t0: time.Now()}
	f.neighbour.Store(int64(*neigh * 1024 * 1024))
	f.stash = filepath.Join(filepath.Dir(filepath.Clean(*base)), ".ffstash")
	os.MkdirAll(f.stash, 0o755)
	lw, err := os.OpenFile(*logp, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return err
	}
	f.logw = bufio.NewWriterSize(lw, 1<<16)
	f.logf("# t0_unix_ms=%d dist=%s bw=%.0f queue=%s meta=%s floor=%.3f scale=%.2f phase=%s seed=%d\n# t_ms\tkind\tfile\twait_bytes\tqueue_ms\tdrawn_ms\ttotal_ms\n",
		f.t0.UnixMilli(), *distp, *bw, *queue, *meta, *floor, *scale, *phase, *seed)
	go func() {
		for range time.Tick(time.Second) {
			f.logMu.Lock()
			f.logw.Flush()
			f.logMu.Unlock()
		}
	}()
	go f.neighbourLoop()

	var st syscall.Stat_t
	if err := syscall.Stat(*base, &st); err != nil {
		return err
	}
	root := &fs.LoopbackRoot{Path: *base, Dev: uint64(st.Dev)}
	root.NewNode = func(r *fs.LoopbackRoot, parent *fs.Inode, name string, st *syscall.Stat_t) fs.InodeEmbedder {
		return &node{LoopbackNode: fs.LoopbackNode{RootData: r}, ffs: f}
	}
	rn := root.NewNode(root, nil, "", &st)
	root.RootNode = rn
	zero := time.Duration(0)
	opts := &fs.Options{
		EntryTimeout: &zero, AttrTimeout: &zero, NegativeTimeout: &zero,
		MountOptions: fuse.MountOptions{FsName: "faultfs", Name: "faultfs", DirectMountStrict: true, MaxWrite: 1 << 20},
	}
	srv, err := fs.Mount(*mnt, rn, opts)
	if err != nil {
		return err
	}
	os.Remove(*ctl)
	ln, err := net.Listen("unix", *ctl)
	if err != nil {
		srv.Unmount()
		return err
	}
	done := make(chan struct{})
	var once sync.Once
	finish := func() {
		once.Do(func() {
			f.logMu.Lock()
			f.logw.Flush()
			f.logMu.Unlock()
			if err := srv.Unmount(); err != nil {
				syscall.Unmount(*mnt, syscall.MNT_DETACH)
			}
			close(done)
		})
	}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				sc := bufio.NewScanner(c)
				for sc.Scan() {
					out, quit := f.control(sc.Text(), srv)
					if quit {
						finish()
					}
					fmt.Fprintln(c, out)
					if quit {
						return
					}
				}
			}(c)
		}
	}()
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	fmt.Println("faultfs: mounted")
	select {
	case <-sig:
		finish()
	case <-done:
	}
	ln.Close()
	os.Remove(*ctl)
	return nil
}

// ctlSend sends one command to a faultfs control socket and returns its reply.
func ctlSend(sock, cmd string) (string, error) {
	c, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return "", err
	}
	defer c.Close()
	fmt.Fprintln(c, cmd)
	sc := bufio.NewScanner(c)
	if sc.Scan() {
		return sc.Text(), nil
	}
	return "", fmt.Errorf("no reply to %q", cmd)
}

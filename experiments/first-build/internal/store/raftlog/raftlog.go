// Package raftlog is the member's durable Raft log: segment files of entries
// and hard states, and log snapshots that let the log be compacted. It
// serves raft.Storage through a MemoryStorage it keeps current. It knows
// nothing of what the entries hold or of the database they are applied to.
//
// Layout under the member's directory:
//
//	raft/<seq:016x>.seg    segments, appended to in order
//	snap/<index:016x>.snap a log snapshot's metadata and descriptor
//	snap/<index:016x>.data the database copy the descriptor names
package raftlog

import (
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"

	"go.etcd.io/raft/v3"
	"go.etcd.io/raft/v3/raftpb"
	"google.golang.org/protobuf/proto"
)

const (
	segMagic      = "NGRAFTLG"
	snapMagic     = "NGSNAPMT"
	formatVersion = 1
	segHeaderSize = 24
	recHeaderSize = 8        // length u32, CRC u32; then type u8 and body
	maxRecord     = 64 << 20 // a longer length is a torn record
	segLimit      = 64 << 20 // a segment this large is closed and a new one started
	recEntry      = 1
	recHardState  = 2
	keepSnapshots = 2
)

var castagnoli = crc32.MakeTable(crc32.Castagnoli)

// Log is one member's Raft log on disk. Its methods are safe for
// concurrent use.
type Log struct {
	raftDir, snapDir string
	storage          *raft.MemoryStorage
	fresh            bool

	mu                 sync.Mutex
	segs               []segment // in order; the last is open for appending
	seg                *os.File
	segSize            int64
	hs                 *raftpb.HardState // the last hard state written
	last               uint64            // the last entry index written
	durCommit, durLast uint64            // the same, as of the last sync
	snap               *raftpb.SnapshotMetadata
	desc               descriptor
}

type segment struct{ seq, first uint64 }

// descriptor is a log snapshot's Data: where its database copy is and how
// to check it.
type descriptor struct {
	V      int    `json:"v"`
	Engine string `json:"engine"`
	File   string `json:"file"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// Open loads the newest log snapshot and every segment under dir. It cuts
// a torn record off the end of the last segment and refuses any other
// damage.
func Open(dir string) (*Log, error) { return OpenSynced(dir, 0) }

// OpenSynced is Open for a caller with its own proof that the log held every
// entry up to synced, such as a clean-stop marker. A torn tail is only the
// last, incomplete record of the last segment, so the log is refused, not cut,
// if a complete record with a valid checksum follows the first bad one, or if
// the log would end below synced. (Entries up to the newest snapshot are in
// the snapshot, so it proves nothing about the entries after it.) Damage that
// removes every later record still looks exactly like a torn tail; on one
// member nothing tells them apart.
func OpenSynced(dir string, synced uint64) (*Log, error) {
	l := &Log{raftDir: filepath.Join(dir, "raft"), snapDir: filepath.Join(dir, "snap"), storage: raft.NewMemoryStorage()}
	for _, d := range []string{l.raftDir, l.snapDir} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return nil, err
		}
		if err := removeTemp(d); err != nil {
			return nil, err
		}
	}
	if err := l.loadSnapshot(); err != nil {
		return nil, err
	}
	var snapIndex uint64
	if l.snap != nil {
		snapIndex = l.snap.GetIndex()
		data, _ := json.Marshal(l.desc)
		if err := l.storage.ApplySnapshot(&raftpb.Snapshot{Metadata: l.snap, Data: data}); err != nil {
			return nil, err
		}
	}
	ents, torn, err := l.loadSegments()
	if err != nil {
		return nil, err
	}
	l.fresh = len(l.segs) == 0 && l.snap == nil

	// Entries at or below the snapshot are already in it.
	i := 0
	for i < len(ents) && ents[i].GetIndex() <= snapIndex {
		i++
	}
	ents = ents[i:]
	if len(ents) > 0 && ents[0].GetIndex() != snapIndex+1 {
		return nil, fmt.Errorf("raft log: entries begin at %d, but the snapshot ends at %d", ents[0].GetIndex(), snapIndex)
	}
	l.last = snapIndex
	if len(ents) > 0 {
		l.last = ents[len(ents)-1].GetIndex()
	}
	if l.last < synced {
		at := ""
		if torn != nil {
			at = fmt.Sprintf(" after a damaged record in %s at offset %d", torn.path, torn.off)
		}
		return nil, fmt.Errorf("raft log: the log ends at index %d%s, but index %d is known to have been synced: refusing to cut it", l.last, at, synced)
	}
	if torn != nil {
		fmt.Fprintf(os.Stderr, "raft log: %s: cutting a torn record at offset %d (%d bytes)\n", torn.path, torn.off, torn.size-torn.off)
		if err := truncateSynced(torn.path, torn.off); err != nil {
			return nil, err
		}
	}
	if err := l.storage.Append(ents); err != nil {
		return nil, err
	}
	if l.hs != nil {
		if err := l.storage.SetHardState(proto.Clone(l.hs).(*raftpb.HardState)); err != nil {
			return nil, err
		}
	}

	if len(l.segs) == 0 {
		if err := l.roll(l.last + 1); err != nil {
			return nil, err
		}
	} else {
		s := l.segs[len(l.segs)-1]
		f, err := os.OpenFile(l.segPath(s.seq), os.O_WRONLY|os.O_APPEND, 0)
		if err != nil {
			return nil, err
		}
		// What a killed process wrote is readable but may not be synced.
		if err := f.Sync(); err != nil {
			f.Close()
			return nil, err
		}
		st, err := f.Stat()
		if err != nil {
			f.Close()
			return nil, err
		}
		l.seg, l.segSize = f, st.Size()
	}
	l.durCommit, l.durLast = l.hs.GetCommit(), l.last
	return l, nil
}

// Storage is raft.Config.Storage, kept current by Save and Compact.
func (l *Log) Storage() *raft.MemoryStorage { return l.storage }

// Fresh reports that there was no segment and no snapshot: the caller
// bootstraps.
func (l *Log) Fresh() bool { return l.fresh }

// Save writes the entries and then the hard state in one write, syncs if
// sync is set, and then adds them to Storage.
func (l *Log) Save(hs *raftpb.HardState, ents []*raftpb.Entry, sync bool) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.segSize >= segLimit && len(ents) > 0 {
		if err := l.roll(ents[0].GetIndex()); err != nil {
			return err
		}
	}
	var buf []byte
	for _, e := range ents {
		b, err := proto.Marshal(e)
		if err != nil {
			return err
		}
		buf = appendRecord(buf, recEntry, b)
	}
	if hs != nil && !raft.IsEmptyHardState(hs) {
		b, err := proto.Marshal(hs)
		if err != nil {
			return err
		}
		buf = appendRecord(buf, recHardState, b)
	}
	if len(buf) == 0 {
		return nil
	}
	if _, err := l.seg.Write(buf); err != nil {
		return err
	}
	l.segSize += int64(len(buf))
	if len(ents) > 0 {
		l.last = ents[len(ents)-1].GetIndex()
	}
	if hs != nil && !raft.IsEmptyHardState(hs) {
		l.hs = proto.Clone(hs).(*raftpb.HardState)
	}
	if sync {
		if err := l.syncLocked(); err != nil {
			return err
		}
	}
	if err := l.storage.Append(ents); err != nil {
		return err
	}
	if hs != nil && !raft.IsEmptyHardState(hs) {
		return l.storage.SetHardState(proto.Clone(hs).(*raftpb.HardState))
	}
	return nil
}

// Sync syncs what Save wrote without a sync. Raft does not ask for a sync
// when only the commit index moves, and a log snapshot must wait for the
// commit index on disk to reach it.
func (l *Log) Sync() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.syncLocked()
}

func (l *Log) syncLocked() error {
	if err := l.seg.Sync(); err != nil { // F_FULLFSYNC on macOS
		return err
	}
	l.durCommit, l.durLast = l.hs.GetCommit(), l.last
	return nil
}

// Durable returns the hard state's commit index and the last entry index,
// as of the last sync.
func (l *Log) Durable() (commit, last uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.durCommit, l.durLast
}

// Written returns the hard state's commit index as last written, synced
// or not.
func (l *Log) Written() (commit uint64) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.hs.GetCommit()
}

// LastSnapshot returns the newest published log snapshot's metadata.
func (l *Log) LastSnapshot() (*raftpb.SnapshotMetadata, bool) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.snap == nil {
		return nil, false
	}
	return proto.Clone(l.snap).(*raftpb.SnapshotMetadata), true
}

// SnapshotData returns the path of the newest log snapshot's database
// copy, after checking its size and SHA-256 against the descriptor.
func (l *Log) SnapshotData() (string, error) {
	l.mu.Lock()
	desc := l.desc
	l.mu.Unlock()
	if desc.File == "" {
		return "", errors.New("raft log: no snapshot")
	}
	path := filepath.Join(l.snapDir, desc.File)
	size, sum, err := hashFile(path)
	if err != nil {
		return "", err
	}
	if size != desc.Size || sum != desc.SHA256 {
		return "", fmt.Errorf("%s: size %d sha256 %s, but the snapshot says size %d sha256 %s", path, size, sum, desc.Size, desc.SHA256)
	}
	return path, nil
}

// PublishSnapshot moves the synced database copy at data into place as the
// snapshot's data file, then writes the metadata: write, sync, rename, sync
// the directory. A snapshot is published once its metadata file exists.
func (l *Log) PublishSnapshot(m *raftpb.SnapshotMetadata, data string) error {
	size, sum, err := hashFile(data)
	if err != nil {
		return err
	}
	name := fmt.Sprintf("%016x", m.GetIndex())
	desc := descriptor{V: 1, Engine: "sqlite", File: name + ".data", Size: size, SHA256: sum}
	if err := os.Rename(data, filepath.Join(l.snapDir, desc.File)); err != nil {
		return err
	}
	dj, err := json.Marshal(desc)
	if err != nil {
		return err
	}
	body, err := proto.Marshal(&raftpb.Snapshot{Metadata: m, Data: dj})
	if err != nil {
		return err
	}
	var buf []byte
	buf = append(buf, snapMagic...)
	buf = binary.LittleEndian.AppendUint32(buf, formatVersion)
	buf = binary.LittleEndian.AppendUint32(buf, uint32(len(body)))
	buf = binary.LittleEndian.AppendUint32(buf, crc32.Checksum(body, castagnoli))
	buf = append(buf, body...)
	if err := writeFileSynced(filepath.Join(l.snapDir, name+".snap"), buf); err != nil {
		return err
	}
	l.mu.Lock()
	l.snap, l.desc = proto.Clone(m).(*raftpb.SnapshotMetadata), desc
	l.mu.Unlock()
	return nil
}

// Compact drops the entries at and below index, which must be the newest
// published snapshot's: from Storage, and from disk by starting a new
// segment and deleting the segments wholly at or below index. It then
// deletes all but the newest two snapshots.
func (l *Log) Compact(index uint64) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.snap == nil || l.snap.GetIndex() != index {
		return fmt.Errorf("raft log: compact to %d, which is not the newest snapshot", index)
	}
	dj, _ := json.Marshal(l.desc)
	if _, err := l.storage.CreateSnapshot(index, l.snap.GetConfState(), dj); err != nil {
		if errors.Is(err, raft.ErrSnapOutOfDate) {
			return nil
		}
		return err
	}
	if err := l.storage.Compact(index); err != nil && !errors.Is(err, raft.ErrCompacted) {
		return err
	}
	if err := l.roll(l.last + 1); err != nil {
		return err
	}
	keep := l.segs[:0:0]
	removed := false
	for k, s := range l.segs {
		if k+1 < len(l.segs) && l.segs[k+1].first <= index+1 {
			if err := os.Remove(l.segPath(s.seq)); err != nil {
				return err
			}
			removed = true
			continue
		}
		keep = append(keep, s)
	}
	l.segs = keep
	snaps, err := l.listSnapshots()
	if err != nil {
		return err
	}
	for k := keepSnapshots; k < len(snaps); k++ {
		name := fmt.Sprintf("%016x", snaps[k])
		os.Remove(filepath.Join(l.snapDir, name+".snap"))
		os.Remove(filepath.Join(l.snapDir, name+".data"))
		removed = true
	}
	if !removed {
		return nil
	}
	if err := syncDir(l.raftDir); err != nil {
		return err
	}
	return syncDir(l.snapDir)
}

// Close closes the open segment.
func (l *Log) Close() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.seg.Close()
}

// roll starts a new segment whose entries begin at first, beginning it with
// the current hard state. The segment is written whole under a temporary
// name and renamed, so a segment's header is never torn.
func (l *Log) roll(first uint64) error {
	seq := uint64(1)
	if len(l.segs) > 0 {
		seq = l.segs[len(l.segs)-1].seq + 1
	}
	var buf []byte
	buf = append(buf, segMagic...)
	buf = binary.LittleEndian.AppendUint32(buf, formatVersion)
	buf = binary.LittleEndian.AppendUint64(buf, first)
	buf = binary.LittleEndian.AppendUint32(buf, crc32.Checksum(buf, castagnoli))
	if l.hs != nil {
		b, err := proto.Marshal(l.hs)
		if err != nil {
			return err
		}
		buf = appendRecord(buf, recHardState, b)
	}
	path := l.segPath(seq)
	if err := writeFileSynced(path, buf); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_APPEND, 0)
	if err != nil {
		return err
	}
	if l.seg != nil {
		l.seg.Close()
	}
	l.seg, l.segSize = f, int64(len(buf))
	l.segs = append(l.segs, segment{seq: seq, first: first})
	return nil
}

func (l *Log) segPath(seq uint64) string {
	return filepath.Join(l.raftDir, fmt.Sprintf("%016x.seg", seq))
}

// loadSegments reads every segment in order and returns the entries, a
// later record at an index replacing every earlier one at or above it.
// tornTail is where the last segment's torn record starts; Open cuts it there
// once it has checked what the cut would lose.
type tornTail struct {
	path      string
	off, size int64
}

func (l *Log) loadSegments() ([]*raftpb.Entry, *tornTail, error) {
	var torn *tornTail
	names, err := filepath.Glob(filepath.Join(l.raftDir, "*.seg"))
	if err != nil {
		return nil, nil, err
	}
	slices.Sort(names) // fixed-width hex, so this is sequence order
	var ents []*raftpb.Entry
	for k, path := range names {
		seq, err := strconv.ParseUint(strings.TrimSuffix(filepath.Base(path), ".seg"), 16, 64)
		if err != nil {
			return nil, nil, fmt.Errorf("%s: not a segment name", path)
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return nil, nil, err
		}
		first, err := readSegHeader(path, b)
		if err != nil {
			return nil, nil, err
		}
		l.segs = append(l.segs, segment{seq: seq, first: first})
		off := segHeaderSize
		for off < len(b) {
			typ, body, n, ok := readRecord(b[off:])
			if !ok {
				if k != len(names)-1 {
					return nil, nil, fmt.Errorf("%s: damaged record at offset %d, and it is not the last segment", path, off)
				}
				if at, found := recordAfter(b, off+1); found {
					return nil, nil, fmt.Errorf("%s: damaged record at offset %d, and a complete record follows at offset %d: not a torn tail", path, off, at)
				}
				torn = &tornTail{path: path, off: int64(off), size: int64(len(b))}
				break
			}
			switch typ {
			case recEntry:
				e := &raftpb.Entry{}
				if err := proto.Unmarshal(body, e); err != nil {
					return nil, nil, fmt.Errorf("%s: offset %d: %w", path, off, err)
				}
				if ents, err = place(ents, e); err != nil {
					return nil, nil, fmt.Errorf("%s: %w", path, err)
				}
			case recHardState:
				hs := &raftpb.HardState{}
				if err := proto.Unmarshal(body, hs); err != nil {
					return nil, nil, fmt.Errorf("%s: offset %d: %w", path, off, err)
				}
				l.hs = hs
			default:
				return nil, nil, fmt.Errorf("%s: offset %d: unknown record type %d", path, off, typ)
			}
			off += n
		}
	}
	return ents, torn, nil
}

// place adds e to ents, replacing every entry at or above its index.
func place(ents []*raftpb.Entry, e *raftpb.Entry) ([]*raftpb.Entry, error) {
	if len(ents) == 0 {
		return append(ents, e), nil
	}
	first, i := ents[0].GetIndex(), e.GetIndex()
	switch {
	case i < first:
		return []*raftpb.Entry{e}, nil
	case i > ents[len(ents)-1].GetIndex()+1:
		return nil, fmt.Errorf("entry %d follows entry %d: a gap", i, ents[len(ents)-1].GetIndex())
	}
	return append(ents[:i-first], e), nil
}

func readSegHeader(path string, b []byte) (first uint64, err error) {
	if len(b) < segHeaderSize || string(b[:8]) != segMagic {
		return 0, fmt.Errorf("%s: not a raft log segment", path)
	}
	if crc32.Checksum(b[:20], castagnoli) != binary.LittleEndian.Uint32(b[20:24]) {
		return 0, fmt.Errorf("%s: segment header checksum mismatch", path)
	}
	if v := binary.LittleEndian.Uint32(b[8:12]); v > formatVersion {
		return 0, fmt.Errorf("%s: segment format version %d is newer than this release's %d", path, v, formatVersion)
	}
	return binary.LittleEndian.Uint64(b[12:20]), nil
}

func appendRecord(buf []byte, typ byte, body []byte) []byte {
	c := crc32.Update(crc32.Checksum([]byte{typ}, castagnoli), castagnoli, body)
	buf = binary.LittleEndian.AppendUint32(buf, uint32(1+len(body)))
	buf = binary.LittleEndian.AppendUint32(buf, c)
	buf = append(buf, typ)
	return append(buf, body...)
}

// recordAfter looks for a complete record with a valid checksum at any offset
// from start on. A torn tail has none after it. The search is bounded so that
// a long run of damage cannot make a start take very long: past 256 MiB of
// checksum work it reports the first candidate offset it could not rule out,
// which refuses the log.
func recordAfter(b []byte, start int) (int, bool) {
	work := 0
	for at := start; at+recHeaderSize < len(b); at++ {
		length := int(binary.LittleEndian.Uint32(b[at : at+4]))
		if length < 2 || at+recHeaderSize+length > len(b) {
			continue
		}
		if t := b[at+recHeaderSize]; t != recEntry && t != recHardState {
			continue
		}
		if work += length; work > 256<<20 {
			return at, true
		}
		if _, _, _, ok := readRecord(b[at:]); ok {
			return at, true
		}
	}
	return 0, false
}

// readRecord reads one record from the start of b. ok is false for a torn
// record: short, too long, or failing its checksum.
func readRecord(b []byte) (typ byte, body []byte, n int, ok bool) {
	if len(b) < recHeaderSize {
		return 0, nil, 0, false
	}
	length := binary.LittleEndian.Uint32(b[0:4])
	if length == 0 || length > maxRecord || len(b) < recHeaderSize+int(length) {
		return 0, nil, 0, false
	}
	rec := b[recHeaderSize : recHeaderSize+int(length)]
	if crc32.Checksum(rec, castagnoli) != binary.LittleEndian.Uint32(b[4:8]) {
		return 0, nil, 0, false
	}
	return rec[0], rec[1:], recHeaderSize + int(length), true
}

// loadSnapshot loads the newest snapshot's metadata and descriptor.
func (l *Log) loadSnapshot() error {
	snaps, err := l.listSnapshots()
	if err != nil || len(snaps) == 0 {
		return err
	}
	path := filepath.Join(l.snapDir, fmt.Sprintf("%016x.snap", snaps[0]))
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if len(b) < 20 || string(b[:8]) != snapMagic {
		return fmt.Errorf("%s: not a log snapshot", path)
	}
	if v := binary.LittleEndian.Uint32(b[8:12]); v > formatVersion {
		return fmt.Errorf("%s: snapshot format version %d is newer than this release's %d", path, v, formatVersion)
	}
	body := b[20:]
	if int(binary.LittleEndian.Uint32(b[12:16])) != len(body) || crc32.Checksum(body, castagnoli) != binary.LittleEndian.Uint32(b[16:20]) {
		return fmt.Errorf("%s: snapshot is damaged", path)
	}
	s := &raftpb.Snapshot{}
	if err := proto.Unmarshal(body, s); err != nil {
		return fmt.Errorf("%s: %w", path, err)
	}
	if err := json.Unmarshal(s.GetData(), &l.desc); err != nil {
		return fmt.Errorf("%s: descriptor: %w", path, err)
	}
	if l.desc.V > 1 || l.desc.Engine != "sqlite" {
		return fmt.Errorf("%s: descriptor version %d engine %q is not one this release reads", path, l.desc.V, l.desc.Engine)
	}
	if s.GetMetadata().GetIndex() != snaps[0] {
		return fmt.Errorf("%s: holds index %d", path, s.GetMetadata().GetIndex())
	}
	l.snap = s.GetMetadata()
	return nil
}

// listSnapshots returns the published snapshots' indexes, newest first.
func (l *Log) listSnapshots() ([]uint64, error) {
	names, err := filepath.Glob(filepath.Join(l.snapDir, "*.snap"))
	if err != nil {
		return nil, err
	}
	var idx []uint64
	for _, n := range names {
		i, err := strconv.ParseUint(strings.TrimSuffix(filepath.Base(n), ".snap"), 16, 64)
		if err != nil {
			return nil, fmt.Errorf("%s: not a snapshot name", n)
		}
		idx = append(idx, i)
	}
	slices.Sort(idx)
	slices.Reverse(idx)
	return idx, nil
}

func removeTemp(dir string) error {
	names, err := filepath.Glob(filepath.Join(dir, "*.tmp"))
	if err != nil {
		return err
	}
	for _, n := range names {
		if err := os.Remove(n); err != nil {
			return err
		}
	}
	return nil
}

func hashFile(path string) (int64, string, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return 0, "", err
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

// writeFileSynced writes path as a whole: write a temporary file, sync it,
// rename it into place and sync the directory.
func writeFileSynced(path string, b []byte) error {
	tmp := path + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	return syncDir(filepath.Dir(path))
}

func truncateSynced(path string, size int64) error {
	f, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	if err := f.Truncate(size); err != nil {
		return err
	}
	return f.Sync()
}

func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}

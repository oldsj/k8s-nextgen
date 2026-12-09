package raftlog

import (
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"slices"

	"go.etcd.io/raft/v3/raftpb"
)

// verifyWindow is how many indexes back a verification keeps chains for, to
// check a re-written index. Raft re-writes only above the commit index, far
// less than this behind the last.
const verifyWindow = 1 << 20

// Range is what a whole-log check found.
type Range struct {
	First, Last uint64 // the first and last index on disk, sealed or live
	Chain       string // chain(Last), hex
	Anchored    bool   // the chain was checked from chain(0), or from the chain retention recorded
	Segments    int
	Bytes       int64
	TornTail    string // where the last segment ends in a torn record, if it does
}

// BadRecord is the first record a whole-log check refused.
type BadRecord struct {
	Path   string
	Offset int
	Index  uint64 // 0 if the record could not be read far enough to know
	Why    string
}

func (b *BadRecord) Error() string {
	if b.Index > 0 {
		return fmt.Sprintf("%s: offset %d: index %d: %s", b.Path, b.Offset, b.Index, b.Why)
	}
	return fmt.Sprintf("%s: offset %d: %s", b.Path, b.Offset, b.Why)
}

// allSegments lists sealed and live segments together, in sequence order.
func allSegments(dir string) ([]segFile, error) {
	hist, err := listSegments(filepath.Join(dir, "raft", "history"))
	if err != nil {
		return nil, err
	}
	live, err := listSegments(filepath.Join(dir, "raft"))
	if err != nil {
		return nil, err
	}
	all := append(hist, live...)
	slices.SortFunc(all, func(a, b segFile) int { return int(int64(a.seq) - int64(b.seq)) })
	return all, nil
}

// walk reads every record of every segment under dir, sealed then live,
// reading only. It checks each record's checksum, payload hash and chain, and
// calls fn with each entry in the order written. A bad record ends the walk
// with a *BadRecord, except a torn tail: the last, incomplete record of the
// last segment with no complete record after it, which it reports in Range.
func walk(dir string, fn func(e *raftpb.Entry)) (Range, error) {
	if err := CheckFormat(dir); err != nil {
		return Range{}, err
	}
	var r Range
	segs, err := allSegments(dir)
	if err != nil {
		return r, err
	}
	chains := map[uint64][hashSize]byte{}
	var max uint64
	keptFrom, before, beforeKnown, err := readRetained(filepath.Join(dir, "raft"))
	if err != nil {
		return r, err
	}
	for k, sg := range segs {
		b, err := os.ReadFile(sg.path)
		if err != nil {
			return r, err
		}
		if _, err := readSegHeader(sg.path, b); err != nil {
			return r, &BadRecord{Path: sg.path, Why: err.Error()}
		}
		r.Segments++
		r.Bytes += int64(len(b))
		off := segHeaderSize
		for off < len(b) {
			typ, body, n, ok := readRecord(b[off:])
			if !ok {
				if k == len(segs)-1 {
					if at, found := recordAfter(b, off+1); !found {
						r.TornTail = fmt.Sprintf("%s at offset %d (%d bytes)", sg.path, off, len(b)-off)
						break
					} else {
						return r, &BadRecord{Path: sg.path, Offset: off, Why: fmt.Sprintf("the record after index %d: bad checksum, and a complete record follows at offset %d", r.Last, at)}
					}
				}
				return r, &BadRecord{Path: sg.path, Offset: off, Why: fmt.Sprintf("the record after index %d: bad checksum or length", r.Last)}
			}
			if typ == recEntry {
				e, ph, chain, err := parseEntry(body)
				if err != nil {
					return r, &BadRecord{Path: sg.path, Offset: off, Why: err.Error()}
				}
				i := e.GetIndex()
				prev, known := chains[i-1]
				if len(chains) == 0 {
					// The first record kept begins where retention says it kept the log
					// from (index 1 if it never removed any), after the chain it recorded.
					if i > keptFrom {
						return r, &BadRecord{Path: sg.path, Offset: off, Index: i, Why: historyMissing(i, keptFrom)}
					}
					if i == keptFrom && beforeKnown {
						prev, known = before, true
					}
				}
				switch {
				case known && chainNext(prev, i, e.GetTerm(), e.GetType(), ph) != chain:
					return r, &BadRecord{Path: sg.path, Offset: off, Index: i, Why: fmt.Sprintf("the chain does not follow from index %d", i-1)}
				case !known && len(chains) > 0:
					return r, &BadRecord{Path: sg.path, Offset: off, Index: i, Why: fmt.Sprintf("no record at index %d before it: a gap", i-1)}
				}
				if r.First == 0 || i < r.First {
					r.First = i
					r.Anchored = i == keptFrom && beforeKnown
				}
				for j := i + 1; j <= max; j++ {
					delete(chains, j)
				}
				chains[i], max = chain, i
				delete(chains, i-verifyWindow)
				r.Last = i
				c := chain
				r.Chain = hex.EncodeToString(c[:])
				if fn != nil {
					fn(e)
				}
			}
			off += n
		}
	}
	return r, nil
}

// Verify checks every record's checksum, payload hash and chain across the
// sealed and live segments under dir, reading only.
func Verify(dir string) (Range, error) { return walk(dir, nil) }

// Read returns the entries from from to to (0 for the last) as the log holds
// them now, a re-written index replacing the earlier record, reading only.
func Read(dir string, from, to uint64) ([]*raftpb.Entry, error) {
	got := map[uint64]*raftpb.Entry{}
	var max uint64
	_, err := walk(dir, func(e *raftpb.Entry) {
		i := e.GetIndex()
		for j := i + 1; j <= max; j++ {
			delete(got, j)
		}
		max = i
		if i >= from && (to == 0 || i <= to) {
			got[i] = e
		}
	})
	if err != nil {
		return nil, err
	}
	var out []*raftpb.Entry
	for i := from; to == 0 && i <= max || i <= to; i++ {
		if e, ok := got[i]; ok {
			out = append(out, e)
		}
	}
	return out, nil
}

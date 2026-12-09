package raftlog

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"

	"go.etcd.io/raft/v3/raftpb"
)

// retainedName is the file, in raft/, where retention records what it removed: the first
// index it kept and the chain just before it. It is written and synced before any segment
// is removed, so a kept log that begins above it, or whose first record does not chain from
// it, lost history to something other than retention. Without the file, nothing was ever
// removed, and the kept log begins at index 1 after chain(0), all zeros.
const retainedName = "retained"

type retained struct {
	FirstKept   uint64 `json:"first_kept"`
	ChainBefore string `json:"chain_before"` // chain(FirstKept-1), hex; "" if it could not be read
}

func readRetained(raftDir string) (first uint64, before [hashSize]byte, known bool, err error) {
	b, err := os.ReadFile(filepath.Join(raftDir, retainedName))
	if errors.Is(err, fs.ErrNotExist) {
		return 1, before, true, nil
	}
	if err != nil {
		return 0, before, false, err
	}
	var r retained
	if err := json.Unmarshal(b, &r); err != nil || r.FirstKept == 0 {
		return 0, before, false, fmt.Errorf("%s: not a retention record", filepath.Join(raftDir, retainedName))
	}
	if r.ChainBefore != "" {
		if before, err = parseChain(r.ChainBefore); err != nil {
			return 0, before, false, fmt.Errorf("%s: %w", filepath.Join(raftDir, retainedName), err)
		}
		known = true
	}
	return r.FirstKept, before, known, nil
}

// writeRetained records, synced, that retention keeps the log from first on, and the chain
// before it, read from the segments about to be removed.
func writeRetained(raftDir string, first uint64, removed []segFile) error {
	r := retained{FirstKept: first}
	for k := len(removed) - 1; k >= 0 && r.ChainBefore == ""; k-- {
		if c, ok := chainInSegment(removed[k].path, first-1); ok {
			r.ChainBefore = hex.EncodeToString(c[:])
		}
	}
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	return writeFileSynced(filepath.Join(raftDir, retainedName), b)
}

// chainInSegment is the chain the last record for index i in the segment at path carries.
func chainInSegment(path string, i uint64) ([hashSize]byte, bool) {
	var out [hashSize]byte
	found := false
	eachEntry(path, func(e *raftpb.Entry, ph, chain [hashSize]byte) bool {
		if e.GetIndex() == i {
			out, found = chain, true
		}
		return true
	})
	return out, found
}

// eachEntry calls fn with each readable entry record of the segment at path, in order, until
// fn returns false or a record cannot be read.
func eachEntry(path string, fn func(e *raftpb.Entry, ph, chain [hashSize]byte) bool) {
	b, err := os.ReadFile(path)
	if err != nil || len(b) < segHeaderSize {
		return
	}
	for off := segHeaderSize; off < len(b); {
		typ, body, n, ok := readRecord(b[off:])
		if !ok {
			return
		}
		if typ == recEntry {
			e, ph, chain, err := parseEntry(body)
			if err != nil || !fn(e, ph, chain) {
				return
			}
		}
		off += n
	}
}

func historyMissing(kept, first uint64) string {
	if first == 1 {
		return fmt.Sprintf("history missing: the kept log begins at index %d, but retention has removed nothing", kept)
	}
	return fmt.Sprintf("history missing: the kept log begins at index %d, but retention removed only the entries below %d", kept, first)
}

// historyProblem says whether the kept log, sealed and live, begins where retention says it
// kept it from, chaining from the value it recorded. "" if it does. It reads only, and only
// the first segment's first entry.
func historyProblem(dir string) string {
	raftDir := filepath.Join(dir, "raft")
	first, before, known, err := readRetained(raftDir)
	if err != nil {
		return err.Error()
	}
	segs, err := allSegments(dir)
	if err != nil || len(segs) == 0 {
		return ""
	}
	kept := segs[0].first
	switch {
	case kept > first:
		return historyMissing(kept, first)
	case kept < first || !known:
		return ""
	}
	problem := ""
	eachEntry(segs[0].path, func(e *raftpb.Entry, ph, chain [hashSize]byte) bool {
		if e.GetIndex() == first && chainNext(before, first, e.GetTerm(), e.GetType(), ph) != chain {
			problem = fmt.Sprintf("history missing or replaced: the kept log's first record, index %d in %s, does not chain from the value retention recorded", first, segs[0].path)
		}
		return false
	})
	return problem
}

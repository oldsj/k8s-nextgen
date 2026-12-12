package restic

import (
	"bytes"
	"context"
	"encoding/json"
	"sort"
)

// What a person reads of a repository with no cluster (plans/lose-the-machine.md, slice L7):
// each backup's size, and the newest backup.

// SnapshotSummary is the part of restic's summary of one backup that restic 0.17 and later keep
// in the backup itself, so that `snapshots --json` carries it.
type SnapshotSummary struct {
	BytesAdded     int64 `json:"data_added"`            // what that run had to send, before compression
	BytesProcessed int64 `json:"total_bytes_processed"` // the size of the files backed up
	FilesProcessed int64 `json:"total_files_processed"`
}

// Size is the size of the files in backup id, as a restore would write them, and their count.
// restic 0.16 keeps no summary in a backup, so this asks restic to add it up: one run of
// `stats --mode restore-size` for each backup.
func (c *Client) Size(ctx context.Context, id string) (size, files int64, err error) {
	if !hexID(id) {
		return 0, 0, &Error{Op: "stats", Kind: KindBadID}
	}
	var buf bytesBuffer
	_, err = c.run(ctx, "stats", buf.line, "stats", "--json", "--mode", "restore-size", id)
	if err != nil {
		return 0, 0, err
	}
	var s struct {
		Size  *int64 `json:"total_size"`
		Files int64  `json:"total_file_count"`
	}
	if json.Unmarshal(buf.Bytes(), &s) != nil || s.Size == nil {
		return 0, 0, &Error{Op: "stats", Kind: KindNoSummary}
	}
	return *s.Size, s.Files, nil
}

// SnapshotSize is the size of the files in s: from its summary where restic kept one, else by
// Size.
func (c *Client) SnapshotSize(ctx context.Context, s Snapshot) (int64, error) {
	if s.Summary != nil {
		return s.Summary.BytesProcessed, nil
	}
	n, _, err := c.Size(ctx, s.ID)
	return n, err
}

// Newest is the newest of ss by time, and false when there is none. ss is not changed.
func Newest(ss []Snapshot) (Snapshot, bool) {
	if len(ss) == 0 {
		return Snapshot{}, false
	}
	s := append([]Snapshot(nil), ss...)
	sort.SliceStable(s, func(i, j int) bool { return s[i].Time.Before(s[j].Time) })
	return s[len(s)-1], true
}

type bytesBuffer struct{ bytes.Buffer }

func (b *bytesBuffer) line(p []byte) { b.Write(p); b.WriteByte('\n') }

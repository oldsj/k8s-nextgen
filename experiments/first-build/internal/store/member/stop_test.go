package member

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/store/internal/sqlite"
)

type nopApplier struct{}

func (nopApplier) Apply(tx Tx, index uint64, payload []byte) ([]byte, error) { return nil, nil }

// A stop that comes while a read is still open, as a controller's first pass is just after a
// start, still leaves the clean-stop marker (plans/release-12.md, "Build log: the standing
// install's raise, and the start that refused").
func TestCloseWithAReadOpenLeavesTheMarker(t *testing.T) {
	dir := t.TempDir()
	m, err := Open(dir, nopApplier{}, Options{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := m.Propose(context.Background(), []byte("x")); err != nil {
		t.Fatal(err)
	}
	r, err := m.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		time.Sleep(200 * time.Millisecond)
		r.Close()
	}()
	if err := m.Close(); err != nil {
		t.Fatalf("Close with a read open: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, cleanName)); err != nil {
		t.Fatalf("no clean-stop marker after Close: %v", err)
	}
	if _, err := m.Read(context.Background()); err != ErrClosed {
		t.Fatalf("a read after Close: %v, want ErrClosed", err)
	}
}

// A database's stamp is judged by the database's own cluster version: state.db at a start and a
// log snapshot's copy alike (stampProblem).
func TestStampByOwnClusterVersion(t *testing.T) {
	m := &Member{opts: Options{Stamp: 12}}
	for _, c := range []struct {
		name    string
		cv      int64 // 0: no store_info
		rel     int64
		idx     uint64
		trusted bool
	}{
		{"this release's version, its stamp", 12, 12, 361, true},
		{"this release's version, the earlier release's stamp", 12, 11, 361, false},
		{"an earlier version, that release's stamp", 11, 11, 361, true},
		{"an earlier version, this release's stamp", 11, 12, 361, true},
		{"an earlier version, a release below it", 11, 10, 361, false},
		{"an earlier version, the stamp's index behind", 11, 11, 360, false},
		{"no version, the earlier release's stamp", 0, 11, 361, false},
		{"no version, this release's stamp", 0, 12, 361, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			db, err := sqlite.Open(filepath.Join(t.TempDir(), "copy.db"), false)
			if err != nil {
				t.Fatal(err)
			}
			defer db.Close()
			qs := []string{stampTable, `INSERT INTO store_stamp VALUES (1, ?, ?)`}
			if _, err := db.Exec(qs[0]); err != nil {
				t.Fatal(err)
			}
			if _, err := db.Exec(qs[1], c.rel, c.idx); err != nil {
				t.Fatal(err)
			}
			if c.cv != 0 {
				if _, err := db.Exec(`CREATE TABLE store_info (id INTEGER PRIMARY KEY, cluster_version INTEGER NOT NULL)`); err != nil {
					t.Fatal(err)
				}
				if _, err := db.Exec(`INSERT INTO store_info VALUES (1, ?)`, c.cv); err != nil {
					t.Fatal(err)
				}
			}
			why, _, _ := m.stampProblem(db, 361)
			if (why == "") != c.trusted {
				t.Fatalf("trusted %v, want %v (%s)", why == "", c.trusted, why)
			}
		})
	}
}

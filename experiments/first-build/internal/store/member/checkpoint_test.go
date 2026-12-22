package member

import (
	"context"
	"strconv"
	"testing"
	"time"
)

// blobApplier writes a zeroed blob of the payload's size in bytes, so each entry adds a known
// number of pages to the write-ahead log.
type blobApplier struct{}

func (blobApplier) Apply(tx Tx, index uint64, payload []byte) ([]byte, error) {
	n, err := strconv.Atoi(string(payload))
	if err != nil {
		return nil, err
	}
	if err := tx.Exec(`CREATE TABLE IF NOT EXISTS blob (k INTEGER PRIMARY KEY, v BLOB)`); err != nil {
		return nil, err
	}
	return nil, tx.Exec(`INSERT INTO blob (v) VALUES (zeroblob(?))`, n)
}

// Under steady writes the background copies the log as the commits come, not at its fallback:
// after each pair of commits that leaves a step of frames uncopied, a step has copied them
// within a bound well under the fallback's second, and the log stays a few steps long.
func TestCheckpointerKeepsUpWithCommits(t *testing.T) {
	m, err := Open(t.TempDir(), blobApplier{}, Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer m.Close()
	b := m.opts.Checkpoints.Background()
	const bound = 300 * time.Millisecond
	if b.Poll < 3*bound || b.Every < 3*bound {
		t.Fatalf("the test needs the fallback and the floor well past its bound: Poll %v, Every %v", b.Poll, b.Every)
	}
	ctx := context.Background()
	entry := []byte(strconv.Itoa(640 << 10)) // two entries are more than the 1 MiB step
	for round := 1; round <= 8; round++ {
		for range 2 {
			if _, err := m.Propose(ctx, entry); err != nil {
				t.Fatal(err)
			}
		}
		committed := time.Now()
		for {
			mx, bf := m.walIndex()
			if mx-bf < b.Step {
				break
			}
			if time.Since(committed) > bound {
				t.Fatalf("round %d: %d frames uncopied %v after the commits, against a step of %d; background steps so far %d",
					round, mx-bf, bound, b.Step, m.ckptBg.Load())
			}
			time.Sleep(2 * time.Millisecond)
		}
	}
	if p := m.walPeak.Load(); p > 4*b.Step {
		t.Fatalf("the log reached %d frames, past 4 steps of %d", p, b.Step)
	}
	t.Logf("background steps %d, database syncs %d, log peak %d frames (step %d), restarts %d, wake-ups %d",
		m.ckptBg.Load(), m.dbSyncs.Load(), m.walPeak.Load(), b.Step, m.walRestarts.Load(), m.ckWakes.Load())
}

// At rest the background wakes about once a second: a frame left below the step is still copied
// by the floor with no commit after it, and then nothing wakes it but the fallback.
func TestCheckpointerRests(t *testing.T) {
	m, err := Open(t.TempDir(), blobApplier{}, Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer m.Close()
	b := m.opts.Checkpoints.Background()
	if _, err := m.Propose(context.Background(), []byte("100")); err != nil {
		t.Fatal(err)
	}
	for start := time.Now(); ; time.Sleep(10 * time.Millisecond) {
		if mx, bf := m.walIndex(); mx <= bf {
			break
		}
		if time.Since(start) > b.Every+time.Second {
			mx, bf := m.walIndex()
			t.Fatalf("%d frames still uncopied %v after the last commit, with the floor at %v", mx-bf, time.Since(start), b.Every)
		}
	}
	const rest = 2 * time.Second
	w := m.ckWakes.Load()
	time.Sleep(rest)
	if n := m.ckWakes.Load() - w; n > 6 {
		t.Fatalf("the checkpointer woke %d times in %v at rest, past 3 a second", n, rest)
	} else {
		t.Logf("wake-ups at rest: %d in %v", n, rest)
	}
}

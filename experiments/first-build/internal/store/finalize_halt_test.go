package store

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// A halt ends the process (member.fatal), so each open of the store runs in a child: this test's
// own binary, run again with haltStep set to the step and haltDir to the store's directory.
const (
	haltStep = "NEXTGEN_TEST_HALT_STEP"
	haltDir  = "NEXTGEN_TEST_HALT_DIR"
)

// The applier halts at a finalize entry above its release (plans/release-13.md, slice F): on a
// bootstrapped store, a finalize entry from this release's cluster version to the next halts the
// member with words that name the release to start; the store stays at this release's version;
// the entry is in neither store_log nor the failed entries; and a second open halts at the same
// index.
func TestFinalizeAboveTheReleaseHalts(t *testing.T) {
	if step := os.Getenv(haltStep); step != "" {
		haltChild(step, os.Getenv(haltDir))
		return
	}
	dir := t.TempDir()
	from, to := release.Version, release.Version+1
	words := fmt.Sprintf("a finalize entry to cluster version %d, above this release, %d: start release %d or later", to, from, to)
	line := regexp.MustCompile(`member: halt: entry (\d+): halt: ` + regexp.QuoteMeta(words))

	// The first open: the bootstrap, a log snapshot, then the finalize entry.
	code, out, errs := runHaltChild(t, "first", dir)
	m := line.FindStringSubmatch(errs)
	if code != 1 || m == nil {
		cv, _, _, err := haltRead(dir, 0)
		t.Fatalf("the finalize entry from %d to %d did not halt the member: exit %d, the store reads cluster version %d (%v), want %d\nstdout:\n%s\nstderr:\n%s",
			from, to, code, cv, err, from, out, errs)
	}
	idx, _ := strconv.ParseUint(m[1], 10, 64)
	var boot uint64
	if _, err := fmt.Sscanf(out, "bootstrap %d", &boot); err != nil || idx <= boot {
		t.Fatalf("the halt is at entry %d; the bootstrap printed %q", idx, out)
	}
	haltCheck(t, dir, idx, "after the first open")

	// The second open replays the log and halts at the same index.
	code, out, errs = runHaltChild(t, "again", dir)
	m = line.FindStringSubmatch(errs)
	if code != 1 || m == nil || m[1] != strconv.FormatUint(idx, 10) {
		t.Fatalf("a second open did not halt at entry %d: exit %d\nstdout:\n%s\nstderr:\n%s", idx, code, out, errs)
	}
	haltCheck(t, dir, idx, "after the second open")
	t.Logf("halted twice at entry %d: %s", idx, m[0])
}

// haltCheck reads the stopped store: it is at this release's cluster version, and entry idx is in
// neither store_log nor the failed entries, nor counted as applied.
func haltCheck(t *testing.T, dir string, idx uint64, when string) {
	t.Helper()
	cv, logged, failed, err := haltRead(dir, idx)
	if err != nil {
		t.Fatalf("%s: %v", when, err)
	}
	if cv != release.Version {
		t.Fatalf("%s: the store reads cluster version %d, want %d", when, cv, release.Version)
	}
	if logged != 0 || failed != 0 {
		t.Fatalf("%s: entry %d is in store_log %d times and in the failed entries %d times, want neither", when, idx, logged, failed)
	}
	r, err := ReadFile(filepath.Join(dir, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	var applied uint64
	if err := r.QueryRow(`SELECT applied_index FROM store_meta WHERE id = 1`).Scan(&applied); err != nil {
		t.Fatal(err)
	}
	if applied >= idx {
		t.Fatalf("%s: the applied index is %d, at or past the halted entry %d", when, applied, idx)
	}
}

// haltRead gives the store's cluster version, and how many times entry idx is in store_log and in
// store_failed_entries.
func haltRead(dir string, idx uint64) (cv, logged, failed int, err error) {
	r, err := ReadFile(filepath.Join(dir, "state.db"))
	if err != nil {
		return 0, 0, 0, err
	}
	defer r.Close()
	if err := r.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv); err != nil {
		return 0, 0, 0, fmt.Errorf("the cluster version: %w", err)
	}
	if err := r.QueryRow(`SELECT count(*) FROM store_log WHERE idx = ?`, idx).Scan(&logged); err != nil {
		return 0, 0, 0, err
	}
	if err := r.QueryRow(`SELECT count(*) FROM store_failed_entries WHERE idx = ?`, idx).Scan(&failed); err != nil {
		return 0, 0, 0, err
	}
	return cv, logged, failed, nil
}

// runHaltChild runs one step in a child and gives its exit code, stdout and stderr.
func runHaltChild(t *testing.T, step, dir string) (int, string, string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestFinalizeAboveTheReleaseHalts$", "-test.count=1")
	cmd.Env = append(os.Environ(), haltStep+"="+step, haltDir+"="+dir)
	var out, errs bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errs
	err := cmd.Run()
	if ee, ok := errors.AsType[*exec.ExitError](err); ok {
		return ee.ExitCode(), out.String(), errs.String()
	} else if err != nil {
		t.Fatalf("step %s: %v", step, err)
	}
	return 0, out.String(), errs.String()
}

// haltChild is one open of the store in dir, in the child. "first" writes the bootstrap, prints
// its index, takes a log snapshot, and commits a finalize entry from this release's cluster
// version to the next.
// "again" opens the store and waits for its log to be applied. A halt exits 1 before either
// returns; any other end exits 0, or 3 for an error.
func haltChild(step, dir string) {
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	s, err := Open(dir, Options{})
	if err != nil {
		fmt.Fprintln(os.Stderr, "open:", err)
		os.Exit(3)
	}
	switch step {
	case "first":
		c, err := s.Commit(ctx, entry.FromSeed(kinds.Seed(rev.First)))
		if err != nil || c.Failed != "" {
			fmt.Fprintf(os.Stderr, "the bootstrap: %v %s\n", err, c.Failed)
			os.Exit(3)
		}
		fmt.Printf("bootstrap %d\n", c.Index.I)
		// A log snapshot, as a store that has run has one: a start after a halt rebuilds the
		// database from it (the default check, after a stop that was not clean), and a halt
		// rolls back the whole batch it replays, which without one would hold the bootstrap.
		if _, err := s.Snapshot(ctx); err != nil {
			fmt.Fprintln(os.Stderr, "the log snapshot:", err)
			os.Exit(3)
		}
		fin := &entry.Entry{V: entry.Format, Gen: rev.First, Type: entry.FinalizeT,
			Release: &entry.Release{From: release.Version, To: release.Version + 1}}
		c, err = s.Commit(ctx, fin)
		fmt.Printf("the finalize entry returned: index %d, failed %q, error %v\n", c.Index.I, c.Failed, err)
	case "again":
		for {
			st := s.Status()
			if st.Applied.I >= st.Last {
				fmt.Printf("applied %d of %d\n", st.Applied.I, st.Last)
				break
			}
			if ctx.Err() != nil {
				fmt.Printf("applied %d of %d when the wait ended\n", st.Applied.I, st.Last)
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	s.Close()
	os.Exit(0)
}

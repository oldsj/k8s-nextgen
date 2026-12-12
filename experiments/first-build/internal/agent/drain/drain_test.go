package drain

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// fake is runsc with one behaviour per container: "obeys" ends 100 ms after TERM, "ignores"
// ends only at KILL, "gone" is a container runsc reports stopped. An ended container is one
// runsc no longer knows, and its supervisor has written exit.json.
type fake struct {
	mu     sync.Mutex
	dir    string
	t0     time.Time
	behave map[string]string
	over   map[string]bool
	sent   []sent
}

type sent struct {
	id, sig string
	at      time.Duration
}

func (f *fake) Kill(id, sig string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, sent{id, sig, time.Since(f.t0)})
	switch {
	case f.behave[id] == "obeys" && sig == "TERM":
		time.AfterFunc(100*time.Millisecond, func() { f.end(id) })
	case sig == "KILL":
		go f.end(id)
	}
	return nil
}

func (f *fake) end(id string) {
	state.WriteExit(filepath.Join(f.dir, "exec", id), &state.Exit{Code: 143})
	f.mu.Lock()
	f.over[id] = true
	f.mu.Unlock()
}

func (f *fake) State(id string) string {
	f.mu.Lock()
	defer f.mu.Unlock()
	switch {
	case f.over[id]:
		return ""
	case f.behave[id] == "gone":
		return "stopped"
	}
	return "running"
}

func (f *fake) signals(id string) []sent {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []sent
	for _, s := range f.sent {
		if s.id == id {
			out = append(out, s)
		}
	}
	return out
}

func record(t *testing.T, dir, id, phase string, graceMs int64) {
	t.Helper()
	a, _ := json.Marshal(nodeproto.Assignment{WorkloadName: "w-" + id, StopGraceMs: graceMs})
	if err := (&state.Dir{Path: dir}).WriteRecord(&state.Record{ID: id, Instance: id, Phase: phase, Assignment: a}); err != nil {
		t.Fatal(err)
	}
}

func setup(t *testing.T) (string, *fake) {
	dir := t.TempDir()
	record(t, dir, "db", state.Started, 2000)   // obeys TERM well inside its grace
	record(t, dir, "stub1", state.Started, 400) // ignores TERM: killed at its grace
	record(t, dir, "stub2", state.Started, 400) // the same, at the same time
	record(t, dir, "prep", state.Preparing, 0)  // no container was started
	record(t, dir, "done", state.Started, 0)    // ended while the agent was down
	record(t, dir, "old", state.Ended, 0)       // cleaned up
	record(t, dir, "lost", state.Started, 0)    // runsc reports it stopped
	state.WriteExit(filepath.Join(dir, "exec", "done"), &state.Exit{Code: 0})
	return dir, &fake{dir: dir, t0: time.Now(), over: map[string]bool{},
		behave: map[string]string{"db": "obeys", "stub1": "ignores", "stub2": "ignores", "lost": "gone"}}
}

// TestOrder is the drain's order on each execution: TERM; then KILL only once its own grace
// has passed; every execution at once; nothing sent to one that is not running.
func TestOrder(t *testing.T) {
	dir, f := setup(t)
	var out bytes.Buffer
	t0 := time.Now()
	rc := Run(Options{Dir: dir, Sandbox: f, Out: &out, AfterKill: time.Second})
	took := time.Since(t0)
	if rc != 0 {
		t.Fatalf("Run = %d, want 0\n%s", rc, out.String())
	}
	if s := f.signals("db"); len(s) != 1 || s[0].sig != "TERM" {
		t.Errorf("db (obeys TERM): sent %v, want TERM only", s)
	}
	for _, id := range []string{"stub1", "stub2"} {
		s := f.signals(id)
		if len(s) != 2 || s[0].sig != "TERM" || s[1].sig != "KILL" {
			t.Fatalf("%s (ignores TERM): sent %v, want TERM then KILL", id, s)
		}
		if gap := s[1].at - s[0].at; gap < 400*time.Millisecond || gap > 1100*time.Millisecond {
			t.Errorf("%s: KILL %s after TERM, want at its grace of 400ms", id, gap)
		}
	}
	for _, id := range []string{"prep", "done", "old", "lost"} {
		if s := f.signals(id); len(s) != 0 {
			t.Errorf("%s: sent %v, want nothing", id, s)
		}
	}
	// In parallel: the two 400 ms graces and db's stop overlap. One after another would be
	// at least 900 ms.
	if took > 850*time.Millisecond {
		t.Errorf("drain took %s: the stops did not run at once", took)
	}
	for _, want := range []string{"db (workload w-db): stopped in", "stub1 (workload w-stub1): killed after its grace of 400ms",
		"lost (workload w-lost): not running", "1 stopped, 2 killed after their grace, 1 already gone, 0 did not end"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}
}

// TestRefusesBesideAgent is 2.1.4 at the unit's level: while the agent's lock is held, drain
// refuses and sends nothing.
func TestRefusesBesideAgent(t *testing.T) {
	dir, f := setup(t)
	d, err := state.Open(dir, "test-machine") // what a live agent holds for its whole life
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	var out bytes.Buffer
	if rc := Run(Options{Dir: dir, Sandbox: f, Out: &out}); rc != 1 {
		t.Errorf("Run beside a live agent = %d, want 1", rc)
	}
	if len(f.sent) != 0 {
		t.Errorf("sent %v beside a live agent, want nothing", f.sent)
	}
	if !strings.Contains(out.String(), "refusing: another process holds the lock") {
		t.Errorf("output: %s", out.String())
	}
}

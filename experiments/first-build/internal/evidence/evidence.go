// Package evidence is the observed store: what nodes report about the executions they hold,
// kept in memory, never in the log (plans/stage2.md, "Evidence"). Controllers decide from it;
// only their decisions are written.
//
// Which reports count is in count.go. This file keeps what counted.
package evidence

import (
	"fmt"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

// Health states.
const (
	Ready    = "ready"
	NotReady = "not ready"
	Unknown  = "unknown"
)

// Health is an instance's readiness now, with its source and age. A counted report older than
// FreshFor reads Unknown: the control plane never extrapolates.
type Health struct {
	State      string
	Generation int64
	Node       string
	Session    nodeproto.SessionNo
	Seq        uint64
	Age        time.Duration // since the control plane sent the tick the report echoes
	Exec       nodeproto.Execution
	// Stale: the last counted report passed FreshFor with none after it. State is Unknown;
	// Exec is what that report said, which judges nothing now.
	Stale bool
	// StaleAt is when the report goes stale if no fresher one is counted first. Zero when
	// it is stale already.
	StaleAt time.Time
}

// End is the first counted end of one execution: an exit, a pull failure, a stop, or its loss
// from a full inventory. Events count once, fresh or not.
type End struct {
	Generation int64
	Lost       bool // missing from a full inventory of the node it was placed on
	// Dropped: lost from an agent that had acknowledged a set carrying this generation, not at
	// a first join or takeover. The node did not restart, so the execution failed.
	Dropped bool
	// Restarted: lost because the node booted again (a new boot in its Hello).
	Restarted bool
	Exec      nodeproto.Execution
	Node      string
	Session   nodeproto.SessionNo
	Seq       uint64
}

// Late is a report kept for explain that counted for nothing, or only toward stopping.
type Late struct {
	Code       string // E0103 | E0104 | E0105
	Node       string
	Session    nodeproto.SessionNo
	Seq        uint64
	Generation int64
	State      string
	At         time.Time
}

// lateKept is how many late reports are kept per instance.
const lateKept = 16

type rec struct {
	gen    int64 // the generation the counted report and the end are about
	node   string
	sess   nodeproto.SessionNo
	seq    uint64
	exec   nodeproto.Execution
	tickAt time.Time // when the echoed tick was sent (monotonic)
	has    bool
	end    *End
	ready  bool   // as last counted fresh, for flips
	key    string // what a controller may decide from, as last counted fresh (execKey)
	// stale: the counted report passed FreshFor with none after it. It is set by the timer,
	// which also tells the controllers (ADR 0030: a report going stale is a change that is
	// delivered, not something a controller finds out by reading the clock).
	stale bool
	timer *time.Timer
}

// Change is one change of state that a report showed (ADR 0030): what invokes a controller
// that declared the observation. A report that repeats what the last one said is not one.
type Change struct {
	// Observation is what changed: "instance.readiness" (an instance's readiness, state or
	// execution), "instance.execution" (an execution's first counted end), "volume.state", or
	// a backup's (backups.go): "volume.backup" (a run's state) and "store.backup" (the store's
	// own backup.last).
	Observation string
	// Stale: the change is that the last counted report, the one named here, passed FreshFor
	// with none after it: the instance's readiness now reads unknown.
	Stale    bool
	Instance ident.ID // zero for a volume's change
	Volume   ident.ID // zero for an instance's change
	Node     string
	Session  nodeproto.SessionNo
	Seq      uint64
}

// execKey is what a controller may decide from in a counted fresh report, without the
// figures that grow with time: the state, the readiness, each port's check, what it listens
// on, how it ended, and how many children were killed for memory. Two reports with one key
// say the same thing. How long an instance has been up or ready is read at a due time, from
// whatever report is current then.
func execKey(e nodeproto.Execution) string {
	exit := ""
	if e.Exit != nil {
		exit = fmt.Sprintf("%d/%v/%d/%v", e.Exit.Code, e.Exit.OOMKilled, e.Exit.Signal, e.Exit.LostStatus)
	}
	return fmt.Sprintf("%s|%v|%v|%v|%v|%s|%d|%s|%s|%s|%q|%q", e.State, e.Ready, e.EverReady, e.PortsAccepting, e.Listening, exit, e.OOMKills,
		e.PullError, e.StartError, e.VolumeMissing, e.FilePath, e.FileError)
}

// Store holds the counted evidence per instance.
type Store struct {
	t timing.Settings
	c *runclock.Clock

	mu    sync.Mutex
	recs  map[ident.ID]*rec
	late  map[ident.ID][]Late
	flips map[ident.ID][]time.Time
	// vols is each node's last reported volumes, by volume.
	vols map[string]map[ident.ID]nodeproto.VolumeReport
	// runs is each node's last reported backup and restore runs, by run (backups.go).
	runs map[string]map[ident.ID]nodeproto.BackupRun
	// storeBackup is what was last read of the store's own backup.last, and raw its bytes.
	storeBackup StoreBackup
	storeRaw    string
	asks        askState // the asks of a backup now (asks.go)
	// OnChange is called, outside the lock, with each change of state a report showed.
	OnChange func(Change)
}

func New(t timing.Settings, c *runclock.Clock) *Store {
	return &Store{t: t, c: c, recs: map[ident.ID]*rec{}, late: map[ident.ID][]Late{}, flips: map[ident.ID][]time.Time{}}
}

// Health gives the instance's readiness at generation gen, now. A report about another
// generation, or none, reads Unknown, and so does one older than FreshFor.
func (s *Store) Health(instance ident.ID, gen int64) Health {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.recs[instance]
	if r == nil || !r.has || r.gen != gen {
		return Health{State: Unknown, Generation: gen}
	}
	h := Health{Generation: r.gen, Node: r.node, Session: r.sess, Seq: r.seq, Age: time.Since(r.tickAt), Exec: r.exec}
	switch {
	case r.stale:
		h.State, h.Stale = Unknown, true
	case r.exec.State == "running" && r.exec.Ready:
		h.State, h.StaleAt = Ready, r.tickAt.Add(s.t.Fresh)
	default:
		h.State, h.StaleAt = NotReady, r.tickAt.Add(s.t.Fresh)
	}
	return h
}

// Ended gives the first counted end of the instance's execution at generation gen.
func (s *Store) Ended(instance ident.ID, gen int64) (End, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.recs[instance]
	if r == nil || r.end == nil || r.end.Generation != gen {
		return End{}, false
	}
	return *r.end, true
}

// Output gives the instance's last output lines as the node reported them: from the last
// counted report if it has any, else from the last counted end. Any generation.
func (s *Store) Output(instance ident.ID) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	r := s.recs[instance]
	switch {
	case r == nil:
		return nil
	case r.has && len(r.exec.Output) > 0:
		return append([]string(nil), r.exec.Output...)
	case r.end != nil:
		return append([]string(nil), r.end.Exec.Output...)
	}
	return nil
}

// Late lists the instance's late reports, oldest first.
func (s *Store) Late(instance ident.ID) []Late {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]Late(nil), s.late[instance]...)
}

// Flips counts the instance's counted readiness changes within window.
func (s *Store) Flips(instance ident.ID, window time.Duration) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, t := range s.flips[instance] {
		if time.Since(t) <= window {
			n++
		}
	}
	return n
}

// StaleAt is the moment a counted fresh report goes stale, if no fresher one is counted first.
type StaleAt struct {
	Instance ident.ID
	Node     string
	Session  nodeproto.SessionNo
	Seq      uint64
	At       time.Time
}

// Staleness lists, for every instance with a fresh report, when that report goes stale. Each
// is a moment the controllers that read the report are invoked at, unless the node reports
// before.
func (s *Store) Staleness() []StaleAt {
	s.mu.Lock()
	defer s.mu.Unlock()
	var out []StaleAt
	for id, r := range s.recs {
		if r.has && !r.stale {
			out = append(out, StaleAt{Instance: id, Node: r.node, Session: r.sess, Seq: r.seq, At: r.tickAt.Add(s.t.Fresh)})
		}
	}
	return out
}

// fresh marks r's report as counted fresh at tickAt and sets the moment it goes stale. The
// caller holds the lock.
func (s *Store) fresh(inst ident.ID, r *rec, tickAt time.Time) {
	r.stale = false
	if r.timer != nil {
		r.timer.Stop()
	}
	r.timer = time.AfterFunc(time.Until(tickAt.Add(s.t.Fresh))+time.Millisecond, func() { s.goStale(inst, r, tickAt) })
}

// goStale runs when a counted report passes FreshFor. If no fresher report was counted, the
// instance's readiness reads unknown from now on, and the controllers that read it are told.
func (s *Store) goStale(inst ident.ID, r *rec, tickAt time.Time) {
	s.mu.Lock()
	if s.recs[inst] != r || !r.has || r.stale || !r.tickAt.Equal(tickAt) {
		s.mu.Unlock()
		return
	}
	r.stale = true
	c := Change{Observation: "instance.readiness", Instance: inst, Node: r.node, Session: r.sess, Seq: r.seq, Stale: true}
	s.mu.Unlock()
	s.changed([]Change{c})
}

func (s *Store) changed(cs []Change) {
	if s.OnChange == nil {
		return
	}
	for _, c := range cs {
		s.OnChange(c)
	}
}

func (s *Store) addLate(id ident.ID, l Late) {
	ls := append(s.late[id], l)
	if len(ls) > lateKept {
		ls = ls[len(ls)-lateKept:]
	}
	s.late[id] = ls
}

// NotAccepting lists the declared ports the node reported as not accepting connections in an
// execution: what R0105 names.
func NotAccepting(x nodeproto.Execution) []int {
	var out []int
	for _, p := range x.PortsAccepting {
		if !p.Accepting {
			out = append(out, p.Port)
		}
	}
	return out
}

// IPv4Only lists the declared ports the node reported as accepting at the instance's IPv4
// address and not at its IPv6 one: what R0110 names.
func IPv4Only(x nodeproto.Execution) []int {
	var out []int
	for _, p := range x.PortsAccepting {
		if !p.Accepting && p.IPv4Accepting {
			out = append(out, p.Port)
		}
	}
	return out
}

// SetVolumes keeps a node's last reported volumes. A volume whose state differs from the last
// report's, or that the node no longer reports, is a change.
func (s *Store) SetVolumes(node string, sess nodeproto.SessionNo, seq uint64, vs []nodeproto.VolumeReport) {
	m := map[ident.ID]nodeproto.VolumeReport{}
	for _, v := range vs {
		m[v.Volume] = v
	}
	var changed []Change
	s.mu.Lock()
	if s.vols == nil {
		s.vols = map[string]map[ident.ID]nodeproto.VolumeReport{}
	}
	old := s.vols[node]
	for id, v := range m {
		if o, ok := old[id]; !ok || o.State != v.State {
			changed = append(changed, Change{Observation: "volume.state", Volume: id, Node: node, Session: sess, Seq: seq})
		}
	}
	for id := range old {
		if _, ok := m[id]; !ok {
			changed = append(changed, Change{Observation: "volume.state", Volume: id, Node: node, Session: sess, Seq: seq})
		}
	}
	s.vols[node] = m
	s.mu.Unlock()
	s.changed(changed)
}

// Volume is a volume's state as its node last reported it: "" when it has not.
func (s *Store) Volume(node string, volume ident.ID) nodeproto.VolumeReport {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.vols[node][volume]
}

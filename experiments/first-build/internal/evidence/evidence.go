// Package evidence is the observed store: what nodes report about the executions they hold,
// kept in memory, never in the log (plans/stage2.md, "Evidence"). Controllers decide from it;
// only their decisions are written.
//
// Which reports count is in count.go. This file keeps what counted.
package evidence

import (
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
	ready  bool // as last counted fresh, for flips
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
	// OnChange is called, outside the lock, with each instance whose evidence changed.
	OnChange func(instance ident.ID)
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
	case h.Age > s.t.Fresh:
		h.State = Unknown
	case r.exec.State == "running" && r.exec.Ready:
		h.State = Ready
	default:
		h.State = NotReady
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

func (s *Store) changed(ids []ident.ID) {
	if s.OnChange == nil {
		return
	}
	for _, id := range ids {
		s.OnChange(id)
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

// SetVolumes keeps a node's last reported volumes.
func (s *Store) SetVolumes(node string, vs []nodeproto.VolumeReport) {
	m := map[ident.ID]nodeproto.VolumeReport{}
	for _, v := range vs {
		m[v.Volume] = v
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.vols == nil {
		s.vols = map[string]map[ident.ID]nodeproto.VolumeReport{}
	}
	s.vols[node] = m
}

// Volume is a volume's state as its node last reported it: "" when it has not.
func (s *Store) Volume(node string, volume ident.ID) nodeproto.VolumeReport {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.vols[node][volume]
}

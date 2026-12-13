package controllers

import (
	"slices"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
)

// A silent node (plans/second-node.md, slice P; R0117). A node is silent while no connection
// of its session is open, and its session expires at the registry's deadline: the later of its
// last hearing plus Expiry and the last resume, or the start, plus the grace. The registry keeps
// that deadline to itself. It says which nodes have a connection open (PlaceableFor) and calls
// SessionsChanged when one opens or closes, outside its lock. So the controllers keep, for each
// node they see go, when they saw its connection close, and take its session to expire at the
// later of that plus Expiry and the last resume plus the grace. That is never before the
// registry's deadline. It is later by up to Silence when the connection was closed for silence,
// since the node was last heard that long before the close; a connection the agent closed was
// heard at its close. A node not heard since this control plane started is taken as silent
// since the start, with the grace as its deadline, as the registry takes it.
//
// Nothing is written: this is what this run observes, as reports are, and a restart starts it
// again. When a node's session expires, a timer invokes the controllers that read the node's
// silence, as a report of the node.session observation: no due time is registered for it.

// silence is what the controllers know of one node's silence.
type silence struct {
	silent bool // no connection of the node's session is open
	// since is when its connection was seen to close, or this control plane's start when the
	// node has not been heard since; seen says which.
	since time.Time
	seen  bool
	// until is when its session expires, on the cluster's running clock.
	until runclock.Running
}

// expired says whether the node is silent and its session has expired at the running time now.
func (s silence) expired(now runclock.Running) bool { return s.silent && now >= s.until }

type goneNode struct {
	run       runclock.Running // the cluster's running time when its connection was seen to close
	wall      time.Time
	seen      bool // false: not heard since this control plane started
	announced bool // the expiry has invoked the readers
}

// silences is the controllers' record of the nodes that went.
type silences struct {
	mu    sync.Mutex
	open  map[string]bool // the nodes with a connection open at the last look
	gone  map[string]*goneNode
	timer *time.Timer
}

// untilLocked is when a gone node's session expires, on the cluster's running clock.
func (c *Controllers) untilLocked(g *goneNode) runclock.Running {
	d := c.lastResume() + runclock.Running(c.o.Timing.Grace())
	if g.seen {
		d = max(d, g.run+runclock.Running(c.o.Timing.Expiry))
	}
	return d
}

// silenceKey is the observation key of one node's silence.
func silenceKey(node string) string { return "s:" + node }

// trackSessions compares the nodes with a connection open now with those at the last look, and
// invokes the readers of each node that went or came back.
func (c *Controllers) trackSessions() {
	if c.o.Sessions == nil {
		return
	}
	now := c.o.Sessions.PlaceableFor("")
	run, wall := c.running(), time.Now()
	s := &c.silent
	s.mu.Lock()
	if s.open == nil {
		s.open, s.gone = map[string]bool{}, map[string]*goneNode{}
	}
	var moved []string
	cur := map[string]bool{}
	for _, n := range now {
		cur[n] = true
		if _, ok := s.gone[n]; ok {
			delete(s.gone, n)
			moved = append(moved, n)
		}
	}
	for n := range s.open {
		if !cur[n] {
			if _, ok := s.gone[n]; !ok {
				s.gone[n] = &goneNode{run: run, wall: wall, seen: true}
			}
			moved = append(moved, n)
		}
	}
	s.open = cur
	c.armLocked()
	s.mu.Unlock()
	for _, n := range moved {
		c.observed(silenceKey(n), entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session", Node: n})
	}
}

// silenceOf is what the controllers know of node's silence now. A node with no connection open
// that they did not see go is recorded at its first reading: as gone now if it was heard since
// the start (its close was not seen, so now is no earlier than it), and as silent since the
// start otherwise. An evaluation for explain or a what-if reads the same and records nothing
// (peek).
func (c *Controllers) silenceOf(node string) silence { return c.readSilence(node, true) }

func (c *Controllers) peekSilence(node string) silence { return c.readSilence(node, false) }

func (c *Controllers) readSilence(node string, record bool) silence {
	if c.o.Sessions == nil || slices.Contains(c.o.Sessions.PlaceableFor(""), node) {
		return silence{}
	}
	heard := c.o.Sessions.Heard(node)
	s := &c.silent
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.open == nil {
		s.open, s.gone = map[string]bool{}, map[string]*goneNode{}
	}
	g := s.gone[node]
	if g == nil {
		g = &goneNode{run: c.running(), wall: time.Now(), seen: true}
		if !heard {
			g = &goneNode{wall: c.started}
		}
		if record {
			s.gone[node] = g
			c.armLocked()
		}
	}
	return silence{silent: true, since: g.wall, seen: g.seen, until: c.untilLocked(g)}
}

// armLocked sets the timer for the earliest expiry not yet announced.
func (c *Controllers) armLocked() {
	s := &c.silent
	var next runclock.Running
	found := false
	for _, g := range s.gone {
		if g.announced {
			continue
		}
		if u := c.untilLocked(g); !found || u < next {
			next, found = u, true
		}
	}
	if s.timer != nil {
		s.timer.Stop()
		s.timer = nil
	}
	if !found {
		return
	}
	// A little after the deadline, so the reader that runs then reads it as passed.
	wait := time.Duration(next-c.running()) + 25*time.Millisecond
	s.timer = time.AfterFunc(max(wait, 0), c.expire)
}

// expire invokes the readers of each node whose session has expired, once, and sets the timer
// for the next.
func (c *Controllers) expire() {
	if c.ctx == nil || c.ctx.Err() != nil {
		return
	}
	now := c.running()
	s := &c.silent
	s.mu.Lock()
	var due []string
	for n, g := range s.gone {
		if !g.announced && c.untilLocked(g) <= now {
			g.announced = true
			due = append(due, n)
		}
	}
	c.armLocked()
	s.mu.Unlock()
	for _, n := range due {
		c.observed(silenceKey(n), entry.Trigger{Kind: entry.TriggerReport, Observation: "node.session", Node: n})
	}
}

// silent is node's silence as the controller's function reads it: an observation of
// node.session, so that the node going, coming back or its session expiring invokes the
// controller again. Under a what-if it is read once and the hypothesis is laid over it.
func (in *invocation) silent(node string) silence {
	in.observe("node.session", silenceKey(node))
	read := in.c.silenceOf
	if in.dry != nil {
		read = in.c.peekSilence
	}
	var s silence
	if in.reading != nil {
		s = in.reading.silence(node, read)
	} else {
		s = read(node)
	}
	if in.hyp != nil {
		return in.hyp.silence(node, s, in.wallNow(), in.running())
	}
	return s
}

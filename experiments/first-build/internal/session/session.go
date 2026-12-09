// Package session is the session registry: it opens node sessions, numbers them, records each
// node's agent incarnation as a decision, expires sessions on the running clock, and runs each
// connection's loop (plans/stage2.md, "Sessions" and "The long-pause rule").
//
// What is written: one node_session decision at a node's first join, and one when a new
// incarnation takes the node over after the old session expired. Nothing else, and nothing at
// expiry. Session numbers, last-heard times and the open connections live in memory.
package session

import (
	"context"
	"fmt"
	"net/netip"
	"slices"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// helloWithin is how long an agent has to send its Hello after the upgrade.
const helloWithin = 5 * time.Second

// ticksKept is how many Ping send times a session keeps, to age the reports that echo them.
const ticksKept = 64

// replacedKept is how many replaced incarnations a node_session keeps.
const replacedKept = 8

type Options struct {
	Timing   timing.Settings
	Clock    *runclock.Clock
	Store    store.Store
	Admit    *admission.Admitter
	Evidence *evidence.Store
	Budget   store.Budget
	Logf     func(format string, args ...any)
	// OnPlaceable is called, outside the registry's lock, when a node's connection opens or
	// closes, so the controllers can place what waited for a node.
	OnPlaceable func()
	// Keys reads a recorded version of a secret: the certificate keys sent to gateway nodes,
	// and every field of each secret an instance on the node runs. Without it, no certificate
	// is sent, and an instance that names a secret is sent an error in place of its values.
	Keys interface {
		ReadVersion(ctx context.Context, tenant, name string, n int64) ([]byte, error)
		ReadFields(ctx context.Context, tenant, name string, n int64) (map[string][]byte, error)
	}
}

// Registry holds every node's session state.
type Registry struct {
	o    Options
	k    view.Kinds
	gen  uint64
	term uint64
	ctx  context.Context

	mu      sync.Mutex
	nodes   map[string]*node
	counter uint64
	started bool
	cluster int          // the cluster version, read at Start; the handshake refuses releases below it minus one
	prefix  netip.Prefix // the cluster's /48, from the root tenant's identity
}

type instGen struct {
	id  ident.ID
	gen int64
}

type node struct {
	name string
	open sync.Mutex // one session opening at a time per node

	// Guarded by Registry.mu.
	heard    runclock.Running
	heardSet bool
	cur      *conn
	refusals int
	hello    helloFacts                // from the current session's Hello
	inc      ident.ID                  // the incarnation the told set is about
	told     map[instGen]bool          // assignments the incarnation acknowledged, across its sessions
	gateways []nodeproto.GatewayReport // the last report's, held in memory only
	// withheld is each route the last assignment left out because the node's agent does not
	// say it enforces sign-in, and signInNote why a gateway's sign-in was not sent, if it was not.
	withheld   []string
	signInNote string
}

// helloFacts are what the current session's Hello said about the node, for `node` and placement.
type helloFacts struct {
	key     string // the key's fingerprint
	run     ident.ID
	classes []string
	runtime string
	address string
	// capability is the Hello's: nodeproto.CapabilitySignIn or more says the agent enforces a
	// route's who. Below it, the node is sent no signed-in route (serve.go, assign).
	capability int
}

type tick struct {
	n  uint64
	at time.Time
}

type conn struct {
	nc   *nodeproto.Conn
	sess nodeproto.SessionNo
	inc  ident.ID
	run  ident.ID
	kick chan struct{}
	done chan struct{}

	// Guarded by Registry.mu.
	closed  bool
	ticks   []tick
	lastSeq uint64
	version uint64
	sentAt  map[instGen]uint64 // the first assign version that carried it
	lastSet string
}

func New(o Options) *Registry {
	if o.Logf == nil {
		o.Logf = func(string, ...any) {}
	}
	return &Registry{o: o, nodes: map[string]*node{}}
}

// Start loads the recorded nodes. Each starts awaiting its agent, with a deadline of the start
// plus Grace, by the long-pause rule. It runs after admission seeded the store.
func (r *Registry) Start(ctx context.Context) error {
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	if r.k, err = view.LoadKinds(v); err != nil {
		return err
	}
	recs, err := view.NodeSessions(v, r.k)
	if err != nil {
		return err
	}
	cluster, err := v.ClusterVersion()
	if err != nil {
		return err
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return err
	}
	st := r.o.Store.Status()
	r.mu.Lock()
	r.cluster = cluster
	r.prefix = netaddr.Prefix(root.ID)
	defer r.mu.Unlock()
	r.gen, r.term = uint64(st.Generation), st.Term
	for _, ns := range recs {
		if !ns.Removed {
			r.nodeLocked(ns.Object.Name)
		}
	}
	r.ctx = ctx
	r.started = true
	return nil
}

func (r *Registry) nodeLocked(name string) *node {
	n := r.nodes[name]
	if n == nil {
		n = &node{name: name, told: map[instGen]bool{}}
		r.nodes[name] = n
	}
	return n
}

// deadlineLocked is when the node's current session expires, on the running clock: the later
// of last heard plus Expiry and the last resume (or start) plus Grace.
func (r *Registry) deadlineLocked(n *node) runclock.Running {
	resume, _ := r.o.Clock.LastResume()
	d := resume + runclock.Running(r.o.Timing.Grace())
	if n.heardSet {
		d = max(d, n.heard+runclock.Running(r.o.Timing.Expiry))
	}
	return d
}

// Placeable lists the nodes whose current session has an open connection, by name.
func (r *Registry) Placeable() []string { return r.PlaceableFor("") }

// PlaceableFor lists the placeable nodes that run an isolation class, by name. An empty class
// is any.
func (r *Registry) PlaceableFor(class string) []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	var out []string
	for name, n := range r.nodes {
		if n.cur != nil && !n.cur.closed && (class == "" || slices.Contains(n.hello.classes, class)) {
			out = append(out, name)
		}
	}
	slices.Sort(out)
	return out
}

// Prefix is the cluster's /48, known once Start has run.
func (r *Registry) Prefix() netip.Prefix {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.prefix
}

// Kick asks every open connection to send its assignment set again if it changed.
func (r *Registry) Kick() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, n := range r.nodes {
		if c := n.cur; c != nil && !c.closed {
			select {
			case c.kick <- struct{}{}:
			default:
			}
		}
	}
}

// Info is a node as `nextgen node` shows it.
type Info struct {
	Name        string   `json:"name"`
	Incarnation string   `json:"incarnation"`
	Agent       string   `json:"agent"`
	Session     string   `json:"session"` // the open session; empty when none is open
	Refusals    int      `json:"refusals"`
	ExpiresInMs int64    `json:"expires_in_ms"` // until the current session expires; 0 once expired
	Replaced    []string `json:"replaced"`
	Index       string   `json:"index"`   // where the incarnation was recorded
	Key         string   `json:"key"`     // the recorded key's fingerprint
	Removed     bool     `json:"removed"` // node remove ended the record
	// From the current session's Hello, since the control plane started.
	Run     string   `json:"run"`
	Classes []string `json:"classes"`
	Runtime string   `json:"runtime"`
	Address string   `json:"address"`
	// Gateways is each gateway the node last reported, as "NAME served" or "NAME refused: why".
	Gateways []string `json:"gateways"`
	// Withheld is each route the node is not sent, and why: a signed-in route on a node whose
	// agent does not support sign-in. Such a route is not served there.
	Withheld []string `json:"withheld"`
}

// Node gives one node's info. ok is false for a node the control plane has never heard of.
func (r *Registry) Node(ctx context.Context, name string) (Info, bool, error) {
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		return Info{}, false, err
	}
	ns, rec, err := view.ReadNodeSession(v, r.k, name)
	v.Close()
	if err != nil {
		return Info{}, false, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	n := r.nodes[name]
	if !rec && n == nil {
		return Info{}, false, nil
	}
	in := Info{Name: name, Replaced: []string{}, Classes: []string{}, Gateways: []string{}, Withheld: []string{}}
	if rec {
		in.Incarnation, in.Agent, in.Replaced, in.Index = ns.Incarnation.String(), ns.Agent, ns.Replaced, ns.Object.Index.String()
		in.Key, in.Removed = ns.Key, ns.Removed
		if in.Replaced == nil {
			in.Replaced = []string{}
		}
	}
	if n != nil {
		in.Refusals = n.refusals
		for _, g := range n.gateways {
			line := g.Name + " " + g.State
			if g.Error != "" {
				line += ": " + g.Error
			}
			in.Gateways = append(in.Gateways, line)
		}
		in.Withheld = append(in.Withheld, n.withheld...)
		if !n.hello.run.IsZero() {
			in.Run, in.Classes, in.Runtime, in.Address = n.hello.run.String(), slices.Clone(n.hello.classes), n.hello.runtime, n.hello.address
		}
		if n.cur != nil && !n.cur.closed {
			in.Session = n.cur.sess.String()
		}
		if left := r.deadlineLocked(n) - r.o.Clock.Now(); left > 0 {
			in.ExpiresInMs = time.Duration(left).Milliseconds()
		}
	}
	return in, true, nil
}

// Open counts the sessions with an open connection.
func (r *Registry) Open() int { return len(r.Placeable()) }

func (r *Registry) placeableChanged() {
	if r.o.OnPlaceable != nil {
		r.o.OnPlaceable()
	}
}

func (r *Registry) logf(format string, args ...any) { r.o.Logf(format, args...) }

func secs(d time.Duration) string { return fmt.Sprintf("%.1f s", d.Seconds()) }

// EnforcesSignIn says whether a node's agent enforces sign-in. known is false for a node with
// no session since the control plane started: nothing is known of its agent, and it is sent
// nothing. With known true and enforces false, the node is sent no signed-in route.
func (r *Registry) EnforcesSignIn(node string) (known, enforces bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := r.nodes[node]
	if n == nil || n.cur == nil {
		return false, false
	}
	return true, n.hello.capability >= nodeproto.CapabilitySignIn
}

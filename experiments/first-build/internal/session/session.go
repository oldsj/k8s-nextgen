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
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// helloWithin is how long an agent has to send its Hello after the upgrade.
const helloWithin = 5 * time.Second

// maxRemovedProofs is how many removed nodes' agents may be proving their key at once
// (TellRemoved).
const maxRemovedProofs = 4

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
	// OnFramed is called, outside the registry's lock, with each instance whose files a node's
	// assignment set began or stopped withholding for the frame (files.go), so the diagnoses
	// controller opens or ends R0115.
	OnFramed func(insts []ident.ID)
	// Keys reads a recorded version of a secret: the certificate keys sent to gateway nodes,
	// and every field of each secret an instance on the node runs. Without it, no certificate
	// is sent, and an instance that names a secret is sent an error in place of its values.
	// Restored is when `nextgen restore` put the store in place (zero if it never did),
	// RestoredIndex the backup's last revision, and NodesLost the nodes the owner gave as lost
	// with their machines. Start ends the record of such a node while it is still the
	// backup's, exactly as `node remove` does: its incarnation and key end, and a node enrols
	// under the name only as a first join. The restore left the node's token out of the token
	// file, so the old agent is refused before it reaches the registry. Only the owner can
	// know a machine is gone, so no node is taken as lost without being named.
	Restored      time.Time
	RestoredIndex rev.Index
	NodesLost     []string
	Keys          interface {
		ReadVersion(ctx context.Context, tenant, name string, n int64) ([]byte, error)
		ReadFields(ctx context.Context, tenant, name string, n int64) (map[string][]byte, error)
	}
	// BackupKey is a volume's repository key and its identifier, sent with each backup order
	// (backups.go). Nil sends the order with neither: the secret file offers no way yet to
	// derive it (secrets.BackupRepoKey takes the root key, which the file does not give out).
	BackupKey func(tenantPath, volume string) (key []byte, keyID string, err error)
}

// Registry holds every node's session state.
type Registry struct {
	o    Options
	k    view.Kinds
	gen  uint64
	term uint64
	ctx  context.Context

	removedProofs atomic.Int32 // TellRemoved calls in hand

	// Output reads (output.go), for status: requests sent, and the bytes of output held now
	// and at most in parts waiting for their callers.
	outReqs, outHeld, outPeak atomic.Int64

	mu      sync.Mutex
	nodes   map[string]*node
	counter uint64
	started bool
	cluster int          // the cluster version, read at Start; the handshake refuses releases below it minus one
	prefix  netip.Prefix // the cluster's /48, from the root tenant's identity
	startAt time.Time    // when Start ran, for `node`
	// framed is each instance whose files its node's last assignment set withheld because the
	// set would pass one frame (files.go), held in memory only.
	framed map[ident.ID]Framed
	// pathless is each instance its node's last assignment set recorded as needing a node it
	// has no path to (path.go), held in memory only.
	pathless map[ident.ID]Pathless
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
	// filed is each instance generation whose declared files a set sent to this incarnation
	// carried: when a set must withhold files, these keep theirs (files.go, fitFrame).
	filed map[instGen]bool
	// seen is when the recorded key was last seen live, by the wall clock (token times are wall
	// clock): set at each welcome, whose key is then the recorded one, at each frame on the
	// current connection, and at that connection's end from the agent's side. A silent
	// connection's end does not set it. Before any of these, the control plane's start
	// (Registry.startAt) stands for it. Held in memory only (plans/node-link.md, decision 8 A),
	// so a restart moves it to the restart.
	seen time.Time
	// backupSaid is each backup run whose order was withheld and said so in the log, while
	// the run is ordered (backups.go), so it is said once.
	backupSaid map[ident.ID]bool
	// peers are the nodes the last set built for the node named as its peers, and meshNote why
	// something its Hello published was recorded as none (path.go): for `node`.
	peers    []string
	meshNote string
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
	// protocol is the version negotiated for the session: below nodeproto.PathSince the node
	// has no path to any other, whatever its record holds (path.go).
	protocol int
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
	// token is the SHA-256 of the bearer token the connection was made with.
	token [32]byte
	kick  chan struct{}
	done  chan struct{}
	// protocol is the version negotiated for the session: below nodeproto.OutputSince the
	// node is sent no output request.
	protocol int
	// inline is each stored content the last set built for a session below
	// nodeproto.FileDigestSince carried, at most one frame's bytes (files.go, inlineFiles). Only
	// the writer's goroutine uses it.
	inline map[fileKey][]byte

	// Guarded by Registry.mu.
	closed  bool
	reqs    map[uint64]chan nodeproto.Output // output requests in flight (output.go)
	callers map[string]int                   // of them, how many each caller holds
	lastReq uint64
	ticks   []tick
	lastSeq uint64
	version uint64
	sentAt  map[instGen]uint64 // the first assign version that carried it
	lastSet string
	// files is, for each instance of the last set sent, the contents it was sent by digest:
	// the only ones a FileRequest is answered for (files.go, fileRequest).
	files map[ident.ID]sentFiles
}

func New(o Options) *Registry {
	if o.Logf == nil {
		o.Logf = func(string, ...any) {}
	}
	return &Registry{o: o, nodes: map[string]*node{}, framed: map[ident.ID]Framed{}, pathless: map[ident.ID]Pathless{}}
}

// Start loads the recorded nodes, then ends the record of each node given as lost at a
// restore. It runs after admission seeded the store and enrolment matched the token file.
func (r *Registry) Start(ctx context.Context) error {
	lost, err := r.load(ctx)
	if err != nil {
		return err
	}
	for _, name := range lost {
		by := "the restore of " + r.o.Restored.UTC().Format(time.RFC3339) + ", where its owner gave it as lost"
		if _, err := r.Remove(ctx, name, by); err != nil {
			return fmt.Errorf("node %s was given as lost at the restore, and its record could not be ended: %w", name, err)
		}
	}
	return nil
}

// load loads the recorded nodes. Each starts awaiting its agent, with a deadline of the start
// plus Grace, by the long-pause rule. It returns the nodes given as lost at a restore whose
// record is still the backup's.
func (r *Registry) load(ctx context.Context) (lost []string, err error) {
	st := r.o.Store.Status() // a read of its own, so before the view is opened
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	if r.k, err = view.LoadKinds(v); err != nil {
		return nil, err
	}
	recs, err := view.NodeSessions(v, r.k)
	if err != nil {
		return nil, err
	}
	cluster, err := v.ClusterVersion()
	if err != nil {
		return nil, err
	}
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	r.mu.Lock()
	r.cluster = cluster
	r.prefix = netaddr.Prefix(root.ID)
	defer r.mu.Unlock()
	r.gen, r.term = uint64(st.Generation), st.Term
	for _, ns := range recs {
		if !ns.Removed {
			n := r.nodeLocked(ns.Object.Name)
			// Lost at the restore, and the record is still the backup's. A record written
			// since is a node enrolled after the restore, and is left alone.
			if !r.o.Restored.IsZero() && slices.Contains(r.o.NodesLost, n.name) && ns.Object.Index.Compare(r.o.RestoredIndex) <= 0 {
				lost = append(lost, n.name)
			}
		}
	}
	r.startAt = time.Now()
	r.ctx = ctx
	r.started = true
	return lost, nil
}

func (r *Registry) nodeLocked(name string) *node {
	n := r.nodes[name]
	if n == nil {
		n = &node{name: name, told: map[instGen]bool{}, filed: map[instGen]bool{}}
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
	// SessionNote says what is known of the node's session when none has opened since this
	// control plane started: nothing observed before the start is shown as if it held now.
	SessionNote string `json:"session_note"`
	// The path between nodes (release 12): the key and endpoint the record holds, the protocol
	// of the current session's Hello (0 when none since the control plane started), why the
	// node has no path if it has none, why something its Hello published was recorded as none,
	// and the peers the last set built for it named.
	MeshKey      string   `json:"mesh_key"`
	MeshEndpoint string   `json:"mesh_endpoint"`
	Protocol     int      `json:"protocol"`
	PathNote     string   `json:"path_note"`
	MeshNote     string   `json:"mesh_note"`
	Peers        []string `json:"peers"`
}

// Heard says whether a node has opened a session since this control plane started.
func (r *Registry) Heard(node string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	n := r.nodes[node]
	return n != nil && n.heardSet
}

// Node gives one node's info. ok is false for a node the control plane has never heard of.
func (r *Registry) Node(ctx context.Context, name string) (Info, bool, error) {
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		return Info{}, false, err
	}
	ns, rec, err := view.ReadNodeSession(v, r.k, name)
	ns = ns.WithMesh(r.k)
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
	in := Info{Name: name, Replaced: []string{}, Classes: []string{}, Gateways: []string{}, Withheld: []string{}, Peers: []string{}}
	if rec {
		in.Incarnation, in.Agent, in.Replaced, in.Index = ns.Incarnation.String(), ns.Agent, ns.Replaced, ns.Object.Index.String()
		in.Key, in.Removed = ns.Key, ns.Removed
		in.MeshKey, in.MeshEndpoint = ns.MeshKey, ns.MeshEndpoint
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
			in.Protocol = n.hello.protocol
		}
		in.Peers = append(in.Peers, n.peers...)
		in.MeshNote = n.meshNote
		if n.cur != nil && !n.cur.closed {
			in.Session = n.cur.sess.String()
		}
		if left := r.deadlineLocked(n) - r.o.Clock.Now(); left > 0 {
			in.ExpiresInMs = time.Duration(left).Milliseconds()
		}
		switch {
		case n.heardSet || !rec:
		default:
			since := "this control plane started at " + r.startAt.UTC().Format(time.RFC3339)
			if !r.o.Restored.IsZero() && ns.Object.Index.Compare(r.o.RestoredIndex) <= 0 {
				since = "the restore at " + r.o.Restored.UTC().Format(time.RFC3339)
			}
			in.SessionNote = fmt.Sprintf("not known since %s: none has opened since. The recorded agent is waited for; another agent under this name is refused for %s",
				since, secs(time.Duration(max(0, r.deadlineLocked(n)-r.o.Clock.Now()))))
		}
	}
	if rec && !ns.Removed {
		in.PathNote = whyNoPath(name, ns, in.Protocol, in.Protocol != 0)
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

// FilesWithheld says whether the last assignment set sent to inst's node withheld the files of
// inst at generation gen because, with them, the set would pass one frame (R0115).
func (r *Registry) FilesWithheld(inst ident.ID, gen int64) (Framed, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	f, ok := r.framed[inst]
	return f, ok && f.Generation == gen
}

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

// Protocol is a node's protocol from its last session's Hello, read with no read of the store
// (path.go, protocolOf). known is false for a node with no session since the control plane
// started: controller:backups then orders no set on it (release 13, T1).
func (r *Registry) Protocol(node string) (version int, known bool) { return r.protocolOf(node) }

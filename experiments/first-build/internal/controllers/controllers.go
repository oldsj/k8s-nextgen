// Package controllers holds the release's controllers: instances (placement, ends,
// restarts and resets), diagnoses (with the damping bucket), outcomes (convergence and the
// progress deadline) and retirement (the tombstone, for every kind). Each is an actor of its
// own, runs a work queue of object identities with four workers, decides from the store and
// the evidence, and writes only through Admitter.Decide. The queues hold every workload, and
// every retiring object of another kind (plans/controllers.md, slice 1).
package controllers

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

type Options struct {
	Timing   timing.Settings
	Store    store.Store
	Admit    *admission.Admitter
	Evidence *evidence.Store
	Sessions *session.Registry
	Budget   store.Budget
	Buckets  *diag.Buckets
	Clock    *runclock.Clock // the cluster's running clock: deadlines, backoffs and damping read it
	Logf     func(format string, args ...any)
	// Certs are the certificates controller's settings; it runs when Certs.Secrets is set.
	Certs CertOptions
	// Secrets, when set, runs the secrets controller: a diagnosis per version the store names
	// that the provider lacks.
	Secrets MissingSecrets
	// SignIn are the sign-in controller's settings; it runs when SignIn.Secrets is set.
	SignIn SignInOptions
}

type Controllers struct {
	o   Options
	k   view.Kinds
	ctx context.Context
	// started is when this control plane's controllers started: no progress deadline passes
	// within the grace after it.
	started time.Time

	instances, outcomes, retirement, diagnoses *queue

	mu        sync.Mutex
	workloads map[ident.ID]bool
	// retiring are the retiring objects of every other kind: retirement writes each one's
	// tombstone once nothing holds it, outcomes converges or fails its delete, and instances
	// records what a node reports of a deleted volume.
	retiring map[ident.ID]bool
	byInst   map[ident.ID]ident.ID // instance -> workload

	secretsSeen map[ident.ID]bool // secrets the secrets controller found missing a version

	// recordsChanges counts the store's changes that controller:records reads (routes,
	// gateways, domains, DNS records, diagnoses, tenants), and every resubscription. An idle
	// records pass whose count is unchanged reuses what it read, and reads nothing.
	recordsChanges atomic.Uint64
	recordsDirty   atomic.Bool // controller:records decided something since it last read
}

func New(o Options) *Controllers {
	if o.Logf == nil {
		o.Logf = func(string, ...any) {}
	}
	if o.Buckets == nil {
		o.Buckets = diag.NewBuckets(o.Timing.Bucket, o.Timing.Refill)
	}
	return &Controllers{o: o, instances: newQueue(), outcomes: newQueue(), retirement: newQueue(), diagnoses: newQueue(),
		workloads: map[ident.ID]bool{}, retiring: map[ident.ID]bool{}, byInst: map[ident.ID]ident.ID{}}
}

// Start reads every workload, starts the queues, and follows the store's changes. A resync
// every keepalive queues every workload again, which covers backoffs and settle times.
func (c *Controllers) Start(ctx context.Context) error {
	c.ctx = ctx
	c.started = time.Now()
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	c.k, err = view.LoadKinds(v)
	v.Close()
	if err != nil {
		return err
	}
	if err := c.scan(ctx); err != nil {
		return err
	}
	c.instances.run(ctx, c.reconcileInstance)
	c.outcomes.run(ctx, c.reconcileOutcome)
	c.retirement.run(ctx, c.reconcileRetirement)
	c.diagnoses.run(ctx, c.reconcileDiagnosis)
	go c.watch(ctx)
	go c.runCertificates(ctx)
	go c.runRecords(ctx)
	go c.runSignIn(ctx)
	if c.o.Secrets != nil {
		go c.runSecretsCheck(ctx, c.o.Secrets)
	}
	go func() {
		t := time.NewTicker(max(c.o.Timing.Ping, 100*time.Millisecond))
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				c.Poke()
			}
		}
	}()
	c.Poke()
	return nil
}

func (c *Controllers) scan(ctx context.Context) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	ws, err := view.Workloads(v, c.k)
	if err != nil {
		return err
	}
	rs, err := v.Retiring()
	if err != nil {
		return err
	}
	c.mu.Lock()
	for _, w := range ws {
		c.workloads[w.ID] = true
	}
	for _, o := range rs {
		if o.Kind != c.k.Workload.Kind {
			c.retiring[o.ID] = true
		}
	}
	c.mu.Unlock()
	return nil
}

// Poke queues every workload with every controller, and every other retiring object with
// the three that act on one.
func (c *Controllers) Poke() {
	c.mu.Lock()
	ids := make([]ident.ID, 0, len(c.workloads))
	for id := range c.workloads {
		ids = append(ids, id)
	}
	c.mu.Unlock()
	for _, id := range ids {
		c.enqueue(id)
	}
	c.pokeRetiring()
}

// pokeRetiring queues every retiring object that is not a workload.
func (c *Controllers) pokeRetiring() {
	c.mu.Lock()
	others := make([]ident.ID, 0, len(c.retiring))
	for id := range c.retiring {
		others = append(others, id)
	}
	c.mu.Unlock()
	for _, id := range others {
		c.enqueueRetiring(id)
	}
}

// enqueueRetiring queues a retiring object that is not a workload.
func (c *Controllers) enqueueRetiring(id ident.ID) {
	c.instances.Add(id)
	c.outcomes.Add(id)
	c.retirement.Add(id)
}

func (c *Controllers) enqueue(w ident.ID) {
	c.instances.Add(w)
	c.outcomes.Add(w)
	c.retirement.Add(w)
	c.diagnoses.Add(w)
}

// EvidenceChanged queues the workload of an instance whose evidence changed.
func (c *Controllers) EvidenceChanged(inst ident.ID) {
	c.mu.Lock()
	w, ok := c.byInst[inst]
	c.mu.Unlock()
	if ok {
		c.enqueue(w)
	}
}

func (c *Controllers) forget(w ident.ID) {
	c.mu.Lock()
	delete(c.workloads, w)
	delete(c.retiring, w)
	for i, x := range c.byInst {
		if x == w {
			delete(c.byInst, i)
		}
	}
	c.mu.Unlock()
}

// watch follows the store's changes: a workload's change queues it, and a change to a
// decision about one queues the workload it is about. Each also tells the sessions to resend
// their assignment sets if they changed.
func (c *Controllers) watch(ctx context.Context) {
	for ctx.Err() == nil {
		from := c.o.Store.Status().Applied
		ch, err := c.o.Store.Subscribe(ctx, from, store.Filter{})
		if err != nil {
			time.Sleep(time.Second)
			continue
		}
		c.scan(ctx)
		c.Poke()
		c.recordsChanges.Add(1)
		for ch2 := range ch {
			o := ch2.Object
			// A change whose kind the store could not look up is counted too: what was not
			// read is not taken as seen, so the records pass reads the store again.
			if o.Kind.IsZero() {
				c.recordsChanges.Add(1)
			}
			switch o.Kind {
			case c.k.Route.Kind, c.k.Gateway.Kind, c.k.Domain.Kind, c.k.DNSRecord.Kind, c.k.Diagnosis.Kind, c.k.Tenant.Kind:
				c.recordsChanges.Add(1)
			}
			// A retirement, of any kind. One that begins is followed until its tombstone. A
			// tombstone may be what another retiring object waited for (dependents first),
			// and changes what the nodes are told of a deleted volume.
			switch ch2.Op {
			case entry.Retire:
				if o.Kind != c.k.Workload.Kind {
					c.mu.Lock()
					c.retiring[o.ID] = true
					c.mu.Unlock()
					c.enqueueRetiring(o.ID)
				}
			case entry.Tombstone:
				c.outcomes.Add(o.ID)
				c.pokeRetiring()
				c.o.Sessions.Kick()
			}
			// A decision that may have stopped holding its declared object.
			switch o.Kind {
			case c.k.VolumeNode.Kind:
				c.retirement.Add(view.ID(c.k.VolumeNode, o, "volume"))
			case c.k.Certificate.Kind:
				c.retirement.Add(view.ID(c.k.Certificate, o, "domain"))
			case c.k.DNSRecord.Kind:
				c.retirement.Add(view.ID(c.k.DNSRecord, o, "domain"))
			case c.k.Diagnosis.Kind:
				c.retirement.Add(view.ID(c.k.Diagnosis, o, "target"))
			}
			switch o.Kind {
			case c.k.Workload.Kind:
				c.mu.Lock()
				c.workloads[o.ID] = true
				c.mu.Unlock()
				c.enqueue(o.ID)
			case c.k.Instance.Kind:
				c.mu.Lock()
				w, ok := c.byInst[o.ID]
				c.mu.Unlock()
				if !ok {
					w = view.ID(c.k.Instance, o, "workload")
				}
				if !w.IsZero() {
					c.mu.Lock()
					c.byInst[o.ID] = w
					c.mu.Unlock()
					c.enqueue(w)
				}
			case c.k.Diagnosis.Kind:
				// A diagnosis's change can change its callers' (R0107) and its outcome's.
				if t := view.ID(c.k.Diagnosis, o, "target"); !t.IsZero() {
					c.outcomes.Add(t)
				}
				c.mu.Lock()
				for w := range c.workloads {
					c.diagnoses.Add(w)
				}
				c.mu.Unlock()
				continue
			default:
				continue
			}
			c.o.Sessions.Kick()
		}
	}
}

// read opens a view and the workload. gone is true once the workload is retired or unknown.
func (c *Controllers) read(ctx context.Context, w ident.ID) (store.View, store.Object, bool, error) {
	sv, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return nil, store.Object{}, false, err
	}
	v := &onceView{View: sv}
	o, err := v.ObjectByID(w)
	if errors.Is(err, store.ErrNotFound) {
		v.Close()
		return nil, store.Object{}, true, nil
	}
	if err != nil {
		v.Close()
		return nil, store.Object{}, false, err
	}
	return v, o, false, nil
}

// onceView is a view whose Close may be called more than once: decide closes it before the
// decision waits, and the reconcile's deferred Close is then a no-op.
type onceView struct {
	store.View
	once sync.Once
}

func (v *onceView) Close() error {
	var err error
	v.once.Do(func() { err = v.View.Close() })
	return err
}

// lastResume is the cluster's running time at the control plane's last resume or start (rule
// 3 of the long pause). It folds in a pause that has just ended, even before the clock's
// ticker sees it.
func (c *Controllers) lastResume() runclock.Running {
	if c.o.Clock == nil {
		return 0
	}
	return c.o.Clock.LastResumeCluster()
}

// running is the cluster's running time: the last entry's at the start, plus the running
// clock. Deadlines, backoffs and the damping window read only this.
func (c *Controllers) running() runclock.Running {
	if c.o.Clock == nil {
		return runclock.Running(time.Since(c.started))
	}
	return c.o.Clock.Cluster()
}

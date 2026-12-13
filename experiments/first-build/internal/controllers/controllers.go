// Package controllers holds the release's controllers. Seven run on the runtime (runtime.go):
// instances (placement, ends, restarts and resets), diagnoses (with the damping bucket),
// outcomes (convergence and the progress deadline), retirement (the tombstone, for every
// kind), secrets (R0501, from a check of the secret provider on a declared period), sign-in
// (the identity provider's description and keys as a step record, the sign-in key, R0212)
// and backups (each volume's backup runs as a step record, R0307 and R0901, on the wall clock).
// Each is an actor of its own and a function of one object: the runtime invokes it on a
// trigger, gives it a view of what it declared, and proposes its decision through
// Admitter.Decide with the cause. The certificates and records controllers are still timed
// passes; their slice moves them.
package controllers

import (
	"context"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/rev"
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
	// AuditEvery is the audit scan's period: an hour when zero. It is not scaled with the
	// other settings.
	AuditEvery time.Duration
	// Certs are the certificates controller's settings; it runs when Certs.Secrets is set.
	Certs CertOptions
	// Secrets, when set, is what the secrets controller asks: a diagnosis per version the
	// store names that the provider lacks.
	Secrets SecretCheck
	// SecretsPeriod is a test setting: the period of the secrets controller's check of the
	// provider. Zero is the period its declaration states, 10 min.
	SecretsPeriod time.Duration
	// SignIn are the sign-in controller's settings; it acts when SignIn.Secrets is set.
	SignIn SignInOptions
	// Backups are controller:backups's test settings (backups.go).
	Backups BackupOptions
}

type Controllers struct {
	o   Options
	k   view.Kinds
	ctx context.Context
	// started is when this control plane's controllers started: no progress deadline passes
	// within the grace after it.
	started time.Time

	rt *runtime
	// bk are the kinds controller:backups reads that view.Kinds does not hold (backups.go).
	bk backupKinds

	mu sync.Mutex
	// workloads and retiring are the objects a path that ends in "all" leads to: every
	// workload, and every retiring object of another kind.
	workloads map[ident.ID]bool
	retiring  map[ident.ID]bool
	// onHold is every live workload that is held, as its tenant path and name, for status
	// (release 7). controller:instances keeps it: every workload is invoked at the start.
	onHold map[ident.ID]string

	// How often an outside system was asked (status): the secret provider about one secret,
	// and an identity provider's issuer for its description and keys.
	secretChecks atomic.Uint64
	issuerReads  atomic.Uint64
	// whatIfRunning is set while a what-if runs: one at a time (whatif.go).
	whatIfRunning atomic.Bool
	// silent is what this run saw of the nodes that went (silence.go, R0117).
	silent silences
	// placeMu lets one first placement at a time choose its node, and placedAt is the index of
	// the last placement chosen under it: a choice by placed memory is made from a view that
	// holds every placement chosen before it (instances.go, placeOn).
	placeMu  sync.Mutex
	placedAt rev.Index
	// signInKeyMu lets one invocation at a time write a version of the sign-in key: the key
	// is one secret, and the sign-in controller is invoked for each identity provider.
	signInKeyMu sync.Mutex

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
	if o.AuditEvery <= 0 {
		o.AuditEvery = time.Hour
	}
	return &Controllers{o: o, rt: newRuntime(), workloads: map[ident.ID]bool{}, retiring: map[ident.ID]bool{}, onHold: map[ident.ID]string{}}
}

// Start reads the declarations, follows the store's changes, and invokes every runtime
// controller once for every object that may need it, with the start as the trigger. After
// that nothing runs but on a trigger: there is no ticker. The audit scan runs every hour.
func (c *Controllers) Start(ctx context.Context) error {
	c.ctx = ctx
	c.started = time.Now()
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	c.k, err = view.LoadKinds(v)
	if err == nil {
		c.bk, err = loadBackupKinds(v, c.k)
	}
	if err == nil {
		err = c.load(v)
	}
	from := v.Index()
	v.Close()
	if err != nil {
		return err
	}
	c.rt.fed = from
	for range workers {
		go c.work(ctx)
	}
	go func() {
		<-ctx.Done()
		c.rt.mu.Lock()
		c.rt.cond.Broadcast()
		c.rt.mu.Unlock()
	}()
	// The feed starts at the index the start-up read is at or after, so no change is missed
	// between them.
	go c.feed(ctx, from)
	if err := c.scanAll(ctx, entry.TriggerStart); err != nil {
		return err
	}
	go c.runCertificates(ctx)
	go c.runRecords(ctx)
	// A person's `nextgen restore live` invokes the controllers that wait while this control
	// plane is held.
	restore.OnLift(c.lifted)
	go func() {
		t := time.NewTicker(c.o.AuditEvery)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				if _, err := c.Audit(ctx); err != nil && ctx.Err() == nil {
					c.o.Logf("controllers: the audit scan did not run: %v", err)
				}
			}
		}
	}()
	return nil
}

// Order is every controller's name in the derived order.
func (c *Controllers) Order() []string { return append([]string(nil), c.rt.places...) }

// decide is how a timed pass proposes: it closes the view the decision was made from, then
// sends the decision through decider.Do and logs it. The view is closed first because the
// store has few read connections and admission needs one. A controller on the runtime proposes
// through its invocation, which adds the cause (invocation.decide).
func (c *Controllers) decide(ctx context.Context, v store.View, p authz.Principal, d admission.Decision) error {
	v.Close()
	res, err := decider.Do(ctx, c.o.Admit, p, d)
	if err != nil {
		c.o.Logf("%s: decision refused, read again later: %v (%s)", p.Controller, err, d.Reason)
		return err
	}
	c.o.Logf("%s: %s at %s", p.Controller, d.Reason, res.Index)
	return nil
}

// onceView is a view whose Close may be called more than once: decide closes it before the
// decision waits, and the caller's deferred Close is then a no-op.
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

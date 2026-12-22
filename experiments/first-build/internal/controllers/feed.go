package controllers

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The change feed (plans/controllers.md, slice 2, decision 6). One subscriber follows the
// store's changes. Each change is matched against the declarations: a controller that declared
// a read of the changed kind and field is invoked for the object its path leads to. A feed
// the store closed, because the subscriber fell behind, is resumed from the last entry handled
// whole, and nothing is read again. Only a feed that cannot be resumed (its index is no longer
// in the log, or the store was restored) is a reset: every controller is then invoked for
// every object, with the reset as its trigger.

// feedBatch is how many changes one read of the store resolves paths for.
const feedBatch = 256

func (c *Controllers) feed(ctx context.Context, from rev.Index) {
	r := c.rt
	whole := from // the last entry every row of which was handled
	first := true
	for ctx.Err() == nil {
		st := c.o.Store.Status()
		ch, err := c.o.Store.Subscribe(ctx, whole, store.Filter{})
		if errors.Is(err, store.ErrCompacted) || (err == nil && (st.Applied.Gen != whole.Gen || st.Applied.Compare(whole) < 0)) {
			// The feed cannot go on from where it was: read everything again.
			whole = st.Applied
			if ch, err = c.o.Store.Subscribe(ctx, whole, store.Filter{}); err == nil {
				r.mu.Lock()
				r.scans++
				r.fed = whole
				r.mu.Unlock()
				c.recordsChanges.Add(1)
				if err := c.scanAll(ctx, entry.TriggerReset); err != nil {
					c.o.Logf("controllers: the read after a feed reset failed: %v", err)
				}
				first = true
			}
		}
		if err != nil {
			select {
			case <-ctx.Done():
			case <-time.After(time.Second):
			}
			continue
		}
		if !first {
			r.mu.Lock()
			r.resumes++
			r.mu.Unlock()
			c.recordsChanges.Add(1) // what the records pass keeps is read again
			c.o.Logf("controllers: the change feed was closed; resumed after %s", whole)
		}
		first = false
		var cur rev.Index
		for chg := range ch {
			r.mu.Lock()
			r.feeding = true
			r.mu.Unlock()
			batch := []store.Change{chg}
		drain:
			for len(batch) < feedBatch {
				select {
				case more, ok := <-ch:
					if !ok {
						break drain
					}
					batch = append(batch, more)
				default:
					break drain
				}
			}
			c.dispatch(ctx, batch)
			for _, b := range batch {
				if !cur.IsZero() && b.Index != cur {
					whole = cur
				}
				cur = b.Index
			}
			r.mu.Lock()
			r.fed = cur
			r.feeding = false
			r.mu.Unlock()
		}
		r.mu.Lock()
		r.feeding = false
		r.mu.Unlock()
	}
}

// dispatch matches a batch of changes against the declarations. It opens a view only when a
// path needs a row the change does not carry. A read of the store that fails is tried again,
// after 50 ms doubling to 2 s, and the feed stands still on that change until it succeeds: no
// trigger is dropped. Each failure is counted (feed_read_retries in status), and the first
// and every twentieth for a change are logged.
func (c *Controllers) dispatch(ctx context.Context, batch []store.Change) {
	r := c.rt
	var v store.View
	defer func() {
		if v != nil {
			v.Close()
		}
	}()
	read := func() (store.View, error) {
		if v == nil {
			sv, err := c.o.Store.Read(ctx, c.o.Budget)
			if err != nil {
				return nil, err
			}
			v = sv
			r.mu.Lock()
			r.storeReads++
			r.mu.Unlock()
		}
		return v, nil
	}
	for _, chg := range batch {
		o := chg.Object
		if n := c.stall(o.Name); n > 0 {
			c.o.Logf("controllers: test fault: the change feed stops at %s until the store has applied %d more entries", chg.Index, n)
			until := c.o.Store.Status().Applied.I + uint64(n)
			for limit := time.Now().Add(time.Minute); c.o.Store.Status().Applied.I < until && time.Now().Before(limit) && ctx.Err() == nil; {
				time.Sleep(50 * time.Millisecond)
			}
		}
		// What the other parts of the control plane take from the feed, as before the runtime:
		// the records pass counts the changes it reads, and the sessions resend their sets.
		if o.Kind.IsZero() {
			c.recordsChanges.Add(1)
		}
		switch o.Kind {
		case c.k.Route.Kind, c.k.Gateway.Kind, c.k.Domain.Kind, c.k.DNSRecord.Kind, c.k.Diagnosis.Kind, c.k.Tenant.Kind:
			c.recordsChanges.Add(1)
		}
		// A change to a route, a gateway, an identity provider or a tenant (its default gateway)
		// can narrow who a node's gateway admits (plans/home-cluster.md, 1.3, fix round), so it is
		// sent at once, not at the next keepalive. A kick is a send on each session's channel of
		// one: many rows in one burst make one assignment set per node, sent only to a node whose
		// set changed.
		// A volume's backup run ordered or ended, or the backup target changed, changes the
		// orders a node is sent (plans/lose-the-machine.md, L1): sent at once too.
		if chg.Op == entry.Tombstone || o.Kind == c.k.Workload.Kind || o.Kind == c.k.Instance.Kind ||
			o.Kind == c.k.Route.Kind || o.Kind == c.k.Gateway.Kind || o.Kind == c.k.IdentityProvider.Kind || o.Kind == c.k.Tenant.Kind ||
			(!o.Kind.IsZero() && (o.Kind == c.bk.record.Kind || o.Kind == c.bk.target)) {
			c.o.Sessions.Kick()
		}
		c.mu.Lock()
		switch {
		case chg.Op == entry.Tombstone:
			delete(c.workloads, o.ID)
			delete(c.retiring, o.ID)
		case o.Kind == c.k.Workload.Kind:
			c.workloads[o.ID] = true
		case chg.Op == entry.Retire:
			c.retiring[o.ID] = true
		}
		c.mu.Unlock()
		if o.KindRev.IsZero() {
			continue
		}
		saidStopped := false
		for n := 0; ctx.Err() == nil; n++ {
			err := c.match(read, chg)
			if err == nil {
				// What the feed stood still on is kept as the last such change, for status and
				// for explain of that object.
				r.mu.Lock()
				if f := r.feedStop; f != nil {
					f.until = time.Now()
					r.feedLast, r.feedStop = f, nil
				}
				r.mu.Unlock()
				break
			}
			if v != nil {
				v.Close()
				v = nil
			}
			r.mu.Lock()
			r.feedRetries++
			f := r.feedStop
			if f == nil {
				f = &feedStop{index: chg.Index, row: o.ID, name: o.Name, since: time.Now()}
				if kr, ok := r.kinds[o.KindRev]; ok {
					f.name = kr.Name + " " + o.Name
				}
				r.feedStop = f
			}
			f.tries++
			f.err = oneLine(err)
			stopped := time.Since(f.since) >= feedStoppedAfter
			line := f.line(time.Now())
			r.mu.Unlock()
			if stopped && !saidStopped {
				saidStopped = true
				c.o.Logf("controllers: %s", line)
			}
			if n%20 == 0 {
				c.o.Logf("controllers: the change feed could not read the store for the change at %s to %s (%v); it stands still and tries again", chg.Index, o.Name, err)
			}
			select {
			case <-ctx.Done():
			case <-time.After(min(50*time.Millisecond<<min(n, 6), 2*time.Second)):
			}
		}
	}
}

// match invokes, for one change, every controller that declared a read of the changed kind
// and field, for the objects the read's path leads to. An error is a read of the store that
// failed; a trigger given twice does no harm, so the caller runs match again.
func (c *Controllers) match(read func() (store.View, error), chg store.Change) error {
	r := c.rt
	o := chg.Object
	if c.failRead(o.Name) {
		return errors.New("test fault: the feed's read of the store fails")
	}
	r.mu.Lock()
	kr, ok := r.kinds[o.KindRev]
	r.mu.Unlock()
	if !ok {
		rv, err := read()
		if err != nil {
			return err
		}
		if kr, err = c.kindRev(rv, o.KindRev); errors.Is(err, store.ErrNotFound) {
			return nil
		} else if err != nil {
			return err
		}
	}
	trig := entry.Trigger{Kind: entry.TriggerChange, Index: chg.Index, Row: o.ID}
	done := map[pair]bool{}
	for _, ctl := range r.order {
		for _, rd := range ctl.decl.Reads {
			if rd.Kind != kr.Name && !(rd.Kind == kinds.AnyKind && kr.Class == kinds.Declared) {
				continue
			}
			if !changed(kr, chg, rd.Field) {
				continue
			}
			ids, err := c.follow(read, kr, chg, ctl, rd.Path, rd.Field)
			if err != nil {
				return err
			}
			for _, id := range ids {
				if p := (pair{ctl.name, id}); !done[p] {
					done[p] = true
					c.trigger(ctl.name, id, trig, false)
				}
			}
		}
	}
	return nil
}

// changed says whether the change is one to the read's field: the row's existence and state
// (it is made, begins to retire, is retired or is moved), any change at all, or a named field
// that the entry set.
func changed(kr kinds.KindRev, chg store.Change, field string) bool {
	switch field {
	case kinds.FieldAny:
		return true
	case kinds.FieldState:
		return chg.Op != entry.Update
	}
	if chg.Op == entry.Insert {
		return true
	}
	if chg.Op != entry.Update {
		return false
	}
	f, ok := kr.FieldByName(field)
	if !ok {
		return false
	}
	_, set := chg.Object.Fields[f.ID]
	return set
}

// follow walks a read's path from the changed row to the objects the controller is invoked
// for. A row that is no longer there leads nowhere; any other failed read is an error.
func (c *Controllers) follow(read func() (store.View, error), kr kinds.KindRev, chg store.Change, ctl *controller, path, field string) ([]ident.ID, error) {
	steps, err := kinds.ParsePath(path)
	if err != nil {
		return nil, nil
	}
	o := chg.Object
	cur := []ident.ID{o.ID}
	for i, s := range steps {
		var next []ident.ID
		switch s.Op {
		case "self":
			next = cur
		case "all":
			if ctl.name == "backups" {
				// Every object controller:backups acts on: every volume and the target.
				if next, err = c.backupObjects(read); err != nil {
					return nil, err
				}
				break
			}
			c.mu.Lock()
			for id := range c.workloads {
				next = append(next, id)
			}
			for id := range c.retiring {
				next = append(next, id)
			}
			c.mu.Unlock()
		case "field":
			if i != 0 {
				return nil, nil
			}
			f, ok := kr.FieldByName(s.Arg)
			if !ok {
				return nil, nil
			}
			full := o
			if _, has := o.Fields[f.ID]; !has {
				// An update carries only the fields it set: read the row.
				v, err := read()
				if err != nil {
					return nil, err
				}
				if full, err = v.ObjectByID(o.ID); errors.Is(err, store.ErrNotFound) {
					return nil, nil
				} else if err != nil {
					return nil, err
				}
			}
			if id := view.ID(kr, full, s.Arg); !id.IsZero() {
				next = append(next, id)
			}
		case "referrers":
			v, err := read()
			if err != nil {
				return nil, err
			}
			for _, id := range cur {
				refs, err := v.Referrers(id)
				if err != nil {
					return nil, err
				}
				for _, ref := range refs {
					fkr, err := c.kindRev(v, ref.From.KindRev)
					if err != nil && !errors.Is(err, store.ErrNotFound) {
						return nil, err
					}
					if err != nil || fkr.Name != s.Kind {
						continue
					}
					if n, _ := kinds.RefFieldName(fkr, ref.Field); n == s.Field || strings.HasPrefix(n, s.Field+".") {
						next = append(next, ref.From.ID)
					}
				}
			}
		case "targets":
			if next, err = c.released(read, kr, chg, field); err != nil {
				return nil, err
			}
		case "fn":
			if next, err = c.pathFn(read, s.Arg, o); err != nil {
				return nil, err
			}
		}
		cur = next
	}
	return cur, nil
}

// pathFn walks a path's named function from the changed row o (kinds.PathFns):
//
//	sign-in-key  the root tenant's secret sign-in-key leads to every identity provider and
//	             every gateway; any other secret leads nowhere
//	routes       every route in every tenant
//
// Objects that are retired are left out.
func (c *Controllers) pathFn(read func() (store.View, error), fn string, o store.Object) ([]ident.ID, error) {
	if fn == "sign-in-key" && (o.Name != derive.SignInKeySecret || o.Tenant != c.k.Root) {
		return nil, nil
	}
	v, err := read()
	if err != nil {
		return nil, err
	}
	var out []ident.ID
	list := func(tenant, kind ident.ID) error {
		os, err := store.ListAll(v, tenant, kind)
		for _, x := range os {
			if x.State != store.Retired {
				out = append(out, x.ID)
			}
		}
		return err
	}
	switch fn {
	case "sign-in-key":
		// And every gateway: one with a sign-in host makes the key for the built-in sign-in
		// (plans/first-fifteen-minutes.md, slice 7).
		if err = list(c.k.Root, c.k.IdentityProvider.Kind); err == nil {
			err = list(c.k.Root, c.k.Gateway.Kind)
		}
	case "routes":
		var ts []store.Tenant
		if ts, err = view.Tenants(v, c.k); err == nil {
			for _, t := range ts {
				if err = list(t.ID, c.k.Route.Kind); err != nil {
					break
				}
			}
		}
	}
	return out, err
}

// released lists the objects a `targets` step leads to from the changed row.
//
// For a read of the row's existence and state: every object the row refers to when it begins
// to retire, the objects it stopped referring to with this change, and every one it referred to
// when its tombstone is written. A retiring object keeps its references until its tombstone, so
// a controller whose answer rests only on references decides nothing at the retire; one that
// reads the referrer's state through them does: controller:backups counts a retiring workload
// with its hold (release 11, "Build log: B fix"). The update half (the ones an update dropped)
// is written and cannot run: a state read matches no update.
//
// For a read of a named field, at an insert or at an update that set the field: every object
// the row refers to now or just before the change. controller:backups reads workload.hold and
// workload.mounts so (release 11): a changed hold reaches each volume the workload mounts, and a
// changed mounts reaches the volumes it mounts and those it stopped mounting. At a tombstone it
// is the objects it referred to, as for a state read.
func (c *Controllers) released(read func() (store.View, error), kr kinds.KindRev, chg store.Change, field string) ([]ident.ID, error) {
	o := chg.Object
	named := field != kinds.FieldState && field != kinds.FieldAny
	switch chg.Op {
	case entry.Tombstone:
		named = false
	case entry.Insert:
		if !named {
			return nil, nil
		}
	case entry.Retire:
		named = true // every object it refers to, now or just before
	case entry.Update:
		if named {
			break
		}
		holds := false
		for _, f := range kr.Fields {
			if _, set := o.Fields[f.ID]; set && kinds.HoldsRefs(f) {
				holds = true
			}
		}
		if !holds {
			return nil, nil
		}
	default:
		return nil, nil
	}
	if chg.Index.I == 0 && !named {
		return nil, nil
	}
	v, err := read()
	if err != nil {
		return nil, err
	}
	var before []store.Referrer
	if chg.Index.I > 0 {
		if before, err = v.RefsFromAt(rev.Index{Gen: chg.Index.Gen, I: chg.Index.I - 1}, o.ID); err != nil {
			return nil, err
		}
	}
	now := map[ident.ID]bool{}
	var out []ident.ID
	if chg.Op != entry.Tombstone {
		refs, err := v.RefsFrom(o.ID)
		if err != nil {
			return nil, err
		}
		for _, ref := range refs {
			if named && !ref.Target.IsZero() && !now[ref.Target] {
				out = append(out, ref.Target)
			}
			now[ref.Target] = true
		}
	}
	for _, ref := range before {
		if !ref.Target.IsZero() && !now[ref.Target] {
			now[ref.Target] = true
			out = append(out, ref.Target)
		}
	}
	return out, nil
}

// failRead is the fail-read test fault: the feed's read of the store fails at a change to a
// row of this name, as many times as the fault says.
func (c *Controllers) failRead(name string) bool {
	r := c.rt
	if len(r.faults) == 0 || name == "" {
		return false
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if f := r.fault("runtime", "fail-read", name); f != nil {
		if f.entries--; f.entries <= 0 {
			f.done = true
		}
		return true
	}
	return false
}

// stall is the stall-feed test fault: how many more entries the store applies while the feed
// stands still at a change to a row of this name, once.
func (c *Controllers) stall(name string) int {
	r := c.rt
	if len(r.faults) == 0 || name == "" {
		return 0
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if f := r.fault("runtime", "stall-feed", name); f != nil {
		f.done = true
		return f.entries
	}
	return 0
}

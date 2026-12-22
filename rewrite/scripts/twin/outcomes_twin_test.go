// The Go half of scripts/twin.sh. It is laid into the first build's controllers package with
// `go test -overlay` at test time only, and changes no file of the first build.
//
// It drives the first build's own controller:outcomes function (reconcileOutcome, and what it
// calls: convergence, the progress deadline, failDelete, convergeDelete, progressing, missing)
// over generated cases. Each case is a small store, served by twinView, which answers only the
// reads the function makes and panics on any other; the clock, the last resume and the node's
// report come from a what-if reading, which is the first build's own way to hand them in. The
// function is evaluated as explain does (dry), so nothing is proposed or registered.
//
// For each case it prints one line: the case's inputs, a tab, and what the function said. The
// Rust side (ng-decide's example twin) reads the inputs and must print the same line.
//
//	TWIN_OUT=file TWIN_CASES=5000 TWIN_SEED=1 go test -overlay ... -run '^TestNgTwinOutcomes$'
package controllers

import (
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// twinView is one case's store. store.View is embedded as nil: a read the function makes that
// is not below panics, and the case fails naming it.
type twinView struct {
	store.View
	root    store.Tenant
	tenants map[ident.ID]store.Tenant
	byName  map[string]kinds.KindRev
	byID    map[ident.ID]kinds.KindRev
	objs    map[ident.ID]store.Object
	outs    map[ident.ID][]store.Object // by changeset, in the order Outcomes gives them
	hist    map[ident.ID][]store.Object // by object, oldest first
	belong  map[[2]ident.ID][]store.Object
	running map[rev.Index]int64
	refs    map[ident.ID][]store.Referrer
}

func (v *twinView) KindRev(id ident.ID) (kinds.KindRev, error) {
	if kr, ok := v.byID[id]; ok {
		return kr, nil
	}
	return kinds.KindRev{}, store.ErrNotFound
}

func (v *twinView) ObjectByID(id ident.ID) (store.Object, error) {
	if o, ok := v.objs[id]; ok {
		return o, nil
	}
	return store.Object{}, store.ErrNotFound
}

func (v *twinView) Outcomes(cs ident.ID) ([]store.Object, error) {
	return slices.Clone(v.outs[cs]), nil
}
func (v *twinView) History(id ident.ID) ([]store.Object, error) { return slices.Clone(v.hist[id]), nil }
func (v *twinView) Belonging(target, kind ident.ID) ([]store.Object, error) {
	return slices.Clone(v.belong[[2]ident.ID{target, kind}]), nil
}
func (v *twinView) Referrers(id ident.ID) ([]store.Referrer, error) {
	return slices.Clone(v.refs[id]), nil
}

func (v *twinView) RunningAt(i rev.Index) (int64, error) {
	if ms, ok := v.running[i]; ok {
		return ms, nil
	}
	return 0, store.ErrNotFound
}

func (v *twinView) Tenant(path string) (store.Tenant, error) {
	if path == kinds.RootTenant {
		return v.root, nil
	}
	return store.Tenant{}, store.ErrNotFound
}

func (v *twinView) TenantByID(id ident.ID) (store.Tenant, error) {
	if t, ok := v.tenants[id]; ok {
		return t, nil
	}
	return store.Tenant{}, store.ErrNotFound
}

// Kind answers for the two decision kinds that hold objects in these cases. The store holds
// no volume_node, certificate or dns_record, so a real store would find none belonging either.
func (v *twinView) Kind(tenant ident.ID, name string) (kinds.KindRev, error) {
	if name == "instance" || name == "diagnosis" {
		return v.byName[name], nil
	}
	return kinds.KindRev{}, store.ErrNotFound
}

func (v *twinView) Close() error { return nil }

// esc writes one value of a line: losslessly, with no space, comma, equals sign or tab in it.
func esc(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch {
		case c == ' ':
			b.WriteByte('+')
		case c == '%' || c == '+' || c == ',' || c == '=' || c < 0x21 || c > 0x7e:
			fmt.Fprintf(&b, "%%%02X", c)
		default:
			b.WriteByte(c)
		}
	}
	return b.String()
}

func tok(key string, vals ...string) string {
	for i := range vals {
		vals[i] = esc(vals[i])
	}
	return key + "=" + strings.Join(vals, ",")
}

func i64(x int64) string { return strconv.FormatInt(x, 10) }

type twinGen struct {
	r  *rand.Rand
	k  view.Kinds
	ss kinds.SeedSet
	v  *twinView
	in []string // the case's input tokens
	ix uint64   // the next log index
}

func (g *twinGen) id() ident.ID {
	var id ident.ID
	for i := range id {
		id[i] = byte(g.r.IntN(256))
	}
	return id
}

func (g *twinGen) pick(xs ...string) string { return xs[g.r.IntN(len(xs))] }
func (g *twinGen) chance(pct int) bool      { return g.r.IntN(100) < pct }

func (g *twinGen) set(kr kinds.KindRev, o *store.Object, name string, val kinds.Value) {
	f, ok := kr.FieldByName(name)
	if !ok {
		panic("twin: kind " + kr.Name + " has no field " + name)
	}
	if o.Fields == nil {
		o.Fields = map[kinds.FieldID]kinds.Value{}
	}
	o.Fields[f.ID] = val
}

func (g *twinGen) index() rev.Index {
	g.ix++
	return rev.Index{Gen: 1, I: g.ix}
}

// name gives an object name; long ones push a delete's list of holders past 700 bytes.
func (g *twinGen) name(prefix string) string {
	n := prefix + "-" + strconv.Itoa(g.r.IntN(1000))
	if g.chance(15) {
		n += "-" + strings.Repeat("x", 20+g.r.IntN(30))
	}
	return n
}

// long is name, long half the time.
func (g *twinGen) long(prefix string) string {
	if g.chance(50) {
		return prefix + "-" + strconv.Itoa(g.r.IntN(1000)) + "-" + strings.Repeat("y", 30+g.r.IntN(30))
	}
	return g.name(prefix)
}

// odd is text with the characters encoding/json escapes, for facts and holds.
func (g *twinGen) odd() string {
	return g.pick("plain", "a<b>c", "x&y", `q"uote`, `back\slash`, "line\nbreak", "tab\tbed", "bell\x07", "bs\x08ff\x0c",
		"café", "sep\u2028par\u2029", "\U0001F600", "")
}

type fact struct {
	name, tag, val string // tag: i int, s string, j JSON, a absent
}

func (g *twinGen) facts() []fact {
	return []fact{
		{"image", "s", g.pick("registry/app:1", "registry/app:2", "registry/db@sha256:00ff")},
		{"command", "j", g.pick(`["serve"]`, `["serve","--port","80"]`, `[]`)},
		{"memory", "i", g.pick("268435456", "536870912")},
		{"env", "j", g.pick(`{}`, `{"A":"1"}`, `{"A":"1","B":"2"}`)},
		{"lifecycle", "s", g.pick("service", "job")},
		{"isolation", "s", "sandbox"},
	}
}

// differ changes one fact, so the placement no longer runs the revision.
func (g *twinGen) differ(fs []fact) []fact {
	fs = slices.Clone(fs)
	i := g.r.IntN(len(fs))
	switch g.r.IntN(4) {
	case 0:
		fs[i].tag, fs[i].val = "a", ""
	case 1:
		if fs[i].tag == "i" {
			n, _ := strconv.ParseInt(fs[i].val, 10, 64)
			fs[i].val = strconv.FormatInt(n+1, 10) // an int stays an int: the line says what is stored
		} else {
			fs[i].val += "x"
		}
	case 2:
		if fs[i].tag == "i" {
			fs[i].tag = "s" // the same digits, as a string
		} else if fs[i].tag == "j" {
			fs[i].val = strings.Replace(fs[i].val, `"`, ` "`, 1) // same JSON, other bytes
		} else {
			fs[i].val += "y"
		}
	default:
		fs = slices.Delete(fs, i, i+1) // not set at all
	}
	return fs
}

func value(f fact) kinds.Value {
	switch f.tag {
	case "i":
		n, _ := strconv.ParseInt(f.val, 10, 64)
		return kinds.IntValue(n)
	case "s":
		return kinds.StrValue(f.val)
	case "j":
		return kinds.JSONValue([]byte(f.val))
	}
	return kinds.AbsentValue()
}

// ms gives a duration in whole ms, often round and sometimes not.
func (g *twinGen) ms(round ...time.Duration) time.Duration {
	if g.chance(60) {
		return round[g.r.IntN(len(round))]
	}
	return time.Duration(1+g.r.IntN(900_000)) * time.Millisecond
}

// near gives a time near at: before it, equal to it, or after it, by ns or by seconds.
func (g *twinGen) near(at time.Duration) time.Duration {
	switch g.r.IntN(7) {
	case 0:
		return at
	case 1:
		return at - 1
	case 2:
		return at + 1
	case 3:
		return at - time.Duration(1+g.r.IntN(60_000))*time.Millisecond
	case 4:
		return at + time.Duration(1+g.r.IntN(60_000))*time.Millisecond
	case 5:
		return at - 10*time.Millisecond
	}
	return at + time.Duration(g.r.IntN(1_000_000))
}

type twinCase struct {
	timing  runTiming
	running time.Duration
	resume  time.Duration
	obj     ident.ID
	health  evidence.Health
	inst    ident.ID
	gen     int64
}

type runTiming struct{ settle, pd, ping, expiry, cap time.Duration }

// outcome makes an outcome row of the changeset cs about target, made at made ms.
func (g *twinGen) outcome(cs, target ident.ID, state, targetRev string, made int64) store.Object {
	k := g.k
	o := store.Object{ID: g.id(), Tenant: g.k.Root, Kind: k.Outcome.Kind, KindRev: k.Outcome.ID, Name: "o-" + strconv.Itoa(g.r.IntN(1000)),
		Rev: rev.Revision{Gen: 1, N: uint64(1 + g.r.IntN(5))}, Index: g.index(), State: store.Live}
	g.set(k.Outcome, &o, "target", kinds.StrValue(target.String()))
	g.set(k.Outcome, &o, "target_rev", kinds.StrValue(targetRev))
	g.set(k.Outcome, &o, "state", kinds.StrValue(state))
	g.v.outs[cs] = append(g.v.outs[cs], o)
	g.v.running[o.Index] = made
	g.in = append(g.in, tok("out", cs.String(), o.ID.String(), o.Rev.String(), target.String(), state, targetRev, i64(made)))
	return o
}

func zeroOr(id ident.ID) string {
	if id.IsZero() {
		return ""
	}
	return id.String()
}

func stateName(s store.State) string {
	switch s {
	case store.Retiring:
		return "retiring"
	case store.Retired:
		return "retired"
	}
	return "live"
}

// build makes one case: the object invoked for, the store around it, the clock and the report.
func (g *twinGen) build() twinCase {
	k := g.k
	var c twinCase
	c.timing = runTiming{
		settle: g.ms(10*time.Second, 1500*time.Millisecond, 333*time.Millisecond, 100*time.Millisecond),
		pd:     g.ms(10*time.Minute, 90*time.Second, 1234*time.Millisecond, 2*time.Second),
		ping:   g.ms(5*time.Second, 500*time.Millisecond, 50*time.Millisecond),
		expiry: g.ms(30*time.Second, 3*time.Second),
		cap:    g.ms(30*time.Second, 3*time.Second),
	}
	tm := c.timing
	g.in = append(g.in, tok("t", i64(int64(tm.settle)), i64(int64(tm.pd)), i64(int64(tm.ping)), i64(int64(tm.expiry)), i64(int64(tm.cap))))

	tenant := g.id()
	g.v.tenants[tenant] = store.Tenant{ID: tenant, Parent: k.Root, Path: "root/" + g.name("t")}
	isWorkload := !g.chance(8)
	kr := k.Workload
	if !isWorkload {
		kr, _ = g.ss.Kind("volume")
	}
	w := store.Object{ID: g.id(), Tenant: tenant, Kind: kr.Kind, KindRev: kr.ID, Name: g.name("w"),
		Rev: rev.Revision{Gen: 1, N: uint64(1 + g.r.IntN(9))}, Index: g.index()}
	if !g.chance(5) {
		w.Changeset = g.id()
	}
	switch r := g.r.IntN(100); {
	case r < 14:
		w.State = store.Retired
	case r < 34:
		w.State = store.Retiring
	default:
		w.State = store.Live
	}
	c.obj = w.ID
	hold := ""
	if isWorkload {
		hold = g.pick("", "none", "none", "none", "recovering", "recovering", "a&b<c>")
		if hold != "" {
			g.set(kr, &w, "hold", kinds.StrValue(hold))
		}
	}
	wfacts := g.facts()
	if isWorkload {
		for _, f := range wfacts {
			g.set(kr, &w, f.name, value(f))
		}
	}
	g.v.objs[w.ID] = w
	g.in = append(g.in, tok("obj", w.ID.String(), w.Name, w.Rev.String(), zeroOr(w.Changeset), stateName(w.State),
		map[bool]string{true: "1", false: "0"}[isWorkload], hold))
	if isWorkload {
		for _, f := range wfacts {
			g.in = append(g.in, tok("wf", f.name, f.tag, f.val))
		}
	}

	// The times: the running clock lands near whichever deadline applies.
	made := int64(g.r.IntN(10_000_000))
	deadline := time.Duration(made)*time.Millisecond + tm.pd
	grace := tm.expiry + tm.cap + tm.ping
	c.resume = time.Duration(g.r.IntN(5_000_000)) * time.Millisecond
	if g.chance(40) {
		c.resume = g.near(deadline - grace)
	}
	if c.resume+grace > deadline {
		deadline = c.resume + grace
	}
	c.running = g.near(deadline)
	if g.chance(15) {
		c.running = g.near(deadline + 10*time.Millisecond)
	}

	// The revisions' changesets and their outcomes: what the delete branches read.
	targetRev := w.Rev.String()
	if w.State != store.Live {
		n := 1 + g.r.IntN(4)
		var css []ident.ID
		for i := 0; i < n; i++ {
			cs := ident.ID{}
			switch {
			case i > 0 && g.chance(25):
				cs = css[g.r.IntN(len(css))] // the same changeset twice
			case g.chance(10):
			default:
				cs = g.id()
			}
			css = append(css, cs)
			h := w
			h.Changeset = cs
			h.Rev = rev.Revision{Gen: 1, N: uint64(i + 1)}
			g.v.hist[w.ID] = append(g.v.hist[w.ID], h)
			g.in = append(g.in, tok("hist", zeroOr(cs)))
		}
		for _, cs := range css {
			if cs.IsZero() || len(g.v.outs[cs]) > 0 {
				continue
			}
			for j := g.r.IntN(3); j > 0; j-- {
				target := w.ID
				if g.chance(20) {
					target = g.id()
				}
				st := g.pick("progressing", "progressing", "converged", "failed")
				g.outcome(cs, target, st, strconv.Itoa(1+g.r.IntN(9)), made-int64(g.r.IntN(3))*1000)
			}
		}
	}
	// The current revision's outcome: what a live object's branches read.
	if w.State == store.Live && !w.Changeset.IsZero() {
		if g.chance(10) {
			g.outcome(w.Changeset, g.id(), "progressing", targetRev, made) // another object's
		}
		if !g.chance(6) {
			st := "progressing"
			if g.chance(10) {
				st = g.pick("converged", "failed")
			}
			g.outcome(w.Changeset, w.ID, st, targetRev, made)
		}
	}

	// The instance, its placement and the node's report.
	if isWorkload && !g.chance(12) {
		if g.chance(10) {
			g.instance(w, wfacts, store.Retired, c.timing) // an old one, read past
		}
		c.inst, c.gen, c.health = g.instance(w, wfacts, g.objState(), c.timing)
	}

	// Diagnoses about the workload, in an order Belonging gives them.
	if isWorkload {
		for j := g.r.IntN(4); j > 0; j-- {
			d := store.Object{ID: g.id(), Tenant: tenant, Kind: k.Diagnosis.Kind, KindRev: k.Diagnosis.ID, Name: g.name("d"), State: store.Live}
			st := g.pick("open", "open", "ended")
			code := g.pick("R0101", "R0103", "R0108", "R<9>")
			dr := targetRev
			if g.chance(25) {
				dr = strconv.Itoa(1 + g.r.IntN(9))
			}
			g.set(k.Diagnosis, &d, "state", kinds.StrValue(st))
			g.set(k.Diagnosis, &d, "code", kinds.StrValue(code))
			g.set(k.Diagnosis, &d, "target_rev", kinds.StrValue(dr))
			g.set(k.Diagnosis, &d, "target", kinds.StrValue(w.ID.String()))
			facts := map[string]string{}
			for n := g.r.IntN(4); n > 0; n-- {
				facts[g.pick("workload", "image", "code", "error", "ran", "z<", "a&")] = g.odd()
			}
			b, _ := json.Marshal(facts)
			g.set(k.Diagnosis, &d, "facts", kinds.JSONValue(b))
			key := [2]ident.ID{w.ID, k.Diagnosis.Kind}
			g.v.belong[key] = append(g.v.belong[key], d)
			g.in = append(g.in, tok("diag", d.ID.String(), d.Name, st, code, dr))
			keys := make([]string, 0, len(facts))
			for f := range facts {
				keys = append(keys, f)
			}
			slices.Sort(keys)
			for _, f := range keys {
				g.in = append(g.in, tok("fact", d.ID.String(), f, facts[f]))
			}
		}
	}

	// What refers to a retiring object: workloads, in its tenant or another.
	if w.State == store.Retiring {
		mounts, _ := k.Workload.FieldByName("mounts")
		for j := g.r.IntN(8); j > 0; j-- {
			ft := tenant
			if g.chance(40) {
				ft = g.id()
				g.v.tenants[ft] = store.Tenant{ID: ft, Parent: k.Root, Path: "root/" + g.long("other") + "/" + g.long("deep")}
			}
			from := store.Object{ID: g.id(), Tenant: ft, Kind: k.Workload.Kind, KindRev: k.Workload.ID, Name: g.long("ref"),
				State: []store.State{store.Live, store.Retiring}[g.r.IntN(2)]}
			g.v.refs[w.ID] = append(g.v.refs[w.ID], store.Referrer{From: from, Field: mounts.ID, Pos: g.r.IntN(3), Target: w.ID,
				Obligation: entry.Dependency})
		}
	}
	return c
}

func (g *twinGen) objState() store.State {
	if g.chance(8) {
		return store.Retiring
	}
	return store.Live
}

// instance makes an instance of w with its placement, and the report about its generation.
func (g *twinGen) instance(w store.Object, wfacts []fact, st store.State, tm runTiming) (ident.ID, int64, evidence.Health) {
	k := g.k
	pl := store.Object{ID: g.id(), Tenant: w.Tenant, Kind: k.Placement.Kind, KindRev: k.Placement.ID, Name: g.name("p"), State: store.Live}
	pfacts := wfacts
	if g.chance(25) {
		pfacts = g.differ(wfacts)
	}
	for _, f := range pfacts {
		g.set(k.Placement, &pl, f.name, value(f))
	}
	g.v.objs[pl.ID] = pl
	g.in = append(g.in, tok("pl", pl.ID.String()))
	for _, f := range pfacts {
		g.in = append(g.in, tok("pf", pl.ID.String(), f.name, f.tag, f.val))
	}

	in := store.Object{ID: g.id(), Tenant: w.Tenant, Kind: k.Instance.Kind, KindRev: k.Instance.ID, Name: g.name("i"), State: st}
	gen := int64(1 + g.r.IntN(30))
	state := g.pick("placed", "placed", "placed", "placed", "held", "done", "done", "backoff", "waiting", "stopped")
	node := g.pick("node-a", "node-b", "n<1>")
	g.set(k.Instance, &in, "generation", kinds.IntValue(gen))
	g.set(k.Instance, &in, "state", kinds.StrValue(state))
	g.set(k.Instance, &in, "node", kinds.StrValue(node))
	g.set(k.Instance, &in, "placement", kinds.StrValue(pl.ID.String()))
	end := map[string]string{}
	hasEnd := g.chance(70)
	if hasEnd {
		for _, f := range []string{"code", "node", "session"} {
			if g.chance(85) {
				end[f] = map[string]string{"code": g.pick("0", "1", "137"), "node": node, "session": g.pick("1.2.3", "1.9.40")}[f]
			}
		}
		b, _ := json.Marshal(end)
		g.set(k.Instance, &in, "last_end", kinds.JSONValue(b))
	}
	key := [2]ident.ID{w.ID, k.Instance.Kind}
	g.v.belong[key] = append(g.v.belong[key], in)
	g.in = append(g.in, tok("inst", in.ID.String(), in.Name, stateName(st), i64(gen), state, node, pl.ID.String(),
		end["code"], end["node"], end["session"]))

	var h evidence.Health
	settleMs := tm.settle.Milliseconds()
	switch g.r.IntN(5) {
	case 0:
		h = evidence.Health{State: evidence.Unknown, Generation: gen}
	default:
		h = evidence.Health{State: g.pick(evidence.Ready, evidence.Ready, evidence.Ready, evidence.NotReady, evidence.Unknown),
			Generation: gen, Node: node, Session: nodeproto.SessionNo{Gen: 1, Term: uint64(1 + g.r.IntN(3)), N: uint64(1 + g.r.IntN(50))},
			Seq: uint64(g.r.IntN(5000))}
		switch g.r.IntN(6) {
		case 0:
			h.Exec.ReadyForMs = settleMs
		case 1:
			h.Exec.ReadyForMs = max(settleMs-1, 0)
		case 2:
			h.Exec.ReadyForMs = settleMs + 1
		case 3:
			h.Exec.ReadyForMs = 0
		default:
			h.Exec.ReadyForMs = int64(g.r.IntN(int(2*settleMs) + 1))
		}
	}
	return in.ID, gen, h
}

func healthTok(h evidence.Health) string {
	return tok("health", h.State, h.Node, strconv.FormatUint(uint64(h.Session.Gen), 10), strconv.FormatUint(h.Session.Term, 10),
		strconv.FormatUint(h.Session.N, 10), strconv.FormatUint(h.Seq, 10), i64(h.Exec.ReadyForMs))
}

// said is what the function said, as one line's tokens: whether it read the instance's
// readiness, each decision whole, each due time, each reason it had nothing to do.
func said(ev *evaluation) []string {
	var out []string
	out = append(out, tok("obs", strconv.Itoa(min(len(ev.healths), 1))))
	for _, d := range ev.decisions {
		if len(d.Rows) != 1 || d.Rows[0].Op != "update" || d.Rows[0].Kind != "outcome" {
			panic(fmt.Sprintf("twin: a decision of another shape: %+v", d))
		}
		r := d.Rows[0]
		f := func(name string) string {
			if b, ok := r.Fields[name]; ok {
				return string(b)
			}
			return "-"
		}
		for name := range r.Fields {
			if name != "state" && name != "reason" && name != "evidence" {
				panic(fmt.Sprintf("twin: a decision with another field: %v", r.Fields))
			}
		}
		out = append(out, tok("d", r.ID.String(), r.Prev.String(), f("state"), f("reason"), f("evidence"), d.Reason))
	}
	for _, w := range ev.dues {
		out = append(out, tok("due", i64(int64(w.at)), w.kind, w.field, w.form, w.reason))
	}
	for _, s := range ev.idle {
		out = append(out, tok("idle", s))
	}
	return out
}

func TestNgTwinOutcomes(t *testing.T) {
	path := os.Getenv("TWIN_OUT")
	if path == "" {
		t.Skip("TWIN_OUT is not set: run by scripts/twin.sh")
	}
	n, err := strconv.Atoi(os.Getenv("TWIN_CASES"))
	if err != nil || n < 1 {
		t.Fatalf("TWIN_CASES: %q", os.Getenv("TWIN_CASES"))
	}
	seed, err := strconv.ParseUint(os.Getenv("TWIN_SEED"), 10, 64)
	if err != nil {
		t.Fatalf("TWIN_SEED: %q", os.Getenv("TWIN_SEED"))
	}
	ss := kinds.Seed(rev.First)
	byName, byID := map[string]kinds.KindRev{}, map[ident.ID]kinds.KindRev{}
	for _, kr := range ss.KindRevs {
		byName[kr.Name], byID[kr.ID] = kr, kr
	}
	k := view.Kinds{Root: ss.Root, Workload: byName["workload"], Instance: byName["instance"], Placement: byName["placement"],
		Outcome: byName["outcome"], Diagnosis: byName["diagnosis"]}
	var decl kinds.Declaration
	for _, d := range kinds.SeedDeclarations() {
		if d.Name == "outcomes" {
			decl = d
		}
	}
	if decl.Name == "" {
		t.Fatal("no declaration of controller:outcomes in the seed")
	}
	ctl := &controller{name: "outcomes", decl: admission.StoredDeclaration{Declaration: decl}}
	c := &Controllers{k: k, rt: &runtime{}}
	c.o.Buckets = diag.NewBuckets(6, time.Second)

	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	r := rand.New(rand.NewPCG(seed, 0x6e672d74))
	for i := 1; i <= n; i++ {
		v := &twinView{root: store.Tenant{ID: k.Root, Parent: k.Root, Path: kinds.RootTenant}, tenants: map[ident.ID]store.Tenant{},
			byName: byName, byID: byID, objs: map[ident.ID]store.Object{}, outs: map[ident.ID][]store.Object{},
			hist: map[ident.ID][]store.Object{}, belong: map[[2]ident.ID][]store.Object{}, running: map[rev.Index]int64{},
			refs: map[ident.ID][]store.Referrer{}}
		v.tenants[k.Root] = v.root
		g := &twinGen{r: r, k: k, ss: ss, v: v, in: []string{tok("case", strconv.Itoa(i))}}
		cs := g.build()
		g.in = append(g.in, healthTok(cs.health))
		g.in = append(g.in, tok("now", i64(int64(cs.running)), i64(int64(cs.resume))))

		// What holds the object, as admission reads it through the controller's own view: a
		// value the Rust function is handed.
		hs, err := admission.Holds(view.NewDeclared(v, decl), cs.obj)
		if err != nil {
			t.Fatalf("case %d: holds: %v", i, err)
		}
		for _, h := range hs {
			g.in = append(g.in, tok("hold", h.Kind, h.Name, zeroOr(h.ID), h.Tenant, h.State, h.Through, h.Why))
		}

		c.o.Timing.Settle, c.o.Timing.ProgressDeadline, c.o.Timing.Ping = cs.timing.settle, cs.timing.pd, cs.timing.ping
		c.o.Timing.Expiry, c.o.Timing.ReconnectCap = cs.timing.expiry, cs.timing.cap
		ev := &evaluation{}
		in := &invocation{c: c, ctl: ctl, obj: cs.obj, trig: entry.Trigger{Kind: "explain"}, v: view.NewDeclared(v, decl), dry: ev,
			unheld: true, // the decision budget is the runtime's, not this function's
			reading: &reading{running: runclock.Running(cs.running), resume: runclock.Running(cs.resume),
				healths: map[instGen]evidence.Health{}}}
		if !cs.inst.IsZero() {
			in.reading.healths[instGen{cs.inst, cs.gen}] = cs.health
		}
		if in.o, err = in.v.ObjectByID(cs.obj); err != nil {
			t.Fatalf("case %d: %v", i, err)
		}
		if err := c.reconcileOutcome(in); err != nil {
			t.Fatalf("case %d: the function failed: %v", i, err)
		}
		if vs := in.v.Violations(); len(vs) > 0 {
			t.Fatalf("case %d: read outside the declaration: %v", i, vs)
		}
		if len(ev.holds)+len(ev.steps)+len(ev.reads)+len(ev.bad) > 0 {
			t.Fatalf("case %d: an answer of another shape: %+v", i, ev)
		}
		fmt.Fprintf(f, "%s\t%s\n", strings.Join(g.in, " "), strings.Join(said(ev), " "))
	}
}

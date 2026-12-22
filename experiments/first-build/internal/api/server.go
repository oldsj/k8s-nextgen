package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/controllers"
	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/timing"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// CrashPoints are the crash points this package declares.
var CrashPoints = []string{"reply-before"}

// Server serves the API over one store.
type Server struct {
	// TestHooks serves POST /v1/test/crash (NEXTGEN_TEST_HOOKS=1), arming one of Known.
	TestHooks bool
	Known     []string
	Store     store.Store
	Admit     *admission.Admitter
	Tokens    *authz.Tokens
	Authz     authz.Authorizer
	Budget    store.Budget
	// Stage 2: the session registry, the evidence and the timing the server runs with. Nodes
	// nil serves no node routes. Figures adds figures to status.
	Nodes    *session.Registry
	Evidence *evidence.Store
	Buckets  *diag.Buckets
	Started  time.Time // when this control plane started, for explain
	// Restored is when the store was put in place by `nextgen restore`, zero if it never
	// was, and RestoredIdx the backup's last revision.
	Restored    time.Time
	RestoredIdx rev.Index
	StartIdx    rev.Index // the log index then
	Timing      timing.Settings
	Running     func() runclock.Running // the cluster's running time, for backoff and damping waits
	Figures     func() []store.Figure
	// Controllers is the controller runtime: its due times and its audit scan. Nil serves
	// neither.
	Controllers *controllers.Controllers
	// Enrol reads the token file again and makes the actors and grants match it (enrolment on
	// demand, plans/stage4.md decision 5). Nil serves no node remove.
	Enrol func(ctx context.Context) ([]string, error)
	// Secrets serves the secret commands. Nil serves no secret routes.
	Secrets *secrets.Service

	enrolMu   sync.Mutex
	lastEnrol time.Time
	// open is every request in flight, by the SHA-256 of its token (track, endWithout).
	openMu     sync.Mutex
	open       map[uint64]openRequest
	openN      uint64
	watch      sync.Once
	lastReload time.Time // the last failed try at reading a changed token file (tokensNow)
	// tokenTrouble is why the token file does not read now, or nil. While it is set, requests
	// that carry a token are refused with it (tokenCheck, tokenRefusal).
	tokenTrouble atomic.Pointer[string]
	tokenRead    atomic.Int64 // when the token file last read, in Unix seconds
	// follows is each follow of a workload's output in flight, by person and workload: one
	// each (logs.go).
	followMu sync.Mutex
	follows  map[string]bool
	// hold is the test hooks' hold of one actor's writes (POST /v1/test/hold).
	hold testHold
	// subs is how many subscriptions each actor holds open (subscribe).
	subsMu sync.Mutex
	subs   map[ident.ID]int
}

func (s *Server) Handler() http.Handler {
	if s.Enrol != nil {
		s.watch.Do(func() { go s.watchTokens() })
	}
	mux := http.NewServeMux()
	// These four check a read's scope: a token whose line holds below the root reads its
	// tenant through them, and nothing else (plans/stage3.md, slice 2).
	mux.HandleFunc("GET /v1/object", s.authAs(authz.Read, true, s.object))
	mux.HandleFunc("GET /v1/objects", s.authAs(authz.Read, true, s.objects))
	mux.HandleFunc("GET /v1/kinds", s.authAs(authz.Read, true, s.kindsRoute)) // plans/stage5.md, decision 4
	mux.HandleFunc("GET /v1/history", s.authAs(authz.Read, true, s.history))
	mux.HandleFunc("GET /v1/referrers", s.authAs(authz.Read, true, s.referrers)) // plans/referrers.md
	mux.HandleFunc("GET /v1/files", s.authAs(authz.Read, true, s.files))         // plans/release-11.md, F1
	mux.HandleFunc("GET /v1/usage", s.authAs(authz.Read, true, s.usage))         // plans/write-budgets.md
	mux.HandleFunc("GET /v1/diff", s.authAs(authz.Read, true, s.diff))
	// These check a read's scope too, and leave every other tenant out with no count
	// (plans/two-tenants.md, decision 14, slices R1 and R2; scope.go).
	mux.HandleFunc("GET /v1/changesets", s.authAs(authz.Read, true, s.changesets))
	mux.HandleFunc("GET /v1/decisions", s.authAs(authz.Read, true, s.decisions))
	mux.HandleFunc("GET /v1/subscribe", s.authAs(authz.Read, true, s.subscribe))
	mux.HandleFunc("GET /v1/status", s.auth(authz.Read, s.status))
	mux.HandleFunc("GET /v1/view/volume", s.auth(authz.Read, s.viewVolume)) // plans/lose-the-machine.md, L2 (backups.go)
	mux.HandleFunc("POST /v1/backup/now", s.auth(authz.Apply, s.backupNow)) // plans/release-13.md, N (backupnow.go)
	mux.HandleFunc("GET /v1/backup/now", s.auth(authz.Apply, s.backupNowState))
	mux.HandleFunc("POST /v1/backup/now/store", s.auth(authz.Admin, s.backupNowStore))
	mux.HandleFunc("GET /v1/backup/now/store", s.auth(authz.Admin, s.backupNowStoreState))
	mux.HandleFunc("GET /v1/controllers", s.auth(authz.Read, s.controllersRoute))
	if s.Controllers != nil {
		mux.HandleFunc("GET /v1/waits", s.auth(authz.Read, s.waitsRoute))
		mux.HandleFunc("GET /v1/what-if", s.authAs(authz.Read, true, s.whatIf)) // plans/what-if.md, W1
		mux.HandleFunc("POST /v1/audit", s.auth(authz.Admin, s.auditRoute))
	}
	mux.HandleFunc("POST /v1/snapshot", s.auth(authz.Admin, s.snapshot))
	mux.HandleFunc("POST /v1/restore/live", s.auth(authz.Admin, s.restoreLive))
	mux.HandleFunc("POST /v1/plan", s.auth(authz.Plan, s.plan))
	mux.HandleFunc("POST /v1/apply", s.auth(authz.Apply, s.apply))
	mux.HandleFunc("POST /v1/approve", s.auth(authz.Approve, s.approve))
	mux.HandleFunc("GET /v1/check/outcomes", s.auth(authz.Read, s.checkOutcomes))
	mux.HandleFunc("POST /v1/secret/plan", s.auth(authz.Plan, s.secretOp(true)))
	mux.HandleFunc("POST /v1/secret/apply", s.auth(authz.Apply, s.secretOp(false)))
	// Adopt reads an earlier store's sealed file, and its reply names every tenant in it and the
	// writers of the secrets that exist, before admission is called: it stays the root's
	// (plans/two-tenants.md, "Build log: G1").
	mux.HandleFunc("POST /v1/secret/adopt/plan", s.auth(authz.Admin, s.secretAdopt(true))) // plans/recoverable.md, A2
	mux.HandleFunc("POST /v1/secret/adopt/apply", s.auth(authz.Admin, s.secretAdopt(false)))
	mux.HandleFunc("POST /v1/secret/reveal", s.auth(authz.Apply, s.secretReveal))
	mux.HandleFunc("GET /v1/secret/show", s.authAs(authz.Read, true, s.secretShow)) // for admin only (secrets.go)
	mux.HandleFunc("GET /v1/secret/list", s.authAs(authz.Read, true, s.secretList))
	mux.HandleFunc("POST /v1/sign-in/admit", s.auth(authz.Read, s.signInAdmit)) // plans/first-fifteen-minutes.md, slice 7 (signin.go)
	mux.HandleFunc("GET /v1/sign-in/list", s.auth(authz.Read, s.signInList))
	mux.HandleFunc("POST /v1/sign-in/end", s.auth(authz.Read, s.signInEnd))
	if s.Nodes != nil {
		mux.HandleFunc("GET "+nodeproto.Path, s.connect)
		mux.HandleFunc("GET /v1/node", s.auth(authz.Read, s.node))
		mux.HandleFunc("POST /v1/node/remove", s.auth(authz.Admin, s.nodeRemove))
		mux.HandleFunc("POST /v1/volume/replace", s.auth(authz.Admin, s.volumeReplace))
		mux.HandleFunc("GET /v1/view", s.authAs(authz.Read, true, s.view))
		mux.HandleFunc("GET /v1/explain", s.authAs(authz.Read, true, s.explain))
		mux.HandleFunc("GET /v1/logs", s.authAs(authz.Read, true, s.logs)) // plans/home-cluster.md, 1.1
	}
	if s.TestHooks {
		mux.HandleFunc("POST /v1/test/crash", s.auth(authz.Admin, s.testCrash))
		mux.HandleFunc("POST /v1/test/hold", s.auth(authz.Admin, s.testHoldRoute)) // plans/two-tenants.md, G1.6
	}
	return mux
}

type handler func(w http.ResponseWriter, r *http.Request, p authz.Principal) error

// auth turns the bearer token into a principal (401 without one) and runs the hook (403).
func (s *Server) auth(op authz.Op, h handler) http.HandlerFunc { return s.authAs(op, false, h) }

// authAs is auth; with scoped, a token whose line holds below the root, which the hook always
// refuses, may still read its tenant, and the handler checks each read against it (scopeOf).
func (s *Server) authAs(op authz.Op, scoped bool, h handler) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		s.tokensNow(r.Context())
		if s.tokenRefusal(w) {
			return
		}
		tok, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		p, hash, known := s.Tokens.Find(tok)
		if !ok {
			writeErr(w, http.StatusUnauthorized, "error[A0100] no bearer token was sent\n  help: point NEXTGEN_CREDENTIAL at a credential file `nextgen token add --out FILE` wrote for this control plane, or set NEXTGEN_TOKEN to a token `nextgen token add` printed for it")
			return
		}
		if !known {
			writeErr(w, http.StatusUnauthorized, "error[A0100] this control plane's token file holds no line for the token that was sent\n"+
				"  help: check NEXTGEN_TOKEN is a token made for this control plane, and whole. The token file keeps hashes only, so a lost token cannot be read back: make a new one on the control plane's machine with `nextgen token add --file TOKENS --person NAME --role admin`, where TOKENS is the server's --tokens; the running server sees it within a second.\n"+
				"  After a restore, the token file is the backup's: a token made since that backup, such as a fresh install's, is not in it")
			return
		}
		if err := s.Authz.Authorize(r.Context(), authz.Request{Principal: p, Tenant: r.URL.Query().Get("tenant"), Op: op}); err != nil {
			sc := authz.Scope{}
			if sr, ok := s.Authz.(authz.Scoper); scoped && ok {
				var serr error
				if sc, serr = sr.Scope(r.Context(), p); serr != nil {
					writeErr(w, http.StatusInternalServerError, serr.Error())
					return
				}
			}
			if len(sc.Tenants) == 0 {
				writeErr(w, http.StatusForbidden, err.Error())
				return
			}
			r = r.WithContext(context.WithValue(r.Context(), scopeKey{}, &sc))
		}
		// The request ends with its token's line: a subscription does not outlive it.
		rctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		defer s.track(hash, cancel)()
		r = r.WithContext(rctx)
		if err := h(w, r, p); err != nil {
			code := http.StatusInternalServerError
			var rej *admission.Rejected
			var over *fairq.OverShare
			var spent *admission.Spent
			switch {
			case errors.As(err, &rej):
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusConflict)
				json.NewEncoder(w).Encode(Error{Error: rej.Error(), Rejections: rej.Rejections})
				return
			case errors.As(err, &over):
				w.Header().Set("Retry-After", fmt.Sprint(int(over.RetryAfter.Seconds()+0.999)))
				writeErr(w, http.StatusTooManyRequests, fmt.Sprintf("error[Q0101] actor %s in tenant %s has %d writes waiting, its share; retry after %d ms",
					over.Key.Actor, s.Admit.TenantPath(r.Context(), over.Key.Tenant), over.Waiting, over.RetryAfter.Milliseconds()))
				return
			case errors.As(err, &spent):
				// The level is in running time, which passes at the rate of wall time.
				w.Header().Set("Retry-After", fmt.Sprint(int(spent.Retry.Seconds()+0.999)))
				writeErr(w, http.StatusTooManyRequests, spent.Error())
				return
			case errors.Is(err, context.Canceled) && r.Context().Err() != nil:
				return // the client left while waiting; nothing was proposed
			case errors.Is(err, authz.ErrDenied):
				code = http.StatusForbidden // the grant check, at the request or in the turn
			case errors.Is(err, store.ErrNotFound):
				code = http.StatusNotFound
			case errors.Is(err, store.ErrBudget):
				// Not 429: retrying the same read or changeset meets the same budget.
				writeErr(w, http.StatusUnprocessableEntity, "error[R0101] "+err.Error())
				return
			case errors.Is(err, store.ErrCompacted):
				code = http.StatusGone
			case errors.Is(err, errBadRequest):
				code = http.StatusBadRequest
			}
			writeErr(w, code, err.Error())
		}
	}
}

var errBadRequest = errors.New("bad request")

func bad(format string, a ...any) error {
	return fmt.Errorf("%w: %s", errBadRequest, fmt.Sprintf(format, a...))
}

func writeErr(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(Error{Error: msg})
}

func writeJSON(w http.ResponseWriter, v any) error {
	w.Header().Set("Content-Type", "application/json")
	return json.NewEncoder(w).Encode(v)
}

func (s *Server) read(r *http.Request) (store.View, error) {
	return s.Store.Read(r.Context(), s.Budget)
}

// kindIn resolves a tenant path and a kind name in it.
func kindIn(v store.View, tenant, kind string) (store.Tenant, kinds.KindRev, error) {
	if tenant == "" || kind == "" {
		return store.Tenant{}, kinds.KindRev{}, bad("tenant and kind are required")
	}
	t, err := v.Tenant(tenant)
	if err != nil {
		return store.Tenant{}, kinds.KindRev{}, err
	}
	kr, err := v.Kind(t.ID, kind)
	return t, kr, err
}

// Show turns a stored object into the API's form, with today's references (ShowAt).
func Show(v store.View, o store.Object) (Object, error) { return ShowAt(v, o, nil) }

func (s *Server) object(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	var oid ident.ID
	if id := q.Get("id"); id != "" {
		x, err := ident.Parse(id)
		if err != nil {
			return bad("%v", err)
		}
		oid = x
	}
	// One view for the read point, the read and showing it: a second read here would be a
	// second reader for one request.
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	var rp *ReadPoint
	if a := q.Get("at"); a != "" {
		x, err := readPoint(v, a)
		if err != nil {
			return err
		}
		rp = &x
	}
	var o store.Object
	if !oid.IsZero() {
		if err := scopeID(v, r, oid); err != nil {
			return err
		}
	}
	switch {
	case !oid.IsZero() && rp != nil:
		o, err = v.AsOf(rp.Index, oid)
	case !oid.IsZero():
		o, err = v.ObjectByID(oid)
	default:
		var t store.Tenant
		var kr kinds.KindRev
		t, kr, err = kindIn(v, q.Get("tenant"), q.Get("kind"))
		if err == nil {
			if ok, merr := mayRead(v, r, t.ID); merr != nil || !ok || !mayReadKind(r, kr.Name) {
				return hide(r, true, orElse(merr, store.ErrNotFound))
			}
			if rp != nil {
				o, err = v.ObjectAsOf(rp.Index, t.ID, kr.Kind, q.Get("name"))
			} else if o, err = v.Object(t.ID, kr.Kind, q.Get("name")); err != nil {
				err = fmt.Errorf("%s %s in %s: %w", kr.Name, q.Get("name"), t.Path, err)
			}
		}
	}
	if err != nil {
		return hide(r, rp != nil, err)
	}
	if ok, err := mayRead(v, r, o.Tenant); err != nil || !ok {
		return hide(r, true, orElse(err, store.ErrNotFound))
	}
	var out Object
	if rp != nil {
		out, err = ShowAt(v, o, &rp.Index)
		out.ReadPoint = rp
	} else {
		out, err = Show(v, o)
	}
	if err != nil {
		return err
	}
	if err := scopeRefs(v, r, &out); err != nil {
		return err
	}
	out.Held = heldFor(out.Kind)
	if rp == nil && o.State == store.Retiring {
		if out.HeldBy, err = holdLines(v, o.ID); err != nil {
			return err
		}
	}
	return writeJSON(w, out)
}

// holdLines says what holds a retiring object, for a read and for explain: its referrers
// and the decisions that belong to it (plans/controllers.md, slice 1).
func holdLines(v store.View, id ident.ID) ([]string, error) {
	hs, err := admission.Holds(v, id)
	return admission.HoldLines(hs, 16), err
}

// heldKinds are the kinds whose work is written outside the machine: a restored control
// plane shows on each why that work waits. The sentence is made when the object is read, so
// it goes when the hold is lifted and nothing is stored for it.
var heldKinds = map[string]bool{"domain": true, "certificate": true, "route": true, "dns_record": true}

func heldFor(kind string) string {
	if held, why := restore.Held(); held && heldKinds[kind] {
		return why
	}
	return ""
}

// restoreLive answers POST /v1/restore/live: a person says this restored control plane is
// the live one, and its outward writes start. Who and when are recorded in the marker and in
// the server's log. An agent's or a node's token cannot do it.
func (s *Server) restoreLive(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if p.Person == "" || p.Agent != "" || p.Node != "" || p.Controller != "" || p.Release {
		writeErr(w, http.StatusForbidden, "error[A0101] only a person may say a restored control plane is the live one; this token is "+p.Actor())
		return nil
	}
	m, err := restore.Lift(p.Actor(), time.Now())
	if err != nil {
		writeErr(w, http.StatusConflict, err.Error())
		return nil
	}
	fmt.Printf("restored: %s said this control plane is the live one at %s; writes outside this machine (DNS records, certificate orders) run from now\n", m.LiftedBy, m.LiftedAt.Format(time.RFC3339))
	return writeJSON(w, RestoreLive{By: m.LiftedBy, At: *m.LiftedAt, Backup: m.Backup})
}

func (s *Server) objects(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	var rp *ReadPoint
	if a := q.Get("at"); a != "" {
		x, err := readPoint(v, a)
		if err != nil {
			return err
		}
		rp = &x
	}
	t, kr, err := kindIn(v, q.Get("tenant"), q.Get("kind"))
	if err != nil {
		return hide(r, rp != nil, err)
	}
	if ok, err := mayRead(v, r, t.ID); err != nil || !ok || !mayReadKind(r, kr.Name) {
		return hide(r, true, orElse(err, store.ErrNotFound))
	}
	// Every page, within the request's read budget: one page would show a retiring object and
	// not its live namesake on the next (slice 3's verification).
	var objs []store.Object
	for at := (store.Position{}); !at.Done(); {
		var page []store.Object
		if rp != nil {
			page, at, err = v.ListAsOf(rp.Index, t.ID, kr.Kind, at, 0)
		} else {
			page, at, err = v.List(t.ID, kr.Kind, at, 0)
		}
		if err != nil {
			return hide(r, rp != nil, err)
		}
		objs = append(objs, page...)
	}
	out := []Object{}
	for _, o := range objs {
		var x Object
		if rp != nil {
			x, err = ShowAt(v, o, &rp.Index)
			x.ReadPoint = rp
		} else {
			x, err = Show(v, o)
		}
		if err != nil {
			return err
		}
		if err := scopeRefs(v, r, &x); err != nil {
			return err
		}
		out = append(out, x)
	}
	return writeJSON(w, out)
}

// history shows each revision as it was at its own index: in its kind revision then, with the
// references it held then (one reference read per revision, within the read's budget).
func (s *Server) history(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	id, err := ident.Parse(r.URL.Query().Get("id"))
	if err != nil {
		return bad("%v", err)
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	// The scope first: History's cost grows with the object's history, so a scoped token must
	// not reach it for an object it may not read.
	if err := scopeID(v, r, id); err != nil {
		return err
	}
	objs, err := v.History(id)
	if err != nil {
		return hide(r, false, err)
	}
	if len(objs) > 0 {
		if ok, err := mayRead(v, r, objs[0].Tenant); err != nil || !ok {
			return hide(r, true, orElse(err, store.ErrNotFound))
		}
	}
	out := []Object{}
	kindHist := map[ident.ID][]store.Object{}
	for _, o := range objs {
		x, err := ShowAt(v, o, &o.Index)
		if err != nil {
			return err
		}
		if err := scopeRefs(v, r, &x); err != nil {
			return err
		}
		if x.Migration, err = migrationOf(v, o, x.KindID, kindHist); err != nil {
			return err
		}
		out = append(out, x)
	}
	return writeJSON(w, out)
}

// migrationOf names the migration that wrote revision o of an object of the kind object kind,
// or nil. A changeset that changes a kind writes no object of it (P0518), so an object's
// revision that shares its changeset and log index with a revision of the kind object is a
// move row of that change's migration (ADR 0002: the migration appears in each object's
// history as its own entry). The kind object's history is read once per request.
func migrationOf(v store.View, o store.Object, kind ident.ID, cache map[ident.ID][]store.Object) (*MigrationRef, error) {
	if o.Changeset.IsZero() {
		return nil, nil
	}
	hist, ok := cache[kind]
	if !ok {
		h, err := v.History(kind)
		if err != nil {
			return nil, err
		}
		hist = h
		cache[kind] = hist
	}
	for _, ko := range hist {
		if ko.Changeset != o.Changeset || ko.Index != o.Index {
			continue
		}
		kr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, err
		}
		return &MigrationRef{Changeset: o.Changeset, By: v.ActorName(ko.Writer), Kind: kr.Name, To: kr.N}, nil
	}
	return nil, nil
}

// changesetPage is the most changesets one GET /v1/changesets returns. Each costs two rows of
// the read's budget (its record and its outcome count), so a page stays well under 10,000.
const changesetPage = 1000

// changesets is GET /v1/changesets?tenant=T[&after=ID][&limit=N]: a tenant's changesets in
// identity order, a page at a time. A page shorter than the limit is the last.
func (s *Server) changesets(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	var after ident.ID
	if a := q.Get("after"); a != "" {
		x, err := ident.Parse(a)
		if err != nil {
			return bad("after: %v", err)
		}
		after = x
	}
	limit := changesetPage
	if l := q.Get("limit"); l != "" {
		n, err := strconv.Atoi(l)
		if err != nil || n < 1 {
			return bad("limit must be a positive integer")
		}
		limit = min(n, changesetPage)
	}
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	// A token below the root lists its own tenants' changesets, and gets H0101 for any other.
	t, err := tenantIn(v, r, q.Get("tenant"))
	if err != nil {
		return err
	}
	recs, err := v.Changesets(t.ID, after, limit)
	if err != nil {
		return err
	}
	out := []Changeset{}
	for _, c := range recs {
		n, err := v.OutcomeCount(c.ID)
		if err != nil {
			return err
		}
		actor := v.ActorName(c.Writer)
		if !c.Agent.IsZero() {
			actor = v.ActorName(c.Agent)
		}
		out = append(out, Changeset{ID: c.ID, Writer: v.ActorName(c.Writer), WriterID: c.Writer, Agent: view.AgentName(v, c.Agent), Actor: actor, RequestID: c.RequestID,
			Approval: c.Approval, DiffHash: c.DiffHash.String(), Changes: c.Changes, Outcomes: n, Index: c.Index})
	}
	return writeJSON(w, out)
}

// decisionPage is the most decisions one request returns; the client pages.
const decisionPage = 1000

// decisions lists decisions after a log index ("57", in the current generation, or "1.57"),
// filtered by tenant, target (an identity, or a workload's name in the tenant), kind and
// controller.
func (s *Server) decisions(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	after := rev.Index{Gen: v.Index().Gen}
	if a := q.Get("after"); a != "" {
		if strings.Contains(a, ".") {
			x, err := rev.ParseIndex(a)
			if err != nil {
				return bad("after: %v", err)
			}
			after = x
		} else {
			n, err := strconv.ParseUint(a, 10, 64)
			if err != nil {
				return bad("after: %q is a log index, such as 57 or 1.57", a)
			}
			after.I = n
		}
	}
	limit := decisionPage
	if l := q.Get("limit"); l != "" {
		n, err := strconv.Atoi(l)
		if err != nil || n < 1 {
			return bad("limit must be a positive integer")
		}
		limit = min(n, decisionPage)
	}
	var f store.DecisionFilter
	f.Kind = q.Get("kind")
	if c := q.Get("controller"); c != "" {
		id, err := s.Admit.ControllerID(v, c)
		if err != nil {
			return bad("controller %q: %v", c, err)
		}
		f.Controller = id
	}
	// A token below the root lists the decisions of one of its tenants, its line's own when it
	// names none, and gets H0101 for a tenant or a target it may not read.
	tq := q.Get("tenant")
	if sc := scopeOf(r); tq == "" && sc != nil && !sc.All {
		tq = sc.Path
	}
	if tq != "" {
		tn, err := tenantIn(v, r, tq)
		if err != nil {
			return err
		}
		f.Tenant = tn.ID
	}
	if t := q.Get("target"); t != "" {
		id, err := ident.Parse(t)
		if err != nil {
			return bad("target: %v", err)
		}
		if err := scopeID(v, r, id); err != nil {
			return err
		}
		f.Target = id
	}
	if wl := q.Get("workload"); wl != "" {
		if f.Tenant.IsZero() {
			return bad("workload needs tenant")
		}
		root, err := v.Tenant("root")
		if err != nil {
			return err
		}
		kr, err := v.Kind(root.ID, "workload")
		if err != nil {
			return err
		}
		o, err := v.Object(f.Tenant, kr.Kind, wl)
		if err != nil {
			return hide(r, false, err)
		}
		if !f.Target.IsZero() && f.Target != o.ID {
			return bad("workload %s is %s, not the target %s", wl, o.ID, f.Target)
		}
		f.Target = o.ID
	}
	recs, err := v.Decisions(after, f, limit)
	if err != nil {
		return err
	}
	out := []Decision{}
	for _, d := range recs {
		x := Decision{ID: d.ID, Index: d.Index, Controller: v.ActorName(d.Controller), ControllerID: d.Controller, Target: d.Target, RequestID: d.RequestID,
			Reason: d.Reason, Rows: d.Rows, Trigger: d.Trigger, ReadAt: d.ReadAt, DeclRev: d.DeclRev, Cause: cause(v, d)}
		if scoped(r) {
			// The change that invoked the controller may be to an object of a tenant this
			// token does not read, such as a node's session in the root: its cause says so,
			// and the trigger keeps its index and leaves the row out.
			x.Cause = view.CauseIn(v, d, func(t ident.ID) bool { return mayShow(v, r, t) })
			if d.Trigger != nil && x.Cause != cause(v, d) {
				tr := *d.Trigger
				tr.Row = ident.ID{}
				x.Trigger = &tr
			}
		}
		if t, err := v.TenantByID(d.Tenant); err == nil {
			x.Tenant = t.Path
		}
		if !d.Target.IsZero() {
			if o, err := v.ObjectByID(d.Target); err == nil {
				x.TargetName = o.Name
				if kr, err := v.KindRev(o.KindRev); err == nil {
					x.TargetKind = kr.Name
				}
			}
		}
		out = append(out, x)
	}
	return writeJSON(w, out)
}

// maxSubscriptions is how many subscriptions one actor holds open at once, through all its
// tokens (plans/two-tenants.md, slice R2). A fifth is refused at once with 429.
const maxSubscriptions = 4

// subscribe streams each change after from, filtered by tenant and kind. A token whose line
// holds below the root is sent the changes to objects of its own tenants only, never a
// secret's, and gets H0101 for a tenant it may not read (plans/two-tenants.md, slice R2).
func (s *Server) subscribe(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	q := r.URL.Query()
	from := rev.Index{Gen: rev.First}
	if f := q.Get("from"); f != "" {
		x, err := rev.ParseIndex(f)
		if err != nil {
			return bad("%v", err)
		}
		from = x
	}
	var filter store.Filter
	if q.Get("tenant") != "" || q.Get("kind") != "" {
		v, err := s.read(r)
		if err != nil {
			return err
		}
		tenant := q.Get("tenant")
		var t store.Tenant
		if tenant == "" {
			t, err = v.Tenant(kinds.RootTenant)
		} else if t, err = tenantIn(v, r, tenant); err == nil {
			filter.Tenant = t.ID
		}
		if err == nil && q.Get("kind") != "" {
			var kr kinds.KindRev
			if !mayReadKind(r, q.Get("kind")) {
				err = hidden{}
			} else if kr, err = v.Kind(t.ID, q.Get("kind")); err == nil {
				filter.Kind = kr.Kind
			}
		}
		v.Close()
		if err != nil {
			return err
		}
	}
	s.subsMu.Lock()
	if s.subs[p.ID] >= maxSubscriptions {
		s.subsMu.Unlock()
		writeErr(w, http.StatusTooManyRequests, fmt.Sprintf("%s holds %d subscriptions open, the most one actor may: end one before opening another", p.Actor(), maxSubscriptions))
		return nil
	}
	if s.subs == nil {
		s.subs = map[ident.ID]int{}
	}
	s.subs[p.ID]++
	s.subsMu.Unlock()
	defer func() {
		s.subsMu.Lock()
		if s.subs[p.ID]--; s.subs[p.ID] <= 0 {
			delete(s.subs, p.ID)
		}
		s.subsMu.Unlock()
	}()
	ch, err := s.Store.Subscribe(r.Context(), from, filter)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "application/x-ndjson")
	enc := json.NewEncoder(w)
	fl, _ := w.(http.Flusher)
	narrow := scoped(r)
	for c := range ch {
		out := Change{Index: c.Index, Op: string(c.Op), Object: Object{ID: c.Object.ID, TenantID: c.Object.Tenant,
			KindID: c.Object.Kind, KindRev: c.Object.KindRev, Name: c.Object.Name, Rev: c.Object.Rev, Index: c.Object.Index,
			WriterID: c.Object.Writer, Changeset: c.Object.Changeset, State: c.Object.State.String(), Fields: []Field{}}}
		if narrow {
			// Each change is checked against the token's scope in a view of its own: a change it
			// may not read is not sent, and nothing says it was left out. A change whose check
			// cannot be read ends the stream, so nothing is sent unchecked.
			v, err := s.read(r)
			if err != nil {
				return nil
			}
			full, err := Show(v, c.Object)
			show := err == nil && mayShow(v, r, c.Object.Tenant) && mayReadKind(r, full.Kind)
			if show {
				err = scopeRefs(v, r, &full)
			}
			v.Close()
			if err != nil {
				return nil
			}
			if !show {
				continue
			}
			out.Object = full
		} else if v, err := s.read(r); err == nil {
			if full, err := Show(v, c.Object); err == nil {
				out.Object = full
			}
			v.Close()
		}
		if err := enc.Encode(out); err != nil {
			return nil
		}
		if fl != nil {
			fl.Flush()
		}
	}
	return nil
}

func (s *Server) status(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	st := s.Store.Status()
	figs := st.Figures
	if s.Admit != nil {
		figs = append(figs, s.Admit.Figures()...)
	}
	if s.Figures != nil {
		figs = append(figs, s.Figures()...)
	}
	figs = append(figs, s.backupFigures(r)...) // backups.go
	out := make([]Figure, 0, len(figs))
	for _, f := range figs {
		out = append(out, Figure{f.Name, f.Value})
	}
	return writeJSON(w, out)
}

func (s *Server) snapshot(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	x, err := s.Store.Snapshot(context.WithoutCancel(r.Context()))
	if err != nil {
		return err
	}
	return writeJSON(w, SnapshotReply{Index: x})
}

// fieldName names a field, or a record's sub-field as "field.sub": a reference's field on
// the wire, beside its position.
func fieldName(kr kinds.KindRev, id kinds.FieldID) string {
	n, _ := kinds.RefFieldName(kr, id)
	return n
}

// body decodes a request body of at most entry.MaxBytes.
func body(w http.ResponseWriter, r *http.Request, v any) error {
	b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, entry.MaxBytes))
	if err != nil {
		return bad("the body: %v", err)
	}
	if where := kinds.CheckText(b); where != "" {
		return bad("error[%s] the body holds text that is not valid UTF-8: %s", kinds.CodeText, where)
	}
	if err := json.Unmarshal(b, v); err != nil {
		return bad("the body is not JSON of the right shape: %v", err)
	}
	return nil
}

// writeIn is the grant check at the request for a write whose tenant is in its body: authAs
// ran it before the body was read, on the token line's own tenant, and this runs it on the
// body's (authz.Check). A refused actor takes no turn; the check in the turn decides
// (admission, grants.go).
func (s *Server) writeIn(r *http.Request, p authz.Principal, op authz.Op, tenant string) error {
	return s.Authz.Authorize(r.Context(), authz.Request{Principal: p, Tenant: tenant, Op: op})
}

func (s *Server) plan(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	var req admission.PlanRequest
	if err := body(w, r, &req); err != nil {
		return err
	}
	if err := s.writeIn(r, p, authz.Plan, req.Tenant); err != nil {
		return err
	}
	pl, err := s.Admit.Plan(r.Context(), p, req)
	if err != nil {
		return err
	}
	return writeJSON(w, pl)
}

func (s *Server) apply(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	var req admission.ApplyRequest
	if err := body(w, r, &req); err != nil {
		return err
	}
	if err := s.writeIn(r, p, authz.Apply, req.Tenant); err != nil {
		return err
	}
	ctx := r.Context()
	if s.hold.wait(s.TestHooks, p) {
		// A held write stands for one whose turn was given out before its token's removal
		// ended its request (endWithout): once a turn starts it runs to its reply.
		ctx = context.WithoutCancel(ctx)
	}
	res, err := s.Admit.Apply(ctx, p, req)
	if err != nil {
		return err
	}
	crashpoint.Hit("reply-before")
	return writeJSON(w, res)
}

func (s *Server) approve(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	var req admission.ApproveRequest
	if err := body(w, r, &req); err != nil {
		return err
	}
	if err := s.writeIn(r, p, authz.Approve, req.Tenant); err != nil {
		return err
	}
	res, err := s.Admit.Approve(r.Context(), p, req)
	if err != nil {
		return err
	}
	return writeJSON(w, res)
}

// testHold holds one actor's applies after their check at the request and before they join
// the write queue, until released: the fallback G1.6 names (plans/two-tenants.md), so that a
// token's line can be removed while its write waits, and the write then meet the check in its
// turn. Served only under the test hooks. A held write is not ended by its token's removal.
type testHold struct {
	mu      sync.Mutex
	actor   string        // the actor whose applies are held, as Principal.Actor; "" holds none
	release chan struct{} // closed to release every held write
	held    int           // writes held now
}

// wait holds p's apply while p's actor is armed, and says whether it held it.
func (h *testHold) wait(hooks bool, p authz.Principal) bool {
	if !hooks {
		return false
	}
	h.mu.Lock()
	if h.actor == "" || h.actor != p.Actor() {
		h.mu.Unlock()
		return false
	}
	ch := h.release
	h.held++
	h.mu.Unlock()
	<-ch
	h.mu.Lock()
	h.held--
	h.mu.Unlock()
	return true
}

// HoldReply is POST /v1/test/hold's reply: the actor held, and how many writes are held now.
type HoldReply struct {
	Actor string `json:"actor"`
	Held  int    `json:"held"`
}

// testHoldRoute is POST /v1/test/hold: ?actor=NAME holds that actor's applies from now on,
// ?release=1 releases every held write and holds none, and with neither it only answers.
func (s *Server) testHoldRoute(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	h := &s.hold
	h.mu.Lock()
	switch {
	case q.Get("release") != "":
		if h.release != nil {
			close(h.release)
		}
		h.actor, h.release = "", nil
	case q.Get("actor") != "":
		if h.release == nil {
			h.release = make(chan struct{})
		}
		h.actor = q.Get("actor")
	}
	rep := HoldReply{Actor: h.actor, Held: h.held}
	h.mu.Unlock()
	return writeJSON(w, rep)
}

// CheckReply is GET /v1/check/outcomes.
type CheckReply struct {
	Changesets      int `json:"changesets"`
	WithoutOutcomes int `json:"without_outcomes"`
}

func (s *Server) checkOutcomes(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	v, err := s.Store.Read(r.Context(), store.Budget{Rows: 1_000_000, Time: 10 * time.Second})
	if err != nil {
		return err
	}
	defer v.Close()
	n, without, err := v.WithoutOutcomes()
	if err != nil {
		return err
	}
	return writeJSON(w, CheckReply{n, without})
}

// CrashRequest is POST /v1/test/crash.
type CrashRequest struct {
	Point string `json:"point"`
	N     int    `json:"n"`
}

func (s *Server) testCrash(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	var req CrashRequest
	if err := body(w, r, &req); err != nil {
		return err
	}
	if !slices.Contains(s.Known, req.Point) {
		return bad("no crash point %q; known: %s", req.Point, strings.Join(s.Known, ", "))
	}
	crashpoint.Arm(req.Point, req.N)
	return writeJSON(w, req)
}

// sourceText shows a source position as "path:line".
func sourceText(s *entry.Source) string {
	if s == nil {
		return ""
	}
	return fmt.Sprintf("%s:%d", s.Path, s.Line)
}

package api

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/session"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// loopbackPeer says whether a request's peer address is a loopback IP.
func loopbackPeer(remote string) bool {
	host, _, err := net.SplitHostPort(remote)
	return err == nil && nodeproto.LoopbackIP(host)
}

// connect is the node protocol's upgrade route. It checks the token itself, since its errors
// are plain HTTP answers before the upgrade, then hands the connection to the registry. It is
// not wrapped in a body limit or a timeout: the connection lives as long as the session.
func (s *Server) connect(w http.ResponseWriter, r *http.Request) {
	// A node's session over plain HTTP is served only to a peer on this machine: what it
	// carries (secret values, certificate keys, the token) must not cross a network in the
	// clear. Checked first, before the token is looked at (plans/node-link.md, N0).
	if r.TLS == nil && !loopbackPeer(r.RemoteAddr) {
		writeErr(w, http.StatusForbidden, "error[A0104] a node's session over plain HTTP is served only to a peer on this machine (a loopback address); this one is at "+r.RemoteAddr+". Beyond this machine a node's session needs TLS")
		return
	}
	s.tokensNow(r.Context())
	if s.tokenRefusal(w) {
		return
	}
	tok, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	p, hash, known := s.Tokens.Find(tok)
	if ok && !known && s.enrolUnknown(r.Context()) {
		// A token added since the last enrolment: a node enrolled again after its removal.
		p, known = s.Tokens.Principal(tok)
	}
	if why := s.Tokens.WhyRefused(hash); ok && !known && why != "" {
		writeErr(w, http.StatusUnauthorized, "error[A0100] this token's line is in the control plane's token file and is refused: "+why)
		return
	}
	// A node removed after its token was: its agent, cut off when the token went, comes back
	// with that token. It gets no session; it is told once that the node was removed (S0110).
	if node, was := s.Tokens.GoneNode(hash); ok && !known && was && s.Nodes.TellRemoved(w, r, node) {
		return
	}
	if !ok || !known || p.Node == "" {
		writeErr(w, http.StatusUnauthorized, "error[A0100] a node session needs a node's bearer token, and the control plane's token file holds no node's line for this one. Check the agent's token is the one `nextgen token add --file TOKENS --node NAME` printed on the control plane's machine, with the token file the server was started with; after a restore, a node token made since the backup is not in the restored file, so add one again")
		return
	}
	if err := s.Authz.Authorize(r.Context(), authz.Request{Principal: p, Op: authz.Node}); err != nil {
		writeErr(w, http.StatusForbidden, err.Error())
		return
	}
	// A node's line with an enrol-by time that has passed opens no session for a node with no
	// recorded key: a credential file unused within its time enrols nothing, and the first
	// machine makes another (plans/second-node.md, decision 2). A node that enrolled by then,
	// and has not been removed since, reconnects as ever; a new key for it is the session's to
	// refuse (S0111). Checked before the upgrade, so no session is opened.
	if now := time.Now(); p.EnrolByPassed(now) {
		in, rec, err := s.Nodes.Node(r.Context(), p.Node)
		if err != nil {
			writeErr(w, http.StatusServiceUnavailable, "the control plane cannot read its store, to see whether node "+p.Node+" has enrolled: "+err.Error()+"; retry")
			return
		}
		if !rec || in.Key == "" || in.Removed {
			at := p.EnrolBy.UTC().Format(authz.ShowTime)
			fmt.Printf("node %s: refused before its session: its token was to enrol a first machine by %s, and none has enrolled\n", p.Node, at)
			writeErr(w, http.StatusUnauthorized, "error[A0100] node "+p.Node+"'s token was to enrol a first machine by "+at+", and no machine has enrolled as "+p.Node+" with a key the control plane records, so the token enrols nothing now. A node enrolled by that time keeps its sessions; this one has none.\n"+
				"  help: on the control plane's machine make a new credential file, valid for an hour: sudo ./nextgen/install node "+p.Node+" (or nextgen token add --file "+s.Tokens.Path()+" --node "+p.Node+" --expires 1h --out FILE --server URL --authority PIN), and give it to the second machine")
			return
		}
	}
	s.Nodes.Serve(w, r, p, session.Token{Hash: hash, Added: s.Tokens.Added(hash), File: s.Tokens.Path(), EnrolBy: p.EnrolBy}, s.Tokens.Has)
}

// tokensNow makes the tokens in force match the token file when the file has changed since
// it was read: enrolment on demand, the same for a person's, an agent's and a node's token,
// so a token added is accepted and a token removed is refused without a restart. Every
// request that carries a token calls it; it costs one stat. A file that does not read (a
// line half written) leaves the tokens in force as they were, and is tried again at most once
// a second.
func (s *Server) tokensNow(ctx context.Context) {
	if s.Enrol == nil || !s.Tokens.Changed() {
		return
	}
	s.enrolMu.Lock()
	defer s.enrolMu.Unlock()
	if !s.Tokens.Changed() || time.Since(s.lastReload) < time.Second {
		return
	}
	if _, err := s.Enrol(ctx); err != nil {
		s.lastReload = time.Now() // only a failed try is held back
		// Said of the file only when the file is what failed, not enrolment after it. A
		// failed enrolment is said too: the tokens were read, but the actors do not match them.
		if _, ferr := authz.LoadTokens(s.Tokens.Path()); ferr != nil {
			s.tokenFailed(ferr)
		} else {
			fmt.Printf("tokens: %s was read again, but enrolment after it failed, so a token added since may not work: %v\n", s.Tokens.Path(), err)
		}
		// The file may have been read before enrolment failed, and it is then not read again
		// until it changes. So the sessions of a token it no longer holds end here too: this
		// goes by the tokens in force, and ends nothing when the file did not read.
		s.endWithout()
		return
	}
	s.lastEnrol = time.Now()
	s.tokenOK()
	s.endWithout()
}

// tokenCheck looks at whether the token file can be read at all. tokensNow cannot see a file
// that is gone or closed to this user: such a file "has not changed". watchTokens calls it
// once a second, under no lock but the trouble's own.
func (s *Server) tokenCheck() {
	if err := s.Tokens.Check(); err != nil {
		s.tokenFailed(err)
		return
	}
	if s.tokenTrouble.Load() != nil && !s.Tokens.Changed() {
		s.tokenOK() // readable again and the same file as was read: nothing to read anew
	}
}

// tokenFailed records that the token file does not read, and says so once, in the log. The
// tokens last read stay in force for what is open: a node's session, a subscription. A new
// request is refused until the file reads (tokenRefusal). It fails neither wholly open nor
// wholly closed: nodes keep working through a slip, and nobody new gets in on a file the
// control plane cannot read.
func (s *Server) tokenFailed(err error) {
	why := err.Error()
	if old := s.tokenTrouble.Swap(&why); old != nil {
		return
	}
	last := "at this server's start"
	if t := s.tokenRead.Load(); t != 0 {
		last = "at " + time.Unix(t, 0).UTC().Format(time.RFC3339)
	}
	fmt.Printf("tokens: the token file %s does not read: %s. The tokens read %s stay in force for the sessions and requests that are open; every new request is refused until the file reads again. Removing the file shuts nobody out: to end a token, `nextgen token remove`; to end them all, make the file empty\n", s.Tokens.Path(), why, last)
}

// tokenOK records that the token file reads, and says so if it did not before.
func (s *Server) tokenOK() {
	s.tokenRead.Store(time.Now().Unix())
	if old := s.tokenTrouble.Swap(nil); old != nil {
		fmt.Printf("tokens: the token file %s reads again (it did not: %s); requests are answered again, by the tokens it holds now\n", s.Tokens.Path(), *old)
	}
}

// tokenRefusal refuses a request while the token file does not read, in a message that names
// the file. 503, not 401: the caller's token may be good, and an agent treats the answer as a
// control plane that is not ready and tries again.
func (s *Server) tokenRefusal(w http.ResponseWriter) bool {
	why := s.tokenTrouble.Load()
	if why == nil {
		return false
	}
	writeErr(w, http.StatusServiceUnavailable, "error[A0103] this control plane cannot read its token file "+s.Tokens.Path()+": "+*why+"\n"+
		"  It answers no new request until the file reads again; sessions that were open stay.\n"+
		"  help: on the control plane's machine, put the file back, owned by the server's user with mode 0600. The server reads it within a second, with no restart")
	return true
}

// endWithout ends what was opened with a token the file no longer holds: a node's session,
// and a person's or an agent's request that is still open, such as a subscription. It runs
// after every read of a changed token file, so a removed token's standing ends with its line.
func (s *Server) endWithout() {
	if s.Nodes != nil {
		s.Nodes.EndWithout(s.Tokens.Has)
	}
	s.openMu.Lock()
	defer s.openMu.Unlock()
	for id, o := range s.open {
		if !s.Tokens.Has(o.token) {
			o.cancel()
			delete(s.open, id)
		}
	}
}

// track records an open request by its token, so endWithout can end it; the returned
// function forgets it.
func (s *Server) track(token [32]byte, cancel context.CancelFunc) func() {
	s.openMu.Lock()
	defer s.openMu.Unlock()
	if s.open == nil {
		s.open = map[uint64]openRequest{}
	}
	s.openN++
	id := s.openN
	s.open[id] = openRequest{token, cancel}
	return func() {
		s.openMu.Lock()
		delete(s.open, id)
		s.openMu.Unlock()
	}
}

type openRequest struct {
	token  [32]byte
	cancel context.CancelFunc
}

// watchTokens looks at the token file once a second, so a removed token's open session ends
// within a second even when no other request arrives.
func (s *Server) watchTokens() {
	for range time.Tick(time.Second) {
		s.tokenCheck()
		s.tokensNow(context.Background())
	}
}

// enrolUnknown runs enrolment for an unknown bearer token on the node route, at most once a
// second. It says whether enrolment ran.
func (s *Server) enrolUnknown(ctx context.Context) bool {
	if s.Enrol == nil {
		return false
	}
	s.enrolMu.Lock()
	defer s.enrolMu.Unlock()
	if time.Since(s.lastEnrol) < time.Second {
		return false
	}
	s.lastEnrol = time.Now()
	_, err := s.Enrol(ctx)
	// This call may be the one that reads a token's removal from the file, whatever enrolment
	// then says, so the sessions of a token no longer in force end here as in tokensNow.
	s.endWithout()
	return err == nil
}

// nodeRemove answers POST /v1/node/remove?name=: decision 5 of plans/stage4.md. The node must
// have no token line left. Enrolment runs at once, retiring the node's actor and grant; then
// the sessions registry marks its node_session removed and refuses the open session S0110.
func (s *Server) nodeRemove(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	name := r.URL.Query().Get("name")
	if name == "" {
		return bad("name is required")
	}
	if s.Enrol == nil {
		return bad("this server does not remove nodes")
	}
	s.enrolMu.Lock()
	defer s.enrolMu.Unlock()
	if err := s.Tokens.Reload(); err != nil {
		return err
	}
	for _, l := range s.Tokens.Lines() {
		if l.Type == "node" && l.Name == name {
			writeErr(w, http.StatusConflict, "error[A0102] node "+name+" still has a token; run token remove --node "+name+" first")
			return nil
		}
	}
	// The node object (plans/typed-references.md, decision 11): while an object refers to it,
	// nothing is done, not even enrolment, and the session record stays.
	if s.Admit != nil {
		refs, err := s.Admit.NodeReferrers(r.Context(), name)
		if err != nil {
			return err
		}
		if len(refs) > 0 {
			writeErr(w, http.StatusConflict, "error[A0105] node "+name+" is named by "+strings.Join(refs, ", ")+"; change it first")
			return nil
		}
	}
	enrolled, err := s.Enrol(r.Context())
	if err != nil {
		return err
	}
	s.lastEnrol = time.Now()
	// Then the node object is retired, by the release's actor through admission: a gateway put
	// naming the node since the check above refuses it by the one rule (P0301), and the
	// session record is left as it is.
	retired := false
	if s.Admit != nil {
		var line string
		retired, line, err = s.Admit.RetireNode(r.Context(), name)
		var rj *admission.Rejected
		if errors.As(err, &rj) {
			writeErr(w, http.StatusConflict, "error[A0105] node "+name+" is named by an object made since node remove looked; change it first, and run node remove again. Its actor was retired; its node object and session record are as they were:\n"+err.Error())
			return nil
		}
		if err != nil {
			return err
		}
		if line != "" {
			enrolled = append(enrolled, line)
		}
	}
	found, err := s.Nodes.Remove(r.Context(), name, p.Actor())
	if err != nil {
		return err
	}
	if !found && !retired {
		writeErr(w, http.StatusNotFound, "no node "+name+" has a session record or a node object to remove")
		return nil
	}
	return writeJSON(w, map[string]any{"removed": name, "enrolled": enrolled})
}

// node answers GET /v1/node?name=: the node's recorded incarnation, its open session if any,
// and its refusals since the control plane started.
func (s *Server) node(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	name := r.URL.Query().Get("name")
	if name == "" {
		return bad("name is required")
	}
	in, ok, err := s.Nodes.Node(r.Context(), name)
	if err != nil {
		return err
	}
	if !ok {
		writeErr(w, http.StatusNotFound, "no node "+name+" has a session record or has connected since the control plane started")
		return nil
	}
	return writeJSON(w, in)
}

// live is what a view reads besides the store, with when this control plane started and
// which nodes have connected since: nothing reported before the start counts as evidence.
func (s *Server) live() view.Live {
	l := view.Live{Evidence: s.Evidence, Buckets: s.Buckets, FlipWindow: s.Timing.FlipWindow, Running: s.Running}
	if !s.StartIdx.IsZero() && s.Nodes != nil {
		l.Start = &view.Start{At: s.Started, Index: s.StartIdx, Restored: s.Restored, RestoredIndex: s.RestoredIdx}
		l.Heard = s.Nodes.Heard
	}
	return l
}

// view answers GET /v1/view?tenant=&kind=workload&name=: the workload's view.
func (s *Server) view(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	kind := q.Get("kind")
	if kind == "" {
		kind = "workload"
	}
	if kind != "workload" {
		return bad("view shows workloads only in this stage")
	}
	// A token below the root reads the view of its own tenants' workloads (plans/two-tenants.md,
	// slice R2), and gets H0101 for any other, as for one that does not exist.
	o, err := objectIn(v, r, q.Get("tenant"), kind, q.Get("name"))
	if err != nil {
		return err
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	out, err := view.BuildWorkload(v, k, s.live(), o)
	if err != nil {
		return err
	}
	if s.Controllers != nil {
		// A decision about the workload that a controller's budget holds, where a person
		// looks first. A failure to evaluate is explain's to tell.
		if held, err := s.Controllers.Held(r.Context(), v, o.ID); err == nil {
			out.Held = held
		}
	}
	return writeJSON(w, out)
}

// explain answers GET /v1/explain?changeset= | request=&actor= | id= | tenant=&kind=&name=:
// what happened, as data (view.Explanation). A request is looked up under actor, or under the
// caller's own actor when none is given.
//
// A token whose line holds below the root explains what is in its tenants (plans/two-tenants.md,
// slice R1): an object by identity or name, by the object's tenant; a changeset by its tenant;
// a request by its own actor only, and the changeset's tenant. Anything else gets H0101, the
// answer for what does not exist.
func (s *Server) explain(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	q := r.URL.Query()
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	e := view.Explainer{
		Live:    s.live(),
		Started: s.Started, StartIndex: s.StartIdx,
		Holds: holdLines,
	}
	if s.Controllers != nil {
		e.Controllers = func(v store.View, id ident.ID) (*view.ControllerSection, error) {
			return s.Controllers.Explain(r.Context(), v, id, func(t ident.ID) bool { return mayShow(v, r, t) })
		}
	}
	id := func(name string) (ident.ID, error) {
		x, err := ident.Parse(q.Get(name))
		if err != nil {
			return x, bad("%s: %v", name, err)
		}
		return x, nil
	}
	var out view.Explanation
	switch {
	case q.Get("changeset") != "":
		cs, err := id("changeset")
		if err != nil {
			return err
		}
		if scoped(r) {
			rec, ok, err := v.Changeset(cs)
			if err != nil {
				return err
			}
			if !ok || !mayShow(v, r, rec.Tenant) {
				return hidden{}
			}
		}
		out, err = e.ByChangeset(v, k, cs)
		if err != nil {
			return hide(r, false, err)
		}
	case q.Get("request") != "":
		req, err := id("request")
		if err != nil {
			return err
		}
		actor := q.Get("actor")
		if actor == "" {
			actor = p.Actor()
		}
		if scoped(r) && actor != p.Actor() {
			return hidden{} // another actor's requests are not this token's to look up
		}
		out, err = e.ByRequest(v, k, actor, req)
		if err != nil {
			return hide(r, false, err)
		}
		if scoped(r) && out.Changeset != nil {
			if _, err := tenantIn(v, r, out.Changeset.Tenant); err != nil {
				return err
			}
		}
	case q.Get("id") != "":
		x, err := id("id")
		if err != nil {
			return err
		}
		if err := scopeID(v, r, x); err != nil {
			return err
		}
		out, err = e.ByObject(v, k, x)
		if err != nil {
			return hide(r, false, err)
		}
	case q.Get("name") != "":
		o, err := objectIn(v, r, q.Get("tenant"), q.Get("kind"), q.Get("name"))
		if err != nil {
			return err
		}
		out, err = e.ByObject(v, k, o.ID)
		if err != nil {
			return err
		}
	default:
		return bad("explain needs changeset, request, id, or tenant, kind and name")
	}
	if scoped(r) {
		// A token below the root never reads a secret object through these routes, not even
		// its record (mayReadKind): a changeset's secret is named by kind and name, and its
		// story is left out.
		for i, t := range out.Targets {
			if t.Object.Kind == secretKind {
				out.Targets[i] = view.Story{Object: view.ObjectFacts{Kind: t.Object.Kind, Name: t.Object.Name},
					Decisions: []view.DecisionFact{}, Ran: []string{}, Missing: []string{}}
			}
		}
	}
	return writeJSON(w, out)
}

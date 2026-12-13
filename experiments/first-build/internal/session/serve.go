package session

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/http"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/decider"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/evidence"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Token is the token a node's connection was upgraded with.
type Token struct {
	Hash  [32]byte // its SHA-256: the session ends when the token file no longer holds its line (EndWithout)
	Added string   // when its line was added (authz.Tokens.Added); a new key needs it after the recorded key was last seen
	File  string   // the token file, named in S0111's message
	// EnrolBy is the line's enrol-by time (authz.Principal.EnrolBy); zero, none. Past it, the
	// token brings no new key: only the node's recorded key opens a session with it
	// (plans/second-node.md, decision 2). With no recorded key, the API refuses it first.
	EnrolBy time.Time
}

// Serve runs one node connection: the upgrade, the Hello, the session's opening, then the
// loop. p is the token's principal, which names the node, and tok the token. held is asked
// once more after the session opens, for a token removed between the upgrade and the opening.
// It returns when the connection ends.
func (r *Registry) Serve(w http.ResponseWriter, req *http.Request, p authz.Principal, tok Token, held func([32]byte) bool) {
	token := tok.Hash
	nc, err := nodeproto.Accept(w, req)
	if err != nil {
		return
	}
	defer nc.Close()
	nc.SetReadDeadline(time.Now().Add(helloWithin))
	m, err := nc.Recv()
	if err != nil || m.Hello == nil {
		return
	}
	heardAt := time.Now()
	h := m.Hello
	refuse := func(n *node, code string, retry time.Duration, stopAll bool, format string, args ...any) {
		msg := fmt.Sprintf(format, args...)
		if n != nil {
			r.mu.Lock()
			n.refusals++
			r.mu.Unlock()
		}
		r.logf("node %s: refused %s %s", h.Node, code, msg)
		nc.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: code, Message: msg, RetryAfterMs: retry.Milliseconds(), StopAll: stopAll}})
	}
	if h.Node != p.Node {
		refuse(nil, "S0103", 0, false, "the token is for node %s; the agent says it is node %s", p.Node, h.Node)
		return
	}
	r.mu.Lock()
	started, cluster := r.started, r.cluster
	var n *node
	if started {
		n = r.nodeLocked(h.Node)
	}
	r.mu.Unlock()
	if !started {
		refuse(nil, "S0104", 200*time.Millisecond, false, "the control plane is starting; retry in 0.2 s")
		return
	}
	protocol, code, msg := nodeproto.Negotiate(h, cluster)
	if code != "" {
		refuse(nil, code, 0, false, "%s", msg)
		return
	}
	// The node's key: the hello proves it over this connection's nonce (decision 3) and, over
	// TLS, its channel binding as this end computed it (protocol 10), so a hello relayed from
	// another TLS connection fails here.
	if h.Run.IsZero() {
		refuse(n, "S0109", 0, false, "the hello carries no run identity")
		return
	}
	if err := nodeproto.VerifyProof(nc.Nonce(), nc.Binding(), h); err != nil {
		refuse(n, "S0109", 0, false, "node %s: %v", h.Node, err)
		return
	}

	// What the Hello publishes for the path between nodes (path.go), recorded by open.
	pub := meshOf(h, protocol, req.RemoteAddr)
	if pub.note != "" {
		r.logf("node %s: %s", h.Node, pub.note)
	}
	c, lossAll, restarted, ok := r.open(n, nc, h, tok, protocol, pub, refuse)
	if !ok {
		return
	}
	if held != nil && !held(token) {
		r.logf("node %s: session %s ended as it opened: its token is no longer in the token file", n.name, c.sess)
		r.close(n, c, false)
		return
	}
	r.mu.Lock()
	prefix := r.prefix
	addr := netaddr.Node(prefix, p.ID).String()
	n.hello.address = addr
	r.mu.Unlock()
	r.logf("node %s: session %s opened for incarnation %s", n.name, c.sess, h.Incarnation)
	if err := nc.Send(nodeproto.Msg{Welcome: &nodeproto.Welcome{Session: c.sess,
		PingMs: r.o.Timing.Ping.Milliseconds(), SilenceMs: r.o.Timing.Silence.Milliseconds(),
		ReconnectMs: r.o.Timing.ReconnectBase.Milliseconds(), ReconnectCapMs: r.o.Timing.ReconnectCap.Milliseconds(),
		Protocol: protocol, ClusterVersion: cluster, Prefix: prefix.String(), NodeAddress: addr}}); err != nil {
		r.close(n, c, false)
		return
	}
	// The Hello's inventory is the session's first report.
	r.count(n, c, evidence.Input{Node: n.name, Session: c.sess, TickAt: heardAt, TickKnown: true,
		Executions: h.Inventory, LossAll: lossAll, Restarted: restarted}, c.version)
	r.placeableChanged()
	// What every other node is sent for the path follows from this session's protocol and
	// record (path.go): each rebuilds its set now, not at its next keepalive.
	r.Kick()
	go r.writer(n, c)
	r.reader(n, c)
}

type refuseFunc func(n *node, code string, retry time.Duration, stopAll bool, format string, args ...any)

// open decides the session under the node's mutex: the recorded incarnation, then the write
// if any, then the new current session. lossAll is true when the Hello's inventory is the
// whole truth about the node: a first join or a takeover, where the new incarnation cannot
// hold the old one's executions, or a new boot of the same incarnation (restarted).
//
// An incarnation is bound to the key recorded with it: another key is refused S0109
// (decision 3). A second live process of the recorded incarnation, with another run, is
// refused S0108 while the first one's connection is open; the open session is kept
// (decision 4). The same run again replaces its own connection.
//
// A takeover with a new key needs a token for the node added after the recorded key was last
// seen live (n.seen), or it is refused S0111 (plans/node-link.md, N3): a stolen token without
// the key cannot take the node over, and a reinstalled machine needs a token added after its
// old agent was last seen. A first join, a join after removal, and a takeover with the
// recorded key are not asked.
//
// What the Hello publishes for the path between nodes, m, goes into the decision each case
// writes, and only where it differs from the record (plans/release-12.md, decision 8). The
// same agent again with nothing changed writes nothing; with a new key or endpoint, or a boot
// recorded, it writes one decision.
func (r *Registry) open(n *node, nc *nodeproto.Conn, h *nodeproto.Hello, tok Token, protocol int, m mesh, refuse refuseFunc) (*conn, bool, bool, bool) {
	token := tok.Hash
	n.open.Lock()
	defer n.open.Unlock()
	ctx := r.ctx
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		refuse(n, "S0104", 200*time.Millisecond, false, "the control plane cannot read its store: %v", err)
		return nil, false, false, false
	}
	ns, recorded, err := view.ReadNodeSession(v, r.k, h.Node)
	ns = ns.WithMesh(r.k)
	v.Close()
	if err != nil {
		refuse(n, "S0104", 200*time.Millisecond, false, "the control plane cannot read its store: %v", err)
		return nil, false, false, false
	}
	raw := func(x any) json.RawMessage { b, _ := json.Marshal(x); return b }
	agent := h.Agent
	if len(agent) > 128 {
		agent = agent[:128]
	}
	key := nodeproto.Fingerprint(h.Key)
	lossAll, restarted := false, false
	boot := ""
	if !h.Boot.IsZero() {
		boot = h.Boot.String()
	}
	// withMesh adds to fields what m changes over the record rec, and to reason what it says.
	withMesh := func(reason string, fields map[string]json.RawMessage, rec view.NodeSession) string {
		ch := m.fields(rec)
		if len(ch) == 0 {
			return reason
		}
		for f, val := range ch {
			fields[f] = raw(val)
		}
		return reason + "; " + m.phrase()
	}
	switch {
	case !recorded:
		fields := map[string]json.RawMessage{
			"node": raw(h.Node), "incarnation": raw(h.Incarnation.String()), "agent": raw(agent), "key": raw(key), "boot": raw(boot)}
		reason := withMesh(fmt.Sprintf("node %s joined: first session, agent %s, key %s", h.Node, agent, key), fields, view.NodeSession{})
		d := admission.Decision{RequestID: ident.New(), Reason: reason,
			Rows: []admission.DecisionRow{{Op: "insert", Kind: "node_session", Name: h.Node, Fields: fields}}}
		if !r.decide(n, d, refuse) {
			return nil, false, false, false
		}
		lossAll = true
	case ns.Removed:
		// The node was removed, and has been enrolled again: a first join under the same name.
		replaced := append(slices.Clone(ns.Replaced), ns.Incarnation.String())
		if len(replaced) > replacedKept {
			replaced = replaced[len(replaced)-replacedKept:]
		}
		fields := map[string]json.RawMessage{
			"incarnation": raw(h.Incarnation.String()), "agent": raw(agent), "key": raw(key), "state": raw("joined"), "replaced": raw(replaced), "boot": raw(boot)}
		reason := withMesh(fmt.Sprintf("node %s joined again after its removal: agent %s, key %s", h.Node, agent, key), fields, ns)
		d := admission.Decision{RequestID: ident.New(), Reason: reason,
			Rows: []admission.DecisionRow{{Op: "update", Kind: "node_session", ID: ns.Object.ID, Prev: ns.Object.Rev, Fields: fields}}}
		if !r.decide(n, d, refuse) {
			return nil, false, false, false
		}
		lossAll = true
	case ns.Incarnation == h.Incarnation && ns.Key != key:
		refuse(n, "S0109", 0, false, "incarnation %s of node %s is bound to key %s; this hello proves key %s",
			h.Incarnation, h.Node, ns.Key, key)
		return nil, false, false, false
	case ns.Incarnation == h.Incarnation:
		// The same agent again: no write. The same run replaces its open connection, if any; a
		// second process is refused while the first one's connection is open.
		r.mu.Lock()
		live := n.cur
		open := live != nil && !live.closed
		r.mu.Unlock()
		if open && live.run != h.Run {
			refuse(n, "S0108", time.Second, false, "node %s has a live connection, session %s, from another process of incarnation %s (run %s); a second process is refused while it is open",
				h.Node, live.sess, h.Incarnation, live.run)
			return nil, false, false, false
		}
		// A new boot of the node: the executions it lacks are gone with the old boot. A boot
		// the server has not seen before (an agent that sent none, then one) is recorded only.
		// A new key or endpoint for the path is recorded in the same decision, or alone.
		fields := map[string]json.RawMessage{}
		reason := ""
		if boot != "" && boot != ns.Boot {
			fields["boot"] = raw(boot)
			reason = fmt.Sprintf("node %s: boot %s recorded", h.Node, boot)
			if ns.Boot != "" {
				reason = fmt.Sprintf("node %s restarted: boot %s, after boot %s", h.Node, boot, ns.Boot)
				lossAll, restarted = true, true
			}
		}
		if reason == "" {
			reason = withMesh(fmt.Sprintf("node %s: the same agent again, run %s", h.Node, h.Run), fields, ns)
		} else {
			reason = withMesh(reason, fields, ns)
		}
		if len(fields) > 0 {
			d := admission.Decision{RequestID: ident.New(), Reason: reason,
				Rows: []admission.DecisionRow{{Op: "update", Kind: "node_session", ID: ns.Object.ID, Prev: ns.Object.Rev, Fields: fields}}}
			if !r.decide(n, d, refuse) {
				return nil, false, false, false
			}
		}
	case slices.Contains(ns.Replaced, h.Incarnation.String()):
		refuse(n, "S0102", 0, true, "this agent (incarnation %s) was replaced on node %s by incarnation %s at %s; stop every instance",
			h.Incarnation, h.Node, ns.Incarnation, ns.Object.Index)
		return nil, false, false, false
	default:
		r.mu.Lock()
		now := r.o.Clock.Now()
		dl := r.deadlineLocked(n)
		live := ""
		if n.cur != nil {
			live = " " + n.cur.sess.String()
		} else {
			live = " from before the control plane started"
		}
		r.mu.Unlock()
		if now < dl {
			left := time.Duration(dl - now)
			refuse(n, "S0101", left, false, "node %s has a live session%s from another agent (incarnation %s); a second agent waits until it expires, %s from now",
				h.Node, live, ns.Incarnation, secs(left))
			return nil, false, false, false
		}
		if key != ns.Key && !tok.EnrolBy.IsZero() && !time.Now().Before(tok.EnrolBy) {
			refuse(n, "S0111", 0, false, "node %s's recorded key is %s, and this agent brings another key, %s, with a token that was to enrol a machine by %s, which has passed: past it, the token opens a session for the recorded key only. On an install from the bundle, sudo ./nextgen/install node %s on the control plane's machine makes a new credential file; or nextgen token add --file %s --node %s, and give the agent that token",
				h.Node, ns.Key, key, tok.EnrolBy.UTC().Format(time.RFC3339), h.Node, tok.File, h.Node)
			return nil, false, false, false
		}
		if key != ns.Key {
			r.mu.Lock()
			seen := r.startAt
			if n.seen.After(seen) {
				seen = n.seen
			}
			if n.cur != nil && !n.cur.closed {
				seen = time.Now()
			}
			r.mu.Unlock()
			if !authz.AddedAfter(tok.Added, seen) {
				added := tok.Added
				if added == "" {
					added = "at no recorded time"
				}
				refuse(n, "S0111", 0, false, "node %s's recorded key %s was last seen live at %s, and this agent brings another key, %s, with a token added %s. A new key needs a token for the node added after the recorded key was last seen: on the control plane's machine, nextgen token add --file %s --node %s, and give the agent that token; on an install from the bundle, sudo ./nextgen/install node %s makes a new credential file with one",
					h.Node, ns.Key, seen.UTC().Format(time.RFC3339Nano), key, added, tok.File, h.Node, h.Node)
				return nil, false, false, false
			}
		}
		replaced := append(slices.Clone(ns.Replaced), ns.Incarnation.String())
		if len(replaced) > replacedKept {
			replaced = replaced[len(replaced)-replacedKept:]
		}
		fields := map[string]json.RawMessage{
			"incarnation": raw(h.Incarnation.String()), "agent": raw(agent), "key": raw(key), "replaced": raw(replaced), "boot": raw(boot)}
		reason := withMesh(fmt.Sprintf("node %s taken over by incarnation %s, agent %s: the session of incarnation %s expired", h.Node, h.Incarnation, agent, ns.Incarnation), fields, ns)
		d := admission.Decision{RequestID: ident.New(), Reason: reason,
			Rows: []admission.DecisionRow{{Op: "update", Kind: "node_session", ID: ns.Object.ID, Prev: ns.Object.Rev, Fields: fields}}}
		if !r.decide(n, d, refuse) {
			return nil, false, false, false
		}
		lossAll = true
	}

	r.mu.Lock()
	r.counter++
	c := &conn{nc: nc, inc: h.Incarnation, run: h.Run, token: token, kick: make(chan struct{}, 1), done: make(chan struct{}),
		sess:   nodeproto.SessionNo{Gen: rev.Gen(r.gen), Term: r.term, N: r.counter},
		sentAt: map[instGen]uint64{}, ticks: []tick{{0, time.Now()}}, protocol: protocol, reqs: map[uint64]chan nodeproto.Output{}}
	old := n.cur
	n.cur = c
	n.heard, n.heardSet = r.o.Clock.Now(), true
	n.seen = time.Now() // the key welcomed is the recorded one from here
	classes := slices.Clone(h.Classes)
	if len(classes) > 8 {
		classes = classes[:8]
	}
	rt := h.Runtime
	if len(rt) > 128 {
		rt = rt[:128]
	}
	n.hello = helloFacts{key: key, run: h.Run, classes: classes, runtime: rt, capability: h.Capability, protocol: protocol}
	n.meshNote = m.note
	if n.inc != h.Incarnation {
		n.inc, n.told, n.filed = h.Incarnation, map[instGen]bool{}, map[instGen]bool{}
	}
	r.mu.Unlock()
	if old != nil {
		old.nc.Close() // its reader ends and sees it is no longer current
	}
	return c, lossAll, restarted, true
}

// Remove ends a node's record (decision 5): a decision marks its node_session removed, and
// the open connection is refused S0110 with stop_all. found is false for a node with no live
// record. The caller has retired the node's actor first, so the agent cannot open a session
// again with its old token.
func (r *Registry) Remove(ctx context.Context, name string, by string) (found bool, err error) {
	r.mu.Lock()
	n := r.nodes[name]
	r.mu.Unlock()
	if n != nil {
		n.open.Lock()
		defer n.open.Unlock()
	}
	v, err := r.o.Store.Read(ctx, r.o.Budget)
	if err != nil {
		return false, err
	}
	ns, rec, err := view.ReadNodeSession(v, r.k, name)
	v.Close()
	if err != nil || !rec || ns.Removed {
		return false, err
	}
	raw := func(x any) json.RawMessage { b, _ := json.Marshal(x); return b }
	d := admission.Decision{RequestID: ident.New(), Reason: fmt.Sprintf("node %s removed by %s; incarnation %s and key %s end", name, by, ns.Incarnation, ns.Key),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "node_session", ID: ns.Object.ID, Prev: ns.Object.Rev, Fields: map[string]json.RawMessage{
			"state": raw("removed")}}}}
	res, err := decider.Do(ctx, r.o.Admit, authz.Principal{Controller: admission.Sessions}, d)
	if err != nil {
		return true, err
	}
	r.logf("node %s: %s at %s", name, d.Reason, res.Index)
	r.mu.Lock()
	var c *conn
	if n != nil {
		c, n.cur = n.cur, nil
		delete(r.nodes, name)
	}
	r.mu.Unlock()
	if c != nil {
		c.nc.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: "S0110", StopAll: true,
			Message: fmt.Sprintf("node %s was removed by %s; stop every instance, delete the key and the incarnation, and exit", name, by)}})
		r.close(n, c, false)
	}
	r.placeableChanged()
	return true, nil
}

// TellRemoved answers the agent of a node that was removed (decision 5) after its token was.
// Removing a node's token ends its session at once, so `node remove`, which needs the token
// gone first, finds no session to send S0110 on, and the agent would run its instances and
// dial for ever. The agent dials again with the removed token. That token gives no standing;
// the caller here has only shown which node's it was. If that node's record is removed, and
// the Hello proves the key and incarnation the record ended with, the agent is told S0110,
// stop everything and exit, and the connection is closed: no session, no assignment, no
// secret. It says whether it answered; false leaves the caller to refuse as for any unknown
// token.
//
// A caller here holds a removed token and may not hold the key, and each answer costs a read
// of the store and a connection kept for up to helloWithin. So at most maxRemovedProofs are
// in hand at once; past that the caller is refused as for any unknown token, and a removed
// node's own agent, which dials again, is answered on a later try.
func (r *Registry) TellRemoved(w http.ResponseWriter, req *http.Request, node string) bool {
	if r.removedProofs.Add(1) > maxRemovedProofs {
		r.removedProofs.Add(-1)
		return false
	}
	defer r.removedProofs.Add(-1)
	v, err := r.o.Store.Read(req.Context(), r.o.Budget)
	if err != nil {
		return false
	}
	ns, rec, err := view.ReadNodeSession(v, r.k, node)
	v.Close()
	if err != nil || !rec || !ns.Removed {
		return false
	}
	nc, err := nodeproto.Accept(w, req)
	if err != nil {
		return true
	}
	defer nc.Close()
	nc.SetReadDeadline(time.Now().Add(helloWithin))
	m, err := nc.Recv()
	if err != nil || m.Hello == nil {
		return true
	}
	h := m.Hello
	if h.Node != node || h.Incarnation != ns.Incarnation || nodeproto.Fingerprint(h.Key) != ns.Key || nodeproto.VerifyProof(nc.Nonce(), nc.Binding(), h) != nil {
		return true // not the removed record's agent: closed with nothing said
	}
	msg := fmt.Sprintf("node %s was removed; stop every instance, delete the key and the incarnation, and exit", node)
	r.logf("node %s: refused S0110 %s (its agent came back with the token that was removed before the node was)", node, msg)
	nc.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: "S0110", StopAll: true, Message: msg}})
	return true
}

// EndWithout closes every open session whose token the token file no longer holds: has says
// whether a token's SHA-256 still has a line. Nothing more is sent on a closed connection;
// the agent's next connection is refused at the upgrade (A0100). The node's record stays:
// `node remove` ends that. It returns the nodes whose session it closed.
func (r *Registry) EndWithout(has func([32]byte) bool) []string {
	type open struct {
		n *node
		c *conn
	}
	var ends []open
	r.mu.Lock()
	for _, n := range r.nodes {
		if c := n.cur; c != nil && !c.closed && !has(c.token) {
			ends = append(ends, open{n, c})
		}
	}
	r.mu.Unlock()
	var names []string
	for _, e := range ends {
		r.logf("node %s: session %s ended: its token is no longer in the token file; nothing more is sent to it", e.n.name, e.c.sess)
		r.close(e.n, e.c, false)
		names = append(names, e.n.name)
	}
	return names
}

// decide writes one node_session decision, waiting out Q0101 with the same request ID. A
// rejection refuses the agent with S0104, to retry.
func (r *Registry) decide(n *node, d admission.Decision, refuse refuseFunc) bool {
	ctx, cancel := context.WithTimeout(r.ctx, 10*time.Second)
	defer cancel()
	res, err := decider.Do(ctx, r.o.Admit, authz.Principal{Controller: admission.Sessions}, d)
	if err != nil {
		refuse(n, "S0104", 200*time.Millisecond, false, "the control plane could not record the node's session: %v", err)
		return false
	}
	r.logf("node %s: %s at %s", n.name, d.Reason, res.Index)
	return true
}

// reader reads frames until the connection ends. Every frame read is a hearing, on the running
// clock. A connection the agent closed was heard at its close; one silent for Silence is
// closed, and its session stays current until it expires.
func (r *Registry) reader(n *node, c *conn) {
	for {
		c.nc.SetReadDeadline(time.Now().Add(r.o.Timing.Silence))
		m, err := c.nc.Recv()
		r.mu.Lock()
		current := n.cur == c
		if current && (err == nil || !errors.Is(err, os.ErrDeadlineExceeded)) {
			// A frame, or the connection's end from the agent's side: the recorded key was seen
			// live now. A silent connection's end is not a sighting.
			n.heard, n.seen = r.o.Clock.Now(), time.Now()
		}
		r.mu.Unlock()
		if err != nil || !current {
			r.close(n, c, err != nil && errors.Is(err, os.ErrDeadlineExceeded))
			return
		}
		if m.Output != nil {
			r.output(c, m.Output)
			continue
		}
		if m.FileRequest != nil {
			if !r.fileRequest(n, c, m.FileRequest) {
				r.close(n, c, false)
				return
			}
			continue
		}
		if m.Report == nil {
			continue
		}
		if !r.report(n, c, m.Report) {
			r.close(n, c, false)
			return
		}
	}
}

func (r *Registry) close(n *node, c *conn, silent bool) {
	r.mu.Lock()
	if c.closed {
		r.mu.Unlock()
		return
	}
	c.closed = true
	close(c.done)
	current := n.cur == c
	r.mu.Unlock()
	c.nc.Close()
	if current {
		why := "closed by the agent"
		if silent {
			why = "silent for " + secs(r.o.Timing.Silence)
		}
		r.logf("node %s: session %s connection %s; the session stays current until it expires", n.name, c.sess, why)
		r.placeableChanged()
	}
}

// report counts one report (rules 1 and 2 here, the rest in evidence) and acknowledges it.
// It returns false to close the connection (E0101).
func (r *Registry) report(n *node, c *conn, rep *nodeproto.Report) bool {
	r.mu.Lock()
	if n.cur != c || rep.Session != c.sess {
		r.mu.Unlock()
		r.logf("node %s: E0101 a report for session %s on the connection of %s", n.name, rep.Session, c.sess)
		return false
	}
	if rep.Seq <= c.lastSeq {
		r.mu.Unlock()
		return c.nc.Send(nodeproto.Msg{Ack: &nodeproto.Ack{Session: c.sess, Seq: rep.Seq, Refused: []nodeproto.ItemRefused{}}}) == nil
	}
	c.lastSeq = rep.Seq
	n.gateways = slices.Clone(rep.Gateways)
	var at time.Time
	known := false
	for _, t := range c.ticks {
		if t.n == rep.Echo {
			at, known = t.at, true
		}
	}
	r.mu.Unlock()
	r.o.Evidence.SetVolumes(n.name, c.sess, rep.Seq, rep.Volumes)
	r.o.Evidence.SetBackups(n.name, c.sess, rep.Seq, rep.Backups)
	refused := r.count(n, c, evidence.Input{Node: n.name, Session: c.sess, Seq: rep.Seq, TickAt: at, TickKnown: known,
		Executions: rep.Executions}, rep.AssignVersion)
	return c.nc.Send(nodeproto.Msg{Ack: &nodeproto.Ack{Session: c.sess, Seq: rep.Seq, Refused: refused}}) == nil
}

// count passes one inventory to evidence, with the store's placements as of now.
func (r *Registry) count(n *node, c *conn, in evidence.Input, assignVersion uint64) []nodeproto.ItemRefused {
	v, err := r.o.Store.Read(r.ctx, r.o.Budget)
	if err != nil {
		return []nodeproto.ItemRefused{}
	}
	defer v.Close()
	return r.o.Evidence.Accept(in, placements{Placements: view.Placements{V: v, K: r.k}, r: r, n: n, c: c, av: assignVersion})
}

// placements adds the session's side to the store's: whether the agent had applied an
// assignment set carrying an instance's generation when it sent the report.
type placements struct {
	view.Placements
	r  *Registry
	n  *node
	c  *conn
	av uint64
}

func (p placements) Told(id ident.ID, gen int64) bool {
	p.r.mu.Lock()
	defer p.r.mu.Unlock()
	k := instGen{id, gen}
	if p.n.told[k] {
		return true
	}
	if v, ok := p.c.sentAt[k]; ok && v <= p.av {
		p.n.told[k] = true
		return true
	}
	return false
}

// writer sends a Ping every keepalive and the assignment set whenever it changes.
func (r *Registry) writer(n *node, c *conn) {
	ping := time.NewTicker(r.o.Timing.Ping)
	defer ping.Stop()
	r.assign(n, c)
	for {
		select {
		case <-c.done:
			return
		case <-c.kick:
			r.assign(n, c)
		case <-ping.C:
			r.mu.Lock()
			last := c.ticks[len(c.ticks)-1].n
			t := tick{last + 1, time.Now()}
			c.ticks = append(c.ticks, t)
			if len(c.ticks) > ticksKept {
				c.ticks = c.ticks[len(c.ticks)-ticksKept:]
			}
			r.mu.Unlock()
			if c.nc.Send(nodeproto.Msg{Ping: &nodeproto.Ping{Tick: t.n}}) != nil {
				r.close(n, c, false)
				return
			}
			r.assign(n, c)
		}
	}
}

// setFramed records the instances whose files node's set now withholds for the frame, and
// returns each instance whose record began, ended or changed.
func (r *Registry) setFramed(node string, now map[ident.ID]Framed) []ident.ID {
	r.mu.Lock()
	defer r.mu.Unlock()
	var changed []ident.ID
	for id, f := range r.framed {
		if f.Node != node {
			continue
		}
		if g, ok := now[id]; !ok || g.Generation != f.Generation {
			delete(r.framed, id)
			changed = append(changed, id)
		}
	}
	for id, f := range now {
		if g, ok := r.framed[id]; !ok || g.Generation != f.Generation || g.Node != f.Node {
			if !slices.Contains(changed, id) {
				changed = append(changed, id)
			}
		}
		r.framed[id] = f
	}
	return changed
}

// withholdRestores leaves out of the set each volume to be made from a backup that has no
// restore order in it, and every instance that attaches the volume (plans/lose-the-machine.md,
// "Build log: bakL6b"). An agent below protocol 14 takes no restore order, and an agent at 14
// sent the volume without one (its credential or key could not be read, backups.go) would do
// the same: make the volume empty, and start its instances on it. Nothing of the volume is made
// on the node and none of those instances start there; each such volume is one line, for the
// log and `node NAME`, until the order can go. It runs after backupOrders has filled the orders.
func withholdRestores(node string, protocol int, restoring []view.BackupOrderRef, vols *[]nodeproto.Volume, set *[]nodeproto.Assignment) []string {
	var out []string
	drop := map[ident.ID]bool{}
	for _, ref := range restoring {
		vol := (*vols)[ref.Volume]
		if vol.Restore != nil || drop[vol.ID] {
			continue
		}
		drop[vol.ID] = true
		var names []string
		for _, a := range *set {
			if slices.ContainsFunc(a.Volumes, func(at nodeproto.Attach) bool { return at.Volume == vol.ID }) {
				names = append(names, a.Name)
			}
		}
		insts := "no instance attaches it yet"
		if len(names) > 0 {
			insts = "nor the instances that attach it (" + strings.Join(names, ", ") + ")"
		}
		why := fmt.Sprintf("its agent speaks protocol version %d, below %d, takes no restore order, and would make the volume empty; it is sent once the agent is upgraded",
			protocol, nodeproto.BackupSince)
		if protocol >= nodeproto.BackupSince {
			why = "its restore order could not be made (the line before says why), and without it the node would make the volume empty; it is sent once the order can be made"
		}
		out = append(out, fmt.Sprintf("volume %s, to be made from backup %s, is not sent to node %s, %s: %s", vol.Name, ref.Restore, node, insts, why))
	}
	if len(drop) == 0 {
		return nil
	}
	*vols = slices.DeleteFunc(*vols, func(v nodeproto.Volume) bool { return drop[v.ID] })
	*set = slices.DeleteFunc(*set, func(a nodeproto.Assignment) bool {
		return slices.ContainsFunc(a.Volumes, func(at nodeproto.Attach) bool { return drop[at.Volume] })
	})
	return out
}

// assign sends the node's assignment set if it differs from the last one sent.
func (r *Registry) assign(n *node, c *conn) {
	v, err := r.o.Store.Read(r.ctx, r.o.Budget)
	if err != nil {
		return
	}
	set, err := view.Assignments(v, r.k, n.name)
	var gws []nodeproto.Gateway
	var vols []nodeproto.Volume
	if err == nil {
		gws, err = view.Gateways(v, r.k, n.name)
	}
	if err == nil {
		vols, err = view.NodeVolumes(v, r.k, n.name)
	}
	// The backup runs ordered of this node's volumes (backups.go), for an agent that can take
	// the order. They are read for every session: a volume to be made from a backup is sent
	// only with its restore order (withholdRestores).
	var backups []view.BackupOrderRef
	if err == nil {
		backups, err = view.BackupOrders(v, r.k, vols)
	}
	// Sign-in at the gateway (plans/c4-sign-in.md). An agent that does not say it enforces a
	// route's who is sent public routes only: it would serve a signed-in route to everyone.
	// One below protocol version 13 is sent no route that has groups (plans/home-cluster.md,
	// 1.3): it would admit every signed-in person.
	var withheld []string
	if err == nil {
		withheld = r.withhold(n, gws, c.protocol)
	}
	var refs []view.CertRef
	if err == nil && r.o.Keys != nil {
		refs, err = view.NodeCertificates(v, r.k, gws, time.Now())
	}
	// Each gateway's sign-in, without its secret values, and the certificate that serves each
	// sign-in host: a host no route has, so it is asked for as a route of its own.
	var sis []view.SignInRef
	var signKey view.SignInKey
	if err == nil && r.o.Keys != nil {
		sis, err = view.SignIns(v, r.k, gws)
	}
	if err == nil && len(sis) > 0 {
		hosts := make([]nodeproto.Gateway, len(sis))
		for i, s := range sis {
			hosts[i] = nodeproto.Gateway{Name: s.SignIn.Gateway, Routes: []nodeproto.Route{{Host: s.SignIn.Host}}}
		}
		var more []view.CertRef
		if more, err = view.NodeCertificates(v, r.k, hosts, time.Now()); err == nil {
			for i := range sis {
				sis[i].SignIn.Domain = hosts[i].Routes[0].Domain
			}
			for _, m := range more {
				if !slices.ContainsFunc(refs, func(x view.CertRef) bool { return x.Cert.Domain == m.Cert.Domain }) {
					refs = append(refs, m)
				}
			}
			slices.SortFunc(refs, func(a, b view.CertRef) int { return strings.Compare(a.Cert.Domain, b.Cert.Domain) })
		}
		signKey = view.ReadSignInKey(v, r.k, derive.SignInKeySecret)
	}
	// The tenant of each workload that runs a secret, to read its secrets' values.
	tenants := map[ident.ID]string{}
	own := map[string]string{} // "tenant path/secret" -> the controller a secret belongs to
	for i := range set {
		if len(set[i].Secrets) == 0 || err != nil {
			continue
		}
		var w store.Object
		if w, err = v.ObjectByID(set[i].Workload); err == nil {
			var t store.Tenant
			if t, err = v.TenantByID(w.Tenant); err == nil {
				tenants[set[i].Workload] = t.Path
				r.ownSecrets(v, t, set[i].Secrets, own)
			}
		}
	}
	// Each instance's tenant path (tenant.go), from protocol version 14.
	if err == nil && c.protocol >= nodeproto.TenantSince {
		err = tenantPaths(v, set)
	}
	// The tenant of each workload whose files go by digest, and for a session from version 12
	// to 14 those files' bytes (files.go): one below 12 is sent no file.
	var fileTen map[ident.ID]ident.ID
	if err == nil {
		fileTen, err = fileTenants(v, set)
	}
	if err == nil && c.protocol >= nodeproto.FilesSince && c.protocol < nodeproto.FileDigestSince {
		c.inline = inlineFiles(v, r.k.Root, set, fileTen, c.inline)
	}
	// The path between nodes (path.go): the peers, callers and readiness this node needs, from
	// protocol 16, and for every session what its instances lack (R0118).
	var path pathSet
	if err == nil {
		path, err = r.pathFor(v, n.name, c.protocol)
	}
	v.Close()
	if err != nil {
		return
	}
	path.apply(set, gws)
	certs := []nodeproto.Certificate{}
	for _, ref := range refs {
		key, err := r.o.Keys.ReadVersion(r.ctx, "root", ref.KeySecret, ref.KeyVersion)
		if err != nil {
			r.o.Logf("node %s: certificate for %s not sent: its key, secret %s version %d: %v", n.name, ref.Cert.Domain, ref.KeySecret, ref.KeyVersion, err)
			for gi := range gws {
				for ri := range gws[gi].Routes {
					if gws[gi].Routes[ri].Domain == ref.Cert.Domain {
						gws[gi].Routes[ri].Domain = ""
					}
				}
			}
			for i := range sis {
				if sis[i].SignIn.Domain == ref.Cert.Domain {
					sis[i].SignIn.Domain = ""
				}
			}
			continue
		}
		c := ref.Cert
		c.KeyPEM = string(key)
		certs = append(certs, c)
	}
	// The orders this session can take, then each volume to be made from a backup that would
	// go without its order is left out, with the instances that attach it, before any secret
	// of theirs is read.
	var restoring []view.BackupOrderRef
	for _, b := range backups {
		if b.Restore != "" {
			restoring = append(restoring, b)
		}
	}
	if c.protocol < nodeproto.BackupSince {
		backups = nil
	}
	r.backupOrders(n, backups, vols, c.protocol)
	withheld = append(withheld, withholdRestores(n.name, c.protocol, restoring, &vols, &set)...)
	// Secret values go to this node only: the set holds the instances placed on it and no
	// others. A version that cannot be read is sent as an error, which holds no value, and the
	// node does not start the instance.
	for i := range set {
		for j := range set[i].Secrets {
			d := &set[i].Secrets[j]
			if r.o.Keys == nil {
				d.Error = "this control plane holds no secrets"
				continue
			}
			// The control plane's own secrets are given to no workload, whatever the store
			// holds: plan refuses the reference (P0507), and this is the same rule at the last
			// step, for a store written before plan refused it. The value is not read.
			if owner := own[tenants[set[i].Workload]+"/"+d.Secret]; owner != "" {
				d.Error = fmt.Sprintf("secret %s is the control plane's own, of %s, and is given to no workload; remove it from the workload's secrets", d.Secret, owner)
				continue
			}
			fields, err := r.o.Keys.ReadFields(r.ctx, tenants[set[i].Workload], d.Secret, d.Version)
			if err == nil && d.Field != "" {
				if _, ok := fields[d.Field]; !ok {
					err = fmt.Errorf("secret %s version %d has no field %s", d.Secret, d.Version, d.Field)
				}
			}
			if err != nil {
				d.Error = err.Error()
				continue
			}
			for _, f := range slices.Sorted(maps.Keys(fields)) {
				if d.Field == "" || d.Field == f {
					d.Values = append(d.Values, nodeproto.SecretValue{Field: f, Value: fields[f]})
				} else {
					clear(fields[f]) // a field the reference does not name is not sent
				}
			}
		}
	}
	// The last set sent is remembered as a digest, so no second copy of a key or a secret's
	// value is kept for the comparison.
	signIns := r.signIns(n, sis, signKey, withheld, c.protocol)
	// Declared files (files.go): none to an agent below version 12, and none for the instances
	// whose files would take the set past one frame.
	filesForVersion(set, c.protocol)
	r.mu.Lock()
	filed := maps.Clone(n.filed)
	r.mu.Unlock()
	over, total := fitFrame(set, func() int {
		b, _ := json.Marshal(nodeproto.Assign{Instances: set, Gateways: gws, Volumes: vols, Certificates: certs, SignIns: signIns, Peers: path.peers})
		defer clear(b)
		return len(b)
	}, func(a nodeproto.Assignment) bool { return filed[instGen{a.Instance, a.Generation}] })
	framed := map[ident.ID]Framed{}
	if len(over) > 0 {
		var names []string
		for _, i := range over {
			framed[set[i].Instance] = Framed{Node: n.name, Generation: set[i].Generation, Total: total, Cap: nodeproto.AssignBudget}
			names = append(names, set[i].Name)
		}
		slices.Sort(names)
		r.o.Logf("node %s: the declared files of %s were not sent: with them the assignment set would encode to %d bytes, past the %d one frame carries", n.name, strings.Join(names, ", "), total, nodeproto.AssignBudget)
	}
	changed := r.setFramed(n.name, framed)
	for _, id := range r.setPathless(n.name, path.lacks) {
		if !slices.Contains(changed, id) {
			changed = append(changed, id)
		}
	}
	if len(changed) > 0 && r.o.OnFramed != nil {
		r.o.OnFramed(changed)
	}
	b, _ := json.Marshal(nodeproto.Assign{Instances: set, Gateways: gws, Volumes: vols, Certificates: certs, SignIns: signIns, Peers: path.peers})
	sum := sha256.Sum256(b)
	clear(b)
	digest := hex.EncodeToString(sum[:])
	r.mu.Lock()
	if !c.closed {
		n.peers = path.names()
	}
	if digest == c.lastSet || c.closed {
		r.mu.Unlock()
		return
	}
	// The instance generations whose files this set carries, and those an earlier set to this
	// incarnation carried, while they are still in the set: they keep their files when a
	// later set must withhold some.
	keep := map[instGen]bool{}
	for _, a := range set {
		k := instGen{a.Instance, a.Generation}
		if n.filed[k] || len(a.Files) > 0 {
			keep[k] = true
		}
	}
	n.filed = keep
	// What the node may ask for (files.go), from the moment the set goes.
	c.files = filesByDigest(set, fileTen)
	c.lastSet = digest
	c.version++
	for _, a := range set {
		k := instGen{a.Instance, a.Generation}
		if _, ok := c.sentAt[k]; !ok {
			c.sentAt[k] = c.version
		}
	}
	msg := nodeproto.Assign{Session: c.sess, Version: c.version, Instances: set, Gateways: gws, Volumes: vols, Certificates: certs, SignIns: signIns, Peers: path.peers}
	r.mu.Unlock()
	if c.nc.Send(nodeproto.Msg{Assign: &msg}) != nil {
		r.close(n, c, false)
	}
}

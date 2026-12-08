package api

import (
	"net/http"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// connect is the node protocol's upgrade route. It checks the token itself, since its errors
// are plain HTTP answers before the upgrade, then hands the connection to the registry. It is
// not wrapped in a body limit or a timeout: the connection lives as long as the session.
func (s *Server) connect(w http.ResponseWriter, r *http.Request) {
	tok, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	p, known := s.Tokens.Principal(tok)
	if !ok || !known || p.Node == "" {
		writeErr(w, http.StatusUnauthorized, "error[A0100] a node session needs a node's bearer token")
		return
	}
	if err := s.Authz.Authorize(r.Context(), authz.Request{Principal: p, Op: authz.Node}); err != nil {
		writeErr(w, http.StatusForbidden, err.Error())
		return
	}
	s.Nodes.Serve(w, r, p)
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
	t, kr, err := kindIn(v, q.Get("tenant"), kind)
	if err != nil {
		return err
	}
	o, err := v.Object(t.ID, kr.Kind, q.Get("name"))
	if err != nil {
		return err
	}
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	out, err := view.BuildWorkload(v, k, s.Evidence, s.Timing.FlipWindow, o)
	if err != nil {
		return err
	}
	return writeJSON(w, out)
}

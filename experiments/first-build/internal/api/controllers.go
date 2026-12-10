package api

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/controllers"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The controller runtime's routes (plans/controllers.md, slice 2): the declarations and the
// derived order, the registered due times, and the audit scan.

// ControllerInfo is one controller's declaration, its revision and its place in the order.
type ControllerInfo struct {
	Name      string           `json:"name"`
	Place     int              `json:"place"` // 1 runs first
	Rev       rev.Revision     `json:"rev"`
	Runs      string           `json:"runs"`
	ActsOn    []string         `json:"acts_on"`
	Reads     []kinds.DeclRead `json:"reads"`
	Own       []bool           `json:"own"` // beside Reads: a read of its own rows
	Observes  []string         `json:"observes"`
	Writes    []string         `json:"writes"`
	Due       []kinds.DeclDue  `json:"due"`
	Diagnoses []string         `json:"diagnoses"`
	Budget    int64            `json:"budget"`
	RefillMs  int64            `json:"refill_ms"`
}

// AuditReply is what an audit scan found.
type AuditReply struct {
	Lines []controllers.AuditLine `json:"lines"`
}

func (s *Server) controllersRoute(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	v, err := s.Store.Read(r.Context(), s.Budget)
	if err != nil {
		return err
	}
	defer v.Close()
	stored, err := admission.Declarations(v)
	if err != nil {
		return err
	}
	var ds []kinds.Declaration
	for _, d := range stored {
		ds = append(ds, d.Declaration)
	}
	order, _ := kinds.Order(ds)
	out := []ControllerInfo{}
	for i, name := range order {
		for _, d := range stored {
			if d.Name != name {
				continue
			}
			ci := ControllerInfo{Name: "controller:" + name, Place: i + 1, Rev: d.Rev, Runs: d.Runs, ActsOn: d.ActsOn, Reads: d.Reads,
				Observes: d.Observes, Writes: d.Writes, Due: d.Due, Diagnoses: d.Diagnoses, Budget: d.Budget, RefillMs: d.RefillMs}
			for _, rd := range d.Reads {
				ci.Own = append(ci.Own, rd.Own)
			}
			out = append(out, ci)
		}
	}
	return writeJSON(w, out)
}

func (s *Server) waitsRoute(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	return writeJSON(w, s.Controllers.Waits())
}

func (s *Server) auditRoute(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	lines, err := s.Controllers.Audit(r.Context())
	if err != nil {
		return err
	}
	return writeJSON(w, AuditReply{Lines: lines})
}

// cause is a decision's cause in words, for `decisions --cause`.
func cause(v store.View, d store.DecisionRecord) string {
	if d.Trigger == nil {
		return ""
	}
	t := *d.Trigger
	what := t.String()
	if t.Kind == entry.TriggerChange {
		what = fmt.Sprintf("a change at %s to %s", t.Index, t.Row)
		if o, err := v.ObjectByID(t.Row); err == nil {
			if kr, err := v.KindRev(o.KindRev); err == nil {
				what = fmt.Sprintf("a change at %s to %s %s (%s)", t.Index, kr.Name, o.Name, t.Row)
			}
		}
	}
	return fmt.Sprintf("%s; read at %s; declaration revision %s", what, d.ReadAt, d.DeclRev)
}

func (c *Client) Controllers(ctx context.Context) ([]ControllerInfo, error) {
	var o []ControllerInfo
	err := c.get(ctx, "/v1/controllers", nil, &o)
	return o, err
}

func (c *Client) Waits(ctx context.Context) ([]controllers.WaitInfo, error) {
	var o []controllers.WaitInfo
	err := c.get(ctx, "/v1/waits", nil, &o)
	return o, err
}

func (c *Client) Audit(ctx context.Context) (AuditReply, error) {
	var r AuditReply
	resp, err := c.do(ctx, http.MethodPost, "/v1/audit", nil, strings.NewReader("{}"))
	if err != nil {
		return r, err
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(&r); err != nil {
		return r, fmt.Errorf("%w: %v", ErrConnection, err)
	}
	return r, nil
}

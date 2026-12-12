package api

import (
	"context"
	"fmt"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The built-in sign-in's commands (plans/first-fifteen-minutes.md, slice 7): admit, list and
// end. Admit and end write through admission's own paths (admission/signinadmit.go), which
// set the principal's SignInAdmit flag; no route here takes it from a request. Nothing here
// puts a code in a reply other than admit's own, in an error or in a log line.

// SignInEnd is the body of POST /v1/sign-in/end.
type SignInEnd struct {
	ID ident.ID `json:"id"`
}

// SignInListed is one sign-in as `nextgen sign-in list` prints it. The code is left out.
type SignInListed struct {
	ID     ident.ID `json:"id"`
	Name   string   `json:"name"`
	Person string   `json:"person"`
	Made   string   `json:"made"`
	Ends   string   `json:"ends"`
	Live   bool     `json:"live"`
	By     string   `json:"by"`
}

func (s *Server) signInAdmit(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	var req admission.SignInAdmit
	if err := body(w, r, &req); err != nil {
		return err
	}
	if req.LifetimeMs != 0 && !s.TestHooks {
		return bad("lifetime_ms is taken under the test hooks only (NEXTGEN_TEST_HOOKS=1)")
	}
	out, err := s.Admit.AdmitSignIn(r.Context(), p, req)
	if err != nil {
		return err
	}
	if !req.Dry {
		fmt.Printf("sign-in: %s admitted a browser: sign-in %s (%s), ends %s, sent to %s\n", p.Actor(), out.Name, out.ID, out.Ends, gatewaysSaid(out))
	}
	return writeJSON(w, out)
}

// gatewaysSaid names the gateways a sign-in is sent to, or why none is.
func gatewaysSaid(out admission.SignInAdmitted) string {
	if len(out.Gateways) == 0 {
		return "no gateway: " + out.NoGateway
	}
	return "gateway " + strings.Join(out.Gateways, ", ")
}

// signInList lists the sign-ins of the person whose token asks, or with all=1 every person's.
func (s *Server) signInList(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	all := r.URL.Query().Get("all") == "1"
	v, err := s.read(r)
	if err != nil {
		return err
	}
	defer v.Close()
	k, err := view.LoadKinds(v)
	if err != nil {
		return err
	}
	ss, err := view.AllSignIns(v, k)
	if err != nil {
		return err
	}
	now := time.Now()
	out := []SignInListed{}
	for _, x := range ss {
		if !all && strings.TrimSuffix(x.PersonName, " (retired)") != p.Person {
			continue
		}
		out = append(out, SignInListed{ID: x.Object.ID, Name: x.Object.Name, Person: x.PersonName,
			Made: x.Made.UTC().Format(time.RFC3339), Ends: x.Ends.UTC().Format(time.RFC3339), Live: x.Live(now), By: x.By})
	}
	slices.SortFunc(out, func(a, b SignInListed) int { return strings.Compare(a.Ends+a.Name, b.Ends+b.Name) })
	return writeJSON(w, out)
}

func (s *Server) signInEnd(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	var req SignInEnd
	if err := body(w, r, &req); err != nil {
		return err
	}
	if req.ID.IsZero() {
		return bad("id is required: a sign-in's identity, as `nextgen sign-in list` shows it")
	}
	res, err := s.Admit.EndSignIn(r.Context(), p, req.ID)
	if err != nil {
		return err
	}
	fmt.Printf("sign-in: %s ended sign-in %s\n", p.Actor(), req.ID)
	return writeJSON(w, res)
}

// SignInAdmit is the client's side of POST /v1/sign-in/admit.
func (c *Client) SignInAdmit(ctx context.Context, r admission.SignInAdmit) (admission.SignInAdmitted, error) {
	var out admission.SignInAdmitted
	err := c.post(ctx, "/v1/sign-in/admit", r, &out)
	return out, err
}

// SignInList is the client's side of GET /v1/sign-in/list.
func (c *Client) SignInList(ctx context.Context, all bool) ([]SignInListed, error) {
	q := url.Values{}
	if all {
		q.Set("all", "1")
	}
	var out []SignInListed
	err := c.get(ctx, "/v1/sign-in/list", q, &out)
	return out, err
}

// SignInEnd is the client's side of POST /v1/sign-in/end.
func (c *Client) SignInEnd(ctx context.Context, id ident.ID) (admission.Result, error) {
	var out admission.Result
	err := c.post(ctx, "/v1/sign-in/end", SignInEnd{ID: id}, &out)
	return out, err
}

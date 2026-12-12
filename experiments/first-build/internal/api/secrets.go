package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// SecretOp is the body of POST /v1/secret/plan and /v1/secret/apply: one secret command that
// writes. Op is "set" (set, unset, generate and import), "roll" or "destroy". The tenant and
// the secret's name are in the query, as the authorization hook reads the tenant there.
type SecretOp struct {
	Op      string             `json:"op"`
	Set     secrets.SetRequest `json:"set,omitzero"`
	Version int64              `json:"version,omitempty"` // destroy: the version
}

// maxSecretBody bounds a secret command's body: the fields as base64 in JSON, with room.
const maxSecretBody = 2*secrets.MaxVersion + 64<<10

// secretOp serves the secret commands that write. Nothing here puts a value in a reply, a
// log line or an error: the replies and errors come from internal/secrets, which never holds
// a value in them.
func (s *Server) secretOp(planOnly bool) handler {
	return func(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
		if s.Secrets == nil {
			return bad("this server holds no secrets")
		}
		tenant, name := r.URL.Query().Get("tenant"), r.URL.Query().Get("name")
		if name == "" || tenant == "" {
			return bad("tenant and name are required")
		}
		var op SecretOp
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxSecretBody)).Decode(&op); err != nil {
			// The decoder's error can quote the body, so it is not passed on.
			return bad("the body is not a secret command, or is over %d bytes", maxSecretBody)
		}
		defer func() {
			for _, b := range op.Set.Set {
				clear(b)
			}
		}()
		var rep secrets.Reply
		var err error
		switch op.Op {
		case "set":
			op.Set.Tenant, op.Set.Name = tenant, name
			rep, err = s.Secrets.Set(r.Context(), p, op.Set, planOnly)
		case "roll":
			rep, err = s.Secrets.Roll(r.Context(), p, tenant, name, planOnly)
		case "destroy":
			rep, err = s.Secrets.Destroy(r.Context(), p, tenant, name, op.Version, planOnly)
		default:
			return bad("the op is set, roll or destroy")
		}
		if err != nil {
			return secretErr(w, err)
		}
		return writeJSON(w, rep)
	}
}

// secretAdopt is POST /v1/secret/adopt/plan and /apply: `secret adopt`, which takes secrets
// from an earlier store's sealed file by tenant path and name (plans/recoverable.md, A2). The
// tenant is in the query; the body is a secrets.AdoptRequest, which holds no value, and so does
// the reply.
func (s *Server) secretAdopt(planOnly bool) handler {
	return func(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
		if s.Secrets == nil {
			return bad("this server holds no secrets")
		}
		tenant := r.URL.Query().Get("tenant")
		if tenant == "" {
			return bad("tenant is required")
		}
		var req secrets.AdoptRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&req); err != nil {
			return bad("the body is not an adopt request, or is over 64 KiB")
		}
		rep, err := s.Secrets.Adopt(r.Context(), p, tenant, req, planOnly)
		if err != nil {
			return secretErr(w, err)
		}
		return writeJSON(w, rep)
	}
}

// secretReveal is POST /v1/secret/reveal: the one route whose reply holds a value. The server
// refuses it to an agent's token before anything is read.
func (s *Server) secretReveal(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if s.Secrets == nil {
		return bad("this server holds no secrets")
	}
	q := r.URL.Query()
	if q.Get("name") == "" || q.Get("tenant") == "" {
		return bad("tenant and name are required")
	}
	n := int64(0)
	if v := q.Get("version"); v != "" {
		var err error
		if n, err = strconv.ParseInt(v, 10, 64); err != nil || n < 1 {
			return bad("version is a number from 1")
		}
	}
	out, err := s.Secrets.Reveal(r.Context(), p, q.Get("tenant"), q.Get("name"), q.Get("field"), n)
	if err != nil {
		return secretErr(w, err)
	}
	w.Header().Set("Cache-Control", "no-store")
	err = writeJSON(w, out)
	clear(out.Value)
	return err
}

func (s *Server) secretShow(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if s.Secrets == nil {
		return bad("this server holds no secrets")
	}
	q := r.URL.Query()
	if q.Get("name") == "" || q.Get("tenant") == "" {
		return bad("tenant and name are required")
	}
	if err := s.mayListSecrets(r, p, q.Get("tenant")); err != nil {
		return err
	}
	in, err := s.Secrets.Show(r.Context(), q.Get("tenant"), q.Get("name"))
	if err != nil {
		return hide(r, false, err)
	}
	return writeJSON(w, in)
}

func (s *Server) secretList(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
	if s.Secrets == nil {
		return bad("this server holds no secrets")
	}
	if r.URL.Query().Get("tenant") == "" {
		return bad("tenant is required")
	}
	if err := s.mayListSecrets(r, p, r.URL.Query().Get("tenant")); err != nil {
		return err
	}
	is, err := s.Secrets.List(r.Context(), r.URL.Query().Get("tenant"))
	if err != nil {
		return hide(r, false, err)
	}
	return writeJSON(w, is)
}

// mayListSecrets is the check of secret show and secret list for a token whose line holds below
// the root (plans/two-tenants.md, slice R2): a tenant it may not read gets H0101, the answer for
// one that does not exist; in its own tenants it needs the role admin, the role that writes
// secrets there, and a reader is refused A0101. A token that reads everything passes.
func (s *Server) mayListSecrets(r *http.Request, p authz.Principal, tenant string) error {
	if !scoped(r) {
		return nil
	}
	if err := s.readsTenant(r, tenant); err != nil {
		return err
	}
	if err := s.Authz.Authorize(r.Context(), authz.Request{Principal: p, Tenant: tenant, Op: authz.Apply}); err != nil {
		if errors.Is(err, authz.ErrDenied) {
			return fmt.Errorf("error[%w] %s may not read the secrets of %s: secret show and secret list need the role admin there or above it", authz.ErrDenied, p.Actor(), tenant)
		}
		return err
	}
	return nil
}

// secretErr answers a secret command's refusal with its own status: 403 for an agent asking
// for a value, 400 for a request that names the wrong thing, 409 otherwise. Any other error
// goes to the common handler.
func secretErr(w http.ResponseWriter, err error) error {
	if !errors.Is(err, secrets.ErrRefused) {
		return err
	}
	msg := strings.TrimPrefix(err.Error(), secrets.ErrRefused.Error()+": ")
	code := http.StatusConflict
	switch {
	case strings.Contains(msg, "["+secrets.CodeAgentReveal+"]"):
		code = http.StatusForbidden
	case strings.Contains(msg, "["+secrets.CodeBadRequest+"]"):
		code = http.StatusBadRequest
	}
	writeErr(w, code, msg)
	return nil
}

package api

import (
	"io"
	"net/http"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

// secretSet is POST /v1/secret/set and /v1/secret/plan: the body is the value, raw, and the
// query names the tenant and the secret. Nothing here puts the body in a reply, a log line or
// an error: the replies and errors come from internal/secrets, which never holds the value in
// them.
func (s *Server) secretSet(planOnly bool) handler {
	return func(w http.ResponseWriter, r *http.Request, p authz.Principal) error {
		if s.Secrets == nil {
			return bad("this server holds no secrets")
		}
		q := r.URL.Query()
		name := q.Get("name")
		if name == "" || q.Get("tenant") == "" {
			return bad("tenant and name are required")
		}
		b, err := io.ReadAll(http.MaxBytesReader(w, r.Body, secrets.MaxValue+1))
		if err != nil {
			return bad("the value is over %d bytes, or could not be read", secrets.MaxValue)
		}
		rep, err := s.Secrets.Set(r.Context(), p, q.Get("tenant"), name, b, planOnly)
		clear(b)
		if err != nil {
			return err
		}
		return writeJSON(w, rep)
	}
}

package api

import (
	"context"
	"errors"
	"net/http"
	"net/url"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/controllers"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// whatIf answers GET /v1/what-if?node=NAME&form=silent|rebooted (plans/what-if.md, W1) and
// GET /v1/what-if?volume=NAME&tenant=T&form=missing (W3): what the controllers would decide at
// once if the node were silent or rebooted, or if the node the volume is fixed on reported it
// missing when told it exists, from their own functions, evaluated and not applied. A token
// whose line holds below the root reads it for its own tenants (plans/two-tenants.md, decision
// 14): the answer about a node holds what concerns them and nothing of any other tenant, not
// even a count, and says so in its first limit; a volume of a tenant it does not read gets
// H0101, the answer for one that does not exist. A node, volume, tenant or form the control
// plane does not know, and a store above the bound, are refused with 422 and the refusal says
// what may be asked. One what-if runs at a time: a second asked meanwhile is refused at once
// with 409.
func (s *Server) whatIf(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	var scope *controllers.WhatIfScope
	if sc := scopeOf(r); sc != nil && !sc.All {
		scope = &controllers.WhatIfScope{Path: sc.Path, May: func(v store.View, t ident.ID) (bool, error) { return mayRead(v, r, t) }}
	}
	var ans *controllers.WhatIfAnswer
	var err error
	switch {
	case q.Get("volume") != "" && q.Get("node") != "":
		return bad("what-if asks about a node or a volume, not both: GET /v1/what-if?node=NAME&form=silent|rebooted, or GET /v1/what-if?volume=NAME&tenant=T&form=missing")
	case q.Get("volume") != "":
		if q.Get("tenant") == "" || q.Get("form") == "" {
			return bad("what-if about a volume needs volume, tenant and form: GET /v1/what-if?volume=NAME&tenant=T&form=missing")
		}
		if scope != nil {
			if err := s.readsTenant(r, q.Get("tenant")); err != nil {
				return err
			}
		}
		ans, err = s.Controllers.WhatIfVolume(r.Context(), q.Get("tenant"), q.Get("volume"), q.Get("form"), scope)
	default:
		if q.Get("node") == "" || q.Get("form") == "" {
			return bad("what-if needs node and form: GET /v1/what-if?node=NAME&form=silent|rebooted, or volume, tenant and form: GET /v1/what-if?volume=NAME&tenant=T&form=missing")
		}
		ans, err = s.Controllers.WhatIf(r.Context(), q.Get("node"), q.Get("form"), scope)
	}
	if errors.Is(err, controllers.ErrWhatIf) {
		writeErr(w, http.StatusUnprocessableEntity, err.Error())
		return nil
	}
	if errors.Is(err, controllers.ErrWhatIfBusy) {
		writeErr(w, http.StatusConflict, err.Error())
		return nil
	}
	if err != nil {
		return err
	}
	return writeJSON(w, ans)
}

func (c *Client) WhatIf(ctx context.Context, node, form string) (controllers.WhatIfAnswer, error) {
	var o controllers.WhatIfAnswer
	q := url.Values{}
	q.Set("node", node)
	q.Set("form", form)
	err := c.get(ctx, "/v1/what-if", q, &o)
	return o, err
}

// WhatIfVolume asks the what-if about volume name of tenant (plans/what-if.md, W3).
func (c *Client) WhatIfVolume(ctx context.Context, tenant, name, form string) (controllers.WhatIfAnswer, error) {
	var o controllers.WhatIfAnswer
	q := url.Values{}
	q.Set("volume", name)
	q.Set("tenant", tenant)
	q.Set("form", form)
	err := c.get(ctx, "/v1/what-if", q, &o)
	return o, err
}

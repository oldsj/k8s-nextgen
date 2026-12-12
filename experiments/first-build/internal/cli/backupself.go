package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/api"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// StoreSelf reads, from the server that dir's nextgen.addr names, this store's identity (the root
// tenant's, which a volume's backup order carries as its store) and the backup target's continues
// ("" when no target is declared, or it names none). `nextgen backup push` checks the store's own
// repository with them before it sends (plans/lose-the-machine.md, "Build log: losefix"): the
// same record `backup continue` writes for the volumes' repositories. The token is found as for
// every client command: NEXTGEN_TOKEN, NEXTGEN_CREDENTIAL, or the default credential file.
func StoreSelf(dir string) (self, continues string, err error) {
	none, given := "", false
	cf := conn{dir: &dir, server: &none, authority: &none, tokenGiven: &given, res: &resolved{}}
	c, err := cf.client()
	if err != nil {
		return "", "", err
	}
	cx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	t, err := c.Object(cx, kinds.RootTenant, "tenant", kinds.RootTenant)
	if err != nil {
		return "", "", fmt.Errorf("reading the root tenant: %w", err)
	}
	if t.ID.IsZero() {
		return "", "", fmt.Errorf("the server named no identity for the root tenant")
	}
	o, err := c.Object(cx, kinds.RootTenant, "backup_target", "default")
	var se *api.StatusError
	switch {
	case errors.As(err, &se) && se.Code == 404:
		return t.ID.String(), "", nil
	case err != nil:
		return "", "", fmt.Errorf("reading the backup target: %w", err)
	}
	for _, f := range o.Fields {
		if f.Name == "continues" && len(f.Value) > 0 {
			if err := json.Unmarshal(f.Value, &continues); err != nil {
				return "", "", fmt.Errorf("the backup target's continues does not read: %v", err)
			}
		}
	}
	return t.ID.String(), continues, nil
}

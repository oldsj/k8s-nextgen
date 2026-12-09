package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"strconv"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The secrets controller (plans/home-trial.md, "Build log: secrets fixes after the review").
// At start, and every 10 s after, it compares the versions the store names with what the
// provider holds. Each missing version opens R0501 on its secret, naming the version; the
// diagnosis ends once the secret is set again (its current version is held and is newer) or
// the version is held again. Starting is never refused for it.

var secretsP = authz.Principal{Controller: admission.SecretsCheck}

// MissingSecrets is what the controller needs of internal/secrets.
type MissingSecrets interface {
	Missing(ctx context.Context) ([]secrets.Missing, error)
}

func (c *Controllers) runSecretsCheck(ctx context.Context, m MissingSecrets) {
	for {
		if err := c.secretsPass(ctx, m); err != nil && ctx.Err() == nil {
			c.o.Logf("controller:secrets: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(10 * time.Second):
		}
	}
}

func (c *Controllers) secretsPass(ctx context.Context, m MissingSecrets) error {
	miss, err := m.Missing(ctx)
	if err != nil {
		return err
	}
	type key struct {
		secret  ident.ID
		version string
	}
	missing := map[key]secrets.Missing{}
	bySecret := map[ident.ID][]secrets.Missing{}
	for _, x := range miss {
		missing[key{x.Secret, strconv.FormatInt(x.Version, 10)}] = x
		bySecret[x.Secret] = append(bySecret[x.Secret], x)
	}
	// The secrets with an open R0501, and those that need one.
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	type open struct {
		o      store.Object
		secret ident.ID
		tenant ident.ID
	}
	var opens []open
	seen := map[key]bool{}
	targets := map[ident.ID]bool{}
	for id := range bySecret {
		targets[id] = true
	}
	// Open R0501s on secrets that are no longer missing anything are found through the
	// diagnoses of every secret named in a past pass.
	c.mu.Lock()
	for id := range c.secretsSeen {
		targets[id] = true
	}
	c.mu.Unlock()
	for id := range targets {
		ds, err := view.Diagnoses(v, c.k, id)
		if err != nil {
			v.Close()
			return err
		}
		for _, d := range ds {
			if view.Str(c.k.Diagnosis, d, "state") != "open" || view.Str(c.k.Diagnosis, d, "code") != "R0501" {
				continue
			}
			f := view.Facts(c.k, d)
			k := key{id, f["version"]}
			if x, still := missing[k]; still && !superseded(missing, x) {
				seen[k] = true
				continue
			}
			opens = append(opens, open{d, id, d.Tenant})
		}
	}
	v.Close()
	for _, o := range opens {
		d := admission.Decision{Tenant: o.tenant, RequestID: ident.New(), Target: o.secret,
			Reason: "the provider holds the secret's value again, or a newer version; R0501 ends",
			Rows: []admission.DecisionRow{{Op: "update", Kind: "diagnosis", ID: o.o.ID, Prev: o.o.Rev,
				Fields: map[string]json.RawMessage{"state": raw("ended"), "end_reason": raw("ready")}}}}
		if err := c.decideNow(ctx, d); err != nil {
			return err
		}
	}
	c.mu.Lock()
	if c.secretsSeen == nil {
		c.secretsSeen = map[ident.ID]bool{}
	}
	for id := range bySecret {
		c.secretsSeen[id] = true
	}
	c.mu.Unlock()
	for k, x := range missing {
		if seen[k] {
			continue
		}
		// A version superseded by a current one the provider holds is not opened: the secret
		// was set again.
		if superseded(missing, x) {
			continue
		}
		if err := c.openSecretDiagnosis(ctx, x); err != nil {
			return err
		}
	}
	return nil
}

// superseded says whether a missing version was replaced: the secret's current version is
// newer, and the provider holds it.
func superseded[K comparable](m map[K]secrets.Missing, x secrets.Missing) bool {
	if x.Version >= x.Current {
		return false
	}
	for _, y := range m {
		if y.Secret == x.Secret && y.Version == x.Current {
			return false
		}
	}
	return true
}

func (c *Controllers) openSecretDiagnosis(ctx context.Context, x secrets.Missing) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	o, err := v.ObjectByID(x.Secret)
	v.Close()
	if err != nil {
		return err
	}
	facts := map[string]string{"secret": x.Name, "tenant": x.Tenant, "version": strconv.FormatInt(x.Version, 10)}
	line := "R0501"
	if decl, ok := c.k.Secret.Diagnosis("R0501"); ok {
		line = diag.Render(decl, facts).Line()
	}
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID, Reason: "opens " + line,
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "diagnosis", ID: ident.New(), Name: fmt.Sprintf("%s-v%d", x.Name, x.Version),
			Fields: map[string]json.RawMessage{"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw("R0501"),
				"state": raw("open"), "facts": raw(facts)}}}}
	return c.decideNow(ctx, d)
}

func (c *Controllers) decideNow(ctx context.Context, d admission.Decision) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	return c.decide(ctx, v, secretsP, d)
}

package controllers

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// The secrets controller (plans/home-trial.md, "Build log: secrets fixes after the review";
// plans/controllers.md, slice 5). It runs on the runtime, for one secret at a time.
//
// The target: the provider holds every version the store names. Each version it lacks opens
// R0501 on the secret, naming the version; the diagnosis ends once the secret is set again
// (its current version is held and is newer) or the version is held again. Starting is never
// refused for it.
//
// Nothing is recorded but the open R0501s: what the provider holds is asked again, never
// kept. The provider has no change feed, so it is asked on a declared period, a due time of
// the third form: the running time of the secret's last entry plus whole periods. A check
// that finds what the store's diagnoses already say writes nothing.
//
// When the provider is asked. Every invocation asks it, but for two: the audit scan's, and
// an evaluation for explain. So it is asked when the secret changes, when one of its
// diagnoses changes, at the period's due time, and at a start, when this run knows nothing
// of the provider yet. The audit scan does not ask: an outside system has no change feed, so
// what it holds is not a trigger the runtime could have missed, and a scan that asked would
// count the provider's own change as one.
//
// A restored control plane that is held asks all the same. The provider is a file on this
// machine, R0501 is written to the store alone, and a restore drill reads it on a held
// control plane to tell whether the backup's sealed file fits its store.

// SecretCheck is what the controller needs of internal/secrets: the versions of one secret,
// as the store names them, that the provider lacks.
type SecretCheck interface {
	Check(tenant ident.ID, name string, versions []view.SecretVersion) ([]int64, error)
}

// maxSecretRows bounds the diagnoses one decision opens or ends. The rest follow in the next
// invocation, which the decision's own rows cause.
const maxSecretRows = 64

// secretsPeriod is the period of the provider's check: the declaration's, or the test setting.
func (c *Controllers) secretsPeriod(ctl *controller) time.Duration {
	if c.o.SecretsPeriod > 0 {
		return c.o.SecretsPeriod
	}
	for _, ch := range ctl.decl.Checks {
		if ch.System == "secret-provider" {
			return time.Duration(ch.PeriodMs) * time.Millisecond
		}
	}
	return kinds.SecretProviderPeriodMs * time.Millisecond
}

// reconcileSecret is controller:secrets for one secret.
func (c *Controllers) reconcileSecret(in *invocation) error {
	k, v, o := c.k, in.v, in.o
	ds, err := view.Diagnoses(v, k, o.ID)
	if err != nil {
		return err
	}
	open := map[string]store.Object{} // the open R0501s, by the version each names
	var openList []string
	for _, d := range ds {
		if view.Str(k.Diagnosis, d, "state") == "open" && view.Str(k.Diagnosis, d, "code") == "R0501" {
			ver := view.Facts(k, d)["version"]
			open[ver] = d
			openList = append(openList, ver)
		}
	}
	end := func(d store.Object, reason string) admission.DecisionRow {
		return admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: d.ID, Prev: d.Rev,
			Fields: map[string]json.RawMessage{"state": raw("ended"), "end_reason": raw(reason)}}
	}
	if o.State != store.Live {
		// A deleted secret names no version: its diagnoses end, and nothing then holds it.
		if len(open) == 0 {
			return in.nothing("secret %s is deleted, and no R0501 is open on it", o.Name)
		}
		d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: fmt.Sprintf("secret %s: deleted; R0501 ends", o.Name)}
		for _, ver := range openList {
			if len(d.Rows) < maxSecretRows {
				d.Rows = append(d.Rows, end(open[ver], "retired"))
			}
		}
		return in.decide(d)
	}
	if c.o.Secrets == nil {
		return in.nothing("this control plane has no secret provider to ask")
	}
	kr, err := c.kindRev(v, o.KindRev)
	if err != nil {
		return err
	}
	latest, versions := view.SecretVersions(kr, o)
	anchor, err := v.RunningAt(o.Index)
	if err != nil {
		return err
	}
	period := c.secretsPeriod(in.ctl)
	next, passed := in.period(anchor, period, "secret", "")
	waits := func(at time.Duration) {
		what := fmt.Sprintf("secret %s: the secret provider is asked whether it holds each version the store names, every %s from the secret's last entry", o.Name, period)
		if len(openList) > 0 {
			what += fmt.Sprintf("; R0501 is open for version %s, and ends once the provider holds it or the secret is set again", strings.Join(openList, ", "))
		}
		in.waitUntil(at, "secret", "", "period", what)
	}
	if in.dry != nil || in.trig.Kind == entry.TriggerAudit {
		// The provider is not asked. A due time that has passed is kept as it is: it invokes
		// the controller, and that invocation asks.
		if passed {
			next = in.prev.at
		}
		waits(next)
		return nil
	}

	missing, err := c.o.Secrets.Check(o.Tenant, o.Name, versions)
	c.secretChecks.Add(1)
	if err != nil {
		// The sweep of a destroyed version failed. What is missing is still known.
		c.o.Logf("controller:secrets: secret %s: %v", o.Name, err)
	}
	lacks := map[int64]bool{}
	for _, n := range missing {
		lacks[n] = true
	}
	// A version superseded by a current one the provider holds is not diagnosed: the secret
	// was set again.
	want := map[string]int64{}
	for _, n := range missing {
		if n >= latest || lacks[latest] {
			want[strconv.FormatInt(n, 10)] = n
		}
	}
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}
	var ended, opened []string
	for _, ver := range openList {
		if _, still := want[ver]; !still && len(d.Rows) < maxSecretRows {
			d.Rows = append(d.Rows, end(open[ver], "ready"))
			ended = append(ended, ver)
		}
	}
	t, err := v.TenantByID(o.Tenant)
	if err != nil {
		return err
	}
	first := ""
	for _, n := range missing {
		ver := strconv.FormatInt(n, 10)
		if _, isOpen := open[ver]; isOpen || want[ver] == 0 || len(d.Rows) >= maxSecretRows {
			continue
		}
		facts := map[string]string{"secret": o.Name, "tenant": t.Path, "version": ver}
		if first == "" {
			first = "R0501"
			if decl, ok := k.Secret.Diagnosis("R0501"); ok {
				first = diag.Render(decl, facts).Line()
			}
		}
		d.Rows = append(d.Rows, admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: ident.New(), Name: fmt.Sprintf("%s-v%d", o.Name, n),
			Fields: map[string]json.RawMessage{"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw("R0501"),
				"state": raw("open"), "facts": raw(facts)}})
		opened = append(opened, ver)
	}
	if len(d.Rows) == 0 {
		waits(next)
		return nil
	}
	switch {
	case len(opened) > 0:
		d.Reason = "opens " + first
		if len(opened) > 1 {
			d.Reason += fmt.Sprintf(", and for %d more of its versions", len(opened)-1)
		}
		if len(ended) > 0 {
			d.Reason += fmt.Sprintf("; R0501 ends for version %s", strings.Join(ended, ", "))
		}
	default:
		d.Reason = "the provider holds the secret's value again, or a newer version; R0501 ends"
	}
	d.Reason = clip(d.Reason, admission.MaxReason)
	if err := in.decide(d); err != nil {
		return err
	}
	// The decision's entry changes a diagnosis the controller reads, which invokes it again,
	// and that invocation registers the next check. The due time is registered here too, so
	// that the secret is never without one.
	waits(next)
	return nil
}

// clip cuts s to at most n bytes.
func clip(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n-3] + "..."
}

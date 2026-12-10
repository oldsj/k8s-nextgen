package admission

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// Changeset is what a person or agent sends: puts and deletes of named objects.
type Changeset struct {
	Changes []Change `json:"changes"`
	// Roll is set by the secret commands inside the server, never by a client: it is not on
	// the wire, and admission ignores it without the principal's SecretSet flag.
	Roll *Roll `json:"-"`
}

type Change struct {
	Op     string                     `json:"op"` // "put" | "delete"
	Kind   string                     `json:"kind"`
	Name   string                     `json:"name"`
	Fields map[string]json.RawMessage `json:"fields,omitempty"`
	// Source is where the client read the change, kept on the row it writes. The request's
	// content hash covers it; the canonical diff does not, and a change of source alone
	// writes nothing.
	Source *entry.Source `json:"source,omitempty"`
	// ID is the identity of a new actor, which `token add` chose. Only enrolment gives one.
	ID ident.ID `json:"id,omitzero"`
}

type PlanRequest struct {
	Tenant    string    `json:"tenant"`
	Changeset Changeset `json:"changeset"`
}

type ApplyRequest struct {
	Tenant    string     `json:"tenant"`
	RequestID ident.ID   `json:"request_id,omitzero"`
	Changeset *Changeset `json:"changeset,omitempty"`
	Approval  ident.ID   `json:"approval,omitzero"`
}

type ApproveRequest struct {
	Tenant    string    `json:"tenant"`
	RequestID ident.ID  `json:"request_id,omitzero"`
	Changeset Changeset `json:"changeset"`
	// For names the proposer the approval is for, by the name their token gives (a person);
	// "" is the approver themself. Only the proposer, or their agent, applies it.
	For string `json:"for,omitempty"`
}

// Plan is what a changeset would do. Rejections are data: a plan with any is not applied.
type Plan struct {
	ReadAt     rev.Index         `json:"read_at"`
	Objects    []ObjectDiff      `json:"objects"`
	References []RefPlan         `json:"references"`
	Rejections []kinds.Rejection `json:"rejections"`
	Canonical  json.RawMessage   `json:"canonical"`
	DiffHash   string            `json:"diff_hash"`
	// Secret is set for a secret command's changeset: the objects it moves to the version,
	// and those that stay.
	Secret *SecretPlan `json:"secret,omitempty"`
	// Migrations are the changes to existing kinds (plans/stage3.md, slice 3).
	Migrations []MigrationPlan `json:"migrations,omitempty"`
	// Warnings are for the writer: a write to an object another tenant's migration rewrote
	// (decision 17).
	Warnings []string `json:"warnings,omitempty"`
	// Waits says, for each delete that is accepted and does not retire its object at once,
	// each referrer it waits for: "db waits for workload pg <identity> (retiring), through
	// mounts[0].volume" (plans/controllers.md, slice 1). The referrer is named by identity,
	// since its name may already belong to a new object.
	Waits []string `json:"waits,omitempty"`
}

// MigrationPlan is one kind change: the kind's changes, then every object it rewrites,
// grouped by tenant, the other tenants it tells, and the entry's size against the limit.
type MigrationPlan struct {
	Kind       string          `json:"kind"`
	From       int             `json:"from"` // the kind's revision before and after
	To         int             `json:"to"`
	Extends    bool            `json:"extends"` // the new revision extends the kind's tables; nothing is rewritten
	Lines      []string        `json:"lines"`
	Checked    int             `json:"checked"` // live and retiring objects checked against the new revision
	Tenants    []TenantRewrite `json:"tenants,omitempty"`
	Rewritten  int             `json:"rewritten"`
	Told       []string        `json:"told,omitempty"` // one warning per other tenant whose objects are rewritten
	EntryBytes int             `json:"entry_bytes,omitempty"`
	Limit      int             `json:"limit,omitempty"`
}

// TenantRewrite is one tenant's rewritten objects.
type TenantRewrite struct {
	Tenant  string            `json:"tenant"`
	Objects []RewrittenObject `json:"objects"`
}

// RewrittenObject is one object a migration moves into the new revision, with each value
// that changes as "field: old -> new".
type RewrittenObject struct {
	Name     string   `json:"name"`
	ID       ident.ID `json:"id"`
	Writer   string   `json:"writer"`
	Retiring bool     `json:"retiring,omitempty"`
	Changes  []string `json:"changes"`
}

// ObjectDiff is one object's change: op "insert", "update", "retire" or "unchanged".
type ObjectDiff struct {
	Op     string      `json:"op"`
	Kind   string      `json:"kind"`
	Name   string      `json:"name"`
	ID     ident.ID    `json:"id,omitzero"` // zero for a new object
	Fields []FieldDiff `json:"fields"`
	// Derives says what the object derives, for a kind a controller converges: the instance
	// a new workload makes, or what its retirement stops (internal/derive).
	Derives []string `json:"derives,omitempty"`
	// FromRev and ToRev are set by a diff whose two sides are in different revisions of the
	// object's kind: their numbers.
	FromRev int `json:"from_rev,omitempty"`
	ToRev   int `json:"to_rev,omitempty"`
}

type FieldDiff struct {
	ID   kinds.FieldID   `json:"id"`
	Name string          `json:"name"`
	Old  json.RawMessage `json:"old,omitempty"` // absent for a new object
	New  json.RawMessage `json:"new"`
	// OldAbsent and NewAbsent mark a side whose kind revision lacks the field (a diff
	// across a kind change; ADR 0002): absent, not null.
	OldAbsent bool `json:"old_absent,omitempty"`
	NewAbsent bool `json:"new_absent,omitempty"`
	// Effect is a changed field's effect on what runs, for a kind a controller converges:
	// "replace: a new placement generation", "restart: ..." or "live: ...".
	Effect string `json:"effect,omitempty"`
	// Elements says, for a list of records, which elements changed: each is added, removed or
	// replaced whole, never edited in place.
	Elements []string `json:"elements,omitempty"`
	// Default is true when the kind's default filled the value; DefaultIn names the
	// sub-fields of a list of records that defaults filled (principle 6: plan shows them).
	Default   bool     `json:"default,omitempty"`
	DefaultIn []string `json:"default_in,omitempty"`
}

// RefPlan is one reference after the changeset: state "resolved", "unresolved" or "new" (an
// object this changeset creates). Field is a field's name, or "field.sub" for a record's
// sub-field, whose Pos is the record's index.
type RefPlan struct {
	Object string   `json:"object"`
	Field  string   `json:"field"`
	Pos    int      `json:"pos"`
	Key    string   `json:"key,omitempty"`
	Target string   `json:"target"`
	ID     ident.ID `json:"id,omitzero"`
	State  string   `json:"state"`
}

func (r RefPlan) String() string {
	at := r.Object + "." + kinds.RefAt(r.Field, r.Pos)
	if r.Key != "" {
		at = fmt.Sprintf("%s.%s[%q]", r.Object, r.Field, r.Key)
	}
	switch r.State {
	case "new":
		return fmt.Sprintf("%s -> %s (new in this changeset)", at, r.Target)
	case "resolved":
		return fmt.Sprintf("%s -> %s %s", at, r.Target, r.ID)
	}
	return fmt.Sprintf("%s -> %s (unresolved)", at, r.Target)
}

type Result struct {
	Changeset ident.ID       `json:"changeset,omitzero"`
	Approval  ident.ID       `json:"approval,omitzero"`
	Decision  ident.ID       `json:"decision,omitzero"`
	Index     rev.Index      `json:"index"`
	Objects   []ObjectResult `json:"objects"`
	Outcomes  int            `json:"outcomes"`
	Replayed  bool           `json:"replayed,omitempty"`
	Unchanged bool           `json:"unchanged,omitempty"` // nothing to propose; nothing stored
	// Rewritten counts the objects a kind change moved into its new revision; they get no
	// outcome (decision 16). Warnings are the plan's, for the writer (decision 17).
	Rewritten int      `json:"rewritten,omitempty"`
	Warnings  []string `json:"warnings,omitempty"`
	// Waits are the plan's: what each delete that did not retire its object waits for. An
	// object's op is "retired" when the delete's own entry retired it, "retire" otherwise.
	Waits []string `json:"waits,omitempty"`
}

type ObjectResult struct {
	Op   string       `json:"op"`
	Kind string       `json:"kind"`
	Name string       `json:"name"`
	ID   ident.ID     `json:"id"`
	Rev  rev.Revision `json:"rev"`
}

// Rejected is the error of a refused changeset: nothing was proposed or stored.
type Rejected struct {
	Rejections []kinds.Rejection `json:"rejections"`
}

func (r *Rejected) Error() string {
	var b strings.Builder
	for i, x := range r.Rejections {
		if i > 0 {
			b.WriteByte('\n')
		}
		b.WriteString(x.String())
	}
	return b.String()
}

// Package api is the HTTP server and its client, sharing one set of wire types.
package api

import (
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Object is an object as the API shows it: system attributes with names resolved, then each
// field by identity and name, in the authored form (null when absent).
type Object struct {
	ID        ident.ID     `json:"id"`
	Tenant    string       `json:"tenant"` // its path
	TenantID  ident.ID     `json:"tenant_id"`
	Kind      string       `json:"kind"`
	KindID    ident.ID     `json:"kind_id"`
	KindRev   ident.ID     `json:"kind_rev"`
	Name      string       `json:"name"`
	Rev       rev.Revision `json:"rev"`
	Index     rev.Index    `json:"index"`
	Writer    string       `json:"writer"`             // the writer, shown by name
	WriterID  ident.ID     `json:"writer_id"`          // the writer's actor identity
	Source    string       `json:"source,omitempty"`   // "path:line", where the declaration was read
	Changeset ident.ID     `json:"changeset,omitzero"` // none for the seed
	State     string       `json:"state"`
	Fields    []Field      `json:"fields"`
	// Describes is set for a kind object: the kind revision its kind is at.
	Describes *KindRevRef `json:"describes,omitempty"`
	// Refs are the references the object holds, by field and position.
	Refs []Ref `json:"refs,omitempty"`
	// Held is set on a domain, a certificate, a route and a DNS record while a restored
	// control plane holds its writes outside the machine: why, and the command that lifts it.
	Held string `json:"held,omitempty"`
	// HeldBy is set on a retiring object: what holds it, so its retirement has not completed.
	HeldBy []string `json:"held_by,omitempty"`
	// ReadPoint is set on an as-of answer: the index it was read at, and that index's commit
	// time. RefsUnknown says why Refs is empty when the store kept no reference history then.
	ReadPoint   *ReadPoint `json:"read_point,omitempty"`
	RefsUnknown string     `json:"refs_unknown,omitempty"`
	// Migration is set on a revision of history that a kind's migration wrote: the kind
	// change's changeset and the actor who applied it. Writer stays the object's own.
	Migration *MigrationRef `json:"migration,omitempty"`
	// KindRevN is the number of the kind revision the object is shown in, and KindRevNow, on
	// an as-of answer, the kind's revision current at the read point when that differs: an
	// as-of read shows a row in the revision it was written under (ADR 0002's shortfall).
	KindRevN   int `json:"kind_rev_n,omitempty"`
	KindRevNow int `json:"kind_rev_now,omitempty"`
}

// MigrationRef names the migration that wrote a revision: the changeset that changed the
// kind, the actor who applied it, and the kind revision it moved the object to.
type MigrationRef struct {
	Changeset ident.ID `json:"changeset"`
	By        string   `json:"by"`
	Kind      string   `json:"kind"`
	To        int      `json:"to"`
}

// RestoreLive is the answer to POST /v1/restore/live: who lifted the hold, and when.
type RestoreLive struct {
	By     string    `json:"by"`
	At     time.Time `json:"at"`
	Backup string    `json:"backup"`
}

// Ref is one reference: the target's name, and its identity once resolved. Field is the
// field's name, or "field.sub" for a reference inside a list of records, whose Pos is the
// record's index.
type Ref struct {
	Field  string   `json:"field"`
	Pos    int      `json:"pos"`
	Name   string   `json:"name"`
	Target ident.ID `json:"target,omitzero"`  // zero while unresolved
	Tenant string   `json:"tenant,omitempty"` // where it resolves, when not the object's own tenant
	// Withheld: it resolves, in a tenant the token may not read, so its target's identity is
	// left out (a token scoped below the root and a root gateway; scopeRefs).
	Withheld bool `json:"withheld,omitempty"`

	targetTenant ident.ID // where it resolves, for scopeRefs; not sent
}

type Field struct {
	ID    kinds.FieldID   `json:"id"`
	Name  string          `json:"name"`
	Value json.RawMessage `json:"value"`
}

type KindRevRef struct {
	ID ident.ID `json:"id"`
	N  int      `json:"n"`
}

type Changeset struct {
	ID        ident.ID  `json:"id"`
	Writer    string    `json:"writer"`
	WriterID  ident.ID  `json:"writer_id"`
	Agent     string    `json:"agent,omitempty"`
	Actor     string    `json:"actor"`
	RequestID ident.ID  `json:"request_id,omitzero"`
	Approval  ident.ID  `json:"approval,omitzero"`
	DiffHash  string    `json:"diff_hash"`
	Changes   int       `json:"changes"`
	Outcomes  int       `json:"outcomes"`
	Index     rev.Index `json:"index"`
}

// Decision is one controller decision, as `decisions` lists it.
type Decision struct {
	ID           ident.ID            `json:"id"`
	Index        rev.Index           `json:"index"`
	Controller   string              `json:"controller"`
	ControllerID ident.ID            `json:"controller_id"`
	Tenant       string              `json:"tenant"`
	Target       ident.ID            `json:"target,omitzero"`
	TargetKind   string              `json:"target_kind,omitempty"`
	TargetName   string              `json:"target_name,omitempty"`
	RequestID    ident.ID            `json:"request_id,omitzero"`
	Reason       string              `json:"reason"`
	Rows         []store.DecisionRow `json:"rows"`
	// The cause (plans/controllers.md, slice 2): what invoked the controller, the index it
	// read at and the revision of its declaration. Cause is the three in words. All are empty
	// for a decision that recorded none.
	Trigger *entry.Trigger `json:"trigger,omitempty"`
	ReadAt  rev.Index      `json:"read_at,omitzero"`
	DeclRev rev.Revision   `json:"decl_rev,omitzero"`
	Cause   string         `json:"cause,omitempty"`
}

// String is the decision's line: "<index> <controller> <target>: <reason> [<row>, ...]".
func (d Decision) String() string {
	what := "the cluster"
	if d.TargetName != "" {
		what = d.TargetKind + " " + d.TargetName
	}
	rows := make([]string, 0, len(d.Rows))
	for _, r := range d.Rows {
		s := string(r.Op) + " " + r.Kind + " " + r.Name
		if r.Note != "" {
			s += " " + r.Note
		}
		rows = append(rows, s)
	}
	return fmt.Sprintf("%s %s %s: %s [%s]", d.Index, d.Controller, what, d.Reason, strings.Join(rows, ", "))
}

type Change struct {
	Index  rev.Index `json:"index"`
	Op     string    `json:"op"`
	Object Object    `json:"object"`
}

type Figure struct {
	Name  string `json:"name"`
	Value any    `json:"value"`
}

type SnapshotReply struct {
	Index rev.Index `json:"index"`
}

// Error is every refusal's body. A rejected changeset (409) also lists its rejections.
type Error struct {
	Error      string            `json:"error"`
	Rejections []kinds.Rejection `json:"rejections,omitempty"`
}

// Display renders a stored value in its authored form.
func Display(f kinds.Field, v kinds.Value) json.RawMessage { return kinds.Display(f, v) }

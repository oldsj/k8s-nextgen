// Package api is the HTTP server and its client, sharing one set of wire types.
package api

import (
	"encoding/json"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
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
	Writer    string       `json:"writer"`
	Changeset ident.ID     `json:"changeset,omitzero"` // none for the seed
	State     string       `json:"state"`
	Fields    []Field      `json:"fields"`
	// Describes is set for a kind object: the kind revision its kind is at.
	Describes *KindRevRef `json:"describes,omitempty"`
	// Refs are the references the object holds, by field and position.
	Refs []Ref `json:"refs,omitempty"`
}

// Ref is one reference: the target's name, and its identity once resolved.
type Ref struct {
	Field  string   `json:"field"`
	Pos    int      `json:"pos"`
	Name   string   `json:"name"`
	Target ident.ID `json:"target,omitzero"` // zero while unresolved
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
	Agent     string    `json:"agent,omitempty"`
	Actor     string    `json:"actor"`
	RequestID ident.ID  `json:"request_id,omitzero"`
	Approval  ident.ID  `json:"approval,omitzero"`
	DiffHash  string    `json:"diff_hash"`
	Changes   int       `json:"changes"`
	Outcomes  int       `json:"outcomes"`
	Index     rev.Index `json:"index"`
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

// Package entry holds the log entry's payload: encode, decode and the canonical diff. It imports
// no SQL. The payload sits inside stage 1a's envelope (a version byte and a proposal ID).
//
// An entry carries row-level results only. The leader assigns identities and revisions, fills
// defaults, resolves references, opens outcomes and builds the reply; the applier writes what
// the entry says, and generates a new kind revision's tables from kinds.KindRev alone. No SQL
// is in the entry, so another state machine could apply the same log.
package entry

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// Format is the payload format this release reads and writes.
const Format = 2

// MaxBytes caps one encoded entry. Admission refuses a changeset whose entry would pass it.
const MaxBytes = 8 << 20

type Type string // "bootstrap" | "changeset" | "approval" | "decision" | "finalize"

const (
	Bootstrap  Type = "bootstrap"
	ChangesetT Type = "changeset"
	ApprovalT  Type = "approval"
	DecisionT  Type = "decision"
	// FinalizeT brings a store made by an older release forward to this one (plans/stage3.md,
	// slice 1): its kind revisions (new kinds, and revisions that extend a kind's tables),
	// the kind objects they describe, an actor for each new controller, and the new cluster
	// version in Release. Its writer is the release's actor. It is entry format 2 with
	// optional fields (decision 8): an older binary halts on it.
	FinalizeT Type = "finalize"
)

// Release is a finalize entry's cluster versions: the store's before, and after. The bootstrap
// entry carries one too, From 0 and To the cluster version the store starts at, so a member
// that rebuilds its database from the log records the version the store was made at, not the
// version of the binary that replays it. A bootstrap entry without one was written by
// release 1, before the field existed.
type Release struct {
	From int `json:"from"`
	To   int `json:"to"`
}

type Op string // "insert" | "update" | "retire" | "tombstone"

const (
	Insert Op = "insert"
	Update Op = "update"
	Retire Op = "retire"
	// Tombstone ends a retiring declared object's retirement: its state becomes retired, its
	// writer stays, and the references it held go (the applier removes them, and fails the
	// entry if a dependency reference still resolves to the object). A decision by
	// controller:retirement writes one, for any kind, once nothing holds the object. A
	// changeset's entry carries one too, after the object's retire row, when nothing holds the
	// object at the delete (plans/controllers.md, slice 1, decision 2).
	Tombstone Op = "tombstone"
	// Move rewrites one live or retiring object into its kind's new revision, which has tables
	// of its own (plans/stage3.md, slice 3, decision 16): the row leaves From's table, and the
	// new one, with every field in Set, goes in KindRev's. Its writer, state and source stay,
	// and its revision goes up by one. Only a changeset that changes the object's kind, in
	// the same entry, writes one. It is entry format 2 with optional fields (decision 8).
	Move Op = "move"
)

type Entry struct {
	V   int     `json:"v"`   // payload format, 2
	Gen rev.Gen `json:"gen"` // the generation the leader admitted under
	// Time is the commit time, the leader's wall clock in Unix ms, never below the previous
	// entry's. Running is the cluster's running time in ms, which continues from the last
	// entry after a restart. The store stamps both as it proposes; the applier halts if either
	// decreases.
	Time      int64           `json:"time"`
	Running   int64           `json:"running"`
	Type      Type            `json:"type"`
	Changeset *Changeset      `json:"cs,omitempty"`
	Approval  *Approval       `json:"ap,omitempty"`
	Decision  *Decision       `json:"dec,omitempty"`
	Request   *Request        `json:"req,omitempty"`
	Release   *Release        `json:"rel,omitempty"` // a finalize entry's cluster versions
	KindRevs  []kinds.KindRev `json:"krs,omitempty"` // new kind revisions; the applier generates or extends their tables
	Rows      []Row           `json:"rows,omitempty"`
	Refs      []RefSet        `json:"refs,omitempty"`
	Resolves  []Resolve       `json:"res,omitempty"`
}

type Row struct {
	Op      Op                            `json:"op"`
	KindRev ident.ID                      `json:"kr"`
	ID      ident.ID                      `json:"id"`
	Tenant  ident.ID                      `json:"t"`
	Name    string                        `json:"n"`
	Rev     rev.Revision                  `json:"rev"`
	Prev    rev.Revision                  `json:"prev,omitzero"` // zero for insert; the apply loop's tripwire
	Writer  ident.ID                      `json:"w"`             // the writer's actor identity
	Source  *Source                       `json:"src,omitempty"`
	Set     map[kinds.FieldID]kinds.Value `json:"set,omitempty"` // insert and move: every field; update: changed fields
	Old     map[kinds.FieldID]kinds.Value `json:"old,omitempty"` // update: those fields' values before
	// A move's source: the kind revision the object is read in before it, and whether it is
	// retiring. Both are tripwires the applier checks against the row it moves.
	From     ident.ID `json:"from,omitzero"`
	Retiring bool     `json:"retiring,omitempty"`
}

// Obligation is what a resolved reference obliges: 1 dependency, 2 belongs to (stage 2).
// Evidence is never a row here.
type Obligation int

const (
	Dependency Obligation = 1
	BelongsTo  Obligation = 2
)

type Ref struct {
	Pos    int        `json:"pos"` // index in a list or a map's key order; 0 for a single reference
	Kind   ident.ID   `json:"k"`   // the target's kind
	Tenant ident.ID   `json:"t"`
	Name   string     `json:"n"`
	Target ident.ID   `json:"to,omitzero"` // zero while unresolved
	Obl    Obligation `json:"o"`
}

// RefSet replaces every reference of (From, Field). Lists and maps are whole values (assumed
// choice 4), so their references are rewritten whole.
type RefSet struct {
	From  ident.ID      `json:"from"`
	Field kinds.FieldID `json:"f"`
	Refs  []Ref         `json:"refs"`
}

// Resolve gives a waiting reference its target, in the entry that creates the target.
type Resolve struct {
	From   ident.ID      `json:"from"`
	Field  kinds.FieldID `json:"f"`
	Pos    int           `json:"pos"`
	Target ident.ID      `json:"to"`
}

// Source is where a declared row was read from, as the client read it. It is not in the
// canonical diff, so reformatting a file does not void an approval.
type Source struct {
	Path string `json:"path"`
	Line int    `json:"line"`
}

type Changeset struct {
	ID        ident.ID `json:"id"`
	Tenant    ident.ID `json:"t"`
	Writer    ident.ID `json:"w"`
	Agent     ident.ID `json:"agent,omitzero"`
	RequestID ident.ID `json:"req,omitzero"`
	Approval  ident.ID `json:"ap,omitzero"`
	DiffHash  Hash     `json:"diff"`
	Changes   int      `json:"changes"`
}

// Decision is a controller's decision record: who decided what about which declared object,
// and why. Its rows are the entry's rows; it opens no outcome and has no canonical diff.
type Decision struct {
	ID         ident.ID `json:"id"`
	Tenant     ident.ID `json:"t"`
	Target     ident.ID `json:"target,omitzero"` // zero for a node_session decision
	Controller ident.ID `json:"c"`               // the controller's actor identity
	RequestID  ident.ID `json:"req,omitzero"`
	Reason     string   `json:"reason"`
	// Notes are one short line per row, in row order, for the decision's display: "R0104
	// open", "lost node fake-a generation 3", "converged". Admission writes them.
	Notes []string `json:"notes,omitempty"`
}

type Request struct {
	Actor   ident.ID        `json:"actor"` // request IDs are scoped to the actor's identity
	ID      ident.ID        `json:"id"`
	Content Hash            `json:"content"`
	Reply   json.RawMessage `json:"reply"` // built by the leader; the log index is read from the row, never patched in
}

type Approval struct {
	ID       ident.ID        `json:"id"`
	Tenant   ident.ID        `json:"t"`
	Writer   ident.ID        `json:"w"`
	Agent    ident.ID        `json:"agent,omitzero"`
	For      ident.ID        `json:"for"` // the proposer: only they, or their agent, apply it
	Input    json.RawMessage `json:"input"`
	Diff     json.RawMessage `json:"diff"`
	DiffHash Hash            `json:"diff_hash"`
	Policies []string        `json:"policies"`
}

// Hash is a SHA-256, shown as "sha256:<hex>".
type Hash [32]byte

func Sum(b []byte) Hash { return sha256.Sum256(b) }

func (h Hash) String() string { return "sha256:" + hex.EncodeToString(h[:]) }

func (h Hash) MarshalText() ([]byte, error) { return []byte(h.String()), nil }

func (h *Hash) UnmarshalText(b []byte) error {
	s, ok := strings.CutPrefix(string(b), "sha256:")
	if !ok || len(s) != 64 {
		return fmt.Errorf("%q is not sha256:<64 hex digits>", b)
	}
	_, err := hex.Decode(h[:], []byte(s))
	return err
}

// ErrTooBig means the encoded entry is over MaxBytes. Encode still returns the bytes, so the
// caller can say how big it was.
var ErrTooBig = errors.New("the entry is over the cap")

// ErrFormat means the payload's format is one this release does not read. The store halts the
// member on it (ADR 0020); it is never recorded as a failed entry.
var ErrFormat = errors.New("payload format not read by this release")

func Encode(e *Entry) ([]byte, error) {
	if e.V != Format {
		return nil, fmt.Errorf("encode: format %d: %w", e.V, ErrFormat)
	}
	b, err := json.Marshal(e)
	if err == nil && len(b) > MaxBytes {
		err = fmt.Errorf("encode: %d bytes is over the entry cap of %d: %w", len(b), MaxBytes, ErrTooBig)
	}
	return b, err
}

func Decode(b []byte) (*Entry, error) {
	var v struct {
		V int `json:"v"`
	}
	if err := json.Unmarshal(b, &v); err != nil {
		return nil, fmt.Errorf("decode: %v: %w", err, ErrFormat)
	}
	if v.V != Format {
		return nil, fmt.Errorf("decode: format %d: %w", v.V, ErrFormat)
	}
	// A field this release does not know means a binary that should not be running: a new
	// entry field is written only after finalize (ADR 0020). It halts the member.
	var e Entry
	d := json.NewDecoder(bytes.NewReader(b))
	d.DisallowUnknownFields()
	if err := d.Decode(&e); err != nil {
		if strings.Contains(err.Error(), "unknown field") {
			return nil, fmt.Errorf("decode: %v: %w", err, ErrFormat)
		}
		return nil, fmt.Errorf("decode: %w", err)
	}
	return &e, nil
}

// FromSeed builds the bootstrap entry from the seed: its kind revisions and one insert per
// object, at revision 1 of the seed's generation, and this release's version as the cluster
// version the store starts at. The store stamps its times as it proposes.
func FromSeed(s kinds.SeedSet) *Entry {
	e := &Entry{V: Format, Gen: s.Gen, Type: Bootstrap, KindRevs: s.KindRevs, Release: &Release{To: release.Version}}
	for _, o := range s.Objects {
		e.Rows = append(e.Rows, Row{
			Op: Insert, KindRev: o.KindRev, ID: o.ID, Tenant: o.Tenant, Name: o.Name,
			Rev: rev.Revision{Gen: s.Gen, N: 1}, Writer: s.Writer, Set: o.Fields,
		})
	}
	return e
}

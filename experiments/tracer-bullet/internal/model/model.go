// Package model holds the seed kinds, validation from the kind object, diff and references.
package model

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"reflect"
	"sort"
	"strings"

	"tracerbullet/internal/store"
)

const SystemTenant = "root"

type FieldSpec struct {
	Name     string          `json:"name"`
	Type     string          `json:"type"` // string | int | list<string> | list<ref:KIND> | enum
	Required bool            `json:"required,omitempty"`
	Default  json.RawMessage `json:"default,omitempty"`
	Min      *int            `json:"min,omitempty"`
	Max      *int            `json:"max,omitempty"`
	Values   []string        `json:"values,omitempty"`
}

type KindSchema struct {
	Class  string      `json:"class"`
	Fields []FieldSpec `json:"fields"`
}

func ip(i int) *int { return &i }

// Seed is the first log entry: the kind objects `kind` and `workload`.
func Seed() store.Entry {
	kindKind := KindSchema{Class: "declared", Fields: []FieldSpec{
		{Name: "class", Type: "enum", Values: []string{"declared"}, Required: true},
		{Name: "fields", Type: "list<object>", Required: true},
	}}
	workload := KindSchema{Class: "declared", Fields: []FieldSpec{
		{Name: "image", Type: "string", Required: true},
		{Name: "command", Type: "list<string>"},
		{Name: "port", Type: "int", Min: ip(1), Max: ip(65535)},
		{Name: "calls", Type: "list<ref:workload>", Default: json.RawMessage(`[]`)},
		{Name: "isolation", Type: "enum", Values: []string{"sandbox"}, Default: json.RawMessage(`"sandbox"`)},
		{Name: "lifecycle", Type: "enum", Values: []string{"service", "job"}, Default: json.RawMessage(`"service"`)},
	}}
	row := func(name string, ks KindSchema) store.Row {
		b, _ := json.Marshal(ks)
		return store.Row{Op: "insert", ID: store.NewID(), Tenant: SystemTenant, Kind: "kind", Class: "declared",
			Name: name, Revision: 1, Fields: b, Writer: "system"}
	}
	rows := []store.Row{row("kind", kindKind), row("workload", workload)}
	res, _ := json.Marshal(map[string]any{"changeset_id": "cs_1", "revisions": []map[string]any{
		{"id": rows[0].ID, "name": "kind", "revision": 1}, {"id": rows[1].ID, "name": "workload", "revision": 1}}})
	return store.Entry{Type: "seed", Tenant: SystemTenant, Actor: "system", RequestID: "seed", ChangesetID: "cs_1",
		Cause: "bootstrap", Rows: rows, Result: res}
}

// Changeset is what a client sends.
type Changeset struct {
	Changes []Change `json:"changes"`
}

type Change struct {
	Op     string                     `json:"op"` // put | delete
	Kind   string                     `json:"kind"`
	Name   string                     `json:"name"`
	Fields map[string]json.RawMessage `json:"fields,omitempty"`
}

func (c Changeset) Hash() string {
	b, _ := json.Marshal(c) // maps marshal with sorted keys
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

type Rejection struct {
	Code    string `json:"code"`
	Path    string `json:"path"`
	Message string `json:"message"`
}

type FieldDiff struct {
	Old json.RawMessage `json:"old,omitempty"`
	New json.RawMessage `json:"new,omitempty"`
}

type DiffItem struct {
	Op           string               `json:"op"` // create | update | retire | unchanged
	Kind         string               `json:"kind"`
	Name         string               `json:"name"`
	ID           string               `json:"id,omitempty"`
	FromRevision int                  `json:"from_revision"`
	Fields       map[string]FieldDiff `json:"fields,omitempty"`
}

type RefView struct {
	From  string `json:"from"`
	Path  string `json:"path"`
	To    string `json:"to"`
	State string `json:"state"` // resolved | unresolved
}

type Plan struct {
	ReadIndex  uint64      `json:"read_index"`
	Diff       []DiffItem  `json:"diff"`
	Refs       []RefView   `json:"refs"`
	Rejections []Rejection `json:"rejections"`
	Warnings   []string    `json:"warnings"`
	// For apply only.
	Rows      []store.Row `json:"-"`
	RefRows   []store.Ref `json:"-"`
	ClearRefs []string    `json:"-"`
}

func loadSchema(s *store.Store, kind string) (*KindSchema, error) {
	o, err := s.Declared(SystemTenant, "kind", kind)
	if err != nil || o == nil {
		return nil, err
	}
	var ks KindSchema
	if err := json.Unmarshal(o.Fields, &ks); err != nil {
		return nil, err
	}
	return &ks, nil
}

// validate checks fields against the kind object and fills defaults.
func validate(ks *KindSchema, name string, in map[string]json.RawMessage) (map[string]json.RawMessage, []Rejection, []store.Ref) {
	out := map[string]json.RawMessage{}
	var rej []Rejection
	var refs []store.Ref
	known := map[string]bool{}
	for _, f := range ks.Fields {
		known[f.Name] = true
		path := name + "." + f.Name
		v, ok := in[f.Name]
		if !ok || string(v) == "null" {
			if f.Required {
				rej = append(rej, Rejection{"P0101", path, fmt.Sprintf("the field %q is required", f.Name)})
			} else if f.Default != nil {
				out[f.Name] = f.Default
			}
			continue
		}
		bad := func(want string) {
			rej = append(rej, Rejection{"P0102", path, fmt.Sprintf("the field %q must be %s, got %s", f.Name, want, string(v))})
		}
		switch {
		case f.Type == "string":
			var x string
			if json.Unmarshal(v, &x) != nil {
				bad("a string")
				continue
			}
		case f.Type == "int":
			var x int
			if json.Unmarshal(v, &x) != nil {
				bad("an integer")
				continue
			}
			if (f.Min != nil && x < *f.Min) || (f.Max != nil && x > *f.Max) {
				bad(fmt.Sprintf("between %d and %d", *f.Min, *f.Max))
				continue
			}
		case f.Type == "list<string>":
			var x []string
			if json.Unmarshal(v, &x) != nil {
				bad("a list of strings")
				continue
			}
		case f.Type == "enum":
			var x string
			if json.Unmarshal(v, &x) != nil || !contains(f.Values, x) {
				bad("one of " + strings.Join(f.Values, ", "))
				continue
			}
		case strings.HasPrefix(f.Type, "list<ref:"):
			target := strings.TrimSuffix(strings.TrimPrefix(f.Type, "list<ref:"), ">")
			var x []string
			if json.Unmarshal(v, &x) != nil {
				bad("a list of " + target + " names")
				continue
			}
			for i, t := range x {
				refs = append(refs, store.Ref{Path: fmt.Sprintf("%s[%d]", f.Name, i), TargetKind: target, TargetName: t})
			}
		}
		out[f.Name] = v
	}
	var unknown []string
	for k := range in {
		if !known[k] {
			unknown = append(unknown, k)
		}
	}
	sort.Strings(unknown)
	for _, k := range unknown {
		rej = append(rej, Rejection{"P0103", name + "." + k, fmt.Sprintf("the kind has no field %q", k)})
	}
	return out, rej, refs
}

func contains(xs []string, x string) bool {
	for _, y := range xs {
		if y == x {
			return true
		}
	}
	return false
}

// Evaluate plans a changeset for a tenant against the current state.
func Evaluate(s *store.Store, tenant, writer string, cs Changeset) (*Plan, error) {
	idx, _ := s.Applied()
	p := &Plan{ReadIndex: idx, Diff: []DiffItem{}, Refs: []RefView{}, Rejections: []Rejection{}, Warnings: []string{}}
	deleting := map[string]bool{}
	creating := map[string]bool{}
	for _, c := range cs.Changes {
		if c.Op == "delete" {
			deleting[c.Kind+"/"+c.Name] = true
		} else {
			creating[c.Kind+"/"+c.Name] = true
		}
	}
	for i, c := range cs.Changes {
		ks, err := loadSchema(s, c.Kind)
		if err != nil {
			return nil, err
		}
		if ks == nil || c.Kind == "kind" {
			p.Rejections = append(p.Rejections, Rejection{"P0104", fmt.Sprintf("changes[%d].kind", i), fmt.Sprintf("there is no kind %q", c.Kind)})
			continue
		}
		if c.Name == "" {
			p.Rejections = append(p.Rejections, Rejection{"P0101", fmt.Sprintf("changes[%d].name", i), "a name is required"})
			continue
		}
		cur, err := s.Declared(tenant, c.Kind, c.Name)
		if err != nil {
			return nil, err
		}
		switch c.Op {
		case "delete":
			if cur == nil {
				p.Warnings = append(p.Warnings, fmt.Sprintf("%s %s does not exist; nothing to delete", c.Kind, c.Name))
				continue
			}
			rows, err := s.DB.Query(`SELECT o.name, r.path FROM refs r JOIN objects o ON o.id=r.from_id
				WHERE r.target_id=? AND o.retired=0`, cur.ID)
			if err != nil {
				return nil, err
			}
			for rows.Next() {
				var from, path string
				rows.Scan(&from, &path)
				if !deleting[c.Kind+"/"+from] {
					p.Rejections = append(p.Rejections, Rejection{"P0201", c.Name,
						fmt.Sprintf("%s %s is still referenced by %s.%s", c.Kind, c.Name, from, path)})
				}
			}
			rows.Close()
			p.Diff = append(p.Diff, DiffItem{Op: "retire", Kind: c.Kind, Name: c.Name, ID: cur.ID, FromRevision: cur.Revision})
			p.Rows = append(p.Rows, store.Row{Op: "retire", ID: cur.ID, Tenant: tenant, Kind: c.Kind, Class: "declared",
				Name: c.Name, Revision: cur.Revision + 1, Fields: cur.Fields, Writer: writer})
		case "put":
			fields, rej, refs := validate(ks, c.Name, c.Fields)
			p.Rejections = append(p.Rejections, rej...)
			if len(rej) > 0 {
				continue
			}
			nf, _ := json.Marshal(fields)
			d := DiffItem{Kind: c.Kind, Name: c.Name, Fields: map[string]FieldDiff{}}
			var id string
			if cur == nil {
				d.Op = "create"
				id = store.NewID()
				for k, v := range fields {
					d.Fields[k] = FieldDiff{New: v}
				}
				p.Rows = append(p.Rows, store.Row{Op: "insert", ID: id, Tenant: tenant, Kind: c.Kind, Class: "declared",
					Name: c.Name, Revision: 1, Fields: nf, Writer: writer})
			} else {
				id = cur.ID
				d.ID, d.FromRevision = cur.ID, cur.Revision
				var old map[string]json.RawMessage
				json.Unmarshal(cur.Fields, &old)
				for k, v := range fields {
					if !jsonEqual(old[k], v) {
						d.Fields[k] = FieldDiff{Old: old[k], New: v}
					}
				}
				for k, v := range old {
					if _, ok := fields[k]; !ok {
						d.Fields[k] = FieldDiff{Old: v}
					}
				}
				if len(d.Fields) == 0 {
					d.Op = "unchanged"
					p.Diff = append(p.Diff, d)
					continue
				}
				d.Op = "update"
				p.Rows = append(p.Rows, store.Row{Op: "update", ID: id, Tenant: tenant, Kind: c.Kind, Class: "declared",
					Name: c.Name, Revision: cur.Revision + 1, Fields: nf, Writer: writer})
			}
			p.Diff = append(p.Diff, d)
			p.ClearRefs = append(p.ClearRefs, id)
			for _, r := range refs {
				r.FromID = id
				rv := RefView{From: c.Name, Path: r.Path, To: r.TargetKind + " " + r.TargetName, State: "unresolved"}
				t, err := s.Declared(tenant, r.TargetKind, r.TargetName)
				if err != nil {
					return nil, err
				}
				if t != nil && !deleting[r.TargetKind+"/"+r.TargetName] {
					tid := t.ID
					r.TargetID = &tid
					rv.State = "resolved"
				} else if creating[r.TargetKind+"/"+r.TargetName] {
					rv.State = "resolved in this changeset"
				}
				p.RefRows = append(p.RefRows, r)
				p.Refs = append(p.Refs, rv)
			}
		default:
			p.Rejections = append(p.Rejections, Rejection{"P0105", fmt.Sprintf("changes[%d].op", i), "op must be put or delete"})
		}
	}
	return p, nil
}

func jsonEqual(a, b json.RawMessage) bool {
	var x, y any
	if json.Unmarshal(a, &x) != nil || json.Unmarshal(b, &y) != nil {
		return string(a) == string(b)
	}
	return reflect.DeepEqual(x, y)
}

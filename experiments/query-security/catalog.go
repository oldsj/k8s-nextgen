package main

// Server-side resolution: who may read what now, and which kinds a name
// means at the context tenant as of a time. Trusted code; reads the physical
// schema on a separate, plain connection.

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
)

type kindRev struct {
	ID       int
	Owner    string
	Name     string
	Revision int
	Columns  []string
}

type scope struct {
	Actor         string
	Context       string
	AsOf          string // RFC 3339, UTC, server-formatted
	Now           string
	Readable      []string // tenants the actor may read now (sorted)
	Offered       []int64  // objects offered to a readable tenant, now
	OfferedByKind map[int][]int64
	Kinds         []kindRev
}

func (s *scope) key() string {
	var b strings.Builder
	fmt.Fprintf(&b, "%s|%s|%v|%v|", s.Context, s.AsOf, s.Readable, s.Offered)
	for _, k := range s.Kinds {
		fmt.Fprintf(&b, "%d.%d,", k.ID, k.Revision)
	}
	return b.String()
}

func (s *scope) kind(name string) *kindRev {
	for i := range s.Kinds {
		if strings.EqualFold(s.Kinds[i].Name, name) {
			return &s.Kinds[i]
		}
	}
	return nil
}

func isAncestorOrSelf(anc, t string) bool {
	return anc == t || strings.HasPrefix(t, anc+"/")
}

// resolve builds the scope. Errors here are about the request, not data.
func resolve(db *sql.DB, actor, context, asOf, now string) (*scope, error) {
	s := &scope{Actor: actor, AsOf: asOf, Now: now}
	var tenants []string
	rows, err := db.Query(`SELECT path FROM tenants`)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var p string
		rows.Scan(&p)
		tenants = append(tenants, p)
	}
	rows.Close()
	// Grants valid now. ADR 0002: today's rights apply to old rows.
	var granted []string
	rows, err = db.Query(`SELECT tenant FROM grants WHERE actor = ? AND valid_from <= ? AND valid_to > ?`, actor, now, now)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var t string
		rows.Scan(&t)
		granted = append(granted, t)
	}
	rows.Close()
	if len(granted) == 0 {
		return nil, fmt.Errorf("actor has no read grant")
	}
	sort.Slice(granted, func(i, j int) bool { return len(granted[i]) < len(granted[j]) })
	set := map[string]bool{}
	for _, g := range granted {
		for _, t := range tenants {
			if isAncestorOrSelf(g, t) {
				set[t] = true
			}
		}
	}
	for t := range set {
		s.Readable = append(s.Readable, t)
	}
	sort.Strings(s.Readable)
	if context == "" {
		context = granted[0]
	}
	if !set[context] {
		return nil, fmt.Errorf("context tenant not readable")
	}
	s.Context = context
	// Offers to readable tenants, now.
	rows, err = db.Query(`SELECT f.object_id, f.tenant, (SELECT o.kind_id FROM objects o WHERE o.id = f.object_id LIMIT 1) FROM offers f WHERE f.valid_from <= ? AND f.valid_to > ?`, now, now)
	if err != nil {
		return nil, err
	}
	s.OfferedByKind = map[int][]int64{}
	for rows.Next() {
		var id int64
		var t string
		var k sql.NullInt64
		rows.Scan(&id, &t, &k)
		if set[t] {
			s.Offered = append(s.Offered, id)
			s.OfferedByKind[int(k.Int64)] = append(s.OfferedByKind[int(k.Int64)], id)
		}
	}
	rows.Close()
	// Kinds visible at the context as of the time: nearest owner wins.
	rows, err = db.Query(`SELECT kind_id, owner_tenant, name, revision, columns_json FROM kinds WHERE valid_from <= ? AND valid_to > ?`, asOf, asOf)
	if err != nil {
		return nil, err
	}
	best := map[string]kindRev{}
	for rows.Next() {
		var k kindRev
		var cj string
		rows.Scan(&k.ID, &k.Owner, &k.Name, &k.Revision, &cj)
		json.Unmarshal([]byte(cj), &k.Columns)
		if !isAncestorOrSelf(k.Owner, context) {
			continue
		}
		key := strings.ToLower(k.Name)
		if b, ok := best[key]; !ok || len(k.Owner) > len(b.Owner) {
			best[key] = k
		}
	}
	rows.Close()
	for _, k := range best {
		s.Kinds = append(s.Kinds, k)
	}
	sort.Slice(s.Kinds, func(i, j int) bool { return s.Kinds[i].Name < s.Kinds[j].Name })
	return s, nil
}

// Logical tables and their columns, as the tenant sees them.
func (s *scope) tables() map[string][]string {
	t := map[string][]string{
		"kind":      {"name", "owner", "revision", "columns"},
		"reference": {"from_id", "field", "to_id"},
	}
	for _, k := range s.Kinds {
		if _, clash := t[strings.ToLower(k.Name)]; clash {
			continue
		}
		t[strings.ToLower(k.Name)] = append([]string{"id", "tenant", "name"}, k.Columns...)
	}
	return t
}

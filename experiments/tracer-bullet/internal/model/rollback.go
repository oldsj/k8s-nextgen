package model

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	"tracerbullet/internal/store"
)

// RollbackPlan is ADR 0002's "rolling a tenant back is a new changeset of current
// shapes": the tenant's declared state at a past index, converted forward through
// every kind migration since, planned against today.
type RollbackPlan struct {
	Tenant        string    `json:"tenant"`
	ToIndex       uint64    `json:"to_index"`
	ToTime        string    `json:"to_time"`
	Changeset     Changeset `json:"changeset"`
	Notes         []string  `json:"notes"`
	NotRestorable []string  `json:"not_restorable"`
	Plan          *Plan     `json:"plan"`
}

func Rollback(s *store.Store, tenant, actor string, to uint64) (*RollbackPlan, error) {
	rp := &RollbackPlan{Tenant: tenant, ToIndex: to, Notes: []string{}, NotRestorable: []string{}}
	s.DB.QueryRow(`SELECT coalesce(at,'') FROM log WHERE idx<=? ORDER BY idx DESC LIMIT 1`, to).Scan(&rp.ToTime)
	kinds, err := s.Query(`kind='kind' AND class='declared' AND retired=0 AND name!='kind'`)
	if err != nil {
		return nil, err
	}
	for _, k := range kinds {
		var ks KindSchema
		json.Unmarshal(k.Fields, &ks)
		if ks.Class != "declared" {
			continue
		}
		kindNow := k.Revision
		type past struct {
			id, name, fields string
			kindRev           int
		}
		var pasts []past
		rows, err := s.DB.Query(`SELECT h.id, h.name, h.fields, h.kind_rev, h.op FROM history h
			JOIN (SELECT id, max(revision) r FROM history WHERE kind=? AND tenant=? AND log_index<=? GROUP BY id) m ON m.id=h.id AND m.r=h.revision
			ORDER BY h.name`, k.Name, tenant, to)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var p past
			var op string
			rows.Scan(&p.id, &p.name, &p.fields, &p.kindRev, &op)
			if op != "retire" {
				pasts = append(pasts, p)
			}
		}
		rows.Close()
		inPast := map[string]bool{}
		for _, p := range pasts {
			inPast[p.name] = true
			var f map[string]json.RawMessage
			json.Unmarshal([]byte(p.fields), &f)
			conv, lost, err := ConvertForward(s, k.Name, f, p.kindRev, kindNow)
			if err != nil {
				return nil, err
			}
			if p.kindRev < kindNow {
				var steps []string
				for r := p.kindRev + 1; r <= kindNow; r++ {
					kr, _ := KindAt(s, k.Name, r)
					if kr.Migration == nil {
						steps = append(steps, fmt.Sprintf("revision %d: compatible, nothing to convert", r))
						continue
					}
					var ss []string
					for _, st := range kr.Migration.Steps {
						ss = append(ss, st.String())
					}
					steps = append(steps, fmt.Sprintf("revision %d: %s", r, strings.Join(ss, ", ")))
				}
				rp.Notes = append(rp.Notes, fmt.Sprintf("%s %s was written under kind revision %d; converted forward to %d (%s)",
					k.Name, p.name, p.kindRev, kindNow, strings.Join(steps, "; ")))
			}
			for _, l := range lost {
				rp.NotRestorable = append(rp.NotRestorable, fmt.Sprintf("%s %s: %s", k.Name, p.name, l))
			}
			cur, _ := s.Declared(tenant, k.Name, p.name)
			switch {
			case cur == nil:
				rp.Notes = append(rp.Notes, fmt.Sprintf("%s %s (%s) has been deleted since; it comes back under a new identity, the old one stays retired", k.Name, p.name, p.id))
			case cur.ID != p.id:
				rp.Notes = append(rp.Notes, fmt.Sprintf("%s %s is now %s, not %s; the rollback writes a new revision of the current identity", k.Name, p.name, cur.ID, p.id))
			}
			if cur != nil && cur.Writer != actor {
				rp.Notes = append(rp.Notes, fmt.Sprintf("%s %s is written by %s; applying this as %s would change its writer (ADR 0004 needs a recorded transfer)", k.Name, p.name, cur.Writer, actor))
			}
			rp.Changeset.Changes = append(rp.Changeset.Changes, Change{Op: "put", Kind: k.Name, Name: p.name, Fields: conv})
		}
		now, err := s.Query(`tenant=? AND kind=? AND class='declared' AND retired=0`, tenant, k.Name)
		if err != nil {
			return nil, err
		}
		var dels []string
		for _, o := range now {
			if !inPast[o.Name] {
				dels = append(dels, o.Name)
			}
		}
		sort.Strings(dels)
		for _, n := range dels {
			rp.Changeset.Changes = append(rp.Changeset.Changes, Change{Op: "delete", Kind: k.Name, Name: n})
		}
	}
	rp.Notes = append(rp.Notes, "kinds are not rolled back: they belong to the root tenant, and this rolls back one tenant's declared objects")
	p, err := Evaluate(s, tenant, actor, rp.Changeset)
	if err != nil {
		return nil, err
	}
	rp.Plan = p
	return rp, nil
}

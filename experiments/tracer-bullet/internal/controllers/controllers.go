package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"strings"
	"time"

	"tracerbullet/internal/store"
)

type PlacementFacts struct {
	NodeName     string `json:"node_name"`
	SessionID    string `json:"session_id"`
	RegisteredAt string `json:"registered_at"`
	Reason       string `json:"reason"`
}

type PlacementFields struct {
	WorkloadID string         `json:"workload_id"`
	Revision   int            `json:"revision"`
	InstanceID string         `json:"instance_id"`
	NodeID     string         `json:"node_id"`
	Generation int            `json:"generation"`
	Facts      PlacementFacts `json:"facts"`
}

type InstanceFields struct {
	WorkloadID          string `json:"workload_id"`
	Revision            int    `json:"revision"`
	PlacementGeneration int    `json:"placement_generation"`
	NodeID              string `json:"node_id"`
	Desired             string `json:"desired"`
}

type OutcomeFields struct {
	ChangesetID    string          `json:"changeset_id"`
	TargetID       string          `json:"target_id"`
	TargetName     string          `json:"target_name"`
	TargetRevision int             `json:"target_revision"`
	Op             string          `json:"op"` // insert | update | retire
	State          string          `json:"state"`
	SupersededBy   string          `json:"superseded_by,omitempty"`
	Evidence       *Observation    `json:"evidence,omitempty"`
	DiagnosisID    string          `json:"diagnosis_id,omitempty"`
	Detail         string          `json:"detail,omitempty"`
	DecidedAt      string          `json:"decided_at,omitempty"`
	Extra          json.RawMessage `json:"extra,omitempty"`
}

type DiagnosisFacts struct {
	ExitCode   *int     `json:"exit_code,omitempty"`
	RunSeconds float64  `json:"run_seconds"`
	LastOutput []string `json:"last_output"`
	NodeName   string   `json:"node_name"`
	Error      string   `json:"error,omitempty"`
	Image      string   `json:"image,omitempty"`
}

type DiagnosisFields struct {
	Code       string         `json:"code"`
	Title      string         `json:"title"`
	TargetID   string         `json:"target_id"`
	InstanceID string         `json:"instance_id"`
	Generation int            `json:"generation"`
	StartedAt  string         `json:"started_at"`
	EndedAt    string         `json:"ended_at,omitempty"`
	Facts      DiagnosisFacts `json:"facts"`
}

type WorkloadFields struct {
	Image     string   `json:"image"`
	Command   []string `json:"command"`
	Port      int      `json:"port"`
	Ports     []int    `json:"ports"` // round 2: workload kind revision 3 renames port to ports
	Calls     []string `json:"calls"`
	Isolation string   `json:"isolation"`
	Lifecycle string   `json:"lifecycle"`
}

// EffectivePorts reads either shape of the workload kind. The control plane's own
// code is where "kinds are data" stops: this function had to change for the migration.
func (w WorkloadFields) EffectivePorts() []int {
	if len(w.Ports) > 0 {
		return w.Ports
	}
	if w.Port != 0 {
		return []int{w.Port}
	}
	return nil
}

// SpecHash is what the node runs, independent of the declaration's shape.
func SpecHash(raw []byte) string {
	var w WorkloadFields
	json.Unmarshal(raw, &w)
	b, _ := json.Marshal([]any{w.Image, w.Command, w.EffectivePorts(), w.Lifecycle, w.Isolation})
	return string(b)
}

var Titles = map[string]string{
	"R0101": "the image cannot be pulled",
	"R0102": "the main process exits on start",
	"R0103": "the job exits with an error",
	"R0104": "the main process exits",
}

func mustJSON(v any) json.RawMessage {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}

func sp(s string) *string { return &s }

// RunScheduler places every live workload whose placement is missing or older than
// its revision on the one registered node, and stops instances of retired workloads.
func (st *State) RunScheduler() {
	t := time.NewTicker(2 * time.Second)
	for {
		select {
		case <-t.C:
		case <-st.Kick:
		}
		if err := st.schedule(); err != nil {
			log.Printf("scheduler: %v", err)
		}
	}
}

func (st *State) schedule() error {
	Admission.Lock()
	defer Admission.Unlock()
	wls, err := st.S.Query(`kind='workload' AND class='declared'`)
	if err != nil {
		return err
	}
	for _, w := range wls {
		pl, _ := st.S.One(`kind='placement' AND belongs_to=? AND retired=0`, w.ID)
		in, _ := st.S.One(`kind='instance' AND belongs_to=? AND retired=0`, w.ID)
		var pf PlacementFields
		var inf InstanceFields
		if pl != nil {
			json.Unmarshal(pl.Fields, &pf)
		}
		if in != nil {
			json.Unmarshal(in.Fields, &inf)
		}
		if w.Retired {
			if in != nil && inf.Desired == "stopped" {
				// Teardown done when the node reports a terminal state for the current generation.
				ob := st.Obs(in.ID, inf.PlacementGeneration)
				if ob != nil && (ob.State == "stopped" || ob.State == "exited" || ob.State == "failed") {
					rows := []store.Row{{Op: "retire", ID: in.ID, Tenant: w.Tenant, Kind: "instance", Class: "decision", Name: in.Name,
						Revision: in.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(inf), Writer: "scheduler"}}
					if pl != nil {
						rows = append(rows, store.Row{Op: "retire", ID: pl.ID, Tenant: w.Tenant, Kind: "placement", Class: "decision", Name: pl.Name,
							Revision: pl.Revision + 1, BelongsTo: sp(w.ID), Fields: pl.Fields, Writer: "scheduler"})
					}
					e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler",
						Cause: fmt.Sprintf("instance of retired %s observed %s at generation %d", w.Name, ob.State, inf.PlacementGeneration), Rows: rows}
					if _, err := st.S.Propose(context.Background(), e); err != nil {
						return err
					}
					log.Printf("scheduler: %s torn down, instance %s retired", w.Name, in.ID)
				}
			}
			if in != nil && inf.Desired == "running" {
				inf.Desired = "stopped"
				e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler", Cause: fmt.Sprintf("workload %s retired in %s", w.Name, w.Changeset),
					Rows: []store.Row{{Op: "update", ID: in.ID, Tenant: w.Tenant, Kind: "instance", Class: "decision", Name: in.Name,
						Revision: in.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(inf), Writer: "scheduler"}}}
				if _, err := st.S.Propose(context.Background(), e); err != nil {
					return err
				}
				log.Printf("scheduler: %s retired, instance %s desired stopped", w.Name, in.ID)
			}
			continue
		}
		if pl != nil && pf.Revision >= w.Revision {
			continue
		}
		if pl != nil && in != nil {
			// Round 2: a new revision that runs the same thing (a migration that only
			// reshaped the declaration) moves the decisions to it without a new generation.
			var prev string
			st.S.DB.QueryRow(`SELECT fields FROM history WHERE id=? AND revision=?`, w.ID, pf.Revision).Scan(&prev)
			if prev != "" && SpecHash([]byte(prev)) == SpecHash(w.Fields) {
				pf.Facts.Reason = fmt.Sprintf("revision %d runs the same as %d (%s); same generation, no restart", w.Revision, pf.Revision, w.Changeset)
				pf.Revision, inf.Revision = w.Revision, w.Revision
				e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler",
					Cause: fmt.Sprintf("%s rev %d has the same runtime spec", w.Name, w.Revision),
					Rows: []store.Row{
						{Op: "update", ID: pl.ID, Tenant: w.Tenant, Kind: "placement", Class: "decision", Name: pl.Name,
							Revision: pl.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(pf), Writer: "scheduler"},
						{Op: "update", ID: in.ID, Tenant: w.Tenant, Kind: "instance", Class: "decision", Name: in.Name,
							Revision: in.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(inf), Writer: "scheduler"}}}
				if _, err := st.S.Propose(context.Background(), e); err != nil {
					return err
				}
				log.Printf("scheduler: %s rev %d same spec, kept generation %d", w.Name, w.Revision, pf.Generation)
				continue
			}
		}
		n := st.AnyNode()
		if n == nil {
			continue
		}
		instID := store.NewID()
		if in != nil {
			instID = in.ID
		}
		gen := pf.Generation + 1
		reason := "only registered node"
		if pl != nil {
			reason = fmt.Sprintf("workload revision %d replaces %d", w.Revision, pf.Revision)
		}
		npf := PlacementFields{WorkloadID: w.ID, Revision: w.Revision, InstanceID: instID, NodeID: n.ID, Generation: gen,
			Facts: PlacementFacts{NodeName: n.Name, SessionID: n.Session, RegisteredAt: n.RegisteredAt.Format(time.RFC3339), Reason: reason}}
		ninf := InstanceFields{WorkloadID: w.ID, Revision: w.Revision, PlacementGeneration: gen, NodeID: n.ID, Desired: "running"}
		var rows []store.Row
		if pl == nil {
			rows = append(rows, store.Row{Op: "insert", ID: store.NewID(), Tenant: w.Tenant, Kind: "placement", Class: "decision",
				Name: w.Name, Revision: 1, BelongsTo: sp(w.ID), Fields: mustJSON(npf), Writer: "scheduler"})
		} else {
			rows = append(rows, store.Row{Op: "update", ID: pl.ID, Tenant: w.Tenant, Kind: "placement", Class: "decision",
				Name: w.Name, Revision: pl.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(npf), Writer: "scheduler"})
		}
		if in == nil {
			rows = append(rows, store.Row{Op: "insert", ID: instID, Tenant: w.Tenant, Kind: "instance", Class: "decision",
				Name: w.Name, Revision: 1, BelongsTo: sp(w.ID), Fields: mustJSON(ninf), Writer: "scheduler"})
		} else {
			rows = append(rows, store.Row{Op: "update", ID: instID, Tenant: w.Tenant, Kind: "instance", Class: "decision",
				Name: w.Name, Revision: in.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(ninf), Writer: "scheduler"})
		}
		e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler",
			Cause: fmt.Sprintf("place %s rev %d (%s)", w.Name, w.Revision, w.Changeset), Rows: rows}
		idx, err := st.S.Propose(context.Background(), e)
		if err != nil {
			return err
		}
		log.Printf("scheduler: placed %s rev %d instance %s gen %d on %s (log %d)", w.Name, w.Revision, instID, gen, n.Name, idx)
	}
	return nil
}

// OpenOutcomes writes a progressing outcome for each target of a changeset.
// Called by apply, after the changeset is applied, under Admission.
func (st *State) OpenOutcomes(tenant, csID string, rows []store.Row) error {
	out := st.OutcomeRows(csID, rows)
	if len(out) == 0 {
		return nil
	}
	_, err := st.S.Propose(context.Background(), store.Entry{Type: "decision", Tenant: tenant, Actor: "outcome",
		Cause: "open outcome for " + csID, ChangesetID: "", Rows: out})
	st.kick()
	return err
}

// WakeScheduler wakes the scheduler.
func (st *State) WakeScheduler() { st.kick() }

// OutcomeRows are the opening outcomes for a changeset's targets. Round 2: they go
// in the changeset's own log entry, so no committed changeset is without an outcome.
func (st *State) OutcomeRows(csID string, rows []store.Row) []store.Row {
	var out []store.Row
	for _, r := range rows {
		f := OutcomeFields{ChangesetID: csID, TargetID: r.ID, TargetName: r.Name, TargetRevision: r.Revision, Op: r.Op, State: "progressing"}
		if r.Kind == "kind" {
			f.State, f.Detail = "converged", "a kind has nothing to run; it took effect at commit"
			f.DecidedAt = time.Now().UTC().Format(time.RFC3339Nano)
		}
		if strings.HasPrefix(r.Actor, "migration:") {
			// A migration that only reshapes the declaration changes nothing that runs.
			var prev string
			st.S.DB.QueryRow(`SELECT fields FROM history WHERE id=? AND revision=?`, r.ID, r.Revision-1).Scan(&prev)
			if prev != "" && SpecHash([]byte(prev)) == SpecHash(r.Fields) {
				f.State = "converged"
				f.Detail = fmt.Sprintf("shape-only rewrite by %s; runs the same as revision %d, nothing restarts", r.Actor, r.Revision-1)
				f.DecidedAt = time.Now().UTC().Format(time.RFC3339Nano)
			}
		}
		out = append(out, store.Row{Op: "insert", ID: store.NewID(), Tenant: r.Tenant, Kind: "outcome", Class: "decision",
			Name: csID + "/" + r.Name, Revision: 1, BelongsTo: sp(r.ID), Fields: mustJSON(f), Writer: "outcome",
			Actor: "outcome", Cause: "open outcome for " + csID})
	}
	return out
}

// RunOutcomes decides progressing outcomes from observations.
func (st *State) RunOutcomes() {
	t := time.NewTicker(500 * time.Millisecond)
	for range t.C {
		if err := st.decideOutcomes(); err != nil {
			log.Printf("outcome: %v", err)
		}
	}
}

func parseT(s string) time.Time {
	t, _ := time.Parse(time.RFC3339Nano, s)
	return t
}

func (st *State) decideOutcomes() error {
	Admission.Lock()
	defer Admission.Unlock()
	outs, err := st.S.Query(`kind='outcome' AND retired=0 AND json_extract(fields,'$.state')='progressing'`)
	if err != nil {
		return err
	}
	for _, o := range outs {
		var of OutcomeFields
		json.Unmarshal(o.Fields, &of)
		w, _ := st.S.One(`id=?`, of.TargetID)
		if w == nil {
			continue
		}
		var rows []store.Row
		now := time.Now().UTC()
		var by string
		if w.Revision > of.TargetRevision {
			// A migration rewrites the shape, not the intent: it does not supersede.
			st.S.DB.QueryRow(`SELECT changeset FROM history WHERE id=? AND revision>? AND actor NOT LIKE 'migration:%' ORDER BY revision LIMIT 1`,
				w.ID, of.TargetRevision).Scan(&by)
		}
		if by != "" {
			of.State, of.SupersededBy = "superseded", by
		} else if of.Op == "retire" {
			in, _ := st.S.One(`kind='instance' AND belongs_to=?`, w.ID)
			if in == nil {
				of.State, of.Detail = "converged", "nothing was placed"
			} else if in.Retired {
				var inf InstanceFields
				json.Unmarshal(in.Fields, &inf)
				ob := st.Obs(in.ID, inf.PlacementGeneration)
				of.State, of.Evidence = "converged", ob
				of.Detail = "instance torn down"
				if ob != nil {
					of.Detail = fmt.Sprintf("instance %s on %s at generation %d, instance retired", ob.State, ob.NodeName, inf.PlacementGeneration)
				}
			} else {
				continue
			}
		} else {
			pl, _ := st.S.One(`kind='placement' AND belongs_to=?`, w.ID)
			if pl == nil {
				continue
			}
			var pf PlacementFields
			json.Unmarshal(pl.Fields, &pf)
			if pf.Revision < of.TargetRevision {
				continue
			}
			ob := st.Obs(pf.InstanceID, pf.Generation)
			if ob == nil {
				continue
			}
			if ok, _ := st.Counts(ob, pf.Generation); !ok {
				continue
			}
			var wf WorkloadFields
			json.Unmarshal(w.Fields, &wf)
			job := wf.Lifecycle == "job"
			started := parseT(ob.StartedAt)
			runFor := func() float64 {
				end := parseT(ob.FinishedAt)
				if end.IsZero() {
					end = ob.ReceivedAt
				}
				if started.IsZero() {
					return 0
				}
				return end.Sub(started).Seconds()
			}
			var diag *DiagnosisFields
			switch ob.State {
			case "running":
				if !job && now.Sub(ob.FirstRunning) >= 3*time.Second {
					of.State, of.Detail = "converged", fmt.Sprintf("running %.1f s at generation %d", now.Sub(ob.FirstRunning).Seconds(), pf.Generation)
				}
			case "exited":
				rs := runFor()
				if job && ob.ExitCode != nil && *ob.ExitCode == 0 {
					of.State, of.Detail = "converged", fmt.Sprintf("job exited 0 after %.1f s at generation %d", rs, pf.Generation)
				} else {
					code := "R0104"
					if job {
						code = "R0103"
					} else if rs < 10 {
						code = "R0102"
					}
					of.State = "failed"
					diag = &DiagnosisFields{Code: code, Title: Titles[code], StartedAt: ob.StartedAt, EndedAt: ob.FinishedAt,
						Facts: DiagnosisFacts{ExitCode: ob.ExitCode, RunSeconds: rs, LastOutput: ob.LastOutput, NodeName: ob.NodeName}}
				}
			case "failed":
				of.State = "failed"
				diag = &DiagnosisFields{Code: "R0101", Title: Titles["R0101"], StartedAt: now.Format(time.RFC3339),
					Facts: DiagnosisFacts{NodeName: ob.NodeName, Error: ob.Error, Image: wf.Image, LastOutput: ob.LastOutput}}
			}
			if of.State == "progressing" {
				continue
			}
			of.Evidence = ob
			if diag != nil {
				diag.TargetID, diag.InstanceID, diag.Generation = w.ID, pf.InstanceID, pf.Generation
				did := store.NewID()
				of.DiagnosisID = did
				rows = append(rows, store.Row{Op: "insert", ID: did, Tenant: w.Tenant, Kind: "diagnosis", Class: "decision",
					Name: fmt.Sprintf("%s/%s/g%d", diag.Code, w.Name, pf.Generation), Revision: 1, BelongsTo: sp(w.ID),
					Fields: mustJSON(diag), Writer: "outcome"})
			}
		}
		of.DecidedAt = now.Format(time.RFC3339Nano)
		rows = append(rows, store.Row{Op: "update", ID: o.ID, Tenant: o.Tenant, Kind: "outcome", Class: "decision", Name: o.Name,
			Revision: o.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(of), Writer: "outcome"})
		if _, err := st.S.Propose(context.Background(), store.Entry{Type: "decision", Tenant: o.Tenant, Actor: "outcome",
			Cause: fmt.Sprintf("%s %s: %s", of.ChangesetID, of.TargetName, of.State), Rows: rows}); err != nil {
			return err
		}
		log.Printf("outcome: %s %s %s %s", of.ChangesetID, of.TargetName, of.State, strings.TrimSpace(of.Detail))
	}
	return nil
}

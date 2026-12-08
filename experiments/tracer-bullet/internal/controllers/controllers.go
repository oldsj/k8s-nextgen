package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net"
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
	// Round 3. Address is assigned by the control plane from the node's subnet and
	// kept across generations on that node. Failures counts the generations in a row
	// that ended in a failure before this one; a restart is a new generation.
	Address       string `json:"address,omitempty"`
	Failures      int    `json:"failures,omitempty"`
	RestartReason string `json:"restart_reason,omitempty"`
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
	FinishedAt string   `json:"finished_at,omitempty"`
	// Round 3.
	Attempt     int      `json:"attempt,omitempty"` // failures in a row, this one included, when it opened
	Ports       []int    `json:"ports,omitempty"`
	WaitedS     float64  `json:"waited_s,omitempty"`
	ReadyWithin int      `json:"ready_within_s,omitempty"`
	Reason      string   `json:"reason,omitempty"`
	Listening   []int    `json:"listening,omitempty"`
	Processes   []string `json:"processes,omitempty"`
	Address     string   `json:"address,omitempty"`
	Address6    string   `json:"address6,omitempty"`
	IPv4Only    []int    `json:"ipv4_only,omitempty"`
	LimitBytes  int64    `json:"limit_bytes,omitempty"`
	PeakBytes   int64    `json:"peak_bytes,omitempty"`
	Killed      string   `json:"killed,omitempty"`
	OOMKills    int      `json:"oom_kills,omitempty"`
	// R0107: the reference followed.
	CauseWorkload    string `json:"cause_workload,omitempty"`
	CauseWorkloadID  string `json:"cause_workload_id,omitempty"`
	CauseDiagnosisID string `json:"cause_diagnosis_id,omitempty"`
	CauseCode        string `json:"cause_code,omitempty"`
	CauseState       string `json:"cause_state,omitempty"`
}

type DiagnosisFields struct {
	Code       string `json:"code"`
	Title      string `json:"title"`
	TargetID   string `json:"target_id"`
	InstanceID string `json:"instance_id"`
	Generation int    `json:"generation"`
	// Round 3: the workload revision it is about; started and ended on the control
	// plane's clock; ended_at is when the diagnosis cleared (round 1 used it for the
	// process's exit, which is now facts.finished_at).
	WorkloadRevision int            `json:"workload_revision"`
	StartedAt        string         `json:"started_at"`
	EndedAt          string         `json:"ended_at,omitempty"`
	EndReason        string         `json:"end_reason,omitempty"`
	Facts            DiagnosisFacts `json:"facts"`
}

type WorkloadFields struct {
	Image     string   `json:"image"`
	Command   []string `json:"command"`
	Port      int      `json:"port"`
	Ports     []int    `json:"ports"` // round 2: workload kind revision 3 renames port to ports
	Calls     []string `json:"calls"`
	Isolation string   `json:"isolation"`
	Lifecycle string   `json:"lifecycle"`
	// Round 3.
	MemoryMiB    int      `json:"memory_mib"`
	ReadyWithinS int      `json:"ready_within_s"`
	Env          []string `json:"env"`
}

func (w WorkloadFields) ReadyWithin() time.Duration {
	if w.ReadyWithinS <= 0 {
		return 10 * time.Second
	}
	return time.Duration(w.ReadyWithinS) * time.Second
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
	b, _ := json.Marshal([]any{w.Image, w.Command, w.EffectivePorts(), w.Lifecycle, w.Isolation, w.MemoryMiB, w.Env})
	return string(b)
}

var Titles = map[string]string{
	"R0101": "the image cannot be pulled",
	"R0102": "the main process exits on start",
	"R0103": "the job exits with an error",
	"R0104": "the main process exits",
	"R0105": "a declared port does not accept connections",
	"R0106": "the instance ran out of memory",
	"R0107": "a workload it calls is not ready",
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
	t := time.NewTicker(500 * time.Millisecond)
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
	// Round 3: callees first, so a caller's assignment can name its callee's address.
	wls = st.calleesFirst(wls)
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
			if err := st.restartOrReset(&w, pl, pf, in, inf); err != nil {
				return err
			}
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
		if pl == nil && st.unresolved(w.ID) != "" {
			continue // ADR 0008: an unresolved reference makes its dependent wait
		}
		n := st.AnyNode()
		if n == nil {
			continue
		}
		reason := "only registered node"
		if pl != nil {
			reason = fmt.Sprintf("workload revision %d replaces %d", w.Revision, pf.Revision)
		}
		if err := st.place(&w, pl, pf, in, inf, n, reason, 0, ""); err != nil {
			return err
		}
	}
	return nil
}

// place writes a new placement generation for w on node n, in one log entry.
func (st *State) place(w *store.Object, pl *store.Object, pf PlacementFields, in *store.Object, inf InstanceFields, n *Node, reason string, failures int, restartReason string) error {
	instID := store.NewID()
	if in != nil {
		instID = in.ID
	}
	gen := pf.Generation + 1
	addr := ""
	if in != nil && inf.NodeID == n.ID {
		addr = inf.Address
	}
	if addr == "" {
		addr = st.allocAddress(n)
	}
	npf := PlacementFields{WorkloadID: w.ID, Revision: w.Revision, InstanceID: instID, NodeID: n.ID, Generation: gen,
		Facts: PlacementFacts{NodeName: n.Name, SessionID: n.Session, RegisteredAt: n.RegisteredAt.Format(time.RFC3339), Reason: reason}}
	ninf := InstanceFields{WorkloadID: w.ID, Revision: w.Revision, PlacementGeneration: gen, NodeID: n.ID, Desired: "running",
		Address: addr, Failures: failures, RestartReason: restartReason}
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
	cause := fmt.Sprintf("place %s rev %d (%s)", w.Name, w.Revision, w.Changeset)
	if restartReason != "" {
		cause = fmt.Sprintf("restart %s: %s", w.Name, restartReason)
	}
	e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler", Cause: cause, Rows: rows}
	idx, err := st.S.Propose(context.Background(), e)
	if err != nil {
		return err
	}
	log.Printf("scheduler: placed %s rev %d instance %s gen %d on %s addr %s (log %d) %s", w.Name, w.Revision, instID, gen, n.Name, addr, idx, restartReason)
	return nil
}

// Backoff is the wait before restart number k (k failures in a row): base, 2x, 4x, ...
// capped at 5 minutes. With the default 5 s base, the 4th failure waits 40 s.
func (st *State) Backoff(k int) time.Duration {
	d := st.BackoffBase
	for i := 1; i < k && d < 5*time.Minute; i++ {
		d *= 2
	}
	return min(d, 5*time.Minute)
}

// NextRetry says when the scheduler will restart the current execution, if it will.
func (st *State) NextRetry(wf WorkloadFields, inf InstanceFields, ob *Observation) (time.Time, bool) {
	if st.NoRestart || wf.Lifecycle == "job" || ob == nil || (ob.State != "exited" && ob.State != "failed") || ob.TerminalAt.IsZero() {
		return time.Time{}, false
	}
	return ob.TerminalAt.Add(st.Backoff(inf.Failures + 1)), true
}

// restartOrReset: an instance whose current execution ended (a service) gets a new
// generation after its backoff; one that is ready again has its failure count reset.
// Both are scheduler decisions on the instance it writes (ADR 0004).
func (st *State) restartOrReset(w *store.Object, pl *store.Object, pf PlacementFields, in *store.Object, inf InstanceFields) error {
	if in == nil {
		return nil
	}
	var wf WorkloadFields
	json.Unmarshal(w.Fields, &wf)
	ob := st.Obs(in.ID, inf.PlacementGeneration)
	if ob == nil {
		return nil
	}
	if ok, _ := st.Counts(ob, inf.PlacementGeneration, inf.NodeID); !ok {
		return nil
	}
	if inf.Failures > 0 && st.isReady(ob) {
		inf.Failures, inf.RestartReason = 0, ""
		e := store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "scheduler",
			Cause: fmt.Sprintf("%s ready at generation %d; failures in a row reset", w.Name, inf.PlacementGeneration),
			Rows: []store.Row{{Op: "update", ID: in.ID, Tenant: w.Tenant, Kind: "instance", Class: "decision", Name: in.Name,
				Revision: in.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(inf), Writer: "scheduler"}}}
		_, err := st.S.Propose(context.Background(), e)
		return err
	}
	due, ok := st.NextRetry(wf, inf, ob)
	if !ok || time.Now().Before(due) {
		return nil
	}
	n := st.NodeByID(inf.NodeID)
	if n == nil {
		n = st.AnyNode()
	}
	if n == nil {
		return nil
	}
	k := inf.Failures + 1
	what := "image pull failed"
	if ob.State == "exited" {
		what = fmt.Sprintf("exit code %s", codeStr(ob.ExitCode))
		if ob.OOM != nil && ob.OOM.Killed {
			what += " (out of memory)"
		}
	}
	rr := fmt.Sprintf("generation %d ended (%s), %d in a row; waited %s", inf.PlacementGeneration, what, k, st.Backoff(k))
	return st.place(w, pl, pf, in, inf, n, "restart on the same node", k, rr)
}

func codeStr(c *int) string {
	if c == nil {
		return "?"
	}
	return fmt.Sprint(*c)
}

// allocAddress picks the lowest free host address in the node's subnet, skipping
// .0, .1 (gateway) and every address held by a live instance on that node.
func (st *State) allocAddress(n *Node) string {
	cidr := n.NodeCIDR()
	if cidr == "" {
		return ""
	}
	_, ipn, err := net.ParseCIDR(cidr)
	if err != nil || ipn.IP.To4() == nil {
		return ""
	}
	used := map[string]bool{}
	ins, _ := st.S.Query(`kind='instance' AND retired=0 AND json_extract(fields,'$.node_id')=?`, n.ID)
	for _, in := range ins {
		var f InstanceFields
		json.Unmarshal(in.Fields, &f)
		used[f.Address] = true
	}
	base := ipn.IP.To4()
	ones, bits := ipn.Mask.Size()
	size := 1 << (bits - ones)
	for i := 2; i < size-1; i++ {
		ip := net.IPv4(base[0], base[1], base[2], base[3]+byte(i)).String()
		if i > 255 {
			break
		}
		if !used[ip] {
			return ip
		}
	}
	return ""
}

// calleesFirst orders workloads so that a workload comes after those it calls.
func (st *State) calleesFirst(wls []store.Object) []store.Object {
	byID := map[string]int{}
	for i, w := range wls {
		byID[w.ID] = i
	}
	deps := map[string][]string{}
	rows, err := st.S.DB.Query(`SELECT from_id, target_id FROM refs WHERE target_id IS NOT NULL`)
	if err == nil {
		for rows.Next() {
			var f, t string
			rows.Scan(&f, &t)
			deps[f] = append(deps[f], t)
		}
		rows.Close()
	}
	var out []store.Object
	seen := map[string]bool{}
	var visit func(id string)
	visit = func(id string) {
		if seen[id] {
			return
		}
		seen[id] = true
		for _, d := range deps[id] {
			if _, ok := byID[d]; ok {
				visit(d)
			}
		}
		out = append(out, wls[byID[id]])
	}
	for _, w := range wls {
		visit(w.ID)
	}
	return out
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
		Admission.Lock()
		err := st.health()
		Admission.Unlock()
		if err != nil {
			log.Printf("health: %v", err)
		}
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
			// Round 3: converged when the current execution is ready (or a job is
			// done) on fresh, matching evidence; failed when a diagnosis is open for
			// this revision or a later one. The diagnosis itself is the health pass's.
			e := st.ExecOf(w)
			if e.Pl == nil || e.PF.Revision < of.TargetRevision {
				continue
			}
			s := st.StatusOf(e)
			if s.State == "ready" || s.State == "done" {
				of.State, of.Detail, of.Evidence = "converged", s.Detail, e.Ob
			} else if d := st.OpenDiagnosis(w.ID); d != nil {
				var df DiagnosisFields
				json.Unmarshal(d.Fields, &df)
				if df.WorkloadRevision < of.TargetRevision {
					continue
				}
				of.State, of.DiagnosisID, of.Evidence, of.Detail = "failed", d.ID, e.Ob, df.Code+": "+df.Title
			} else {
				continue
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

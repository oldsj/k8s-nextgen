package controllers

// Round 3: readiness, diagnoses that open and clear, and the cause followed along
// references. One status function decides what a workload's current execution is
// doing; the health pass turns failures into diagnoses (recorded when they start and
// when they clear, ADR 0028), and the outcome controller reads both.

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"strings"
	"time"

	"tracerbullet/internal/store"
)

// OOMQuiet: an instance with a kill for memory newer than this is not ready.
const OOMQuiet = 30 * time.Second

// MinUp: the least time a process must have run for a ready verdict to count.
const MinUp = time.Second

// Exec is a workload's current execution: its decisions and the evidence that counts.
type Exec struct {
	W      *store.Object
	WF     WorkloadFields
	Pl     *store.Object
	PF     PlacementFields
	In     *store.Object
	IF     InstanceFields
	Ob     *Observation
	Counts bool
	Why    string
}

// Status of the current execution. State is one of: pending, ready, done (a job
// that exited 0), failed (the execution ended), notready (running, past its
// ready_within_s, not ready).
type Status struct {
	State  string         `json:"state"`
	Detail string         `json:"detail"`
	Code   string         `json:"code,omitempty"`
	Facts  DiagnosisFacts `json:"facts"`
}

func (st *State) ExecOf(w *store.Object) *Exec {
	e := &Exec{W: w}
	json.Unmarshal(w.Fields, &e.WF)
	e.Pl, _ = st.S.One(`kind='placement' AND belongs_to=? AND retired=0`, w.ID)
	e.In, _ = st.S.One(`kind='instance' AND belongs_to=? AND retired=0`, w.ID)
	if e.Pl != nil {
		json.Unmarshal(e.Pl.Fields, &e.PF)
	}
	if e.In != nil {
		json.Unmarshal(e.In.Fields, &e.IF)
		e.Ob = st.Obs(e.In.ID, e.IF.PlacementGeneration)
		if e.Ob != nil {
			e.Counts, e.Why = st.Counts(e.Ob, e.IF.PlacementGeneration, e.IF.NodeID)
		}
	}
	return e
}

// isReady: the latest report says the readiness check passes, from a probe made in
// this execution, and the report is fresh. A node that does not probe (round 1 and 2
// agents) falls back to "running, and a report received 3 s or more after the first
// running one" (verifier break 9: one old report is not enough).
func (st *State) isReady(ob *Observation) bool {
	if ob == nil || ob.State != "running" || time.Since(ob.ReceivedAt) > FreshFor {
		return false
	}
	if ob.Ready != nil {
		if !*ob.Ready {
			return false
		}
		// The verdict must come from a probe made at least MinUp after the process
		// started (node clock on both sides), so a process that is "running" for an
		// instant before it exits is never ready. Without probe times, the server's
		// clock: a report received MinUp after the first running one.
		if ob.Readiness != nil && ob.Readiness.LastProbeAt != "" && ob.StartedAt != "" {
			return parseT(ob.Readiness.LastProbeAt).Sub(parseT(ob.StartedAt)) >= MinUp
		}
		return !ob.FirstRunning.IsZero() && ob.ReceivedAt.Sub(ob.FirstRunning) >= MinUp
	}
	return !ob.FirstRunning.IsZero() && ob.ReceivedAt.Sub(ob.FirstRunning) >= 3*time.Second
}

func (st *State) StatusOf(e *Exec) Status {
	return st.statusOf(e, map[string]bool{})
}

func (st *State) statusOf(e *Exec, visiting map[string]bool) Status {
	visiting[e.W.ID] = true
	if e.W.Retired {
		return Status{State: "pending", Detail: "retired"}
	}
	if e.Pl == nil || e.PF.Revision < e.W.Revision {
		if un := st.unresolved(e.W.ID); un != "" {
			return Status{State: "pending", Detail: "waiting: it calls " + un + ", which does not exist (an unresolved reference)"}
		}
		if st.AnyNode() == nil {
			return Status{State: "pending", Detail: "waiting for a node to register"}
		}
		return Status{State: "pending", Detail: "waiting for the scheduler"}
	}
	ob := e.Ob
	if ob == nil {
		return Status{State: "pending", Detail: fmt.Sprintf("placed on %s, generation %d", e.PF.Facts.NodeName, e.PF.Generation)}
	}
	if !e.Counts {
		return Status{State: "pending", Detail: "no current report: " + e.Why}
	}
	f := DiagnosisFacts{NodeName: ob.NodeName, LastOutput: ob.LastOutput, Address: firstNonEmpty(ob.Address, e.IF.Address), Address6: ob.Address6,
		Attempt: e.IF.Failures + 1, FinishedAt: ob.FinishedAt, ExitCode: ob.ExitCode, Processes: ob.Processes}
	if ob.Memory != nil {
		f.LimitBytes, f.PeakBytes = ob.Memory.LimitBytes, ob.Memory.PeakBytes
	}
	if ob.OOM != nil && ob.OOM.Killed {
		f.Killed, f.OOMKills = ob.OOM.Process, ob.OOM.Count
		if f.Killed == "" {
			f.Killed = "" // the node did not say which process
		}
	}
	if f.LimitBytes == 0 && e.WF.MemoryMiB > 0 {
		f.LimitBytes = int64(e.WF.MemoryMiB) << 20
	}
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
	job := e.WF.Lifecycle == "job"
	switch ob.State {
	case "running":
		if job {
			return Status{State: "pending", Detail: "job running"}
		}
		if ob.OOM != nil && ob.OOM.Killed && !ob.OOMSeenAt.IsZero() && time.Since(ob.OOMSeenAt) < OOMQuiet {
			// A process inside the sandbox was killed for memory and the main process
			// survived (B: the host OOM killer can pick a child). Not ready while recent.
			f.RunSeconds, f.Attempt = runFor(), 0
			return Status{State: "notready", Code: "R0106", Detail: "a process was killed for memory; the main process still runs", Facts: f}
		}
		if st.isReady(ob) {
			d := fmt.Sprintf("ready at generation %d", e.PF.Generation)
			if ports := e.WF.EffectivePorts(); len(ports) > 0 && ob.Ready != nil {
				d += fmt.Sprintf(": the main process runs and port %s accepts connections", joinInts(ports))
			} else if ob.Ready != nil {
				d += ": the main process runs (no declared ports)"
			} else {
				d += fmt.Sprintf(": running %.1f s (the node does not probe readiness)", ob.ReceivedAt.Sub(ob.FirstRunning).Seconds())
			}
			return Status{State: "ready", Detail: d}
		}
		waited := time.Since(ob.FirstRunning)
		reason := "not ready yet"
		if ob.Readiness != nil && ob.Readiness.Reason != "" {
			reason = ob.Readiness.Reason
		}
		if ob.Ready == nil || waited < e.WF.ReadyWithin() || time.Since(ob.ReceivedAt) > FreshFor {
			return Status{State: "pending", Detail: fmt.Sprintf("running, not ready: %s (%.0f s of %d s)", reason, waited.Seconds(), int(e.WF.ReadyWithin().Seconds()))}
		}
		f.Ports, f.WaitedS, f.ReadyWithin, f.Reason, f.RunSeconds = e.WF.EffectivePorts(), waited.Seconds(), int(e.WF.ReadyWithin().Seconds()), reason, runFor()
		if ob.Readiness != nil {
			f.Listening = ob.Readiness.Listening
			for _, p := range ob.Readiness.Ports {
				if !p.Accepting && p.IPv4 != nil && *p.IPv4 {
					f.IPv4Only = append(f.IPv4Only, p.Port)
				}
			}
		}
		f.Attempt = 0
		if ob.OOM != nil && ob.OOM.Killed {
			return Status{State: "notready", Code: "R0106", Detail: "not ready, and a process was killed for memory", Facts: f}
		}
		if dep, dst, ddiag := st.notReadyCallee(e.W, visiting); dep != nil {
			f.CauseWorkload, f.CauseWorkloadID, f.CauseState = dep.Name, dep.ID, dst.State
			if ddiag != nil {
				var df DiagnosisFields
				json.Unmarshal(ddiag.Fields, &df)
				f.CauseDiagnosisID, f.CauseCode = ddiag.ID, df.Code
			}
			return Status{State: "notready", Code: "R0107", Detail: "not ready; " + dep.Name + ", which it calls, is not ready", Facts: f}
		}
		return Status{State: "notready", Code: "R0105", Detail: "not ready: " + reason, Facts: f}
	case "exited":
		rs := runFor()
		f.RunSeconds = rs
		if job && ob.ExitCode != nil && *ob.ExitCode == 0 {
			return Status{State: "done", Detail: fmt.Sprintf("job exited 0 after %.1f s at generation %d", rs, e.PF.Generation)}
		}
		code := "R0104"
		switch {
		case ob.OOM != nil && ob.OOM.Killed:
			code = "R0106"
		case job:
			code = "R0103"
		case rs < 10:
			code = "R0102"
		}
		return Status{State: "failed", Code: code, Detail: Titles[code], Facts: f}
	case "failed":
		f.Error, f.Image = ob.Error, e.WF.Image
		return Status{State: "failed", Code: "R0101", Detail: Titles["R0101"], Facts: f}
	case "stopped":
		return Status{State: "pending", Detail: "stopped"}
	}
	return Status{State: "pending", Detail: "node reports " + ob.State}
}

// notReadyCallee returns the first workload w calls (a resolved reference) that is
// not ready, its status and its open diagnosis.
func (st *State) notReadyCallee(w *store.Object, visiting map[string]bool) (*store.Object, Status, *store.Object) {
	rows, err := st.S.DB.Query(`SELECT target_id FROM refs WHERE from_id=? AND target_id IS NOT NULL ORDER BY path`, w.ID)
	if err != nil {
		return nil, Status{}, nil
	}
	var ids []string
	for rows.Next() {
		var t string
		rows.Scan(&t)
		ids = append(ids, t)
	}
	rows.Close()
	for _, id := range ids {
		if visiting[id] {
			continue // a cycle of calls: do not follow it again
		}
		t, _ := st.S.One(`id=?`, id)
		if t == nil || t.Retired {
			continue
		}
		s := st.statusOf(st.ExecOf(t), visiting)
		if s.State != "ready" {
			return t, s, st.OpenDiagnosis(t.ID)
		}
	}
	return nil, Status{}, nil
}

func (st *State) unresolved(wid string) string {
	var name string
	st.S.DB.QueryRow(`SELECT target_name FROM refs WHERE from_id=? AND target_id IS NULL ORDER BY path LIMIT 1`, wid).Scan(&name)
	return name
}

// OpenDiagnosis is the workload's diagnosis that has not ended, or nil.
func (st *State) OpenDiagnosis(wid string) *store.Object {
	d, _ := st.S.One(`kind='diagnosis' AND belongs_to=? AND retired=0 AND coalesce(json_extract(fields,'$.ended_at'),'')=''`, wid)
	return d
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func joinInts(xs []int) string {
	var s []string
	for _, x := range xs {
		s = append(s, fmt.Sprint(x))
	}
	return strings.Join(s, ", ")
}

// health opens and ends diagnoses. At most one diagnosis per workload is open. It
// opens when the current execution fails or is not ready past its time; it ends
// when an execution of the workload is ready, when a different failure replaces it
// (a new code, or the same code for a newer revision), or when the workload retires.
// A restart with the same failure does not open a new one: the count of failures in
// a row lives on the instance decision, which the scheduler writes anyway.
func (st *State) health() error {
	wls, err := st.S.Query(`kind='workload' AND class='declared'`)
	if err != nil {
		return err
	}
	now := time.Now().UTC()
	for i := range wls {
		w := &wls[i]
		open := st.OpenDiagnosis(w.ID)
		var of DiagnosisFields
		if open != nil {
			json.Unmarshal(open.Fields, &of)
		}
		var rows []store.Row
		end := func(reason string) {
			of.EndedAt, of.EndReason = now.Format(time.RFC3339Nano), reason
			rows = append(rows, store.Row{Op: "update", ID: open.ID, Tenant: w.Tenant, Kind: "diagnosis", Class: "decision",
				Name: open.Name, Revision: open.Revision + 1, BelongsTo: sp(w.ID), Fields: mustJSON(of), Writer: "health"})
		}
		cause := ""
		if w.Retired {
			if open == nil {
				continue
			}
			end("the workload was retired")
			cause = fmt.Sprintf("%s retired: %s ends", w.Name, of.Code)
		} else {
			e := st.ExecOf(w)
			s := st.StatusOf(e)
			switch s.State {
			case "ready", "done":
				if open == nil {
					continue
				}
				end(fmt.Sprintf("cleared: %s at generation %d (revision %d)", s.State, e.PF.Generation, e.PF.Revision))
				cause = fmt.Sprintf("%s %s: %s ends", w.Name, s.State, of.Code)
			case "failed", "notready":
				if open != nil && of.Code == s.Code && of.WorkloadRevision == e.PF.Revision {
					continue
				}
				if open != nil && of.Code == "R0107" && s.Code == "R0105" && st.causeClearedWithin(of, e.WF.ReadyWithin()) {
					// The callee just became ready; give the caller its ready_within_s
					// to notice before calling it a port problem (seen on the real
					// node: web retries api every 2 s, and R0107 flapped to R0105).
					continue
				}
				if open != nil {
					end(fmt.Sprintf("replaced by %s at generation %d (revision %d)", s.Code, e.PF.Generation, e.PF.Revision))
				}
				d := DiagnosisFields{Code: s.Code, Title: Titles[s.Code], TargetID: w.ID, InstanceID: e.In.ID, Generation: e.PF.Generation,
					WorkloadRevision: e.PF.Revision, StartedAt: now.Format(time.RFC3339Nano), Facts: s.Facts}
				rows = append(rows, store.Row{Op: "insert", ID: store.NewID(), Tenant: w.Tenant, Kind: "diagnosis", Class: "decision",
					Name: fmt.Sprintf("%s/%s/g%d", s.Code, w.Name, e.PF.Generation), Revision: 1, BelongsTo: sp(w.ID),
					Fields: mustJSON(d), Writer: "health"})
				cause = fmt.Sprintf("%s: %s opens at generation %d", w.Name, s.Code, e.PF.Generation)
			default:
				continue
			}
		}
		if _, err := st.S.Propose(context.Background(), store.Entry{Type: "decision", Tenant: w.Tenant, Actor: "health",
			Cause: cause, Rows: rows}); err != nil {
			return err
		}
		log.Printf("health: %s", cause)
	}
	return nil
}

// DiagView is a diagnosis as the view and explain show it: the stored decision,
// what has happened since (failures in a row, next retry), and the cause followed
// along references to the deepest one known.
type DiagView struct {
	ID string `json:"id"`
	DiagnosisFields
	Workload    string    `json:"workload"`
	Open        bool      `json:"open"`
	TimesInARow int       `json:"times_in_a_row,omitempty"`
	NextRetryS  *float64  `json:"next_retry_s,omitempty"`
	CurrentGen  int       `json:"current_generation,omitempty"`
	Cause       *DiagView `json:"cause,omitempty"`
	CauseNote   string    `json:"cause_note,omitempty"`
}

func (st *State) ViewDiagnosis(d *store.Object) *DiagView {
	return st.viewDiagnosis(d, map[string]bool{})
}

func (st *State) viewDiagnosis(d *store.Object, seen map[string]bool) *DiagView {
	if d == nil || seen[d.ID] {
		return nil
	}
	seen[d.ID] = true
	v := &DiagView{ID: d.ID}
	json.Unmarshal(d.Fields, &v.DiagnosisFields)
	v.Open = v.EndedAt == ""
	w, _ := st.S.One(`id=?`, v.TargetID)
	if w == nil {
		return v
	}
	v.Workload = w.Name
	if v.Open && !w.Retired {
		e := st.ExecOf(w)
		v.CurrentGen = e.PF.Generation
		v.TimesInARow = v.Facts.Attempt
		if e.In != nil && (v.Code == "R0101" || v.Code == "R0102" || v.Code == "R0104" || v.Code == "R0106") {
			// Failures in a row so far: the instance's count, plus the current
			// execution if it has also ended.
			n := e.IF.Failures
			if e.Ob != nil && e.Counts && (e.Ob.State == "exited" || e.Ob.State == "failed") {
				n++
			}
			if n > v.TimesInARow {
				v.TimesInARow = n
			}
			if t, ok := st.NextRetry(e.WF, e.IF, e.Ob); ok && e.Counts {
				s := time.Until(t).Seconds()
				if s < 0 {
					s = 0
				}
				v.NextRetryS = &s
			} else if e.Ob != nil && !(e.Ob.State == "exited" || e.Ob.State == "failed") {
				z := -1.0 // restarted: the new generation is starting
				v.NextRetryS = &z
			}
		}
	}
	if v.Code == "R0107" && v.Open {
		// Follow the reference now, not as it was when this opened: the callee's
		// current open diagnosis is the cause today.
		if t, _ := st.S.One(`id=?`, v.Facts.CauseWorkloadID); t != nil {
			if cd := st.OpenDiagnosis(t.ID); cd != nil {
				v.Cause = st.viewDiagnosis(cd, seen)
			} else {
				s := st.StatusOf(st.ExecOf(t))
				v.CauseNote = fmt.Sprintf("%s has no diagnosis open; it is %s: %s", t.Name, s.State, s.Detail)
			}
		}
	}
	return v
}

// Deepest follows Cause to its end.
func (v *DiagView) Deepest() *DiagView {
	for v != nil && v.Cause != nil {
		v = v.Cause
	}
	return v
}

// causeClearedWithin: the R0107's cause diagnosis is still open (the callee is
// ready but the health pass has not reached it yet) or ended less than d ago.
func (st *State) causeClearedWithin(of DiagnosisFields, d time.Duration) bool {
	cd, _ := st.S.One(`id=?`, of.Facts.CauseDiagnosisID)
	if cd == nil {
		return false
	}
	var cf DiagnosisFields
	json.Unmarshal(cd.Fields, &cf)
	return cf.EndedAt == "" || time.Since(parseT(cf.EndedAt)) < d
}

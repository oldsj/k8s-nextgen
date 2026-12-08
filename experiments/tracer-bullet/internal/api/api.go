// Package api serves the client API and the node API on one listener.
package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
	"time"

	"tracerbullet/internal/controllers"
	"tracerbullet/internal/model"
	"tracerbullet/internal/query"
	"tracerbullet/internal/store"
)

type Server struct {
	S  *store.Store
	St *controllers.State
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(v)
}

func errJSON(w http.ResponseWriter, code int, err error) {
	writeJSON(w, code, map[string]string{"error": err.Error()})
}

func who(r *http.Request) (actor, tenant string) {
	actor, tenant = r.Header.Get("X-Actor"), r.Header.Get("X-Tenant")
	if actor == "" {
		actor = "owner"
	}
	if tenant == "" {
		tenant = "root/demo"
	}
	return
}

func (a *Server) Handler() http.Handler {
	m := http.NewServeMux()
	m.HandleFunc("POST /v1/plan", a.plan)
	m.HandleFunc("POST /v1/apply", a.apply)
	m.HandleFunc("GET /v1/changesets/{id}/outcome", a.outcome)
	m.HandleFunc("GET /v1/view/workload/{name}", a.view)
	m.HandleFunc("GET /v1/explain/workload/{name}", a.explain)
	m.HandleFunc("POST /v1/query", a.query)
	m.HandleFunc("POST /v1/rollback", a.rollback)
	m.HandleFunc("POST /v1/node/register", a.register)
	m.HandleFunc("GET /v1/node/assignments", a.assignments)
	m.HandleFunc("POST /v1/node/reports", a.reports)
	return m
}

func (a *Server) plan(w http.ResponseWriter, r *http.Request) {
	actor, tenant := who(r)
	var cs model.Changeset
	if err := json.NewDecoder(r.Body).Decode(&cs); err != nil {
		errJSON(w, 400, err)
		return
	}
	p, err := model.Evaluate(a.S, tenant, actor, cs)
	if err != nil {
		errJSON(w, 500, err)
		return
	}
	p.Warnings = append(p.Warnings, a.depWarnings(tenant, cs)...)
	writeJSON(w, 200, p)
}

type applyReq struct {
	RequestID string          `json:"request_id"`
	Changeset model.Changeset `json:"changeset"`
}

type Revision struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Op       string `json:"op"`
	Revision int    `json:"revision"`
}

type ApplyResult struct {
	ChangesetID string     `json:"changeset_id"`
	LogIndex    uint64     `json:"log_index"`
	Revisions   []Revision `json:"revisions"`
	Replayed    bool       `json:"replayed"`
	Actor       string     `json:"actor"`
	Tenant      string     `json:"tenant"`
}

func (a *Server) apply(w http.ResponseWriter, r *http.Request) {
	actor, tenant := who(r)
	var req applyReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		errJSON(w, 400, err)
		return
	}
	if req.RequestID == "" {
		errJSON(w, 400, fmt.Errorf("request_id is required"))
		return
	}
	hash := req.Changeset.Hash()
	controllers.Admission.Lock()
	defer controllers.Admission.Unlock()
	// Replay: request IDs are scoped to the actor.
	var prevHash, prevResult string
	var prevIdx uint64
	err := a.S.DB.QueryRow(`SELECT content_hash, result, log_index FROM changesets WHERE actor=? AND request_id=?`, actor, req.RequestID).Scan(&prevHash, &prevResult, &prevIdx)
	if err == nil {
		if prevHash != hash {
			writeJSON(w, 409, map[string]string{"error": "request ID " + req.RequestID + " was used for a different changeset"})
			return
		}
		var res ApplyResult
		json.Unmarshal([]byte(prevResult), &res)
		res.Replayed = true
		res.LogIndex = prevIdx // the result is written before the log assigns an index
		writeJSON(w, 200, res)
		return
	} else if err != sql.ErrNoRows {
		errJSON(w, 500, err)
		return
	}
	p, err := model.Evaluate(a.S, tenant, actor, req.Changeset)
	if err != nil {
		errJSON(w, 500, err)
		return
	}
	if len(p.Rejections) > 0 {
		writeJSON(w, 422, map[string]any{"rejections": p.Rejections})
		return
	}
	var n int
	a.S.DB.QueryRow(`SELECT count(*) FROM changesets`).Scan(&n)
	csID := fmt.Sprintf("cs_%d", n+1)
	res := ApplyResult{ChangesetID: csID, Actor: actor, Tenant: tenant, Revisions: []Revision{}}
	for _, row := range p.Rows {
		res.Revisions = append(res.Revisions, Revision{row.ID, row.Name, row.Op, row.Revision})
	}
	// The log index is only known after commit; the stored result carries it via a
	// second field filled at read time from changesets.log_index.
	resJSON, _ := json.Marshal(res)
	rows := append(append([]store.Row{}, p.Rows...), a.St.OutcomeRows(csID, p.Rows)...)
	e := store.Entry{Type: "changeset", Tenant: tenant, Actor: actor, RequestID: req.RequestID, ContentHash: hash,
		ChangesetID: csID, Cause: "apply", Rows: rows, Refs: p.RefRows, ClearRefs: p.ClearRefs, Result: resJSON}
	// Not the request's context: a client that hangs up must not abandon a proposal.
	idx, err := a.S.Propose(context.Background(), e)
	if err != nil {
		errJSON(w, 500, err)
		return
	}
	res.LogIndex = idx
	a.St.WakeScheduler()
	writeJSON(w, 200, res)
}

type TargetOutcome struct {
	TargetID  string                       `json:"target_id"`
	Name      string                       `json:"name"`
	Revision  int                          `json:"revision"`
	Op        string                       `json:"op"`
	State     string                       `json:"state"`
	Detail    string                       `json:"detail,omitempty"`
	Superseded string                      `json:"superseded_by,omitempty"`
	Evidence  *controllers.Observation     `json:"evidence,omitempty"`
	Diagnosis *controllers.DiagView        `json:"diagnosis,omitempty"`
	Progress  string                       `json:"progress"`
}

func (a *Server) outcomeOnce(csID string) ([]TargetOutcome, bool, error) {
	outs, err := a.S.Query(`kind='outcome' AND json_extract(fields,'$.changeset_id')=?`, csID)
	if err != nil {
		return nil, false, err
	}
	done := true
	res := []TargetOutcome{}
	for _, o := range outs {
		var of controllers.OutcomeFields
		json.Unmarshal(o.Fields, &of)
		t := TargetOutcome{TargetID: of.TargetID, Name: of.TargetName, Revision: of.TargetRevision, Op: of.Op, State: of.State,
			Detail: of.Detail, Superseded: of.SupersededBy, Evidence: of.Evidence}
		if of.DiagnosisID != "" {
			if d, _ := a.S.One(`id=?`, of.DiagnosisID); d != nil {
				t.Diagnosis = a.St.ViewDiagnosis(d)
			}
		}
		if of.State == "progressing" {
			done = false
			t.Progress = a.progress(of)
		}
		res = append(res, t)
	}
	return res, done && len(outs) > 0, nil
}

// progress describes where a progressing target is, for the CLI.
func (a *Server) progress(of controllers.OutcomeFields) string {
	w, _ := a.S.One(`id=?`, of.TargetID)
	if w == nil {
		return ""
	}
	return a.St.StatusOf(a.St.ExecOf(w)).Detail
}

func (a *Server) outcome(w http.ResponseWriter, r *http.Request) {
	csID := r.PathValue("id")
	wait, _ := strconv.ParseFloat(r.URL.Query().Get("wait_s"), 64)
	deadline := time.Now().Add(time.Duration(wait * float64(time.Second)))
	for {
		res, done, err := a.outcomeOnce(csID)
		if err != nil {
			errJSON(w, 500, err)
			return
		}
		if done || time.Now().After(deadline) {
			writeJSON(w, 200, map[string]any{"changeset_id": csID, "targets": res, "done": done})
			return
		}
		select {
		case <-r.Context().Done():
			return
		case <-time.After(200 * time.Millisecond):
		}
	}
}

type ObsView struct {
	controllers.Observation
	AgeS   float64 `json:"age_s"`
	Counts bool    `json:"counts"`
	Why    string  `json:"why_not,omitempty"`
}

func (a *Server) view(w http.ResponseWriter, r *http.Request) {
	_, tenant := who(r)
	name := r.PathValue("name")
	wl, err := a.S.Declared(tenant, "workload", name)
	if err == nil && wl == nil {
		// The most recent identity under this name, even if retired.
		objs, _ := a.S.Query(`tenant=? AND kind='workload' AND name=? AND class='declared'`, tenant, name)
		if len(objs) > 0 {
			wl = &objs[len(objs)-1]
		}
	}
	if wl == nil {
		errJSON(w, 404, fmt.Errorf("no workload %q in %s", name, tenant))
		return
	}
	writeJSON(w, 200, a.buildView(wl))
}

func (a *Server) buildView(wl *store.Object) map[string]any {
	decisions := map[string]any{}
	pl, _ := a.S.One(`kind='placement' AND belongs_to=?`, wl.ID)
	in, _ := a.S.One(`kind='instance' AND belongs_to=?`, wl.ID)
	outs, _ := a.S.Query(`kind='outcome' AND belongs_to=?`, wl.ID)
	diags, _ := a.S.Query(`kind='diagnosis' AND belongs_to=?`, wl.ID)
	decisions["placement"], decisions["instance"], decisions["outcomes"], decisions["diagnoses"] = pl, in, outs, diags
	obsv := []ObsView{}
	var output []string
	if in != nil {
		var inf controllers.InstanceFields
		json.Unmarshal(in.Fields, &inf)
		for _, o := range a.St.ObsFor(in.ID) {
			ok, why := a.St.Counts(&o, inf.PlacementGeneration, inf.NodeID)
			obsv = append(obsv, ObsView{Observation: o, AgeS: time.Since(o.ReceivedAt).Seconds(), Counts: ok, Why: why})
			if o.Generation == inf.PlacementGeneration {
				output = o.LastOutput
			}
		}
	}
	// Round 3: the status now, the open diagnosis with its cause followed along
	// references, and the diagnoses that ended.
	var open *controllers.DiagView
	var ended []*controllers.DiagView
	for i := range diags {
		dv := a.St.ViewDiagnosis(&diags[i])
		if dv.Open {
			open = dv
		} else {
			ended = append(ended, dv)
		}
	}
	status := a.St.StatusOf(a.St.ExecOf(wl))
	var cur *controllers.Observation
	if in != nil {
		var inf controllers.InstanceFields
		json.Unmarshal(in.Fields, &inf)
		cur = a.St.Obs(in.ID, inf.PlacementGeneration)
	}
	return map[string]any{"declaration": wl, "decisions": decisions, "observations": obsv, "output": output,
		"status": status, "diagnosis": open, "ended_diagnoses": ended, "current": cur}
}

func (a *Server) explain(w http.ResponseWriter, r *http.Request) {
	_, tenant := who(r)
	name := r.PathValue("name")
	objs, _ := a.S.Query(`tenant=? AND kind='workload' AND name=? AND class='declared'`, tenant, name)
	if len(objs) == 0 {
		errJSON(w, 404, fmt.Errorf("no workload %q", name))
		return
	}
	type step struct {
		Step     string `json:"step"`
		ObjectID string `json:"object_id"`
		Revision int    `json:"revision"`
		Writer   string `json:"writer"`
		Actor    string `json:"actor"`
		Cause    string `json:"cause"`
		LogIndex int64  `json:"log_index"`
		Summary  string `json:"summary"`
	}
	var chain []step
	var diag any
	for _, wl := range objs {
		rows, err := a.S.DB.Query(`SELECT h.kind, h.id, h.revision, h.writer, h.actor, h.cause, h.log_index, h.op, h.fields FROM history h
			WHERE h.id=? OR h.id IN (SELECT id FROM objects WHERE belongs_to=?) ORDER BY h.log_index, h.kind`, wl.ID, wl.ID)
		if err != nil {
			errJSON(w, 500, err)
			return
		}
		for rows.Next() {
			var s step
			var kind, op, fields string
			rows.Scan(&kind, &s.ObjectID, &s.Revision, &s.Writer, &s.Actor, &s.Cause, &s.LogIndex, &op, &fields)
			s.Step = kind + " " + op
			s.Summary = summarize(kind, fields)
			chain = append(chain, s)
			if kind == "diagnosis" {
				var df controllers.DiagnosisFields
				json.Unmarshal([]byte(fields), &df)
				diag = df
			}
		}
		rows.Close()
	}
	var dv *controllers.DiagView
	if d := a.St.OpenDiagnosis(objs[len(objs)-1].ID); d != nil {
		dv = a.St.ViewDiagnosis(d)
	}
	writeJSON(w, 200, map[string]any{"chain": chain, "diagnosis": diag, "open": dv})
}

func summarize(kind, fields string) string {
	switch kind {
	case "workload":
		var f controllers.WorkloadFields
		json.Unmarshal([]byte(fields), &f)
		return "image " + f.Image
	case "placement":
		var f controllers.PlacementFields
		json.Unmarshal([]byte(fields), &f)
		return fmt.Sprintf("gen %d rev %d on %s (%s, session %.8s)", f.Generation, f.Revision, f.Facts.NodeName, f.Facts.Reason, f.Facts.SessionID)
	case "instance":
		var f controllers.InstanceFields
		json.Unmarshal([]byte(fields), &f)
		s := fmt.Sprintf("gen %d desired %s", f.PlacementGeneration, f.Desired)
		if f.Address != "" {
			s += " address " + f.Address
		}
		if f.RestartReason != "" {
			s += "; restart: " + f.RestartReason
		} else if f.Failures == 0 {
			s += ""
		}
		return s
	case "outcome":
		var f controllers.OutcomeFields
		json.Unmarshal([]byte(fields), &f)
		s := f.ChangesetID + " " + f.State
		if f.SupersededBy != "" {
			s += " by " + f.SupersededBy
		}
		if f.Evidence != nil {
			s += fmt.Sprintf(" (evidence: %s gen %d session %.8s seq %d)", f.Evidence.State, f.Evidence.Generation, f.Evidence.SessionID, f.Evidence.Seq)
		}
		return s
	case "diagnosis":
		var f controllers.DiagnosisFields
		json.Unmarshal([]byte(fields), &f)
		if f.EndedAt != "" {
			return f.Code + " ended: " + f.EndReason
		}
		s := fmt.Sprintf("%s opens: %s (generation %d, revision %d)", f.Code, f.Title, f.Generation, f.WorkloadRevision)
		if f.Facts.CauseWorkload != "" {
			s += fmt.Sprintf("; calls %s, which is not ready (%s)", f.Facts.CauseWorkload, firstNonEmpty(f.Facts.CauseCode, f.Facts.CauseState))
		}
		return s
	}
	return ""
}

// ---- node API ----

type registerReq struct {
	NodeName     string `json:"node_name"`
	SessionID    string `json:"session_id"`
	AgentVersion string `json:"agent_version"`
	Runtime      any    `json:"runtime"`
}

func (a *Server) register(w http.ResponseWriter, r *http.Request) {
	var req registerReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.NodeName == "" || req.SessionID == "" {
		errJSON(w, 400, fmt.Errorf("node_name and session_id are required"))
		return
	}
	n := a.St.Register(req.NodeName, req.SessionID, req.Runtime)
	if n == nil {
		writeJSON(w, 409, map[string]string{"error": "stale_session"})
		return
	}
	log.Printf("node: %s registered, session %s", n.Name, n.Session)
	writeJSON(w, 200, map[string]any{"node_id": n.ID, "session_id": n.Session, "poll_wait_ms": 20000, "heartbeat_ms": 5000})
}

type assignment struct {
	InstanceID string         `json:"instance_id"`
	Generation int            `json:"placement_generation"`
	Workload   map[string]any `json:"workload"`
	Image      string         `json:"image"`
	Command    []string       `json:"command"`
	Port       int            `json:"port,omitempty"`
	Lifecycle  string         `json:"lifecycle,omitempty"`
	Desired    string         `json:"desired"`
	// Round 3 (PROTOCOL.md section 4.2).
	Ports       []int             `json:"ports"`
	Readiness   map[string]any    `json:"readiness"`
	MemoryBytes int64             `json:"memory_bytes,omitempty"`
	Address     string            `json:"address,omitempty"`
	Peers       []peer            `json:"peers"`
	Env         map[string]string `json:"env,omitempty"`
}

type peer struct {
	Name     string `json:"name"`
	Address  string `json:"address,omitempty"`
	Address6 string `json:"address6,omitempty"`
	Ports    []int  `json:"ports,omitempty"`
}

// peersOf: one entry per workload this one calls, with its current instance's
// address (a decision) and IPv6 address (as last reported by its node).
func (a *Server) peersOf(tenant string, calls []string) []peer {
	out := []peer{}
	for _, name := range calls {
		p := peer{Name: name}
		if t, _ := a.S.Declared(tenant, "workload", name); t != nil {
			var tf controllers.WorkloadFields
			json.Unmarshal(t.Fields, &tf)
			p.Ports = tf.EffectivePorts()
			if in, _ := a.S.One(`kind='instance' AND belongs_to=? AND retired=0`, t.ID); in != nil {
				var inf controllers.InstanceFields
				json.Unmarshal(in.Fields, &inf)
				p.Address = inf.Address
				for _, o := range a.St.ObsFor(in.ID) {
					if o.Address6 != "" {
						p.Address6 = o.Address6
					}
				}
			}
		}
		out = append(out, p)
	}
	return out
}

func (a *Server) assignmentSet(nodeID string) []assignment {
	out := []assignment{}
	ins, _ := a.S.Query(`kind='instance' AND retired=0 AND json_extract(fields,'$.node_id')=?`, nodeID)
	for _, in := range ins {
		var inf controllers.InstanceFields
		json.Unmarshal(in.Fields, &inf)
		// The revision the placement was computed from, from history.
		var wfields, wname, wtenant string
		err := a.S.DB.QueryRow(`SELECT fields, name, tenant FROM history WHERE id=? AND revision=?`, inf.WorkloadID, inf.Revision).Scan(&wfields, &wname, &wtenant)
		if err != nil {
			continue
		}
		var wf controllers.WorkloadFields
		json.Unmarshal([]byte(wfields), &wf)
		ports := wf.EffectivePorts()
		rd := map[string]any{"type": "none"}
		if len(ports) > 0 && wf.Lifecycle != "job" {
			rd = map[string]any{"type": "tcp", "ports": ports, "period_ms": 1000, "timeout_ms": 500}
		}
		env := map[string]string{}
		for _, kv := range wf.Env {
			k, v, _ := strings.Cut(kv, "=")
			env[k] = v
		}
		if ports == nil {
			ports = []int{}
		}
		out = append(out, assignment{InstanceID: in.ID, Generation: inf.PlacementGeneration,
			Workload: map[string]any{"id": inf.WorkloadID, "tenant": wtenant, "name": wname, "revision": inf.Revision},
			Image:    wf.Image, Command: wf.Command, Port: firstPort(ports), Lifecycle: wf.Lifecycle, Desired: inf.Desired,
			Ports: ports, Readiness: rd, MemoryBytes: int64(wf.MemoryMiB) << 20, Address: inf.Address,
			Peers: a.peersOf(wtenant, wf.Calls), Env: env})
	}
	return out
}

func (a *Server) assignments(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	nodeID, session := q.Get("node_id"), q.Get("session_id")
	since, _ := strconv.ParseUint(q.Get("since"), 10, 64)
	waitMs, _ := strconv.Atoi(q.Get("wait_ms"))
	n := a.St.NodeByID(nodeID)
	if n == nil {
		writeJSON(w, 404, map[string]string{"error": "unknown_node"})
		return
	}
	if n.Session != session {
		writeJSON(w, 409, map[string]string{"error": "stale_session"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Duration(waitMs)*time.Millisecond)
	defer cancel()
	for {
		// Version: the applied index of the last log entry that wrote an instance on this node.
		ver := a.version(nodeID)
		if ver > since || ctx.Err() != nil {
			writeJSON(w, 200, map[string]any{"version": ver, "instances": a.assignmentSet(nodeID)})
			return
		}
		_, ch := a.S.Applied()
		select {
		case <-ch:
		case <-ctx.Done():
		}
		if nn := a.St.NodeByID(nodeID); nn == nil || nn.Session != session {
			writeJSON(w, 409, map[string]string{"error": "stale_session"})
			return
		}
	}
}

func (a *Server) version(nodeID string) uint64 {
	var v sql.NullInt64
	a.S.DB.QueryRow(`SELECT max(log_index) FROM objects WHERE kind='instance' AND json_extract(fields,'$.node_id')=?`, nodeID).Scan(&v)
	if !v.Valid {
		return 0
	}
	return uint64(v.Int64)
}

type reportReq struct {
	NodeID       string                    `json:"node_id"`
	SessionID    string                    `json:"session_id"`
	Seq          int64                     `json:"seq"`
	SentAt       string                    `json:"sent_at"`
	Observations []controllers.Observation `json:"observations"`
}

func (a *Server) reports(w http.ResponseWriter, r *http.Request) {
	var req reportReq
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		errJSON(w, 400, err)
		return
	}
	if a.St.NodeByID(req.NodeID) == nil {
		writeJSON(w, 404, map[string]string{"error": "unknown_node"})
		return
	}
	stale, oldSession := a.St.Report(req.NodeID, req.SessionID, req.Seq, req.Observations)
	if stale == nil {
		stale = []controllers.StaleRef{}
	}
	var states []string
	for _, o := range req.Observations {
		states = append(states, fmt.Sprintf("%.12s/g%d=%s", o.InstanceID, o.Generation, o.State))
	}
	log.Printf("node: report seq %d session %.8s: %s", req.Seq, req.SessionID, strings.Join(states, " "))
	_ = oldSession
	writeJSON(w, 200, map[string]any{"ack_seq": req.Seq, "stale": stale})
}

func firstNonEmpty(a, b string) string {
	if a != "" {
		return a
	}
	return b
}

func firstPort(p []int) int {
	if len(p) == 0 {
		return 0
	}
	return p[0]
}

// ---- round 2: query and rollback ----

func (a *Server) query(w http.ResponseWriter, r *http.Request) {
	_, tenant := who(r)
	var req query.Request
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		errJSON(w, 400, err)
		return
	}
	res, err := query.Run(r.Context(), a.S, tenant, req, a.currentObs)
	if err != nil {
		writeJSON(w, 400, map[string]any{"error": err.Error(), "result": res})
		return
	}
	writeJSON(w, 200, res)
}

func (a *Server) currentObs() []query.ObsRow {
	var out []query.ObsRow
	ins, _ := a.S.Query(`kind='instance' AND retired=0`)
	for _, in := range ins {
		var inf controllers.InstanceFields
		json.Unmarshal(in.Fields, &inf)
		for _, o := range a.St.ObsFor(in.ID) {
			ok, _ := a.St.Counts(&o, inf.PlacementGeneration, inf.NodeID)
			out = append(out, query.ObsRow{InstanceID: o.InstanceID, Generation: o.Generation, State: o.State, Node: o.NodeName,
				Session: o.SessionID, Seq: o.Seq, AgeS: time.Since(o.ReceivedAt).Seconds(), Counts: ok})
		}
	}
	return out
}

func (a *Server) rollback(w http.ResponseWriter, r *http.Request) {
	actor, tenant := who(r)
	var req struct {
		ToIndex uint64 `json:"to_index"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil || req.ToIndex == 0 {
		errJSON(w, 400, fmt.Errorf("to_index is required"))
		return
	}
	controllers.Admission.Lock() // a consistent read, like a plan
	defer controllers.Admission.Unlock()
	rp, err := model.Rollback(a.S, tenant, actor, req.ToIndex)
	if err != nil {
		errJSON(w, 500, err)
		return
	}
	writeJSON(w, 200, rp)
}

// depWarnings (round 3): a plan warns, as a prediction, when a workload calls one
// that is not ready now or that this changeset creates. It does not block.
func (a *Server) depWarnings(tenant string, cs model.Changeset) []string {
	var out []string
	inCS := map[string]bool{}
	for _, c := range cs.Changes {
		if c.Op == "put" && c.Kind == "workload" {
			inCS[c.Name] = true
		}
	}
	for _, c := range cs.Changes {
		if c.Op != "put" || c.Kind != "workload" {
			continue
		}
		var calls []string
		json.Unmarshal(c.Fields["calls"], &calls)
		for _, callee := range calls {
			if inCS[callee] {
				t, _ := a.S.Declared(tenant, "workload", callee)
				if t == nil {
					out = append(out, fmt.Sprintf("W0201 %s calls %s, which this changeset creates. They start together; %s is not started after %s and waits for it, and until %s is ready, %s's diagnosis names %s's.", c.Name, callee, c.Name, callee, callee, c.Name, callee))
					continue
				}
			}
			t, _ := a.S.Declared(tenant, "workload", callee)
			if t == nil {
				continue // the model's reference check already reports it as unresolved
			}
			s := a.St.StatusOf(a.St.ExecOf(t))
			if s.State == "ready" || s.State == "done" {
				continue
			}
			msg := fmt.Sprintf("W0202 %s calls %s, which is not ready now (%s).", c.Name, callee, s.Detail)
			if d := a.St.OpenDiagnosis(t.ID); d != nil {
				dv := a.St.ViewDiagnosis(d)
				msg = fmt.Sprintf("W0202 %s calls %s, which is not ready now: error[%s] %s since %s", c.Name, callee, dv.Code, dv.Title, shortT(dv.StartedAt))
				if dv.TimesInARow > 1 {
					msg += fmt.Sprintf(", %d times in a row", dv.TimesInARow)
				}
				msg += "."
			}
			msg += fmt.Sprintf(" %s will start and wait; until %s is ready, %s's diagnosis will name %s's.", c.Name, callee, c.Name, callee)
			out = append(out, msg)
		}
	}
	return out
}

func shortT(s string) string {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return s
	}
	return t.Local().Format("15:04:05")
}

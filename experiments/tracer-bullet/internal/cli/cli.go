// Package cli is the command-line client: HTTP calls and printing.
package cli

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"time"
)

type client struct {
	server, actor, tenant string
	file                  string // the changeset file, for source lines in diagnoses
}

func (c *client) do(method, path string, body any, out any) (int, error) {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, c.server+path, rd)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Actor", c.actor)
	req.Header.Set("X-Tenant", c.tenant)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if out != nil {
		if err := json.Unmarshal(b, out); err != nil {
			return resp.StatusCode, fmt.Errorf("%d: %s", resp.StatusCode, string(b))
		}
	}
	return resp.StatusCode, nil
}

func flags(name string, args []string) (*flag.FlagSet, *client, *string, *string, *bool, []string) {
	fs := flag.NewFlagSet(name, flag.ExitOnError)
	c := &client{}
	def := os.Getenv("TB_SERVER")
	if def == "" {
		def = "http://127.0.0.1:7480"
	}
	fs.StringVar(&c.server, "server", def, "control plane URL")
	fs.StringVar(&c.actor, "actor", "owner", "actor")
	fs.StringVar(&c.tenant, "tenant", "root/demo", "tenant")
	file := fs.String("f", "", "changeset file")
	rid := fs.String("request-id", "", "request ID")
	noWait := fs.Bool("no-wait", false, "do not wait for the outcome")
	// Allow flags after positional arguments.
	var pos []string
	for len(args) > 0 {
		fs.Parse(args)
		args = fs.Args()
		if len(args) > 0 {
			pos = append(pos, args[0])
			args = args[1:]
		}
	}
	return fs, c, file, rid, noWait, pos
}

func readChangeset(file string) (map[string]any, error) {
	b, err := os.ReadFile(file)
	if err != nil {
		return nil, err
	}
	var cs map[string]any
	return cs, json.Unmarshal(b, &cs)
}

func show(raw json.RawMessage) string {
	var v any
	json.Unmarshal(raw, &v)
	switch x := v.(type) {
	case string:
		return x
	case []any:
		var parts []string
		for _, p := range x {
			if s, ok := p.(string); ok {
				if strings.ContainsAny(s, " $") {
					s = fmt.Sprintf("%q", s)
				}
				parts = append(parts, s)
			} else {
				parts = append(parts, fmt.Sprint(p))
			}
		}
		if len(parts) == 0 {
			return "[]"
		}
		return strings.Join(parts, " ")
	}
	return string(raw)
}

type rejection struct{ Code, Path, Message string }

func printRejections(rs []rejection) {
	for _, r := range rs {
		fmt.Printf("  error[%s] %s: %s\n", r.Code, r.Path, r.Message)
	}
}

func Plan(args []string) error {
	_, c, file, _, _, _ := flags("plan", args)
	cs, err := readChangeset(*file)
	if err != nil {
		return err
	}
	var p struct {
		ReadIndex uint64 `json:"read_index"`
		Diff      []struct {
			Op, Kind, Name, ID string
			FromRevision       int `json:"from_revision"`
			Fields             map[string]struct{ Old, New json.RawMessage }
		}
		Refs       []struct{ From, Path, To, State string }
		Rejections []rejection
		Warnings   []string
	}
	var raw json.RawMessage
	if _, err := c.do("POST", "/v1/plan", cs, &raw); err != nil {
		return err
	}
	if strings.Contains(string(raw), `"kind_change"`) || strings.Contains(string(raw), `"converted"`) {
		return printPlan(c.tenant, raw) // round 2
	}
	if err := json.Unmarshal(raw, &p); err != nil {
		return err
	}
	fmt.Printf("plan for %s (read at log index %d)\n", c.tenant, p.ReadIndex)
	for _, d := range p.Diff {
		sym := map[string]string{"create": "+", "update": "~", "retire": "-", "unchanged": "="}[d.Op]
		what := "new"
		if d.Op != "create" {
			what = fmt.Sprintf("%s, from rev %d", d.Op, d.FromRevision)
		}
		fmt.Printf("  %s %s %s (%s)\n", sym, d.Kind, d.Name, what)
		keys := make([]string, 0, len(d.Fields))
		for k := range d.Fields {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			f := d.Fields[k]
			if f.Old != nil {
				fmt.Printf("      %-9s %s -> %s\n", k, show(f.Old), show(f.New))
			} else {
				fmt.Printf("      %-9s %s\n", k, show(f.New))
			}
		}
	}
	refs := "none"
	if len(p.Refs) > 0 {
		var rs []string
		for _, r := range p.Refs {
			rs = append(rs, fmt.Sprintf("%s.%s -> %s (%s)", r.From, r.Path, r.To, r.State))
		}
		refs = strings.Join(rs, "; ")
	}
	rej := "none"
	if len(p.Rejections) > 0 {
		rej = fmt.Sprint(len(p.Rejections))
	}
	fmt.Printf("  references: %s   rejections: %s\n", refs, rej)
	printRejections(p.Rejections)
	for _, w := range p.Warnings {
		fmt.Printf("  warning: %s\n", w)
	}
	return nil
}

type applyResult struct {
	ChangesetID string `json:"changeset_id"`
	LogIndex    uint64 `json:"log_index"`
	Replayed    bool   `json:"replayed"`
	Actor       string `json:"actor"`
	Tenant      string `json:"tenant"`
	Revisions   []any  `json:"revisions"`
	Rejections  []rejection
	Error       string `json:"error"`
}

// ErrFailed is returned when an outcome is failed.
var ErrFailed = fmt.Errorf("outcome failed")

func Apply(args []string) error {
	_, c, file, rid, noWait, _ := flags("apply", args)
	cs, err := readChangeset(*file)
	if err != nil {
		return err
	}
	c.file = *file
	return c.apply(cs, *rid, *noWait)
}

func Delete(args []string) error {
	_, c, _, rid, noWait, pos := flags("delete", args)
	if len(pos) != 2 {
		return fmt.Errorf("usage: tb delete workload NAME --request-id ID")
	}
	cs := map[string]any{"changes": []any{map[string]any{"op": "delete", "kind": pos[0], "name": pos[1]}}}
	return c.apply(cs, *rid, *noWait)
}

func (c *client) apply(cs map[string]any, rid string, noWait bool) error {
	if rid == "" {
		rid = fmt.Sprintf("cli-%d", time.Now().UnixNano())
	}
	var res applyResult
	code, err := c.do("POST", "/v1/apply", map[string]any{"request_id": rid, "changeset": cs}, &res)
	if err != nil {
		return err
	}
	switch code {
	case 422:
		fmt.Println("rejected, nothing committed:")
		printRejections(res.Rejections)
		return fmt.Errorf("rejected")
	case 409:
		return fmt.Errorf("conflict: %s", res.Error)
	case 200:
	default:
		return fmt.Errorf("apply: %d %s", code, res.Error)
	}
	if res.Replayed {
		fmt.Printf("committed changeset %s at log index %d (replayed: the original result)\n", res.ChangesetID, res.LogIndex)
		return nil
	}
	fmt.Printf("committed changeset %s at log index %d, actor %s, tenant %s\n", res.ChangesetID, res.LogIndex, res.Actor, res.Tenant)
	if noWait {
		return nil
	}
	if len(res.Revisions) == 0 {
		fmt.Println("  nothing changed, so there is no outcome to wait for")
		return nil
	}
	return c.waitOutcome(res.ChangesetID, 90*time.Second)
}

type observation struct {
	InstanceID  string   `json:"instance_id"`
	Generation  int      `json:"placement_generation"`
	ContainerID string   `json:"container_id"`
	State       string   `json:"state"`
	StartedAt   string   `json:"started_at"`
	ExitCode    *int     `json:"exit_code"`
	Error       string   `json:"error"`
	LastOutput  []string `json:"last_output"`
	NodeName    string   `json:"node_name"`
	SessionID   string   `json:"session_id"`
	Seq         int64    `json:"seq"`
}

type target struct {
	Name       string       `json:"name"`
	Revision   int          `json:"revision"`
	Op         string       `json:"op"`
	State      string       `json:"state"`
	Detail     string       `json:"detail"`
	Superseded string       `json:"superseded_by"`
	Evidence   *observation `json:"evidence"`
	Diagnosis  *diagnosis   `json:"diagnosis"`
	Progress   string       `json:"progress"`
}

func (c *client) waitOutcome(csID string, max time.Duration) error {
	start := time.Now()
	last := map[string]string{}
	for {
		var o struct {
			Targets []target `json:"targets"`
			Done    bool     `json:"done"`
		}
		if _, err := c.do("GET", "/v1/changesets/"+csID+"/outcome?wait_s=0", nil, &o); err != nil {
			return err
		}
		failed := false
		for _, t := range o.Targets {
			line := fmt.Sprintf("  %s rev %d  %-12s %s", t.Name, t.Revision, t.State, t.Progress)
			switch t.State {
			case "converged":
				line = fmt.Sprintf("  %s rev %d  %-12s %s", t.Name, t.Revision, t.State, t.Detail)
				if e := t.Evidence; e != nil {
					line += fmt.Sprintf(" (session %.8s, seq %d)", e.SessionID, e.Seq)
				}
			case "superseded":
				line = fmt.Sprintf("  %s rev %d  %-12s by %s", t.Name, t.Revision, t.State, t.Superseded)
			case "failed":
				line = fmt.Sprintf("  %s rev %d  %-12s %s", t.Name, t.Revision, t.State, codeOf(t.Diagnosis))
				failed = true
			}
			if last[t.Name] != line {
				fmt.Printf("%s   [+%.1fs]\n", line, time.Since(start).Seconds())
				last[t.Name] = line
			}
		}
		if o.Done {
			for _, t := range o.Targets {
				if t.State == "failed" && t.Diagnosis != nil {
					printDiagnosis(csID, t.Name, t.Diagnosis, srcLine(c.file, t.Name))
				}
			}
			if failed {
				return ErrFailed
			}
			return nil
		}
		if time.Since(start) > max {
			fmt.Printf("still progressing after %s; read it later with the outcome call for %s\n", max, csID)
			return fmt.Errorf("timeout")
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func codeOf(d *diagnosis) string {
	if d == nil {
		return ""
	}
	return d.Code
}

func shortT(s string) string {
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return s
	}
	return t.Local().Format("15:04:05")
}

func lastLine(s string) string {
	s = strings.TrimSpace(s)
	if i := strings.LastIndex(s, "\n"); i >= 0 {
		return s[i+1:]
	}
	return s
}

type object struct {
	ID        string          `json:"id"`
	Tenant    string          `json:"tenant"`
	Kind      string          `json:"kind"`
	Name      string          `json:"name"`
	Revision  int             `json:"revision"`
	Fields    json.RawMessage `json:"fields"`
	Writer    string          `json:"writer"`
	Changeset string          `json:"changeset"`
	LogIndex  uint64          `json:"log_index"`
	Retired   bool            `json:"retired"`
}

func View(args []string) error {
	_, c, _, _, _, pos := flags("view", args)
	if len(pos) != 2 || pos[0] != "workload" {
		return fmt.Errorf("usage: tb view workload NAME")
	}
	var v struct {
		Declaration object `json:"declaration"`
		Decisions   struct {
			Placement *object  `json:"placement"`
			Instance  *object  `json:"instance"`
			Outcomes  []object `json:"outcomes"`
			Diagnoses []object `json:"diagnoses"`
		} `json:"decisions"`
		Observations []struct {
			observation
			AgeS   float64 `json:"age_s"`
			Counts bool    `json:"counts"`
			Why    string  `json:"why_not"`
		} `json:"observations"`
		Output []string `json:"output"`
		Error  string   `json:"error"`
		Status struct {
			State  string `json:"state"`
			Detail string `json:"detail"`
		} `json:"status"`
		Diagnosis *diagnosis   `json:"diagnosis"`
		Ended     []*diagnosis `json:"ended_diagnoses"`
		Current   *struct {
			Address  string `json:"address"`
			Address6 string `json:"address6"`
			Memory   *struct {
				LimitBytes int64 `json:"limit_bytes"`
				PeakBytes  int64 `json:"peak_bytes"`
			} `json:"memory"`
			Readiness *struct {
				Reason      string `json:"reason"`
				LastProbeAt string `json:"last_probe_at"`
				Probes      int    `json:"probes"`
			} `json:"readiness"`
		} `json:"current"`
	}
	code, err := c.do("GET", "/v1/view/workload/"+pos[1], nil, &v)
	if err != nil {
		return err
	}
	if code != 200 {
		return fmt.Errorf("%s", v.Error)
	}
	d := v.Declaration
	var wf struct {
		Image     string   `json:"image"`
		Port      int      `json:"port"`
		Ports     []int    `json:"ports"`
		Calls     []string `json:"calls"`
		Lifecycle string   `json:"lifecycle"`
	}
	json.Unmarshal(d.Fields, &wf)
	portS := fmt.Sprintf("port %d", wf.Port)
	if wf.Ports != nil {
		portS = fmt.Sprintf("ports %v", wf.Ports)
	}
	ret := ""
	if d.Retired {
		ret = "  (retired)"
	}
	fmt.Printf("workload %s  %s  tenant %s%s\n", d.Name, d.ID, d.Tenant, ret)
	calls, _ := json.Marshal(wf.Calls)
	fmt.Printf("  declared   rev %d by %s in %s: image %s, %s, calls %s, lifecycle %s\n", d.Revision, d.Writer, d.Changeset, wf.Image, portS, calls, wf.Lifecycle)
	if p := v.Decisions.Placement; p != nil {
		var pf struct {
			Generation int `json:"generation"`
			Revision   int `json:"revision"`
			Facts      struct {
				NodeName  string `json:"node_name"`
				Reason    string `json:"reason"`
				SessionID string `json:"session_id"`
			} `json:"facts"`
		}
		json.Unmarshal(p.Fields, &pf)
		fmt.Printf("  decision   placement gen %d (rev %d) on %s by %s (facts: %s, session %.8s)\n", pf.Generation, pf.Revision, pf.Facts.NodeName, p.Writer, pf.Facts.Reason, pf.Facts.SessionID)
	} else {
		fmt.Printf("  decision   placement: none yet\n")
	}
	if in := v.Decisions.Instance; in != nil {
		var inf struct {
			Desired       string `json:"desired"`
			Address       string `json:"address"`
			Failures      int    `json:"failures"`
			RestartReason string `json:"restart_reason"`
		}
		json.Unmarshal(in.Fields, &inf)
		extra := ""
		if inf.Address != "" {
			extra += ", address " + inf.Address
		}
		if inf.Failures > 0 {
			extra += fmt.Sprintf(", %d failures in a row before this generation (%s)", inf.Failures, inf.RestartReason)
		}
		fmt.Printf("  decision   instance %s desired %s%s\n", in.ID, inf.Desired, extra)
	}
	if len(v.Observations) == 0 {
		fmt.Printf("  observed   not yet known (no report)\n")
	}
	for _, o := range v.Observations {
		counts := "counts toward health"
		if !o.Counts {
			counts = "does not count: " + o.Why
		}
		fmt.Printf("  observed   %s, %.0f s old, %s, session %.8s seq %d, %s\n", o.State, o.AgeS, o.ContainerID, o.SessionID, o.Seq, counts)
	}
	out := v.Output
	if len(out) > 6 {
		fmt.Printf("  output     (%d earlier lines not shown)\n", len(out)-6)
		out = out[len(out)-6:]
	}
	for _, l := range out {
		fmt.Printf("  output     %s\n", l)
	}
	for _, o := range v.Decisions.Outcomes {
		var of struct{ ChangesetID, State, Detail string }
		json.Unmarshal(o.Fields, &of)
		var off struct {
			ChangesetID  string `json:"changeset_id"`
			State        string `json:"state"`
			SupersededBy string `json:"superseded_by"`
		}
		json.Unmarshal(o.Fields, &off)
		extra := ""
		if off.SupersededBy != "" {
			extra = " by " + off.SupersededBy
		}
		fmt.Printf("  outcome    %s %s%s\n", off.ChangesetID, off.State, extra)
	}
	if cur := v.Current; cur != nil {
		line := ""
		if cur.Address6 != "" || cur.Address != "" {
			line += fmt.Sprintf("address %s %s", cur.Address6, cur.Address)
		}
		if cur.Memory != nil && cur.Memory.LimitBytes > 0 {
			line += fmt.Sprintf("  memory limit %s, peak %s", mib(cur.Memory.LimitBytes), mib(cur.Memory.PeakBytes))
		}
		if cur.Readiness != nil && cur.Readiness.Probes > 0 {
			line += fmt.Sprintf("  probes %d, last %s", cur.Readiness.Probes, shortT(cur.Readiness.LastProbeAt))
		}
		if line != "" {
			fmt.Printf("  observed   %s\n", strings.TrimSpace(line))
		}
	}
	fmt.Printf("  now        %s: %s\n", v.Status.State, v.Status.Detail)
	for _, d := range v.Ended {
		fmt.Printf("  diagnosis  error[%s] %s, generation %d (rev %d), opened %s, ended %s: %s\n", d.Code, d.Title, d.Generation, d.WorkloadRevision, shortT(d.StartedAt), shortT(d.EndedAt), d.EndReason)
	}
	if d := v.Diagnosis; d != nil {
		fmt.Printf("  diagnosis  open since %s:\n", shortT(d.StartedAt))
		fmt.Printf("    error[%s]: %s\n", d.Code, d.Title)
		for _, l := range renderDiag(d, "      ") {
			fmt.Println(l)
		}
	}
	return nil
}

func Explain(args []string) error {
	_, c, _, _, _, pos := flags("explain", args)
	if len(pos) != 2 {
		return fmt.Errorf("usage: tb explain workload NAME")
	}
	var e struct {
		Chain []struct {
			Step, Writer, Actor, Cause, Summary string
			ObjectID                            string `json:"object_id"`
			Revision                            int
			LogIndex                            int64 `json:"log_index"`
		}
		Diagnosis *diagnosis
		Open      *diagnosis
		Error     string
	}
	if _, err := c.do("GET", "/v1/explain/workload/"+pos[1], nil, &e); err != nil {
		return err
	}
	if e.Error != "" {
		return fmt.Errorf("%s", e.Error)
	}
	fmt.Printf("explain workload %s\n", pos[1])
	for _, s := range e.Chain {
		by := s.Writer
		if s.Actor != "" && s.Actor != s.Writer {
			by += " (actor " + s.Actor + ")"
		}
		fmt.Printf("  log %-3d %-18s %s rev %d by %s: %s   [cause: %s]\n", s.LogIndex, s.Step, s.ObjectID, s.Revision, by, s.Summary, s.Cause)
	}
	if d := e.Open; d != nil {
		fmt.Printf("  open diagnosis, followed along references:\n")
		for x := d; x != nil; x = x.Cause {
			fmt.Printf("    %s error[%s]: %s (generation %d, since %s)\n", x.Workload, x.Code, x.Title, x.Generation, shortT(x.StartedAt))
		}
		dp := deepest(d)
		fmt.Printf("  deepest known cause: %s error[%s]: %s\n", dp.Workload, dp.Code, dp.Title)
		for _, l := range renderDiag(dp, "    ") {
			fmt.Println(l)
		}
	} else if e.Diagnosis != nil {
		fmt.Printf("  no diagnosis open; the last one: error[%s]: %s\n", e.Diagnosis.Code, e.Diagnosis.Title)
	}
	return nil
}

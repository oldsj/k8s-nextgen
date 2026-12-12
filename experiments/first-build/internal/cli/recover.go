package cli

import (
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/admission"
)

// `nextgen apply --recover [--run NAME]... -f FILE` (plans/lose-the-machine.md, L6): a file of
// saved declarations applied to a fresh store after the machine is lost. Before it plans, the
// tool rewrites the changeset in memory, never the file:
//
//   - every volume put whose backup is on (or left out, its default) gets from_backup: newest,
//     so its node makes it from the newest backup at the target, not empty; a volume that names
//     a backup already keeps it, and a volume with backup off is made empty and says so;
//   - every workload put that --run does not name gets hold: recovering, so it does not start
//     until a person lifts the hold; one --run names keeps what the file says.
//
// Each rewrite is printed, one line each, before the plan. The plan then says which volumes are
// made from a backup and which workloads are held (admission/frombackup.go).

// runNames is --run, given once for each workload that starts.
type runNames []string

func (r *runNames) String() string     { return strings.Join(*r, ",") }
func (r *runNames) Set(s string) error { *r = append(*r, s); return nil }

// recoverRewrite rewrites cs as above and returns the lines that say what it changed.
func recoverRewrite(cs *admission.Changeset, run []string, file string) ([]string, error) {
	var lines []string
	named := map[string]bool{}
	for _, c := range cs.Changes {
		if c.Op == "put" && c.Kind == "workload" {
			named[c.Name] = true
		}
	}
	for _, r := range run {
		if !named[r] {
			return nil, fmt.Errorf("--run %s names no workload that %s puts", r, file)
		}
	}
	str := func(raw json.RawMessage) string {
		var s string
		if json.Unmarshal(raw, &s) != nil {
			return ""
		}
		return s
	}
	for i := range cs.Changes {
		c := &cs.Changes[i]
		if c.Op != "put" {
			continue
		}
		switch c.Kind {
		case "volume":
			switch {
			case str(c.Fields["backup"]) == "off":
				lines = append(lines, fmt.Sprintf("recover: volume %s: backup off, so it is not made from a backup: it is made empty", c.Name))
			case str(c.Fields["from_backup"]) != "":
				lines = append(lines, fmt.Sprintf("recover: volume %s: from_backup %s, as the file says", c.Name, str(c.Fields["from_backup"])))
			default:
				if c.Fields == nil {
					c.Fields = map[string]json.RawMessage{}
				}
				c.Fields["from_backup"] = json.RawMessage(`"newest"`)
				lines = append(lines, fmt.Sprintf("recover: volume %s: from_backup newest", c.Name))
			}
		case "workload":
			switch {
			case slices.Contains(run, c.Name):
				lines = append(lines, fmt.Sprintf("recover: workload %s: starts, as --run names it", c.Name))
			case str(c.Fields["hold"]) == "recovering":
				lines = append(lines, fmt.Sprintf("recover: workload %s: hold recovering, as the file says", c.Name))
			default:
				if c.Fields == nil {
					c.Fields = map[string]json.RawMessage{}
				}
				c.Fields["hold"] = json.RawMessage(`"recovering"`)
				lines = append(lines, fmt.Sprintf("recover: workload %s: hold recovering", c.Name))
			}
		}
	}
	lines = append(lines, fmt.Sprintf("recover: %s is not changed; what is planned and applied is the changeset as rewritten", file))
	return lines, nil
}

// planShown plans cs and prints the plan; ok is false, with the exit code, when it is refused.
func planShown(wf writeFlags, cs admission.Changeset) (int, bool) {
	c, err := wf.conn.client()
	if err != nil {
		return fail(err), false
	}
	plain := cs
	plain.Changes = append([]admission.Change(nil), cs.Changes...)
	for i := range plain.Changes {
		plain.Changes[i].Source = nil
	}
	cx, cancel := ctx()
	defer cancel()
	pl, err := c.Plan(cx, admission.PlanRequest{Tenant: TenantPath(*wf.tenant), Changeset: plain})
	if err != nil {
		return fail(err), false
	}
	PrintPlan(Out, TenantPath(*wf.tenant), pl)
	if len(pl.Rejections) > 0 {
		return ExitRejected, false
	}
	return ExitOK, true
}

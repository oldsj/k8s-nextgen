// Package derive is the one derivation, from a workload to its instances, with each field's
// effect. It is pure: Plan and controller:instances use the same functions.
//
// Slice 3 of stage 2 builds what Plan shows. Slice 6 adds Copies and Runs for the scheduler and
// the outcomes controller.
package derive

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
)

// Desired is one instance a workload wants: its name and lifecycle.
type Desired struct {
	Name      string
	Lifecycle string // "service" | "job"
}

// Instances gives the one desired instance of a workload, named "<workload>/0".
func Instances(workload, lifecycle string) []Desired {
	if lifecycle == "" {
		lifecycle = "service"
	}
	return []Desired{{Name: workload + "/0", Lifecycle: lifecycle}}
}

// NeedsNewGeneration says whether a change with this effect needs a new placement generation.
func NeedsNewGeneration(effect string) bool { return effect == "restart" || effect == "replace" }

// Effect describes a changed field's effect, as Plan prints it.
func Effect(f kinds.Field) string {
	switch f.Effect {
	case "replace":
		return "replace: a new placement generation"
	case "restart":
		return "restart: a restart at a new placement generation"
	case "live":
		if f.Name == "hold" { // the workload's hold: what it stops or starts is its own line, above
			return "live: needs no new generation of its own; see holds or starts above"
		}
		return "live: applies without a restart"
	}
	return f.Effect
}

// Lines are what Plan prints under a new or retiring workload: what it derives, or what its
// retirement stops.
func Lines(op, workload, lifecycle string) []string {
	var out []string
	for _, d := range Instances(workload, lifecycle) {
		switch op {
		case "insert":
			out = append(out, fmt.Sprintf("derives: instance %s (%s), placed when a node has a session", d.Name, d.Lifecycle))
		case "retire":
			out = append(out, fmt.Sprintf("stops: instance %s; the workload is retired once the stop is reported", d.Name))
		}
	}
	return out
}

// Instance is what plan reads of a workload's instance before the change, for HoldLines.
type Instance int

const (
	NoInstance Instance = iota // none was placed yet
	Stoppable                  // placed, held, waiting or in backoff: a lift places a new generation
	DoneStays                  // a job that is done, and the revision after the change needs no new generation
	DoneRuns                   // a job that is done, and the revision after the change needs a new generation
)

// HoldLines are what Plan prints under a workload whose hold changes (release 7,
// plans/recoverable.md, B1), from the hold before and after the change ("" reads as none) and
// the instance before it. A hold stops the instance and places none; its lift places a new
// generation, except for a job that is done, which runs again only when its revision needs a
// new generation. The field's own line says live, since nothing restarts in place.
func HoldLines(op, workload, old, new string, inst Instance) []string {
	if old == "" {
		old = "none"
	}
	if new == "" {
		new = "none"
	}
	name := workload + "/0"
	switch {
	case op == "retire" || old == new && op != "insert":
		return nil
	case op == "insert" && new == "none":
		return nil
	case op == "insert":
		return []string{fmt.Sprintf("held (%s): instance %s is not placed until the hold is lifted", new, name)}
	case new != "none" && (inst == DoneStays || inst == DoneRuns):
		return []string{fmt.Sprintf("holds (%s): instance %s is a job that is done, so nothing is stopped; none is placed until the hold is lifted", new, name)}
	case new != "none" && inst == NoInstance:
		return []string{fmt.Sprintf("holds (%s): instance %s is not placed until the hold is lifted", new, name)}
	case new != "none":
		return []string{fmt.Sprintf("holds (%s): instance %s is stopped with its stop grace, and none is placed until the hold is lifted; its volumes stay where they are", new, name)}
	case inst == DoneStays:
		return []string{fmt.Sprintf("lifted (%s): instance %s is a job that is done, and this revision needs no new generation, so nothing starts", old, name)}
	case inst == DoneRuns:
		return []string{fmt.Sprintf("starts: instance %s, a job that is done, runs once more as a new generation: the hold (%s) is lifted and the revision needs one", name, old)}
	case inst == NoInstance:
		return []string{fmt.Sprintf("starts: instance %s, placed for the first time now that the hold (%s) is lifted", name, old)}
	}
	return []string{fmt.Sprintf("starts: instance %s, placed again as a new generation now that the hold (%s) is lifted", name, old)}
}

// Copies are the workload facts a placement copies: every field whose change needs a new
// generation. Live fields (calls, ready_within, stop_grace) are read from the workload when used.
var Copies = []kinds.ReadField{kinds.WorkloadImage, kinds.WorkloadCommand, kinds.WorkloadPorts, kinds.WorkloadIsolation,
	kinds.WorkloadLifecycle, kinds.WorkloadMemory, kinds.WorkloadEnv, kinds.WorkloadMounts,
	kinds.WorkloadSecrets, kinds.WorkloadSecretVers, kinds.WorkloadUser, kinds.WorkloadFiles}

// Runs says whether a placement runs a workload revision: its copied facts equal the
// revision's, by name. A fact missing on either side reads as absent.
func Runs(placement, revision map[string]kinds.Value) bool {
	for _, f := range Copies {
		a, b := placement[f.Name], revision[f.Name]
		if a.Int == nil && a.Str == nil && a.JSON == nil {
			a = kinds.AbsentValue()
		}
		if b.Int == nil && b.Str == nil && b.JSON == nil {
			b = kinds.AbsentValue()
		}
		if !kinds.Equal(a, b) {
			return false
		}
	}
	return true
}

// MemoryLine is plan's line on a workload's memory (decision 1 of plans/stage4.md): a declared
// size includes the sandbox's own memory, and this release's measured share is shown.
func MemoryLine(bytes int64) string {
	return fmt.Sprintf("memory %s: about %s of it is the sandbox's own (measured for this release)",
		mebi(bytes), mebi(release.SandboxShare))
}

func mebi(b int64) string {
	if b%(1<<30) == 0 {
		return fmt.Sprintf("%dGi", b>>30)
	}
	if b%(1<<20) == 0 {
		return fmt.Sprintf("%dMi", b>>20)
	}
	return fmt.Sprintf("%d bytes", b)
}

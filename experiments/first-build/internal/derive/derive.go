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

// Copies are the workload facts a placement copies: every field whose change needs a new
// generation. Live fields (calls, ready_within, stop_grace) are read from the workload when used.
var Copies = []kinds.ReadField{kinds.WorkloadImage, kinds.WorkloadCommand, kinds.WorkloadPorts, kinds.WorkloadIsolation,
	kinds.WorkloadLifecycle, kinds.WorkloadMemory, kinds.WorkloadEnv, kinds.WorkloadMounts,
	kinds.WorkloadSecrets, kinds.WorkloadSecretVers, kinds.WorkloadUser}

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

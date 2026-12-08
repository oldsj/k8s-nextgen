// Package derive is the one derivation, from a workload to its instances, with each field's
// effect. It is pure: Plan and controller:instances use the same functions.
//
// Slice 3 of stage 2 builds what Plan shows. Slice 6 adds Copies and Runs for the scheduler and
// the outcomes controller.
package derive

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/kinds"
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

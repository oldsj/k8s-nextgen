package kinds

import "fmt"

// Read is one kind and field the release's own code reads, with the code that reads it. Field
// 0 means the kind as a whole: any change to it.
type Read struct {
	Kind      string
	Field     FieldID
	FieldName string
	Reader    string
}

// ReleaseReads lists what this release's code reads (ADR 0001). The leader refuses a changeset
// that changes any of them, naming the reader. The workload's readers are the code stages 2
// and 4 add; stage 1 refuses the change already, so the list does not move when they land.
// init fills it: the named reads below, then every field of every decision kind and of the
// kind that describes kinds.
var ReleaseReads []Read

var namedReads = []Read{
	{"workload", 1, "image", "runtime spec compare"},
	{"workload", 2, "command", "runtime spec compare"},
	{"workload", 3, "port", "the node's address table"},
	{"workload", 4, "calls", "the node's list of peers"},
	{"workload", 5, "isolation", "the runtime class choice"},
	{"workload", 6, "lifecycle", "the instance derivation"},
	{"workload", 7, "memory", "the scheduler's fit check"},
	{"workload", 9, "env", "runtime spec compare"},
	{"tenant", 0, "", "tenant tree resolution"},
}

// decisionReads lists every field of every decision kind, and the kind that describes kinds,
// from the seed itself.
func decisionReads() []Read {
	var out []Read
	for _, kr := range seedDefs() {
		reader := ""
		switch {
		case kr.Name == "kind":
			reader = "the kind that describes kinds"
		case kr.Class == Decision:
			reader = "the " + kr.Name + " controller"
		default:
			continue
		}
		for _, f := range kr.Fields {
			out = append(out, Read{kr.Name, f.ID, f.Name, reader})
		}
	}
	return out
}

// init checks the list against the seed, so a field identity in it cannot drift from the
// seed's.
func init() {
	ReleaseReads = append(append([]Read{}, namedReads...), decisionReads()...)
	defs := map[string]KindRev{}
	for _, kr := range seedDefs() {
		defs[kr.Name] = kr
	}
	for _, r := range ReleaseReads {
		kr, ok := defs[r.Kind]
		if !ok {
			panic(fmt.Sprintf("ReleaseReads names %s, which the seed lacks", r.Kind))
		}
		if r.Field == 0 {
			continue
		}
		if f, ok := kr.Field(r.Field); !ok || f.Name != r.FieldName {
			panic(fmt.Sprintf("ReleaseReads: %s field %d is not %q in the seed", r.Kind, r.Field, r.FieldName))
		}
	}
}

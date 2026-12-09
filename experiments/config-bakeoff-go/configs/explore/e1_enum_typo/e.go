package e

import "cfg/kinds"

// An enum value misspelled as an untyped string constant.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1", Priority: "critcal"})

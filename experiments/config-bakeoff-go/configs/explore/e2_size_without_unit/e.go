package e

import "cfg/kinds"

// A size written as a bare number (bytes), as a string, and below the minimum.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1", Memory: 512})
var C = kinds.NewWorkload("c", kinds.WorkloadFields{Image: "r/c@sha256:1", Memory: 32 * kinds.Mi})

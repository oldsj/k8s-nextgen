package e

import "cfg/kinds"

// Two workloads that call each other, written with handles only.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1", Calls: []*kinds.Workload{B}})
var B = kinds.NewWorkload("b", kinds.WorkloadFields{Image: "r/b@sha256:1", Calls: []*kinds.Workload{A}})

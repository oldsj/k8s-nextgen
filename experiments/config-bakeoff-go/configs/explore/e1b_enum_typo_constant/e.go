package e

import "cfg/kinds"

// An enum value misspelled as a typed constant.
var B = kinds.NewWorkload("b", kinds.WorkloadFields{Image: "r/b@sha256:1", Priority: kinds.PriorityCritcal})

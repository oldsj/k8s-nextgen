package e

import "cfg/kinds"

var S = kinds.NewSecret("db-creds", kinds.SecretFields{})

// A Secret where a Workload is expected.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1", Calls: []*kinds.Workload{S}})

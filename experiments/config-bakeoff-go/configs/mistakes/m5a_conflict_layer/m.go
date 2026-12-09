// MISTAKE: a layer declares api again, with replicas 5, instead of overriding it.
package m

import (
	"cfg/kinds"
	"cfg/plain/base"
)

var API = kinds.NewWorkload("api", kinds.WorkloadFields{
	Image:    "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
	Replicas: 5,
	Calls:    []*kinds.Workload{base.Ledger},
})

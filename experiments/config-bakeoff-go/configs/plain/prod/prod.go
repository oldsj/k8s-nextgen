// Package prod is the production layer: every workload has at least 3 replicas.
// Plain style: one override per workload, nothing else. The base is not edited.
package prod

import (
	"cfg/kinds"
	"cfg/plain/base"
)

// atLeast stands in for the built-in max, which yaegi does not support
// ("constant definition loop", results/probe/probe.txt).
func atLeast(n, floor int) int {
	if n < floor {
		return floor
	}
	return n
}

func init() {
	base.Ledger.Override(kinds.WorkloadFields{Replicas: atLeast(base.Ledger.Current().Replicas, 3)})
	base.API.Override(kinds.WorkloadFields{Replicas: atLeast(base.API.Current().Replicas, 3)})
}

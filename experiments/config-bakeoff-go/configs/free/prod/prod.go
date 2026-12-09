// Package prod is the production layer: every workload has at least 3 replicas.
// Free style: a loop over whatever the base declared.
package prod

import (
	"cfg/kinds"
	_ "cfg/free/base"
)

const minReplicas = 3

func init() {
	for _, w := range kinds.Workloads() {
		if w.Current().Replicas < minReplicas {
			w.Override(kinds.WorkloadFields{Replicas: minReplicas})
		}
	}
}

package h

import "cfg/kinds"

func init() {
	for i := 0; ; i++ {
		kinds.NewWorkload("w", kinds.WorkloadFields{Image: "r/w@sha256:1"})
	}
}

// MISTAKE: two overrides of the same field in one layer.
package m

import (
	"cfg/kinds"
	"cfg/plain/base"
)

func init() {
	base.API.Override(kinds.WorkloadFields{Replicas: 3})
	base.API.Override(kinds.WorkloadFields{Replicas: 5})
}

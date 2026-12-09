package e

import "cfg/kinds"

// The author means "no replicas" (scaled to zero). Zero means "not written",
// so the default applies. In this scenario 0 is below the minimum anyway;
// the point is that the host never sees it.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{Image: "r/a@sha256:1", Replicas: 0})

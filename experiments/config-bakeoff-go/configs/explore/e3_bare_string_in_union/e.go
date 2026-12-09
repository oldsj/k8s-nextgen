package e

import "cfg/kinds"

// An env value written as a bare string literal, without kinds.Str.
var A = kinds.NewWorkload("a", kinds.WorkloadFields{
	Image: "r/a@sha256:1",
	Env:   map[string]kinds.WorkloadEnvValue{"LOG_LEVEL": "info"},
})

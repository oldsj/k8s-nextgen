package e

import "cfg/kinds"

var S = kinds.NewSecret("db-creds", kinds.SecretFields{})

// A whole Secret where a key of a Secret is expected.
var B = kinds.NewWorkload("b", kinds.WorkloadFields{Image: "r/b@sha256:1", Env: map[string]kinds.WorkloadEnvValue{"P": S}})

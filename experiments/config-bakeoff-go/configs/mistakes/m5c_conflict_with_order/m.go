// MISTAKE: replicas 3, then a second default that sets 5 is overlaid after it.
// Plain style: package-level values and calls. No loops, no branches, no functions.
package m

import "cfg/kinds"

// The shared "web service" default. A workload gets these values unless it
// writes its own: web.With(...) overlays the fields that are written.
var web = kinds.WorkloadFields{
	Priority: kinds.PriorityStandard,
	Memory:   768 * kinds.Mi,
}

// A second shared default, for services that need more copies.
var scaled = kinds.WorkloadFields{Replicas: 5}

var DBCreds = kinds.NewSecret("db-creds", kinds.SecretFields{})

var Ledger = kinds.NewWorkload("ledger", web.With(kinds.WorkloadFields{
	Image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
}))

var API = kinds.NewWorkload("api", web.With(kinds.WorkloadFields{
	Image:    "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
	Replicas: 3,
	Memory:   1 * kinds.Gi,
	Env: map[string]kinds.WorkloadEnvValue{
		"DB_PASSWORD": DBCreds.Key("password"),
		"LOG_LEVEL":   kinds.Str("info"),
	},
	Calls: []*kinds.Workload{Ledger},
}).With(scaled))

// MISTAKE: image not pinned by digest.
// Plain style: package-level values and calls. No loops, no branches, no functions.
package m

import "cfg/kinds"

// The shared "web service" default. A workload gets these values unless it
// writes its own: web.With(...) overlays the fields that are written.
var web = kinds.WorkloadFields{
	Priority: kinds.PriorityStandard,
	Memory:   768 * kinds.Mi,
}

var DBCreds = kinds.NewSecret("db-creds", kinds.SecretFields{})

var Ledger = kinds.NewWorkload("ledger", web.With(kinds.WorkloadFields{
	Image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945",
}))

var API = kinds.NewWorkload("api", web.With(kinds.WorkloadFields{
	Image:    "registry.example/api:1.4.2",
	Replicas: 3,
	Memory:   1 * kinds.Gi,
	Env: map[string]kinds.WorkloadEnvValue{
		"DB_PASSWORD": DBCreds.Key("password"),
		"LOG_LEVEL":   kinds.Str("info"),
	},
	Calls: []*kinds.Workload{Ledger},
}))

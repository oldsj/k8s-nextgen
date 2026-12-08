// Base configuration: one secret, two workloads.

// The shared "web service" default. A workload that unifies with it gets
// these values unless it sets its own.
#WebService: {
	...
	priority: *"standard" | _
	memory:   *768Mi | _
}

Secret: "db-creds": {}

Workload: ledger: #WebService & {
	image: "registry.example/ledger@sha256:4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"
}

Workload: api: #WebService & {
	image:    "registry.example/api:1.4.2"
	replicas: 3
	memory:   1Gi
	env: {
		DB_PASSWORD: {ref: {kind: "Secret", name: "db-creds", key: "password"}}
		LOG_LEVEL: "info"
	}
	calls: [{ref: {kind: "Workload", name: "ledger"}}]
}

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
	image:    "registry.example/api@sha256:9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b"
	replicas: 3
	replicas: 5
	memory:   1Gi
	env: {
		DB_PASSWORD: {ref: {kind: "Secret", name: "db-creds", key: "password"}}
		LOG_LEVEL: "info"
	}
	calls: [{ref: {kind: "Workload", name: "ledger"}}]
}

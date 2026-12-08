// Production layer: every workload has at least 3 replicas.
// >=3 is the rule; *3 is the value used when a workload does not say.
Workload: [string]: replicas: *3 | >=3

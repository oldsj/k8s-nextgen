// Package base is the base configuration: one secret, two workloads.
// Free style: the same objects as ../../plain/base, written as a program.
package base

import "cfg/kinds"

const registry = "registry.example"

type serviceSpec struct {
	name     string
	digest   string
	replicas int
	memory   kinds.Size
	secrets  map[string]string // env name -> key of db-creds
	settings map[string]string // env name -> literal value
	calls    []string          // names of services declared earlier in the table
}

var DBCreds = kinds.NewSecret("db-creds", kinds.SecretFields{})

// The table of services. Order matters: a service can only call one above it.
var services = []serviceSpec{
	{name: "ledger", digest: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"},
	{
		name:     "api",
		digest:   "9b2f1d7c61e0a4f3b8c5d2e6f7a8091b2c3d4e5f60718293a4b5c6d7e8f90a1b",
		replicas: 3,
		memory:   1 * kinds.Gi,
		secrets:  map[string]string{"DB_PASSWORD": "password"},
		settings: map[string]string{"LOG_LEVEL": "info"},
		calls:    []string{"ledger"},
	},
}

// Workloads holds every workload this package declared, by name.
var Workloads = map[string]*kinds.Workload{}

// webService is the shared "web service" default, as a function.
func webService(s serviceSpec) *kinds.Workload {
	env := map[string]kinds.WorkloadEnvValue{}
	for variable, key := range s.secrets {
		env[variable] = DBCreds.Key(key)
	}
	for variable, value := range s.settings {
		env[variable] = kinds.Str(value)
	}
	var calls []*kinds.Workload
	for _, callee := range s.calls {
		target, ok := Workloads[callee]
		if !ok {
			panic(s.name + " calls " + callee + ", which is not declared above it")
		}
		calls = append(calls, target)
	}
	memory := s.memory
	if memory == 0 {
		memory = 768 * kinds.Mi
	}
	fields := kinds.WorkloadFields{
		Priority: kinds.PriorityStandard,
		Memory:   memory,
		Image:    registry + "/" + s.name + "@sha256:" + s.digest,
		Replicas: s.replicas,
		Calls:    calls,
	}
	if len(env) > 0 {
		fields.Env = env
	}
	return kinds.NewWorkload(s.name, fields)
}

func init() {
	for _, s := range services {
		Workloads[s.name] = webService(s)
	}
}

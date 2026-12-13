package kinds

import (
	"fmt"
	"strings"
)

// Read is one kind and field the release's own code reads, with the code that reads it. An
// empty FieldName means the kind as a whole: any change to it. Field is the compiled seed's
// identity, for display: a stored kind's identity can differ (decision 4 of plans/stage3.md),
// so a read is matched against a stored kind by FieldName.
type Read struct {
	Kind      string
	Field     FieldID
	FieldName string
	Reader    string
}

// ReleaseReads lists what this release's code reads (ADR 0001). The leader refuses a changeset
// that changes any of them, naming the reader. init fills it: the declared-kind fields below,
// then every field of every decision kind and of the kind that describes kinds.
//
// The list cannot drift from the code. The release reads a declared kind's field only through
// a Field declared here (view.F*), never by a name in a string: the view's by-name helpers
// panic on a declared kind. A decision kind's copied facts must be declared here too, and init
// checks it. So a field the code reads and this list lacks cannot be written.
var ReleaseReads []Read

var namedReads = []Read{
	{"tenant", 0, "", "tenant tree resolution"},
	{"actor", 0, "", "writers' identities, enrolment and display"},
	{"grant", 0, "", "authorization (authz.Grants)"},
	// Enrolment writes node objects with the fields this release knows. A person's added
	// required field would make every later enrolment fail, and a start with it, so the kind
	// is the release's as a whole, as actor and grant are.
	{"node", 0, "", "enrolment, which writes node objects"},
	// A controller's declaration is read whole by the runtime, admission and the seed's check.
	{"controller", 0, "", "the controller runtime, which reads each controller's declaration"},
	// Release 10's two new declared kinds are the release's as a whole: a sign-in is written
	// only by the admit path, and a backup target is read whole by controller:backups
	// (plans/release-10-shapes.md).
	{"sign_in", 0, "", "plan's refusal of a write (P0408); the admit path (plans/first-fifteen-minutes.md, slice 7)"},
	{"backup_target", 0, "", "plan's backup target checks; controller:backups (plans/lose-the-machine.md, L1)"},
	// Release 11's declared kind is the release's as a whole: a content object is written and
	// removed only by the turn, and read whole by plan, view and the node's assignment
	// (plans/release-11.md, decisions 4 to 7).
	{"file_content", 0, "", "plan's refusal of a person's write (P0409); the turn's files (plans/release-11.md, F1); the node's files (F2)"},
}

// ReadField is a declared kind's field that this release reads: the only way its code may read one.
type ReadField struct{ Kind, Name string }

// reads declares a Field and adds it to the list.
func reads(kind, name, reader string) ReadField {
	namedReads = append(namedReads, Read{Kind: kind, FieldName: name, Reader: reader})
	return ReadField{kind, name}
}

// The workload's fields that this release reads.
var (
	WorkloadImage       = reads("workload", "image", "runtime spec compare")
	WorkloadCommand     = reads("workload", "command", "runtime spec compare")
	WorkloadPorts       = reads("workload", "ports", "the node's address table; R0105")
	WorkloadCalls       = reads("workload", "calls", "the node's list of peers; R0107; controller:backups, a volume's backup set (release 13, T1); R0119 (D)")
	WorkloadOutside     = reads("workload", "outside", "plan's outside checks; the node's allow set and resolver (C5)")
	WorkloadIsolation   = reads("workload", "isolation", "the runtime class choice")
	WorkloadLifecycle   = reads("workload", "lifecycle", "the instance derivation")
	WorkloadMemory      = reads("workload", "memory", "the scheduler's fit check")
	WorkloadReadyWithin = reads("workload", "ready_within", "R0105 and R0107; the node's assignment")
	WorkloadEnv         = reads("workload", "env", "runtime spec compare")
	WorkloadStopGrace   = reads("workload", "stop_grace", "the node's assignment")
	WorkloadMounts      = reads("workload", "mounts", "placement on a pinned volume's node; the node's assignment; controller:backups, a volume's backup set (release 13, T1)")
	WorkloadSecrets     = reads("workload", "secrets", "plan's secret checks; the node's assignment")
	WorkloadSecretVers  = reads("workload", "secret_versions", "plan's secret checks; the node's assignment")
	WorkloadUser        = reads("workload", "user", "the process's uid and gid; plan's line on a pinned volume's owner")
	WorkloadFiles       = reads("workload", "files", "plan's file checks and lines; the node's assignment (plans/home-cluster.md, 1.2)")
	WorkloadHold        = reads("workload", "hold", "controller:instances, which stops a held workload's instance; R0113; the node's assignment set; plan's line on a lift; controller:backups, which orders no run under a hold")
	VolumeClass         = reads("volume", "class", "plan's volume checks; the node's volumes")
	VolumeSize          = reads("volume", "size", "plan's volume checks; the node's volumes")
	VolumeReplacements  = reads("volume", "replacements", "volume replace; a fixed node that is stale")
	// Release 10's backup fields (plans/lose-the-machine.md): plan refuses from_backup until
	// L6; controller:backups reads all four once L1 seeds it. Release 13's controller:backups
	// reads them, and workload.calls, mounts and hold, for every volume and workload by the
	// path all, for a volume's backup set (plans/release-13.md, "The shapes, exactly").
	VolumeBackup      = reads("volume", "backup", "controller:backups (L1); plan's backup lines (L2)")
	VolumeBackupEvery = reads("volume", "backup_every", "controller:backups (L1); plan's backup lines (L2)")
	VolumeBackupKeep  = reads("volume", "backup_keep", "plan's backup lines (L2); backup prune (L7); controller:backups (release 13)")
	VolumeFromBackup  = reads("volume", "from_backup", "plan, which refuses it until L6 (P0525); controller:backups (L6)")
)

// Release 10's other fields that plan reads (plans/release-10-shapes.md).
var (
	BackupTargetAddress = reads("backup_target", "address", "plan's backup target checks (R0903)")
	TenantHostnames     = reads("tenant", "hostnames", "plan's check of the names' form; the name rules (plans/two-tenants.md, G3)")
)

// Release 11's field that plan reads (plans/release-11.md, decision 8).
var TenantFiles = reads("tenant", "files", "plan, which refuses it until F1 (P0525); the files quota (Q0203, F1)")

// Release 12's field (plans/release-12.md, "The shapes, exactly"). controller:instances and
// controller:diagnoses declare it; slice R builds what reads it there.
var WorkloadCutOff = reads("workload", "cut_off", "plan, which refuses replace-now on a workload with a mount (P0108); controller:instances and controller:diagnoses (R)")

// The secret's fields that this release reads.
var (
	SecretVersion  = reads("secret", "version", "the secret provider's read path")
	SecretVersions = reads("secret", "versions", "the secret commands: each version's fields and who changed it")
)

// The edge's fields that this release reads: plan's route checks and the node's gateways.
var (
	TenantGateway                = reads("tenant", "gateway", "a route's default gateway")
	GatewayClass                 = reads("gateway", "class", "the node's gateways")
	GatewayNode                  = reads("gateway", "node", "the node's gateways")
	NodeActor                    = reads("node", "actor", "enrolment, which keeps it the node actor's identity")
	GatewayAddress               = reads("gateway", "address", "the node's gateways")
	GatewayReach                 = reads("gateway", "reach", "the node's gateways")
	GatewaySignInHost            = reads("gateway", "sign_in_host", "plan's sign-in checks; the node's sign-ins")
	RouteHost                    = reads("route", "host", "plan's route checks; the node's gateways")
	RouteTo                      = reads("route", "to", "plan's route checks; the node's gateways")
	RoutePort                    = reads("route", "port", "plan's route checks; the node's gateways")
	RouteGateway                 = reads("route", "gateway", "plan's route checks; the node's gateways")
	RouteWho                     = reads("route", "who", "plan's route checks; the node's gateways")
	RouteWhere                   = reads("route", "where", "plan's route checks; the node's gateways")
	RouteGroups                  = reads("route", "groups", "plan's route checks; the node's gateways")
	RouteCertificate             = reads("route", "certificate", "plan's route checks")
	DomainName                   = reads("domain", "domain", "plan's route checks; the certificates controller")
	DomainDNS                    = reads("domain", "dns", "plan's domain checks; the certificates controller")
	DomainCredential             = reads("domain", "credential", "plan's domain checks; the certificates controller")
	DomainServer                 = reads("domain", "dns_server", "plan's domain checks; the certificates controller")
	DomainKeyName                = reads("domain", "dns_key_name", "plan's domain checks; the certificates controller")
	DomainZone                   = reads("domain", "zone", "plan's domain checks; the certificates controller")
	DomainCertificates           = reads("domain", "certificates", "plan's domain checks; the certificates controller")
	DomainCertificatesDNS        = reads("domain", "certificates_dns", "plan's domain checks; the certificates controller")
	DomainCertificatesCredential = reads("domain", "certificates_credential", "plan's domain checks; the certificates controller")
	DomainRecords                = reads("domain", "records", "plan's domain checks; the records controller")
	DomainRecordsDNS             = reads("domain", "records_dns", "plan's domain checks; the records controller")
	DomainRecordsCredential      = reads("domain", "records_credential", "plan's domain checks; the records controller")
	DomainRemoveRecords          = reads("domain", "remove_records", "plan's domain checks; the records controller")
	DomainDirectory              = reads("domain", "directory", "plan's domain checks; the certificates controller")
	DomainDirectoryRoot          = reads("domain", "directory_root", "plan's domain checks; the certificates controller")
	DomainSecretVers             = reads("domain", "secret_versions", "the version of each credential the domain runs, recorded by admission")
	DomainContact                = reads("domain", "contact", "plan's domain checks; the certificates controller")
)

// The identity provider's fields that this release reads: plan's sign-in checks, the sign-in
// controller and the node's sign-ins.
var (
	ProviderIssuer       = reads("identity_provider", "issuer", "plan's sign-in checks; the sign-in controller; the node's sign-ins")
	ProviderClientID     = reads("identity_provider", "client_id", "the node's sign-ins")
	ProviderClientSecret = reads("identity_provider", "client_secret", "plan's secret checks; the node's sign-ins")
	ProviderSecretField  = reads("identity_provider", "client_secret_field", "plan's secret checks; the node's sign-ins")
	ProviderCA           = reads("identity_provider", "ca", "plan's sign-in checks; the sign-in controller; the node's sign-ins")
	ProviderNameClaim    = reads("identity_provider", "name_claim", "plan's route lines; the node's sign-ins")
	ProviderSignedInFor  = reads("identity_provider", "signed_in_for", "plan's route lines; the node's sign-ins")
	ProviderKeyRotations = reads("identity_provider", "key_rotations", "plan's sign-in checks; the sign-in controller")
	ProviderSecretVers   = reads("identity_provider", "secret_versions", "the version of the client secret the provider runs, recorded by admission")
)

// decisionReads lists every field of every decision kind, and the kind that describes kinds,
// from the seed itself.
func decisionReads() []Read {
	var out []Read
	for _, kr := range seedDefs() {
		reader := ""
		switch {
		case kr.Name == "kind":
			reader = "the kind that describes kinds"
		case kr.Class == Decision:
			reader = "the " + kr.Name + " controller"
		default:
			continue
		}
		for _, f := range kr.Fields {
			out = append(out, Read{kr.Name, f.ID, f.Name, reader})
		}
	}
	return out
}

// init fills each declared read's field identity from the seed, so the list cannot drift
// from the seed either, and checks that every fact a decision kind copies is declared.
func init() {
	defs := map[string]KindRev{}
	for _, kr := range seedDefs() {
		defs[kr.Name] = kr
	}
	declared := map[ReadField]bool{}
	for i, r := range namedReads {
		kr, ok := defs[r.Kind]
		if !ok {
			panic(fmt.Sprintf("ReleaseReads names %s, which the seed lacks", r.Kind))
		}
		if r.FieldName == "" {
			continue
		}
		f, ok := kr.FieldByName(r.FieldName)
		if !ok {
			panic(fmt.Sprintf("ReleaseReads: %s has no field %q in the seed", r.Kind, r.FieldName))
		}
		namedReads[i].Field = f.ID
		declared[ReadField{r.Kind, r.FieldName}] = true
	}
	for _, kr := range defs {
		for _, c := range kr.Copies {
			src, field, _ := strings.Cut(c, ".")
			if !declared[ReadField{src, field}] {
				panic(fmt.Sprintf("ReleaseReads: %s copies %s, which is not declared as read", kr.Name, c))
			}
		}
	}
	ReleaseReads = append(append([]Read{}, namedReads...), decisionReads()...)
}

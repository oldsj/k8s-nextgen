package kinds

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// Assumed choice 5 lives here, in one place: the first entry after Raft's voter entry writes
// the whole seed, and the same applier applies it as every other entry. A bug in the seed is
// therefore a corrupt store, not a rejected plan, so CheckKind's own code checks every seed
// kind below (as a release) and the stage's script checks the result. To overturn the choice,
// split Seed into a genesis set (the kind that describes kinds, the tenant kind and the root
// tenant) and a seed changeset admitted like any other.
//
// Until v0.1.0, a seed change needs a fresh store. There is no upgrade path.

// ReleaseActor is the name of the release's actor, the writer of everything the seed and
// enrolment write.
const ReleaseActor = "release"

// Controllers are the release's controllers, seeded as actors of type controller. Each acts as
// "controller:<name>".
var Controllers = []string{"sessions", "instances", "outcomes", "diagnoses", "retirement", "certificates", "secrets", "sign-in", "records", "backups"}

// Actor types, as the actor kind's type field holds them.
const (
	ActorPerson     = "person"
	ActorAgent      = "agent"
	ActorNode       = "node"
	ActorController = "controller"
	ActorRelease    = "release"
)

// RootTenant is the root tenant's name, and its path.
const RootTenant = "root"

// SeedObject is one object the bootstrap entry inserts at revision 1.
type SeedObject struct {
	KindRev ident.ID
	ID      ident.ID
	Tenant  ident.ID
	Name    string
	Fields  map[FieldID]Value
}

// SeedSet is what the bootstrap entry writes: the kind revisions, whose tables the applier
// creates, and the objects. The root tenant's tenant is itself.
type SeedSet struct {
	Gen      rev.Gen
	Writer   ident.ID // the release's actor
	Root     ident.ID
	KindRevs []KindRev
	Objects  []SeedObject
}

// seedKinds are the kinds the seed holds after the kind that describes kinds, as a person
// would author them. Field identities are assigned in order from 1.
var seedKinds = []struct{ name, def string }{
	// A tenant's write budgets (plans/write-budgets.md, slice 2): bytes of log a minute, for
	// its people's and agents' changes and for its controllers' decisions; 0 is none of its
	// own. Only write_budget is enforced yet (store/budget.go, admission/budget.go). files
	// (release 11, plans/release-11.md, decision 8) is the tenant's quota of declared files'
	// content: the distinct contents its live workloads use, each counted once; a parent's quota
	// does not bound its children's. Plan refuses any value but the default until F1 enforces it
	// (admission/shapes11.go), and then a changeset that passes it (Q0203).
	{"tenant", `{"class":"declared","converges":"commit","fields":[
		{"name":"description","type":{"base":"string","max_len":1024},"default":"none","effect":"live"},
		{"name":"gateway","type":{"base":"ref","ref":"gateway"},"effect":"live"},
		{"name":"write_budget","type":{"base":"int","min":0,"max":1099511627776},"default":0,"effect":"live"},
		{"name":"decision_budget","type":{"base":"int","min":0,"max":1099511627776},"default":0,"effect":"live"},
		{"name":"hostnames","type":{"base":"list","elem":{"base":"string","max_len":253}},"default":[],"effect":"live"},
		{"name":"memory","type":{"base":"quantity","unit":"bytes","min":0,"max":17592186044416},"default":0,"effect":"live"},
		{"name":"files","type":{"base":"quantity","unit":"bytes","min":0,"max":1073741824},"default":"64Mi","effect":"live"}],
		"diagnoses":` + tenantDiagnoses + `}`},
	// Actors and grants (foundation slice 1). An actor object's name is its identity as text,
	// so a person, an agent and a node may share a display name, and an agent's name is
	// unique only under its person. "for" and a grant's "actor" and "tenant" hold identities
	// as text, as the decision kinds do. Only enrolment writes them.
	{"actor", `{"class":"declared","converges":"commit","fields":[
		{"name":"display","type":{"base":"string","max_len":63},"required":true,"effect":"live"},
		{"name":"type","type":{"base":"enum","values":["person","agent","node","controller","release"]},"required":true,"effect":"live"},
		{"name":"for","type":{"base":"string","max_len":36},"effect":"live"}]}`},
	{"grant", `{"class":"declared","converges":"commit","fields":[
		{"name":"actor","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"tenant","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"role","type":{"base":"enum","values":["admin","node","reader"]},"required":true,"effect":"live"}]}`},
	// A node (plans/typed-references.md, slice 4): an object in the root tenant named by its
	// node name, so a gateway can refer to it. actor holds the node actor's identity as text,
	// as a grant's actor does. Only enrolment writes it: it puts one for each node token line
	// and never retires one; `node remove` retires it, refused (A0105) while a gateway refers to
	// it. The decisions that name a node (node_session, placement, volume_node, instance) still
	// hold its name as a string.
	{"node", `{"class":"declared","converges":"commit","fields":[
		{"name":"actor","type":{"base":"string","max_len":36},"required":true,"effect":"live"}]}`},
	// A secret records that a set of named fields exists, its versions and who changed each. The
	// values are never here: they are in the secret provider (internal/secrets). Only the
	// secret commands write these objects. version is the latest version's number. versions
	// has one record per version, in order: n, who wrote it (by, and agent when an agent acted
	// for them), when (at, RFC 3339), how (set, generated or imported), and its field names
	// joined by commas (a record holds no list in this release; a field's name has no comma).
	// destroyed_at and destroyed_by say when and by whom its value was destroyed; revealed_at
	// and revealed_by record the last `secret reveal` of it.
	{"secret", `{"class":"declared","converges":"commit","fields":[
		{"name":"version","type":{"base":"int","min":1},"required":true,"effect":"live"},
		{"name":"versions","type":{"base":"list","elem":{"base":"record","fields":[
			{"name":"n","type":{"base":"int","min":1},"required":true},
			{"name":"by","type":{"base":"string","max_len":64},"default":""},
			{"name":"agent","type":{"base":"string","max_len":64},"default":""},
			{"name":"at","type":{"base":"string","max_len":40},"default":""},
			{"name":"how","type":{"base":"enum","values":["set","generated","imported"]},"default":"set"},
			{"name":"fields","type":{"base":"string","max_len":8192},"default":""},
			{"name":"destroyed_at","type":{"base":"string","max_len":40},"default":""},
			{"name":"destroyed_by","type":{"base":"string","max_len":64},"default":""},
			{"name":"revealed_at","type":{"base":"string","max_len":40},"default":""},
			{"name":"revealed_by","type":{"base":"string","max_len":64},"default":""}]}},"required":true,"effect":"live"},
		{"name":"provider","type":{"base":"enum","values":["file"]},"default":"file","effect":"live"}],
		"diagnoses":` + secretDiagnoses + `}`},
	// cut_off (release 12, plans/release-12.md, decision 2) says what happens while the
	// workload's node is silent: stay, the default, waits for the node; replace-now places a
	// workload that mounts no volume on another node. It is live and no placement copies it
	// (decision 16): a change to it moves nothing that runs.
	{"workload", `{"class":"declared","converges":"controller","fields":[
		{"name":"image","type":{"base":"string","max_len":512},"required":true,"effect":"replace"},
		{"name":"command","type":{"base":"list","elem":{"base":"string"}},"effect":"replace"},
		{"name":"ports","type":{"base":"list","elem":{"base":"record","fields":[{"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},{"name":"protocol","type":{"base":"enum","values":["tcp"]},"default":"tcp"}]}},"effect":"replace"},
		{"name":"calls","type":{"base":"list","elem":{"base":"ref","ref":"workload"}},"default":[],"effect":"live"},
		{"name":"isolation","type":{"base":"enum","values":["sandbox"]},"default":"sandbox","effect":"replace"},
		{"name":"lifecycle","type":{"base":"enum","values":["service","job"]},"default":"service","effect":"replace"},
		{"name":"memory","type":{"base":"quantity","unit":"bytes","min":` + memoryFloor + `,"max":68719476736},"default":"256Mi","effect":"restart"},
		{"name":"ready_within","type":{"base":"quantity","unit":"duration","min":1000,"max":600000},"default":"10s","effect":"live"},
		{"name":"env","type":{"base":"map","elem":{"base":"string"}},"default":{},"effect":"restart"},
		{"name":"stop_grace","type":{"base":"quantity","unit":"duration","max":300000},"default":"10s","effect":"live"},
		{"name":"mounts","type":{"base":"list","elem":{"base":"record","fields":[{"name":"volume","type":{"base":"ref","ref":"volume"},"required":true},{"name":"path","type":{"base":"string","max_len":255},"required":true}]}},"default":[],"effect":"replace"},
		` + workloadSecretFields + `,
		{"name":"outside","type":{"base":"list","elem":{"base":"record","fields":[{"name":"destination","type":{"base":"string","max_len":253},"required":true},{"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},{"name":"protocol","type":{"base":"enum","values":["tcp"]},"default":"tcp"}]}},"default":[],"effect":"live"},
		{"name":"user","type":{"base":"string","max_len":21},"effect":"restart"},
		{"name":"hold","type":{"base":"enum","values":["none","recovering"]},"default":"none","effect":"live"},
		{"name":"files","type":` + fileRecord + `,"default":[],"effect":"restart"},
		{"name":"cut_off","type":{"base":"enum","values":["stay","replace-now"]},"default":"stay","effect":"live"}],
		"diagnoses":` + workloadDiagnoses + `}`},
	// A volume (plans/home-trial.md, C1). Pinned is the one class built: a thick LV on one node,
	// which its volume_node decision fixes at the first placement of a workload that attaches it.
	// replacements counts `volume replace --empty`: each acknowledges the data lost (C6).
	// Release 13 (plans/release-13.md, decisions 14 to 16): backup_every defaults to 1h, where
	// it was 24h, and backup_keep to 336, where it was 14. A default is filled when an object is
	// written, so a volume stored before keeps what it holds until its declaration is applied
	// again, and that plan shows both changes as defaults.
	{"volume", `{"class":"declared","converges":"commit","fields":[
		{"name":"class","type":{"base":"enum","values":["portable","pinned","shared"]},"required":true,"effect":"replace"},
		{"name":"size","type":{"base":"quantity","unit":"bytes","min":67108864,"max":17592186044416},"required":true,"effect":"replace"},
		{"name":"replacements","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"backup","type":{"base":"enum","values":["on","off"]},"default":"on","effect":"live"},
		{"name":"backup_every","type":{"base":"quantity","unit":"duration","min":60000,"max":2592000000},"default":"1h","effect":"live"},
		{"name":"backup_keep","type":{"base":"int","min":1,"max":10000},"default":336,"effect":"live"},
		{"name":"from_backup","type":{"base":"string","max_len":128},"default":"","effect":"live"}],
		"diagnoses":` + volumeDiagnoses + `}`},
	// The edge (plans/home-trial.md, slice 3). Gateways and certificate providers live in the
	// root tenant. A route's gateway and a tenant's gateway are references (release 3,
	// plans/typed-references.md slice 3) to a kind that lives only in the root, so they resolve
	// there from any tenant (admission/refs.go, rootOnly). A route's gateway, when absent, is
	// its tenant's. A gateway's node is a reference to a node object (slice 4), which may wait
	// until the node enrols; the node is still given its gateways by name.
	{"gateway", `{"class":"declared","converges":"commit","fields":[
		{"name":"class","type":{"base":"enum","values":["built-in"]},"default":"built-in","effect":"live"},
		{"name":"node","type":{"base":"ref","ref":"node"},"required":true,"effect":"live"},
		{"name":"address","type":{"base":"string","max_len":45},"required":true,"effect":"live"},
		{"name":"reach","type":{"base":"enum","values":["private"]},"default":"private","effect":"live"},
		{"name":"sign_in_host","type":{"base":"string","max_len":253},"default":"","effect":"live"}],
		"diagnoses":` + gatewayDiagnoses + `}`},
	{"route", `{"class":"declared","converges":"commit","fields":[
		{"name":"host","indexed":true,"type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"to","type":{"base":"ref","ref":"workload"},"required":true,"effect":"live"},
		{"name":"port","type":{"base":"int","min":1,"max":65535},"required":true,"effect":"live"},
		{"name":"gateway","type":{"base":"ref","ref":"gateway"},"effect":"live"},
		{"name":"who","type":{"base":"enum","values":["public","signed-in","members"]},"default":"members","effect":"live"},
		{"name":"where","type":{"base":"enum","values":["private","internet"]},"default":"private","effect":"live"},
		{"name":"certificate","type":{"base":"enum","values":["shared","own","supplied","cluster"]},"default":"shared","effect":"live"},
		{"name":"groups","type":{"base":"list","elem":{"base":"string","max_len":128}},"default":[],"effect":"live"}],
		"diagnoses":` + routeDiagnoses + `}`},
	// A domain is declared once, with two independent halves: certificates (how the domain's
	// certificates are obtained) and records (whether the cluster writes DNS records for its
	// routes). Each half uses the shared dns and credential unless it names its own.
	{"domain", `{"class":"declared","converges":"commit","fields":[
		{"name":"domain","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"dns","type":{"base":"enum","values":["rfc2136","cloudflare"]},"effect":"live"},
		{"name":"credential","type":{"base":"ref","ref":"secret"},"effect":"live"},
		{"name":"dns_server","type":{"base":"string","max_len":255},"default":"","effect":"live"},
		{"name":"dns_key_name","type":{"base":"string","max_len":253},"default":"","effect":"live"},
		{"name":"certificates","type":{"base":"enum","values":["dns-challenge","none","cluster"]},"default":"dns-challenge","effect":"live"},
		{"name":"certificates_dns","type":{"base":"enum","values":["rfc2136","cloudflare"]},"effect":"live"},
		{"name":"certificates_credential","type":{"base":"ref","ref":"secret"},"effect":"live"},
		{"name":"records","type":{"base":"enum","values":["none","dns"]},"default":"none","effect":"live"},
		{"name":"records_dns","type":{"base":"enum","values":["rfc2136","cloudflare"]},"effect":"live"},
		{"name":"records_credential","type":{"base":"ref","ref":"secret"},"effect":"live"},
		{"name":"remove_records","type":{"base":"list","elem":{"base":"string","max_len":300}},"default":[],"effect":"live"},
		{"name":"directory","type":{"base":"string","max_len":512},"default":"` + ACMEDirectory + `","effect":"live"},
		{"name":"directory_root","type":{"base":"string","max_len":16384},"default":"","effect":"live"},
		{"name":"contact","type":{"base":"string","max_len":254},"default":"","effect":"live"},
		{"name":"zone","type":{"base":"string","max_len":253},"default":"","effect":"live"},
		{"name":"secret_versions","type":{"base":"map","elem":{"base":"int","min":1}},"default":{},"effect":"live"}],
		"diagnoses":` + domainDiagnoses + `}`},
	// The cluster's identity provider (plans/c4-sign-in.md, D1): an OpenID Connect provider
	// outside the cluster, declared once, in the root tenant. client_secret names a secret
	// there and client_secret_field its field; secret_versions is the version recorded for it,
	// written by admission as a domain's is. key_rotations counts the rotations of the
	// cluster's sign-in key a person has asked for: controller:sign-in keeps the secret
	// sign-in-key at version 1 + key_rotations.
	{"identity_provider", `{"class":"declared","converges":"commit","fields":[
		{"name":"issuer","type":{"base":"string","max_len":512},"required":true,"effect":"live"},
		{"name":"client_id","type":{"base":"string","max_len":255},"required":true,"effect":"live"},
		{"name":"client_secret","type":{"base":"ref","ref":"secret"},"required":true,"effect":"live"},
		{"name":"client_secret_field","type":{"base":"string","max_len":63},"default":"value","effect":"live"},
		{"name":"ca","type":{"base":"string","max_len":16384},"default":"","effect":"live"},
		{"name":"name_claim","type":{"base":"enum","values":["sub","preferred_username","email"]},"default":"sub","effect":"live"},
		{"name":"signed_in_for","type":{"base":"quantity","unit":"duration","min":60000,"max":2592000000},"default":"12h","effect":"live"},
		{"name":"key_rotations","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"secret_versions","type":{"base":"map","elem":{"base":"int","min":1}},"default":{},"effect":"live"}],
		"diagnoses":` + identityProviderDiagnoses + `}`},
	// A controller's declaration (ADR 0030; plans/controllers.md, slice 2, decision 5): what it
	// acts on, reads, observes, writes and waits for. One object per controller, in the root
	// tenant, named as the controller is, written with the seed. The runtime builds its triggers
	// and the order between controllers from these objects, and a decision records the
	// revision of its controller's object. controllers.go says what each field holds. A
	// declaration from anyone but the release is checked and then refused: extensions are not
	// built. budget and refill_ms are the decision budget per object, which slice 4 enforces.
	{"controller", `{"class":"declared","converges":"commit","fields":[
		{"name":"runs","type":{"base":"enum","values":["runtime","timed","session"]},"default":"runtime","effect":"live"},
		{"name":"acts_on","type":{"base":"list","elem":{"base":"string","max_len":63}},"default":[],"effect":"live"},
		{"name":"reads","type":{"base":"list","elem":{"base":"record","fields":[
			{"name":"kind","type":{"base":"string","max_len":63},"required":true},
			{"name":"field","type":{"base":"string","max_len":63},"default":""},
			{"name":"path","type":{"base":"string","max_len":255},"default":"self"},
			{"name":"own","type":{"base":"enum","values":["no","yes"]},"default":"no"}]}},"default":[],"effect":"live"},
		{"name":"observes","type":{"base":"list","elem":{"base":"string","max_len":63}},"default":[],"effect":"live"},
		{"name":"writes","type":{"base":"list","elem":{"base":"string","max_len":63}},"default":[],"effect":"live"},
		{"name":"due","type":{"base":"list","elem":{"base":"record","fields":[
			{"name":"kind","type":{"base":"string","max_len":63},"required":true},
			{"name":"field","type":{"base":"string","max_len":63},"default":""},
			{"name":"form","type":{"base":"enum","values":["field","entry","period","report"]},"required":true},
			{"name":"clock","type":{"base":"enum","values":["running","wall"]},"default":"running"},
			{"name":"duration","type":{"base":"string","max_len":63},"default":""}]}},"default":[],"effect":"live"},
		{"name":"checks","type":{"base":"list","elem":{"base":"record","fields":[
			{"name":"system","type":{"base":"string","max_len":63},"required":true},
			{"name":"period_ms","type":{"base":"int","min":1},"required":true}]}},"default":[],"effect":"live"},
		{"name":"diagnoses","type":{"base":"list","elem":{"base":"string","max_len":16}},"default":[],"effect":"live"},
		{"name":"budget","type":{"base":"int","min":1},"default":20,"effect":"live"},
		{"name":"refill_ms","type":{"base":"int","min":1},"default":30000,"effect":"live"}]}`},
	// The decision kinds (stage 2's fields). Each has its one index, names the facts it copies
	// (ADR 0003), and refers to the declared object it is about by identity, as text: a name
	// can be reused while a retiring object still holds it. The belongs-to reference is in
	// store_refs, written by admission. A copied field has the same name and type as its source.
	// A node_session's mesh_key and mesh_endpoint (release 12, plans/release-12.md, decision 8)
	// are what the node published for the path between nodes at its Hello: its WireGuard public
	// key in base64 and its endpoint, ADDR:PORT. Empty is a node with no path. Slice C writes
	// them.
	{"node_session", `{"class":"decision","converges":"commit","fields":[
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"indexed":true,"effect":"live"},
		{"name":"incarnation","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"since_session","type":{"base":"string","max_len":64},"effect":"live"},
		{"name":"agent","type":{"base":"string","max_len":128},"effect":"live"},
		{"name":"replaced","type":{"base":"list","elem":{"base":"string"}},"default":[],"effect":"live"},
		{"name":"key","type":{"base":"string","max_len":128},"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["joined","removed"]},"default":"joined","effect":"live"},
		{"name":"boot","type":{"base":"string","max_len":36},"default":"","effect":"live"},
		{"name":"mesh_key","type":{"base":"string","max_len":44},"default":"","effect":"live"},
		{"name":"mesh_endpoint","type":{"base":"string","max_len":64},"default":"","effect":"live"}]}`},
	{"placement", `{"class":"decision","converges":"commit",
		"copies":["workload.image","workload.command","workload.ports","workload.isolation","workload.lifecycle","workload.memory","workload.env","workload.mounts","workload.secrets","workload.secret_versions","workload.user","workload.files"],"fields":[
		{"name":"instance","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"generation","type":{"base":"int","min":1},"required":true,"effect":"live"},
		{"name":"workload_rev","type":{"base":"string","max_len":32},"effect":"live"},
		{"name":"reason","type":{"base":"enum","values":["first","failure","lost","revision","lifted"]},"required":true,"effect":"live"},
		{"name":"backoff_ms","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"image","type":{"base":"string","max_len":512},"effect":"live"},
		{"name":"command","type":{"base":"list","elem":{"base":"string"}},"effect":"live"},
		{"name":"ports","type":{"base":"list","elem":{"base":"record","fields":[{"name":"port","type":{"base":"int","min":1,"max":65535},"required":true},{"name":"protocol","type":{"base":"enum","values":["tcp"]},"default":"tcp"}]}},"effect":"live"},
		{"name":"isolation","type":{"base":"enum","values":["sandbox"]},"effect":"live"},
		{"name":"lifecycle","type":{"base":"enum","values":["service","job"]},"effect":"live"},
		{"name":"memory","type":{"base":"quantity","unit":"bytes","min":` + memoryFloor + `,"max":68719476736},"effect":"live"},
		{"name":"env","type":{"base":"map","elem":{"base":"string"}},"effect":"live"},
		{"name":"workload","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"mounts","type":{"base":"list","elem":{"base":"record","fields":[{"name":"volume","type":{"base":"ref","ref":"volume"},"required":true},{"name":"path","type":{"base":"string","max_len":255},"required":true}]}},"effect":"live"},
		` + placementSecretFields + `,
		{"name":"user","type":{"base":"string","max_len":21},"effect":"live"},
		{"name":"files","type":` + fileRecord + `,"effect":"live"}]}`},
	// volume_node fixes a Pinned volume's node, once, at the first placement that needs it.
	// replacement is the volume's replacements when it was fixed: `volume replace --empty`
	// raises the volume's count, and the next placement fixes the volume again, empty.
	// state is what holds a deleted volume (release 4, plans/controllers.md slice 1): fixed
	// while the node may hold its data in use; aside once the node reported the volume set
	// aside; lost once the node was removed. A retirement reads only the store, so the node's
	// report becomes this field, written by controller:instances.
	{"volume_node", `{"class":"decision","converges":"commit","fields":[
		{"name":"volume","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"replacement","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"contents","type":{"base":"enum","values":["new","existing"]},"default":"new","effect":"live"},
		{"name":"state","type":{"base":"enum","values":["fixed","aside","lost"]},"default":"fixed","effect":"live"}]}`},
	// An instance's state (release 7, plans/recoverable.md, B1): placed while the node is told
	// to run its generation; backoff after a counted failure; waiting for a node after its
	// node was removed; held once the node reported the stop of a held workload's generation,
	// with none placed until the hold is lifted; done once a job's process exited 0, with
	// nothing started again until a revision needs a new generation; stopped once its
	// workload retires.
	{"instance", `{"class":"decision","converges":"commit","fields":[
		{"name":"workload","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"generation","type":{"base":"int","min":1},"required":true,"effect":"live"},
		{"name":"placement","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["placed","backoff","stopped","done","waiting","held"]},"required":true,"effect":"live"},
		{"name":"failures","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"backoff_ms","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"last_end","type":{"base":"map","elem":{"base":"string"}},"effect":"live"},
		{"name":"node","type":{"base":"string","max_len":253},"required":true,"indexed":true,"effect":"live"},
		{"name":"address","type":{"base":"string","max_len":45},"effect":"live"},
		{"name":"due_ms","type":{"base":"int","min":0},"default":0,"effect":"live"}]}`},
	{"outcome", `{"class":"decision","converges":"commit","fields":[
		{"name":"changeset","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"target","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"target_rev","type":{"base":"string","max_len":32},"required":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["progressing","converged","failed","superseded"]},"required":true,"effect":"live"},
		{"name":"superseded_by","type":{"base":"string","max_len":36},"effect":"live"},
		{"name":"reason","type":{"base":"string","max_len":1024},"effect":"live"},
		{"name":"evidence","type":{"base":"map","elem":{"base":"string"}},"effect":"live"}]}`},
	{"diagnosis", `{"class":"decision","converges":"commit","fields":[
		{"name":"target","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"target_rev","type":{"base":"string","max_len":32},"required":true,"effect":"live"},
		{"name":"instance","type":{"base":"string","max_len":36},"effect":"live"},
		{"name":"generation","type":{"base":"int","min":1},"effect":"live"},
		{"name":"code","type":{"base":"string","max_len":16},"required":true,"effect":"live"},
		{"name":"state","type":{"base":"enum","values":["open","ended"]},"required":true,"effect":"live"},
		{"name":"facts","type":{"base":"map","elem":{"base":"string"}},"default":{},"effect":"live"},
		{"name":"end_reason","type":{"base":"enum","values":["ready","replaced","retired","lifted"]},"effect":"live"},
		{"name":"replaced_by","type":{"base":"string","max_len":36},"effect":"live"}]}`},
	// A domain's shared certificate (slice 6): the chain is public and kept here; its key is
	// the secret key_secret, version key_version, and never in the store.
	{"certificate", `{"class":"decision","converges":"commit","fields":[
		{"name":"domain","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"names","type":{"base":"list","elem":{"base":"string","max_len":253}},"default":[],"effect":"live"},
		{"name":"issuer","type":{"base":"string","max_len":512},"default":"","effect":"live"},
		{"name":"serial","type":{"base":"string","max_len":128},"default":"","effect":"live"},
		{"name":"not_before","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"not_after","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"renew_at","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"renew_by","type":{"base":"enum","values":["ari","two-thirds"]},"default":"two-thirds","effect":"live"},
		{"name":"chain","type":{"base":"string","max_len":32768},"default":"","effect":"live"},
		{"name":"key_secret","type":{"base":"string","max_len":63},"default":"","effect":"live"},
		{"name":"key_version","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"directory","type":{"base":"string","max_len":512},"default":"","effect":"live"},
		{"name":"account","type":{"base":"string","max_len":512},"default":"","effect":"live"}]}`},
	// What an identity provider said about itself when controller:sign-in last read it
	// (plans/c4-sign-in.md, D1 and D8): its endpoints, what the gateway asks of it, and its
	// public signing keys as a JWK Set. Everything here is public. checked_at is when this
	// content was first read: a later read that finds the same writes nothing.
	//
	// It is also the step record of that read (plans/controllers.md, slice 5): attempt_rev is
	// the provider's revision at the last attempt, so a change to the provider ends a backoff
	// at once; failures counts the failed attempts in a row; last_error is the last one's
	// diagnosis, with nothing a connection attempt returned; due_ms is the next attempt after
	// a failure, in ms on the cluster's running clock, and 0 after a read that passed;
	// waiting_on says in one sentence what the job waits for and why. A record with no issuer
	// is a first attempt that has not passed: a node is sent nothing from it.
	{"provider_metadata", `{"class":"decision","converges":"commit","fields":[
		{"name":"provider","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"issuer","type":{"base":"string","max_len":512},"default":"","effect":"live"},
		{"name":"authorization_endpoint","type":{"base":"string","max_len":2048},"default":"","effect":"live"},
		{"name":"token_endpoint","type":{"base":"string","max_len":2048},"default":"","effect":"live"},
		{"name":"end_session_endpoint","type":{"base":"string","max_len":2048},"default":"","effect":"live"},
		{"name":"jwks_uri","type":{"base":"string","max_len":2048},"default":"","effect":"live"},
		{"name":"token_auth","type":{"base":"enum","values":["basic","post"]},"default":"basic","effect":"live"},
		{"name":"algs","type":{"base":"list","elem":{"base":"string","max_len":16}},"default":[],"effect":"live"},
		{"name":"scopes","type":{"base":"list","elem":{"base":"string","max_len":64}},"default":[],"effect":"live"},
		{"name":"pkce","type":{"base":"enum","values":["s256","unadvertised"]},"default":"s256","effect":"live"},
		{"name":"jwks","type":{"base":"string","max_len":65536},"default":"","effect":"live"},
		{"name":"jwks_sha256","type":{"base":"string","max_len":64},"default":"","effect":"live"},
		{"name":"checked_at","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"attempt_rev","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"failures","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"last_error","type":{"base":"string","max_len":1024},"default":"","effect":"live"},
		{"name":"due_ms","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"waiting_on","type":{"base":"string","max_len":1024},"default":"","effect":"live"}]}`},
	// One DNS record controller:records keeps for a domain's records half (plans/home-trial.md,
	// "Build log: a route's DNS record"). The row is named for the host and decided before the
	// record is written, so whatever the controller may have written has a row: status kept
	// means the record is (or is being) written; removed means it was deleted at the DNS host.
	// for is what needs it: "route <tenant/route>" or "gateway <name> sign-in".
	{"dns_record", `{"class":"decision","converges":"commit","fields":[
		{"name":"domain","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"host","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"type","type":{"base":"string","max_len":4},"required":true,"effect":"live"},
		{"name":"value","type":{"base":"string","max_len":45},"required":true,"effect":"live"},
		{"name":"ttl","type":{"base":"int","min":1,"max":86400},"required":true,"effect":"live"},
		{"name":"zone","type":{"base":"string","max_len":253},"required":true,"effect":"live"},
		{"name":"for","type":{"base":"string","max_len":512},"default":"","effect":"live"},
		{"name":"status","type":{"base":"enum","values":["kept","removed"]},"required":true,"effect":"live"}]}`},
	// Release 10's shapes (plans/release-10-shapes.md). Each is declared and not built: plan
	// refuses what is not built (admission/shapes10.go), and nothing reads the rest yet.
	//
	// A browser's sign-in at a gateway with no identity provider (plans/first-fifteen-minutes.md,
	// decisions 4 and 6), in the root tenant: person is the actor's identity as text, as a
	// grant's actor; code is the eight characters the gateway showed that browser; made and ends
	// are RFC 3339. Only `sign-in admit` writes one (P0408); this release has no admit path, so
	// every write is refused.
	{"sign_in", `{"class":"declared","converges":"commit","fields":[
		{"name":"person","type":{"base":"string","max_len":36},"required":true,"effect":"live"},
		{"name":"code","type":{"base":"string","max_len":16},"required":true,"effect":"live"},
		{"name":"made","type":{"base":"string","max_len":40},"required":true,"effect":"live"},
		{"name":"ends","type":{"base":"string","max_len":40},"required":true,"effect":"live"}]}`},
	// Where volumes' backups go (plans/lose-the-machine.md, "The shape"): one for a cluster,
	// named default, in the root tenant. A restic REST server at an https address; credential
	// names a secret with username and password that may write and read, and not delete; ca is
	// the authority of a target with a private certificate; continues is the identity of an
	// earlier store whose backups this store carries on from. Refused as not built (P0525)
	// until controller:backups runs.
	{"backup_target", `{"class":"declared","converges":"commit","fields":[
		{"name":"protocol","type":{"base":"enum","values":["restic-rest"]},"default":"restic-rest","effect":"live"},
		{"name":"address","type":{"base":"string","max_len":2048},"required":true,"effect":"live"},
		{"name":"credential","type":{"base":"ref","ref":"secret"},"required":true,"effect":"live"},
		{"name":"ca","type":{"base":"string","max_len":16384},"default":"","effect":"live"},
		{"name":"continues","type":{"base":"string","max_len":36},"default":"","effect":"live"}],
		"diagnoses":` + backupTargetDiagnoses + `}`},
	// One volume's backups, the step record controller:backups will keep (ADR 0030): the newest
	// good backup (its identifier at the target, when it was taken, its size) and how many the
	// target lists; the run ordered and when; failures in a row and the last error; the next
	// due time, due_ms, in ms on the wall clock (Unix time), unlike the running clock's due_ms
	// of other decisions; and, for a volume made from a backup, which backup, when it was taken
	// and which store wrote it. No controller declares it writes volume_backup yet, so nothing
	// can. It is not named backup, the plan's name, since a tenant may already hold a kind of
	// that name (examples/typed-refs declares one), and a seed kind's name held below the root
	// refuses a store at the raise. newest_set is release 13's (plans/release-13.md, decision 7):
	// the identifier of the set the newest good backup was taken in, "" for one taken alone;
	// nothing writes it until slice T1.
	{"volume_backup", `{"class":"decision","converges":"commit","fields":[
		{"name":"volume","type":{"base":"string","max_len":36},"required":true,"indexed":true,"effect":"live"},
		{"name":"newest","type":{"base":"string","max_len":128},"default":"","effect":"live"},
		{"name":"newest_at","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"newest_bytes","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"listed","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"run","type":{"base":"string","max_len":36},"default":"","effect":"live"},
		{"name":"run_at","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"failures","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"last_error","type":{"base":"string","max_len":1024},"default":"","effect":"live"},
		{"name":"due_ms","type":{"base":"int","min":0},"default":0,"effect":"live"},
		{"name":"made_from","type":{"base":"string","max_len":128},"default":"","effect":"live"},
		{"name":"made_from_at","type":{"base":"string","max_len":40},"default":"","effect":"live"},
		{"name":"made_from_store","type":{"base":"string","max_len":36},"default":"","effect":"live"},
		{"name":"newest_set","type":{"base":"string","max_len":36},"default":"","effect":"live"}]}`},
	// Release 11 (plans/release-11.md, decisions 1 to 6): one declared file's content, stored
	// once in a tenant. Its name is the SHA-256 of the decoded bytes in lower-case base32 with no
	// padding, 52 characters; sha256 is the same digest in hex, size the decoded bytes, and one
	// of text and base64 the bytes as the first declaration gave them. A workload's file refers
	// to it (fileRecord's content). Only the turn writes one, from a workload's declared files,
	// and removes it with its last use: a person's put or delete is refused (P0409). Nothing
	// writes one until F1 (admission/shapes11.go).
	{"file_content", `{"class":"declared","converges":"commit","fields":[
		{"name":"sha256","type":{"base":"string","max_len":64},"required":true,"effect":"live"},
		{"name":"size","type":{"base":"int","min":0,"max":524288},"required":true,"effect":"live"},
		{"name":"text","type":{"base":"string","max_len":524288},"default":"","effect":"live"},
		{"name":"base64","type":{"base":"string","max_len":699052},"default":"","effect":"live"}]}`},
}

// A secret reference (design.md, "Secrets"): the secret's name, one field or the whole secret,
// where it lands, and an optional hold. The same record shape serves any kind that uses a
// secret; the workload is the one that has it in this release. secret is a typed reference
// (release 3, plans/typed-references.md slice 2), stored with its target beside the name; a
// workload's mounts[].volume is one too. A placement copies both as values and writes no
// reference set for them (decision 9): the copy is a record of what was placed, by name.
//   - deliver file (the default): path is a file for one field, or a directory with one file
//     per field for a whole secret; mode is the files' mode, one of 0400, 0440 and 0444
//     (plan checks it: an enum's values are identifiers), and user their owner (absent: the
//     user the image's process runs as).
//   - deliver environment: one field as the variable named by variable (default: the field's
//     name), or every field of a whole secret as a variable of the field's name.
//   - version, when given, holds the workload at that version.
//
// secret_versions is the recorded decision: for each secret the object names, the version it
// runs. Admission writes it, never the author: a new reference records the latest version, a
// re-applied object keeps what is recorded, and `secret set` and `secret roll` move it.
const secretRefRecord = `{"base":"list","elem":{"base":"record","fields":[
	{"name":"secret","type":{"base":"ref","ref":"secret"},"required":true},
	{"name":"field","type":{"base":"string","max_len":63}},
	{"name":"version","type":{"base":"int","min":1}},
	{"name":"deliver","type":{"base":"enum","values":["file","environment"]},"default":"file"},
	{"name":"path","type":{"base":"string","max_len":255}},
	{"name":"variable","type":{"base":"string","max_len":255}},
	{"name":"mode","type":{"base":"string","max_len":4},"default":"0400"},
	{"name":"user","type":{"base":"int","min":0,"max":4294967294}}]}}`

// fileRecord is a workload's files and its placement's copy (plans/home-cluster.md, 1.2): each
// a path, its content as text or as base64 (plan refuses both or neither), its mode as octal
// digits and its owner's uid (absent: the process's). The bounds here are each one file's at
// most; plan holds a workload to 64 files and 512 KiB in all once decoded (admission/files.go).
//
// Release 11 (plans/release-11.md, decision 4): content refers to the file's file_content and
// size is its decoded bytes, which the turn sets in place of text or base64; a person sets
// neither (P0409). They are the record's last sub-fields, not required and with no default: the
// one change to a list of records the release compiler brings forward (kinds.subFieldsAdded),
// so a record stored before reads as it did. Plan refuses both until F1 builds the turn's half
// (admission/shapes11.go).
const fileRecord = `{"base":"list","elem":{"base":"record","fields":[
	{"name":"path","type":{"base":"string","max_len":255},"required":true},
	{"name":"text","type":{"base":"string","max_len":524288}},
	{"name":"base64","type":{"base":"string","max_len":699052}},
	{"name":"mode","type":{"base":"string","max_len":4},"default":"0444"},
	{"name":"user","type":{"base":"int","min":0,"max":4294967294}},
	{"name":"content","type":{"base":"ref","ref":"file_content"}},
	{"name":"size","type":{"base":"int","min":0,"max":524288}}]}}`

const workloadSecretFields = `{"name":"secrets","type":` + secretRefRecord + `,"default":[],"effect":"restart"},
		{"name":"secret_versions","type":{"base":"map","elem":{"base":"int","min":1}},"default":{},"effect":"restart"}`

const placementSecretFields = `{"name":"secrets","type":` + secretRefRecord + `,"effect":"live"},
		{"name":"secret_versions","type":{"base":"map","elem":{"base":"int","min":1}},"effect":"live"}`

// workloadDiagnoses are the eighteen declarations on the workload kind (plans/stage2.md, "The
// seven declarations"). Durations are milliseconds and memory is bytes, rendered when read.
// R0117 is release 11's (plans/release-11.md, "What the second node asks", 3a): the workload's
// node is silent, opened by controller:diagnoses (plans/second-node.md, slice P); then is that
// controller's words for what follows. Nothing is placed again while a node is only silent,
// unless the workload declares cut_off: replace-now, which release 12 declares and slice R
// builds (plans/release-12.md, decision 2); release 12 rewords R0117's help, and its facts do
// not change (P0514). R0118 is release 12's (plans/release-12.md, decision 12): an instance
// needs a node the session cannot give it as a peer; controller:diagnoses opens it once slice
// C builds it. Its fact lacking is the node its why names, the one to install: other when the
// other node lacks the path, else node, the instance's own (plans/release-12.md, "Build log:
// tidy"). R0119 is release 13's (plans/release-13.md, decisions 17 and 18): a changeset removed
// a declared call, and the workload has failed since. controller:diagnoses opens it from the
// store alone once slice D builds it; until then it is declared and never opened. Release 13
// also rewords R0113's help for an interrupted restore; its facts do not change (P0514).
const workloadDiagnoses = `[
	{"code":"R0101","title":"the image cannot be pulled",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"image","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"}}],
	 "message":"{workload}: image {image} cannot be pulled\nthe node said: {error}",
	 "help":"check the image's name and tag; the node could not read its manifest"},
	{"code":"R0102","title":"the process exits on start",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"code","type":{"base":"int"},"required":true},
	          {"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true}],
	 "message":"{workload} exits on start: code {code} after {ran}, before it was ever ready",
	 "help":"the process ends before it is ready; its last output says why"},
	{"code":"R0103","title":"the job exited with an error",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"code","type":{"base":"int"},"required":true},
	          {"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true}],
	 "message":"{workload}: the job exited with code {code} after {ran}",
	 "help":"a job succeeds only with exit code 0; its last output says why"},
	{"code":"R0104","title":"the process exited after it was ready",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"code","type":{"base":"int"},"required":true},
	          {"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"ready_for","type":{"base":"quantity","unit":"duration"},"required":true}],
	 "message":"{workload} exited with code {code} after it had been ready for {ready_for}",
	 "help":"the process starts and then fails; its last output says why"},
	{"code":"R0105","title":"a declared port does not accept connections",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"ready_within","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"ports","type":{"base":"list","elem":{"base":"string"}},"required":true},
	          {"name":"listening","type":{"base":"list","elem":{"base":"string"}}}],
	 "message":"{workload} has run {ran} (ready_within {ready_within}); port {ports} does not accept connections\nthe instance listens on {listening}",
	 "help":"declare port {listening}, or make the process listen on {ports}"},
	{"code":"R0106","title":"the process ran out of memory",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"memory","type":{"base":"quantity","unit":"bytes"},"required":true},
	          {"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true}],
	 "message":"{workload} ran out of memory: killed at its limit of {memory} after {ran}",
	 "help":"raise memory above {memory}, or make the process use less; memory is both what is reserved and the limit"},
	{"code":"R0107","title":"a workload it calls is not ready",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"callee","type":{"base":"string"},"required":true},{"name":"callee_id","type":{"base":"string"},"required":true},
	          {"name":"callee_code","type":{"base":"string"}}],
	 "message":"{workload} has run {ran} and is not ready; it calls {callee}, which is not ready",
	 "help":"fix {callee} first; {workload} is not restarted for this, so it becomes ready by itself once {callee} is"},
	{"code":"R0108","title":"a child process was killed for memory",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"memory","type":{"base":"quantity","unit":"bytes"},"required":true},
	          {"name":"kills","type":{"base":"int"},"required":true},{"name":"since","type":{"base":"quantity","unit":"duration"},"required":true}],
	 "message":"{workload}: a child process was killed for memory ({kills} so far in this execution, the last {since} ago)\nthe main process runs on within its limit of {memory}",
	 "help":"raise memory above {memory}, or make the children use less; memory is both what is reserved and the limit, and the sandbox's own share counts in it"},
	{"code":"R0109","title":"the sandbox did not start",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"error","type":{"base":"string"},"required":true}],
	 "message":"{workload}: the sandbox did not start\nthe node said: {error}",
	 "help":"the runtime refused the instance before its process ran; the node's log for the instance says why"},
	{"code":"R0110","title":"a port accepts connections on IPv4 only",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"ran","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"ready_within","type":{"base":"quantity","unit":"duration"},"required":true},
	          {"name":"port","type":{"base":"int"},"required":true}],
	 "message":"{workload} has run {ran} (ready_within {ready_within}); port {port} accepts connections on IPv4 only, and the cluster reaches instances over IPv6",
	 "help":"listen on [::]:{port}"},
	{"code":"R0111","title":"the node of a pinned volume is gone",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"volume","type":{"base":"string"},"required":true},
	          {"name":"node","type":{"base":"string"},"required":true}],
	 "message":"{workload} waits for node {node}, which holds its pinned volume {volume}; it is not placed on another node with an empty volume",
	 "help":"bring node {node} back, or delete {workload}"},
	{"code":"R0112","title":"the node reports a pinned volume missing",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"volume","type":{"base":"string"},"required":true},
	          {"name":"node","type":{"base":"string"},"required":true},{"name":"error","type":{"base":"string"}}],
	 "message":"{workload} is not started: node {node} reports its pinned volume {volume} missing\nthe node said: {error}",
	 "help":"the volume's data is not where the node keeps it; check the node's volume group. The instance does not start without it"},
	{"code":"R0113","title":"the workload is held",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"since","type":{"base":"string"},"required":true},
	          {"name":"by","type":{"base":"string"},"required":true}],
	 "message":"{workload} is held (recovering) since {since}, set by {by}: its instance is stopped and none is placed",
	 "help":"a hold is set while the workload's data is restored. If nextgen volume restore set it and was interrupted, run the same nextgen volume restore command again: it finishes the restore and lifts the hold. Otherwise lift it with a changeset that sets hold to none: its plan shows what starts"},
	{"code":"R0114","title":"the node could not deliver a declared file",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"path","type":{"base":"string"},"required":true},
	          {"name":"node","type":{"base":"string"},"required":true},{"name":"error","type":{"base":"string"},"required":true}],
	 "message":"{workload} is not started: node {node} could not deliver its file {path}\nthe node said: {error}",
	 "help":"the instance runs with every declared file or does not start. Change the file's path, or the image, so that the path's parent directories are directories in the image and none is a symbolic link"},
	{"code":"R0115","title":"the node's assignment set cannot carry the workload's declared files",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true},
	          {"name":"total","type":{"base":"string"},"required":true},{"name":"cap","type":{"base":"string"},"required":true}],
	 "message":"{workload}'s declared files are not sent to node {node}: with them the node's assignment set would encode to {total} bytes, past the {cap} bytes one 4 MiB frame of the node protocol carries\nthe instance that runs keeps running; a new one, or this one after a restart, does not start until its files fit",
	 "help":"every declared file of every instance on a node travels in one frame, as base64: about 3 MiB of declared files in all, about five workloads at the 512 KiB cap. The instance new to the node loses its files first. Place the workload on another node, or put the files in its image or on a volume. A node whose agent speaks node protocol 15 is sent each file by its digest and fetches it, so this bound does not apply to it"},
	{"code":"R0117","title":"the workload's node is silent",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true},
	          {"name":"since","type":{"base":"string"},"required":true},{"name":"then","type":{"base":"string"},"required":true}],
	 "message":"{workload}'s node {node} has been silent since {since}\n{then}",
	 "help":"bring node {node} back. While a node is only silent, a workload that declares cut_off: replace-now and mounts no volume is placed on another node, and any other waits for its node. After node remove, a workload with no volume is placed on another node, and one that mounts a volume is held until its volume is replaced (volume replace --empty)"},
	{"code":"R0118","title":"the workload's instance has no path to a node it needs",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true},
	          {"name":"other","type":{"base":"string"},"required":true},{"name":"why","type":{"base":"string"},"required":true},
	          {"name":"lacking","type":{"base":"string"},"required":true}],
	 "message":"{workload}'s instance on node {node} has no path to node {other}: {why}\na call, a caller or a route from the gateway that would cross between the two nodes is dropped at both ends",
	 "help":"both nodes need an agent that speaks node protocol 16 and has published a WireGuard key and an endpoint: install this release on node {lacking}, with its wireguard-tools package (install --join and install node install it), and let each machine reach the other on the path's UDP port, 51820 by default; nextgen node {lacking} shows what it published"},
	{"code":"R0119","title":"a declared call was removed, and the workload has failed since",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"other","type":{"base":"string"},"required":true},
	          {"name":"changeset","type":{"base":"string"},"required":true},{"name":"by","type":{"base":"string"},"required":true},
	          {"name":"at","type":{"base":"string"},"required":true},{"name":"failing","type":{"base":"string"},"required":true}],
	 "message":"{workload} is failing ({failing}), and changeset {changeset}, written by {by} at {at}, removed its declared call to {other}; no generation of {workload} started since then has been ready\nwithout the call, {other}'s name is not given to {workload}'s instance and a connection to {other} is dropped",
	 "help":"if {workload} needs {other}, declare the call again: add {other} to its calls and apply; nextgen diff shows what changeset {changeset} changed. If it does not need it, the removal is not the cause: nextgen explain workload {workload} and nextgen logs show the failure itself"}]`

// volumeDiagnoses are the volume's declarations. Plan raises each one and refuses the change.
// secretDiagnoses are the secret kind's. The secrets controller opens R0501 at start for each
// version the store names that the provider lacks, and ends it once the secret is set again.
const secretDiagnoses = `[
	{"code":"R0501","title":"the provider holds no value for a version the store names",
	 "facts":[{"name":"secret","type":{"base":"string"},"required":true},{"name":"tenant","type":{"base":"string"},"required":true},
	          {"name":"version","type":{"base":"string"},"required":true}],
	 "message":"secret {secret} in {tenant}: the secret provider holds no value for version {version}, which the store names",
	 "help":"set it again: nextgen secret set {secret} --tenant {tenant}; or restore secrets.sealed from the same backup as the store, with its key"}]`

const volumeDiagnoses = `[
	{"code":"R0301","title":"the volume's class is not built",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"class","type":{"base":"string"},"required":true},
	          {"name":"ability","type":{"base":"string"},"required":true}],
	 "message":"class {class} needs {ability}, which this release does not have",
	 "help":"use class pinned: a thick LV on one node, which keeps the workload on that node"},
	{"code":"R0302","title":"the volume is attached by another workload",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"workload","type":{"base":"string"},"required":true},
	          {"name":"other","type":{"base":"string"},"required":true}],
	 "message":"{workload} attaches volume {volume}, which {other} already attaches read-write",
	 "help":"a pinned volume is attached by one workload; give {workload} its own volume"},
	{"code":"R0304","title":"there is no such volume",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"workload","type":{"base":"string"},"required":true},
	          {"name":"tenant","type":{"base":"string"},"required":true}],
	 "message":"{workload} attaches volume {volume}, which tenant {tenant} does not have after this changeset",
	 "help":"put a volume named {volume} in the same changeset or first"},
	{"code":"R0305","title":"a volume's class or size does not change",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"field","type":{"base":"string"},"required":true}],
	 "message":"{volume}: its {field} does not change in this release",
	 "help":"keep the {field}; growing a volume and changing its class are not built"},
	{"code":"R0306","title":"a workload attaches pinned volumes on two nodes",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"volume","type":{"base":"string"},"required":true},
	          {"name":"node","type":{"base":"string"},"required":true},{"name":"other","type":{"base":"string"},"required":true},
	          {"name":"other_node","type":{"base":"string"},"required":true}],
	 "message":"{workload} attaches pinned volume {volume} on node {node} and pinned volume {other} on node {other_node}; it can run on only one node",
	 "help":"attach volumes that are on one node, or split {workload} in two"},
	{"code":"R0307","title":"the volume has no good backup newer than one period",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"target","type":{"base":"string"},"required":true},
	          {"name":"newest","type":{"base":"string"},"required":true},{"name":"age","type":{"base":"string"},"required":true},
	          {"name":"period","type":{"base":"string"},"required":true},{"name":"failures","type":{"base":"int"}},{"name":"line","type":{"base":"string"}}],
	 "message":"the newest good backup of {volume} at {target} was made {newest}, {age} ago, and it is backed up every {period}\n{failures} runs in a row failed\nthe node said: {line}",
	 "help":"see why the runs fail: the node's line, the target's reach and its credential; the diagnosis ends at the next good backup"},
	{"code":"R0308","title":"the volume's newest backup was written by another store",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"store","type":{"base":"string"},"required":true},
	          {"name":"newest","type":{"base":"string"},"required":true}],
	 "message":"the newest backup of {volume} at the target was written by store {store}, at {newest}, and this store does not carry on from it; no backup is sent",
	 "help":"if this store replaces store {store}, run nextgen backup continue, whose plan names every volume it lets write; if both run, give this store another target"},
	{"code":"R0309","title":"the volume is already made",
	 "facts":[{"name":"volume","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true}],
	 "message":"{volume} is already made on node {node}; from_backup is read only when a node first makes a volume",
	 "help":"remove from_backup, or run nextgen volume replace --empty, which acknowledges the data lost, in the same changeset"}]`

// ACMEDirectory is a certificate provider's default directory: the ACME CA's production one.
const ACMEDirectory = "https://acme-v02.api.letsencrypt.org/directory"

// routeDiagnoses are the route's declarations. In this release plan raises each one and refuses
// the route; none is opened on a live route yet.
const routeDiagnoses = `[
	{"code":"R0201","title":"no declared domain covers the host",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true},
	          {"name":"domains","type":{"base":"list","elem":{"base":"string"}}}],
	 "message":"no declared domain covers {host}\nthe declared domains: {domains}",
	 "help":"in order: declare the domain, a domain object for {domain} in the root tenant; or set certificate: cluster, the cluster's own authority, trusted only where its root is installed; or set certificate: supplied, with a certificate you keep in a secret"},
	{"code":"R0202","title":"the host is not one label below its domain",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true},
	          {"name":"instead","type":{"base":"string"}}],
	 "message":"{host} is more than one label below {domain}, so the shared certificate, which names {domain} and *.{domain}, does not cover it",
	 "help":"use a host one label below {domain}, such as {instead}, or declare a domain for the labels above it; certificate: own will cover it once built"},
	{"code":"R0203","title":"the host is already routed",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"other","type":{"base":"string"},"required":true}],
	 "message":"{host} is already routed by {other}",
	 "help":"a host has one route in the cluster; give this route another host, or change {other}"},
	{"code":"R0204","title":"the workload does not declare the port",
	 "facts":[{"name":"workload","type":{"base":"string"},"required":true},{"name":"port","type":{"base":"int"},"required":true},
	          {"name":"ports","type":{"base":"list","elem":{"base":"string"}}}],
	 "message":"{workload} does not declare port {port}\nit declares: {ports}",
	 "help":"add port {port} to the workload's ports, or route to a port it declares"},
	{"code":"R0205","title":"this release cannot serve the route's who or where",
	 "facts":[{"name":"setting","type":{"base":"string"},"required":true},{"name":"value","type":{"base":"string"},"required":true},
	          {"name":"ability","type":{"base":"string"},"required":true},{"name":"fix","type":{"base":"string"}}],
	 "message":"{setting} {value} needs {ability}, which this release does not have; nothing is served with less than the route declares",
	 "help":"{fix}"},
	{"code":"R0206","title":"no gateway serves the route",
	 "facts":[{"name":"tenant","type":{"base":"string"},"required":true},{"name":"gateway","type":{"base":"string"}}],
	 "message":"no gateway serves it in tenant {tenant}\nit names {gateway}, which is not a gateway in the root tenant",
	 "help":"name a gateway in the route's gateway field, or set the tenant's gateway field to give its routes a default"},
	{"code":"R0207","title":"this release cannot give the route the certificate it asks for",
	 "facts":[{"name":"value","type":{"base":"string"},"required":true},{"name":"ability","type":{"base":"string"},"required":true}],
	 "message":"certificate {value} needs {ability}, which this release does not have; a route is never served without TLS",
	 "help":"use certificate: shared, the domain's wildcard"},
	{"code":"R0208","title":"the route's domain obtains no certificates",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true},
	          {"name":"object","type":{"base":"string"},"required":true}],
	 "message":"{host} is under domain {domain}, which obtains no certificates (domain {object} has certificates: none)",
	 "help":"set certificates: dns-challenge on domain {object}, with a DNS method and its credential"},
	{"code":"R0209","title":"the host is a gateway's sign-in host",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"gateway","type":{"base":"string"},"required":true}],
	 "message":"{host} is gateway {gateway}'s sign-in host",
	 "help":"give the route another host; the gateway serves only the provider's callback at its sign-in host"},
	{"code":"R0210","title":"a route's groups need an identity provider, and none is declared",
	 "facts":[{"name":"tenant","type":{"base":"string"}}],
	 "message":"groups are read from an identity provider, and none is declared: the cluster's own sign-in knows no groups",
	 "help":"declare an identity_provider in the root tenant, with its issuer, client ID and client secret, or remove groups: with no provider, who signed-in admits each person the cluster's own sign-in admits"},
	{"code":"R0211","title":"the route's gateway has no sign-in host",
	 "facts":[{"name":"gateway","type":{"base":"string"},"required":true},{"name":"instead","type":{"base":"string"}},
	          {"name":"callback","type":{"base":"string"}}],
	 "message":"gateway {gateway} has no sign-in host",
	 "help":"set sign_in_host on gateway {gateway}, such as {instead}, and register {callback} at the provider"},
	{"code":"R0212","title":"the gateway's node does not support sign-in",
	 "facts":[{"name":"route","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true},
	          {"name":"gateway","type":{"base":"string"},"required":true}],
	 "message":"route {route} is not served: node {node}, which serves gateway {gateway}, does not support sign-in yet, so the route is not sent to it",
	 "help":"run an agent on node {node} whose gateway enforces sign-in; the route is sent once the node's agent says it does. It is never served as public meanwhile"},
	{"code":"R0213","title":"the route's DNS name already holds a record the cluster did not write",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"holds","type":{"base":"string"},"required":true},
	          {"name":"want","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true}],
	 "message":"{host} holds {holds} in the zone, a record the cluster did not write; it is left alone, and the route's record ({want}) is not written",
	 "help":"if {host} should point at the gateway, delete that record at the DNS host, or delete the route; the cluster then writes its own at its next check, within two minutes. Domain {domain} never changes or removes a record it did not write"},
	{"code":"R0214","title":"only the root tenant may route a domain's apex",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true},
	          {"name":"tenant","type":{"base":"string"},"required":true}],
	 "message":"{host} is the apex of domain {domain}, whose records half writes the cluster's DNS records; a route in tenant {tenant} may not claim it",
	 "help":"put the route in the root tenant, or use a host one label below {domain}"},
	{"code":"R0215","title":"certificate cluster outside the cluster's own domain",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true}],
	 "message":"{host} is not under {domain}, the cluster's own domain, and the cluster authority's root vouches only for names under it",
	 "help":"move the route under {domain}, or declare a domain for {host} with its DNS method and drop the certificate line"},
	{"code":"R0216","title":"certificate shared under the cluster's own domain",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true}],
	 "message":"{host} is under {domain}, whose certificates come from the cluster authority, and the route says certificate: shared",
	 "help":"add certificate: \"cluster\" to the route; it says that a browser warns until the cluster's root is trusted"},
	{"code":"R0217","title":"the host is under a name given to another tenant",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"suffix","type":{"base":"string"},"required":true},
	          {"name":"tenant","type":{"base":"string"},"required":true}],
	 "message":"{host} is under {suffix}, which is given to tenant {tenant}",
	 "help":"route {host} from tenant {tenant} or a tenant below it, or choose a host outside {suffix}"},
	{"code":"R0218","title":"the tenant routes outside the names given to it",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"tenant","type":{"base":"string"},"required":true},
	          {"name":"suffixes","type":{"base":"list","elem":{"base":"string"}},"required":true}],
	 "message":"tenant {tenant} may route only under the names given to it, and {host} is under none of them\nthe names: {suffixes}",
	 "help":"choose a host under one of the names, or ask whoever writes tenant {tenant}'s object in its parent to give it another"}]`

// gatewayDiagnoses are the gateway kind's. Plan raises each one and refuses the change.
const gatewayDiagnoses = `[
	{"code":"R0701","title":"the sign-in host is not under a declared domain",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"instead","type":{"base":"string"}}],
	 "message":"sign-in host {host} is not one label below a declared domain that obtains certificates",
	 "help":"use a host such as {instead}"},
	{"code":"R0702","title":"the sign-in host is already routed",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"other","type":{"base":"string"},"required":true}],
	 "message":"{host} is already routed by {other}",
	 "help":"choose another sign-in host, or change {other}"},
	{"code":"R0703","title":"the sign-in host's DNS name already holds a record the cluster did not write",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"holds","type":{"base":"string"},"required":true},
	          {"name":"want","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true}],
	 "message":"{host} already answers {holds} at the zone's servers, a record the cluster did not write; it is left alone, and the sign-in host's record ({want}) is not written",
	 "help":"if {host} should point at the gateway, delete that record at the DNS host, or delete the route; the cluster then writes its own at its next check, within two minutes. Domain {domain} never changes or removes a record it did not write"},
	{"code":"R0214","title":"only the root tenant may route a domain's apex",
	 "facts":[{"name":"host","type":{"base":"string"},"required":true},{"name":"domain","type":{"base":"string"},"required":true},
	          {"name":"tenant","type":{"base":"string"},"required":true}],
	 "message":"{host} is the apex of domain {domain}, whose records half writes the cluster's DNS records; a route in tenant {tenant} may not claim it",
	 "help":"put the route in the root tenant, or use a host one label below {domain}"},
	{"code":"R0704","title":"the gateway's address is not on its node",
	 "facts":[{"name":"gateway","type":{"base":"string"},"required":true},{"name":"node","type":{"base":"string"},"required":true},
	          {"name":"address","type":{"base":"string"},"required":true},{"name":"addresses","type":{"base":"list","elem":{"base":"string"}}}],
	 "message":"gateway {gateway} is declared at {address}, which node {node} does not hold, so nothing is served there\nthe node holds: {addresses}",
	 "help":"set the gateway's address to one node {node} holds; a machine whose address changed serves nothing until the gateway is changed"}]`

// tenantDiagnoses are the tenant kind's (plans/two-tenants.md, G3): plan raises each one and
// refuses the change to the tenant object.
const tenantDiagnoses = `[
	{"code":"R0219","title":"the tenant's name is not inside a name given to its parent",
	 "facts":[{"name":"suffix","type":{"base":"string"},"required":true},{"name":"tenant","type":{"base":"string"},"required":true},
	          {"name":"parent","type":{"base":"string"},"required":true},{"name":"given","type":{"base":"list","elem":{"base":"string"}}}],
	 "message":"{suffix} is not under a name given to tenant {parent}, the parent of tenant {tenant}\nthe names given to {parent}: {given}",
	 "help":"give tenant {tenant} a name under one given to {parent}, or give {parent} the name first"},
	{"code":"R0220","title":"another tenant's route is under the name",
	 "facts":[{"name":"suffix","type":{"base":"string"},"required":true},{"name":"route","type":{"base":"string"},"required":true},
	          {"name":"tenant","type":{"base":"string"},"required":true}],
	 "message":"route {route} of tenant {tenant} is live under {suffix}",
	 "help":"move or delete route {route} first, or give a narrower name"}]`

// backupTargetDiagnoses are the backup target's (plans/lose-the-machine.md). Plan raises R0902
// and R0903 and refuses the change; R0904 is a refused delete (L2); R0901 is opened by
// controller:backups once it runs (L1).
const backupTargetDiagnoses = `[
	{"code":"R0901","title":"the store's own backup at the target is too old",
	 "facts":[{"name":"target","type":{"base":"string"},"required":true},{"name":"newest","type":{"base":"string"},"required":true},
	          {"name":"age","type":{"base":"string"},"required":true},{"name":"period","type":{"base":"string"},"required":true},{"name":"error","type":{"base":"string"}}],
	 "message":"the store's own newest backup at {target} was made {newest}, {age} ago, and the timer runs every {period}\nthe last run said: {error}",
	 "help":"see the backup timer's unit on the control plane's machine, and whether the target answers; the diagnosis ends at the next backup the target lists"},
	{"code":"R0902","title":"a cluster has one backup target, named default",
	 "facts":[{"name":"name","type":{"base":"string"},"required":true}],
	 "message":"a cluster has one backup target in this release, named default, and this one is named {name}",
	 "help":"name it default, or change the target named default"},
	{"code":"R0903","title":"the backup target's address is not https",
	 "facts":[{"name":"address","type":{"base":"string"},"required":true}],
	 "message":"{address} is not an https address; backups and their credential go only over TLS",
	 "help":"give the address as https://HOST[:PORT][/PATH]; for a target with a private certificate, put its authority in ca"},
	{"code":"R0904","title":"volumes are backed up to the target",
	 "facts":[{"name":"count","type":{"base":"int"},"required":true},{"name":"volumes","type":{"base":"list","elem":{"base":"string"}},"required":true}],
	 "message":"{count} volumes are backed up to the target, which this change deletes\nthe volumes: {volumes}",
	 "help":"set backup: off on each volume first, or keep the target; the backups already made stay at the target either way"}]`

// CodeBackupNow refuses `nextgen backup now` at once (plans/release-13.md, decisions 10 to 12,
// [backup-now]): BackupNowRefused, with the volume and one of the BackupNow reasons. It is not
// a diagnosis and not in the seed: an ask changes no object, so nothing is stored. Slice N
// raises it; until then nothing does.
const CodeBackupNow = "P0526"

// BackupNowRefused and its reasons are P0526's words.
const (
	BackupNowRefused   = "a backup of %s cannot be taken now: %s"
	BackupNowHeld      = "every workload that mounts it is held (%s)"
	BackupNowOff       = "its backup is off"
	BackupNowNoTarget  = "there is no backup target"
	BackupNowNotMade   = "no node has made it yet"
	BackupNowRestoring = "it is being made from a backup"
	BackupNowR0308     = "R0308 is open on it"
)

// identityProviderDiagnoses are the identity provider kind's. Plan raises R0605 and refuses
// the change. controller:sign-in opens R0601 to R0604 on the object when it cannot read the
// provider's own description or keys, or they are not what sign-in at the gateway needs;
// state says what the gateways do meanwhile.
const identityProviderDiagnoses = `[
	{"code":"R0601","title":"the provider's description cannot be read",
	 "facts":[{"name":"provider","type":{"base":"string"},"required":true},{"name":"url","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"},"required":true},{"name":"state","type":{"base":"string"}}],
	 "message":"identity provider {provider}: {url} could not be read: {error}\n{state}",
	 "help":"check the issuer, that the control plane can reach it, and ca if its certificate is not public; it is read again after 1 min, doubling to 1 h, and at once when the object changes"},
	{"code":"R0602","title":"the provider names another issuer",
	 "facts":[{"name":"provider","type":{"base":"string"},"required":true},{"name":"found","type":{"base":"string"},"required":true},
	          {"name":"declared","type":{"base":"string"},"required":true},{"name":"state","type":{"base":"string"}}],
	 "message":"identity provider {provider}: it says its issuer is {found}, and {declared} is declared\n{state}",
	 "help":"set issuer to exactly {found}, if that is the provider you mean"},
	{"code":"R0603","title":"the provider does not offer what sign-in needs",
	 "facts":[{"name":"provider","type":{"base":"string"},"required":true},{"name":"missing","type":{"base":"string"},"required":true},
	          {"name":"state","type":{"base":"string"}}],
	 "message":"identity provider {provider}: it does not offer {missing}, which sign-in at the gateway needs\n{state}",
	 "help":"nothing is served with less; change the provider's settings for this client, or use a provider that offers it"},
	{"code":"R0604","title":"the provider's signing keys cannot be read",
	 "facts":[{"name":"provider","type":{"base":"string"},"required":true},{"name":"url","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"},"required":true},{"name":"state","type":{"base":"string"}}],
	 "message":"identity provider {provider}: its keys at {url} could not be read, or none is a public signing key: {error}\n{state}",
	 "help":"check the provider's key set; it is read again after 1 min, doubling to 1 h, and at once when the object changes"},
	{"code":"R0606","title":"the sign-in key's name holds a secret the control plane did not make",
	 "facts":[{"name":"provider","type":{"base":"string"},"required":true},{"name":"secret","type":{"base":"string"},"required":true},
	          {"name":"writer","type":{"base":"string"},"required":true},{"name":"versions","type":{"base":"string"},"required":true},
	          {"name":"state","type":{"base":"string"}}],
	 "message":"identity provider {provider}: secret {secret} in the root tenant was made by {writer}, not by the control plane, so it is not used: a key someone chose could open every sign-in\n{state}",
	 "help":"destroy each version that still has a value ({versions}): nextgen secret destroy {secret} --version N --tenant root. The control plane then makes its own key in the next version; no other change is needed"},
	{"code":"R0605","title":"the cluster already has an identity provider",
	 "facts":[{"name":"other","type":{"base":"string"},"required":true}],
	 "message":"{other} is already the cluster's identity provider; choosing between providers at sign-in is not built",
	 "help":"change {other} instead"}]`

// domainDiagnoses are the domain kind's. Plan raises R0403 to R0409 at plan time; the
// certificates controller opens R0401 and R0402 on the domain; controller:records opens R0410 and R0411.
const domainDiagnoses = `[
	{"code":"R0401","title":"the domain's DNS self-check failed",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"method","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"},"required":true},{"name":"days_left","type":{"base":"string"},"required":true}],
	 "message":"domain {domain}: the DNS self-check through {method} failed: {error}\ncertificate: {days_left}",
	 "help":"check the domain's dns_server, dns_key_name and credential; nextgen domain check {domain} says what each DNS host needs. The self-check runs again every minute"},
	{"code":"R0402","title":"the domain's certificate was not issued",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"directory","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"},"required":true},{"name":"days_left","type":{"base":"string"},"required":true}],
	 "message":"domain {domain}: the order for *.{domain} at {directory} failed: {error}\ncertificate: {days_left}",
	 "help":"the order is placed again after a backoff; a failed authorization counts against the issuer's rate limits"},
	{"code":"R0403","title":"this release cannot do what the domain asks",
	 "facts":[{"name":"setting","type":{"base":"string"},"required":true},{"name":"value","type":{"base":"string"},"required":true},
	          {"name":"ability","type":{"base":"string"},"required":true}],
	 "message":"{setting} {value} needs {ability}, which this release does not have",
	 "help":"set {setting} to none"},
	{"code":"R0404","title":"a half of the domain has no DNS method or credential",
	 "facts":[{"name":"half","type":{"base":"string"},"required":true},{"name":"missing","type":{"base":"string"},"required":true}],
	 "message":"{half} needs a DNS method and a credential, and has no {missing}",
	 "help":"set dns and credential, which both halves share, or {half}_dns and {half}_credential"},
	{"code":"R0405","title":"RFC 2136 needs a server and a key name",
	 "facts":[{"name":"missing","type":{"base":"string"},"required":true}],
	 "message":"dns rfc2136 needs dns_server (the primary's host:port) and dns_key_name (the TSIG key's name); {missing} is empty",
	 "help":"set {missing}; the credential holds the TSIG secret, base64, as nextgen secret set reads it"},
	{"code":"R0406","title":"the domain is already declared",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"other","type":{"base":"string"},"required":true}],
	 "message":"{domain} is already declared by domain {other}",
	 "help":"a domain is declared once; change domain {other} instead"},
	{"code":"R0407","title":"routes still fall under the domain",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"routes","type":{"base":"string"},"required":true}],
	 "message":"domain {domain} cannot be deleted: no other declared domain covers {routes}",
	 "help":"delete those routes first, or declare a domain that covers them, in the same changeset or before"},
	{"code":"R0408","title":"the change leaves routes with no certificate",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"routes","type":{"base":"string"},"required":true}],
	 "message":"this change to domain {domain} leaves {routes} with no certificate: no declared domain's certificate names them after it",
	 "help":"change or delete those routes first, or declare a domain that covers them, in the same changeset or before"},
	{"code":"R0409","title":"routes would wait for a certificate not yet issued",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"routes","type":{"base":"string"},"required":true},
	          {"name":"other","type":{"base":"string"},"required":true}],
	 "message":"this change to domain {domain} cannot be made yet: {routes} would move to domain {other}'s certificate, which is not issued, and would not be served until it is",
	 "help":"declare domain {other} first and wait until nextgen get certificate shows its certificate issued; then delete or change domain {domain}"},
	{"code":"R0410","title":"the domain's records half failed its DNS self-check",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"method","type":{"base":"string"},"required":true},
	          {"name":"error","type":{"base":"string"},"required":true}],
	 "message":"domain {domain}: the records half's self-check through {method} failed: {error}; no route record is written or removed until it passes",
	 "help":"the records half writes A and AAAA records: give its credential that right (BIND: grant KEY zonesub TXT A AAAA); nextgen domain check {domain} says what each DNS host needs. The self-check runs again after a backoff"},
	{"code":"R0411","title":"records this cluster wrote that no route in this store wants",
	 "facts":[{"name":"domain","type":{"base":"string"},"required":true},{"name":"records","type":{"base":"string"},"required":true}],
	 "message":"domain {domain}: {records}: written by this cluster, wanted by no route in this store: the store may have been restored from before the route was made, or another control plane restored from the same backup may serve it; they are left exactly as they are",
	 "help":"if no control plane serves them, put each, as written here (HOST TYPE VALUE), in the domain's remove_records and apply: the plan lists them, and the cluster then removes each with its ownership record. If another control plane serves them, stop it or leave them"}]`

// memoryFloor is the seed's memory minimum: the release's measured floor (decision 1 of
// plans/stage4.md). Below it, plan refuses the field.
var memoryFloor = fmt.Sprint(release.MemoryFloor)

// seedDefs compiles the seed's kinds without identities: the kind that describes kinds first,
// then the rest through the same code that checks a tenant's kind. It panics on a bug in the
// seed.
func seedDefs() []KindRev {
	out := []KindRev{kindKind()}
	for _, k := range seedKinds {
		kr, rej := compile(json.RawMessage(k.def), nil, true)
		if len(rej) > 0 {
			panic(fmt.Sprintf("the seed's kind %s does not check: %v", k.name, rej))
		}
		kr.Name = k.name
		out = append(out, kr)
	}
	byName := map[string]KindRev{}
	for _, kr := range out {
		byName[kr.Name] = kr
	}
	for _, kr := range out {
		for _, c := range kr.Copies {
			src, field, _ := strings.Cut(c, ".")
			sf, ok1 := byName[src].FieldByName(field)
			df, ok2 := kr.FieldByName(field)
			if !ok1 || !ok2 || !SameShape(sf.Type, df.Type) || df.Required {
				panic(fmt.Sprintf("the seed's kind %s copies %s, but has no optional field of the same name and type", kr.Name, c))
			}
		}
	}
	return out
}

// Seed builds what the bootstrap entry writes: ten kind objects in the root tenant, each with
// kind revision 1, the root tenant object, and an actor for the release and for each
// controller. Its writer is the release's actor.
func Seed(gen rev.Gen) SeedSet {
	s := SeedSet{Gen: gen, Writer: ident.New(), Root: ident.New()}
	byName := map[string]*KindRev{}
	for _, kr := range seedDefs() {
		kr.ID, kr.Kind, kr.Tenant = ident.New(), ident.New(), s.Root
		s.KindRevs = append(s.KindRevs, kr)
	}
	for i := range s.KindRevs {
		byName[s.KindRevs[i].Name] = &s.KindRevs[i]
	}
	for _, kr := range s.KindRevs {
		s.Objects = append(s.Objects, SeedObject{
			KindRev: byName["kind"].ID, ID: kr.Kind, Tenant: s.Root, Name: kr.Name, Fields: kr.ObjectValues(*byName["kind"]),
		})
	}
	tenant := byName["tenant"]
	root, rej := Validate(*tenant, nil)
	if len(rej) > 0 {
		panic(fmt.Sprintf("the root tenant does not check: %v", rej))
	}
	s.Objects = append(s.Objects, SeedObject{KindRev: tenant.ID, ID: s.Root, Tenant: s.Root, Name: RootTenant, Fields: root})
	actor := byName["actor"]
	add := func(id ident.ID, display, typ string) {
		vals, rej := Validate(*actor, map[string]json.RawMessage{"display": jsonString(display), "type": jsonString(typ)})
		if len(rej) > 0 {
			panic(fmt.Sprintf("the seed's actor %s does not check: %v", display, rej))
		}
		s.Objects = append(s.Objects, SeedObject{KindRev: actor.ID, ID: id, Tenant: s.Root, Name: id.String(), Fields: vals})
	}
	add(s.Writer, ReleaseActor, ActorRelease)
	for _, c := range Controllers {
		add(ident.New(), c, ActorController)
	}
	// One declaration per controller, in the root tenant (controllers.go).
	ctl := byName["controller"]
	for _, d := range SeedDeclarations() {
		vals, rej := Validate(*ctl, d.Fields())
		if len(rej) > 0 {
			panic(fmt.Sprintf("the seed's declaration of controller %s does not check: %v", d.Name, rej))
		}
		s.Objects = append(s.Objects, SeedObject{KindRev: ctl.ID, ID: ident.New(), Tenant: s.Root, Name: d.Name, Fields: vals})
	}
	return s
}

// Kind returns the seed's kind revision named name, from s.
func (s SeedSet) Kind(name string) (KindRev, bool) {
	for _, kr := range s.KindRevs {
		if kr.Name == name {
			return kr, true
		}
	}
	return KindRev{}, false
}

// KindRevByID returns the seed's kind revision with identity id, from s.
func (s SeedSet) KindRevByID(id ident.ID) (KindRev, bool) {
	for _, kr := range s.KindRevs {
		if kr.ID == id {
			return kr, true
		}
	}
	return KindRev{}, false
}

func jsonString(v string) json.RawMessage {
	b, _ := json.Marshal(v)
	return b
}

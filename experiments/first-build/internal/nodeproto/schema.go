// Package nodeproto is the node protocol: every message, defined once as Go types, and the
// frames that carry them. The control plane, the fake node and the node agent import this one
// package, so a field renamed on one side breaks the build on the other.
//
// This file holds every message and nothing else. The JSON tag on each field is its name on
// the wire. Check enforces four rules on this file's types, and SchemaHash names it.
package nodeproto

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// SessionNo is a session number: the recovery generation, the leader's Raft term and a
// counter, compared in that order and shown as "1.5.3".
type SessionNo struct {
	Gen  rev.Gen `json:"gen"`
	Term uint64  `json:"term"`
	N    uint64  `json:"n"`
}

// Msg is the frame union: exactly one field is set.
type Msg struct {
	Hello   *Hello   `json:"hello,omitempty"`
	Welcome *Welcome `json:"welcome,omitempty"`
	Refused *Refused `json:"refused,omitempty"`
	Assign  *Assign  `json:"assign,omitempty"`
	Report  *Report  `json:"report,omitempty"`
	Ack     *Ack     `json:"ack,omitempty"`
	Ping    *Ping    `json:"ping,omitempty"`
	// Version 11 (plans/home-cluster.md, 1.1): the control plane asks for an execution's
	// output, and the node answers in parts. Neither is sent on a session of an earlier version.
	OutputRequest *OutputRequest `json:"output_request,omitempty"`
	Output        *Output        `json:"output,omitempty"`
	// Version 15 (plans/release-11.md, decision 9): the node asks for a declared file's content
	// it does not hold, and the control plane answers. Neither is sent on a session of an
	// earlier version.
	FileRequest *FileRequest `json:"file_request,omitempty"`
	FileContent *FileContent `json:"file_content,omitempty"`
}

// Hello is the agent's first frame on a connection.
type Hello struct {
	Node        string      `json:"node"`
	Incarnation ident.ID    `json:"incarnation"`
	Agent       string      `json:"agent"` // version
	Capability  int         `json:"capability"`
	Schema      string      `json:"schema"` // "sha256:..."
	Inventory   []Execution `json:"inventory"`
	// The protocol versions the agent speaks, and its release. An agent from before
	// version ranges sends none of the three; zeros read as version 1 of release 1 (Negotiate).
	// They are read before the schema check, so they keep these names and types in every
	// version.
	ProtocolMin int `json:"protocol_min"`
	ProtocolMax int `json:"protocol_max"`
	Release     int `json:"release"`
	// Run is new for each agent process. A second live process with the session's
	// incarnation and another run is refused S0108; the same run reconnecting replaces the
	// connection.
	Run ident.ID `json:"run"`
	// Key is the node's P-384 public key, made on the node (EncodeKey). Proof signs
	// the upgrade's nonce with it, with the node, incarnation, run and key (ProofMessage).
	Key   string `json:"key"`
	Proof string `json:"proof"`
	// Classes are the isolation classes the node runs ("sandbox"); Runtime is its runtime's
	// version ("runsc release-20261130.0", or "fake").
	Classes []string `json:"classes"`
	Runtime string   `json:"runtime"`
	// Boot identifies the node's operating-system boot (version 5): on Linux, the UUID in
	// /proc/sys/kernel/random/boot_id. A boot other than the one recorded for the incarnation
	// says the node restarted, so the executions it lacks are gone, not failed. Zero: not known.
	Boot ident.ID `json:"boot"`
	// MeshKey and MeshEndpoint are what the node publishes for the path between nodes
	// (version 16; plans/release-12.md, decisions 5 to 7): its WireGuard public key in base64,
	// and its endpoint, ":PORT" or "ADDR:PORT". A key is the agent's promise to enforce the
	// path; an agent at 16 that sends none is a node with no path. With no address in the
	// endpoint the control plane takes the source address of the agent's connection. They are
	// sent at the Hello only, and a change takes effect at the next session. ProofMessage does
	// not cover them: they travel on a connection only the node key's holder opened. An agent
	// below 16 sends neither, so its Hello is what it was (PathSince).
	MeshKey      *string `json:"mesh_key,omitempty"`
	MeshEndpoint *string `json:"mesh_endpoint,omitempty"`
}

// Welcome opens the session.
type Welcome struct {
	Session        SessionNo `json:"session"`
	PingMs         int64     `json:"ping_ms"`
	SilenceMs      int64     `json:"silence_ms"`   // the agent reconnects after this long without a frame
	ReconnectMs    int64     `json:"reconnect_ms"` // backoff base, doubling, full jitter
	ReconnectCapMs int64     `json:"reconnect_cap_ms"`
	Protocol       int       `json:"protocol"`        // the version chosen for this session
	ClusterVersion int       `json:"cluster_version"` // the agent takes no work if its release is above this plus one
	Prefix         string    `json:"prefix"`          // the cluster's IPv6 /48, "fdxx:xxxx:xxxx::/48"
	NodeAddress    string    `json:"node_address"`    // the node's own address, in the prefix's subnet 0
}

// Refused refuses a session; the control plane closes the connection after it.
type Refused struct {
	Code         string `json:"code"` // S0101 to S0110
	Message      string `json:"message"`
	RetryAfterMs int64  `json:"retry_after_ms"`
	StopAll      bool   `json:"stop_all"` // S0102 and S0110: stop every instance, then exit
}

// Assign is every instance the node should run, and every gateway it should serve
// (version 3).
type Assign struct {
	Session   SessionNo    `json:"session"`
	Version   uint64       `json:"version"`
	Instances []Assignment `json:"instances"`
	Gateways  []Gateway    `json:"gateways"`
	Volumes   []Volume     `json:"volumes"` // version 4
	// Certificates are the certificates and keys for the node's routes (version 6): one per
	// declared domain that has a route on one of the node's gateways and an issued certificate.
	// The key is in KeyPEM: the node holds it in memory only, and never logs or reports it.
	Certificates []Certificate `json:"certificates"`
	// SignIns says how each of the node's gateways signs people in (version 9): one entry per
	// gateway that has a sign-in host, at least one route with who signed-in, and a provider
	// whose check has passed. Its secret values are held in memory only, never logged or
	// reported. A gateway with a signed-in route and no entry here answers 503 on that route.
	SignIns []SignIn `json:"sign_ins"`
	// Peers are the nodes this node has a path to (version 16; plans/release-12.md, "Node
	// protocol 16"): one per node that a placement gives a reason to reach, when both nodes
	// speak 16 and both have published a key and an endpoint. A session below 16 is sent none,
	// so its frames are what release 11 sent (PathSince).
	Peers []Peer `json:"peers,omitempty"`
}

// Peer is one node this node has a path to (version 16): its name, the WireGuard public key and
// endpoint it published, its node address, and the addresses of its instances this node has a
// reason to reach or be reached by: those this node's instances call, those that call this
// node's instances, and those this node's gateway sends requests to. The peer's node address is
// always allowed. The agent tells that a call, a caller or a backend crosses by its address
// being one a peer allows.
type Peer struct {
	Name        string   `json:"name"`
	PublicKey   string   `json:"public_key"`
	Endpoint    string   `json:"endpoint"` // "ADDR:PORT"
	NodeAddress string   `json:"node_address"`
	Instances   []string `json:"instances"`
}

// SignIn is one gateway's sign-in (version 9; plans/c4-sign-in.md): the provider as the
// control plane last read it, the client's registration and secret, and the gateway's keys.
// It is sent only to the node of a gateway that serves a signed-in route.
type SignIn struct {
	Gateway               string      `json:"gateway"`                // Gateway.Name
	Host                  string      `json:"host"`                   // the sign-in host; the gateway serves only the callback there
	Domain                string      `json:"domain"`                 // the Assign.Certificates entry that serves Host; "" until issued
	Provider              string      `json:"provider"`               // the identity_provider object's name, for logs
	Issuer                string      `json:"issuer"`                 // as declared; an ID token's iss equals it byte for byte
	ClientID              string      `json:"client_id"`              //
	ClientSecret          string      `json:"client_secret"`          // the value
	TokenAuth             string      `json:"token_auth"`             // "basic" | "post"
	AuthorizationEndpoint string      `json:"authorization_endpoint"` //
	TokenEndpoint         string      `json:"token_endpoint"`         // on the issuer's origin
	EndSessionEndpoint    string      `json:"end_session_endpoint"`   // "" when the provider has none
	Scopes                []string    `json:"scopes"`                 // what the gateway asks for
	Algs                  []string    `json:"algs"`                   // the ID token algorithms allowed
	JWKS                  string      `json:"jwks"`                   // the provider's public keys, as a JWK Set's JSON text
	CAPEM                 string      `json:"ca_pem"`                 // one more trusted root, or ""
	NameClaim             string      `json:"name_claim"`             // "sub" | "preferred_username" | "email"
	SignedInForMs         int64       `json:"signed_in_for_ms"`       //
	Keys                  []SignInKey `json:"keys"`                   // the gateway keys, newest first; seal with the first, open with any
	// BuiltIn (version 14; plans/first-fifteen-minutes.md, decisions 4 and 6) is present when
	// the gateway signs people in itself, with no identity provider: it shows a browser a code,
	// and a token holder admits it from the command line. Absent is the mode "provider", and
	// the fields above say how. Present, the provider's fields are empty, and Host and Keys
	// serve as before. A session below version 14 is sent no entry for such a gateway, and so
	// none of its signed-in or members routes (BuiltInSince). Release 10 fills none.
	BuiltIn *BuiltInSignIn `json:"built_in,omitempty"`
}

// BuiltInSignIn is a gateway's built-in sign-in (version 14): the sign-ins admitted and not
// ended, for the gateway to check a browser's against. A code that is shown and not admitted
// is not here: the gateway derives it under its key and the control plane learns it only at
// admit.
type BuiltInSignIn struct {
	Live []LiveSignIn `json:"live"`
}

// LiveSignIn is one admitted sign-in (version 14): the sign_in object's identity, which a
// browser's sealed value names, the person it signs in, for the members check and the
// header the gateway passes on, when it ends, RFC 3339, and the code `sign-in admit` was
// given, which the gateway matches against the code it derived for a waiting browser.
type LiveSignIn struct {
	ID         ident.ID `json:"id"`
	Person     ident.ID `json:"person"`
	PersonName string   `json:"person_name"` // the actor's name, for the header and for logs
	Ends       string   `json:"ends"`
	Code       string   `json:"code"` // eight characters of derive.SignInCodeAlphabet, upper case
}

// SignInKey is one gateway key (version 9): 32 bytes derived from one version of the
// cluster's sign-in key for this gateway alone.
type SignInKey struct {
	ID  string `json:"id"`  // the sign-in-key secret's version, as text
	Key string `json:"key"` // 32 bytes, standard base64
}

// Certificate is one domain's shared certificate, *.<domain>, and its key (version 6).
type Certificate struct {
	Domain   string   `json:"domain"`    // "home.example.com": what Route.Domain names
	Names    []string `json:"names"`     // ["*.home.example.com"]: the names it is valid for
	NotAfter string   `json:"not_after"` // RFC 3339, UTC
	ChainPEM string   `json:"chain_pem"` // the leaf first, then the intermediates
	KeyPEM   string   `json:"key_pem"`   // PKCS #8, "PRIVATE KEY"
}

// Volume is one volume on the node. State "active": make it if it is not there, and keep it
// for the instances that attach it. State "aside": the volume was deleted; set its data aside
// for a later purge, and never delete it. The node keeps reporting the volume until it is
// purged.
type Volume struct {
	ID        ident.ID `json:"id"`         // names the volume's storage on the node
	Name      string   `json:"name"`       // "home/db": the tenant's path below the root, and the volume, for logs
	Class     string   `json:"class"`      // "pinned": a thick LV in the node's volume group
	SizeBytes int64    `json:"size_bytes"` // the LV's size
	State     string   `json:"state"`      // "active" | "aside"
	// Existing (version 9, the vanished-volume block): this node has reported the volume
	// made or attached since it was last fixed here, so its data exists. A node told
	// Existing that cannot find the volume's storage reports it missing (R0112) and never
	// makes it: an empty volume under the same identity would hide the loss. It is false
	// for a volume never reported, and again after `volume replace --empty` acknowledges
	// the loss; the node then makes it empty.
	Existing bool `json:"existing"`
	// Owner (version 9) is the user of the workload that mounts the volume, as
	// Assignment.User: "" for the image's own. When the node makes the volume, the directory
	// it passes in as the volume's root is owned by this user. A volume made before keeps
	// its owner: the node never changes it.
	Owner string `json:"owner"`
	// Backup (version 14; plans/lose-the-machine.md) orders one backup run of the volume: a
	// crash-consistent snapshot, sent to the repository and then let go. Absent is no run. A
	// session below version 14 is sent none (BackupSince). Release 10 fills none.
	Backup *BackupOrder `json:"backup,omitempty"`
	// Restore (version 14) orders the volume made from a backup in place of empty, before any
	// instance that attaches it starts. A session below version 14 is sent neither the volume
	// nor any instance that attaches it while a restore is ordered: its agent would ignore the
	// order and make the volume empty (BackupSince). Release 10 fills none.
	Restore *RestoreOrder `json:"restore,omitempty"`
}

// Repository is where a volume's backups are (version 14): a restic REST server, the
// credential that may write and read there and not delete, the authority of a target with a
// private certificate, and the volume's own repository key. The node holds all of it in
// memory only, and never logs or reports any of it.
type Repository struct {
	Address  string `json:"address"`  // https://HOST[:PORT]/PATH, the volume's own path at the target
	Username string `json:"username"` //
	Password string `json:"password"` // the value
	CAPEM    string `json:"ca_pem"`   // one more trusted root, or ""
	Key      string `json:"key"`      // the volume's repository key, derived from the root key
}

// BackupOrder is one backup run (version 14). Run names it in the node's report. Store is the
// identity of the store that orders it, with which the node tags the backup; Continues is an
// earlier store's identity whose backups this one carries on from, or "". KeyID names the
// root key's version the volume's key was derived from.
//
// Set (version 17; plans/release-13.md, "Node protocol 17") names the backup set the order is
// part of: the orders in one Assign with the same Set are one run at one instant, and each
// carries the lead's Run. It is nil for a volume backed up alone. It is a pointer, left out
// when nil, so an order sent to a session below 17 is byte for byte release 12's (SetSince).
// Release 13's slice T1 fills it for a session at 17 and leaves it nil below.
type BackupOrder struct {
	Run        ident.ID   `json:"run"`
	Repository Repository `json:"repository"`
	Store      string     `json:"store"`
	KeyID      string     `json:"key_id"`
	Continues  string     `json:"continues"`
	Set        *string    `json:"set,omitempty"`
}

// RestoreOrder is one restore (version 14): make the volume from the backup named Backup at
// the repository, "newest" for the newest the repository lists, in place of an empty volume.
//
// KeyID (version 15; plans/release-11.md, Part 2) names the root key's version the volume's
// key was derived from, as BackupOrder.KeyID does, so a restore that fails can say whether the
// cluster's key changed or another cluster wrote the backup. It is a pointer, left out when
// nil, so that a restore order sent to a session below 15 is byte for byte release 10's (the
// schema's rule 3 allows omitempty on a pointer). Release 11's slice B fills it for a session
// at 15 and leaves it nil below.
type RestoreOrder struct {
	Run        ident.ID   `json:"run"`
	Repository Repository `json:"repository"`
	Backup     string     `json:"backup"`
	KeyID      *string    `json:"key_id,omitempty"`
}

// Attach is one volume an instance attaches, read-write, at a path inside it.
type Attach struct {
	Volume ident.ID `json:"volume"` // one of Assign.Volumes, state active
	Path   string   `json:"path"`   // absolute and clean, not "/"
}

// Assignment is one instance at one placement generation.
type Assignment struct {
	Instance      ident.ID          `json:"instance"`
	Name          string            `json:"name"` // "api/0"
	Workload      ident.ID          `json:"workload"`
	WorkloadName  string            `json:"workload_name"` // the fake node's script is keyed by it
	Generation    int64             `json:"generation"`
	Placement     ident.ID          `json:"placement"`
	Image         string            `json:"image"`
	Command       []string          `json:"command"`
	Ports         []Port            `json:"ports"` // every declared port; each is probed
	Memory        int64             `json:"memory"`
	Env           map[string]string `json:"env"`
	Lifecycle     string            `json:"lifecycle"`
	ReadyWithinMs int64             `json:"ready_within_ms"` // live: read from the workload, not the placement
	StopGraceMs   int64             `json:"stop_grace_ms"`
	Address       string            `json:"address"`   // the instance's IPv6 address, kept across generations
	Isolation     string            `json:"isolation"` // the isolation class: "sandbox"
	Calls         []Call            `json:"calls"`     // live: the callees this instance may reach
	Volumes       []Attach          `json:"volumes"`   // attached before the process starts
	Outside       []Outside         `json:"outside"`   // live: what the instance may reach outside the cluster (version 8)
	// Secrets are the secrets the instance is given, values included (version 7). They are sent
	// only to the node that runs the instance.
	Secrets []SecretDelivery `json:"secrets"`
	// User is the user the process runs as (version 9): "" for the image's own, "UID" or
	// "UID:GID" as numbers. A name is not resolved. The process gets no capabilities beyond the
	// bundle's default. A pinned volume the node makes for this instance has its root owned by
	// this user; one made before keeps its owner.
	User string `json:"user"`
	// Files are the files the workload declares (version 12), as its placement copied them: the
	// instance runs with each of them or does not start. A session below version 12 is sent
	// none, and an instance that declares any is sent with a secret delivery that carries an
	// Error in their place, so an agent that cannot deliver them does not start it.
	Files []File `json:"files"`
	// Tenant is the instance's tenant path below the root, outermost first (version 14;
	// plans/two-tenants.md, N2): ["a"] for an instance of tenant a, empty for the root's. The
	// node places the instance's cgroup under one for each tenant on the path, so tenants share
	// the node's CPU by weight. An older agent ignores it and keeps today's layout, so it may
	// be sent to any session. The control plane fills it for a session at version 14 and above
	// (internal/session, tenant.go) and sends a session below 14 none (TenantSince).
	Tenant []string `json:"tenant,omitempty"`
	// Callers are the callers on other nodes that may reach this instance through the path
	// between nodes (version 16; plans/release-12.md, decision 9): an instance that calls this
	// workload through workload.calls, with this workload's declared ports, or a gateway's node
	// address, with the route's port. Each is on a node that is this node's peer. A session
	// below 16 is sent none (PathSince).
	Callers []Caller `json:"callers,omitempty"`
}

// Caller is one caller of an instance from another node (version 16): its address, its node's
// name, and the ports it may reach.
type Caller struct {
	Address string `json:"address"`
	Node    string `json:"node"`
	Ports   []Port `json:"ports"`
}

// File is one declared file of an instance (version 12). The node writes Content into a
// directory of the execution that only root can reach, owned by User (-1: the user the
// instance's process runs as) with permission bits Mode, and binds it read-only at Path. The
// node checks the set itself before anything of the instance is made (CheckFiles).
//
// Digest (version 15; plans/release-11.md, decision 9) names the file's content by its SHA-256
// and size, in place of Content: the node uses the content it holds of that digest in the
// instance's tenant, or asks for it (FileRequest) and checks the bytes against the digest before
// it writes anything. Absent, Content holds the bytes, as at every version before. A session
// below 15 is sent none, so its frames are what release 10 sent (FileDigestSince).
type File struct {
	Path    string      `json:"path"`
	Content []byte      `json:"content"`
	Mode    int         `json:"mode"` // 292 is 0444
	User    int64       `json:"user"`
	Digest  *FileDigest `json:"digest,omitempty"`
}

// FileDigest is a declared file's content by digest (version 15): the SHA-256 of the decoded
// bytes, as 64 lower-case hex digits, and their size.
type FileDigest struct {
	SHA256 string `json:"sha256"`
	Size   int64  `json:"size"`
}

// FileRequest asks the control plane for one declared file's content (version 15): the content
// of digest SHA256, which the instance at Generation, assigned to this node, declares. The
// control plane answers with one FileContent of the same digest, and answers only for a digest
// an instance in the node's own current assignment set uses, read in that instance's tenant.
type FileRequest struct {
	Instance   ident.ID `json:"instance"`
	Generation int64    `json:"generation"`
	SHA256     string   `json:"sha256"`
}

// FileContent is the control plane's answer to a FileRequest (version 15): the content's bytes,
// at most 512 KiB, base64 in the frame's JSON, or Error, without the bytes, saying why there
// are none, such as a digest no instance of the node uses.
type FileContent struct {
	SHA256  string `json:"sha256"`
	Content []byte `json:"content"`
	Error   string `json:"error"`
}

// SecretDelivery is one secret reference of an instance and the values it resolves to
// (version 7): one field, or with Field "" every field of the secret, at the version the
// store recorded for the instance's workload revision.
//   - Deliver "file": Path is a file holding the one field's raw bytes, or for a whole secret
//     a directory with one file per field, named as the field. The files are on a
//     memory-backed mount, read-only inside the instance, with permission bits Mode and
//     owner User (-1: the user the instance's process runs as).
//   - Deliver "environment": the one field is the variable Variable ("": named as the field);
//     each field of a whole secret is a variable named as the field.
//
// The node holds Values in memory only: never in a file on its disk, a log or a report. When
// the control plane cannot read the version, Values is empty and Error says why, without a
// value; the node does not start the instance, and reports the error as its start error.
type SecretDelivery struct {
	Secret   string        `json:"secret"`
	Version  int64         `json:"version"`
	Field    string        `json:"field"`
	Deliver  string        `json:"deliver"` // "file" | "environment"
	Path     string        `json:"path"`
	Variable string        `json:"variable"`
	Mode     int           `json:"mode"` // 256 is 0400
	User     int64         `json:"user"`
	Values   []SecretValue `json:"values"`
	Error    string        `json:"error"`
}

// SecretValue is one field's value: raw bytes, base64 in the frame's JSON.
type SecretValue struct {
	Field string `json:"field"`
	Value []byte `json:"value"`
}

// Outside is one destination outside the cluster an instance may reach (version 8), from the
// workload's outside field, checked by plan. TCP only, IPv4 only. Kind says how to read
// Destination:
//   - "name": a DNS name ("api.example.com"). The node's resolver answers it, and only
//     declared names, A records only; each answer's addresses join the instance's allow set
//     for the answer's TTL, on Port.
//   - "prefix": a canonical IPv4 prefix ("192.0.2.0/24"; an address is sent as /32).
//   - "internet": public IPv4 addresses only, on Port: never private, shared, loopback,
//     link-local, multicast or reserved ranges, nor the node's own addresses.
type Outside struct {
	Kind        string `json:"kind"`        // "name" | "prefix" | "internet"
	Destination string `json:"destination"` // the name or prefix; "internet"
	Port        int    `json:"port"`
	Protocol    string `json:"protocol"` // "tcp"
}

// Port is one declared port: a number and a protocol ("tcp").
type Port struct {
	Port     int    `json:"port"`
	Protocol string `json:"protocol"`
}

// Call is one callee an instance may reach: its workload's name (the hosts entry), its
// instance, address and declared ports.
type Call struct {
	Workload string   `json:"workload"`
	Instance ident.ID `json:"instance"`
	Address  string   `json:"address"`
	Ports    []Port   `json:"ports"`
}

// Gateway is one gateway on the node: the address it listens on (443, and 80 to redirect)
// and its routes. An agent that serves no gateways ignores it.
type Gateway struct {
	Name    string  `json:"name"`
	Class   string  `json:"class"`   // "built-in"
	Address string  `json:"address"` // an address the node holds; the agent refuses one it does not
	Reach   string  `json:"reach"`   // "private"
	Routes  []Route `json:"routes"`
}

// Route is one host the gateway serves, and where it sends requests: the port on each of the
// workload's instances that has an address.
type Route struct {
	Name     string    `json:"name"`  // "home/page": the tenant's path below the root, and the route
	Host     string    `json:"host"`  // "page.example.com"
	Who      string    `json:"who"`   // "public" | "signed-in" | "members" (version 14)
	Where    string    `json:"where"` // "private"
	Workload string    `json:"workload"`
	Port     int       `json:"port"`
	Backends []Backend `json:"backends"`
	// Domain names the Assign.Certificates entry that serves Host (version 6); "" while no
	// certificate is issued, and the gateway then serves nothing for Host: never plain HTTP.
	Domain string `json:"domain"`
	// ID is the route object's identity (version 9): what a sign-in is bound to, so a value
	// sealed for one route does not open on a later route that reuses its name or host.
	ID ident.ID `json:"id"`
	// Groups narrows a signed-in route (version 13): the gateway admits a signed-in person only
	// if the provider lists them in one of these groups. Empty admits every signed-in person.
	// A session below version 13 is not sent a route that has any, since its agent would serve
	// the route to every signed-in person (GroupsSince).
	Groups []string `json:"groups,omitempty"`
	// Members are the persons a members route admits (version 14; plans/first-fifteen-minutes.md,
	// decision 5): the actors with a grant on the route's tenant or one above it, of any role
	// but node. Empty, a members route admits no one. A session below version 14 is not sent a
	// members route, since its agent does not serve one (BuiltInSince). Release 10 fills none.
	Members []ident.ID `json:"members,omitempty"`
}

// Backend is one instance a route reaches. Ready (version 16; plans/release-12.md, decision 10)
// is set only for a backend on another node, a peer of this one: the health the control plane
// last heard from that node. A backend on this node is judged by the node's own inventory, as
// before; one on another node sent without Ready gets no request. A session below 16 is sent
// none (PathSince).
type Backend struct {
	Instance ident.ID `json:"instance"`
	Address  string   `json:"address"`
	Ready    *bool    `json:"ready,omitempty"`
}

// Report is the agent's full inventory: one entry per execution it holds.
type Report struct {
	Session       SessionNo      `json:"session"`
	Seq           uint64         `json:"seq"`
	Echo          uint64         `json:"echo"` // the last Ping tick received; 0 is the Welcome
	AssignVersion uint64         `json:"assign_version"`
	Executions    []Execution    `json:"executions"`
	Volumes       []VolumeReport `json:"volumes"` // every volume the node holds
	// Gateways is each gateway of the last Assign and whether the node serves it (version 8).
	Gateways []GatewayReport `json:"gateways"`
	// Backups are the backup and restore runs the node has from the last Assign (version 14):
	// one per run, running, done or failed, kept until the run's order is gone. Release 10
	// reads none.
	Backups []BackupRun `json:"backups,omitempty"`
}

// BackupRun is one backup or restore run on the node (version 14). For a done backup, Backup
// is the backup's identifier at the repository, TakenAt the snapshot's time (RFC 3339),
// SizeBytes what it added, and Listed how many backups of the volume the repository then
// lists. For a done restore, Backup, TakenAt and Store are the backup's that the volume was
// made from. Error says why a run failed, without any secret value.
//
// Set (version 17) is the backup set the backup was taken in, as its order named it, and nil
// for a backup taken alone. One run of a set has several volumes, so a node keys its runs by
// run and volume. An agent below 17 sends none; release 12's control plane reads none.
type BackupRun struct {
	Volume    ident.ID `json:"volume"`
	Run       ident.ID `json:"run"`
	Order     string   `json:"order"` // "backup" | "restore"
	State     string   `json:"state"` // "running" | "done" | "failed"
	Backup    string   `json:"backup"`
	TakenAt   string   `json:"taken_at"`
	SizeBytes int64    `json:"size_bytes"`
	Listed    int64    `json:"listed"`
	Store     string   `json:"store"`
	Error     string   `json:"error"`
	Set       *string  `json:"set,omitempty"`
}

// GatewayReport is one assigned gateway's state on the node (version 8): "served", or
// "refused" with the reason, such as an address the node does not hold. An agent that serves
// no gateways reports none.
type GatewayReport struct {
	Name  string `json:"name"`
	State string `json:"state"` // "served" | "refused"
	Error string `json:"error"` // why it is refused
}

// VolumeReport is one volume's state on the node: "made" (it exists, attached to no running
// instance), "attached" (a running instance has it), "missing" (the node cannot find its
// data, so the instances that attach it are not started), or "aside" (deleted, kept for a
// later purge).
type VolumeReport struct {
	Volume ident.ID `json:"volume"`
	State  string   `json:"state"`
	Error  string   `json:"error"` // why it is missing
}

// Execution is what the agent observes of one execution of an instance.
type Execution struct {
	Instance       ident.ID     `json:"instance"`
	Generation     int64        `json:"generation"`
	State          string       `json:"state"`        // "pulling" | "running" | "exited" | "failed" | "stopped"
	UpMs           int64        `json:"up_ms"`        // how long the main process has run, on the agent's clock
	Ready          bool         `json:"ready"`        // the agent's judgment: up at least MinUp and every declared port accepting
	ReadyForMs     int64        `json:"ready_for_ms"` // continuous, on the agent's clock
	EverReady      bool         `json:"ever_ready"`   // in this execution
	MaxReadyForMs  int64        `json:"max_ready_for_ms"`
	PortsAccepting []PortResult `json:"ports_accepting"` // step 8 renames this field
	Listening      []int        `json:"listening"`
	Exit           *Exit        `json:"exit"`
	MemoryLimit    int64        `json:"memory_limit"`
	MemoryPeak     int64        `json:"memory_peak"`
	PullError      string       `json:"pull_error"`
	Output         []string     `json:"output"` // the last five lines
	ImageDigest    string       `json:"image_digest"`
	Address        string       `json:"address"`
	IPv4           string       `json:"ipv4"`         // node-local, from the agent's pool
	OOMKills       int64        `json:"oom_kills"`    // children killed for memory while the main process runs
	SinceOOMMs     int64        `json:"since_oom_ms"` // since the last such kill; 0 with none
	StartError     string       `json:"start_error"`  // the sandbox did not start (R0109)
	// A volume the instance attaches is missing: the execution failed before its process ran
	// (R0112).
	VolumeMissing ident.ID `json:"volume_missing"`
	VolumeError   string   `json:"volume_error"`
	// A declared file could not be delivered: the execution failed before its process ran
	// (version 12, R0114). FilePath is the file's declared path, FileError why.
	FilePath  string `json:"file_path"`
	FileError string `json:"file_error"`
}

// PortResult is one declared port's check.
type PortResult struct {
	Port      int    `json:"port"`
	Accepting bool   `json:"accepting"`
	Error     string `json:"error"`
	// IPv4Accepting: the port accepts at the instance's IPv4 address. With Accepting false,
	// the listener is on IPv4 only (R0110).
	IPv4Accepting bool `json:"ipv4_accepting"`
}

// Exit is how an execution's main process ended.
type Exit struct {
	Code       int    `json:"code"`
	OOMKilled  bool   `json:"oom_killed"`
	Process    string `json:"process"`
	RanMs      int64  `json:"ran_ms"`
	Signal     int    `json:"signal"`      // the signal that ended the main process; 0 for none
	LostStatus bool   `json:"lost_status"` // the supervisor was lost; Code is unknown
}

// Ack acknowledges a report, with the executions it refused.
type Ack struct {
	Session SessionNo     `json:"session"`
	Seq     uint64        `json:"seq"`
	Refused []ItemRefused `json:"refused"`
}

// ItemRefused is one execution a report named that counted for nothing.
type ItemRefused struct {
	Instance ident.ID `json:"instance"`
	Code     string   `json:"code"` // E0102 | E0106
	Message  string   `json:"message"`
}

// Ping is the keepalive. A report echoes its tick.
type Ping struct {
	Tick uint64 `json:"tick"`
}

// OutputRequest asks the node for part of one execution's output (version 11): at most Size
// bytes, Size at most OutputMax. FromEnd asks for the last Size bytes the node holds. Without
// it, the read starts at Cursor, as an earlier answer's Next gave it; an empty Cursor is the
// oldest byte the node holds. The node answers with Output parts that carry the same ID, the
// last one marked Last. Nothing of the output is stored by the control plane.
type OutputRequest struct {
	ID         uint64   `json:"id"` // the control plane's number for it, on this connection
	Instance   ident.ID `json:"instance"`
	Generation int64    `json:"generation"`
	Cursor     string   `json:"cursor"` // the node's own: the control plane passes it back as it is
	FromEnd    bool     `json:"from_end"`
	Size       int64    `json:"size"`
}

// Output is one part of the node's answer to an OutputRequest (version 11). Data holds at most
// OutputPart bytes, so an answer is cut into parts that interleave with the session's other
// frames. The first part says how many bytes after the cursor the node no longer holds (Lost),
// before any data, so a reader that fell behind is told where its gap is. The last part (Last)
// also says where the read ended (Next, at most CursorMax bytes), how many bytes the node holds
// for the execution now (Held), and whether the execution has ended (Ended): an ended
// execution's output is complete. Error says why there is no output, such as an execution the
// node does not hold; such a part carries no data and is the last.
type Output struct {
	ID    uint64 `json:"id"`
	Data  []byte `json:"data"`
	Last  bool   `json:"last"`
	Next  string `json:"next"`
	Held  int64  `json:"held"`
	Lost  int64  `json:"lost"`
	Ended bool   `json:"ended"`
	Error string `json:"error"`
}

// Compare orders session numbers by generation, then term, then counter.
func (a SessionNo) Compare(b SessionNo) int {
	switch {
	case a.Gen != b.Gen:
		return cmp(uint64(a.Gen), uint64(b.Gen))
	case a.Term != b.Term:
		return cmp(a.Term, b.Term)
	}
	return cmp(a.N, b.N)
}

func cmp(a, b uint64) int {
	if a < b {
		return -1
	}
	if a > b {
		return 1
	}
	return 0
}

// String gives "1.5.3".
func (a SessionNo) String() string { return fmt.Sprintf("%d.%d.%d", a.Gen, a.Term, a.N) }

func (a SessionNo) IsZero() bool { return a == SessionNo{} }

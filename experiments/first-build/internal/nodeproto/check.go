package nodeproto

import (
	"crypto/sha256"
	"encoding"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"reflect"
	"regexp"
	"strings"
)

var (
	snake       = regexp.MustCompile(`^[a-z][a-z0-9]*(_[a-z0-9]+)*$`)
	textMarshal = reflect.TypeFor[encoding.TextMarshaler]()
	rawMessage  = reflect.TypeFor[json.RawMessage]()
)

// Schema is the schema as text: each type reached from Msg, in field order, with each field's
// wire name and type. A type that encodes itself as text (an identity) is a leaf, named by its
// Go type. SchemaHash is over this text.
func Schema() string {
	var b strings.Builder
	seen := map[reflect.Type]bool{}
	var walk func(t reflect.Type)
	walk = func(t reflect.Type) {
		if seen[t] {
			return
		}
		seen[t] = true
		fmt.Fprintf(&b, "%s {\n", t.Name())
		var next []reflect.Type
		for f := range t.Fields() {
			name, _, _ := strings.Cut(f.Tag.Get("json"), ",")
			fmt.Fprintf(&b, "  %s %s\n", name, typeName(f.Type))
			next = append(next, structsIn(f.Type)...)
		}
		b.WriteString("}\n")
		for _, n := range next {
			walk(n)
		}
	}
	walk(reflect.TypeFor[Msg]())
	return b.String()
}

// SchemaHash is "sha256:" and the hex SHA-256 of Schema. The agent sends it in Hello, and the
// control plane refuses another with S0105.
func SchemaHash() string {
	s := sha256.Sum256([]byte(Schema()))
	return "sha256:" + hex.EncodeToString(s[:])
}

func typeName(t reflect.Type) string {
	if t.Implements(textMarshal) {
		return "text(" + t.String() + ")"
	}
	switch t.Kind() {
	case reflect.Pointer:
		return "*" + typeName(t.Elem())
	case reflect.Slice:
		return "[]" + typeName(t.Elem())
	case reflect.Array:
		return fmt.Sprintf("[%d]%s", t.Len(), typeName(t.Elem()))
	case reflect.Map:
		return "map[" + typeName(t.Key()) + "]" + typeName(t.Elem())
	case reflect.Struct:
		return t.Name()
	}
	return t.Kind().String() // the encoding, not the Go name: rev.Gen is uint32
}

func structsIn(t reflect.Type) []reflect.Type {
	if t.Implements(textMarshal) {
		return nil
	}
	switch t.Kind() {
	case reflect.Pointer, reflect.Slice, reflect.Array:
		return structsIn(t.Elem())
	case reflect.Map:
		return structsIn(t.Elem())
	case reflect.Struct:
		return []reflect.Type{t}
	}
	return nil
}

// Check returns the schema's violations of the four rules. Empty is ok.
//  1. Every exported field has a JSON tag in lower snake case.
//  2. No any, interface, json.RawMessage or map[string]any. Maps are keyed by string.
//  3. No omitempty on a scalar that is not a pointer.
//  4. Msg has exactly one pointer field per message, and no two share a type.
func Check() []string {
	var out []string
	bad := func(format string, a ...any) { out = append(out, fmt.Sprintf(format, a...)) }
	seen := map[reflect.Type]bool{}
	var walk func(t reflect.Type)
	walk = func(t reflect.Type) {
		if seen[t] {
			return
		}
		seen[t] = true
		for f := range t.Fields() {
			where := t.Name() + "." + f.Name
			if !f.IsExported() {
				bad("rule 1: %s is unexported; the schema has exported fields only", where)
				continue
			}
			tag, ok := f.Tag.Lookup("json")
			name, opts, _ := strings.Cut(tag, ",")
			if !ok || !snake.MatchString(name) {
				bad("rule 1: %s has JSON name %q, want lower snake case", where, name)
			}
			checkType(where, f.Type, bad)
			if strings.Contains(","+opts+",", ",omitempty,") && isScalar(f.Type) {
				bad("rule 3: %s is a %s with omitempty; false or 0 would read as absent", where, f.Type)
			}
			for _, s := range structsIn(f.Type) {
				walk(s)
			}
		}
	}
	walk(reflect.TypeFor[Msg]())

	types := map[reflect.Type]string{}
	for f := range reflect.TypeFor[Msg]().Fields() {
		if f.Type.Kind() != reflect.Pointer || f.Type.Elem().Kind() != reflect.Struct {
			bad("rule 4: Msg.%s is a %s, want a pointer to a message", f.Name, f.Type)
			continue
		}
		if other, dup := types[f.Type]; dup {
			bad("rule 4: Msg.%s and Msg.%s carry the same message %s", other, f.Name, f.Type.Elem().Name())
		}
		types[f.Type] = f.Name
	}
	return out
}

func checkType(where string, t reflect.Type, bad func(string, ...any)) {
	switch {
	case t == rawMessage:
		bad("rule 2: %s is json.RawMessage; every field is typed", where)
		return
	case t.Implements(textMarshal):
		return
	}
	switch t.Kind() {
	case reflect.Interface:
		bad("rule 2: %s is an interface (%s); every field is typed", where, t)
	case reflect.Pointer, reflect.Slice, reflect.Array:
		checkType(where, t.Elem(), bad)
	case reflect.Map:
		if t.Key().Kind() != reflect.String {
			bad("rule 2: %s is keyed by %s; maps are keyed by string", where, t.Key())
		}
		checkType(where, t.Elem(), bad)
	case reflect.Func, reflect.Chan, reflect.Complex64, reflect.Complex128, reflect.UnsafePointer, reflect.Uintptr:
		bad("rule 2: %s is a %s, which has no place on the wire", where, t)
	}
}

func isScalar(t reflect.Type) bool {
	switch t.Kind() {
	case reflect.Bool, reflect.String, reflect.Float32, reflect.Float64,
		reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64:
		return true
	}
	return false
}

// The protocol versions this release speaks. A version is a schema: Pinned holds each
// version's schema hash, and the newest version's pin must be SchemaHash, which
// `debug protocol --check` enforces. A change to the schema is a new version: add it to
// Pinned and raise ProtocolMax, keeping the older versions the release still serves.
//
// Version 2 is stage 4's: the node key and proof, run identities, classes, addresses and
// ports as records. Version 3 is the home trial's: Assign carries the node's gateways and
// their routes. Version 4 is C1's: volumes, the volumes each instance attaches, and the
// volumes' states in reports. Version 5 adds the boot identifier to the Hello. Version 6
// adds the certificates and keys for the node's routes, and each route's domain. Version 7 is
// the secrets delivery's (Assignment.secrets). Version 8 is C5's: each instance's outside
// destinations (Assignment.outside), and the gateways a node serves or refuses
// (Report.gateways). Version 9 is C4's: how each gateway signs people in (Assign.sign_ins), and
// each route's identity (Route.id); whether a volume's data exists (Volume.existing); and the
// user an instance's process runs as (Assignment.user, Volume.owner). Version 10 is the node
// link's (plans/node-link.md, N2 and N3): the session runs over TLS beyond loopback, the hello's
// proof signs the TLS connection's channel binding under a new context string (key.go), and
// S0111 refuses a new key whose token is not newer than the recorded key's last sighting. Its
// schema is version 9's, so its hash is the same: the pin covers the schema only, not the
// proof's message or the refusal codes, and version 10 was raised and pinned by hand. Since both
// ends must sign and check the same message, no version-9 agent is served (ProtocolMin).
// Version 11 is the logs slice's (plans/home-cluster.md, 1.1): the control plane asks for an
// execution's output (OutputRequest) and the node answers in parts (Output). The control plane
// still serves a version-10 agent, whose schema is 10's pin: it sends such an agent neither
// message, and `logs` says the agent carries no output (OutputSince). An agent sends this
// binary's own schema hash, so a version-11 agent is refused S0105 by a version-10 control
// plane: install the control plane first. Version 12 is the files slice's
// (plans/home-cluster.md, 1.2): each instance's declared files (Assignment.files), and a file
// the node could not deliver (Execution.file_path, file_error). The control plane still serves
// versions 10 and 11: it sends such an agent no file, and an instance that declares any is
// sent with a secret delivery whose Error says why, which every agent since version 7 refuses
// to start (FilesSince). Version 13 is the route groups slice's (plans/home-cluster.md, 1.3):
// a signed-in route's groups (Route.groups). The control plane still serves versions 10 to 12:
// it sends such an agent no route that has groups, since that agent would admit every signed-in
// person, and logs which routes it left out (GroupsSince). Version 14 is release 10's shapes
// (plans/release-10-shapes.md), for three plans at once: a gateway's built-in sign-in
// (SignIn.built_in) and a route's members (Route.members); an instance's tenant path
// (Assignment.tenant); and a volume's backup and restore orders (Volume.backup,
// Volume.restore) and the node's runs (Report.backups). Each is a pointer or a list left out
// when empty. Release 10 declared them and filled none; two tenants' slice N2 fills the tenant
// path, for a session at 14 and above only, so a session below 14 is still sent what release 9
// sent it. The control plane still serves versions 10 to 13 (BuiltInSince, TenantSince,
// BackupSince). Version 15 is release 11's (plans/release-11.md, slice S0): a declared file by
// its digest and size (File.digest, FileDigest), a pointer left out when absent, and the node's
// fetch of a content it lacks (Msg.file_request, Msg.file_content); and a restore order's root
// key identifier (RestoreOrder.key_id), a pointer too. Release 11 declares them and fills none
// until its slices F2, F3 and B; the control plane still serves versions 10 to 14, and sends a
// session below 15 neither a digest nor a key identifier (FileDigestSince), so its frames are
// release 10's byte for byte. Nothing for a path between nodes is in it. Version 16 is release
// 12's (plans/release-12.md, slice S0): the path between nodes. The node's WireGuard key and
// endpoint in the Hello (Hello.mesh_key, Hello.mesh_endpoint), the node's peers (Assign.peers,
// Peer), an instance's callers on other nodes (Assignment.callers, Caller) and a backend's
// readiness on another node (Backend.ready). Each is a pointer or a list left out when empty.
// Release 12 declares them and fills none until its slices C and N; the control plane still
// serves versions 10 to 15, and sends a session below 16 none of them (PathSince), so its frames
// are release 11's byte for byte. There is no capability 3: a key in the Hello is the agent's
// promise to enforce the path. Version 17 is release 13's (plans/release-13.md, slice S0): a
// backup set's identifier on a backup order and on the node's report of the run
// (BackupOrder.set, BackupRun.set), each a pointer left out when nil. Release 13 declares them
// and fills none until its slice T1; the control plane still serves versions 10 to 16, and
// sends a session below 17 no set (SetSince), so its frames are release 12's byte for byte.
// Earlier versions stay pinned so their hashes are on record.
const (
	ProtocolMin = 10
	ProtocolMax = 17
)

// Pinned maps each protocol version to its schema hash.
var Pinned = map[int]string{
	1: "sha256:f9cbf36a48486b989b909c0e69eeadb2e13f1b106aff174a93f9007381d57758",
	2: "sha256:6bf1b012f2be776d5ca001313120197c5a02ce1be54961973b127f6434cb52d0",
	3: "sha256:5e7f176f04a7e10ae1d18a732cfea419e199221eeec4855937ac0f31c211bd03",
	4: "sha256:691a475efbf79edd2ad30411329e1380a64938803e8c9d9bf9ec9b484e44b641",
	5: "sha256:5bfed625bf2d1f4e1dd65a3d3626c3146074e8f08e1fa957a7e28fa1a71ed7fb",
	6: "sha256:e1095558076b4f60c74ada6d570ea11fcb88e8734b12db6ee7ca719745dd6766",
	// 7 is the schema with Assignment.secrets and without Assignment.outside; no binary spoke
	// it alone, since 8 landed in the tree first. 8 is pinned over both.
	7: "sha256:13beef37eca89fb92403336de75fb81c2f9909c341da05cf7ce1da67b0862e07",
	8: "sha256:94bf0187189b4864a2711c510caddb1594780c12ab530cf3364b4f69899f1ad3",
	// 9 is pinned over two blocks: C4's sign-in (Assign.sign_ins, Route.id), whose schema alone
	// was sha256:2b262293dbc354d09cfa948ba4c6c83af8a4bfb8d0237933cb534fbe6a9ae891 and no
	// release spoke; the vanished-volume block (Volume.existing), pinned with it as
	// sha256:946486011e53f4295788539ce6fab27a432a2f979c6ea419feabbe818d686832; and the
	// workload's user (Assignment.user, Volume.owner). No released agent spoke 9 before this pin.
	9: "sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28",
	// 10 is 9's schema with the TLS binding in the proof and S0111 (above): the same hash.
	10: "sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28",
	// 11 adds Msg.output_request and Msg.output.
	11: "sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679",
	// 12 adds Assignment.files (File), and Execution.file_path and file_error.
	12: "sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b",
	// 13 adds Route.groups.
	13: "sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6",
	// 14 adds SignIn.built_in (BuiltInSignIn, LiveSignIn), Route.members, Assignment.tenant,
	// Volume.backup and Volume.restore (BackupOrder, RestoreOrder, Repository) and
	// Report.backups (BackupRun). LiveSignIn.code was added in place while release 10 was
	// open (plans/first-fifteen-minutes.md, slice 7); the shapes' first pin was
	// sha256:6bba94f7c0bf0003d6877cad522bb487ffc1a509331b886cd459e59c45f508aa, and no
	// released agent spoke it.
	14: "sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a",
	// 15 adds File.digest (FileDigest), Msg.file_request (FileRequest), Msg.file_content
	// (FileContent) and RestoreOrder.key_id. This is S0's first pin; release 11 is open, and the
	// supervisor pins it again at each amendment and at its close (plans/release-11.md, Part 3).
	15: "sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d",
	// 16 adds Hello.mesh_key and Hello.mesh_endpoint, Assign.peers (Peer), Assignment.callers
	// (Caller) and Backend.ready. This is release 12's S0 pin, built while release 11 is open
	// and held until it closes: if release 11's protocol 15 changes before then, 15's pin above
	// and this one are both taken again (plans/release-12.md, "Build log: S0").
	16: "sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92",
	// 17 adds BackupOrder.set and BackupRun.set. This is release 13's S0 pin; release 13 is
	// open, and a change to protocol 17 before an install takes it is pinned here again
	// (plans/release-13.md, "Build log: S0").
	17: "sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833",
}

// Newest is the newest pinned version. Stage 2's step 8 asks for a version above it.
func Newest() int {
	n := 0
	for v := range Pinned {
		n = max(n, v)
	}
	return n
}

// CheckPin says whether the schema is the newest version's pin.
func CheckPin() error {
	if got, pin := SchemaHash(), Pinned[ProtocolMax]; got != pin {
		return fmt.Errorf("the schema's hash %s is not the pin for protocol version %d, %s: a schema change is a new version; add version %d to nodeproto.Pinned with this hash and raise ProtocolMax",
			got, ProtocolMax, pin, ProtocolMax+1)
	}
	return nil
}

// Negotiate picks the session's protocol version for a Hello: the highest version both
// ranges contain. It refuses with S0106 when there is none, S0105 when the agent's schema
// hash is not the one the chosen version is pinned to (for the newest version, this
// binary's own schema), and S0107 when the agent's release is below the cluster version
// minus one. code is "" when the session may open.
func Negotiate(h *Hello, clusterVersion int) (version int, code, message string) {
	lo, hi := h.ProtocolMin, h.ProtocolMax
	rel := h.Release
	if lo == 0 && hi == 0 && rel == 0 {
		lo, hi, rel = 1, 1, 1 // an agent from before version ranges: version 1 of release 1
	}
	version = min(hi, ProtocolMax)
	if version < max(lo, ProtocolMin) {
		return 0, "S0106", fmt.Sprintf("no protocol version in common: the agent speaks %d-%d, the control plane %d-%d", lo, hi, ProtocolMin, ProtocolMax)
	}
	want := Pinned[version]
	if version == ProtocolMax {
		want = SchemaHash()
	}
	if h.Schema != want {
		return 0, "S0105", fmt.Sprintf("the agent speaks protocol schema %s, the control plane %s", h.Schema, want)
	}
	if rel < clusterVersion-1 {
		return 0, "S0107", fmt.Sprintf("the agent's release %d is below the cluster version %d minus one", rel, clusterVersion)
	}
	return version, "", ""
}

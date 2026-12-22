// Package view reads the store the way the control plane's own parts need it: a workload's
// instance, placement and outcome, a node's assignment set, a node's recorded session, and
// the view `nextgen view` prints. It reads only; controllers decide and admission writes.
package view

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Kinds are the kind revisions the control plane reads, resolved once in the root tenant.
type Kinds struct {
	Root                                                                   ident.ID
	Tenant, Workload, Instance, Placement, Outcome, NodeSession, Diagnosis kinds.KindRev
	Gateway, Route, Volume, VolumeNode, Domain, Certificate, Secret        kinds.KindRev
	IdentityProvider, ProviderMetadata                                     kinds.KindRev // sign-in at the gateway (C4)
	DNSRecord                                                              kinds.KindRev // a domain's records half
}

func LoadKinds(v store.View) (Kinds, error) {
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return Kinds{}, err
	}
	k := Kinds{Root: root.ID}
	for name, p := range map[string]*kinds.KindRev{"tenant": &k.Tenant, "workload": &k.Workload, "instance": &k.Instance,
		"placement": &k.Placement, "outcome": &k.Outcome, "node_session": &k.NodeSession, "diagnosis": &k.Diagnosis,
		"gateway": &k.Gateway, "route": &k.Route, "volume": &k.Volume, "volume_node": &k.VolumeNode,
		"domain": &k.Domain, "certificate": &k.Certificate, "secret": &k.Secret,
		"identity_provider": &k.IdentityProvider, "provider_metadata": &k.ProviderMetadata, "dns_record": &k.DNSRecord} {
		kr, err := v.Kind(root.ID, name)
		if err != nil {
			return Kinds{}, err
		}
		*p = kr
	}
	return k, nil
}

// The by-name helpers below read decision kinds' fields. A declared kind's field (a workload's,
// a tenant's) is read only through a kinds.ReadField, with the F helpers, so every such read is in
// kinds.ReleaseReads and a kind change that touches it is refused.
func byName(kr kinds.KindRev, name string) (kinds.Field, bool) {
	if kr.Class == kinds.Declared {
		panic(fmt.Sprintf("view: %s.%s read by name; a declared kind's fields are read through kinds.ReadField", kr.Name, name))
	}
	return kr.FieldByName(name)
}

func declared(kr kinds.KindRev, f kinds.ReadField) (kinds.Field, bool) {
	if kr.Name != f.Kind {
		panic(fmt.Sprintf("view: %s.%s read from kind %s", f.Kind, f.Name, kr.Name))
	}
	return kr.FieldByName(f.Name)
}

// Each reader below reports a read of a field that a controller's view left out
// (kinds.Value.Touch, declared.go): the field reads as absent, and the invocation that read it
// fails.
func str(o store.Object, f kinds.Field, ok bool) string {
	if ok {
		if v := o.Fields[f.ID]; !v.Touch() && v.Str != nil {
			return *v.Str
		}
	}
	return ""
}

func integer(o store.Object, f kinds.Field, ok bool) int64 {
	if ok {
		if v := o.Fields[f.ID]; !v.Touch() && v.Int != nil {
			return *v.Int
		}
	}
	return 0
}

func has(o store.Object, f kinds.Field, ok bool) bool {
	if !ok {
		return false
	}
	v, ok := o.Fields[f.ID]
	return ok && !v.Touch() && !v.Absent && (v.Int != nil || v.Str != nil || v.JSON != nil)
}

func decode(o store.Object, f kinds.Field, ok bool, out any) {
	if ok {
		if v := o.Fields[f.ID]; !v.Touch() && v.JSON != nil {
			json.Unmarshal(kinds.RecordsByName(f.Type, v).JSON, out) // records by sub-field name
		}
	}
}

// Str is a string, enum or reference field's value, or "".
func Str(kr kinds.KindRev, o store.Object, name string) string {
	f, ok := byName(kr, name)
	return str(o, f, ok)
}

// Int is an int or quantity field's value, or 0.
func Int(kr kinds.KindRev, o store.Object, name string) int64 {
	f, ok := byName(kr, name)
	return integer(o, f, ok)
}

// Has says whether a field holds a value.
func Has(kr kinds.KindRev, o store.Object, name string) bool {
	f, ok := byName(kr, name)
	return has(o, f, ok)
}

// JSON decodes a list or map field into out.
func JSON(kr kinds.KindRev, o store.Object, name string, out any) {
	f, ok := byName(kr, name)
	decode(o, f, ok, out)
}

// FInt, FHas and FJSON read a declared kind's field that kinds.ReleaseReads lists.
func FInt(kr kinds.KindRev, o store.Object, r kinds.ReadField) int64 {
	f, ok := declared(kr, r)
	return integer(o, f, ok)
}

// FStr reads a declared kind's string or enum field that kinds.ReleaseReads lists.
func FStr(kr kinds.KindRev, o store.Object, r kinds.ReadField) string {
	f, ok := declared(kr, r)
	return str(o, f, ok)
}

func FHas(kr kinds.KindRev, o store.Object, r kinds.ReadField) bool {
	f, ok := declared(kr, r)
	return has(o, f, ok)
}

func FJSON(kr kinds.KindRev, o store.Object, r kinds.ReadField, out any) {
	f, ok := declared(kr, r)
	decode(o, f, ok, out)
}

// Port is one element of a ports field (a list of records), by sub-field name.
type Port struct {
	Port     int    `json:"port"`
	Protocol string `json:"protocol"`
}

// Mount is one element of a mounts field: a volume, by name in the workload's tenant, and
// the path it is attached at.
type Mount struct {
	Volume string `json:"volume"`
	Path   string `json:"path"`
}

// Outside is one element of a workload's outside field: a destination and a port.
type Outside struct {
	Destination string `json:"destination"`
	Port        int    `json:"port"`
	Protocol    string `json:"protocol"`
}

// FMounts reads a workload's mounts; Mounts reads a placement's, by name.
func FMounts(kr kinds.KindRev, o store.Object) []Mount {
	ms := []Mount{}
	FJSON(kr, o, kinds.WorkloadMounts, &ms)
	return ms
}

func Mounts(kr kinds.KindRev, o store.Object) []Mount {
	ms := []Mount{}
	JSON(kr, o, "mounts", &ms)
	return ms
}

// Ports reads a ports field by name; FPorts reads a declared kind's.
func Ports(kr kinds.KindRev, o store.Object, name string) []Port {
	var ps []Port
	JSON(kr, o, name, &ps)
	return ps
}

func FPorts(kr kinds.KindRev, o store.Object, r kinds.ReadField) []Port {
	var ps []Port
	FJSON(kr, o, r, &ps)
	return ps
}

// ID is a field holding an identity as text.
func ID(kr kinds.KindRev, o store.Object, name string) ident.ID {
	id, _ := ident.Parse(Str(kr, o, name))
	return id
}

// Tenants lists every tenant, the root first, by walking tenant objects down from the root.
func Tenants(v store.View, k Kinds) ([]store.Tenant, error) {
	root, err := v.TenantByID(k.Root)
	if err != nil {
		return nil, err
	}
	out := []store.Tenant{root}
	for i := 0; i < len(out); i++ {
		var after store.Position
		for {
			objs, nextPos, err := v.List(out[i].ID, k.Tenant.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.State != store.Live || o.ID == out[i].ID {
					continue
				}
				t, err := v.Tenant(out[i].Path + "/" + o.Name)
				if err != nil {
					continue
				}
				out = append(out, t)
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return out, nil
}

// Workloads lists every workload not yet retired, in every tenant.
func Workloads(v store.View, k Kinds) ([]store.Object, error) {
	ts, err := Tenants(v, k)
	if err != nil {
		return nil, err
	}
	var out []store.Object
	for _, t := range ts {
		var after store.Position
		for {
			objs, nextPos, err := v.List(t.ID, k.Workload.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.State != store.Retired {
					out = append(out, o)
				}
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return out, nil
}

// InstanceOf is the workload's one instance (stage 2 runs one per workload), if placed yet.
func InstanceOf(v store.View, k Kinds, workload ident.ID) (store.Object, bool, error) {
	objs, err := v.Belonging(workload, k.Instance.Kind)
	if err != nil {
		return store.Object{}, false, err
	}
	for _, o := range objs {
		if o.State != store.Retired {
			return o, true, nil
		}
	}
	return store.Object{}, false, nil
}

// CurrentOutcome is the outcome of the changeset that wrote the object's current revision.
func CurrentOutcome(v store.View, k Kinds, o store.Object) (store.Object, bool, error) {
	if o.Changeset.IsZero() {
		return store.Object{}, false, nil
	}
	outs, err := v.Outcomes(o.Changeset)
	if err != nil {
		return store.Object{}, false, err
	}
	for _, x := range outs {
		if ID(k.Outcome, x, "target") == o.ID {
			return x, true, nil
		}
	}
	return store.Object{}, false, nil
}

// NodeSession is a node's recorded session: its current agent incarnation.
type NodeSession struct {
	Object      store.Object
	Incarnation ident.ID
	Replaced    []string
	Agent       string
	Key         string // the fingerprint of the incarnation's node key
	Removed     bool   // node remove ended it; the next join starts afresh
	Boot        string // the node's last boot identifier, "" when its agent sent none
	// MeshKey and MeshEndpoint are what the node's agent last published for the path between
	// nodes (release 12): its WireGuard public key in base64 and ADDR:PORT, "" when none. A
	// store before release 12 has neither field, and reads "". They are filled only by
	// WithMesh, so a controller that reads a node_session reads neither field unless its
	// declaration lists them (none does at release 12's seed).
	MeshKey      string
	MeshEndpoint string
}

func nodeSession(k Kinds, o store.Object) NodeSession {
	ns := NodeSession{Object: o, Incarnation: ID(k.NodeSession, o, "incarnation"), Agent: Str(k.NodeSession, o, "agent"),
		Key: Str(k.NodeSession, o, "key"), Removed: Str(k.NodeSession, o, "state") == "removed", Boot: Str(k.NodeSession, o, "boot")}
	JSON(k.NodeSession, o, "replaced", &ns.Replaced)
	return ns
}

// WithMesh is ns with MeshKey and MeshEndpoint read from its record. A record never written
// (the zero NodeSession) reads "" for both.
func (ns NodeSession) WithMesh(k Kinds) NodeSession {
	if ns.Object.ID.IsZero() {
		return ns
	}
	ns.MeshKey, ns.MeshEndpoint = Str(k.NodeSession, ns.Object, "mesh_key"), Str(k.NodeSession, ns.Object, "mesh_endpoint")
	return ns
}

func ReadNodeSession(v store.View, k Kinds, node string) (NodeSession, bool, error) {
	o, err := v.Object(k.Root, k.NodeSession.Kind, node)
	if errors.Is(err, store.ErrNotFound) {
		return NodeSession{}, false, nil
	}
	if err != nil {
		return NodeSession{}, false, err
	}
	return nodeSession(k, o), true, nil
}

// NodeSessions lists every node's recorded session.
func NodeSessions(v store.View, k Kinds) ([]NodeSession, error) {
	var out []NodeSession
	var after store.Position
	for {
		objs, nextPos, err := v.List(k.Root, k.NodeSession.Kind, after, 0)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			if o.State != store.Live {
				continue
			}
			out = append(out, nodeSession(k, o))
		}
		if nextPos.Done() {
			return out, nil
		}
		after = nextPos
	}
}

// Assignments is the node's assignment set: every instance placed on it, at its current
// generation, whose workload is live and not held. A retiring or held workload's instance
// leaves the set, which is how the node is told to stop it, with its stop grace.
func Assignments(v store.View, k Kinds, node string) ([]nodeproto.Assignment, error) {
	insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil, err
	}
	out := []nodeproto.Assignment{}
	for _, in := range insts {
		if in.State != store.Live || Str(k.Instance, in, "state") != "placed" {
			continue
		}
		w, err := v.ObjectByID(ID(k.Instance, in, "workload"))
		if err != nil || w.State != store.Live {
			continue
		}
		if h := FStr(k.Workload, w, kinds.WorkloadHold); h != "" && h != "none" {
			continue
		}
		p, err := v.ObjectByID(ID(k.Instance, in, "placement"))
		if err != nil {
			continue
		}
		out = append(out, assignment(v, k, w, in, p))
	}
	slices.SortFunc(out, func(a, b nodeproto.Assignment) int { return strings.Compare(a.Name, b.Name) })
	return out, nil
}

func assignment(v store.View, k Kinds, w, in, p store.Object) nodeproto.Assignment {
	a := nodeproto.Assignment{
		Instance: in.ID, Name: in.Name, Workload: w.ID, WorkloadName: w.Name,
		Generation: Int(k.Instance, in, "generation"), Placement: p.ID,
		Image: Str(k.Placement, p, "image"), Memory: Int(k.Placement, p, "memory"),
		Lifecycle: Str(k.Placement, p, "lifecycle"), Env: map[string]string{}, Command: []string{},
		ReadyWithinMs: FInt(k.Workload, w, kinds.WorkloadReadyWithin), StopGraceMs: FInt(k.Workload, w, kinds.WorkloadStopGrace),
	}
	a.User = Str(k.Placement, p, "user")
	JSON(k.Placement, p, "command", &a.Command)
	JSON(k.Placement, p, "env", &a.Env)
	a.Ports = nodePorts(Ports(k.Placement, p, "ports"))
	a.Address, a.Isolation = Str(k.Instance, in, "address"), Str(k.Placement, p, "isolation")
	a.Volumes = []nodeproto.Attach{}
	for _, m := range Mounts(k.Placement, p) {
		if vol, err := v.Object(w.Tenant, k.Volume.Kind, m.Volume); err == nil {
			a.Volumes = append(a.Volumes, nodeproto.Attach{Volume: vol.ID, Path: m.Path})
		}
	}
	// calls is live: each callee's instance, address and ports, from the workload's calls now.
	// A callee with no instance yet is left out until it has one.
	a.Calls = []nodeproto.Call{}
	var calls []string
	FJSON(k.Workload, w, kinds.WorkloadCalls, &calls)
	for _, name := range calls {
		callee, err := v.Object(w.Tenant, k.Workload.Kind, name)
		if err != nil || callee.State != store.Live {
			continue
		}
		ci, ok, err := InstanceOf(v, k, callee.ID)
		if err != nil || !ok {
			continue
		}
		a.Calls = append(a.Calls, nodeproto.Call{Workload: name, Instance: ci.ID, Address: Str(k.Instance, ci, "address"),
			Ports: nodePorts(FPorts(k.Workload, callee, kinds.WorkloadPorts))})
	}
	// The secrets the placement copied, at the versions recorded for its workload revision.
	// The values are not in the store: the session reads them from the provider as it sends.
	a.Secrets = []nodeproto.SecretDelivery{}
	refs, rec := SecretRefs(k.Placement, p)
	for _, r := range refs {
		d := nodeproto.SecretDelivery{Secret: r.Secret, Version: rec[r.Secret], Field: r.Field, Deliver: r.Deliver,
			Path: r.Path, Variable: r.Variable, User: -1, Values: []nodeproto.SecretValue{}}
		if d.Deliver == "" {
			d.Deliver = "file"
		}
		if m, err := strconv.ParseInt(r.Mode, 8, 32); err == nil {
			d.Mode = int(m)
		} else {
			d.Mode = 0o400
		}
		if r.User != nil {
			d.User = *r.User
		}
		a.Secrets = append(a.Secrets, d)
	}
	// The files the placement copied (version 12): a stored file by its digest, which the
	// session reads for an agent below protocol 15 (release 11, F2).
	a.Files = nodeFiles(Files(k.Placement, p))
	// outside is live, as plan checked it (admission.OutsideDestination); here each is only
	// sorted into its kind and canonical form.
	a.Outside = []nodeproto.Outside{}
	var outs []Outside
	FJSON(k.Workload, w, kinds.WorkloadOutside, &outs)
	for _, o := range outs {
		kind, dest := OutsideKind(o.Destination)
		if o.Protocol == "" {
			o.Protocol = "tcp"
		}
		a.Outside = append(a.Outside, nodeproto.Outside{Kind: kind, Destination: dest, Port: o.Port, Protocol: o.Protocol})
	}
	return a
}

// OutsideKind sorts a destination plan accepted: "internet", an IPv4 prefix (canonical, an
// address as /32), or a name (lower case, no trailing dot).
func OutsideKind(d string) (kind, canon string) {
	d = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(d)), ".")
	if d == "internet" {
		return "internet", d
	}
	if p, err := netip.ParsePrefix(d); err == nil {
		return "prefix", p.Masked().String()
	}
	if a, err := netip.ParseAddr(d); err == nil {
		return "prefix", netip.PrefixFrom(a, a.BitLen()).String()
	}
	return "name", d
}

func nodePorts(ps []Port) []nodeproto.Port {
	out := []nodeproto.Port{}
	for _, pt := range ps {
		if pt.Protocol == "" {
			pt.Protocol = "tcp"
		}
		out = append(out, nodeproto.Port{Port: pt.Port, Protocol: pt.Protocol})
	}
	return out
}

// Diagnoses lists a workload's diagnoses, oldest first.
func Diagnoses(v store.View, k Kinds, workload ident.ID) ([]store.Object, error) {
	objs, err := v.Belonging(workload, k.Diagnosis.Kind)
	if err != nil {
		return nil, err
	}
	slices.SortFunc(objs, func(a, b store.Object) int { return a.ID.Compare(b.ID) })
	return objs, nil
}

// OpenDiagnosis is the workload's open diagnosis, if any. There is at most one.
func OpenDiagnosis(v store.View, k Kinds, workload ident.ID) (store.Object, bool, error) {
	ds, err := Diagnoses(v, k, workload)
	if err != nil {
		return store.Object{}, false, err
	}
	for i := len(ds) - 1; i >= 0; i-- {
		if Str(k.Diagnosis, ds[i], "state") == "open" {
			return ds[i], true, nil
		}
	}
	return store.Object{}, false, nil
}

// OpenDiagnosisOf is the target's latest open diagnosis among codes: for a target on which
// two controllers each open their own codes, as the two halves of a domain do (the
// certificates half R0401 and R0402, the records half R0410), so that neither replaces or
// ends the other's.
func OpenDiagnosisOf(v store.View, k Kinds, target ident.ID, codes ...string) (store.Object, bool, error) {
	ds, err := Diagnoses(v, k, target)
	if err != nil {
		return store.Object{}, false, err
	}
	for i := len(ds) - 1; i >= 0; i-- {
		if Str(k.Diagnosis, ds[i], "state") == "open" && slices.Contains(codes, Str(k.Diagnosis, ds[i], "code")) {
			return ds[i], true, nil
		}
	}
	return store.Object{}, false, nil
}

// Facts are a diagnosis's stored facts.
func Facts(k Kinds, o store.Object) map[string]string {
	m := map[string]string{}
	JSON(k.Diagnosis, o, "facts", &m)
	return m
}

// Named gives an object's fields by name. A field that a controller's view left out is left
// out here too, and is not reported as read: a copy of the whole object reads no one field.
func Named(kr kinds.KindRev, o store.Object) map[string]kinds.Value {
	m := map[string]kinds.Value{}
	for _, f := range kr.Fields {
		if v, ok := o.Fields[f.ID]; ok && !v.Trapped() {
			m[f.Name] = kinds.RecordsByName(f.Type, v) // so values compare across kinds
		}
	}
	return m
}

// Gateways lists the gateways on node, each with its routes, by name. A route whose gateway
// field is empty is its tenant's default's. Plan refused every route this release cannot
// serve, so each one here is served as declared. A route's backends are the workload's
// instances that have an address.
func Gateways(v store.View, k Kinds, node string) ([]nodeproto.Gateway, error) {
	gws, err := store.ListAll(v, k.Root, k.Gateway.Kind)
	if err != nil {
		return nil, err
	}
	out := []nodeproto.Gateway{}
	at := map[string]int{}
	for _, g := range gws {
		if g.State != store.Live || FStr(k.Gateway, g, kinds.GatewayNode) != node {
			continue
		}
		at[g.Name] = len(out)
		out = append(out, nodeproto.Gateway{Name: g.Name, Class: FStr(k.Gateway, g, kinds.GatewayClass),
			Address: FStr(k.Gateway, g, kinds.GatewayAddress), Reach: FStr(k.Gateway, g, kinds.GatewayReach), Routes: []nodeproto.Route{}})
	}
	if len(out) == 0 {
		return out, nil
	}
	ts, err := Tenants(v, k)
	if err != nil {
		return nil, err
	}
	for _, t := range ts {
		def := "" // the tenant's default gateway, from its tenant object in its parent
		if to, err := v.Object(t.Parent, k.Tenant.Kind, t.Path[strings.LastIndex(t.Path, "/")+1:]); err == nil {
			def = FStr(k.Tenant, to, kinds.TenantGateway)
		}
		var after store.Position
		for {
			rs, nextPos, err := v.List(t.ID, k.Route.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, r := range rs {
				if r.State != store.Live {
					continue
				}
				gw := FStr(k.Route, r, kinds.RouteGateway)
				if gw == "" {
					gw = def
				}
				i, ok := at[gw]
				if !ok {
					continue
				}
				out[i].Routes = append(out[i].Routes, route(v, k, t, r))
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	for i := range out {
		slices.SortFunc(out[i].Routes, func(a, b nodeproto.Route) int { return strings.Compare(a.Host, b.Host) })
	}
	return out, nil
}

func route(v store.View, k Kinds, t store.Tenant, r store.Object) nodeproto.Route {
	to := FStr(k.Route, r, kinds.RouteTo)
	out := nodeproto.Route{Name: strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + r.Name, Host: FStr(k.Route, r, kinds.RouteHost),
		Who: FStr(k.Route, r, kinds.RouteWho), Where: FStr(k.Route, r, kinds.RouteWhere), Workload: to,
		Port: int(FInt(k.Route, r, kinds.RoutePort)), Backends: []nodeproto.Backend{}, ID: r.ID}
	FJSON(k.Route, r, kinds.RouteGroups, &out.Groups) // a route stored before release 9 has none
	out.Members = RouteMembers(v, t, out.Who)         // a members route's persons (signin.go)
	w, err := v.Object(t.ID, k.Workload.Kind, to)
	if err != nil {
		return out
	}
	if in, ok, err := InstanceOf(v, k, w.ID); err == nil && ok {
		if addr := Str(k.Instance, in, "address"); addr != "" {
			out.Backends = append(out.Backends, nodeproto.Backend{Instance: in.ID, Address: addr})
		}
	}
	return out
}

// VolumeNode is the node a pinned volume is fixed on, or "" before its first placement.
// VolumeNodeRecord is a volume's live volume_node decision, if it has one.
func VolumeNodeRecord(v store.View, k Kinds, volume ident.ID) (store.Object, bool, error) {
	recs, err := v.ByIndex(k.VolumeNode.Kind, kinds.StrValue(volume.String()))
	if err != nil {
		return store.Object{}, false, err
	}
	for _, r := range recs {
		if r.State == store.Live {
			return r, true, nil
		}
	}
	return store.Object{}, false, nil
}

func VolumeNode(v store.View, k Kinds, volume ident.ID) (string, error) {
	recs, err := v.ByIndex(k.VolumeNode.Kind, kinds.StrValue(volume.String()))
	if err != nil {
		return "", err
	}
	for _, r := range recs {
		if r.State == store.Live {
			return Str(k.VolumeNode, r, "node"), nil
		}
	}
	return "", nil
}

// NodeVolumes lists the volumes fixed on node: "active" while the volume is live or a
// retiring object still refers to it, "aside" after. A deleted volume waits for its retiring
// workload (plans/controllers.md, slice 1): the node is told to set it aside only once no
// dependency reference resolves to it, so an instance that may still have it mounted is
// stopped first. The node keeps a deleted volume's data until a later purge.
func NodeVolumes(v store.View, k Kinds, node string) ([]nodeproto.Volume, error) {
	out := []nodeproto.Volume{}
	ts, err := Tenants(v, k)
	if err != nil {
		return nil, err
	}
	for _, t := range ts {
		recs, err := store.ListAll(v, t.ID, k.VolumeNode.Kind)
		if err != nil {
			return nil, err
		}
		// A volume's owner is the user of the workload that mounts it (one only, R0302). It
		// goes with the volume, since the node may make it before any instance is assigned.
		var owners map[string]string
		for _, r := range recs {
			if r.State != store.Live || Str(k.VolumeNode, r, "node") != node {
				continue
			}
			if owners == nil {
				if owners, err = volumeOwners(v, k, t.ID); err != nil {
					return nil, err
				}
			}
			vol, err := v.ObjectByID(ID(k.VolumeNode, r, "volume"))
			if err != nil {
				continue
			}
			vkr, err := v.KindRev(vol.KindRev)
			if err != nil {
				return nil, err
			}
			state := "active"
			if vol.State != store.Live {
				state = "aside"
			}
			if vol.State == store.Retiring {
				refs, err := v.Referrers(vol.ID)
				if err != nil {
					return nil, err
				}
				if len(refs) > 0 {
					state = "active"
				}
			}
			// The data exists once this node reported the volume made or attached, unless
			// volume replace --empty came after: then the record is stale until fixed again.
			existing := Str(k.VolumeNode, r, "contents") == "existing" &&
				Int(k.VolumeNode, r, "replacement") >= FInt(vkr, vol, kinds.VolumeReplacements)
			out = append(out, nodeproto.Volume{ID: vol.ID, Name: strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + vol.Name,
				Class: FStr(vkr, vol, kinds.VolumeClass), SizeBytes: FInt(vkr, vol, kinds.VolumeSize), State: state, Existing: existing, Owner: owners[vol.Name]})
		}
	}
	slices.SortFunc(out, func(a, b nodeproto.Volume) int { return strings.Compare(a.Name+a.ID.String(), b.Name+b.ID.String()) })
	return out, nil
}

// volumeOwners maps each volume name a tenant's live workloads mount to the workload's user.
func volumeOwners(v store.View, k Kinds, t ident.ID) (map[string]string, error) {
	ws, err := store.ListAll(v, t, k.Workload.Kind)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, w := range ws {
		if w.State != store.Live {
			continue
		}
		kr, err := v.KindRev(w.KindRev)
		if err != nil {
			return nil, err
		}
		for _, m := range FMounts(kr, w) {
			out[m.Volume] = FStr(kr, w, kinds.WorkloadUser)
		}
	}
	return out, nil
}

// namesHost says whether a certificate with these names serves host: by name, or by a
// wildcard one label above it.
func namesHost(names []string, host string) bool {
	_, parent, _ := strings.Cut(host, ".")
	return slices.Contains(names, host) || (parent != "" && slices.Contains(names, "*."+parent))
}

// validAt says whether a certificate whose not-after is notAfter (RFC 3339) is still valid at
// now. One that cannot be read counts as valid: the choice then falls back to the longest
// domain, as before.
func validAt(notAfter string, now time.Time) bool {
	t, err := time.Parse(time.RFC3339, notAfter)
	return err != nil || now.Before(t)
}

// CertRef is one domain's issued certificate a node's gateways need, without its key: the
// session reads the key from the secret it names.
type CertRef struct {
	Cert       nodeproto.Certificate // KeyPEM empty
	KeySecret  string                // in the root tenant
	KeyVersion int64
}

// NodeCertificates fills each route's Domain in gws and lists the certificates they need: for
// each route, the longest declared domain whose live certificate names its host and is valid
// at now; only when none is valid, the longest whose certificate names it. A domain
// declared at or above a served route's host takes the route over only once its certificate
// exists; until then the route keeps the certificate it had (derive.CertificateFor).
func NodeCertificates(v store.View, k Kinds, gws []nodeproto.Gateway, now time.Time) ([]CertRef, error) {
	var hosts int
	for _, g := range gws {
		hosts += len(g.Routes)
	}
	if hosts == 0 {
		return nil, nil
	}
	doms, err := store.ListAll(v, k.Root, k.Domain.Kind)
	if err != nil {
		return nil, err
	}
	byName := map[string]store.Object{}
	var names []string
	for _, d := range doms {
		if d.State == store.Live {
			n := FStr(k.Domain, d, kinds.DomainName)
			byName[n] = d
			names = append(names, n)
		}
	}
	certs := map[string]*CertRef{} // domain -> its live certificate, nil if none
	var out []CertRef
	certOf := func(dn string) (*CertRef, error) {
		if ref, seen := certs[dn]; seen {
			return ref, nil
		}
		certs[dn] = nil
		recs, err := v.ByIndex(k.Certificate.Kind, kinds.StrValue(byName[dn].ID.String()))
		if err != nil {
			return nil, err
		}
		for _, c := range recs {
			if c.State != store.Live {
				continue
			}
			var cn []string
			JSON(k.Certificate, c, "names", &cn)
			certs[dn] = &CertRef{Cert: nodeproto.Certificate{Domain: dn, Names: cn, NotAfter: Str(k.Certificate, c, "not_after"),
				ChainPEM: Str(k.Certificate, c, "chain")}, KeySecret: Str(k.Certificate, c, "key_secret"), KeyVersion: Int(k.Certificate, c, "key_version")}
		}
		return certs[dn], nil
	}
	used := map[string]bool{}
	for gi := range gws {
		for ri := range gws[gi].Routes {
			r := &gws[gi].Routes[ri]
			// Certificates valid now first, longest domain first; an expired one only when no
			// covering domain has a valid one.
			chosen := ""
			for _, valid := range []bool{true, false} {
				for _, dn := range derive.Covering(r.Host, names) {
					ref, err := certOf(dn)
					if err != nil {
						return nil, err
					}
					if ref == nil || !namesHost(ref.Cert.Names, r.Host) || (valid && !validAt(ref.Cert.NotAfter, now)) {
						continue
					}
					chosen = dn
					break
				}
				if chosen != "" {
					break
				}
			}
			if chosen != "" {
				r.Domain = chosen
				if !used[chosen] {
					used[chosen] = true
					out = append(out, *certs[chosen])
				}
			}
		}
	}
	slices.SortFunc(out, func(a, b CertRef) int { return strings.Compare(a.Cert.Domain, b.Cert.Domain) })
	return out, nil
}

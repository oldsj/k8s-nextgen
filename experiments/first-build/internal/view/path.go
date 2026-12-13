package view

import (
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The path between nodes (plans/release-12.md, slice C) is derived from one fact: an instance
// is placed on a node. A node needs another when an instance on it calls one there, is called
// by one there, or is a route's backend there with the route's gateway on the other node, or
// the other way round. These reads give those facts for every node at once; the session turns
// them into one node's peers, callers and readiness (internal/session, path.go).

// PathInstance is one instance on a node, as the node's assignment set holds it: live, placed,
// its workload live and not held (Assignments).
type PathInstance struct {
	ID         ident.ID
	Generation int64
	Node       string
	Address    string
	Workload   string // the workload's name, for the session's log and R0118
	// Ports are the workload's declared ports: what a caller of it may reach.
	Ports []nodeproto.Port
	// Calls are the instances its workload calls, each resolved by name inside the workload's
	// own tenant, as its assignment's calls are (assignment): never another tenant's.
	Calls []ident.ID
}

// PathRoute is one route that has a backend on a node: the node of the gateway that serves
// it, the backend's instance and the route's port.
type PathRoute struct {
	Gateway string // the gateway's node
	Backend ident.ID
	Port    int
}

// PathFacts are the instances on the given nodes and the routes whose backend is one of them
// and whose gateway is on one of them.
type PathFacts struct {
	Instances map[ident.ID]PathInstance
	Routes    []PathRoute
}

// Path reads the path facts of nodes. An instance on any other node, and a route whose gateway
// is on any other node, are left out: the session passes the nodes that are joined and not
// removed.
func Path(v store.View, k Kinds, nodes []string) (PathFacts, error) {
	out := PathFacts{Instances: map[ident.ID]PathInstance{}}
	type callsOf struct {
		id     ident.ID
		tenant ident.ID
		names  []string
	}
	var pending []callsOf
	for _, node := range nodes {
		insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
		if err != nil {
			return PathFacts{}, err
		}
		for _, in := range insts {
			if in.State != store.Live || Str(k.Instance, in, "state") != "placed" || Str(k.Instance, in, "node") != node {
				continue
			}
			w, err := v.ObjectByID(ID(k.Instance, in, "workload"))
			if err != nil || w.State != store.Live {
				continue
			}
			if h := FStr(k.Workload, w, kinds.WorkloadHold); h != "" && h != "none" {
				continue
			}
			pi := PathInstance{ID: in.ID, Generation: Int(k.Instance, in, "generation"), Node: node,
				Address: Str(k.Instance, in, "address"), Workload: w.Name,
				Ports: nodePorts(FPorts(k.Workload, w, kinds.WorkloadPorts))}
			if pi.Address == "" {
				continue // nothing reaches an instance with no address, and it reaches nothing
			}
			out.Instances[in.ID] = pi
			var calls []string
			FJSON(k.Workload, w, kinds.WorkloadCalls, &calls)
			if len(calls) > 0 {
				pending = append(pending, callsOf{in.ID, w.Tenant, calls})
			}
		}
	}
	// Each call resolved in the caller's tenant, as assignment resolves it. A callee that is
	// not on one of the nodes is left out: nothing of it crosses.
	for _, p := range pending {
		pi := out.Instances[p.id]
		for _, name := range p.names {
			callee, err := v.Object(p.tenant, k.Workload.Kind, name)
			if err != nil || callee.State != store.Live {
				continue
			}
			ci, ok, err := InstanceOf(v, k, callee.ID)
			if err != nil || !ok {
				continue
			}
			if _, on := out.Instances[ci.ID]; on && !slices.Contains(pi.Calls, ci.ID) {
				pi.Calls = append(pi.Calls, ci.ID)
			}
		}
		out.Instances[p.id] = pi
	}
	// Each route, as Gateways reads it, whose gateway is on one of the nodes and whose backend
	// is an instance there.
	gws, err := store.ListAll(v, k.Root, k.Gateway.Kind)
	if err != nil {
		return PathFacts{}, err
	}
	gwNode := map[string]string{}
	for _, g := range gws {
		if n := FStr(k.Gateway, g, kinds.GatewayNode); g.State == store.Live && slices.Contains(nodes, n) {
			gwNode[g.Name] = n
		}
	}
	if len(gwNode) == 0 {
		return out, nil
	}
	ts, err := Tenants(v, k)
	if err != nil {
		return PathFacts{}, err
	}
	for _, t := range ts {
		def := ""
		if to, err := v.Object(t.Parent, k.Tenant.Kind, t.Path[strings.LastIndex(t.Path, "/")+1:]); err == nil {
			def = FStr(k.Tenant, to, kinds.TenantGateway)
		}
		rs, err := store.ListAll(v, t.ID, k.Route.Kind)
		if err != nil {
			return PathFacts{}, err
		}
		for _, r := range rs {
			if r.State != store.Live {
				continue
			}
			gw := FStr(k.Route, r, kinds.RouteGateway)
			if gw == "" {
				gw = def
			}
			node, ok := gwNode[gw]
			if !ok {
				continue
			}
			w, err := v.Object(t.ID, k.Workload.Kind, FStr(k.Route, r, kinds.RouteTo))
			if err != nil {
				continue
			}
			in, ok, err := InstanceOf(v, k, w.ID)
			if err != nil || !ok {
				continue
			}
			if _, on := out.Instances[in.ID]; on {
				out.Routes = append(out.Routes, PathRoute{Gateway: node, Backend: in.ID, Port: int(FInt(k.Route, r, kinds.RoutePort))})
			}
		}
	}
	return out, nil
}

// NodeActors maps each live node actor's name to its identity, from which its node address
// is derived (netaddr.Node).
func NodeActors(v store.View) (map[string]ident.ID, error) {
	actors, err := v.Actors()
	if err != nil {
		return nil, err
	}
	out := map[string]ident.ID{}
	for _, a := range actors {
		if a.Type == kinds.ActorNode && a.State == store.Live {
			out[a.Display] = a.ID
		}
	}
	return out, nil
}

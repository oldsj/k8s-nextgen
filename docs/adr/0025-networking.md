---
status: accepted
---

# The cluster network: one encrypted encapsulation, L7 for HTTP and gRPC, declared outbound

The design promised an IPv6-only, encrypted cluster network with "no overlay, no CNI plugin and no proxy layer", and its own features contradicted that. The mesh is an encapsulation whenever it crosses an IPv4 or NAT underlay, and request metrics, traces, request-rate autoscaling and per-request policy all need something that parses requests ([research/networking.md](../research/networking.md), section 1). The network is therefore described by what it leaves out that Kubernetes has: one encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy. HTTP and gRPC get L7 by default, in a small proxy per tenant per node. Other traffic is L4, in eBPF on the node. The parts of the decision follow.

1. **Goal.** One encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy. HTTP and gRPC get L7 by default; other traffic is L4 in eBPF.
2. **Ports are typed by protocol.** Each port a workload declares has a protocol. `http` and `grpc` ports get L7 by default: request metrics, traces, request-rate autoscaling, retries and timeouts, and per-route rules. A workload can turn L7 off for a port. `tcp` and database protocols get L4 by default, in eBPF on the node: allow lists built from declared dependencies, load balancing, connection metrics, holding the first connection to wake a scaled-to-zero workload, and concurrency signals.
3. **Where L7 runs.** In a proxy per tenant per node, started only when that tenant has HTTP or gRPC instances on that node. It is the node agent's own binary in a proxy mode, run inside a sandbox belonging to the tenant. It is the same Go proxy as the gateway; there is no Envoy. The plaintext of two tenants never shares a process.
4. **Workload identity.** Inside the cluster, identity is the node's WireGuard key plus a per-instance address table, checked at the receiver. Short-lived per-workload credentials cover what the mesh does not: L7, buckets, the gateway and peering. A node can obtain addresses and credentials only for instances placed on it.
5. **Mesh topology.** A node learns only the peers its placements require. Tunnels open on demand. Endpoints and keys are cached on the node, so a cut-off node can still reach peers it already knows. Blind relays are used only where NAT requires them.
6. **Addresses.** Each cluster picks a random ULA /48 ([RFC 4193](https://www.rfc-editor.org/rfc/rfc4193.html)) when it is created, and a delegated global prefix is a per-cluster option. A prefix collision is detected and refused when peering, and would be harmless anyway, because peering goes gateway to gateway. Each instance has its own address, which follows it through live moves and is pushed to peers as a route. Addresses carry no tenant bits. Tenant boundaries are enforced by declared dependencies and offers.
7. **IPv4.** The cluster's internal network is IPv6-only, carried inside the mesh tunnels, and the tunnels run over any underlay, including IPv4-only networks and NAT, so an IPv4-only home network works. Each instance also gets a node-local IPv4 address that its node SNATs for outbound traffic to the internet and to private IPv4 networks, as EKS does. NAT64 is used only on nodes with no IPv4 at all. IPv4-only software that calls another workload gets a node-local IPv4 alias for that declared dependency, translated by the node. The gateway accepts IPv4 inbound.
8. **Outbound is declared.** A workload declares each external destination it calls, the way it declares a dependency: `calls https://api.github.com`, `calls 192.168.1.10:5432`. Undeclared destinations are blocked, and the plan lists every external destination a workload can reach. Allowing all outbound is one line, per workload (`calls internet`) or as a tenant setting (`outbound: open`). Enforcement is itself a tenant setting, on by default.
9. **Peering.** Traffic between clusters goes gateway to gateway, with per-workload credentials signed by the origin cluster's authority. Meshes are never joined across clusters.
10. **Members.** Members are people who sign in through the gateway; who may use a route and where it is reachable from are separate settings ([ADR 0030](0030-sign-in-and-route-reach.md)). Being a node on the mesh grants nothing there. Joining the mesh as a node and reaching a private route are separate grants.

## Considered Options

- **Keep "no overlay, no proxy layer".** Rejected: the mesh is an encapsulation, and four promised features need L7.
- **One shared L7 proxy per node, as Cilium runs Envoy.** Rejected: every tenant's plaintext meets in one process, and a bug in it crosses tenants.
- **A proxy per instance.** Rejected: its memory is paid by every instance, which is the sidecar cost the design set out to avoid.
- **L7 only at the gateway.** Rejected: traffic between workloads would lose request metrics, traces and the request-rate signal.
- **Per-workload certificates on every connection, as Istio's ztunnel does.** Rejected for traffic inside the cluster: the node holds those certificates too, so they are no stronger against a rooted node than the address table, and they add a handshake to every connection. They are kept where the mesh does not reach.
- **A full mesh.** Rejected: pairs grow with the square of the node count, every join, leave and route change fans out to every node, and a laptop that joins is reachable from every node.
- **Addresses that contain the node, as on Fly.io.** Rejected: a live move changes the address and breaks open connections.
- **Tenant bits in addresses.** Rejected: offers across tenants would need an exception list in the kernel, and the check would repeat what declared dependencies already enforce.
- **NAT64 with DNS64 for outbound** (the earlier design). Rejected: GitHub and GHCR had no IPv6 when checked, DNS64 breaks DNSSEC validation, and IPv4 literals need a translator in the instance anyway.
- **Dual-stack inside the cluster.** Rejected: two address families everywhere, for a need that per-instance IPv4 egress and per-dependency aliases already meet.
- **Outbound open by default.** Rejected: the plan could not say what a workload can reach outside the cluster.
- **One mesh joined across clusters.** Rejected: address-based identity cannot cross a trust boundary, because one cluster cannot check another's placements.

## Consequences

- Request metrics and traces exist for HTTP and gRPC ports that keep L7 on. Other ports get connection metrics. The design no longer promises request metrics for every instance.
- The node agent carries an L7 proxy and an eBPF data path, both maintained by this project. The proxy's memory is paid per tenant per node, not per instance and not once per node.
- Every move of an instance is a route change pushed to the nodes that hold a route to it. Until the change lands, the old node can still claim the address ([ADR 0026](0026-threat-model-and-node-trust-tiers.md)).
- A cut-off node can open tunnels only to peers it already knows. A peer it has never needed requires the control plane.
- Per-workload credentials are short-lived, while a cut-off node must keep serving. By default they live 12 hours and are renewed hourly, covering an outage of up to about 11 hours; a tenant can shorten them.
- Blocking outbound by hostname needs name-aware filtering on the node, which allows the addresses a declared name resolves to. Imported Kubernetes configuration has no outbound declarations, so import has to infer them or set outbound open and say so in the plan.
- A cluster can peer only through a gateway. Peering needs per-workload credentials from the origin cluster's authority before any traffic crosses.
- The transport and its keying are decided in [ADR 0027](0027-mesh-transport.md). Which nodes may run which tenants is decided in [ADR 0026](0026-threat-model-and-node-trust-tiers.md).

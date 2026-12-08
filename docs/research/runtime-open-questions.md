# Four runtime questions: wake triggers, in-cluster load balancing, jobs on lost nodes, outbound HTTPS by name

Compiled on 2026-12-08. Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Statements marked "Inference" are this file's reading, not something a source says. Anything else is under "Not verified".

This note takes four open questions from [the design sketch](../design.md) (Open questions: "Scale to zero and wake triggers", "In-cluster load balancing", "Jobs under uncertainty", "Outbound HTTPS by name"), studies how existing systems answer each from their own documentation and code, and ends each section with a recommendation and its cost. Terms follow [CONTEXT.md](../../CONTEXT.md); each system is described in its own terms. Line numbers for `design.md` are as of this date.

## Summary

(Written last.)

## 1. Scale to zero: what "idle" means and what can wake a workload

### What the design says now

- Autoscaling table (design.md 389): "Snapshot an idle workload and release its resources. The network layer holds the first incoming connection while the snapshot resumes. On by default where waking is a snapshot resume."
- Default (392): "It is on for every Container workload on the MicroVM class, whatever its priority class. It is off by default on the Sandbox class, where waking takes seconds, and for VMs, which should not suspend by surprise."
- Idle (393): "For the whole idle timeout a workload has no inbound connections, nothing waiting in a declared message queue, and no meaningful CPU use. A worker doing background work is never idle."
- Cut-off (476): "A node can wake a scaled-to-zero workload whose snapshot it holds, and, for a Portable volume, whose current epoch it holds."
- Open question (744): "A workload that polls outward, holds an outbound stream or runs a timer looks idle."

The design names one wake trigger, an inbound connection, and one more implied by the idle rule, a message in a declared queue. Nothing in the design says who watches that queue while the workload is gone. [agent-platforms.md](agent-platforms.md), section 5 item 6, already asked that open outbound connections count as activity and that a workload be able to declare itself idle or busy.

(Evidence in progress.)

## 2. Load balancing inside the cluster when every instance is in a sandbox or a guest

### What the design says now

- Discovery (design.md 282): "Declaring "calls `ledger`" gives its instances a local name, `ledger`, that resolves on the node to healthy instances of the target. ... Resolution and load balancing happen on the node, which keeps the control plane out of the request path."
- L4 (284): "`tcp` and database ports get L4 in eBPF on the node: allow lists from declared dependencies, load balancing, connection metrics, concurrency signals, and holding the first connection to wake a scaled-to-zero workload."
- Goal ([ADR 0023](../adr/0023-networking.md), decision 1): "One encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy."
- IPv4 (292): "Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node."
- Open question (746): "Whether a declared dependency gets an address translated on the node, since a connect-time rewrite cannot see inside a sandbox or guest."

[networking.md](networking.md), section 2.4, listed three options (DNS returning instance addresses, a socket-level rewrite at `connect()`, a per-node proxy) and left unverified how Cilium's socket-level balancing works. The design already translates a per-dependency IPv4 alias on the node; the question is whether every dependency, IPv6 included, should get the same treatment.

(Evidence in progress.)

## 3. Jobs when the node goes away

### What the design says now

- Nodes (design.md 323): "When it disappears it is away, not failed. Nothing alerts and nothing is urgently rescheduled. A job it was running is retried elsewhere or waits, as the job declares."
- Cut-off (492): "A Spot or Intermittent node being away is expected. Batch work on it is requeued at once, with no waiting period."
- Schedules (368): "A job can declare a schedule and run on a timer. Each run is recorded with its exit status, and with a diagnosis if it failed."
- Evidence ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)): "Every observation names its execution. A report carries the instance's placement generation, the node's session and a sequence number". Raw observations "expire to "unknown" under the view's rules."
- Open question (751): "Whether a job on a node that went away is retried (at least once) or waits, and whether a scheduled run missed during an outage is skipped or run once."

Lines 323 and 492 disagree: one lets the job choose, the other requeues at once. A job's declared choice has to exist before either can hold.

(Evidence in progress.)

## 4. Outbound to HTTPS destinations by name

### What the design says now

- Outbound (design.md 286): "A workload declares each external destination it calls, such as `calls https://api.github.com` or `calls 192.168.1.10:5432`, and anything undeclared is blocked. The plan lists every external destination a workload can reach."
- [ADR 0023](../adr/0023-networking.md), Consequences: "Blocking outbound by hostname needs name-aware filtering on the node, which allows the addresses a declared name resolves to."
- Open question (749): "An address rule cannot tell two HTTPS origins on one address apart. Whether declared outbound distinguishes address permission from origin-verified permission."

[agent-platforms.md](agent-platforms.md), section 5 item 10, found that Agent Substrate filters DNS to policy names, routes by the authorized name, and does not trust the sandbox's own SNI or Host header, and asked the design to state its mechanism.

(Evidence in progress.)

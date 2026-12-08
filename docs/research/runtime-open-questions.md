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

### Knative Serving (1.24)

- **Idle means no requests.** "The KPA acts on metrics (`concurrency` or `rps`) aggregated over time-based windows", and "the last Replica will only be removed after there has not been any traffic to the Revision" ([KPA configuration](https://knative.dev/docs/serving/autoscaling/kpa-specific/)). The autoscaler that can reach zero "Does not support CPU-based autoscaling"; the one that uses CPU "Does not support scale to zero functionality" ([autoscaler types](https://knative.dev/docs/serving/autoscaling/autoscaler-types/)).
- **On by default.** `enable-scale-to-zero` is "**Default:** `true`" ([scale to zero](https://knative.dev/docs/serving/autoscaling/scale-to-zero/)).
- **Who watches while it is gone.** The activator "is responsible to queue incoming requests (if a `Knative Service` is scaled-to-zero)" and "communicates with the autoscaler to bring scaled-to-zero Services back up" ([architecture](https://knative.dev/docs/serving/architecture/)).
- **A setting that was misread.** The grace period "does not adjust how long the last replica will be kept after traffic ends" (scale to zero). A maintainer wrote in 2020 that its docs "lead people to believe that it is a guaranteed time to hang the last pod around" ([knative/serving#7596](https://github.com/knative/serving/issues/7596)); the separate `scale-to-zero-pod-retention-period` (default `0s`) now sets the "minimum amount of time that the last pod will remain active" (scale to zero).
- **Background work is invisible.** An early issue described a function that keeps running after its request closes: "if the container is still running, the function will steal cycles". It was closed for inactivity ([knative/serving#848](https://github.com/knative/serving/issues/848)).
- **Timers live outside the workload.** "A PingSource is an event source that produces events with a fixed payload on a specified cron schedule" ([PingSource](https://knative.dev/docs/eventing/sources/ping-source/)), delivered to the service as a request.

### KEDA (2.21) and its HTTP add-on (0.16)

- **An outside observer polls the event source.** The operator "is also directly responsible for scaling a workload between zero and one replica", from metrics "polled from event sources such as Kafka, RabbitMQ, Elasticsearch, or SQS" ([concepts](https://keda.sh/docs/2.21/concepts/)). "By default, KEDA will check each trigger source on every ScaledObject every 30 seconds", and "the KEDA `cooldownPeriod` only applies when scaling to 0" (default 300 s) ([ScaledObject spec](https://keda.sh/docs/2.21/reference/scaledobject-spec/)).
- **CPU cannot reach zero alone.** The CPU scaler "can scale to 0 only when user defines at least one additional scaler which is not CPU or Memory" ([CPU scaler](https://keda.sh/docs/2.21/scalers/cpu/)).
- **Activation was refined after use.** The decision "if the workload should be scaled from/to zero" has its own threshold, and "Activation only occurs when this value is greater than the set value" ([scaling deployments](https://keda.sh/docs/2.21/concepts/scaling-deployments/)). Before v2.8 activation fired on any metric above zero ([kedacore/keda#2800](https://github.com/kedacore/keda/issues/2800)); a "Force Activation annotation" arrived in v2.18 ([CHANGELOG](https://github.com/kedacore/keda/blob/main/CHANGELOG.md)).
- **Its cron scaler is not a timer.** "It is not designed to trigger periodic or recurring execution of tasks" ([Cron scaler](https://keda.sh/docs/2.21/scalers/cron/)).
- **The HTTP add-on holds requests and is beta.** "the interceptor holds the request open while waiting for the backend to become ready" ([architecture](https://keda.sh/http-add-on/0.16/concepts/architecture/)); "The HTTP Add-on is in beta" ([README](https://github.com/kedacore/http-add-on)); the readiness wait is "disabled" (unbounded) by default ([interceptorroute_types.go, v0.16.0](https://github.com/kedacore/http-add-on/blob/v0.16.0/operator/apis/http/v1beta1/interceptorroute_types.go)).

### Fly Machines

- **The proxy decides, from inbound load.** "Fly Proxy runs a process to determine whether an app has excess capacity every few minutes"; a lone Machine with "no traffic (a load of 0)" is stopped or suspended ([autostop reference](https://docs.fly.io/reference/fly-proxy-autostop-autostart/)). Load is concurrent TCP connections by default ([configuration](https://docs.fly.io/reference/configuration/)).
- **Fly says outright what it cannot see.** "The proxy looks at inbound traffic. It does not look inside the container"; "a machine running a 20-minute job and a machine doing nothing look identical"; "There's also no way for your application to tell the proxy, "I'm busy, leave me alone."" Its fixes are to turn autostop off or to split workers into a process group with no service ([long-running tasks](https://docs.fly.io/blueprints/long-running-tasks/)).
- **Default by scaffold.** In configuration the default "is `"off"`", but "When you create a new app using the `fly launch` command, `fly.toml` uses the scale to zero settings" with `auto_stop_machines = "stop"` ([autostop and autostart](https://docs.fly.io/launch/autostop-autostart), configuration). Staff announced in 2023: "New apps have both automatic starting and automatic stopping enabled by default" ([community post](https://community.fly.io/t/automatically-starting-stopping-apps-v2-instances/12342)).
- **Private traffic cannot wake a Machine.** "Requests to apps without services configured on your private network don't get routed through Fly Proxy and so Machines can't be automatically stopped or started" (autostop and autostart). Health checks do not wake Machines either (community post).
- **Suspend keeps memory but not the world.** "On resume, the machine thinks its network connections are still live. External systems (databases, APIs) may disagree", and "the clock can lag a few seconds until NTP syncs" ([suspend and resume](https://docs.fly.io/reference/suspend-resume)).
- **Timers are a platform schedule.** A Machine can be started "on a fuzzy `hourly`, `daily`, `weekly`, or `monthly` cycle" ([fly machine run](https://docs.fly.io/machines/flyctl/fly-machine-run)).

### Google Cloud Run

- **CPU cannot be the idle signal.** "Given that no instance is ever at 0% CPU, looking at all CPU usage would result in never scaling to zero." "The decision to scale from one to zero can only be made by checking to see if the instance is processing a request", and "Scaling from zero can only be triggered by a request". The advice: "If your service uses CPU outside request processing, then set minimum instances to at least 1" ([instance autoscaling](https://docs.cloud.google.com/run/docs/about-instance-autoscaling)).
- **Background work is throttled, then resumed.** After a response, "the instance's access to CPU will be disabled or severely limited"; "You shouldn't start background threads or routines that run outside the scope of the request handlers"; and "any subsequent request to the same container instance resumes any suspended background activity" ([general tips](https://docs.cloud.google.com/run/docs/tips/general)). Request-based billing is the default ([billing settings](https://docs.cloud.google.com/run/docs/configuring/billing-settings)).
- **Timers and queues arrive as requests.** Cloud Scheduler triggers a service "via a request" ([using Scheduler](https://docs.cloud.google.com/run/docs/triggering/using-scheduler)); Pub/Sub push delivers each message as one ([Pub/Sub push](https://docs.cloud.google.com/run/docs/triggering/pubsub-push)). Continuous background work goes to worker pools, which "do not have a load balanced endpoint/URL" ([worker pools](https://docs.cloud.google.com/run/docs/deploy-worker-pools)).

### AWS Lambda

- **Freeze, then resume unexpectedly.** "Lambda freezes the execution environment when the runtime and each extension have completed and there are no pending events", and background work that did not finish "resume[s] if Lambda reuses the execution environment" ([execution environment](https://docs.aws.amazon.com/lambda/latest/dg/lambda-runtime-environment.html)).
- **SnapStart states what a snapshot breaks.** Uniqueness: "This includes unique IDs, unique secrets, and entropy"; connections: "The state of connections that your Event Function establishes during the initialization phase isn't guaranteed when Lambda resumes" ([SnapStart](https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html)). Java functions get `beforeCheckpoint()` and `afterRestore()` hooks ([runtime hooks](https://docs.aws.amazon.com/lambda/latest/dg/snapstart-runtime-hooks-java.html)).
- **The platform polls queues for the function.** "resources called *event pollers* actively poll for new messages and invoke functions", for SQS, Kinesis, Kafka and others ([event source mappings](https://docs.aws.amazon.com/lambda/latest/dg/invocation-eventsourcemapping.html)). Timers come from EventBridge Scheduler, with "at-least-once event delivery to targets" ([EventBridge Scheduler](https://docs.aws.amazon.com/scheduler/latest/UserGuide/what-is-scheduler.html)).

### Neon

- **Default five minutes; queries are activity; replication blocks suspend.** Compute "automatically scales to zero after 5 minutes"; "Logical replication from Neon keeps compute active while subscribers are connected" ([scale to zero](https://neon.com/docs/introduction/scale-to-zero)). "Each query resets that timer", and a pool that "runs keepalive queries can stop the compute from scaling to zero" ([why a cron job keeps Neon awake](https://neon.com/guides/why-cron-job-keeps-neon-awake)).
- **In-database timers are skipped while asleep.** pg_cron "doesn't wake a compute that has scaled to zero. Its jobs run if something else has woken the compute, and are skipped if not"; a scheduled Function Trigger "fires even while your compute is scaled to zero" (same guide).
- **The code.** compute_ctl checks every 500 ms (`MONITOR_CHECK_INTERVAL`); a non-idle backend means "the last activity is NOW", while an idle connection counts only from its last state change; and it refuses to suspend "If there are existing (logical) walsenders", "if there is an active logical replication subscription", or "if autovacuum is running" ([monitor.rs](https://github.com/neondatabase/neon/blob/fa504217c61bbcaf5c512d75830564541f917f8f/compute_tools/src/monitor.rs)). The last two were added in 2024 after a maintainer reported "We are now suspending computes with active connections if there were no requests during some time" and a suspended publisher was re-woken at once by its subscriber ([neon#6258](https://github.com/neondatabase/neon/issues/6258), [neon#6570](https://github.com/neondatabase/neon/pull/6570)). Inference: a subscription is an outbound connection the compute holds, so Neon learned to count one kind of outbound activity.

### Agent Substrate and kagent (1.0.1)

- **Suspend is explicit.** "an explicit SuspendActor checkpoints the actor and frees the worker" ([architecture](https://github.com/agent-substrate/substrate/blob/v1.0.1/docs/concepts/architecture.md)); a search of the code found no idle timer (see Not verified). The only wake is a parked request, with a 5 s budget per resume ([request parking](https://github.com/agent-substrate/substrate/blob/v1.0.1/docs/concepts/request-parking.md)).
- **kagent decides idleness at task boundaries.** "Both INPUT_REQUIRED/AUTH_REQUIRED and terminal work suspend the Actor"; "Submitted and running tasks never expire" ([runtime and lifecycle](https://github.com/kagent-dev/kagent/blob/v1.0.1/docs/architecture/runtime-and-lifecycle.md)). Scheduled work creates something new: "Each occurrence creates a fresh Session" ([scheduled_runs.proto](https://github.com/kagent-dev/kagent/blob/v1.0.1/proto/kagent/api/v1/scheduled_runs.proto)).

### Cloudflare Durable Objects

- **A timer the platform holds.** Alarms "allow you to schedule the Durable Object to be woken up at a time in the future"; one alarm per object; "Alarms have guaranteed at-least-once execution" ([alarms](https://developers.cloudflare.com/durable-objects/api/alarms/)).
- **An inbound socket the platform holds.** With hibernation, "WebSocket clients remain connected to the Cloudflare network", and "When a message arrives, the Durable Object wakes up automatically" ([WebSockets](https://developers.cloudflare.com/durable-objects/best-practices/websockets/)).
- **In-process timers block sleep instead of being lost.** Hibernation requires that "No `setTimeout`/ `setInterval` scheduled callbacks are set, since there would be no way to recreate the callback" ([lifecycle](https://developers.cloudflare.com/durable-objects/concepts/durable-object-lifecycle/)).
- **Outbound streams now count, after an LLM-streaming problem.** On 2026-06-19 Cloudflare changed eviction: previously an object "would be evicted after 70-140 seconds of no incoming traffic" "even if the object had an open outbound connection", which cut off LLM streams; now each outbound connection "keeps the Durable Object alive for a maximum of 15 minutes" ([changelog](https://developers.cloudflare.com/changelog/post/2026-06-19-outbound-connections-keep-dos-alive/)). On 2026-10-01 pending I/O and timers got the same treatment, which "helps you run long-running tasks such as agents" ([changelog](https://developers.cloudflare.com/changelog/post/2026-10-01-pending-io-keep-alive/)). Its agents SDK added a `keepAlive()` heartbeat every 30 seconds ([agents SDK 0.7.0](https://developers.cloudflare.com/changelog/post/2026-03-02-agents-sdk-v0.7.0/)).

### Azure Container Apps

- **A workload with no wake trigger never wakes.** "If ingress is disabled and you don't define a `minReplicas` or a custom scale rule, your container app scales to zero and has no way of starting back up." The default rule is HTTP with a minimum of 0 ([scaling](https://learn.microsoft.com/en-us/azure/container-apps/scale-app)).

### Side by side

| System | What counts as activity | Default idle time | Wake triggers | Who watches while it sleeps | Timers | Outbound activity |
|---|---|---|---|---|---|---|
| Knative | Requests through its proxy | 60 s window (plus grace) | Request | Activator | PingSource, outside | Not counted |
| KEDA | Event-source metrics | 300 s cooldown | Metric above activation threshold | Operator, polling every 30 s | Cron scaler (scaling window only) | Not counted |
| Fly | Inbound TCP connections at the proxy | Checked every few minutes | Request through the proxy | Fly Proxy | Platform schedule | Not counted; "no way" to say busy |
| Cloud Run | Requests in flight | Up to 15 min kept idle | Request (HTTP, push, Scheduler) | Front end | Cloud Scheduler | Throttled |
| Lambda | Invocations | Platform-chosen | Event, poller, schedule | Event pollers, EventBridge | EventBridge Scheduler | Frozen |
| Neon | Non-idle queries; replication; autovacuum | 5 min | Connection | Proxy | Function Triggers; pg_cron skipped | Replication counted |
| Substrate, kagent | Explicit call; task boundary | None | Request | Router | Fresh session per run | Not applicable |
| Durable Objects | Requests, events, outbound connections, pending I/O | 70 to 140 s | Request, socket message, alarm | Platform | Alarm; in-process timers block sleep | Counted, up to 15 min each |

**Inference.** Every system that decides idleness from inbound traffic says, in its own docs, that background and outbound work is invisible to it, and none uses CPU for the last step to zero. Every timer that survives sleep is held by the platform, outside the workload. The two systems that changed their rules after experience, Neon in 2024 and Cloudflare in 2026, both moved toward counting outbound connections as activity, and Cloudflare did it for the case this design's reviewer raised: a stream from a model.

### Recommendation

**A closed set of four wake triggers, each watched by the platform while the workload sleeps; an idle rule that counts outbound traffic and an explicit hold; and scale to zero on by default only for a MicroVM container that has a way to be woken.**

1. **Wake triggers.** Nothing else wakes a sleeping workload.
   - **Inbound connection**, to a route or to the workload's dependency address (section 2). Watched by the gateway and by the node of every caller, which holds the first SYN.
   - **Message in a declared queue.** Watched by the queue's provider; for a queue outside the cluster, a poller in the control plane, as KEDA and Lambda's event pollers do. The plan states the poll interval, which is added to wake time.
   - **Time.** A schedule declared on the workload, and a single wake time an instance sets for itself through the node agent's local socket before it goes idle, as a Durable Object sets its alarm. Watched by the node that holds the snapshot, with a copy in the control plane.
   - **Explicit wake**, an API operation by a person, an agent or a controller.
2. **Idle.** For the whole idle timeout a workload has no inbound connection, no outbound connection that carried data (TCP keepalive probes excluded), nothing waiting in a declared queue, CPU below a stated threshold, and no hold. The node measures connections at the instance's interface, where section 2's map already tracks them. A hold is a lease the instance renews through the local socket, like Cloudflare's 30-second `keepAlive()`; the same socket takes "idle now", so a workload can sleep at a task boundary as kagent does. The default idle timeout is 5 minutes, Neon's default and KEDA's cooldown.
3. **Default.** Scale to zero is on by default for a Container on the MicroVM class that declares at least one inbound port, queue or schedule. A workload with none of these, a worker or a poller, defaults to off, because once asleep only an explicit wake could start it, which is the trap Azure's documentation warns about. The Sandbox class and VMs stay off by default, as now.
4. **What the plan shows** for a workload with scale to zero on: its wake triggers, its idle timeout, and "While it sleeps nothing in it runs: in-process timers and polling stop. Open connections, such as a database pool, are stale after a wake, and the clock jumps forward." The view shows why a workload is awake ("outbound connection to `api.example.com` carried data 40 s ago") or why it went to sleep.

**What to change.**

- design.md, Autoscaling table (389): add "A sleeping workload wakes only on one of its wake triggers."
- design.md, Autoscaling (392): "It is on for every Container workload on the MicroVM class, whatever its priority class" becomes "It is on for every Container workload on the MicroVM class that declares an inbound port, a message queue or a schedule, whatever its priority class. A workload with none of these has nothing to wake it, and is off by default."
- design.md, Autoscaling (393): the idle definition becomes item 2 above, and a new bullet lists the four wake triggers and who watches each.
- design.md, When the control plane is unreachable (476): "A node can wake a scaled-to-zero workload whose snapshot it holds" gains "on an inbound connection or a wake time it holds; queue wakes need the control plane."
- CONTEXT.md: add **Wake trigger** ("One of the four things that wake a scaled-to-zero workload: an inbound connection, a message in a declared queue, a time, or an explicit wake." Avoid: activator, event source) and **Hold** (a workload's renewable request to stay awake).
- design.md, Open questions: remove "Scale to zero and wake triggers".

**Cost.**

- Fewer workloads sleep. An outbound connection with application keepalives, such as a pool that runs `SELECT 1`, keeps its workload awake, as Neon found; the view says why.
- The node tracks the last data time of every connection at each instance's interface.
- A poller per external queue runs in the control plane, so queue wakes stop while it is unreachable, and each such wake is late by up to one poll interval.
- The node agent's local socket gains three calls (hold, idle now, wake at), and a wake time travels with the snapshot when the instance moves.
- In-process timers in a sleeping workload are lost, not deferred. The platform cannot see timers inside a guest kernel, so it cannot refuse to sleep the way Cloudflare's runtime does; it can only say so in the plan.

## 2. Load balancing inside the cluster when every instance is in a sandbox or a guest

### What the design says now

- Discovery (design.md 282): "Declaring "calls `ledger`" gives its instances a local name, `ledger`, that resolves on the node to healthy instances of the target. ... Resolution and load balancing happen on the node, which keeps the control plane out of the request path."
- L4 (284): "`tcp` and database ports get L4 in eBPF on the node: allow lists from declared dependencies, load balancing, connection metrics, concurrency signals, and holding the first connection to wake a scaled-to-zero workload."
- Goal ([ADR 0023](../adr/0023-networking.md), decision 1): "One encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy."
- IPv4 (292): "Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node."
- Open question (746): "Whether a declared dependency gets an address translated on the node, since a connect-time rewrite cannot see inside a sandbox or guest."

[networking.md](networking.md), section 2.4, listed three options (DNS returning instance addresses, a socket-level rewrite at `connect()`, a per-node proxy) and left unverified how Cilium's socket-level balancing works. The design already translates a per-dependency IPv4 alias on the node; the question is whether every dependency, IPv6 included, should get the same treatment.

### Where a packet from a sandbox or a guest can be seen

- **gVisor runs its own network stack and emits packets.** In the default mode "All aspects of the network stack are handled inside the Sentry — including TCP connection state, control messages, and packet assembly" ([gVisor networking](https://gvisor.dev/docs/user_guide/networking/)). "The sentry, which for security cannot open host sockets of its own, is initialized with a single AF_PACKET socket ... gVisor ingresses and egresses all non-loopback traffic across that socket", typically over "one VETH device" ([networking architecture](https://gvisor.dev/docs/architecture_guide/networking/)). `--network=host` instead "trades the security and isolation of netstack for the performance of native Linux networking" (same page).
- **Kata and Firecracker put a tap device on the host.** Kata "will create a tap device for the VM, `tap0_kata`, and setup a TC redirection filter to redirect traffic from `eth0`'s ingress to `tap0_kata`'s egress", and "TC-filter is the default" ([Kata networking, 4.4.0](https://github.com/kata-containers/kata-containers/blob/4.4.0/docs/design/architecture/networking.md)). "Currently, Firecracker supports only a TUN/TAP network backend" ([Firecracker network setup, v1.18.0](https://github.com/firecracker-microvm/firecracker/blob/v1.18.0/docs/network-setup.md)).

Inference: in both classes the application's `connect()` happens in a kernel the node does not run (the Sentry, or the guest), and what reaches the node is ordinary IP packets on a veth or a tap. Anything that acts on those packets sees every connection; anything that acts on host sockets or host processes sees none.

### Socket-level load balancing: Cilium

From Cilium's [kube-proxy replacement guide, v1.20.5](https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/) (checked against [the source at that tag](https://github.com/cilium/cilium/blob/v1.20.5/Documentation/network/kubernetes/kubeproxy-free.rst)):

- **How it works.** "upon ``connect`` (TCP, connected UDP), ``sendmsg`` (UDP), or ``recvmsg`` (UDP) system calls, the destination IP is checked for an existing service IP and one of the service backends is selected", so the socket "is actually connected to the backend address and therefore no additional lower layer NAT is required". It "uses eBPF cgroup hooks to implement the service translation."
- **It does not work in sandboxes or guests.** Cilium falls back "to the tc loadbalancer at the veth interface when ... due to the Pod's nature the socket-level loadbalancer is ineffective (e.g., KubeVirt, Kata Containers, gVisor)". Setting `socketLB.hostNamespaceOnly=true` "circumvents socket rewrite in the ``connect()`` and ``sendmsg()`` syscall bpf hook and ... re-enables service lookup in the tc bpf program." The Kata page says the same ([Kata with Cilium](https://docs.cilium.io/en/stable/network/kubernetes/kata/)). A maintainer confirmed it for gVisor: "gVisor otherwise faces the same issue as KubeVirt or Kata containers" ([cilium#25322](https://github.com/cilium/cilium/issues/25322)).
- **The switch is cluster-wide.** An open proposal notes "Being a global configuration means all pods lose the benefits of socket LB" ([cilium#34225](https://github.com/cilium/cilium/issues/34225)).
- **Translation at connect leaves sockets pointing at deleted backends.** "pods sending (connected) UDP and TCP traffic to services can continue to send traffic to a service backend even after it's deleted. Cilium agent handles such scenarios by forcefully terminating application sockets" (guide, Limitations). Inference: a node cannot terminate a socket that lives in a Sentry or a guest kernel either.

### Per-packet translation on the node: kube-proxy

From [Virtual IPs and Service Proxies](https://github.com/kubernetes/website/blob/main/content/en/docs/reference/networking/virtual-ips.md) (Kubernetes 1.37):

- **Per-packet DNAT.** "the per-endpoint rules redirect traffic (using destination NAT) to the backends". The default mode is `iptables`; "**The `ipvs` proxy mode is deprecated**" and "will be fully removed in Kubernetes v1.43"; nftables is the replacement.
- **Why Kubernetes does not rely on DNS.** "There is a long history of DNS implementations not respecting record TTLs", and "Some apps do DNS lookups only once and cache the results indefinitely."
- **Per-packet state goes stale too.** "Kubernetes UDP services can be affected by stale conntrack entries", and "One-way UDP flows (e.g. statsd) refresh the conntrack entry timeout with every packet, so without this cleanup they keep sending traffic to the deleted endpoint IP indefinitely" ([conntrack/cleanup.go, v1.37.3](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/proxy/conntrack/cleanup.go)).

### Redirection into a proxy: Istio, Linkerd, Consul, ECS

- **Istio ambient programs the Pod's namespace.** istio-cni "enters the pod's network namespace and establishes network redirection rules", and "Any TCP traffic leaving the pod is redirected to ztunnel's port 15001" ([traffic redirection, 1.32](https://istio.io/latest/docs/ambient/architecture/traffic-redirection/)). With gVisor, Pods were marked in the mesh but "traffic is not intercepted" ([istio#58573](https://github.com/istio/istio/issues/58573)). Kata support was merged to Istio's main branch on 2026-10-29 as "experimental", and "The Kata container must use the `l3forwarding` internetworking mode" ([istio#60876](https://github.com/istio/istio/pull/60876)); Kata's own docs say that mode routes "traffic to the pod IP through the tap device" and "only supports IPv4 and only one IP address per pod" (Kata networking).
- **Linkerd has the same gap.** Its redirection "works for an otherwise identical runc workload, but fails when the Pod uses the gVisor runsc RuntimeClass with its default network=sandbox" ([linkerd2#15611](https://github.com/linkerd/linkerd2/issues/15611), open).
- **Consul gives each upstream a local address.** With Nomad, an upstream's `local_bind_port` is "The port the proxy will receive connections for the upstream on", and "Applications are encouraged to connect to `127.0.0.1` and a well defined port" ([upstreams](https://developer.hashicorp.com/nomad/docs/job-specification/upstreams)). In transparent mode "Consul assigns a virtual IP in the `240.0.0.0/4` range" per service ([transparent proxy on VMs](https://developer.hashicorp.com/consul/docs/connect/proxy/transparent-proxy/vm)).
- **ECS Service Connect does the same with a sidecar.** "applications only connect to the proxy when the application is connected to the endpoint names in the same namespace", with round-robin, and outlier detection that avoids a task for "30 to 300 seconds" after "5 or more of the connections failed in the last 30 seconds" ([Service Connect components](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-connect-concepts-deploy.html)). The agent writes a virtual address per endpoint into the task's hosts file ([manager_linux.go](https://github.com/aws/amazon-ecs-agent/blob/master/agent/engine/serviceconnect/manager_linux.go)). AWS's comparison with DNS: clients of a DNS-based system "begin using new endpoints and changed endpoint configuration after the local DNS cache expires, commonly taking multiple hours" (same page).
- **VPC Lattice answers with link-local addresses.** A service's name "resolves to a series of IP addresses in the 169.254.171.x/24 range ... and the fd00:ec2:80::/64 range", and "packets put on the wire to that address are routed to an ingress endpoint for VPC Lattice" ([AWS networking blog, 2023-07-07](https://aws.amazon.com/blogs/networking-and-content-delivery/external-connectivity-to-amazon-vpc-lattice/)).

### DNS to instance addresses: Nomad and Fly

- **Nomad's native discovery is for simple cases.** "Nomad includes a lightweight service discovery feature suitable for edge computing and deployments with basic requirements. For production workloads, we recommend integrating HashiCorp Consul"; its comparison table lists "No health filtering" ([service discovery](https://developer.hashicorp.com/nomad/docs/networking/service-discovery)). Balancing is done when a template is rendered, "via rendezvous hashing" ([template](https://developer.hashicorp.com/nomad/docs/job-specification/template)).
- **Fly's `.internal` names leave out sleeping Machines, and the private network skips the proxy.** AAAA queries "only return 6PN information for started (running) Machines. Any stopped Machines, including those autostopped by Fly Proxy, are not included". "6PN addresses directly connect one Fly Machine with another, bypassing the Fly Proxy. To use Fly Proxy features like autostop/autostart on your private network, you can use Flycast" ([private networking](https://fly.io/docs/networking/private-networking/)). "A Flycast address is an app-wide private IPv6 address", routed through the proxy, with load balancing ([Flycast](https://fly.io/docs/networking/flycast/)). Addresses "are **not** static and will change over time" (private networking).
- **Client caches vary.** OpenJDK's default "is to cache for 30 seconds" ([java.security](https://github.com/openjdk/jdk/blob/master/src/java.base/share/conf/security/java.security)); with a security manager installed, JDK 21 caches "forever" ([InetAddress, JDK 21](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/java/net/InetAddress.html)). Go declined to add a resolver cache ([golang/go#24796](https://github.com/golang/go/issues/24796)). Node's `dns.resolve*()` functions "_always_ perform a DNS query on the network" ([Node.js dns](https://nodejs.org/api/dns.html)).

### What each mechanism does with the two isolation classes

| Mechanism | Who uses it | Sandbox (gVisor netstack) | MicroVM (guest kernel) | Across a rollout or move | Wake a sleeping target |
|---|---|---|---|---|---|
| Rewrite at `connect()` in host cgroup hooks | Cilium socket LB | Not seen | Not seen | Sockets to removed backends must be killed | No address to hold when no instance runs |
| DNS to instance addresses | Nomad native, Fly `.internal`, Consul DNS | Works | Works | Stale for as long as the client caches | Sleeping instances are not in the answer |
| Redirect into a proxy in the instance's namespace | Istio, Linkerd, ECS, Consul | Fails (Istio, Linkerd reports) | Needs Kata's IPv4-only L3 mode | Proxy updates at once | Proxy can hold |
| Per-packet DNAT of a stable address on the host side | kube-proxy, Cilium tc fallback, Lattice | Works | Works | Address stable; map updates at once | The address exists; the first SYN can be held |

### Recommendation

**Every declared dependency gets a stable address inside the calling instance, and the node translates it per connection, in eBPF on the tc hook of the instance's own host-side interface: the veth of a Sandbox instance, the tap of a MicroVM.**

- **The address.** Each workload that can be a target gets one dependency address when it is created, from a /64 reserved in the cluster's prefix, the same on every node and stable for the workload's life. `ledger` resolves to it and to nothing else. An IPv4-only caller gets an IPv4 address for the same dependency, as the design already says. Inference: because the address never changes, client DNS caches, snapshots, restores and forks all hold a valid address, as Agent Substrate's fixed per-actor network is identical on every worker ([agent-platforms.md](agent-platforms.md), section 3).
- **The translation.** On the first packet of a connection to a dependency address, the tc program at the caller's interface picks a ready instance of the target, rewrites the destination, and records the connection in a map; replies are rewritten back at the same interface. Only the destination changes, so the receiving node still checks the real source address against the sender's placements ([ADR 0023](../adr/0023-networking.md), decision 4). An instance's interface translates only the dependencies it declared; anything else sent to the reserved /64 is dropped, so default deny holds.
- **One place for four jobs.** The same hook does load balancing, connection metrics and concurrency per dependency, and holds the first SYN while a sleeping target wakes. That last one is what Fly needed Flycast for: an in-cluster caller has an address to connect to even when no instance of the target runs. For `http` and `grpc` ports, the hook sends the connection to the tenant's L7 proxy instead, which balances per request.
- **Backends that go away.** When a target instance stops being ready or is removed, new connections stop going to it at once. Existing connections to a removed instance are reset by the node with a TCP RST to the caller, since the node cannot reach into the Sentry or the guest to close the socket. Passive health, as ECS does it, removes an instance from new connections after repeated connection failures, so a cut-off node does not need the control plane to stop sending to a dead peer.
- **Rejected.** DNS to instance addresses: stale across rollouts and moves, and a sleeping target is not in the answer. Rewrite at `connect()`: cannot see inside either class. A proxy in the instance's namespace: fails with gVisor's own network stack, needs an IPv4-only mode with Kata, and is the per-instance cost ADR 0023 already rejected.

**What to change.**

- design.md, Networking and identity (282): "resolves on the node to healthy instances of the target" becomes "resolves to the dependency's address, which the node translates per connection to a ready instance of the target, at the calling instance's own interface".
- design.md, Goals and [ADR 0023](../adr/0023-networking.md) decision 1: "no virtual-IP proxy" stays true and needs a sentence: "A declared dependency has a stable address that the node translates in eBPF at the caller's interface; there is no proxy process and no cluster-wide rule set."
- ADR 0023 decision 2: "load balancing" becomes "load balancing per connection at the caller's interface".
- ADR 0023 decision 7 and design.md 292: the IPv4 alias becomes the IPv4 form of the same dependency address.
- ADR 0023, Considered Options: add the three rejected options above, with their reasons.
- [ADR 0013](../adr/0013-isolation-classes.md), Consequences: "Sandbox instances use gVisor's own network stack, never host networking, so that every packet crosses the instance's interface."

**Cost.**

- Per-packet work: every packet of every connection to a dependency is looked up and rewritten twice (out and back), where a socket rewrite pays once per connection. Cilium makes the same trade for gVisor and Kata.
- Connection state per node: one map entry per open connection to a dependency, with UDP timeouts and the stale-entry cleanup kube-proxy had to add.
- A live move of a caller must carry its connection entries to the new node, or its open connections to dependencies break. A move of a target needs nothing, because its address follows it.
- The application sees the dependency address as its peer, never the instance it reached; per-instance detail comes from the node's connection metrics.
- A /64 of the cluster prefix is reserved, and one dependency address per target workload is allocated and kept in the store.
- The network spike's step 7 ("load balancing across two instances by translating a per-dependency address on the node", [spike-network.md](spike-network.md)) is the first test of this.

## 3. Jobs when the node goes away

### What the design says now

- Nodes (design.md 323): "When it disappears it is away, not failed. Nothing alerts and nothing is urgently rescheduled. A job it was running is retried elsewhere or waits, as the job declares."
- Cut-off (492): "A Spot or Intermittent node being away is expected. Batch work on it is requeued at once, with no waiting period."
- Schedules (368): "A job can declare a schedule and run on a timer. Each run is recorded with its exit status, and with a diagnosis if it failed."
- Evidence ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)): "Every observation names its execution. A report carries the instance's placement generation, the node's session and a sequence number". Raw observations "expire to "unknown" under the view's rules."
- Open question (751): "Whether a job on a node that went away is retried (at least once) or waits, and whether a scheduled run missed during an outage is skipped or run once."

Lines 323 and 492 disagree: one lets the job choose, the other requeues at once. A job's declared choice has to exist before either can hold.

Pages on kubernetes.io were read from their source in the `kubernetes/website` repository, which is what the links below point to; the rendered pages carry the same text.

### Kubernetes Jobs

- **A Job may run twice even when asked for one Pod.** "even if you specify `.spec.parallelism = 1` and `.spec.completions = 1` and `.spec.template.spec.restartPolicy = "Never"`, the same program may sometimes be started twice" ([Job](https://github.com/kubernetes/website/blob/main/content/en/docs/concepts/workloads/controllers/job.md)). The same page tells the application to handle a restart in a new Pod, including "temporary files, locks, incomplete output".
- **Retry is the default.** "The `.spec.backoffLimit` is set by default to 6", with back-off "(10s, 20s, 40s ...) capped at ten minutes" (Job).
- **A terminating Pod is counted as failed.** Without a Pod failure policy, "the Job controller counts a terminating Pod as an immediate failure, even if that Pod later terminates with `phase: "Succeeded"`" (Job).
- **Replacement does not wait by default.** "By default, the Job controller recreates Pods as soon they either fail or are terminating (have a deletion timestamp)", so the running count "can be greater than `parallelism`". Setting `podReplacementPolicy: Failed` creates a replacement "only when the terminating Pod is fully terminal" (Job). The enhancement that added it says "terminating pods are actually in a transitory state where they are neither active nor really fully terminated" ([KEP-3939](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/3939-allow-replacement-when-fully-terminated/README.md)); it was prompted by a maintainer's report that "the job controller creates a replacement pod immediately, even if parallelism is set to 1 and backoffLimit is set to 0" ([kubernetes#115844](https://github.com/kubernetes/kubernetes/issues/115844)).
- **Disruptions can be kept out of the retry count.** A Pod failure policy can apply `Ignore` to Pods with the `DisruptionTarget` condition, which "excludes Pod disruptions from being counted towards the `.spec.backoffLimit`" (Job). The reasons that set it include `DeletionByTaintManager` and `DeletionByPodGC`; failures the Pod caused itself do not get it because they "would reoccur on retry" ([Disruptions](https://github.com/kubernetes/website/blob/main/content/en/docs/concepts/workloads/pods/disruptions.md)).
- **How long before a lost node's Pods are replaced.** The node's `Ready` condition becomes `Unknown` when the controller "has not heard from the node in the last `node-monitor-grace-period` (default is 50 seconds)" ([Node status](https://github.com/kubernetes/website/blob/main/content/en/docs/reference/node/node-status.md)). Pods get an automatic toleration for `node.kubernetes.io/unreachable` "with `tolerationSeconds=300`", and "the pods that are scheduled for deletion may continue to run on the partitioned node" ([Taints and tolerations](https://github.com/kubernetes/website/blob/main/content/en/docs/concepts/scheduling-eviction/taint-and-toleration.md)).
- **What is shown meanwhile.** The API has a Pod phase `Unknown`: "the state of the Pod could not be obtained. This phase typically occurs due to an error in communicating with the node" ([Pod lifecycle](https://github.com/kubernetes/website/blob/main/content/en/docs/concepts/workloads/pods/pod-lifecycle.md)). In practice the node controller sets the Pod's `Ready` condition to `False` without changing its phase ([controller_utils.go, v1.37.3](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/controller/util/node/controller_utils.go)), and `kubectl` prints `Terminating` once the Pod is deleted, or `Unknown` only when the reason is `NodeLost` ([printers.go, v1.37.3](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/printers/internalversion/printers.go)).

### Kubernetes CronJobs

From [CronJob](https://github.com/kubernetes/website/blob/main/content/en/docs/concepts/workloads/controllers/cron-jobs.md):

- **Approximately once.** "A CronJob creates a Job object approximately once per execution time of its schedule. ... there are certain circumstances where two Jobs might be created, or no Job might be created. ... Therefore, the Jobs that you define should be _idempotent_."
- **Overlap.** `concurrencyPolicy` is `Allow` (the default), `Forbid` ("skips the new Job run") or `Replace`. The controller's own comment says "it is theoretically possible to have concurrency with Forbid" ([cronjob_controllerv2.go, v1.37.3](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/controller/cronjob/cronjob_controllerv2.go)).
- **Missed runs become one run.** With the controller down from 08:29 to 10:21 on a one-minute schedule, "When the controller is back, it records the warning above and starts one Job, for the most recent schedule. The earlier missed schedules do not run." Past 100 missed schedules it records `TooManyMissedTimes` and "still starts a Job for the most recent missed schedule". The code returns only the most recent missed time ([utils.go, v1.37.3](https://github.com/kubernetes/kubernetes/blob/v1.37.3/pkg/controller/cronjob/utils.go)).
- **A deadline turns the catch-up run into a skip.** "After missing the deadline, the CronJob skips that instance"; without `startingDeadlineSeconds` "the Job occurrences have no deadline".
- **Identity by scheduled time.** Job names are a hash of the scheduled time (cronjob_controllerv2.go), and since v1.32 each Job carries the annotation `batch.kubernetes.io/cronjob-scheduled-timestamp`.
- **Duplicates happen in practice.** An open issue, triaged as accepted by a SIG Apps maintainer, reproduces an unexpected Job for the previous day's slot after a controller restart ([kubernetes#128155](https://github.com/kubernetes/kubernetes/issues/128155#issuecomment-2428693016)). On a report of a one-Pod Job running twice, a maintainer replied "this is expected that such a job could occasionally be executed twice" ([kubernetes#62772](https://github.com/kubernetes/kubernetes/issues/62772)).

### Nomad

From the job specification for v2.1.x ([disconnect](https://developer.hashicorp.com/nomad/docs/job-specification/disconnect), [reschedule](https://developer.hashicorp.com/nomad/docs/job-specification/reschedule), [periodic](https://developer.hashicorp.com/nomad/docs/job-specification/periodic)):

- **Replace is the default.** "By default, without a `disconnect` block, if an allocation is on a node that misses heartbeats, the allocation will be marked `lost` and will be replaced." Then "When a client reconnects, its allocations, which may still be healthy, will restart because they have been marked "lost"."
- **Lost nodes bypass the retry budget.** "When a node is lost, Nomad replaces the allocations instead and ignores the `reschedule` block." Batch jobs otherwise default to one reschedule attempt in 24 hours.
- **An explicit unknown state.** "Allocations with a `lost_after` > 0s are put into an `unknown` state until they reconnect or the `lost_after` expires", and "These allocations may continue to run on the disconnected client." Nomad says `lost_after` "is useful for edge deployments".
- **Wait as a choice.** `replace` defaults to true; "If false, Nomad does not replace the allocation when the node it's running on disconnects or goes down."
- **Reconcile on return.** `reconcile` defaults to `best_score`; the others keep the original, keep the replacement, or keep the one that has run longest. Of keeping the original, the docs warn "it can have crashed while the client was disconnected".
- **Self-stop is opt-in and not a guarantee.** `stop_on_client_after` makes "a disconnected Nomad client ... stop its allocations", with the warning that "if the server's clocks are not closely synchronized ... the server may replace the group before the client has stopped the allocation".
- **History.** "In Nomad 1.8, we introduced the `disconnect` block to replace the `max_client_disconnect` ... In Nomad 1.10, we removed these fields" ([upgrade guide partial, v2.1.x](https://github.com/hashicorp/web-unified-docs/blob/main/content/nomad/v2.1.x/content/partials/release-notes/v1-10/breaking-disconnect-fields-removed.mdx)).
- **Overlap.** `prohibit_overlap` (default false) "Specifies if this job should wait until previous instances of this job have completed", but the code skips rather than waits: "If the job prohibits overlapping and there are running children, we skip the launch" ([periodic.go, v2.1.1](https://github.com/hashicorp/nomad/blob/v2.1.1/nomad/periodic.go)).
- **Missed runs.** The docs say nothing. After a leader change, `restorePeriodicDispatcher` "determines if a periodic job should have been created during the leadership transition and force runs them", once per job, not once per missed time ([leader.go, v2.1.1](https://github.com/hashicorp/nomad/blob/v2.1.1/nomad/leader.go)).

### systemd timers and anacron

- **`Persistent=` runs one catch-up.** "If true, the time when the service unit was last triggered is stored on disk. When the timer is activated, the service unit is triggered immediately if it would have been triggered at least once during the time when the timer was inactive." It "Defaults to false" ([systemd.timer, v262.2](https://github.com/systemd/systemd/blob/v262.2/man/systemd.timer.xml)).
- **Sleep collapses missed runs.** "if a calendar timer elapsed more than once while the system was continuously sleeping the timer will only result in a single service activation" (systemd.timer).
- **No overlap.** If the unit "is already active at the time the timer elapses it is not restarted, but simply left running. There is no concept of spawning new service instances" (systemd.timer).
- **anacron** runs a job that "has not been executed in n days or more", and records the date in a timestamp file "After the command exits" ([anacron(8)](https://man7.org/linux/man-pages/man8/anacron.8.html)). Inference: a job that finishes and loses its timestamp write runs again.

### Temporal

- **A lost completion is retried.** "The Activity function completes successfully, but the Worker crashes just before it notifies the Temporal Service ... the Activity will be retried", so "You should always make your business logic Activities idempotent" ([Activity definition](https://github.com/temporalio/documentation/blob/main/docs/encyclopedia/activities/activity-definition.mdx)).
- **A lost worker is found by timeout, and attempts may overlap.** "The Temporal Server doesn't detect failures when a Worker loses communication with the Server or crashes. Therefore, the Temporal Server relies on the Start-To-Close Timeout to force Activity retries." "A result reported after the timeout is discarded", and "A retry can start on any Worker while the timed-out attempt is still running" ([Detecting Activity failures](https://github.com/temporalio/documentation/blob/main/docs/encyclopedia/detecting-activity-failures.mdx)).
- **Retries are unlimited by default** for Activities: a "1-second initial interval", coefficient 2.0, capped at 100 seconds, and a maximum attempt count of zero "evaluated as unlimited" ([Retry policies](https://github.com/temporalio/documentation/blob/main/docs/encyclopedia/retry-policies.mdx)).
- **Schedules name both choices.** The overlap policy is one of `Skip` ("**Default**. Nothing happens"), `BufferOne`, `BufferAll`, `CancelOther`, `TerminateOther` and `AllowAll`. The catch-up window covers the case where "The Temporal Service might be down or unavailable"; "The default is one year" ([Schedule](https://github.com/temporalio/documentation/blob/main/docs/encyclopedia/workflow/schedule.mdx)). Missed times outside the window "are not retained for later execution" and are counted in `missedCatchupWindow` ([Schedule missed actions](https://github.com/temporalio/documentation/blob/main/docs/troubleshooting/schedule-missed-actions.mdx)). The scheduler walks every nominal time since the last one and hands each to the overlap policy ([scheduler/workflow.go, v1.32.3](https://github.com/temporalio/temporal/blob/v1.32.3/service/worker/scheduler/workflow.go)).

### Apache Airflow (3.4.0)

- **A vanished worker becomes a failure or a retry.** Task instances can get "stuck in a `running` state despite their associated jobs being inactive", formerly "zombie tasks"; Airflow finds them and will "mark the `TaskInstance` as failed or retry it if it has available retries" ([tasks.rst](https://github.com/apache/airflow/blob/3.4.0/airflow-core/docs/core-concepts/tasks.rst)). The heartbeat timeout defaults to 300 seconds and `default_task_retries` to 0 ([config.yml](https://github.com/apache/airflow/blob/3.4.0/airflow-core/src/airflow/config_templates/config.yml)).
- **The default for missed runs was changed after experience.** Airflow 3.0 "changes the default behavior for new DAGs by setting `catchup_by_default = False`" and "will no longer backfill missed intervals by default" ([release notes](https://github.com/apache/airflow/blob/3.4.0/RELEASE_NOTES.rst)). With catch-up off, "The timetable instead selects the most recently applicable scheduled run time"; with it on, Airflow starts "a Dag Run for any scheduled run time that has not been run since the last run" ([dag-run.rst](https://github.com/apache/airflow/blob/3.4.0/airflow-core/docs/core-concepts/dag-run.rst)).
- **Idempotency is the user's job.** "Airflow can retry a task if it fails. Thus, the tasks should produce the same outcome on every re-run" ([best-practices.rst](https://github.com/apache/airflow/blob/3.4.0/airflow-core/docs/best-practices.rst)).

### Slurm and AWS Batch

- **Slurm requeues by default and names the cause.** A job can be requeued "after node failure", and the batch script "is initiated from its beginning with the same job ID" ([sbatch](https://slurm.schedmd.com/sbatch.html)); `JobRequeue` "The default value is 1" ([slurm.conf](https://slurm.schedmd.com/slurm.conf.html)). Without requeue the state is "NODE_FAIL Job terminated due to failure of one or more allocated nodes" ([squeue](https://slurm.schedmd.com/squeue.html)).
- **AWS Batch fails by default.** "By default, each job is given one attempt", and instance failure or termination is a failure ([job retries](https://docs.aws.amazon.com/batch/latest/userguide/job_retries.html)).

### Side by side

| System | Executor lost | Missed scheduled runs | Overlap | Unknown outcome shown as |
|---|---|---|---|---|
| Kubernetes | Retry, after about 50 s plus a 300 s toleration; can wait for termination | One run for the most recent time; skip past a deadline | Allow (default), Forbid, Replace | Node `Unknown`; Pod not ready, then `Terminating`; counted as failed |
| Nomad | Replace (default); `replace = false` waits; `reconcile` on return | One catch-up run after a leader change (code) | `prohibit_overlap` skips | `unknown` allocation, `disconnected` client |
| systemd | (one host) | `Persistent=true`: one run; default skip | Leave running, no new instance | (none) |
| Temporal | Retry after a timeout; a late result is discarded | Each missed time within a one-year window, through the overlap policy | Skip (default) and five others | A timeout, then the next attempt |
| Airflow 3 | Failed, or retried if retries remain (default 0) | One run for the most recent time (default since 3.0); each with catch-up on | `max_active_runs` | Failed or up for retry |
| Slurm | Requeue (default) | (none) | (none) | `NODE_FAIL` |

**Inference.** No system offers exactly once when the executor is lost; each either runs the work again or fails it, and each says the user must make the work idempotent. Waiting for the executor is always an option someone has to ask for. Most systems turn missed scheduled runs into one run, and Airflow moved its default from running each missed time to that. Only Nomad shows the middle state, "unknown", by name, and only Nomad lets the user choose what happens when the original comes back.

### Recommendation

**A job declares two choices from closed sets, and a run that cannot be accounted for is shown as unknown, never as failed.**

1. **When its node is away: the job's cut-off behavior, with job meanings.** The design already has a closed set for this; a job uses it, and the plan says what each means for a run.
   - **Wait** (Stay). No new attempt while the node is away. The run is at most once and can stall for as long as the node is gone; the plan says both. The node agent keeps the attempt's exit status on disk until the control plane acknowledges it, and reports it on return, matched to the attempt by placement generation ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)).
   - **Retry after lease** (Replace after lease). After the lease, a new attempt starts elsewhere. The run is at least once, and the plan says "this job may run more than once; it must be safe to repeat".
   - **Retry now** (Replace now). As above with no wait, for work where a duplicate costs nothing.
   - **Default: Retry after lease, for every job.** Every system surveyed reruns or fails by default, and none waits; a waiting job also holds its place in a job queue and blocks jobs ordered after it. The stateless default of Replace now suits services, not jobs: it turns every brief loss of contact into a duplicate run. A Spot node whose reclaim was announced is known to be gone, not unknown, so its jobs retry at once. Inference: an Intermittent node could likewise report before it sleeps and flush its completion reports, which narrows the window in which a run is unknown.
2. **When scheduled runs are missed: Skip, Run once or Run each.**
   - **Skip**: missed times are dropped, and the next run is at the next scheduled time.
   - **Run once** (default): one run at once for the most recent missed time, as Kubernetes, Nomad, systemd's `Persistent=` and Airflow 3 do. The run records the time it stands for and how many times were missed.
   - **Run each**: one run per missed time, in order, within a catch-up window the job must state, as Temporal and Airflow with catch-up do. The plan states the most runs an outage can cause.
   - **Overlap** is a third choice from the same kind of set: Skip (default), Queue one, Replace or Allow. A run whose outcome is unknown counts as running for overlap, so a job declared Wait with overlap Skip stops running while its node is away, and the plan says so.
3. **How an unknown completion is shown.** A run's attempt has the states pending, running, succeeded, failed and unknown. Unknown carries the node, when contact was lost, the last report (such as "running at 14:02"), and what happens next ("retry at 14:12 when the lease ends", or "waiting for the node, declared Wait"). Unknown never counts as a failure toward a retry limit, unlike Kubernetes. When a late report arrives, it is recorded against its attempt. If a later attempt already started, the run's outcome is that later attempt's, the late result is kept in the run's history, and the run gets a diagnosis that it ran more than once. Under Wait, a person or agent can resolve an unknown run as failed (and retry it) or abandoned; the resolution is a decision recorded with its actor, as the explicit acceptance of data loss is for volumes ([ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md)).

**What to change.**

- design.md, Nodes (323): "A job it was running is retried elsewhere or waits, as the job declares" stays, and gains "The default retries after the lease; a job that must not run twice declares Wait."
- design.md, When the control plane is unreachable (492): replace "Batch work on it is requeued at once, with no waiting period" with "A job on it follows its cut-off behavior. A Spot node whose reclaim was announced is gone, not away, and its jobs retry at once."
- design.md, the cut-off behavior table: the "Default for" cell of Replace after lease adds "jobs", and Replace now becomes "Stateless services".
- design.md, Scheduling (368): add the missed-run choice (Skip, Run once, Run each; default Run once), the overlap choice (default Skip), and the unknown state of a run.
- CONTEXT.md: entries for the missed-run choice and the overlap choice, with "Avoid: catchup, concurrency policy, backfill"; and a sentence under Cut-off behavior saying what each means for a job.

**Cost.**

- Every job on the default must be safe to run twice, and the plan says so for each one. The design cannot remove this; no surveyed system does.
- A job declared Wait can hold a queue slot and block jobs ordered after it for as long as its node is away.
- The node agent persists exit statuses until acknowledged, and the view gains one state per attempt.
- Run each can start a burst of runs after an outage, bounded only by the window the job states.

## 4. Outbound to HTTPS destinations by name

### What the design says now

- Outbound (design.md 286): "A workload declares each external destination it calls, such as `calls https://api.github.com` or `calls 192.168.1.10:5432`, and anything undeclared is blocked. The plan lists every external destination a workload can reach."
- [ADR 0023](../adr/0023-networking.md), Consequences: "Blocking outbound by hostname needs name-aware filtering on the node, which allows the addresses a declared name resolves to."
- Open question (749): "An address rule cannot tell two HTTPS origins on one address apart. Whether declared outbound distinguishes address permission from origin-verified permission."

[agent-platforms.md](agent-platforms.md), section 5 item 10, found that Agent Substrate filters DNS to policy names, routes by the authorized name, and does not trust the sandbox's own SNI or Host header, and asked the design to state its mechanism.

(Evidence in progress.)

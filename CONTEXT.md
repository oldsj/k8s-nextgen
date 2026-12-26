# k8s-nextgen

A design for a cluster orchestrator built around a transactional, typed, versioned state model. `k8s-nextgen` is a working name, and every term below is provisional until a naming review before publication.

## Language

### Model

**Object**:
A typed record in the store, of exactly one kind.
_Avoid_: Resource, manifest, entity

**Kind**:
A type of object. A kind is itself an object in the store.
_Avoid_: Resource type, CRD, schema

**Kind revision**:
One revision of a kind. Current objects of the kind have the shape of its current kind revision. A compatible change's kind revision extends its predecessor's tables; an incompatible change's has tables of its own. History keeps every object in the kind revision it was written in, found by the log index it was written at.
_Avoid_: Schema version, API version, kind version

**Declared object**:
An object that records what someone asked for. It changes only through a changeset.
_Avoid_: Spec, desired state, manifest

**Observed object**:
An object that records what is happening, written by the system and referring to the declared object it belongs to. Its kind is of the observed class, and its objects are never in the log.
_Avoid_: Status, actual state

**Decision**:
An object a controller writes to record a choice it made about a declared object, such as which node an instance runs on or how many instances there are. Instances, outcomes and the start and end of each diagnosis are decisions. Decisions pass the same admission as changesets. A decision may name objects it was decided from, each at the revision read, and is refused as stale when one has changed by its commit. A decision's reason carries no figure that depends on another tenant's workloads.
_Avoid_: Status, assignment, binding

**Reference**:
A typed link from one object to another. It is unresolved until its target exists, and a new reference to a retiring object stays unresolved. Once resolved, a declared object's reference stops its target being deleted, until the object that holds it has finished retiring; a decision's or observation's belongs to its target and is retired with it; history refers to an identity at a revision and blocks nothing.
_Avoid_: Pointer, link, name reference, weak reference

**Reference history**:
The store's record of every change to a reference's target, so that a read at a past point shows each reference as it was then, not as it is now.
_Avoid_: Link history, reference log, edge history

**Referrer**:
An object that holds a reference to another. A live referrer's dependency refuses a delete of its target; a retiring referrer keeps its reference until its own retirement completes, and a delete of the target waits for it.
_Avoid_: Back reference, inbound link, owner

**View**:
The combined reading of a declared object: its declaration, the decisions controllers have made about it, and the current observations.
_Avoid_: Status, summary, state

**Derivation**:
A pure function from objects to objects, evaluated inside a plan.
_Avoid_: Compiler, template, transform

**Controller**:
A part of the system that observes current state and acts on it over time, writing its own objects. It is invoked for one object at a time on a trigger, and decides from that object's current state.
_Avoid_: Operator, reconciler, workflow

**Controller declaration**:
What a controller states it acts on, reads, observes, writes and waits for: the kinds it acts on; the kinds and fields it reads, each with the path from a changed row to the object it acts on; the observations it reads; the decision kinds it writes; the fields that hold its due times, each with its form; the outside systems it checks, each with a period; and its decision budget. Its view and admission enforce it, and the order between controllers follows from it.
_Avoid_: Watch, informer, dependencies, permissions

**Trigger**:
What invoked a controller for one object: a change to a declared read at a log index, a report that changed an observation it read or went stale, a due time that passed, the start of the control plane, a reset of its change feed, or the audit scan.
_Avoid_: Event, edge, resync, evaluation

**Wait**:
A controller's answer that there is nothing to do yet, which names what ends it: a due time, a node that is heard or no longer is, a node that has applied what the store asked of it at an index, a change of a row, or room of a stated size on some node. The first to come ends it, and nothing else but a change to what the controller declares.
_Avoid_: Requeue, blocked, retry, subscription

**Due time**:
A time at which a controller looks at an object again, such as the end of a restart's backoff, a progress deadline or a certificate's renewal. It takes one of four forms: a field of a decision, an entry's running time plus a declared duration, a record's last entry plus whole periods, or a time computed from a report. The first three are recorded in the store; the last is computed again from the next report or at a start. A check of an outside system on a declared period is a due time counted from the object's last entry.
_Avoid_: Timer, requeue, resync period, timeout

**Decision budget**:
How many decisions one controller may write about one object: a number in hand, and one more after each stated length of running time, 20 and 30 s in the first build. A decision past it is held by the budget: not proposed, nothing written, and decided again from current state at the hold's end. Stored decisions are counted, over a restart too. Any decision may be held, since a node repeats an end until it is stored. "Held" also names a retiring object held by what refers to it, a Held control plane and a workload under a Hold, so a line about a budget says "held by its decision budget".
_Avoid_: Rate limit, throttle, backoff, requeue

**Step record**:
A decision that holds what a job with steps outside the store wants and what is known about it. Its controller takes one next step from current state on each invocation. It keeps only what cannot be observed afterwards: an operation ID sent with a step, a handle an outside system returned, the last error and the next due time. It lists no steps ahead and has no failed state.
_Avoid_: Workflow, saga, journal, checkpoint

**Audit scan**:
A pass every hour, and at the end of every test run, that invokes every controller for every object it acts on, one at a time while nothing else is to be asked. A decision it makes is a trigger that was missed, and is counted. What a decision budget holds, and what failed, it leaves to be asked again when that is over.
_Avoid_: Resync, relist, periodic reconcile

**What-if**:
What the controllers would decide at once under a stated hypothesis, such as a node falling silent, answered with the node's session taken as expired, or rebooting, or the node a volume is fixed on reporting it missing, from their own functions evaluated twice, with the observations as they are and with the hypothesis laid over them, at one reading of the clock. Only the answers that differ are its consequences. It is never written and spends no decision budget, and what it cannot derive it calls not predicted. In the platform it is asked about a node, and by who reads the root alone.
_Avoid_: Simulation, dry run, forecast, plan (that is a changeset's evaluation)

**Quiescent**:
An object for which no controller has an invocation pending or running. Explain prints an object as at rest when it is quiescent and every controller has nothing to do or waits only for a due time.
_Avoid_: Idle, settled, stable, reconciled

**Registry**:
An object that is a tenant's right to a private image registry: an address, a user, and the secret that holds the password. A workload names it, and only then does its node get the login, for images at or below the address, which never changes. The right to an image that a node already has is shown for each repository and login, and not taken from another's. One in the root also says that this cluster may ask a registry at a private address, with a login or without.
_Avoid_: Image pull secret, credential helper

**Secret**:
An object that records that a value the store must not hold exists, supplied by a person or generated by the system, with its named fields, its immutable versions and who changed them. The values are held outside the store, each version sealed in a file of its own, and no route gives one back. A one-value secret has one field, `value`. Which version a workload runs is recorded by the store, not written by the author. Nothing destroys a value but a person who names its version, or the secret's deletion. A secret a controller makes is the control plane's own: nothing may reference it, no person may set it, and the controller that makes its next version destroys those that nothing uses.
_Avoid_: Credential, password, key, static secret

**Mark**:
What a controller's own secret carries to show which controller wrote it: a keyed digest over the controller, the name and the fields, under a key derived from the secrets root key. A fresh store adopts a controller's own secret from an earlier store's sealed file only when the mark is that controller's.
_Avoid_: Signature, tag, label, owner

**Issued credential**:
A short-lived credential created for one instance, such as a database login.
_Avoid_: Dynamic secret, lease

**Policy**:
A rule attached to a tenant that a changeset must satisfy, evaluated during plan.
_Avoid_: Admission rule, constraint, guardrail

**Label**:
A key and value attached to an object for grouping and selection, never for connecting objects. Its key is declared on a tenant.
_Avoid_: Tag, annotation, selector

**Actor**:
A person, an agent, a source, a node or a controller that makes a change. Each is an object in the store, with an identity. A person removed and added again is a new actor. An agent acts for one person, holds no more than that person holds, and ends with them.
_Avoid_: User, principal, subject, client

**Grant**:
A role given to an actor on a tenant, inherited by the tenant's children. A grant is an object in the store. What a role allows is fixed by the release: `admin` reads, plans, applies and approves, `reader` reads. A grant goes when no token line of its actor carries it: the line was removed (the actor is retired) or it expired (the actor stays).
_Avoid_: Binding, permission

**Credential file**:
A file, mode 0600, that holds one token and the one server it is for, the server's URL and its authority's pin, written by `token add --out`, with the token's expiry. A node's file also names the node, the architecture, and the time by which it must first enrol. The command-line tool finds it by itself, refuses it once expired, and sends its token to no other server.
_Avoid_: Kubeconfig, context (one file is for one server; there is no list), token file (that is the control plane's list of tokens)

**Identity**:
The store-assigned identifier of an object, which never changes. A new object under an old name gets a new identity.
_Avoid_: UID, name, key

**Retirement**:
What deleting a declared object starts: no new decisions, no new reference resolves to it, its controllers tear down what they made, and its outcome reports anything still held. Its own references hold until it completes. It completes when nothing holds the object: no dependency reference resolves to it, and no decision that belongs to it still holds something. The tombstone is then written, and the object's references go with it. The platform writes the tombstone with the delete until retirement is built, and the delete's outcome waits until nothing of the object is left.
_Avoid_: Finalizer, cascade, garbage collection

**Writer**:
The one actor allowed to change a given object. A kind migration rewrites an object's shape without changing its writer. An agent acting for a person writes as the person, with the agent recorded as the actor. The writer is recorded as the actor's identity, never its name.
_Avoid_: Owner, manager, field manager

**Migration**:
The transformation of existing objects that an incompatible change to a kind carries with it, written as declarative steps stored on the new kind revision.
_Avoid_: Conversion, upgrade

**Cluster**:
One control plane with one store, together with every node joined to it, wherever those nodes are.
_Avoid_: Environment, region, site

**Nested cluster**:
A cluster whose control plane runs as workloads in a tenant of another cluster, which supplies its capacity, joined to it by peering.
_Avoid_: Virtual cluster, vcluster, child cluster, sub-cluster

**Cluster version**:
The release whose changes to core kinds and the store's layout a cluster has finalized. Each control-plane member records it as it applies finalize and refuses to start if it is above the member's release or more than one release below it. Each node agent checks its own release against it before it takes work.
_Avoid_: Control-plane version, schema version

**Peering**:
A relationship between two clusters in which each trusts the identities the other issues.
_Avoid_: Federation, mesh, fleet

**Endorsement**:
A cluster's signed statement that it has run a given bundle healthily.
_Avoid_: Attestation, approval, sign-off, health report

### Tenancy

**Tenant**:
A point in a tree of tenants that owns objects, quota and policy. Names are unique within a tenant. In the first build its quotas are `memory`, a quota in bytes, where 0 is none, and `files`, the bytes of the file contents it holds, 64 MiB unless set and at most 1 GiB, each set by whoever writes the tenant's object. The platform adds `tenants`, the most tenants there may be below it, where 0 is none. It holds the sealed values of the tenant's secrets to `files` too, counted apart. A tenant that holds anything, a tenant below it included, is not deleted.
_Avoid_: Namespace, project, account, organization

**Control-plane quota**:
A tenant's share of the control plane itself: write rate, changeset size, query cost, evaluation, subscriptions and history storage. Writes pass a fair write queue that follows the tenant tree, one changeset a turn, and a tenant's reads have a share of the store's readers.
_Avoid_: Rate limit, API priority, throttling

**Usage**:
What a tenant has been charged for, by resource, share and actor. The first build charges writes to the control plane's log only: each entry is charged to exactly one tenant, one entry and its payload's bytes plus 1 KiB, in the changes share or the decisions share, under the actor that wrote it. It is derived from the log, so a rebuild reaches the same figures, and it counts from the bootstrap. A tenant reads its own usage and that of the tenants below it, and no other. Usage only measures: the control-plane quota refuses, and in the first build its write budget is what refuses.
_Avoid_: Metrics, billing, consumption

**Write budget**:
A tenant's rate of writing to the control plane's log, in bytes a minute, with ten minutes of it in hand, set by its parent and shared with the tenants below it that have none of their own. The budgets of a tenant's children may not total more than its own, and its level refills at its budget less theirs, on the running clock, and is charged what usage charges. Admission refuses a person's or agent's write while the level is at or below zero. A delete or a parent's change to a child's budget is refused only while the budget's allowance, a second level that refills at the whole budget, is spent too. A debt is paid back at the rate; inside a budgeted subtree no change of budgets forgives it. It is one part of the control-plane quota, and not the decision budget, which counts one controller's decisions about one object.
_Avoid_: Rate limit, throttle, token bucket, write quota

**Allowance**:
A write budget's second level. It refills at the tenant's whole budget, holds ten minutes of it, and is charged only for the writes a spent budget never refuses: a changeset of deletes, or one that only changes child tenants' budgets. Admission refuses such a write while the allowance is at or below zero (Q0104).
_Avoid_: Burst, reserve, overdraft

**Query worker**:
A process outside the control plane that runs one tenant's queries under operating-system limits, and says what time its data is from. Where it reads is not yet decided. A query is charged to the tenant its actor authenticated as.
_Avoid_: Executor, query sandbox

**Offer**:
A tenant's grant that lets other tenants, or a peered cluster, refer to one of its objects.
_Avoid_: Export, share, publish

### Workloads

**Workload**:
An object declared to run on the cluster. Container, VM and WASM module are the kinds of workload.
_Avoid_: Service, deployment, app

**Helper**:
A part of an instance that supports the main part and shares its network identity and volumes. Each part runs its own image.
_Avoid_: Sidecar, init container, second container

**Priority class**:
One of a small fixed set of named levels of importance for a workload.
_Avoid_: Priority, priority number, QoS class

**Isolation class**:
What stands between an instance and other instances, and who provides it: Sandbox (a user-space kernel on the node), MicroVM (a kernel of its own, in a virtual machine the cluster makes) or Whole machine (a machine of its own). No instance runs without one.
_Avoid_: Runtime class, sandbox type

**Whole machine**:
The isolation class in which an instance has a machine to itself and runs on that machine's kernel. The machine's own boundary, its provider's hypervisor or its hardware, is the isolation.
_Avoid_: Plain container, host class, bare-metal class, dedicated VM, dedicated machine (that is a tenant's level of separation)

**Performance class**:
What a workload needs of the speed of system calls and disk syncs where it runs: `general` or `database`. Left out, it is `general`.
_Avoid_: QoS class, tier, instance type, node selector, standard (that is a priority class)

**Qualification**:
The cluster's statement that a combination of a node's facts and an isolation class meets a performance class. It is a table of the root tenant's, never a node's own claim.
_Avoid_: Label, taint, toleration, node selector, benchmark score

**Change effect**:
What changing a field does to running instances: live, restart or replace.
_Avoid_: Immutable field, update strategy

**Move**:
Relocating an instance to another node, live or by stopping and copying it.
_Avoid_: Migration, eviction, reschedule

**Rollout**:
A controller's decision about how instances move from one revision of a workload to another.
_Avoid_: Deployment, release, update

**Job**:
A workload that runs to completion. A job whose process exits 0 is done, and is not started again until a change needs a new placement generation.
_Avoid_: Task, batch job, run

**Hold**:
A workload's state of being kept stopped, with its volumes in place, while its data is restored. A held workload's instance is stopped within its stop grace and none is placed; it is neither failing nor in backoff. Only a changeset that names the hold as none lifts it; a put that leaves the hold out while it stands is refused, and so is a lift while a volume in the workload's tenant is still being made from a backup. "Lift" is the end of a hold, as it is the end of a Held control plane.
_Avoid_: Pause, suspend, scale to zero, cordon, sleep

**Declared file**:
A file a workload declares by path, content, mode and owner. It belongs to the workload's revision. Its content is held once in the tenant, as a file content, and the placement copies the file's path, mode, owner, size and a reference to that content. The node writes it where only root reaches and binds it read-only at its path in every instance, so an instance cannot change it. A change to one is a restart.
_Avoid_: ConfigMap, config volume, mounted file (a mount is a volume's)

**File content**:
The bytes of a declared file, held as an object of their own in the tenant of the workload that declares them, once for each distinct content, and named by their SHA-256. A declared file refers to it. It is never shared, found or counted across a tenant's line: another tenant that declares the same bytes holds its own. Only the turn writes one, from a workload's declaration, and it removes one in the entry that drops its last use by a live workload; a person neither writes nor deletes one. A tenant's files quota bounds the bytes of the contents it holds. A node is given a content only for an instance placed on it.
_Avoid_: Blob, artifact (an artifact is large data in the artifact registry)

**Node's copy**:
The file contents a node holds, one folder for each tenant that only root reaches, each content named by its SHA-256. The node checks a content's bytes against its digest and size before it writes them, and keeps a content only while an instance of its assignment set uses it.
_Avoid_: Cache (it is never shared across tenants and holds only what the set uses)

**Gang**:
A set of instances that are placed all together or not at all.
_Avoid_: Pod group, co-scheduling group

**Job queue**:
A waiting line of jobs that the scheduler admits as capacity allows.
_Avoid_: Queue on its own, which also means a message queue

**Instance**:
One running copy of a workload. It keeps its identity when it moves to another node. Its name is its workload's, `/0-` and the end of the workload's identity, so that of a workload made again under its name meets no other.
_Avoid_: Pod, replica, task

**Container**:
The kind of workload whose instances run OCI images: a main part, and sometimes helpers.
_Avoid_: Using "container" for a part of an instance

**VM**:
The kind of workload that is a long-lived virtual machine with its own disks and operating system. It is always exactly one instance.

**WASM module**:
The kind of workload that is a WebAssembly module, isolated from its node.
_Avoid_: Component, function

**Gateway class**:
The fixed set of abilities a gateway has (Built-in, Cloud L4, Managed L7 or Tunnel), implemented by a provider fully or not at all.
_Avoid_: Ingress class, ingress controller

**Domain**:
A DNS name a tenant has been granted, declared once as one object. Routes whose hostnames fall under it get their certificate, and their DNS record if the domain asks, from it. Not to be confused with a failure domain, which the documents use only in that compound.
_Avoid_: Zone, certificate provider, issuer, external DNS

**Cluster's own domain**:
The one domain in a cluster whose certificates are `cluster`, under `.internal`. The route authority issues its certificates, and no DNS resolves its names.
_Avoid_: Internal domain, local domain

**Given hostname**:
A DNS suffix set on a tenant's object by whoever writes it. A host under it is routed only by that tenant or a tenant below it, and a tenant given hostnames, or below one, routes only under them. Not a Domain, which is declared once with its certificates and records.
_Avoid_: Domain, delegation, zone, claim

**Route**:
A declared way to reach a workload from outside the cluster, stating its hostname, who may use it (public, signed-in, signed-in and in one of its groups at the identity provider, or members) and where it is reachable from (internet or private). It uses a gateway of its own tenant or one offered to it.
_Avoid_: Ingress, service, load balancer, endpoint

**Sign-in**:
As an object, `sign_in`: a person's admitted browser, at every gateway with a sign-in host. It is written by `sign-in admit` with that person's own token, and is sent to gateways until its end, its deletion, or the end of the person's own right, when their last token is removed or runs out. A built-in sign-in's browser is admitted by a code it shows; the code opens nothing in another browser. Its code opens a gateway for five minutes after its admit, once, and no other live sign-in holds the same code. Signing out in the browser ends it at every gateway. A person whom an identity provider vouches for gets the same object from the exchange of the provider's code, with the provider's issuer, its name for them and their groups, and no code. They are no person of the cluster, whatever their name. The word also names the act of signing in.
_Avoid_: Login, session (that is a node's), cookie

**Admit**:
To make a sign-in for a browser by typing the code it shows, with `nextgen sign-in admit`. A code a live sign-in holds is not admitted again.
_Avoid_: Approve (that is a changeset's), log in

**Sign-in host**:
The host, one label below a domain that obtains certificates, where a gateway shows its code to a browser that is not signed in. A browser reaching a route that signs people in is sent there and back, so a device that finds the route by a hosts line needs the sign-in host's name too.
_Avoid_: Login page

**External destination**:
A name, an IPv4 prefix or the public internet, with a port, that a workload declares it calls. Undeclared destinations are blocked unless the tenant's outbound is open.
_Avoid_: Egress rule, external service, endpoint, allow list

**Attached network**:
A network outside the cluster, present on certain nodes, that a workload with a grant joins with an address of its own. Traffic on it is outside the cluster's call rules.
_Avoid_: Second interface, VLAN attachment, host network

**Exit**:
A tunnel to an outside VPN provider that carries all the outbound traffic, name lookups included, of the workloads that declare it. The node holds the tunnel, outside every instance, and a workload that declares an exit has no other way out.
_Avoid_: Egress gateway, VPN sidecar, proxy

**Cut-off behavior**:
When the control plane replaces an instance on a node it cannot reach: Stay, Replace after lease or Replace now, as a workload's `cut_off` declares. Replace now is declared, never inferred: a workload with no volume that says nothing is Stay. The cut-off instance itself keeps running in every case. The first build has Stay and Replace now, Replace now only for a workload with no mount; with nothing to fence, two copies run while a cut-off node stays up.
_Avoid_: Toleration, eviction timeout, partition policy

**Lease**:
How long the control plane waits after losing contact with a node before it replaces an instance there under Replace after lease.
_Avoid_: Lock, heartbeat, fencing token

**Session**:
One period of contact between a node's agent and the control plane. The control plane orders each node's sessions by a number, the recovery generation, the leader's term and a counter, which needs no write, and by the agent's incarnation, which is stored. Only reports in the node's current session count. A node that has not been heard since the control plane started is *not heard yet*; one whose session has expired is *silent*. A session expires on a clock that stops while the control plane does not run, never sooner than a grace period after it starts or resumes.
_Avoid_: Registration, agent connection

**Agent incarnation**:
The identity a node agent makes once and keeps across its own restarts. It is bound to the node key, and the log records which incarnation holds each node.
_Avoid_: Agent ID, boot ID

**Node key**:
A node's private key, made on the node and never leaving it. The node proves it in every session, and removing the node discards it.
_Avoid_: Node certificate, join token, bootstrap token

**Peer**:
Another node that a node is told of for the encrypted path between nodes, with its mesh key (not its node key), its endpoint, its node address and the addresses of the instances there that this node may exchange packets with. A node is told only the peers its own placements need: a call, a caller, or a route whose gateway or backend is on that node. Not Peering, which is between clusters.
_Avoid_: Neighbor, mesh member

**Cluster authority**:
The cluster's own certificate authority. Its key is derived from the secrets root key, and it signs the control plane's certificate, which nodes and tools pin. In the design it also certifies each node key, for the TLS connection between two nodes from which the mesh takes its preshared key; that is not built. The route authority is a second key derived the same way. Its root vouches only for names under the cluster's own domain, and it signs the certificates of routes that say `certificate: "cluster"`. A gateway gives that root to any device that asks.
_Avoid_: CA, cluster CA, root CA

**Supervisor**:
The process that runs one execution of an instance. It outlives the node agent, keeps the execution's output and records how it ended. One that is lost takes its execution with it, whose end then reads as lost.
_Avoid_: Shim, conmon, container monitor

**Execution**:
One start of an instance on a node, with an identity the node makes. An instance has one or more: while a change starts the next, the one before it still answers. An execution belongs to one placement generation, and a cut-off node's restart is a new execution at the same one.
_Avoid_: Attempt, container, run (that is a backup's)

**User range**:
The 65,536 user numbers on a node that belong to one instance. Uid 0 inside the instance is the first of them, and is nobody else's number on the node.
_Avoid_: Subuid, user namespace (that is the kernel's mechanism)

**Fetcher**:
The program that turns a declared image into one read-only file on a node, with no privilege.
_Avoid_: Puller, image service, runtime

**Edge**:
The program on a node that serves its gateways, its relay for IPv4-only ports and its name lookups, each in a process of its own, with no privilege. The relay takes a connection only after the node's rules have let its caller through. It is also the proxy for a tenant's calls.
_Avoid_: Ingress, sidecar, load balancer

**Node facts**:
What a node has and can enforce, such as its memory, its room and its isolation classes: published by the node and stored as a decision about it, written when a value changes enough to matter. A controller reads the decision and not the session.
_Avoid_: Node status, capacity on its own, capability number

**Drain**:
Emptying a node of running instances before it goes offline. In the design each instance moves where its isolation class and volumes allow and is stopped otherwise. The first build only stops: at a machine shutdown, each instance on the node gets TERM and is killed after its stop grace, and stays placed there.
_Avoid_: Evict, cordon, shutdown hook

**Output**:
What an instance's processes write to standard output and standard error, kept on its node for the running execution and the last ended ones, and read through the API from the node. It is an observation and is never stored.
_Avoid_: Logs, except as the command's name; log (that is the store's log)

**Position**:
A place in one execution's output: the count of bytes the execution wrote before it. It stays true when the node rotates its files, so a reader that falls behind is told how many bytes it lost, in place.
_Avoid_: Offset, cursor (that is a watch's), line number

**Protocol version**:
A numbered shape of the node protocol, with a pinned schema. A node and the control plane speak the highest version both have. Within a version, a node also publishes what it can enforce, as facts, and is sent nothing that rests on a fact it did not publish.
_Avoid_: Schema hash

**Assignment set**:
What one node is told to run: every instance placed on it, with what each needs from the control plane. A declared file is in it by its digest and size, and the node asks for a content it lacks. It is sent in parts, whole or as the changes from the version the node has, and applied whole, and it has no size limit. It is derived from the placements and is not a decision.
_Avoid_: Assignment on its own (the placement is the decision), pod spec, desired state

**Frame**:
One message of the node protocol, at most 1 MiB. What is larger, a declared file's content or an instance's output, travels on a second connection.
_Avoid_: Packet, chunk, page (that is a list's)

**Withheld**:
Said of an item the control plane leaves out of a node's assignment set because it rests on a fact the node did not publish; the object that was left out says why. A list's answer also says withheld, of rows the asking token may not read, and a plan says it of a reference to a name in a tenant that token may not read, whether or not the name exists.
_Avoid_: Dropped, skipped, throttled

**Limit**:
The most memory that an instance's sandbox may take on its node, with all that runs in it: the workload's declared memory, which is the application's, and a part for the sandbox. It is worked out when the instance is placed and kept in the placement.
_Avoid_: Memory limit for the declared memory, request, reservation

**Charge**:
The memory that a placement takes of what its node may be given: the instance's limit, and a part for its supervisor and its secrets. It is no less than that of the placement before while an execution of that may run, and stands for an instance that is being stopped until its node has nothing of it. It is kept in the placement, and admission adds up a node's charges. A tenant's quota counts declared memory instead, and for what may still run what that declared. Log bytes are charged to a tenant too, which is its usage.
_Avoid_: Request, footprint

**Placement generation**:
A number on an instance that advances with each new placement, including each restart the control plane decides. Only reports at the current placement generation count toward the instance's health. It is neither a revision of the declaration nor a volume's epoch.
_Avoid_: Attempt, restart count

**Epoch**:
The authority to write a Portable volume, which the control plane grants and records in the store as a number, advanced whenever that authority moves: a replacement, a move, or running degraded on one copy. An advance needs a majority of the volume's voters. A copy that has lost its voters' backing cannot complete a write. On DRBD the copies carry the epoch in DRBD's generation identifiers, not as a number. The epoch does not identify a volume's state, because writes do not move it.
_Avoid_: Fencing token, generation, term

**Witness**:
A node that votes on a Portable volume's epoch but holds none of its data. With a witness, DRBD counts the volume's two copies and the witness as its voters. The control plane proposes every change of holder; whether the holder and the witness may also run the volume degraded without it is not yet decided.
_Avoid_: Tiebreaker, arbitrator, quorum device

**Holder**:
The copy of a Portable volume that takes writes under the current epoch. The other copy is its replica.
_Avoid_: Owner, master

**Voter**:
One of the parties whose majority an epoch advance needs. Without a witness they are a Portable volume's two copies and the control plane; with one, DRBD counts the two copies and the witness.
_Avoid_: Tiebreaker, quorum member

**Log-only member**:
A control-plane member that keeps the store's log and no database. It makes a write durable and can neither decide nor answer a read. An open choice, not part of the design.
_Avoid_: Witness (that is a volume's voter, which holds no data), WAL listener, safekeeper, arbiter

**Objective**:
A declared target for how a workload must behave, such as an error rate or a response time.
_Avoid_: SLO, alert, threshold

### Storage

**Volume**:
Storage attached to an instance, of exactly one class: Portable, Pinned or Shared.
_Avoid_: Disk, PVC, persistent volume, mount

**Portable volume**:
A volume that can be snapshotted, cloned and moved, and so follows its instance.

**Memory image**:
The saved memory and process state of a sleeping or moving instance, written by its runtime. It is valid only on a child of the volume snapshot taken in the same pause, or on a volume still in that state, and that snapshot is never written. It records the runtime build that wrote it and restores only under that build, so a node whose build changes discards the memory images it holds.
_Avoid_: Memory snapshot, VM snapshot

**Memory image digest**:
The digest of a memory image's manifest, which names the runtime build, the image's files and the instance's read-only root by content, and the volume snapshot by the digest of its block map. The store records it, and a restore is accepted only under the digest the store holds. It is a digest of content, not an identity: two memory images of one volume state have different digests.
_Avoid_: Image identity, image ID, checkpoint ID

**Pinned volume**:
A volume that is a raw disk on one node and keeps its instance there. One live workload mounts it.

**Volume label**:
The node's record, written on a volume as it is made, of the volume's identity, its cluster, the tenant path and name it was made for and its filesystem. A node touches only what carries its own cluster's label. It makes nothing beside another store's volume of the same name, and adopts one only with the owner's leave. Not a Label, which is a key and value on an object.
_Avoid_: Tag, except when quoting LVM; label on its own

**Held volume**:
A volume whose device somebody has open still, when the execution it was mounted for is over. Nothing mounts, renames or removes it until the kernel counts nobody, and every workload that mounts it waits. Not a workload's Hold, which a person asks for.
_Avoid_: Locked, busy, stuck volume

**Set aside**:
What becomes of a volume that is deleted or replaced: it stays on its node under another name, with all it holds, until its end, which the control plane decides. What is set aside is a copy, though nothing was copied. Another volume can become of it, which names it by the identity that it had.
_Avoid_: Trash, soft delete, archived, retained volume

**Restore**:
New volumes made from one run of backups, or from each volume's own newest backup when no run has them all, in the place of the volumes that an application has now. It is one changeset, which holds the application's workloads, and a second one that lifts those holds once every volume is made. The volumes of before are set aside. Nothing is written into a volume that is there.
_Avoid_: Rollback (that is of a declaration), recovery, import, in-place restore

**Undo**:
A restore whose volumes become of the copies that one changeset set aside, all of them or none, in the place of what has their names now. What was there is set aside in turn, so an undo can be undone.
_Avoid_: Rollback, revert, take back

**Replace**:
The op of a changeset that ends one object and begins another of the same kind and name, in one entry. It names the object that ends by identity and revision. Not the command `volume replace --empty`, which gives a lost volume's data up and keeps its identity, except where a restore or an undo of that volume cannot finish.
_Avoid_: Recreate, overwrite, swap

**Backup target**:
Where the cluster sends volumes' backups and the store's own. A cluster has one, named `default`, in the root tenant: a restic REST server, written by a credential that cannot delete. Each volume has its own repository there, named and opened by its tenant's identity and its name, so one store writes it. `replacements`, raised by a person, says that the target is a new one and has none of the backups before. Each backup of the store itself is tagged with the store that wrote it.
_Avoid_: Backup location, repository (the restic word for what is at the target)

**Carries on from**:
Said of a store whose backup target names an earlier store (`continues`) whose backups of itself it now writes after, set with `nextgen backup continue`. Until then a store sends no backup of itself where the newest is another store's. Volumes have no such rule: no two stores share a volume's repository.
_Avoid_: Takeover, owner

**Good backup**:
A backup that the node read at the target after the run: that every pack of the volume's repository is there, all of its folders, and the part of its data that the run's record names. It is not one that was restored. R0307 counts from a volume's newest good backup.
_Avoid_: Successful backup, verified backup (nothing restored it)

**Backup set**:
The volumes of one tenant whose workloads are joined by declared calls, in either direction. On one node its members are backed up together at one instant, at the shortest period among them, by one order, and the run is one record in the store that names each member, the instant and how it ended. A person declares nothing to make a set: the calls do. A set whose members are on two nodes is backed up in parts, one instant on each node. A restore takes a set from one instant, or its plan says it does not.
_Avoid_: Consistency group, application backup, snapshot group

**Shared volume**:
A volume mounted by many instances at once. It exists on its own: the cluster attaches it and never creates or deletes it.
_Avoid_: RWX, ReadWriteMany, NFS volume

**Bucket**:
A named store of files reached over the network, used by a workload through a declared dependency.
_Avoid_: S3, object store, blob container

**Artifact**:
An immutable, content-addressed piece of data: an image, a module, a dataset.
_Avoid_: Image, blob, package

### Capacity

**Machine**:
A computer the cluster can use, physical or virtual. It exists before it joins the cluster and while it is powered off.
_Avoid_: Host, server, box

**Node**:
A machine that runs the node agent and has joined the cluster. It is an object in the store, named by its node name, besides the actor it writes as, so other objects can refer to it.
_Avoid_: Host, worker, minion

**Managed node**:
A node that boots the official image, in which the node agent is the whole userland.
_Avoid_: Immutable node, appliance

**Self-managed node**:
A node where the node agent runs on a stock Linux that the operator maintains.
_Avoid_: Hosted node, unmanaged node, bring-your-own node, agent node

**Claim**:
Admitting a machine that was added by hand, by approving a short code it displays.
_Avoid_: Pairing, enrollment, registration, join token, adoption (that is a fresh store taking up what is on its machine)

**Device**:
A piece of hardware on a node that a workload can ask for by its attributes, such as a GPU. It is offered as Dedicated or Shared.
_Avoid_: Resource, accelerator, extended resource

**Trust tier**:
How far a node is trusted with other people's workloads: Attested (the managed image with a TPM-backed identity), Managed, Self-managed or Personal device. A tenant's placement policy states the minimum tier it accepts.
_Avoid_: Hardware-keyed node, trust level, node class, security level

**Lifecycle**:
Whether a node is expected to stay: Stable, Spot (may be reclaimed at any time, like a cloud spot machine) or Intermittent (comes and goes, like a laptop that sleeps). A node that leaves under Spot or Intermittent is away, not failed.
_Avoid_: Spot node, ephemeral node, preemptible node

**Provider**:
An implementation of an interface at the edge of the system, where it meets something it cannot choose for the user.
_Avoid_: Plugin, driver, backend, integration

**Machine provider**:
Where machines come from: a cloud account, or a pool of bare-metal hardware.
_Avoid_: Cloud provider, node pool

### Change

**Changeset**:
A proposed set of changes to objects, submitted as one unit.
_Avoid_: Release, deployment, apply

**Plan**:
The server's evaluation of a changeset: the exact differences it would make and what they would affect.
_Avoid_: Dry run, diff, preview

**Outcome**:
What became of a changeset after it was applied, for each object it changed: converged, failed, superseded by a later changeset, or still progressing. The outcomes controller opens it for each revision the changeset wrote, and decides it once; a superseded outcome names the changeset that first replaced it. `apply` exits 0 only when every outcome of its changeset converged.
_Avoid_: Status, result, rollout status

**Progress deadline**:
How long a changeset's target has to converge before its outcome fails. It is ten minutes of running time, server-wide; a brief failure that recovers within it converges.
_Avoid_: Timeout

**Diagnosis**:
A declared kind of failure, with a stable code, the observed facts, the root cause and a fix. Each diagnosis opens and ends as a decision, at a bounded rate. A workload's stays open until the workload is ready, has another or is gone, whichever revision is placed meanwhile.
_Avoid_: Event, error message, condition, reason

**Warning**:
A plan's prediction that a change will not work as things stand, which does not block it. A rejection is certain and does block.
_Avoid_: Lint, advisory

**Finalize**:
The changeset that records a new cluster version once every control-plane member runs the new release, carrying the release's own changes to its kinds and its controllers' declarations in one log entry, after which rolling back to the previous release is refused. A member halted on an older release blocks it, and a release's applier halts at a finalize entry above its release.
_Avoid_: Commit, activate, complete upgrade

**Release**:
A version of what the platform keeps and speaks: its core kinds, its store's layout and its node protocol. It moves only when one of them does, so several platform bundles can be of one release. Each release declares the kinds and fields its code reads.
_Avoid_: Distribution, binary version

**Declared, not built**:
A kind, field or value that a release's seed holds and its code does not yet act on. Plan refuses it by name, with P0525 or the kind's own code, or, where the value is inert, accepts it and nothing reads it, so nothing half-built is applied.
_Avoid_: Stub, placeholder, feature flag

**Raise**:
Taking a machine to a newer platform bundle by one command, the control plane's machine first and then each node, with the store kept: where the bundle brings a newer release, finalize brings the store forward. It writes a record of itself first, so a raise that is interrupted is finished, or led back, by running it again, and one raise runs at a time on a machine. It can be led back until the new control plane opens its door, and not after. In the first build a release could refuse the store before it; a raise then set the old store aside, never deleting it, and a fresh store adopted what it left.
_Avoid_: Migration, reinstall, fresh install, upgrade

**Platform bundle**:
The one signed file that an install, a join or a raise puts on a machine: every program of the platform, the adopted ones, and the units. It has a number of its own, one higher each time, and names its release. The commands and the pages say "bundle" for it, since they speak of no other.
_Avoid_: Package, distribution

**Runtime**:
What an execution of the Sandbox class runs in: one build of `runsc` with its helpers and the platform's supervisor, in a folder on the node that is named by what is in it. An execution keeps the one it was started with to its end.
_Avoid_: Container runtime, runtime class

**Adopt**:
For a fresh store to take up, on the same machine, what an earlier store left there, only where a check proves it was this cluster's: a volume by the node's volume label and the owner's leave; a person's secret from the kept sealed file under the kept root key, by tenant path and name; a controller's own secret by its mark; a DNS record by its ownership token. Nothing is copied, and nothing a check does not prove is taken.
_Avoid_: Import (that is from an env file), restore (that brings back a whole store), claim (that admits a machine)

**Switch**:
The log entry that makes a large migration's new kind revision current, after its rows were written in chunks. Admission holds new writes to that kind for the moment of the switch.
_Avoid_: Cutover, flip

**Ask**:
A person's request for an action that changes no declared state, such as `nextgen backup now`. The command repeats it for as long as it waits, and the control plane holds it in memory for 30 s after it last came. A controller reads it as it reads a node's report, and the record of what it leads to names it and who asked. It is not a changeset and is not in history. The store's own backup is asked for through a file beside the store instead.
_Avoid_: Job, request object, one-shot changeset

**Request ID**:
An identifier an actor attaches to an apply, so that a retry gets the stored reply instead of applying twice. The operation is part of the request's content, so one ID cannot answer both an apply and an approve. Request IDs are ordered per actor, and a retry whose stored reply has expired is answered as expired.
_Avoid_: Idempotency token, transaction ID, nonce

**Revision**:
One immutable version of one object.
_Avoid_: Version, generation

**Commit time**:
The time the leader gives a log entry: its clock's time, or the previous entry's if that is later, so it never decreases. An as-of time resolves to the last entry at or before it.
_Avoid_: Timestamp

**Read point**:
The log index an as-of answer was read at, with that index's commit time. Every as-of answer names its read point.
_Avoid_: Snapshot time, as-of time, read timestamp

**Running time**:
Time the control plane has spent running. It stops while the control plane is stopped, suspended or paused. Each log entry carries it, so it continues after a restart.
_Avoid_: Uptime, monotonic time

**Recovery generation**:
A number each store restore starts, carried in every revision, cursor, placement, session and credential from the first entry, so nothing issued before the restore sorts after it.
_Avoid_: Generation, epoch, restore count

**Held control plane**:
A control plane restored from a backup that writes nothing outside its machine, no DNS record, certificate order or backup, until a person with the admin role says it is the live one. Reads, serving and sign-in continue. A copy from a backup cannot be told from the original outside the machine, so only that person can decide. Only the restore command holds a copy: a cloned disk or a copied directory is not held.
_Avoid_: Standby, passive, read-only mode, fenced

**Source**:
A Git repository and ref that the cluster evaluates into changesets. A TypeScript file the command-line tool evaluates on a person's machine is a source file, not a source.
_Avoid_: Application, repo, GitOps app

**Source position**:
The file and line a declaration was read from, kept on its revision.
_Avoid_: Location

**Approval**:
An actor's recorded consent to a changeset, for a named proposer: only that actor applies it, and is the writer of what it creates. It is for the person who had the name when it was made, not for another added under it later. One an agent gave names the agent and its person. A changeset needs one only where policy requires it. It binds to the plan's canonical diff, and is applied once.
_Avoid_: Review, sign-off

**Canonical diff**:
The exact form of a plan's differences that an approval binds to, naming every resolved reference by identity. It is derived from the rows the log entry carries, not from the plan's display. An approval stands at apply only if the canonical diff and every check that can reject come out the same.
_Avoid_: Hash, fingerprint, plan digest

**Bundle**:
A content-addressed set of artifacts and configuration that can be carried to another cluster.
_Avoid_: Release, package, chart

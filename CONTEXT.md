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

**Declared object**:
An object that records what someone asked for. It changes only through a changeset.
_Avoid_: Spec, desired state, manifest

**Observed object**:
An object that records what is happening, written by the system and referring to the declared object it belongs to.
_Avoid_: Status, actual state

**Decision**:
An object a controller writes to record a choice it made about a declared object, such as which node an instance runs on or how many instances there are.
_Avoid_: Status, assignment, binding

**Reference**:
A typed link from one object to another. It is unresolved until its target exists, and once resolved its target cannot be deleted while the reference remains.
_Avoid_: Pointer, link, name reference, weak reference

**View**:
The combined reading of a declared object: its declaration, the decisions controllers have made about it, and the current observations.
_Avoid_: Status, summary, state

**Derivation**:
A pure function from objects to objects, evaluated inside a plan.
_Avoid_: Compiler, template, transform

**Controller**:
A part of the system that observes current state and acts on it over time, writing its own objects.
_Avoid_: Operator, reconciler, workflow

**Secret**:
An object that records that a static secret value exists, its immutable versions and who changed them. The values are held outside the store.
_Avoid_: Credential, password, key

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
A person, a source or a controller that makes a change.
_Avoid_: User, principal, subject, client

**Writer**:
The one actor allowed to change a given object.
_Avoid_: Owner, manager, field manager

**Migration**:
The transformation of existing objects that an incompatible change to a kind carries with it.
_Avoid_: Conversion, upgrade

**Cluster**:
One control plane with one store, together with every node joined to it, wherever those nodes are.
_Avoid_: Environment, region, site

**Peering**:
A relationship between two clusters in which each trusts the identities the other issues.
_Avoid_: Federation, mesh, fleet

**Endorsement**:
A cluster's signed statement that it has run a given bundle healthily.
_Avoid_: Attestation, approval, sign-off, health report

### Tenancy

**Tenant**:
A point in a tree of tenants that owns objects, quota and policy. Names are unique within a tenant.
_Avoid_: Namespace, project, account, organization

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
How strongly an instance is separated from its node and its neighbors: MicroVM or Sandbox.
_Avoid_: Runtime class, sandbox type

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
A workload that runs to completion.
_Avoid_: Task, batch job, run

**Gang**:
A set of instances that are placed all together or not at all.
_Avoid_: Pod group, co-scheduling group

**Job queue**:
A waiting line of jobs that the scheduler admits as capacity allows.
_Avoid_: Queue on its own, which also means a message queue

**Instance**:
One running copy of a workload. It keeps its identity when it moves to another node.
_Avoid_: Pod, replica, task

**Container**:
The kind of workload whose instances run OCI images: a main part, and sometimes helpers.
_Avoid_: Using "container" for a part of an instance

**VM**:
The kind of workload that is a long-lived virtual machine with its own disks and operating system. It is always exactly one instance.

**WASM module**:
The kind of workload that is a WebAssembly module, isolated from its node.
_Avoid_: Component, function

**Route**:
A declared way to reach a workload from outside the cluster, for one audience: Members, Authenticated or Public.
_Avoid_: Ingress, service, load balancer, endpoint

**Cut-off behavior**:
What happens to an instance when its node cannot reach the control plane: Stay, Replace after lease or Replace now.
_Avoid_: Toleration, eviction timeout, partition policy

**Lease**:
A time-limited permission for an instance to run, which lets a cut-off copy stop itself before a replacement starts.
_Avoid_: Lock, heartbeat, fencing token

**Objective**:
A declared target for how a workload must behave, such as an error rate or a response time.
_Avoid_: SLO, alert, threshold

### Storage

**Volume**:
Storage attached to an instance, of exactly one class: Portable, Pinned or Shared.
_Avoid_: Disk, PVC, persistent volume, mount

**Portable volume**:
A volume that can be snapshotted, cloned and moved, and so follows its instance.

**Pinned volume**:
A volume that is a raw disk on one node and keeps its instance there.

**Shared volume**:
A volume mounted by many instances at once.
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
A machine that runs the node agent and has joined the cluster.
_Avoid_: Host, worker, minion

**Managed node**:
A node that boots the official image, in which the node agent is the whole userland.
_Avoid_: Immutable node, appliance

**Self-managed node**:
A node where the node agent runs on a stock Linux that the operator maintains.
_Avoid_: Hosted node, unmanaged node, bring-your-own node, agent node

**Adoption**:
Admitting a machine that was added by hand, by approving a short code it displays.
_Avoid_: Pairing, enrollment, registration, join token

**Device**:
A piece of hardware on a node that a workload can ask for by its attributes, such as a GPU. It is offered as Dedicated or Shared.
_Avoid_: Resource, accelerator, extended resource

**Hardware-keyed node**:
A node with a security chip that can protect keys, and so may hold secrets for use while cut off.
_Avoid_: Sealed node, trusted node, TPM node, secure node

**Spot node**:
A node that may leave at any time and is away, not failed, when it does: a developer laptop, a spot machine in a cloud.
_Avoid_: Ephemeral node, preemptible node, intermittent node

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
What became of a changeset after it was applied: converged, failed or still progressing.
_Avoid_: Status, result, rollout status

**Diagnosis**:
A declared kind of failure, with a stable code, the observed facts, the root cause and a fix.
_Avoid_: Event, error message, condition, reason

**Warning**:
A plan's prediction that a change will not work as things stand, which does not block it. A rejection is certain and does block.
_Avoid_: Lint, advisory

**Revision**:
One immutable version of one object.
_Avoid_: Version, generation

**Source**:
A Git repository and ref that the cluster evaluates into changesets.
_Avoid_: Application, repo, GitOps app

**Approval**:
An actor's recorded consent to a changeset, required by policy before it can be applied.
_Avoid_: Review, sign-off

**Bundle**:
A content-addressed set of artifacts and configuration that can be carried to another cluster.
_Avoid_: Release, package, chart

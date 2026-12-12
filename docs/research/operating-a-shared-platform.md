# Operating a shared platform: what one multi-tenant Kubernetes platform went through

Compiled on 2026-12-12. This note studies one shared machine-learning platform on Kubernetes. A small team ran it for several outside teams, each of which shipped its own software to it. The aim is to test the design against the day-to-day work of a platform team, as [operating-a-small-cluster.md](operating-a-small-cluster.md) tests it against one home control plane. The platform, its operator, its tenants and its cloud are not named. Names, addresses, account details and dates are left out.

Sourcing: the facts are the operator's own account of running such a platform, generalised; nothing here was read from a ticket system for this note.

Each problem below is written as what was met and what it taught, as a class of problem a platform of this shape meets. None is a claim about what is true of that platform now. Statements marked "Inference" are this note's reading. Anything not checked is under "Not verified". Kubernetes' own terms are used for the platform as it was, and the glossary's terms for the design.

## Summary

- **Most of what hurt came from the layering, not from scheduling.** Four tools each held part of the truth: an infrastructure tool, a chart renderer, a GitOps tool and an operator. They overwrote each other, applied in halves and reported different states.
- **The state model answers the largest group.** One writer per object, a changeset with a plan, typed references, outcomes from evidence and the cluster version in the log answer 21 of the 46 problems below. The first build shows 9 of those.
- **Ten problems have no answer in the design.** They are:
  - backups of a volume or a database, and a diagnosis when one goes stale
  - how a third party's software is packaged, and how it binds to a database
  - registry credentials, and trust roots for a network that inspects TLS
  - capacity a cloud cannot supply
  - cloud resources that sit beside the cluster
  - a workload that starts other workloads
- **What the tenants asked for is what the design gives up.** A notebook hub, a Ray operator, a workflow engine and model serving are each built on the Kubernetes API ([ADR 0007](../adr/0007-import-only-compatibility.md)).
- **Every release was a small change with a large cost around it.** One file changed, a pin and some digests. The cost was the secret made by hand, the image nobody could check, the quota the defaults missed and the review by a team that could not see the result until production.

## The platform

- **Clusters.** Two clusters on one cloud's managed Kubernetes service, in a region where GPU capacity was scarce: production, and a copy for testing.
- **Installer.** A command-line tool that wrapped OpenTofu and Helm and bootstrapped Argo CD. It was run by hand from a bastion, with no pipeline.
- **Delivery.** Argo CD, with an application of applications, from a self-hosted Git server. Each tenant's software was pinned by a commit and by image digests in a private registry.
- **Shared services.** Keycloak, Envoy Gateway and an operator whose one custom resource wired a route, its certificate and its OIDC client.
- **Tenants.** Several outside teams, each shipping its own Helm chart, and one in-house application with an API, a UI, Ray and Postgres. Each tenant got:
  - a namespace, a quota, NetworkPolicies and admission policies
  - a tainted CPU node group and a tainted GPU node group, both pinned to one zone
  - a bucket, reached through the cloud's identity for workloads
  - its own JupyterHub
- **Access.** The API endpoint was private, and only the platform team could reach production.
- **Constraints.** All outbound traffic passed a proxy that inspected TLS and applied data-loss rules. Tenants and hubs had no internet access by default. It was an environment where a control counts only with audit evidence.

## The work

The work sorted roughly as follows, largest first.

| Share | Work |
|---|---|
| The largest share | Releases of tenants' software, and their review |
| A large share | Tenant isolation and security: network policy, placement policy, bucket and endpoint policies, audit logs |
| Some | Storage: a replicated storage system lost and removed, shared file systems, buckets, snapshot policy |
| Some | A notebook hub for each team |
| Some | GPU node groups, capacity and cost |
| Some | Add-ons: model serving, a workflow engine, a dataset browser, a gateway upgrade |
| Some | Installer upgrades and fixes sent upstream |
| The rest | The in-house application, identity and user sync |

A busy tenant could ship several releases a month.

## What hurt

### 1. One apply for everything

- **A change to one node group applied the whole configuration.** A larger root disk, a higher node limit or a label was a full apply behind a "stop if any other group changes" check and a maintenance window. An apply with no target would have replaced the bastion.
- **Hand fixes reverted.** Each apply put back what a person had changed by hand: tolerations on the GPU operator, settings of the storage system, a trust patch on the GitOps tool, the control plane's log types. The production runbook grew a section named "What reverts on every deploy".
- **An apply with no change in the configuration replaced every node,** because the node image was not pinned. It happened more than once.
- **A stale local configuration would have uninstalled the storage system, deleted a live shared file system and dropped a node group with its data.** Nothing compared the configuration with the live cluster.
- **Nobody knew which installer version had last run.** The repositories pinned one version and the clusters ran another, several minor releases later. The answer decided whether the tenants' node groups would be replaced.
- **Regenerating the installer's templates overwrote local edits** and committed straight to the delivery branch. So production came to run infrastructure several minor releases ahead of its application templates.
- **An upgrade between minor releases needed a pre-flight read of the diffs.** One upgrade held a forward-only database migration of the identity provider, pruned custom resource definitions, and a namespace pruned and made again.
- **Applies were run by hand.** A merged change could sit unapplied, and Git and the cloud then disagreed.

### 2. Storage and backups

- **A node group update ended both storage nodes.** A PodDisruptionBudget blocked the drain, the update was forced, and volumes were lost. A reproduction faulted every volume within a minute, the identity provider's database among them.
- **The same budgets gave failed applies in a row,** each about half an hour. The infrastructure tool stopped before the chart and delivery stages, so infrastructure and cluster software disagreed.
- **Backups failed silently for five weeks.** An hourly snapshot job reached the storage system's limit of 250 snapshots on several volumes. The failed snapshots never appeared as a failed backup. It was found by chance, in the pre-flight of an upgrade.
- **Moving data to another storage class took it out of the backups,** which selected volumes by the default storage class. Tenant databases on the new class were left with no backup, and nothing said so. The lesson: a backup chosen by class loses whatever leaves the class, with no sign.
- **The identity provider's database was one instance** whose only backup was the storage system's, and its disruption budget blocked every drain. A one-copy database under a shared service is both a drain that cannot finish and a single point of loss.
- **Block volumes belonged to one zone,** so tenants' node groups were pinned to one zone and an outage of that zone was accepted.
- **The storage system's own pods reserved about 12% of the CPU on every node,** including tenant and GPU nodes that held none of its data. On a tenant's node that left no room for the tenant's hub.

### 3. GPU node groups and capacity

- **The GPU operator did not tolerate the tenants' taint.** No tenant GPU node advertised a GPU. Pods stayed pending, the autoscaler added a node, and that node had no GPU either. This blocked tenants' GPU work for weeks, and each apply removed the hand fix until a fix shipped upstream.
- **Scale from zero did not trigger.** The tenants' charts selected nodes by a label that exists only once a GPU node is up. Without an accelerator hint on the node group, the autoscaler could also add two nodes while the device plugin started.
- **The cloud had no capacity.** Launches failed for about two hours. Capacity was then held by reservations, obtained by a retry loop on the bastion, one of which took about two hours. A reservation is billed while idle, and a node update's extra node can land outside it.
- **Parking a node group at zero fought the configuration.** Each park was a Git change that applied nothing, a hand command and a wait, and a later apply brought a node back.
- **So the test cluster went unused, and releases went to production first.** Each test run cost a day of unparking. A test environment that is dear to wake is one nobody uses, and production becomes the test bed.
- **The default 20 GiB root disk was too small for GPU images.** A node group's disk had a size and nothing else: no type, no rate.
- **A hub's default start timeout of 300 s was too short** for a GPU node scaling from zero. It was raised to 900 s.

### 4. Releases of tenants' software

- **Secrets were made by hand, outside Git.** Each tenant secret and API key was made in the cluster by a maintainer. A release that added keys had pods waiting in `CreateContainerConfigError` until someone acted.
- **Pull credentials were made by hand in every namespace,** and the registry's name had to match the image reference exactly, port included.
- **A reviewer could not check an image before the sync.** The registry refused anonymous reads, so a missing image was found in production as `ImagePullBackOff`, and a chart could come from a server the reviewer could not read.
- **A chart's defaults missed the tenant's quota and node groups.** A service was killed for memory again and again at its limit. A release needed more CPU than its tenant's quota. A job asked for a GPU against a GPU quota of zero.
- **Every pod of a tenant needed a node selector.** The Kubernetes version in use served no mutating admission policy, so pods could not be pinned for the tenant. The placement policy ran in warn mode for weeks while each team changed its chart.
- **A tenant's database migrations went forward only,** so a rollback was a restore. A release waited on a dump taken by hand. A hook that dumped before each sync replaced it, with the delivery tool's quirks: a change to a hook alone never runs, and a "keep" annotation does not stop a prune.
- **A model download looped.** It ran under the wrong service account, wanted static bucket keys and fell back to a public site the tenant could not reach.
- **Charts hard-wired service accounts and names** that collided with what the platform gave each tenant.

### 5. State that misled

- **The operator's resource reported ready while broken:** ready while serving 404 under a colliding name, the certificate ready while its listener was refused, sign-in ready while its policy was in conflict.
- **Sync waves order creation, not readiness.** A rebuild from nothing failed on its first syncs and needed syncs by hand.
- **Some charts stayed out of sync for good,** which hid real drift. A gateway object two controllers both wrote was one of them.
- **The hub restarted on unrelated commits** and signed everyone out. Its chart generated secrets at render time, so each render differed.
- **A failed apply was slow to show.** The installer waited out its whole timeout on pods already in a final state.
- **An operator did not replace its pods when their template changed,** so they were deleted by hand.

### 6. Identity and access

- **A change of access took three merge requests in strict order,** a sync run by hand, a wait of about ten minutes and a new sign-in. Until then the user got 403.
- **Disabling a user did not end a session already open.** Where access is checked only at sign-in, a session outlives the grant it was opened under.
- **The identity provider's public name did not resolve inside the cluster.** Every application and every gateway policy pinned token endpoints to an internal address.
- **The operator owned each application's OIDC client and could not declare roles on it.** Roles added by hand were deleted when the application was renamed or turned off. A client had one callback path, so a hub behind sign-in needed two.
- **The identity provider's realm was set up once and never converged.** Later changes were made by hand, and regenerating templates reverted them.
- **Calls between services were authorized by a shared header value** set by hand. A shared value says that a caller knows it, not which service called.

### 7. Network isolation

- **Enforcement of NetworkPolicy was off by default** and had to be turned on by hand on each cluster. A rebuild would have dropped every tenant's isolation without a sign.
- **The platform's own namespaces shipped no policies,** so the team wrote and kept a policy for each.
- **A rule written to let a tenant reach the API server named the whole private network's range.** A rule that names a range to reach one service reaches everything in the range.
- **A tier that blocked tenants from the identity provider needed an exception** for each application that validates tokens.

### 8. Images and outbound traffic

- **The inspecting proxy broke trust.** Notebooks failed certificate checks until a combined bundle of trust roots was distributed to them. The data-loss rules blocked uploads to the registry.
- **Each new upstream started with an investigation** of whether it could be pulled at all.
- **A notebook image of over a gigabyte was slow on first start.** The pre-puller was off because it counted against the tenant's quota.
- **A bucket mounted as a file system had no rename or append,** which broke notebook saves.

### 9. Seeing what happened

- **There was no log or metrics backend.** A team could not read its own logs, every debugging session went through a maintainer, and a pod's logs went with the pod. Logs that would have settled a tenant's complaint were lost at a rollout. Where nothing keeps output past its pod, the evidence of a fault goes with it.
- **The telemetry collector did not run on tainted nodes,** which was every tenant node.
- **The audit log setting reverted at each apply,** and its retention was fixed.
- **Pod security was held at the middle setting,** because moving to the strict one needed audit evidence that did not yet exist. Where a control counts only with evidence, the evidence has to come first.
- **A tenant's fault history was rebuilt from the cloud's audit trail and chat.**

### 10. The cloud account and the way in

- **An account-level control made a standard infrastructure resource fail.** A bucket policy that denied access from outside the private network made the infrastructure provider read a refusal as "not found" and plan to make the buckets again.
- **A workload's cloud identity had to be associated before its pod started.** When an association was never applied, the workload ran without its bucket.
- **Every live check was slow.** A shell stream cut off after tens of megabytes, and an expired sign-on made the command-line tool print nothing, with no error.

### 11. What the tenants wanted

- **Add-ons waited on the cluster's version.** Model serving in its serverless mode needed a later Kubernetes minor release, and the upgrade waited on the storage problem in section 2.
- **Each thing asked for was built on the Kubernetes API:** a notebook hub that starts a pod per user, a Ray operator, a workflow engine and model serving.

## The design's answer to each

Classes:

- **Answered**: the design does something about it.
- **Answered in part**: it answers one part and leaves another.
- **Answered differently**: a different approach, with its cost.
- **Same weakness**: the design has the same exposure.
- **Not addressed**: nothing in the design covers it.

"First build" says whether release 8 shows the answer: built, part or no.

| Problem | Class | The design's answer, and its cost | First build |
|---|---|---|---|
| A change to one node group applies everything (1) | **Answered** | Machines and nodes are objects, a changeset names what it changes, and its plan shows everything it touches ([Nodes](../design.md#nodes), [Autoscaling](../design.md#autoscaling)). Machine providers are recommended, not decided. | No |
| Hand fixes revert (1) | **Answered** | One writer per object: no second tool rewrites an object, and a fix is a changeset by its writer ([ADR 0004](../adr/0004-one-writer-per-object.md)). Cost: someone who is not the writer cannot patch it in an emergency. | Built |
| An apply with no change replaced every node (1) | **Answered** | A node's image is versioned, and an upgrade is a planned change whose plan lists the nodes that reboot ([Nodes](../design.md#nodes)). Inference: no document says that a changeset with an empty plan writes nothing. | No |
| A stale configuration would have deleted live storage (1) | **Answered** | Deleting a volume a workload mounts is refused, naming the workload, and an approval binds to the exact diff ([ADR 0008](../adr/0008-identity-references-and-deletion.md), [ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). A Shared volume is attached and never made or deleted by the cluster ([ADR 0006](../adr/0006-volume-classes.md)). Cost: storage no object names has no protection. | Part: Pinned volumes; a source file deletes nothing |
| Nobody knew which version last ran (1) | **Answered** | The cluster version is recorded in the log at finalize, and every member and node checks its release against it ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)). | Built, one member |
| Regenerated templates overwrite local edits (1) | **Answered differently** | Nothing is rendered into a repository. A kind's defaults live in the kind, a release changes its own kinds through finalize, and a layer overrides in the source ([Authoring](../design.md#authoring)). Cost: how a third party's package is reused is open. | Part |
| An upgrade needs a pre-flight read of diffs (1) | **Answered** | A release declares the kinds and fields its code reads, brings a store forward or refuses it with a plan, and contracts only a release later ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)). | Part: releases 3 to 8 each refused the earlier store and were raised on a fresh one |
| A failed apply left two layers disagreeing (1, 2) | **Answered** | A changeset commits whole or not at all, and work outside the store is a step record that goes on from current state ([ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md)). Cost: "a change can be half done around a changeset, though not inside one". | Built for the store; crash points outside it are untested |
| A drain blocked by a disruption budget, then forced (2) | **Answered in part** | A planned disruption waits for a second current copy of a Portable volume, the plan names the volume, and a person may go ahead ([ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md)). Nothing limits how many of a workload's instances a planned move may stop at once, and no diagnosis is named for a drain that waits. | No |
| Both storage nodes went and volumes were lost (2) | **Answered** | A volume's copies and its witness sit on different nodes, checked at every placement, and a lost volume is never replaced silently ([ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md), [ADR 0006](../adr/0006-volume-classes.md)). Cost: DRBD is outside mainline Linux, and the rules are unproven on hardware. | No; the lost-volume rule is built |
| Backups failed silently for five weeks (2) | **Not addressed** | The store's own backup is a timer, and the plan warns when it has no outside target. A volume or a database has no backup object, no schedule and no diagnosis for a backup's age; a workload's own dumps stand in ([The control plane itself](../design.md#the-control-plane-itself), [Still open](../design.md#still-open)). | No |
| Data moved to another storage class left the backups (2) | **Not addressed** | The same. Principle 4 would have the plan say so, if a backup were something declared. | No |
| Zonal block volumes pin a tenant to one zone (2) | **Same weakness** | On a cloud, cloud block storage is a Portable provider with stop-and-copy moves, and the default provider replicates "in the same site" ([Volumes](../design.md#volumes)). | No |
| The storage system reserves CPU on every node (2) | **Answered differently** | Storage plumbing is part of the node agent, not a workload on each node ([ADR 0013](../adr/0013-isolation-classes.md)). Cost: unmeasured, and every node carries the agent. | No |
| A database left with no backup, and forward-only migrations (2, 4) | **Answered in part** | A workload is held while its data is restored, and a volume can be forked before a change ([Workload unit](../design.md#workload-unit), [Volumes](../design.md#volumes)). Databases run on top, issued credentials are not designed, and nothing ties a rollout to a snapshot. | Part: the hold, and a restore from a dump |
| The GPU operator did not tolerate a tenant's taint (3) | **Answered** | There are no taints. A device is an object its node writes, device plumbing is in the node agent, dedicated machines are a setting on the tenant, and explain says why an instance is not placed ([Devices](../design.md#devices), [Tenancy](../design.md#tenancy)). Cost: a driver built for every kernel the managed image ships, and NVIDIA only in the Sandbox class. | No; the GPU experiment has not run |
| Scale from zero did not trigger, or added two nodes (3) | **Answered** | A machine provider declares the machine types it may use, and the scheduler asks for a machine when it decides to add instances, "not after pods have failed to schedule" ([Autoscaling](../design.md#autoscaling)). | No |
| The cloud had no capacity; reservations by retry loop (3) | **Not addressed** | The recommended machine provider has five operations. None covers a create that fails for lack of capacity, a fall back to another machine type, or a reservation as an object with a cost. | No |
| Parked node groups; production as the test bed (3) | **Answered** | Node count can reach zero and a powered-off machine stays an object. A nested cluster forked from real state rehearses a change ([ADR 0021](../adr/0021-nested-clusters.md)). | No |
| The root disk was too small for GPU images (3) | **Not addressed** | "Nothing limits what an instance writes to its root filesystem", and no rule sizes or empties a node's image cache ([Workload unit](../design.md#workload-unit)). | No |
| Secrets made by hand hold up a release (4) | **Answered in part** | A reference to a secret that does not exist is flagged in the plan and the workload waits with a diagnosis; `secret generate` makes a value nobody is shown; no value is in Git ([ADR 0029](../adr/0029-secrets.md)). Who in a tenant may set a secret waits on roles, which are recommended, not decided. | Part: secrets are built; every person may change every tenant |
| Pull credentials made by hand (4, 8) | **Not addressed** | The design mentions a registry credential once, in an example diagnosis. No object holds one. | No: "A private image cannot be pulled" (the home cluster plan) |
| An image cannot be checked before the sync (4) | **Answered in part** | The plan warns when "the image does not exist or cannot be pulled", and a bundle carries its images by hash ([Outcomes and diagnoses](../design.md#outcomes-and-diagnoses), [Artifacts](../design.md#artifacts)). The warning needs the control plane to hold the registry's credential, which is not designed. | Part: a missing image is a tested diagnosis |
| A chart's defaults miss quota and memory (4) | **Answered** | Quota is a rejection at plan time, memory is one enforced number, and running out of memory is a tested diagnosis ([Scheduling](../design.md#scheduling)). When quota is charged is open ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). | Part: the diagnosis; no quota on compute |
| Every pod needs a node selector (4) | **Answered differently** | "Workloads never name a pool of nodes", and dedicated machines are a setting on the tenant ([Tenancy](../design.md#tenancy)). | No |
| Each release is a platform merge request, applied by hand (1, 4) | **Answered** | A source per tenant applies automatically or waits for approval of its plan, and the plan can be posted to the pull request ([Delivery from Git](../design.md#delivery-from-git)). | No; approvals are built |
| A third party's chart does not fit the tenant (4) | **Not addressed** | How a package is published and parameterised is open ([ADR 0016](../adr/0016-typescript-as-the-authoring-language.md)), and import is recommended, not decided. | No |
| Ready while broken (5) | **Answered** | An outcome rests on evidence from the placed instance, hostnames are unique so a collision is refused at plan time, and the view never guesses ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)). Limit: the default readiness check shows a listener, not an application that answers. | Built |
| Creation is ordered, readiness is not (5) | **Answered** | A reference may start unresolved and its holder waits, so objects are applied in any order ([ADR 0008](../adr/0008-identity-references-and-deletion.md)). | Built |
| Permanent drift hides real drift (5) | **Answered** | An object has one writer, so nothing else changes what a source wrote, and every default is shown in the plan ([ADR 0004](../adr/0004-one-writer-per-object.md)). | Built; sources are not |
| A hub restarts on unrelated commits (5) | **Answered** | Evaluation is sealed, with no clock and no randomness, so a source gives the same changeset every time; a generated secret is a recorded version; each field has a change effect ([Authoring](../design.md#authoring)). | Built |
| A failed apply is slow to show (5) | **Answered** | A diagnosis opens at once, and the outcome fails at the progress deadline ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)). | Built |
| A change of access is three ordered merges and a new sign-in (6) | **Answered in part** | Grants are objects checked in commit order, and removing a token ends its sessions within a second ([Access](../design.md#access)). How an identity provider's groups become grants is not designed. | Part: tokens |
| The identity provider's name does not resolve inside (6) | **Not addressed** | Where a private route's DNS record is written is open ([ADR 0025](../adr/0025-sign-in-and-route-reach.md)). | No |
| An OIDC client per application (6) | **Answered differently** | The gateway signs people in, so an application needs no client ([ADR 0025](../adr/0025-sign-in-and-route-reach.md)). Cost: an application that insists on its own client has no object for one, and a declared caller reaches the application without the gateway. | Part: sign-in with a test provider |
| Calls authorized by a shared header value (6) | **Answered** | A declared call is authenticated by identity: "Workloads calling each other need no secrets" ([Networking and identity](../design.md#networking-and-identity)). | Part: L4 rules on one node, no mutual TLS |
| Isolation off by default, and lost at a rebuild (7) | **Answered** | A workload reaches only what it declares, default deny needs no policy, and the plan lists every external destination ([ADR 0023](../adr/0023-networking.md)). Cost: a tenant can turn outbound enforcement off. | Built, on one node |
| An inspecting proxy and trust roots (8) | **Not addressed** | No object gives workloads extra trust roots, and nothing sets a proxy or a trust root for the control plane's own fetches of images, certificates and identity provider keys. | No |
| A large image is slow on first start (8) | **Answered in part** | Artifacts are content-addressed and cached on nodes, and a warm pool is recommended ([Artifacts](../design.md#artifacts)). Nothing covers pulling part of an image or who is charged for a cache. | No |
| No log backend; logs go with the pod (9) | **Answered in part** | An instance's output is read through the API from its node, and the last three ended generations are kept; a recent window and export are designed ([Observability](../design.md#observability)). Limits: 1 MiB each, lost with the node, and a tenant's own read needs a grant below the root. | Part |
| Audit settings revert; no evidence for the strict setting (9) | **Answered in part** | Every change records its actor, the log is sealed and chained, and shells and reveals are recorded. There is one setting, the strict one: no unsandboxed class, never root, no added capabilities ([ADR 0013](../adr/0013-isolation-classes.md)). Not covered: a record of reads and of refused requests ("a rejection is not stored"), export, and retention with its cost. | Part: the rule against root is in ADR 0013; the first build does not yet enforce it |
| A refusal read as "not found" (10) | **Not addressed** | Cloud resources beside the cluster are not objects, buckets aside. "The view never guesses" points the right way, and nothing says a provider must tell refused from absent. | No |
| A workload's cloud identity was never associated (10) | **Answered** | A bucket is a declared dependency, access comes from the workload's identity, and an unresolved reference waits ([Buckets](../design.md#buckets)). Identity toward a cloud's own access system is not mentioned. | No |
| A slow way in that fails silently (10) | **Answered in part** | Every answer is structured, a refusal names its rule, and missing news reads as "not yet known". Connect, a shell or a forwarded port, is designed ([Data model and API](../design.md#data-model-and-api)). | No |
| Add-ons wait on the cluster's version (11) | **Answered differently** | The gateway, certificates, policy and autoscaling are in the core, with no matrix of add-on versions ([ADR 0010](../adr/0010-integrated-inside-pluggable-at-the-edges.md)). Cost: software built as Kubernetes controllers does not run ([ADR 0007](../adr/0007-import-only-compatibility.md)). | — |
| A hub, a Ray operator, a workflow engine, model serving (11) | **Not addressed** | Each needs "a new plugin for this platform's job interface", which the design gives one sentence: launch, watch, read output, read the exit status, cancel. A workload has no identity for calling the API, and no kind gives members stable names. | No |

**Count.**

- **Answered:** 21. The first build shows 9 of them, 4 in part and 8 not at all.
- **Answered in part:** 9.
- **Answered differently:** 5.
- **Same weakness:** 1.
- **Not addressed:** 10.

## What this means for the design

### Requirements

1. **Declare data protection.**
   - A backup of a volume or a database is an object with a schedule, a target outside the cluster and a retention.
   - A diagnosis opens when the newest good backup is older than the schedule allows.
   - The plan says when a volume has no backup, and when a change of class would leave one behind.
   - A restore is a demonstration, not a runbook.
2. **Decide what a package is, and what it may ask of a tenant.**
   - The place Helm charts fill: a third party's software with options, pinned by hash.
   - What it asks for is declared and shown in the plan: compute against quota, devices, secrets by field name, routes, buckets, a database.
   - A database it binds to comes with an issued credential, a backup and a way to roll a migration back.
3. **Design the supply of images.**
   - A registry credential is an object a workload refers to.
   - The plan checks an image with that credential.
   - A node's image cache has a size, a clean-up rule and an owner for its cost, and an instance's root filesystem has a limit.
   - Rules on where an image may come from, and what must have signed it, are checked at plan time.
4. **State the seam with the cloud beside the cluster.**
   - Either file systems, access roles, endpoints and reservations are kinds behind providers, or the design says they are not and how a reference to one is checked.
   - Every provider tells "refused" from "absent", and treats refused as unknown.
   - A workload's identity can be presented to a cloud's access system.
5. **Say what happens when a machine cannot be had.** A diagnosis on the machine, not on the workload; other machine types to try; and a reservation as an object with its cost while idle.
6. **Specify the job interface for a workload that starts workloads.** An actor for the workload, a grant scoped to its tenant, a share of the tenant's quota and write budget, retirement of what it started, and the user each start is charged to. A hub that starts an instance per user is the test.
7. **Bound planned disruption for a workload, not only for a volume.** How many instances a drain, an upgrade or re-packing may stop at once, and a diagnosis for a drain that waits.
8. **Give outbound traffic a trust setting.** Extra trust roots for workloads, and a proxy and trust roots for the control plane's own fetches.
9. **Record what an auditor asks for.** Reads of sensitive objects and refused requests, with export, and a stated retention with its cost.
10. **Let a tenant read its own.** Output, explain and what-if for a tenant's own objects, without a root token.

### Scenarios to demonstrate

Each comes from a problem above, with round figures. The first eight need no real node.

1. **One set of machines among several.** Change one set's disk size. The plan lists that set's machines and nothing else.
2. **A stale source.** Apply a source that lacks a volume, a Shared volume and a set of machines that the store has. The plan lists each delete, and the reference rule refuses the two that are in use.
3. **A release that adds secret fields nobody has set.** The plan names each, nothing rolls, and the outcome's diagnosis names them.
4. **A release that needs more CPU than the tenant's quota.** Refused at plan time with both figures.
5. **A rebuild from nothing.** Every declaration applied in one changeset, in file order, with no second apply.
6. **An image that is not in the registry.** A warning in the plan, and the same cause in the diagnosis after apply.
7. **Ten unrelated changesets to a tenant.** A workload none of them names restarts zero times.
8. **A grant removed.** The person's open session ends within a second, and their next request is refused.
9. **A drain with a one-copy database on the node.** The plan names it and waits, and going ahead is a recorded act.
10. **A backup that stops.** A diagnosis within one missed run, not five weeks. This needs requirement 1.
11. **A GPU workload on a tenant's dedicated machines.** Placed without naming a pool. When no device is offered, explain says so in one answer.
12. **Ten failed creates of a machine.** One diagnosis on the machine that names the cause, with the workload's outcome pointing at it. This needs requirement 5.

## Not verified

- **The note rests on one operator's account.** It was not checked against tickets, issues, merge requests, logs or any other record.
- **The order of the kinds of work** is rough, not a count.
- **The design's answers** were checked against `design.md`, read in full when this note was compiled, and by search in the ADRs and the glossary. The ADRs and the other research notes were not read in full, so an answer written only there is missing here.
- **"First build"** is taken from what `design.md`, the build plan and the home cluster plan's build logs say of release 8. No script was run for this note.
- **No answer was measured.** Nothing here ran against the first build.

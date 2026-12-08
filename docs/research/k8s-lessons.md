# Kubernetes design lessons and regrets

This file collects 56 documented design lessons from Kubernetes, each tied to a primary source: maintainers' own papers, talks and interviews, Kubernetes Enhancement Proposals (KEPs), the API conventions, the Kubernetes blog and docs, long-lived issues, and operator post-mortems. It exists so that each major decision in [the design sketch](../design.md) can be checked against what Kubernetes got wrong and what it got right. Compiled on 2026-12-07; every link in the main list was opened on that date, and anything that could not be sourced is listed under "Not verified" at the end.

Six entries are things Kubernetes got right. Their titles start with "Keep".

"Bears on" uses the design's own parts: state model, kinds and schema change, controllers, workloads, network, nodes, scheduling and autoscaling, clusters and tenancy, identity, delivery, observability.

## 1. API and object model

**1.1 Keep: every object splits desired state (spec) from observed state (status), and the system is level-based**
- What Kubernetes did: Every object has the same metadata, a `spec` holding desired state and a `status` holding the latest observation, with separate authorization for each. The system drives toward the most recent spec and does not need to see intermediate values.
- What went right: The conventions call this "level-based rather than edge-based" and say it "enables robust behavior in the presence of missed intermediate state changes". The Borg, Omega and Kubernetes paper credits the uniform shape with making generic tools possible, and says reconciliation loops are "robust to failures and perturbations: when a controller fails or restarts it simply picks up where it left off".
- Source: [Kubernetes API conventions, "Spec and Status"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md) (SIG Architecture); [Borg, Omega, and Kubernetes](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns, Grant, Oppenheimer, Brewer, Wilkes, ACM Queue, 2016)
- Bears on: state model, controllers

**1.2 Keep, with a caveat: labels and selectors instead of fixed grouping**
- What Kubernetes did: Borg grouped identical tasks into a numbered job vector. Kubernetes replaced that with free-form labels and selector queries, so sets can overlap and can be defined at any time.
- What went right, and the caveat: The authors "came to regret" the rigidity of Borg's job vector, where users ended up encoding metadata in job names and parsing it with regular expressions. The cost of selectors is that "multiple controllers might think they have jurisdiction over a single pod", which the paper says has to be prevented "through appropriate configuration choices", meaning nothing in the API prevents it.
- Source: [Borg, Omega, and Kubernetes, "Don't just number containers: give them labels" and "Be careful with ownership"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns et al., 2016)
- Bears on: state model, controllers

**1.3 Annotations became an untyped side API**
- What Kubernetes did: Annotations are a string-to-string map meant for tooling. Early Kubernetes also used them to carry in-development API fields (`something.alpha.kubernetes.io/name`), and extensions used them wherever the typed API had no field.
- What went wrong: The conventions now call the alpha-annotation pattern deprecated and say "New API fields are now developed as regular fields". Federation v1 was abandoned partly because of "difficulties in re-implementing the Kubernetes API at the cluster level, as federation-specific extensions were stored in annotations". Ingress pushed features such as traffic splitting and header matching "into provider-specific, non-transferable annotations", and the Ingress NGINX "snippets" annotations went from "helpful options" to "serious security flaws". The device plugin API had no place for device parameters, so "annotations have to be used to capture such parameters and then hacks are needed to access them".
- Source: [API conventions, "Label, selector, and annotation conventions"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md); [Kubernetes Federation Evolution](https://kubernetes.io/blog/2018/12/12/kubernetes-federation-evolution/) (Rehman, Morie, Shashidhara, 2018); [Introducing ingress2gateway](https://kubernetes.io/blog/2023/10/25/introducing-ingress2gateway/) (Lieberman, Levi, 2023); [Ingress NGINX Retirement](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/) (Tabitha Sable, 2025); [KEP-4381: DRA structured parameters](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/4381-dra-structured-parameters/README.md)
- Bears on: state model, kinds and schema change

**1.4 References are name strings with no integrity**
- What Kubernetes did: One object refers to another by name (and sometimes kind and namespace). The server does not check that the target exists, and nothing stops the target being deleted or replaced by a different object with the same name.
- What went wrong: The conventions tell controller authors to assume "the referenced resource may not exist", and list what name references cannot answer across namespaces: "referential integrity problems that one party cannot solve", "unclear semantics on deletion", and "if a referenced resource is created after its reference, there is no way to know if it is the one that is expected or if it is a different one created with the same name". CVE-2021-25740, where a user who can write Endpoints can point a load balancer at backends in another namespace, was announced as "a design flaw that cannot be fully mitigated without user-facing changes".
- Source: [API conventions, "Object references"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md); [kubernetes/kubernetes#103675, CVE-2021-25740](https://github.com/kubernetes/kubernetes/issues/103675) (2021)
- Bears on: state model, identity

**1.5 Apply was built in the client, and field ownership had to be retrofitted on the server**
- What Kubernetes did: `kubectl apply` computed a three-way merge on the client and sent a patch in a custom format (strategic merge patch). Who owned which field was not recorded anywhere on the server.
- What went wrong: The server-side apply KEP opens with "`kubectl apply` is a core part of the Kubernetes config workflow, but it is buggy and hard to fix", lists five everyday sequences that end in "surprise!", and blames "organic evolution and lack of systematic approach". It also says "the implications of our schema were not understood", naming non-positional lists, sets, undiscriminated unions and "complex and confusing defaulting behavior". The fix was a new merge algorithm on the server with per-field ownership and conflict detection. The KEP was created in March 2018 and the feature reached GA in v1.22 in August 2021.
- Source: [KEP-555: Server-side apply](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/555-server-side-apply/README.md) (authors @apelisse, @jefftree, @kwiesmueller, @lavalamp, @tkashem; created 2018); [Kubernetes 1.22: Server Side Apply moves to GA](https://kubernetes.io/blog/2021/08/06/server-side-apply-ga/) (Ying, Betz, 2021)
- Bears on: state model, controllers, delivery

## 2. Extension and schema evolution

**2.1 Custom resources shipped without an enforced schema, and one was retrofitted**
- What Kubernetes did: CustomResourceDefinitions stored arbitrary JSON from the start. Validation schemas arrived later and were optional, and anything not mentioned in the schema was still persisted.
- What went wrong: The API server "never knew the complete structure of CustomResource instances", so unknown fields sat in etcd and could become meaningful later when a schema or controller changed; the post's conclusion is "we cannot trust CustomResource data in etcd". Structural schemas and pruning of unknown fields became the rule only in `apiextensions.k8s.io/v1`, about two years after CRDs appeared.
- Source: [Future of CRDs: Structural Schemas](https://kubernetes.io/blog/2019/06/20/crd-structural-schema/) (Stefan Schimanski, 2019)
- Bears on: kinds and schema change

**2.2 Changing the stored version of a type is a manual, fragile process**
- What Kubernetes did: Objects stay in the store in whatever version they were last written. A new storage version does not rewrite old objects, CRD versions are converted by a webhook the extension author runs, and migration is a separate step.
- What went wrong: The first storage migration KEP quotes the problem as "it is possible to create API objects ... go through multiple upgrade cycles without touching those objects, and eventually arrive at a version of Kubernetes that can't interpret the stored resource and crashes". The usual fix was a no-op rewrite with `kubectl get | kubectl replace`, which a later KEP calls "impractical to perform without automation". For CRDs, an old version cannot be dropped "until existing stored data has been migrated", and a failing conversion webhook "can disrupt read and write access to the custom resources, including the ability to update or delete the resources". Helm, the most used packaging tool, has "no support at this time for upgrading or deleting CRDs", because of "the danger for unintentional data loss".
- Source: [KEP-2330: Migrating API objects to latest storage version](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/2330-migrating-api-objects-to-latest-storage-version/README.md) (2018); [KEP-4192: Storage version migrator in-tree](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/4192-svm-in-tree/README.md); [Versions in CustomResourceDefinitions](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/) (Kubernetes docs); [Helm: Custom Resource Definitions](https://helm.sh/docs/chart_best_practices/custom_resource_definitions/) (Helm docs)
- Bears on: kinds and schema change, state model

**2.3 Finalizers block deletion with no owner and no timeout, and deletion has no order**
- What Kubernetes did: A finalizer is a string on an object that blocks removal until some controller deletes the string. Deleting a namespace deletes its contents in no defined order.
- What went wrong: If the controller is gone or broken, the object stays in `Terminating` until someone patches the finalizer away by hand, and forcing a namespace through "may delete the namespace only and leave orphan objects". The issue "deleting namespace stuck at Terminating state" dates from March 2018; the cause in that report was a CRD finalizer that timed out. Namespace deletion order was "semi-random" until a KEP opened in 2024, which notes that a pod could keep running after its NetworkPolicy was already deleted.
- Source: [Using Finalizers to Control Deletion](https://kubernetes.io/blog/2021/05/14/using-finalizers-to-control-deletion/) (Aaron Alpar, 2021); [kubernetes/kubernetes#60807](https://github.com/kubernetes/kubernetes/issues/60807) (2018); [KEP-5080: Ordered namespace deletion](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/5080-ordered-namespace-deletion/README.md)
- Bears on: controllers, state model

**2.4 Out-of-process webhooks in the request path are slow and are a failure point for the whole API**
- What Kubernetes did: Policy and mutation are extended by admission webhooks, which the API server calls over HTTP on every matching write. The scheduler was first extended the same way, through "extender" webhooks.
- What went wrong: The KEP that added in-process policy says webhooks are "inherently less reliable", which "forces cluster operators to choose between failing closed, which reduces the availability of the cluster as a whole and failing open, which limits the efficacy of webhooks for enforcing policy". The docs describe a webhook that blocks the pods of its own deployment, and two webhooks that guard each other so that "neither webhook can start". The scheduler hit the same wall: every extender call "involves marshaling and unmarshalling JSON", extenders "cannot use scheduler's cache", and it was "hard to inform an extender that scheduler has aborted scheduling of a Pod". Both were replaced by code that runs inside the server: CEL policies for admission, compiled-in plugins for the scheduler.
- Source: [KEP-3488: CEL for admission control](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/3488-cel-admission-control/README.md); [Admission webhook good practices](https://kubernetes.io/docs/concepts/cluster-administration/admission-webhooks-good-practices/) (Kubernetes docs); [KEP-624: Scheduling framework](https://github.com/kubernetes/enhancements/blob/master/keps/sig-scheduling/624-scheduling-framework/README.md)
- Bears on: controllers, kinds and schema change

## 3. State store and scale

**3.1 etcd's size limits became API design constraints and then the scale ceiling**
- What Kubernetes did: All state lives in etcd, which is "designed to handle small key value pairs typical for metadata": 1.5 MiB per request by default, a 2 GiB default database quota and 8 GiB as the "suggested maximum". Every write stores the whole object again.
- What went wrong: Two core APIs had to be redesigned around this. Node heartbeats rewrote the whole Node object every 10 seconds, and above 2,000 nodes clusters "were hitting etcd limits for its database size", which "stops accepting all write requests"; the fix was a separate small Lease object. Endpoints kept every backend of a Service in one object, capped at roughly 5,000 pod IPs by the object size limit, and every change resent the full object to every node; the fix was EndpointSlice. The upstream support limit is still 5,000 nodes. The two largest managed services went further: GKE is "transitioning ... from the open-source etcd ... to a new, more robust, key-value store based on Spanner" to reach 65,000 nodes, and EKS replaced etcd's Raft consensus with an internal journal, moved its database into memory and split hot resource types into separate etcd clusters to reach 100,000.
- Source: [etcd system limits](https://etcd.io/docs/v3.5/dev-guide/limit/) (etcd docs); [KEP-589: Efficient node heartbeats](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/589-efficient-node-heartbeats/README.md) (Wojciech Tyczynski); [KEP-752: EndpointSlices](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/0752-endpointslices/README.md); [Scaling Kubernetes Networking With EndpointSlices](https://kubernetes.io/blog/2020/09/02/scaling-kubernetes-networking-with-endpointslices/) (Rob Scott, 2020); [Considerations for large clusters](https://kubernetes.io/docs/setup/best-practices/cluster-large/) (Kubernetes docs); [65,000 nodes and counting: Google Kubernetes Engine is ready for trillion-parameter AI models](https://cloud.google.com/blog/products/containers-kubernetes/gke-65k-nodes-and-counting) (Drew Bradstock, Google Cloud, 2024); [Under the hood: Amazon EKS ultra scale clusters](https://aws.amazon.com/blogs/containers/under-the-hood-amazon-eks-ultra-scale-clusters/) (Jeedigunta, Kulkarni, Tripathi, 2025)
- Bears on: state model, nodes

**3.2 List and watch by every client made the API server easy to overload, and the data plane turned out to depend on it**
- What Kubernetes did: Every controller and every node agent builds a local cache by listing a resource type and then watching it. Filtering happened after loading: for a kubelet asking for its own pods in a 5,000-node cluster, "the kube-apiserver must list the 150k pods from etcd and then filter that list down to the list of 30". Early protection was a pair of max-in-flight limits, one for reads and one for writes.
- What went wrong: "The kube-apiserver is vulnerable to memory explosion ... only a few LIST requests might cause serious disruption", with temporary memory around five times the response size, and "neither priority and fairness nor Golang garbage collection is able to protect the system". Lists served from the watch cache could be stale, which the KEP calls the "long standing 'stale read' issue". Without fairness, "one subset of the request load crowds out other parts", including the system's own garbage collector. OpenAI's December 2024 outage is the operator's view of this: a telemetry agent made "every node in each cluster ... execute resource-intensive Kubernetes API operations whose cost scaled with the size of the cluster", the control plane went down, engineers could not get in to roll back, and services failed because "DNS relies on the control plane". Their remediation is to make sure "the control plane is not load bearing" for running workloads. The original design principles already said "components should continue to do what they were last told in the absence of new instructions"; service discovery did not meet that bar.
- Source: [KEP-3157: Watch-list](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/3157-watch-list/README.md); [KEP-2340: Consistent reads from cache](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/2340-Consistent-reads-from-cache/README.md); [KEP-1040: API priority and fairness](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/1040-priority-and-fairness/README.md); [OpenAI incident write-up, 11 December 2024](https://status.openai.com/incidents/ctrsv3lwd797/write-up) (OpenAI, 2024); [Scaling Kubernetes to 7,500 nodes](https://openai.com/index/scaling-kubernetes-to-7500-nodes/) (OpenAI, 2021); [Kubernetes design principles](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/principles.md)
- Bears on: state model, nodes, network

**3.3 Keep: nothing reaches the store except through the API server, and the version token is opaque**
- What Kubernetes did: Omega let every component read and write the store directly. Kubernetes forces "all store accesses through a centralized API server that hides the details of the store implementation and provides services for object validation, defaulting, and versioning". Clients are told `resourceVersion` "MUST be treated as opaque", because the project expected to "shard the state by kind and/or namespace, or port to another storage system".
- What went right: This is the reason GKE and EKS could replace or re-architect etcd under an unchanged API (3.1). It is also why Kubernetes refused Docker's network plugin model in 2016, which wanted a raw key-value store: "we would have to either directly expose our underlying key-value store or else offer key-value semantics", neither "very attractive for performance, scalability and security reasons".
- Source: [Borg, Omega, and Kubernetes, "Don't expose raw state"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns et al., 2016); [API conventions, "Concurrency control and consistency"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md); [Why Kubernetes doesn't use libnetwork](https://kubernetes.io/blog/2016/01/why-kubernetes-doesnt-use-libnetwork/) (Tim Hockin, 2016)
- Bears on: state model

## 4. Controllers and reconciliation

**4.1 Two writers on one field fight, and the API does not stop them**
- What Kubernetes did: Any client with update permission can write any spec field. Coordination between writers is by convention.
- What went wrong: The docs warn that if a manifest keeps `spec.replicas` while a HorizontalPodAutoscaler is active, every `kubectl apply` resets the count, "resulting in thrashing or flapping behavior". The Vertical Pod Autoscaler docs state that "multiple VPA resources matching the same pod have undefined behavior" and that VPA and HPA must not act on the same metric. Field ownership arrived with server-side apply (1.5), and it reports conflicts between appliers; it is not a rule that each field has one writer.
- Source: [Horizontal Pod Autoscaling, "Migrating Deployments and StatefulSets to horizontal autoscaling"](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/) (Kubernetes docs); [Vertical Pod Autoscaler: known limitations](https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/known-limitations.md); [KEP-555: Server-side apply](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/555-server-side-apply/README.md)
- Bears on: controllers, scheduling and autoscaling

**4.2 There is no model of dependencies or ordering**
- What Kubernetes did: Controllers run independently and converge eventually. The paper calls this "control through choreography" and chose it deliberately over central orchestration.
- What went wrong: The same paper lists dependency management as an open, hard problem: "almost no system ... captures, maintains, or exposes this kind of dependency information, so automating even common cases at the infrastructure level is nearly impossible". It suggests requiring that "an application enumerate the services on which it depends" and refusing access to any others. The gap shows up at every scale: containers in a pod had no start and stop order relative to sidecars until v1.28 (5.2), and namespace contents were deleted in "semi-random" order until 2025 (2.3).
- Source: [Borg, Omega, and Kubernetes, "Dependency management"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns et al., 2016); [KEP-5080: Ordered namespace deletion](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/5080-ordered-namespace-deletion/README.md)
- Bears on: controllers, state model

**4.3 Garbage collection by owner reference covers one namespace and one direction**
- What Kubernetes did: A child object points at its owner by name and UID, and a background collector deletes children whose owners are gone. Ownership through selectors is separate and looser (1.2).
- What went wrong: "Cross-namespace owner references are disallowed by design", and an invalid one is either treated as an absent owner, so the child is deleted, or is unresolvable and never collected; v1.20 added a warning event for it. Ownership also has gaps where lifecycles differ: PersistentVolumeClaims created by a StatefulSet "are not deleted when the StatefulSet is deleted", and a way to opt in to deletion took a separate KEP.
- Source: [Garbage collection](https://kubernetes.io/docs/concepts/architecture/garbage-collection/) (Kubernetes docs); [KEP-1847: Auto-remove StatefulSet PVCs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/1847-autoremove-statefulset-pvcs/README.md)
- Bears on: state model, controllers

**4.4 "Why is this not running" has no single answer**
- What Kubernetes did: Each controller reports what it sees in its own status fields. Early types used a single `phase` field; later ones use lists of conditions.
- What went wrong: Borg had a "why pending?" annotation and its authors wrote that "introspection is vital" and that surfacing debugging information to all users was "an important design decision". In Kubernetes, `phase` is deprecated because it "contradicted system-design principles and hampered evolution"; Brian Grant's 2015 issue says clients "inevitably infer properties" from phases. Status stayed uneven: in 2021 "only deployment controller has a status to fully reflect the state during its lifecycle". Grant's 2017 configuration paper says the control-loop approach "makes it more challenging for the user to determine whether the change they made succeeded or failed, or the system is still converging", and that third-party attempts to work it out "generally are not implemented correctly".
- Source: [Large-scale cluster management at Google with Borg](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf) (Verma et al., EuroSys 2015); [API conventions, "Typical status properties"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md); [kubernetes/kubernetes#7856, "Eliminate Phase and simplify Conditions"](https://github.com/kubernetes/kubernetes/issues/7856) (Brian Grant, 2015); [KEP-2804: Consolidate workload controllers status](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/2804-consolidate-workload-controllers-status/README.md); [Declarative application management in Kubernetes](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/declarative-application-management.md) (Brian Grant, 2017)
- Bears on: controllers, observability

## 5. Workloads and rollouts

**5.1 Fields frozen at creation are very hard to unfreeze**
- What Kubernetes did: Most of a pod's spec, including CPU and memory, could not change after creation; changing it meant a new pod. A StatefulSet's volume claim templates are immutable too. Immutability lived in hand-written validation, with no way to declare it in the schema.
- What went wrong: In-place pod resize reached GA in v1.35, "more than 6 years after its initial conception", and needed changes to the API, the kubelet and the container runtime interface. The request to resize StatefulSet volumes, opened in September 2018, is still open. The API change rules make the reverse direction impossible as well: a compatible change must ensure "mutable fields do not become immutable", and may not change "the semantic meaning of default values", so both mutability and defaults are decided once.
- Source: [KEP-1287: In-place update of pod resources](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/1287-in-place-update-pod-resources/README.md); [Kubernetes 1.35: In-Place Pod Resize Graduates to Stable](https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga/) (Natasha Sarkar, 2025); [kubernetes/kubernetes#68737](https://github.com/kubernetes/kubernetes/issues/68737) (2018, open); [KEP-1101: Immutable fields](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/1101-immutable-fields/README.md); [Changing the API](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api_changes.md) (SIG Architecture)
- Bears on: workloads, kinds and schema change

**5.2 Sidecars were a pattern for eight years before the pod model knew about them**
- What Kubernetes did: A pod's containers were either init containers, which run to completion in order, or regular containers, which start together and are all equal. The sidecar pattern was described in a 2015 Kubernetes blog post.
- What went wrong: A Job with a sidecar never finished, because "the pod won't terminate until the sidecar container finishes too", and sidecars could not be guaranteed to start before or stop after the main container. The KEP records that "some companies are already using a fork of Kubernetes with this sidecar functionality added". Native support arrived as alpha in v1.28 in August 2023.
- Source: [KEP-753: Sidecar containers](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/753-sidecar-containers/README.md); [Kubernetes v1.28: Introducing native sidecar containers](https://kubernetes.io/blog/2023/08/25/native-sidecar-containers/) (Neal, Bertschy, Kanzhelev, Kim, Kularathna, 2023)
- Bears on: workloads

**5.3 The Job API was too thin for real batch work, so batch frameworks each built their own**
- What Kubernetes did: A Job counted finished pods to know its progress and retried any failed pod up to a limit.
- What went wrong: Tracking "relies on completed Pods to not be removed", which is "problematic for Jobs that require a big number of completions". Retries could not tell an infrastructure failure from a bug, "resulting in a waste of time and computational resources", so TFJob and Argo Workflows wrote their own retry policies. The Kueue authors add that quota is "enforced on resource creation, and there is no queueing of requests", and that "the duplication in the job APIs causes fragmentation of the ecosystem and reduces portability".
- Source: [KEP-2307: Job tracking without lingering pods](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/2307-job-tracking-without-lingering-pods/README.md); [KEP-3329: Retriable and non-retriable pod failures for Jobs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/3329-retriable-and-non-retriable-failures/README.md); [Introducing Kueue](https://kubernetes.io/blog/2022/10/04/introducing-kueue/) (Gharaibeh, Culquicondor, 2022)
- Bears on: workloads, scheduling and autoscaling

**5.4 A disruption budget is the only tool for moving a workload, and it blocks more than it protects**
- What Kubernetes did: Moving a pod means evicting it and letting its controller create a new one elsewhere. A PodDisruptionBudget can refuse the eviction.
- What went wrong: The eviction request KEP lists "many issues ... of great concern": a single-replica application either accepts downtime on every node drain or blocks node maintenance; budgets do not fit workloads whose replica count changes; and "Kubernetes does not offer resource reservation during a pod migration". An earlier KEP notes that budgets are used both for availability and to prevent data loss, the second being "unsafe" and a use "it was not designed for", and that unhealthy pods could block drains and the cluster autoscaler.
- Source: [KEP-4563: Eviction request API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/4563-eviction-request-api/README.md); [KEP-3017: Unhealthy pod eviction policy for PDBs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/3017-pod-healthy-policy-for-pdb/README.md)
- Bears on: workloads, nodes, scheduling and autoscaling

## 6. Networking

**6.1 Keep, with a caveat: one address per pod was right, assuming one address family was not**
- What Kubernetes did: Borg shared the host's address and allocated ports to tasks. Kubernetes gives each pod its own IP address. The API modeled that as one address per pod and one address family per cluster.
- What went right, and the caveat: The paper files port management under "Things to avoid" and says IP-per-pod "makes it much easier to run off-the-shelf software". But single-valued address fields had to become plural across pods, services and endpoints. IPv6 alpha support came in v1.9, IPv6-only clusters in v1.18, and dual-stack reached GA only in v1.23 in December 2021. The API change guide carries a long procedure for "making a singular field plural", with seven compatibility rules for old and new clients.
- Source: [Borg, Omega, and Kubernetes, "Don't make the container system manage port numbers"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns et al., 2016); [KEP-563: IPv4/IPv6 dual-stack](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/563-dual-stack/README.md); [Kubernetes 1.23: Dual-stack IPv4/IPv6 Networking Reaches GA](https://kubernetes.io/blog/2021/12/08/dual-stack-networking-ga/) (Bridget Kromhout, 2021); [Changing the API](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api_changes.md)
- Bears on: network

**6.2 Service does too many jobs, and its virtual IPs are built on a firewall API**
- What Kubernetes did: One Service type covers discovery, cluster-internal load balancing, node ports, external load balancers and DNS aliases. Virtual service addresses are implemented by kube-proxy rewriting packets on every node, by default with iptables.
- What went wrong: Tim Hockin's talk "Why Service is the worst API in Kubernetes" says it "does too many things for too many use-cases", with interrelated fields that are hard to validate, test and document, and that the shape set about ten years earlier "is starting to limit how we can evolve". Underneath, "the iptables API was designed for implementing simple firewalls": matching a packet is O(n) in the number of Services, and the KEP says iptables has "unfixable performance problems". An nftables backend was added as the fix, and the February 2025 post says iptables stays the default even after that "for compatibility reasons".
- Source: [Why Service is the worst API in Kubernetes, and what we can do about it](https://speakerdeck.com/thockin/why-service-is-the-worst-api-in-kubernetes-and-what-we-can-do-about-it) (Tim Hockin, KubeCon NA 2023); [NFTables mode for kube-proxy](https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/) (Dan Winship, 2025); [KEP-3866: nftables kube-proxy backend](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/3866-nftables-proxy/README.md)
- Bears on: network

**6.3 Ingress was a lowest common denominator, and its reference controller became critical infrastructure nobody maintained**
- What Kubernetes did: Ingress defined basic HTTP routing that every proxy could implement and left the rest to each controller. Ingress NGINX started as "an example implementation of the API".
- What went wrong: Ingress stayed in beta for years (it is one of the two examples in the "prevent perma-beta" KEP). Real features lived in controller-specific annotations (1.3), and one object mixed infrastructure and application settings, an "inadequate permission model". Gateway API replaced it with typed, role-separated objects. Ingress NGINX, deployed in "innumerable" clusters, "for years ... had only one or two people doing development work, on their own time"; it was retired in March 2026 with the words "yesterday's flexibility has become today's insurmountable technical debt".
- Source: [Introducing ingress2gateway; Simplifying Upgrades to Gateway API](https://kubernetes.io/blog/2023/10/25/introducing-ingress2gateway/) (Lieberman, Levi, 2023); [Gateway API documentation](https://gateway-api.sigs.k8s.io/docs/) (SIG Network); [Ingress NGINX Retirement: What You Need to Know](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/) (Tabitha Sable, 2025); [KEP-1635: Prevent perma-beta](https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/1635-prevent-permabeta/README.md)
- Bears on: network

**6.4 NetworkPolicy has no deny, no cluster scope, no identities and no logging**
- What Kubernetes did: NetworkPolicy is a namespaced, allow-only rule set selected by pod labels and enforced by whichever network plugin is installed.
- What went wrong: The docs list what it cannot do: default policies for all namespaces, "anything TLS related", targeting Services by name, explicit deny rules, logging of blocked or accepted connections, and node-specific policy. The admin policy KEP says NetworkPolicy "was not intended to be used for cluster scoped administrative traffic control" and "has no concept of explicit deny rules". Whether a policy change affects existing connections "is implementation defined".
- Source: [Network Policies, "What you can't do with network policies"](https://kubernetes.io/docs/concepts/services-networking/network-policies/) (Kubernetes docs); [KEP-2091: AdminNetworkPolicy](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/2091-admin-network-policy/README.md)
- Bears on: network, identity, clusters and tenancy

## 7. Nodes

**7.1 The first container runtime was compiled into the node agent, and taking it out took years**
- What Kubernetes did: The kubelet originally spoke only to Docker Engine. When the Container Runtime Interface (CRI) arrived, Docker support stayed inside the kubelet as a shim.
- What went wrong: The shim "was never intended to be a permanent solution" and "introduced a lot of unnecessary complexity to the kubelet itself". The removal KEP adds that the built-in path meant "less incentive to move to new container runtimes". The deprecation announcement in December 2020 "led to some panic within the community", and the maintainers wrote "this was our fault; we should have more clearly communicated".
- Source: [KEP-2221: Removing dockershim from kubelet](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/2221-remove-dockershim/README.md); [Dockershim: The Historical Context](https://kubernetes.io/blog/2022/05/03/dockershim-historical-context/) (Kubernetes blog, 2022); [Don't Panic: Kubernetes and Docker](https://kubernetes.io/blog/2020/12/02/dont-panic-kubernetes-and-docker/) (Kubernetes blog, 2020)
- Bears on: nodes

**7.2 Built-in cloud providers and volume drivers are maintained forever, or removed at great cost**
- What Kubernetes did: Integrations for five clouds and many storage systems were compiled into the core binaries.
- What went wrong: Storage vendors "were forced to align with the Kubernetes release process", and "third-party storage code caused reliability and security issues in core Kubernetes binaries". Removing cloud providers was pursued "since as early as Kubernetes v1.7" and announced complete in May 2024, after building "four new subsystems from the ground up"; it removed "roughly 1.5 million lines of code" and cut core binary sizes by about 40%. What went right is where it ended up: narrow interfaces (CRI, CSI, the cloud controller manager) with implementations outside.
- Source: [Completing the largest migration in Kubernetes history](https://kubernetes.io/blog/2024/05/20/completing-cloud-provider-migration/) (Kim, Au, Fender, McCune, 2024); [Container Storage Interface (CSI) for Kubernetes GA](https://kubernetes.io/blog/2019/01/15/container-storage-interface-ga/) (Saad Ali, 2019); [KEP-2395: Removing in-tree cloud provider code](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cloud-provider/2395-removing-in-tree-cloud-providers/README.md)
- Bears on: nodes, kinds and schema change

**7.3 Devices as opaque counters were too little, and devices as opaque driver negotiation were too much**
- What Kubernetes did: The device plugin API exposes hardware as a per-node integer count. The first Dynamic Resource Allocation (DRA) design let vendor drivers negotiate allocation with the scheduler through the API, with parameters Kubernetes could not read.
- What went wrong: Device plugins are "limited to hardware on a node", "cannot share devices at all", and have no place for configuration. The first DRA design was withdrawn in v1.32 for "lack of support for cluster autoscaling because a cluster autoscaler cannot reason about resource availability" and "complex back-and-forth through the apiserver". The replacement publishes devices and requests as structured data that the scheduler and autoscaler can evaluate themselves; its core reached GA in v1.34 in 2025.
- Source: [KEP-4381: DRA structured parameters](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/4381-dra-structured-parameters/README.md); [KEP-3063: Dynamic resource allocation (withdrawn)](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/3063-dynamic-resource-allocation/README.md); [Kubernetes v1.34: DRA has graduated to GA](https://kubernetes.io/blog/2025/09/01/kubernetes-v1-34-dra-updates/) (Kubernetes blog, 2025)
- Bears on: nodes, scheduling and autoscaling

## 8. Scheduling and autoscaling

**8.1 The scheduler places one pod at a time, so all-or-nothing scheduling was built outside it at least four times**
- What Kubernetes did: The default scheduler takes pods one by one and has no notion of a group that must start together.
- What went wrong: The gang scheduling KEP says it "has been implemented outside of kube-scheduler at least 4 times" (Volcano, the co-scheduling plugin, the Preferred Networks plugin and Kueue), and workload controllers now support several of them to stay portable. Google's 130,000-node write-up says "the default Kubernetes scheduler is designed to schedule individual Pods, but complex AI/ML environments require more sophisticated, job-level management", and states the goal "to move from a Pod-centric to a workload-centric approach to scheduling". Borg, by contrast, ran "a heterogenous workload with two main parts", long-running services and batch jobs, in the same cells under one scheduler.
- Source: [KEP-4671: Gang scheduling](https://github.com/kubernetes/enhancements/blob/master/keps/sig-scheduling/4671-gang-scheduling/README.md); [How we built a 130,000-node GKE cluster](https://cloud.google.com/blog/products/containers-kubernetes/how-we-built-a-130000-node-gke-cluster/) (Massri, Różacki, 2025); [Large-scale cluster management at Google with Borg](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf) (Verma et al., 2015)
- Bears on: scheduling and autoscaling, workloads

**8.2 Autoscalers are separate projects that do not know about each other**
- What Kubernetes did: Replica count (HPA) is in the core. Pod size (VPA) and node count (Cluster Autoscaler) are separate projects, and scale to zero was left to add-ons.
- What went wrong: VPA "should not be used with the Horizontal Pod Autoscaler (HPA) on the same resource metric", it recreates the pod to apply a change, and its recommendation "might exceed available resources ... and cause pods to go pending". HPA scale to zero was alpha in v1.16 and reached beta in v1.37, 21 minor releases later, and still only for object and external metrics because CPU and memory "can only be measured on running Pods". KEDA filled the gap by scaling between zero and one itself and handing the rest to HPA.
- Source: [Vertical Pod Autoscaler: known limitations](https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/known-limitations.md); [KEP-2021: HPA scale to zero](https://github.com/kubernetes/enhancements/blob/master/keps/sig-autoscaling/2021-scale-from-zero/README.md) and its [kep.yaml](https://github.com/kubernetes/enhancements/blob/master/keps/sig-autoscaling/2021-scale-from-zero/kep.yaml); [Horizontal Pod Autoscaling](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/) (Kubernetes docs); [KEDA concepts](https://keda.sh/docs/latest/concepts/) (KEDA docs)
- Bears on: scheduling and autoscaling

**8.3 Node autoscaling reacts after pods fail to schedule, and assumes pools of identical nodes**
- What Kubernetes did: Cluster Autoscaler watches for pods the scheduler has marked unschedulable, simulates the scheduler against each node group, and grows a group.
- What went wrong: Its own FAQ defines its service level from "the time a pod is marked as unschedulable", and requires that "all nodes within the same node group should have the same capacity, labels and system pods". AWS reported that "nearly half of Kubernetes customers on AWS report that configuring cluster auto scaling using the Kubernetes Cluster Autoscaler is challenging and restrictive", and built Karpenter, which drops node groups and launches "right-sized" machines directly from pending pods' constraints. Karpenter is still triggered by unschedulable pods.
- Source: [Cluster Autoscaler FAQ](https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md); [Introducing Karpenter – An Open-Source High-Performance Kubernetes Cluster Autoscaler](https://aws.amazon.com/blogs/aws/introducing-karpenter-an-open-source-high-performance-kubernetes-cluster-autoscaler/) (AWS, 2021); [Karpenter README](https://github.com/kubernetes-sigs/karpenter/blob/main/README.md)
- Bears on: scheduling and autoscaling, nodes

## 9. Multi-tenancy and multi-cluster

**9.1 A namespace is not a tenant**
- What Kubernetes did: Namespaces scope names, and RBAC, quotas and network policies attach to them. There is no tenant object and no hierarchy.
- What went wrong: The docs say "Kubernetes does not have first-class concepts of end users or tenants". Tenants in namespaces "share cluster-wide resources like ClusterRoles and CustomResourceDefinitions (CRDs) and hence cannot create or update" them, so two tenants cannot run different versions of the same CRD. The Hierarchical Namespace Controller added parent and child namespaces as an add-on; its repository was archived on 17 April 2025. The pattern that works is a virtual control plane per tenant on shared nodes, which the docs describe as the option for when "namespace isolation is insufficient but dedicated clusters are undesirable".
- Source: [Multi-tenancy](https://kubernetes.io/docs/concepts/security/multi-tenancy/) (Kubernetes docs); [Three Tenancy Models For Kubernetes](https://kubernetes.io/blog/2021/04/15/three-tenancy-models-for-kubernetes/) (Bezdicek, Bugwadia, Drew, Guo, Ludwin, 2021); [kubernetes-retired/hierarchical-namespaces](https://github.com/kubernetes-retired/hierarchical-namespaces) (archived 2025)
- Bears on: clusters and tenancy

**9.2 Federation failed twice: first by copying the single-cluster API, then by wrapping every type**
- What Kubernetes did: Federation v1 ran a second API server that presented the ordinary Kubernetes API for a set of clusters. KubeFed (v2) replaced it with template, placement and override objects for each federated type.
- What went wrong: Its own maintainers wrote that v1 "was not viable": federation-only settings had to live in annotations, the "1:1 emulation of the Kubernetes API" left "limited flexibility in federated types, placement and reconciliation", and there was "no settled path to GA" (Deployments were GA in Kubernetes but "not even Beta in Federation v1"). The same post concedes "there probably is no single best-fit, all-scenario solution". The KubeFed repository was archived on 25 April 2023.
- Source: [Kubernetes Federation Evolution](https://kubernetes.io/blog/2018/12/12/kubernetes-federation-evolution/) (Rehman, Morie, Shashidhara, 2018); [kubernetes-retired/kubefed](https://github.com/kubernetes-retired/kubefed) (archived 2023)
- Bears on: clusters and tenancy

**9.3 The cluster is a hard boundary, and organizations end up with many of them**
- What Kubernetes did: Names, services, policy and scheduling all stop at the cluster edge. Nothing in the core spans clusters.
- What went wrong: The multi-cluster services KEP says "the cluster is a hard boundary", and that consuming a service across clusters "requires non-trivial bespoke solutions". Google's fleet guidance groups the reasons people run several clusters into isolation (limiting the impact of "an operator mistake, cluster failure", upgrades, regulation, tenants), location and scale. In Tim Hockin's 2023 keynote slides, maintainers say "clusters are limiting, users need to work at a higher level" and "maybe not clusterless, but less cluster".
- Source: [KEP-1645: Multi-cluster services API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-multicluster/1645-multi-cluster-services-api/README.md); [Multi-cluster use cases](https://cloud.google.com/kubernetes-engine/fleet-management/docs/multi-cluster-use-cases) (Google Cloud docs); [Kubernetes in the 2nd Decade](https://speakerdeck.com/thockin/kubernetes-in-the-2nd-decade) (Tim Hockin, KubeCon NA 2023)
- Bears on: clusters and tenancy, network

## 10. Security and identity

**10.1 RBAC authorizes verbs on types, not what is inside the object, so permissions imply far more than they say**
- What Kubernetes did: A role grants verbs (get, list, create) on resource types in a namespace. It does not look at field values or at what an object refers to.
- What went wrong: "It's all the same to RBAC: a Pod is a Pod is a Pod", whether a web server or "a privileged command prompt offering full access to the underlying server node". Permission to create workloads "implicitly grants access to many other resources in that namespace, such as Secrets, ConfigMaps, and PersistentVolumes", and "the API access levels of any service account in that namespace"; `list` on Secrets reveals their contents. Operators inherit the problem: a 2025 measurement study found them often demanding elevated privileges across namespaces, and "over 14% of Operators in the wild" potentially open to cross-namespace reference attacks.
- Source: [PodSecurityPolicy Deprecation: Past, Present, and Future](https://kubernetes.io/blog/2021/04/06/podsecuritypolicy-deprecation-past-present-and-future/) (Tabitha Sable, 2021); [Role Based Access Control Good Practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/) (Kubernetes docs); [Breaking the Bulkhead: Cross-Namespace Reference Vulnerabilities in Kubernetes Operators](https://arxiv.org/abs/2507.03387) (Chen et al., 2025)
- Bears on: identity, controllers, clusters and tenancy

**10.2 Workload credentials started as permanent bearer tokens kept in unencrypted Secrets**
- What Kubernetes did: Each service account got a signed token with no expiry and no audience, stored as a Secret and mounted into every pod. Secrets are base64-encoded and "by default, stored unencrypted" in etcd.
- What went wrong: The bound-token KEP says the original system "has serious issues": tokens "are not audience bound", so "any recipient of a JWT can masquerade as the presenter to anyone else"; they "are not time bound"; and keeping them in Secrets gives "a broad attack surface", because any component that can read a service account's Secrets is as powerful as that account. It also cost a Secret per service account. Bound, expiring tokens became the default in v1.22, and a further KEP was needed to stop generating the old ones.
- Source: [KEP-1205: Bound service account tokens](https://github.com/kubernetes/enhancements/blob/master/keps/sig-auth/1205-bound-service-account-tokens/README.md); [KEP-2799: Reduction of secret-based service account tokens](https://github.com/kubernetes/enhancements/blob/master/keps/sig-auth/2799-reduction-of-secret-based-service-account-token/README.md); [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/) (Kubernetes docs)
- Bears on: identity, state model

**10.3 PodSecurityPolicy could not be fixed without breaking users, and was removed**
- What Kubernetes did: PodSecurityPolicy, built in since v1.3, restricted and defaulted security-sensitive pod fields, and was bound to users and service accounts through RBAC.
- What went wrong: "The way PSPs are applied to Pods has proven confusing to nearly everyone that has attempted to use them"; it was "easy to accidentally grant broader permissions than intended", hard to see which policy applied, and "without a dry run or audit mode, it's impractical to retrofit PSP to existing clusters safely, and it's impossible for PSP to ever be enabled by default". These "serious usability problems ... can't be addressed without making breaking changes". It was deprecated in v1.21 and removed in v1.25, replaced by a much smaller built-in check with fixed levels, with detailed policy left to external engines and later to in-process CEL policies.
- Source: [PodSecurityPolicy Deprecation: Past, Present, and Future](https://kubernetes.io/blog/2021/04/06/podsecuritypolicy-deprecation-past-present-and-future/) (Tabitha Sable, 2021); [KEP-3488: CEL for admission control](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/3488-cel-admission-control/README.md)
- Bears on: identity, controllers

## 11. Configuration and delivery

**11.1 Keep: configuration reaches the server as plain data, and computation stays in a real language outside it**
- What Kubernetes did: The API accepts JSON or YAML objects and nothing else. The founders declined to put a configuration language in the server.
- What went right: The paper says configuration is the problem over which "the most brainpower, ink, and code have been spilled", that config systems "tend to invent a domain-specific configuration language that (eventually) becomes Turing complete", and that the answer is to "embrace the inevitability of programmatic configuration, and maintain a clean separation between computation and data", with computation "in a real programming language". Brian Grant's 2017 paper repeats it: tools "should manipulate configuration data ... not express configuration as code".
- Source: [Borg, Omega, and Kubernetes, "Configuration"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf) (Burns et al., 2016); [Declarative application management in Kubernetes](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/declarative-application-management.md) (Brian Grant, 2017)
- Bears on: delivery

**11.2 With no abstraction in the format, text templating of YAML filled the gap**
- What Kubernetes did: YAML was the human-facing format, with no parameters, composition or types above the raw objects. Helm added Go text templates over YAML.
- What went wrong: Grant's paper warns that "syntax-oblivious macro substitution ... can be fragile", and that "parameterizing every value in a template creates an alternative API schema that contains an out-of-date subset of the full API", less readable than the expanded result. YAML's own typing causes silent errors: Joe Beda's talk "I'm Sorry About The YAML", as reported by VMware, describes the "Norway problem", where the unquoted country code `no` parses as boolean false.
- Source: [Declarative application management in Kubernetes, "Parameterization pitfalls"](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/declarative-application-management.md) (Brian Grant, 2017); [The Hate for YAML: The Hammer or the Nail?](https://blogs.vmware.com/tanzu/blog-the-hate-for-yaml-the-hammer-or-the-nail/) (VMware Tanzu, reporting Joe Beda's talk)
- Bears on: delivery

**11.3 "Apply this set of objects and remove what is gone" was never finished in the core**
- What Kubernetes did: `kubectl apply` works one object at a time. Removing objects that have left the source was offered through `--prune`.
- What went wrong: `--prune` has been alpha "since Kubernetes v1.5" and "has fundamental design flaws that limit its performance and lead to surprising behaviors"; the replacement, ApplySet, started as "a second, independent alpha". Kustomize was pulled into kubectl because "gaps in the kubectl tooling force users to write their own scripting and tooling" around declarative workflows. Grouping, ordering, pruning and health of a set of objects therefore live in tools outside the API.
- Source: [KEP-3659: ApplySet, kubectl apply --prune redesign](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cli/3659-kubectl-apply-prune/README.md); [KEP-2377: Kustomize](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cli/2377-Kustomize/README.md)
- Bears on: delivery, state model

## 12. Observability

**12.1 Monitoring and logging were left out on purpose, and the first built-in attempt was retired**
- What Kubernetes did: The monitoring architecture split a small "core metrics pipeline" for the scheduler and autoscaler from everything else, and decided "Kubernetes will not ship with a monitoring pipeline". It also does "not provide a native storage solution for log data".
- What went wrong, and right: Heapster, the original built-in collector, was deprecated in v1.11 and retired in v1.13. Its replacement, metrics-server, is "meant only for autoscaling purposes" and not "an accurate source of resource usage metrics". The monitoring design says users "can choose from many monitoring system vendors, or run none at all". The result is that a cluster has no monitoring or log storage until an operator installs one, and the metrics that drive autoscaling come from a different pipeline than the ones people look at. Control-plane logs themselves had no "uniform structure" until a KEP opened in late 2019.
- Source: [Kubernetes monitoring architecture](https://github.com/kubernetes/design-proposals-archive/blob/main/instrumentation/monitoring_architecture.md) (design proposal); [Heapster deprecation timeline](https://github.com/kubernetes-retired/heapster/blob/master/docs/deprecation.md); [metrics-server README](https://github.com/kubernetes-sigs/metrics-server/blob/master/README.md); [Logging architecture](https://kubernetes.io/docs/concepts/cluster-administration/logging/) (Kubernetes docs); [KEP-1602: Structured logging](https://github.com/kubernetes/enhancements/blob/master/keps/sig-instrumentation/1602-structured-logging/README.md)
- Bears on: observability, scheduling and autoscaling

**12.2 Events are the only built-in record of what happened, and they are lossy, noisy and can hurt the cluster**
- What Kubernetes did: Components emit Event objects through the ordinary API into the ordinary store. They expire after a short time.
- What went wrong: The redesign KEP says "there's a relatively wide agreement that current implementation of Events in Kubernetes is problematic": they are "extremely spammy", have "unclear semantics", and "can overload API server if there's something wrong with the cluster", which is exactly when they are needed. The API reference says events "should be treated as informative, best-effort, supplemental data". Large clusters are told to put events in "a separate dedicated etcd instance", and OpenAI reports "no notable trouble with etcd since splitting out Kubernetes Events into their own etcd cluster".
- Source: [KEP-383: New Event API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-instrumentation/383-new-event-api-ga-graduation/README.md); [Event v1 API reference](https://kubernetes.io/docs/reference/kubernetes-api/cluster-resources/event-v1/) (Kubernetes docs); [Considerations for large clusters](https://kubernetes.io/docs/setup/best-practices/cluster-large/) (Kubernetes docs); [Scaling Kubernetes to 7,500 nodes](https://openai.com/index/scaling-kubernetes-to-7500-nodes/) (OpenAI, 2021)
- Bears on: observability, state model

**12.3 Borg kept history and could replay the past; Kubernetes carried over only the snapshot**
- What Kubernetes did: The API returns current state. The Borg paper's own comparison says of Kubernetes that "the master can be queried for a snapshot of its objects' state", plus the event mechanism above.
- What went wrong: Borg "records all job submissions and task events, as well as detailed per-task resource usage information in Infrastore, a scalable read-only data store with an interactive SQL-like interface", used for "debugging job and system failures", and its checkpoints were used for "restoring a Borgmaster's state to an arbitrary point in the past" and for feeding a simulator. None of that has an equivalent in the Kubernetes core, so history, audit queries and "what did it look like then" are rebuilt by each operator from logs and metrics.
- Source: [Large-scale cluster management at Google with Borg](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf) (Verma, Pedrosa, Korupolu, Oppenheimer, Tune, Wilkes, EuroSys 2015)
- Bears on: observability, state model

## 13. Project and process

**13.1 Keep, with a caveat: a written deprecation policy, undermined by beta APIs that were on by default**
- What Kubernetes did: A published policy sets how long each stability level must be served: GA versions "must not be removed within a major version", and there are "no current plans for a major version revision". Until v1.24, new beta APIs were enabled by default.
- What went right, and the caveat: The GA promise gives users a fixed surface to build on. But default-on betas meant "users and vendors start building important infrastructure against APIs that are not considered stable", while "the incentive to further stabilize appears to diminish"; Ingress and CertificateSigningRequest sat in beta for years. Removing them later (v1.22 dropped the beta Ingress, CRD and webhook APIs at once) caused "guaranteed migration pain", and a survey found "over 90% of cluster-admins" left betas enabled in production. The fixes were a nine-month limit on beta and betas off by default.
- Source: [Kubernetes deprecation policy](https://kubernetes.io/docs/reference/using-api/deprecation-policy/) (Kubernetes docs); [KEP-1635: Prevent perma-beta](https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/1635-prevent-permabeta/README.md); [KEP-3136: Beta APIs are off by default](https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/3136-beta-apis-off-by-default/README.md); [Kubernetes API and Feature Removals In 1.22](https://kubernetes.io/blog/2021/07/14/upcoming-changes-in-kubernetes-1-22/) (Kubernetes blog, 2021)
- Bears on: kinds and schema change

**13.2 Complexity is a budget, and every accepted feature spends it**
- What Kubernetes did: The project accepted features from a very large contributor base for a decade.
- What went wrong: Tim Hockin's 2023 keynote, reported under the headline "Kubernetes Needs a Complexity Budget", collected maintainers' own words: "trying to do everything", "trying to solve all issues for everyone", and from Wojciech Tyczynski, "all of us [maintainers] underestimate the cost [of complexity] for users". Hockin's conclusion: "We've got to say no to things today, so we can afford to do interesting things tomorrow." Other slides say "reliability and security are more important than new features" and "we should focus on keeping the core small and stable".
- Source: [Kubernetes in the 2nd Decade](https://speakerdeck.com/thockin/kubernetes-in-the-2nd-decade) (Tim Hockin, KubeCon NA 2023); [Tim Hockin: Kubernetes Needs a Complexity Budget](https://thenewstack.io/tim-hockin-kubernetes-needs-a-complexity-budget/) (The New Stack, 2023)
- Bears on: all parts, and most directly the rule for what is built in

**13.3 Maintainers see the core as "mostly done" and a base for other platforms, not the product**
- What Kubernetes did: The core stayed a set of low-level primitives, with developer-facing platforms expected to be built above it.
- What went wrong, and right: Clayton Coleman in 2020: Kubernetes has "accidental complexity", "our ambition exceeded our grasp" in some areas, many beta features "have languished" and should be pushed "either to completion or removing them", and the project "is best served by being boringly reliable" with "the real innovation ... from layers on top". Kelsey Hightower in 2018: "It's not the end game"; it becomes "the new platform for building other platforms". The primitives succeeded, but the layer most users need was left to an ecosystem Coleman calls "balkanized".
- Source: ['Boringly reliable': Red Hat architect thinks Kubernetes is 'mostly done'](https://www.theregister.com/2020/06/17/kubernetes_clayton_coleman_interview/) (Tim Anderson, The Register, 2020); [Google's Kelsey Hightower talks Kubernetes and community](https://opensource.com/article/18/1/kelsey-hightower-kubernetes-community) (Gordon Haff, Opensource.com, 2018)
- Bears on: delivery, and the rule for what is built in

## 14. From Brian Grant's "The Technical History of Kubernetes"

Read from a saved copy of the article on 2026-12-07. Grant was a lead architect of Kubernetes and worked on Borg and Omega. Several entries here are evidence against decisions this design has made, and are marked "Challenges".

**14.1 Challenges: Omega kept desired and observed state in separate records, and Kubernetes merged them on purpose**
- What Kubernetes did: Omega stored desired state and observed state as separate records in its transactional store. Kubernetes put status in the same object as spec.
- What went wrong (or right): Grant says the Omega split "made it harder to assemble a picture of what was going on". The merge was a deliberate correction. It later produced its own cost, the whole-object rewrites in 3.1.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model. Directly challenges ADR 0003.

**14.2 Challenges: synchronous, transactional, edge-triggered state machines did not scale or evolve**
- What Kubernetes did: Borgmaster's built-in logic used "synchronous, transactional, edge-triggered state machines". Kubernetes chose independent asynchronous control loops.
- What went wrong (or right): In Borg, "high-cardinality resource instances could exceed what could be done in a single transaction", adding new states broke clients, and unobserved changes caused unexpected transitions. New functionality was therefore built outside, asynchronously. Grant calls the asynchronous model "very resilient, evolvable, and extensible".
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model, controllers, kinds and schema change. A caution for large changesets and for ADR 0002's single-transaction migrations.

**14.3 Challenges: the absence of referential integrity was deliberate, to relax ordering**
- What Kubernetes did: Controllers "wait gracefully on declarative object (rather than field) references, without assuming referential integrity, which enables relaxed operation ordering".
- What went wrong (or right): It let objects be created in any order by different people and tools. The cost is the set of unanswered questions in 1.4.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model. Challenges always-valid references across changesets.

**14.4 Supports: the first apply proposal kept user intent and automated changes as separate layers on the server**
- What Kubernetes did: Grant's initial proposal was "to maintain and merge 2 separate layers of desired state in the server". Resistance led to client-side apply, and then to server-side apply years later (1.5).
- What went wrong (or right): Automation needed to write to the API without editing the user's configuration, and merging the two in one object is what made apply hard, especially with associative lists, sets and undiscriminated unions.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model, controllers, delivery. Supports ADR 0004.

**14.5 Keep: one stateful component, and watch instead of a message bus**
- What Kubernetes did: Controllers list and watch the store instead of consuming events from a bus.
- What went wrong (or right): Controllers "need to start from the initial state", must not fall behind, and must handle missed events, which is the level-based rationale. Grant notes that systems needing a key-value store, a database, a cache, a message bus and its storage "can be painful to operate". He also says more etcd details "bleed through" the watch API than intended.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model, controllers.

**14.6 Keep: several containers share one unit of scheduling, network identity and storage**
- What Kubernetes did: The team debated one container per pod and kept the group, because Borg users already pinned groups of tasks (often sidecars) together.
- What went wrong (or right): Grant is "glad we didn't" choose one container per pod. One application per container lets the system observe each one, and the shared identity and volumes ease migration from VMs.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: workloads.

**14.7 One workload type for everything collects too many settings**
- What Kubernetes did: Borg's Job served services, daemons, batch and stateful work. Kubernetes decoupled the pod, the workload controllers and endpoints, and allowed many controller types.
- What went wrong (or right): Borg's Job "has a large number of settings" and needed external controllers per use. Giving every task a stable identity was "overly constraining" for autoscaled and batch work. Grant calls the Kubernetes decoupling "very flexible".
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: workloads.

**14.8 A scheduler below another scheduler must implement every constraint of the one above**
- What Kubernetes did: Kubernetes allows custom schedulers beside the default one.
- What went wrong (or right): In two-level scheduling, "the lower-level scheduler needs to implement all of the same constraints as all the upper-level schedulers, or it may never satisfy their requirements".
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: scheduling and autoscaling. Supports one scheduler.

**14.9 Priority values chosen by users inflate and cascade**
- What Kubernetes did: Carried over integer priority and preemption from Borg.
- What went wrong (or right): In Borg, spreading work across many priority values caused "preemption cascades" and lost batch work, so priorities were collapsed into bands, quota was applied per priority to stop inflation, and every job's value was later rewritten by hand. Grant's conclusion is "the importance of abstracting the operational intent". Waiting for preempted work to stop gracefully "creates significant complexity", because the scheduler must model future state.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: scheduling and autoscaling.

**14.10 Disruption needs a budget the scheduler knows about**
- What Kubernetes did: PodDisruptionBudget came from Borg's Safe Removal Service, which tracked how often a job's tasks were evicted so that maintenance could be rate-limited per job.
- What went wrong (or right): In Borg the scheduler did not know about that service, so every production job had to be moved to one priority to stop them preempting each other. A rebalancer cannot keep up when churn is high and budgets are tight.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: scheduling and autoscaling, nodes.

**14.11 Validation and defaulting of labels was asked for at the start and never built**
- What Kubernetes did: Labels are free key-value strings. Selectors were designed so that they could be reverse-indexed for watch.
- What went wrong (or right): A way to "default, require, prohibit, and validate label keys and values" was requested by SREs in the original design and is still an open issue. Watching by reverse-indexed selector was also never implemented.
- Source: [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) (Brian Grant, 2024, written from his 2019 threads)
- Bears on: state model.

## Not verified

Claims and sources that were looked for and could not be confirmed. None of these is relied on in the main list unless stated.

- **The ACM Queue page for "Borg, Omega, and Kubernetes"** also returned 403. The paper was read in full from the Google-hosted PDF linked above, which carries the ACM Queue layout and page numbers.
- **The phrase "complexity budget".** The New Stack article is linked, but its body did not load, so only the headline and a search summary support the exact phrase. The quotes in 13.2 are from Tim Hockin's slides, which were opened; the slides do not contain the phrase itself.
- **Joe Beda's talk "I'm Sorry About The YAML".** The talk itself was not found. The "Norway problem" attribution rests on the VMware Tanzu write-up of it.
- **The Jetstack post-mortem of a GKE outage caused by a fail-closed admission webhook.** The original address now redirects to an unrelated vendor page, so it is not cited. The self-blocking failure it describes is covered from the Kubernetes docs in 2.4.
- **Why Helm 3 removed Tiller.** From memory: Tiller ran in the cluster with broad permissions and was a security problem. The Helm 3 release post that was opened says only that Tiller was removed, so this is not in the main list.
- **Why the Hierarchical Namespace Controller was archived.** Only the archive date (17 April 2025) was confirmed, from the repository page. No stated reason was found.
- **Why KubeFed was archived.** The archive date (25 April 2023) and the README's pointer to a mailing-list discussion were confirmed; the discussion itself was not opened.
- **The KEP for updating StatefulSet volume claim templates** (believed to be KEP-4650) was not found at the expected path. Lesson 5.1 cites the open issue #68737 instead.
- **Operators and "RBAC sprawl".** No maintainer source was found that states this as a regret. Lesson 10.1 relies on the RBAC docs and one academic measurement paper, of which only the abstract was read.
- **GitOps tools arising outside the core.** No primary source was found that explains why Argo CD and Flux exist as separate projects. Lesson 11.3 covers the underlying gap (no set-level apply or prune in the core) from KEPs only. A KEP directory named `4706-deprecate-and-remove-kustomize` exists under sig-cli; its contents were not read.
- **Daniel Smith.** No retrospective talk or post was found. He is a listed author of KEP-555, cited in 1.5.
- **Kelsey Hightower's "platform for building platforms" tweet.** The tweet was not found; 13.3 quotes a 2018 interview that uses nearly the same words.
- **Version and date details stated from memory:** that dockershim was removed in v1.24, and that the cloud provider removal completed in v1.31. The cited posts confirm the removals happened but these version numbers were not checked, so they are left out of the main list.
- **Statements of absence.** Three summary sentences are inferences from the cited sources, not quotes: that server-side apply reports conflicts but does not enforce one writer per field (4.1), that set-level grouping, ordering and pruning live in tools outside the API (11.3), and that the Kubernetes core has no equivalent of Borg's history store (12.3). No source was found that contradicts them.
- **Not searched:** reddit.com, which the search tool cannot reach. No Reddit thread is cited.

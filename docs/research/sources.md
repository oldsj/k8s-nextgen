# Sources

Every external source linked from `docs/research/`, `docs/design.md` and `docs/adr/`, grouped by site, with the docs that cite it. Each doc's own text says what a source was used for and how it was checked.

"(search only)" marks a source that every citing doc marks "(search)": the page was not opened, and the claim rests on what the search result showed.

A local copy of Brian Grant's [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a) was kept in `docs/research/sources/` for reading and is not in the repository.

432 sources from 135 sites.

## github.com

- [`etcd-io/raft`](https://github.com/etcd-io/raft). Cited in [store-options.md](store-options.md).
- [kubernetes/community: API conventions, "Label, selector, and annotation conventions"](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md). Cited in [combined-view.md](combined-view.md), [k8s-lessons.md](k8s-lessons.md).
- [grafana/grafana-app-sdk: app SDK README](https://github.com/grafana/grafana-app-sdk). Cited in [cue.md](cue.md).
- [aurae-runtime/aurae: aurae](https://github.com/aurae-runtime/aurae). Cited in [node-os.md](node-os.md), [design.md](../design.md).
- [kubernetes/community: Changing the API](https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api_changes.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [cleverca22/not-os](https://github.com/cleverca22/not-os). Cited in [node-os.md](node-os.md).
- [kubernetes/autoscaler: Cluster Autoscaler FAQ](https://github.com/kubernetes/autoscaler/blob/master/cluster-autoscaler/FAQ.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [aurae-runtime/aurae: commit log](https://github.com/aurae-runtime/aurae/commits/main). Cited in [node-os.md](node-os.md).
- [hashicorp/consul: Consul issue 3712](https://github.com/hashicorp/consul/issues/3712) (search only). Cited in [store-options.md](store-options.md).
- [kubernetes/design-proposals-archive: Declarative application management in Kubernetes](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/declarative-application-management.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes: describe.go](https://github.com/kubernetes/kubernetes/blob/master/staging/src/k8s.io/kubectl/pkg/describe/describe.go). Cited in [combined-view.md](combined-view.md).
- [cloudfoundry/diego-design-notes: Diego design notes](https://github.com/cloudfoundry/diego-design-notes). Cited in [combined-view.md](combined-view.md).
- [cloudfoundry/bbs: Domains doc](https://github.com/cloudfoundry/bbs/blob/main/docs/050-domains.md). Cited in [combined-view.md](combined-view.md).
- [loopholelabs/drafter: Drafter](https://github.com/loopholelabs/drafter). Cited in [design.md](../design.md).
- [e2b-dev/infra](https://github.com/e2b-dev/infra) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [melgenek/f8n: f8n](https://github.com/melgenek/f8n). Cited in [store-options.md](store-options.md), [design.md](../design.md).
- [firecracker-microvm/firecracker: getting started](https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md) (search only). Cited in [node-os.md](node-os.md).
- [canonical/go-dqlite: go-dqlite](https://github.com/canonical/go-dqlite). Cited in [store-options.md](store-options.md).
- [hashicorp/go-memdb: go-memdb](https://github.com/hashicorp/go-memdb). Cited in [store-options.md](store-options.md).
- [golemcloud/golem: Golem](https://github.com/golemcloud/golem). Cited in [design.md](../design.md).
- [grafana/thema](https://github.com/grafana/thema). Cited in [cue.md](cue.md).
- [argoproj/argo-cd: health rules](https://github.com/argoproj/argo-cd/blob/master/docs/operator-manual/health.md). Cited in [combined-view.md](combined-view.md).
- [kubernetes-retired/heapster: Heapster deprecation timeline](https://github.com/kubernetes-retired/heapster/blob/master/docs/deprecation.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [sebadob/hiqlite: hiqlite README](https://github.com/sebadob/hiqlite). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [kubernetes-sigs/cluster-api: Improving status in CAPI resources](https://github.com/kubernetes-sigs/cluster-api/blob/main/docs/proposals/20240916-improve-status-in-CAPI-resources.md). Cited in [combined-view.md](combined-view.md).
- [cue-lang/cue: issue 1470](https://github.com/cue-lang/cue/issues/1470). Cited in [cue.md](cue.md).
- [cue-lang/cue: issue 2209](https://github.com/cue-lang/cue/issues/2209). Cited in [cue.md](cue.md).
- [cue-lang/cue: issue 2853](https://github.com/cue-lang/cue/issues/2853). Cited in [cue.md](cue.md).
- [cue-lang/cue: issue 391](https://github.com/cue-lang/cue/issues/391). Cited in [cue.md](cue.md).
- [kubernetes-sigs/karpenter: Karpenter README](https://github.com/kubernetes-sigs/karpenter/blob/main/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kcl-lang/lib: KCL bindings](https://github.com/kcl-lang/lib). Cited in [cue.md](cue.md).
- [kcp-dev/kcp: kcp](https://github.com/kcp-dev/kcp). Cited in [design.md](../design.md).
- [kubernetes/enhancements: KEP-1040: API priority and fairness](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/1040-priority-and-fairness/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1101: Immutable fields](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/1101-immutable-fields/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1205: Bound service account tokens](https://github.com/kubernetes/enhancements/blob/master/keps/sig-auth/1205-bound-service-account-tokens/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1287: In-place update of pod resources](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/1287-in-place-update-pod-resources/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1602: Structured logging](https://github.com/kubernetes/enhancements/blob/master/keps/sig-instrumentation/1602-structured-logging/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1635: Prevent perma-beta](https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/1635-prevent-permabeta/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1645: Multi-cluster services API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-multicluster/1645-multi-cluster-services-api/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-1847: Auto-remove StatefulSet PVCs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/1847-autoremove-statefulset-pvcs/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2021: HPA scale to zero](https://github.com/kubernetes/enhancements/blob/master/keps/sig-autoscaling/2021-scale-from-zero/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2091: AdminNetworkPolicy](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/2091-admin-network-policy/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2221: Removing dockershim from kubelet](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/2221-remove-dockershim/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2307: Job tracking without lingering pods](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/2307-job-tracking-without-lingering-pods/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2330: Migrating API objects to latest storage version](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/2330-migrating-api-objects-to-latest-storage-version/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2340: Consistent reads from cache](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/2340-Consistent-reads-from-cache/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2377: Kustomize](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cli/2377-Kustomize/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2395: Removing in-tree cloud provider code](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cloud-provider/2395-removing-in-tree-cloud-providers/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2799: Reduction of secret-based service account tokens](https://github.com/kubernetes/enhancements/blob/master/keps/sig-auth/2799-reduction-of-secret-based-service-account-token/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-2804: Consolidate workload controllers status](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/2804-consolidate-workload-controllers-status/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3017: Unhealthy pod eviction policy for PDBs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/3017-pod-healthy-policy-for-pdb/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3063: Dynamic resource allocation (withdrawn)](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/3063-dynamic-resource-allocation/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3136: Beta APIs are off by default](https://github.com/kubernetes/enhancements/blob/master/keps/sig-architecture/3136-beta-apis-off-by-default/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3157: Watch-list](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/3157-watch-list/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3329: Retriable and non-retriable pod failures for Jobs](https://github.com/kubernetes/enhancements/blob/master/keps/sig-apps/3329-retriable-and-non-retriable-failures/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3488: CEL for admission control](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/3488-cel-admission-control/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3659: ApplySet, kubectl apply --prune redesign](https://github.com/kubernetes/enhancements/blob/master/keps/sig-cli/3659-kubectl-apply-prune/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-383: New Event API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-instrumentation/383-new-event-api-ga-graduation/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-3866: nftables kube-proxy backend](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/3866-nftables-proxy/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-4192: Storage version migrator in-tree](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/4192-svm-in-tree/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-4381: DRA structured parameters](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/4381-dra-structured-parameters/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-4563: Eviction request API](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/4563-eviction-request-api/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-4671: Gang scheduling](https://github.com/kubernetes/enhancements/blob/master/keps/sig-scheduling/4671-gang-scheduling/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-5067](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/5067-pod-generation/README.md). Cited in [combined-view.md](combined-view.md).
- [kubernetes/enhancements: KEP-5080: Ordered namespace deletion](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/5080-ordered-namespace-deletion/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-555: Server-side apply](https://github.com/kubernetes/enhancements/blob/master/keps/sig-api-machinery/555-server-side-apply/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-563: IPv4/IPv6 dual-stack](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/563-dual-stack/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-589: Efficient node heartbeats](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/589-efficient-node-heartbeats/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-624: Scheduling framework](https://github.com/kubernetes/enhancements/blob/master/keps/sig-scheduling/624-scheduling-framework/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-752: EndpointSlices](https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/0752-endpointslices/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: KEP-753: Sidecar containers](https://github.com/kubernetes/enhancements/blob/master/keps/sig-node/753-sidecar-containers/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/enhancements: kep.yaml](https://github.com/kubernetes/enhancements/blob/master/keps/sig-autoscaling/2021-scale-from-zero/kep.yaml). Cited in [k8s-lessons.md](k8s-lessons.md).
- [hoyle1974/khronoscope: Khronoscope](https://github.com/hoyle1974/khronoscope). Cited in [design.md](../design.md).
- [k3s-io/kine: kine](https://github.com/k3s-io/kine). Cited in [design.md](../design.md).
- [k3s-io/kine: kine issue 87](https://www.github.com/k3s-io/kine/issues/87) (search only). Cited in [store-options.md](store-options.md).
- [knative/specs: Knative Serving API specification](https://github.com/knative/specs/blob/main/specs/serving/knative-api-specification-1.0.md). Cited in [combined-view.md](combined-view.md).
- [kubernetes-sigs/cli-utils: kstatus README](https://github.com/kubernetes-sigs/cli-utils/blob/master/pkg/kstatus/README.md). Cited in [combined-view.md](combined-view.md).
- [ahmetb/kubectl-tree: kubectl-tree](https://github.com/ahmetb/kubectl-tree). Cited in [combined-view.md](combined-view.md).
- [kubernetes/design-proposals-archive: Kubernetes design principles](https://github.com/kubernetes/design-proposals-archive/blob/main/architecture/principles.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes: kubernetes issue 1225](https://github.com/kubernetes/kubernetes/issues/1225). Cited in [combined-view.md](combined-view.md).
- [kubernetes/design-proposals-archive: Kubernetes monitoring architecture](https://github.com/kubernetes/design-proposals-archive/blob/main/instrumentation/monitoring_architecture.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes-retired/hierarchical-namespaces](https://github.com/kubernetes-retired/hierarchical-namespaces). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes-retired/kubefed](https://github.com/kubernetes-retired/kubefed). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes#103675, CVE-2021-25740](https://github.com/kubernetes/kubernetes/issues/103675). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes#60807](https://github.com/kubernetes/kubernetes/issues/60807). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes#68737](https://github.com/kubernetes/kubernetes/issues/68737). Cited in [k8s-lessons.md](k8s-lessons.md).
- [kubernetes/kubernetes#7856, "Eliminate Phase and simplify Conditions"](https://github.com/kubernetes/kubernetes/issues/7856). Cited in [k8s-lessons.md](k8s-lessons.md).
- [cue-lang/cue: LSP wiki](https://github.com/cue-lang/cue/wiki/LSP:-Getting-started). Cited in [cue.md](cue.md).
- [lxc/incus-os](https://github.com/lxc/incus-os) (search only). Cited in [node-os.md](node-os.md).
- [MantissaLabs/mantissa: Mantissa](https://github.com/MantissaLabs/mantissa). Cited in [design.md](../design.md).
- [kubernetes-sigs/metrics-server: metrics-server README](https://github.com/kubernetes-sigs/metrics-server/blob/master/README.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [canonical/microk8s: MicroK8s issue 3227](https://github.com/canonical/microk8s/issues/3227). Cited in [store-options.md](store-options.md).
- [mirendev/runtime: Miren](https://github.com/mirendev/runtime). Cited in [design.md](../design.md).
- [monogon-dev/monogon: monogon](https://github.com/monogon-dev/monogon). Cited in [node-os.md](node-os.md).
- [nabla-containers/runnc: nabla-containers](https://github.com/nabla-containers/runnc) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [agentsea/nebulous: nebulous](https://github.com/agentsea/nebulous). Cited in [design.md](../design.md).
- [cloudfoundry/bbs: Overview of LRPs](https://github.com/cloudfoundry/bbs/blob/main/docs/030-lrps.md). Cited in [combined-view.md](combined-view.md).
- [oxidecomputer/omicron: Oxide's Omicron](https://github.com/oxidecomputer/omicron). Cited in [design.md](../design.md).
- [valyentdev/ravel: Ravel](https://github.com/valyentdev/ravel). Cited in [design.md](../design.md).
- [cue-lang/cue: README](https://github.com/cue-lang/cue). Cited in [cue.md](cue.md).
- [bottlerocket-os/bottlerocket: README](https://github.com/bottlerocket-os/bottlerocket). Cited in [node-os.md](node-os.md).
- [canonical/dqlite: README](https://github.com/canonical/dqlite). Cited in [store-options.md](store-options.md).
- [cockroachdb/pebble: README](https://github.com/cockroachdb/pebble). Cited in [store-options.md](store-options.md).
- [etcd-io/bbolt: README](https://github.com/etcd-io/bbolt). Cited in [store-options.md](store-options.md).
- [rminnich/u-root: README via a fork](https://github.com/rminnich/u-root) (search only). Cited in [node-os.md](node-os.md).
- [cue-lang/cue: releases](https://github.com/cue-lang/cue/releases). Cited in [cue.md](cue.md).
- [flatcar/Flatcar: repo](https://github.com/flatcar/Flatcar). Cited in [node-os.md](node-os.md).
- [kairos-io/kairos: repo](https://github.com/kairos-io/kairos). Cited in [node-os.md](node-os.md).
- [linuxkit/linuxkit: repo](https://github.com/linuxkit/linuxkit). Cited in [node-os.md](node-os.md).
- [rivet-dev/rivet: Rivet](https://github.com/rivet-dev/rivet). Cited in [design.md](../design.md).
- [rk8s-dev/rk8s: rk8s](https://github.com/rk8s-dev/rk8s). Cited in [design.md](../design.md).
- [kubernetes/kubernetes: rollout_status.go](https://github.com/kubernetes/kubernetes/blob/master/staging/src/k8s.io/kubectl/pkg/polymorphichelpers/rollout_status.go). Cited in [combined-view.md](combined-view.md).
- [opencontainers/runtime-spec: runtime-spec pull request](https://github.com/opencontainers/runtime-spec/pull/1241) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [deeplethe/sandstorm: Sandstorm](https://github.com/deeplethe/sandstorm). Cited in [design.md](../design.md).
- [siderolabs/talos](https://github.com/siderolabs/talos). Cited in [node-os.md](node-os.md).
- [bazelbuild/starlark: spec](https://github.com/bazelbuild/starlark/blob/c63d43647e651381fde7fbe004b0ac1a726a4240/spec.md). Cited in [cue.md](cue.md).
- [spiffe/spire: SPIRE server reference, v1.9.5](https://github.com/spiffe/spire/blob/v1.9.5/doc/spire_server.md). Cited in [secrets.md](secrets.md).
- [stefanprodan/timoni](https://github.com/stefanprodan/timoni). Cited in [cue.md](cue.md).
- [instavm/tarit: tarit](https://github.com/instavm/tarit). Cited in [design.md](../design.md).
- [hashicorp/nomad: The command's source](https://github.com/hashicorp/nomad/blob/main/command/job_status.go). Cited in [combined-view.md](combined-view.md).
- [grafana/thema: Thema PR 193](https://github.com/grafana/thema/pull/193). Cited in [cue.md](cue.md).
- [pingcap/tidb: TiDB](https://github.com/pingcap/tidb) (search only). Cited in [store-options.md](store-options.md).
- [talos-systems/toolchain: toolchain repo](https://github.com/talos-systems/toolchain) (search only). Cited in [node-os.md](node-os.md).
- [psviderski/uncloud: Uncloud](https://github.com/psviderski/uncloud). Cited in [design.md](../design.md).
- [cue-lang/cue: v0.13.0](https://github.com/cue-lang/cue/releases/tag/v0.13.0). Cited in [cue.md](cue.md).
- [cue-lang/cue: v0.18.0](https://github.com/cue-lang/cue/releases/tag/v0.18.0). Cited in [cue.md](cue.md).
- [kubernetes/autoscaler: Vertical Pod Autoscaler: known limitations](https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/known-limitations.md). Cited in [k8s-lessons.md](k8s-lessons.md).
- [wasmCloud/wasmCloud: wasmCloud](https://github.com/wasmCloud/wasmCloud). Cited in [design.md](../design.md).

## kubernetes.io

- [Admission webhook good practices](https://kubernetes.io/docs/concepts/cluster-administration/admission-webhooks-good-practices/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Completing the largest migration in Kubernetes history](https://kubernetes.io/blog/2024/05/20/completing-cloud-provider-migration/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Considerations for large clusters](https://kubernetes.io/docs/setup/best-practices/cluster-large/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Container Storage Interface (CSI) for Kubernetes GA](https://kubernetes.io/blog/2019/01/15/container-storage-interface-ga/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Dockershim: The Historical Context](https://kubernetes.io/blog/2022/05/03/dockershim-historical-context/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Don't Panic: Kubernetes and Docker](https://kubernetes.io/blog/2020/12/02/dont-panic-kubernetes-and-docker/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Encrypting confidential data at rest](https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/). Cited in [secrets.md](secrets.md).
- [Event v1 API reference](https://kubernetes.io/docs/reference/kubernetes-api/cluster-resources/event-v1/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Future of CRDs: Structural Schemas](https://kubernetes.io/blog/2019/06/20/crd-structural-schema/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Garbage collection](https://kubernetes.io/docs/concepts/architecture/garbage-collection/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Good practices for Kubernetes Secrets](https://kubernetes.io/docs/concepts/security/secrets-good-practices/). Cited in [secrets.md](secrets.md).
- [Horizontal Pod Autoscaling, "Migrating Deployments and StatefulSets to horizontal autoscaling"](https://kubernetes.io/docs/tasks/run-application/horizontal-pod-autoscale/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Ingress NGINX Retirement: What You Need to Know](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Introducing ingress2gateway; Simplifying Upgrades to Gateway API](https://kubernetes.io/blog/2023/10/25/introducing-ingress2gateway/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Introducing Kueue](https://kubernetes.io/blog/2022/10/04/introducing-kueue/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes 1.22: Server Side Apply moves to GA](https://kubernetes.io/blog/2021/08/06/server-side-apply-ga/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes 1.23: Dual-stack IPv4/IPv6 Networking Reaches GA](https://kubernetes.io/blog/2021/12/08/dual-stack-networking-ga/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes 1.35: In-Place Pod Resize Graduates to Stable](https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes API and Feature Removals In 1.22](https://kubernetes.io/blog/2021/07/14/upcoming-changes-in-kubernetes-1-22/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes blog](https://kubernetes.io/blog/2026/04/23/kubernetes-v1-36-userns-ga/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Kubernetes deprecation policy](https://kubernetes.io/docs/reference/using-api/deprecation-policy/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes Federation Evolution](https://kubernetes.io/blog/2018/12/12/kubernetes-federation-evolution/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes v1.28: Introducing native sidecar containers](https://kubernetes.io/blog/2023/08/25/native-sidecar-containers/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Kubernetes v1.34: DRA has graduated to GA](https://kubernetes.io/blog/2025/09/01/kubernetes-v1-34-dra-updates/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Logging architecture](https://kubernetes.io/docs/concepts/cluster-administration/logging/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Multi-tenancy](https://kubernetes.io/docs/concepts/security/multi-tenancy/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Network Policies, "What you can't do with network policies"](https://kubernetes.io/docs/concepts/services-networking/network-policies/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [NFTables mode for kube-proxy](https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [PodSecurityPolicy Deprecation: Past, Present, and Future](https://kubernetes.io/blog/2021/04/06/podsecuritypolicy-deprecation-past-present-and-future/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Role Based Access Control Good Practices](https://kubernetes.io/docs/concepts/security/rbac-good-practices/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Scaling Kubernetes Networking With EndpointSlices](https://kubernetes.io/blog/2020/09/02/scaling-kubernetes-networking-with-endpointslices/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/). Cited in [k8s-lessons.md](k8s-lessons.md), [secrets.md](secrets.md).
- [Three Tenancy Models For Kubernetes](https://kubernetes.io/blog/2021/04/15/three-tenancy-models-for-kubernetes/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Using a KMS provider for data encryption](https://kubernetes.io/docs/tasks/administer-cluster/kms-provider/). Cited in [secrets.md](secrets.md).
- [Using Finalizers to Control Deletion](https://kubernetes.io/blog/2021/05/14/using-finalizers-to-control-deletion/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Versions in CustomResourceDefinitions](https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Why Kubernetes doesn't use libnetwork](https://kubernetes.io/blog/2016/01/why-kubernetes-doesnt-use-libnetwork/). Cited in [k8s-lessons.md](k8s-lessons.md).

## developer.hashicorp.com

- [auto-unseal with transit](https://developer.hashicorp.com/vault/tutorials/auto-unseal/autounseal-transit). Cited in [secrets.md](secrets.md).
- [database secrets engine](https://developer.hashicorp.com/vault/docs/secrets/databases). Cited in [secrets.md](secrets.md).
- [Deployments HTTP API](https://developer.hashicorp.com/nomad/api-docs/deployments). Cited in [combined-view.md](combined-view.md).
- [disconnect block](https://developer.hashicorp.com/nomad/docs/job-specification/disconnect). Cited in [secrets.md](secrets.md).
- [install docs](https://developer.hashicorp.com/nomad/docs/install) (search only). Cited in [node-os.md](node-os.md).
- [keyring block](https://developer.hashicorp.com/nomad/docs/configuration/keyring). Cited in [secrets.md](secrets.md).
- [Nomad consensus docs](https://developer.hashicorp.com/nomad/docs/concepts/consensus) (search only). Cited in [store-options.md](store-options.md).
- [Nomad key management](https://developer.hashicorp.com/nomad/docs/manage/key-management). Cited in [secrets.md](secrets.md).
- [Nomad requirements](https://developer.hashicorp.com/nomad/docs/v1.1.x/install/production/requirements) (search only). Cited in [store-options.md](store-options.md).
- [Nomad variables](https://developer.hashicorp.com/nomad/docs/concepts/variables). Cited in [secrets.md](secrets.md).
- [Nomad workload identity](https://developer.hashicorp.com/nomad/docs/concepts/workload-identity). Cited in [secrets.md](secrets.md).
- [reconcile summaries](https://developer.hashicorp.com/nomad/commands/system/reconcile-summaries). Cited in [combined-view.md](combined-view.md).
- [template block](https://developer.hashicorp.com/nomad/docs/job-specification/template). Cited in [secrets.md](secrets.md).
- [Vault Agent persistent cache](https://developer.hashicorp.com/vault/docs/v1.21.x/agent-and-proxy/agent/caching/persistent-caches). Cited in [secrets.md](secrets.md).
- [Vault audit devices](https://developer.hashicorp.com/vault/docs/audit). Cited in [secrets.md](secrets.md).
- [Vault Kubernetes comparison](https://developer.hashicorp.com/vault/docs/deploy/kubernetes/comparisons). Cited in [secrets.md](secrets.md).
- [Vault seal concepts](https://developer.hashicorp.com/vault/docs/concepts/seal). Cited in [secrets.md](secrets.md).

## sqlite.org

- [ALTER TABLE](https://www.sqlite.org/lang_altertable.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [backup](https://www.sqlite.org/backup.html). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [deterministic functions](https://www.sqlite.org/deterministic.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [file format changes](https://www.sqlite.org/formatchng.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [foreign keys](https://www.sqlite.org/foreignkeys.html). Cited in [store-options.md](store-options.md).
- [forum](https://sqlite.org/forum/forumpost/09c94dfb08) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [How SQLite is tested](https://www.sqlite.org/testing.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [howtocorrupt](https://www.sqlite.org/howtocorrupt.html). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [limits](https://www.sqlite.org/limits.html). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [long-term support](https://sqlite.org/lts.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [recovery](https://sqlite.org/recovery.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [session extension](https://www.sqlite.org/sessionintro.html). Cited in [sqlite-control-plane.md](sqlite-control-plane.md), [store-options.md](store-options.md).
- [VACUUM](https://www.sqlite.org/lang_vacuum.html) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [WAL](https://www.sqlite.org/wal.html). Cited in [sqlite-control-plane.md](sqlite-control-plane.md), [store-options.md](store-options.md).

## pkg.go.dev

- [binding docs](https://pkg.go.dev/github.com/apple/foundationdb/bindings/go/src/fdb) (search only). Cited in [store-options.md](store-options.md).
- [cuelang.org/go/cue](https://pkg.go.dev/cuelang.org/go/cue). Cited in [cue.md](cue.md).
- [driver](https://pkg.go.dev/github.com/dolthub/driver/v2@v2.1.4) (search only). Cited in [store-options.md](store-options.md).
- [go.starlark.net/starlark](https://pkg.go.dev/go.starlark.net/starlark). Cited in [cue.md](cue.md).
- [kindsys package](https://pkg.go.dev/github.com/grafana/grafana-app-sdk/kindsys). Cited in [cue.md](cue.md).
- [modregistry](https://pkg.go.dev/cuelang.org/go/mod/modregistry). Cited in [cue.md](cue.md).
- [package docs](https://pkg.go.dev/modernc.org/sqlite). Cited in [sqlite-control-plane.md](sqlite-control-plane.md), [store-options.md](store-options.md).
- [package docs](https://pkg.go.dev/github.com/dgraph-io/badger) (search only). Cited in [store-options.md](store-options.md).
- [package page](https://pkg.go.dev/github.com/psviderski/uncloud@v0.20.0) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [pkg.go.dev](https://pkg.go.dev/github.com/siderolabs/talos/internal/app) (search only). Cited in [node-os.md](node-os.md).
- [standard library](https://pkg.go.dev/cuelang.org/go/pkg). Cited in [cue.md](cue.md).

## cuelang.org

- [cue help modules](https://cuelang.org/docs/reference/command/cue-help-modules/). Cited in [cue.md](cue.md).
- [evalv3 FAQ](https://cuelang.org/docs/concept/faq/upgrading-from-evalv2-to-evalv3/). Cited in [cue.md](cue.md).
- [FAQ](https://cuelang.org/docs/concept/faq/removing-list-arithmetic-operators-v0.11/). Cited in [cue.md](cue.md).
- [how-to](https://cuelang.org/docs/howto/use-the-built-in-function-error/). Cited in [cue.md](cue.md).
- [JSON Schema guide](https://cuelang.org/docs/concept/how-cue-works-with-json-schema). Cited in [cue.md](cue.md).
- [Kubernetes integration](https://cuelang.org/docs/integration/kubernetes/). Cited in [cue.md](cue.md).
- [OpenAPI guide](https://cuelang.org/docs/concept/how-cue-works-with-openapi/). Cited in [cue.md](cue.md).
- [the language specification](https://cuelang.org/docs/reference/spec/). Cited in [cue.md](cue.md).
- [tutorial](https://cuelang.org/docs/tutorial/working-with-the-central-registry). Cited in [cue.md](cue.md).

## aws.amazon.com

- [AWS announcement](https://aws.amazon.com/about-aws/whats-new/2026/02/amazon-ec2-nested-virtualization-on-virtual) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [AWS announcement](https://aws.amazon.com/about-aws/whats-new/2026/06/nested-virtualization-intel-us-gov-cloud/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [AWS announcement](https://aws.amazon.com/about-aws/whats-new/2026/06/aws-lambda-microvms) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [AWS compute blog](https://aws.amazon.com/blogs/compute/nitro-sandboxes-hardware-isolation-for-every-eks-pod-ecs-task-and-ec2-workload/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [AWS open source blog](https://aws.amazon.com/blogs/opensource/firecracker-open-source-secure-fast-microvm-serverless) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Improving deployment visibility for Amazon ECS services](https://aws.amazon.com/blogs/containers/improving-deployment-visibility-for-amazon-ecs-services) (search only). Cited in [combined-view.md](combined-view.md).
- [Introducing Karpenter – An Open-Source High-Performance Kubernetes Cluster Autoscaler](https://aws.amazon.com/blogs/aws/introducing-karpenter-an-open-source-high-performance-kubernetes-cluster-autoscaler/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Under the hood: Amazon EKS ultra scale clusters](https://aws.amazon.com/blogs/containers/under-the-hood-amazon-eks-ultra-scale-clusters/). Cited in [k8s-lessons.md](k8s-lessons.md).

## docs.siderolabs.com

- [components](https://docs.siderolabs.com/talos/v1.13/learn-more/components.md). Cited in [node-os.md](node-os.md).
- [ContainerConfig](https://docs.siderolabs.com/talos/v1.14/reference/configuration/container/containerconfig.md). Cited in [node-os.md](node-os.md).
- [development tools](https://docs.siderolabs.com/talos/v1.13/build-and-extend-talos/custom-images-and-development/talos-development-tools.md). Cited in [node-os.md](node-os.md).
- [extension services](https://docs.siderolabs.com/talos/v1.13/build-and-extend-talos/custom-images-and-development/extension-services.md) (search only). Cited in [node-os.md](node-os.md).
- [KubeSpan](https://docs.siderolabs.com/talos/latest/networking/kubespan). Cited in [design.md](../design.md).
- [SecureBoot](https://docs.siderolabs.com/talos/v1.13/platform-specific-installations/bare-metal-platforms/secureboot.md). Cited in [node-os.md](node-os.md).
- [Talos Linux](https://docs.siderolabs.com/talos/latest/learn-more/philosophy). Cited in [design.md](../design.md).
- [upgrading Talos](https://docs.siderolabs.com/talos/v1.13/configure-your-talos-cluster/lifecycle-management/upgrading-talos.md). Cited in [node-os.md](node-os.md).

## docs.aws.amazon.com

- [Amazon ECS service revisions](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-revision.html). Cited in [combined-view.md](combined-view.md).
- [AWS guide](https://docs.aws.amazon.com/eks/latest/userguide/bottlerocket-custom-variant.html) (search only). Cited in [node-os.md](node-os.md).
- [EC2 user guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [EC2 user guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/nitro-sandboxes-run-firecracker.html). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [ECS: Secrets Manager through environment variables](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html). Cited in [secrets.md](secrets.md).
- [ServiceDeployment](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_ServiceDeployment.html). Cited in [combined-view.md](combined-view.md).

## fly.io

- [Corrosion write-up](https://fly.io/blog/corrosion/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md), [store-options.md](store-options.md).
- [Fly.io blog](https://fly.io/blog/wrong-about-gpu/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Fly.io docs](https://www.fly.io/docs/reference/suspend-resume/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [infra log](https://fly.io/infra-log/sprites-api-sqlite-evictions/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [Macaroons Escalated Quickly](https://fly.io/blog/macaroons-escalated-quickly/). Cited in [secrets.md](secrets.md).
- [Operationalizing Macaroons](https://fly.io/blog/operationalizing-macaroons/). Cited in [secrets.md](secrets.md).

## rqlite.io

- [Change data capture](https://rqlite.io/docs/guides/cdc/). Cited in [store-options.md](store-options.md).
- [design](https://rqlite.io/docs/design/). Cited in [store-options.md](store-options.md).
- [FAQ](https://rqlite.io/docs/faq/). Cited in [store-options.md](store-options.md).
- [rqlite](https://rqlite.io/docs/api/non-deterministic/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [rqlite direct access](https://rqlite.io/docs/guides/direct-access/) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [rqlite performance](https://rqlite.io/docs/guides/performance/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## etcd.io

- [etcd data model](https://etcd.io/docs/v3.5/learning/data_model/) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [etcd failure modes](https://etcd.io/docs/v3.4/op-guide/failures/) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [etcd maintenance](https://etcd.io/docs/v3.5/op-guide/maintenance/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [etcd recovery](https://etcd.io/docs/v3.5/op-guide/recovery/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [etcd system limits](https://etcd.io/docs/v3.5/dev-guide/limit/). Cited in [k8s-lessons.md](k8s-lessons.md), [store-options.md](store-options.md).

## gvisor.dev

- [gVisor blog](https://gvisor.dev/blog/2023/04/28/systrap-release/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [gVisor blog](https://gvisor.dev/blog/2021/12/02/running-gvisor-in-production-at-scale-in-ant/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [gVisor checkpoint/restore](https://gvisor.dev/docs/user_guide/checkpoint_restore/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [gVisor performance guide](https://gvisor.dev/docs/architecture_guide/performance/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [gVisor platform guide](https://gvisor.dev/docs/architecture_guide/platforms/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## newreleases.io

- [pkgs v1.11.0 notes](https://newreleases.io/project/github/siderolabs/pkgs/release/v1.11.0) (search only). Cited in [node-os.md](node-os.md).
- [v0.15.0](https://newreleases.io/project/github/cue-lang/cue/release/v0.15.0). Cited in [cue.md](cue.md).
- [v0.15.0-alpha.1](https://newreleases.io/project/github/cue-lang/cue/release/v0.15.0-alpha.1). Cited in [cue.md](cue.md).
- [v0.18.0-alpha.2](https://newreleases.io/project/github/cue-lang/cue/release/v0.18.0-alpha.2). Cited in [cue.md](cue.md).
- [v0.3.0 notes](https://newreleases.io/project/github/cuelang/cue/release/v0.3.0). Cited in [cue.md](cue.md).

## raw.githubusercontent.com

- [hashicorp/raft: api.go](https://raw.githubusercontent.com/hashicorp/raft/main/api.go). Cited in [store-options.md](store-options.md).
- [cloud-hypervisor/cloud-hypervisor: Cloud Hypervisor live migration](https://raw.githubusercontent.com/cloud-hypervisor/cloud-hypervisor/main/docs/live_migration.md). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [firecracker-microvm/firecracker: Firecracker snapshot support](https://raw.githubusercontent.com/firecracker-microvm/firecracker/main/docs/snapshotting/snapshot-support.md). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [rqlite/rqlite: go.mod](https://raw.githubusercontent.com/rqlite/rqlite/master/go.mod). Cited in [store-options.md](store-options.md).
- [MaterializeInc/materialize: README](https://raw.githubusercontent.com/MaterializeInc/materialize/main/README.md) (search only). Cited in [store-options.md](store-options.md).

## cloud.google.com

- [65,000 nodes and counting: Google Kubernetes Engine is ready for trillion-parameter AI models](https://cloud.google.com/blog/products/containers-kubernetes/gke-65k-nodes-and-counting). Cited in [k8s-lessons.md](k8s-lessons.md).
- [How we built a 130,000-node GKE cluster](https://cloud.google.com/blog/products/containers-kubernetes/how-we-built-a-130000-node-gke-cluster/). Cited in [k8s-lessons.md](k8s-lessons.md).
- [launch post](https://cloud.google.com/blog/products/gcp/introducing-nested-virtualization-for) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Multi-cluster use cases](https://cloud.google.com/kubernetes-engine/fleet-management/docs/multi-cluster-use-cases). Cited in [k8s-lessons.md](k8s-lessons.md).

## docs.cloud.google.com

- [Cloud Run docs](https://docs.cloud.google.com/run/docs/about-execution-environments) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Compute Engine docs](https://docs.cloud.google.com/compute/docs/instances/nested-virtualization/overview). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [GKE Pod snapshots](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/pod-snapshots). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [GKE Sandbox](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/sandbox-pods). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## documentation.ubuntu.com

- [1.34 notes](https://documentation.ubuntu.com/canonical-kubernetes/latest/releases/snap/1.34/) (search only). Cited in [store-options.md](store-options.md).
- [1.36 LTS notes](https://documentation.ubuntu.com/canonical-kubernetes/latest/releases/snap/1.36/). Cited in [store-options.md](store-options.md).
- [Juju 4.0.0 notes](https://documentation.ubuntu.com/juju/latest/releasenotes/juju_4.0.x/juju_4.0.0/) (search only). Cited in [store-options.md](store-options.md).
- [LXD dqlite internals](https://documentation.ubuntu.com/lxd/latest/reference/dqlite-internals/) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## learn.microsoft.com

- [AKS docs](https://learn.microsoft.com/en-us/azure/aks/use-pod-sandboxing) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [CQRS pattern](https://learn.microsoft.com/en-us/azure/architecture/patterns/cqrs). Cited in [combined-view.md](combined-view.md).
- [Dasv6](https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/dasv6-series). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Dpsv6](https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/dpsv6-series). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## community.fly.io

- [announcement](https://community.fly.io/t/sunsetting-litefs-cloud/20829) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [Fly forum](https://community.fly.io/t/rust-init-code/761) (search only). Cited in [node-os.md](node-os.md).
- [Fly.io community](https://community.fly.io/t/gpu-migration-fly-io-gpus-will-be-deprecated-as-of-july-31-2026/27110) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## kubernetes.dev

- [KEP-2008](https://www.kubernetes.dev/resources/keps/2008/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [KEP-2340](https://www.kubernetes.dev/resources/keps/2340/) (search only). Cited in [store-options.md](store-options.md).
- [KEP-5823](https://www.kubernetes.dev/resources/keps/5823/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## linuxcontainers.org

- [Incus database docs](https://linuxcontainers.org/incus/docs/main/database/) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [IncusOS docs](https://linuxcontainers.org/incus-os/docs/main/). Cited in [node-os.md](node-os.md).
- [security reference](https://linuxcontainers.org/incus-os/docs/main/reference/security/) (search only). Cited in [node-os.md](node-os.md).

## siderolabs.com

- [origin story](https://www.siderolabs.com/blog/talos-linux-omni-an-origin-story-about-less-software-and-more-life). Cited in [node-os.md](node-os.md).
- [Sidero blog index](https://www.siderolabs.com/blog/page/7/) (search only). Cited in [node-os.md](node-os.md).
- [Talos Linux page](https://www.siderolabs.com/talos-linux). Cited in [node-os.md](node-os.md).

## static.googleusercontent.com

- [Borg, Omega, and Kubernetes, "Don't just number containers: give them labels" and "Be careful with ownership"](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/44843.pdf). Cited in [combined-view.md](combined-view.md), [k8s-lessons.md](k8s-lessons.md).
- [Large-scale cluster management at Google with Borg](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Omega: flexible, scalable schedulers for large compute clusters](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/41684.pdf). Cited in [combined-view.md](combined-view.md).

## tailscale.com

- [An unlikely database migration](https://tailscale.com/blog/an-unlikely-database-migration). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [Tailscale](https://tailscale.com/blog/sqlite-wal-reset-bug). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).
- [Tailscale, April 2022](https://tailscale.com/blog/database-for-2022). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## cockroachlabs.com

- [docs](https://www.cockroachlabs.com/docs/dev/as-of-system-time) (search only). Cited in [store-options.md](store-options.md).
- [introduction post](https://www.cockroachlabs.com/blog/pebble-rocksdb-kv-store/) (search only). Cited in [store-options.md](store-options.md).

## cue.dev

- [CUE for enterprises](https://cue.dev/products/cue-for-enterprises/). Cited in [cue.md](cue.md).
- [cue.dev](https://cue.dev/). Cited in [cue.md](cue.md).

## docs.docker.com

- [Swarm manager locking](https://docs.docker.com/engine/swarm/swarm_manager_locking/). Cited in [secrets.md](secrets.md).
- [Swarm secrets](https://docs.docker.com/engine/swarm/secrets/). Cited in [secrets.md](secrets.md).

## docs.hetzner.com

- [Hetzner Cloud FAQ](https://docs.hetzner.com/cloud/servers/faq/). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Hetzner docs](https://docs.hetzner.com/konsoleh/server-management/managed-vs-root-server/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## docs.redhat.com

- [OpenShift: enabling etcd encryption](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/etcd/etcd-encrypt). Cited in [secrets.md](secrets.md).
- [Red Hat etcd practices](https://docs.redhat.com/en/documentation/openshift_container_platform/4.20/html/etcd/etcd-practices) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## dolthub.com

- [Dolt, "cgo tradeoffs"](https://www.dolthub.com/blog/2024-05-01-cgo-tradeoffs/). Cited in [store-options.md](store-options.md).
- [replication](https://www.dolthub.com/docs/sql-reference/server/replication). Cited in [store-options.md](store-options.md).

## flatcar.org

- [disk layout](https://www.flatcar.org/docs/latest/devguide/sdk-disk-partitions/) (search only). Cited in [node-os.md](node-os.md).
- [rollback](https://www.flatcar.org/docs/latest/learning-series/immutability-updates-rollbacks) (search only). Cited in [node-os.md](node-os.md).

## helm.sh

- [Helm HIP 003: state](https://helm.sh/community/hips/archives/helm/helm-v3/003-state). Cited in [secrets.md](secrets.md).
- [Helm: Custom Resource Definitions](https://helm.sh/docs/chart_best_practices/custom_resource_definitions/). Cited in [k8s-lessons.md](k8s-lessons.md).

## man.archlinux.org

- [man page](https://man.archlinux.org/man/extra/mkosi/mkosi.1.en) (search only). Cited in [node-os.md](node-os.md).
- [systemd-repart](https://man.archlinux.org/man/systemd-repart.8) (search only). Cited in [node-os.md](node-os.md).

## modal.com

- [Modal blog](https://modal.com/blog/modal-gvisor-maintainer). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Modal docs](https://modal.com/docs/guide/vm-sandboxes). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## postgresql.org

- [18 announcement](https://www.postgresql.org/about/news/postgresql-18-released-3142/) (search only). Cited in [store-options.md](store-options.md).
- [Postgres 19 release notes](https://www.postgresql.org/docs/19/release-19.html). Cited in [store-options.md](store-options.md).

## rfd.shared.oxide.computer

- [Oxide RFD 508](https://rfd.shared.oxide.computer/rfd/0508). Cited in [store-options.md](store-options.md).
- [RFD 110](https://rfd.shared.oxide.computer/rfd/0110). Cited in [store-options.md](store-options.md).

## secrets-store-csi-driver.sigs.k8s.io

- [driver concepts](https://secrets-store-csi-driver.sigs.k8s.io/concepts). Cited in [secrets.md](secrets.md).
- [Secret auto rotation](https://secrets-store-csi-driver.sigs.k8s.io/topics/secret-auto-rotation). Cited in [secrets.md](secrets.md).

## speakerdeck.com

- [Kubernetes in the 2nd Decade](https://speakerdeck.com/thockin/kubernetes-in-the-2nd-decade). Cited in [k8s-lessons.md](k8s-lessons.md).
- [Why Service is the worst API in Kubernetes, and what we can do about it](https://speakerdeck.com/thockin/why-service-is-the-worst-api-in-kubernetes-and-what-we-can-do-about-it). Cited in [k8s-lessons.md](k8s-lessons.md).

## spiffe.io

- [SPIRE agent reference](https://spiffe.io/docs/latest/deploying/spire_agent/). Cited in [secrets.md](secrets.md).
- [SPIRE concepts](https://spiffe.io/docs/latest/spire-about/spire-concepts/). Cited in [secrets.md](secrets.md).

## systemd.io

- [boot assessment](https://systemd.io/AUTOMATIC_BOOT_ASSESSMENT) (search only). Cited in [node-os.md](node-os.md).
- [systemd credentials](https://systemd.io/CREDENTIALS/). Cited in [secrets.md](secrets.md).

## talos.dev

- [Talos docs](https://talos.dev/v1.9/_print) (search only). Cited in [node-os.md](node-os.md).
- [v1.3 docs](https://www.talos.dev/v1.3/learn-more/_print/) (search only). Cited in [node-os.md](node-os.md).

## usenix.org

- [Firecracker paper, NSDI 2020](https://www.usenix.org/conference/nsdi20/presentation/agache) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).
- [Janus, OSDI 2026](https://www.usenix.org/system/files/osdi26-lai.pdf). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## about.roblox.com

- [Roblox post-mortem](https://about.roblox.com/newsroom/2022/01/roblox-return-to-service-10-28-10-31-2021). Cited in [store-options.md](store-options.md).

## apple.github.io

- [known limitations, 8.0.1 docs](https://apple.github.io/foundationdb/known-limitations.html). Cited in [store-options.md](store-options.md).

## archive.fosdem.org

- [FOSDEM](https://archive.fosdem.org/2023/schedule/event/rust_aurae_a_new_pid_1_for_distributed_systems/) (search only). Cited in [node-os.md](node-os.md).

## argo-cd.readthedocs.io

- [Argo CD secret management](https://argo-cd.readthedocs.io/en/stable/operator-manual/secret-management/). Cited in [secrets.md](secrets.md).

## arxiv.org

- [Breaking the Bulkhead: Cross-Namespace Reference Vulnerabilities in Kubernetes Operators](https://arxiv.org/abs/2507.03387). Cited in [k8s-lessons.md](k8s-lessons.md).

## azure.microsoft.com

- [Azure blog](https://azure.microsoft.com/en-us/blog/nested-virtualization-in-azure/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## blog.cloudflare.com

- [September 2024](https://blog.cloudflare.com/sqlite-in-durable-objects/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## blog.dave.tf

- [A better Kubernetes, from the ground up](https://blog.dave.tf/post/new-kubernetes/). Cited in [design.md](../design.md).

## blogs.oracle.com

- [Oracle blog](https://blogs.oracle.com/cloud-infrastructure/firecracker-oci-vm-vs-bm). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## blogs.vmware.com

- [The Hate for YAML: The Hammer or the Nail?](https://blogs.vmware.com/tanzu/blog-the-hate-for-yaml-the-hammer-or-the-nail/). Cited in [k8s-lessons.md](k8s-lessons.md).

## canonical.com

- [replication explanation](https://canonical.com/dqlite/docs/explanation/replication) (search only). Cited in [store-options.md](store-options.md).

## cloudnativenow.com

- [Cloud Native Now](https://cloudnativenow.com/features/aws-rolls-out-nitro-sandboxes-to-give-containers-their-own-vm-security-boundary/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## cncf.io

- [CNCF](https://www.cncf.io/projects/flatcar/) (search only). Cited in [node-os.md](node-os.md).

## code.ornl.gov

- [nixpkgs verity-store commit, on a mirror](https://code.ornl.gov/mdf/nixpkgs/-/commit/942588c6866d55a252bdb3a7a0d4eef84162e987) (search only). Cited in [node-os.md](node-os.md).

## dagger.io

- [Ending support for the Dagger CUE SDK](https://dagger.io/blog/ending-cue-support). Cited in [cue.md](cue.md).

## dev.classmethod.jp

- [Classmethod write-up](https://dev.classmethod.jp/en/articles/ec2-nested-virtualization-support-non-bare-metal/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## dev.to

- [write-up](https://dev.to/tomaszwostal/when-your-homelab-grows-up-how-sqlite-took-down-my-k3s-control-plane-1kdp) (search only). Cited in [store-options.md](store-options.md).

## developers.cloudflare.com

- [changelog](https://developers.cloudflare.com/changelog/2025-04-10-d1-read-replication-beta) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## developers.redhat.com

- [Red Hat](https://developers.redhat.com/articles/2024/08/12/greenboot-automate-rollbacks-atomically-updated-systems) (search only). Cited in [node-os.md](node-os.md).

## digitalocean.com

- [community question](https://www.digitalocean.com/community/questions/does-digitalocean-support-nested-kvm-now). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## discourse.nixos.org

- [Cyberus update](https://discourse.nixos.org/t/cyberus-linux-september-update-image-based-systems/80347). Cited in [node-os.md](node-os.md).

## discuss.dgraph.io

- [long-standing discussion](https://discuss.dgraph.io/t/discussion-badgerdb-should-offer-arbitrarily-sized-atomic-transactions/8736) (search only). Cited in [store-options.md](store-options.md).

## discuss.hashicorp.com

- [HashiCorp forum](https://discuss.hashicorp.com/t/talos-os-for-nomad/29020) (search only). Cited in [node-os.md](node-os.md).

## discuss.kubernetes.io

- [security advisory](https://discuss.kubernetes.io/t/security-advisory-multiple-secret-leaks-when-verbose-logging-is-enabled/13282). Cited in [secrets.md](secrets.md).

## docs.datomic.com

- [architecture](https://docs.datomic.com/on-prem/architecture.html) (search only). Cited in [store-options.md](store-options.md).

## docs.dolthub.com

- [querying history](https://docs.dolthub.com/sql-reference/version-control/querying-history) (search only). Cited in [store-options.md](store-options.md).

## docs.edgeless.systems

- [2.0 docs](https://docs.edgeless.systems/constellation/2.0/architecture/images) (search only). Cited in [node-os.md](node-os.md).

## docs.equinix.com

- [Equinix docs](https://docs.equinix.com/metal/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## docs.fedoraproject.org

- [docs](https://docs.fedoraproject.org/fr/fedora-coreos/auto-updates/) (search only). Cited in [node-os.md](node-os.md).

## docs.fly.io

- [Fly.io secrets](https://docs.fly.io/apps/secrets). Cited in [secrets.md](secrets.md).

## docs.k3s.io

- [K3s datastore](https://docs.k3s.io/datastore). Cited in [store-options.md](store-options.md).

## docs.oracle.com

- [Oracle Linux KVM image](https://docs.oracle.com/iaas/oracle-linux/kvm/index.htm) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## edgeless.systems

- [Edgeless blog](https://www.edgeless.systems/blog/constellation-mkosi-minimal-tcb-tailor-made-for-measured-boot) (search only). Cited in [node-os.md](node-os.md).

## enterprisedb.com

- [EDB guide to External Secrets](https://www.enterprisedb.com/docs/postgres_for_kubernetes/latest/cncf-projects/external-secrets/). Cited in [secrets.md](secrets.md).

## factory.talos.dev

- [Image Factory](https://factory.talos.dev/) (search only). Cited in [node-os.md](node-os.md).

## freedesktop.org

- [man page](https://www.freedesktop.org/software/systemd/man/253/systemd-sysupdate.html) (search only). Cited in [node-os.md](node-os.md).

## gateway-api.sigs.k8s.io

- [Gateway API documentation](https://gateway-api.sigs.k8s.io/docs/). Cited in [k8s-lessons.md](k8s-lessons.md).

## git.k8s.io

- [KEP-1753](https://git.k8s.io/enhancements/keps/sig-instrumentation/1753-logs-sanitization). Cited in [secrets.md](secrets.md).

## gitlab.com

- [dependency update quoting the notes](https://gitlab.com/yaook/operator/-/merge_requests/3195). Cited in [cue.md](cue.md).

## gokrazy.org

- [gokrazy](https://gokrazy.org/). Cited in [node-os.md](node-os.md).

## goteleport.com

- [Teleport backends](https://goteleport.com/docs/reference/backends) (search only). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## grafana.com

- [kinds maturity guide](https://grafana.com/docs/grafana/latest/developers/kinds/maturity/). Cited in [cue.md](cue.md).

## hashicorp.com

- [HashiCorp licensing FAQ](https://hashicorp.com/license-faq) (search only). Cited in [store-options.md](store-options.md).

## hn.svelte.dev

- [Hacker News](https://hn.svelte.dev/item/46202624). Cited in [cue.md](cue.md).

## holos.run

- [Announcing Holos](https://holos.run/blog/announcing-holos). Cited in [cue.md](cue.md).

## huggingface.co

- [paper](https://huggingface.co/papers/2411.19043.md). Cited in [cue.md](cue.md).

## ideas.digitalocean.com

- [feature request](https://ideas.digitalocean.com/core-compute-platform/p/enable-nested-kvm-in-amd-servers). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## infoq.com

- [InfoQ](https://infoq.com/news/2026/09/gke-pod-snapshots-benchmarks) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## instances.vantage.sh

- [Vantage](https://instances.vantage.sh/aws/ec2/c8i.metal-48xl) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## itnext.io

- [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a). Cited in [combined-view.md](combined-view.md), [k8s-lessons.md](k8s-lessons.md), [0002-one-revision-per-kind.md](../adr/0002-one-revision-per-kind.md), [0003-declared-and-observed-objects.md](../adr/0003-declared-and-observed-objects.md).

## javadoc.io

- [ServiceAccountTokenProjection field text](https://javadoc.io/static/io.kubernetes/client-java-proto/17.0.0/io/kubernetes/client/proto/V1.ServiceAccountTokenProjection.html). Cited in [secrets.md](secrets.md).

## jepsen.io

- [Jepsen analysis](https://jepsen.io/analyses/datomic-pro-1.0.7075) (search only). Cited in [store-options.md](store-options.md).

## justingarrison.com

- [Kubernetes 2.0](https://justingarrison.com/blog/2024-06-06-kubernetes-2.0). Cited in [design.md](../design.md).

## kairos.io

- [architecture](https://kairos.io/docs/architecture/meta/) (search only). Cited in [node-os.md](node-os.md).

## kb.vshn.ch

- [VSHN ADR 0044](https://kb.vshn.ch/app-catalog/adr/0044-configuration-language-kcl-vs-cue.html). Cited in [cue.md](cue.md).

## kcl-lang.io

- [KCL's comparison with Pkl](https://www.kcl-lang.io/blog/2024-03-22-pkl-kcl-comparison). Cited in [cue.md](cue.md).

## keda.sh

- [KEDA concepts](https://keda.sh/docs/latest/concepts/). Cited in [k8s-lessons.md](k8s-lessons.md).

## kubernetespodcast.com

- [Kubernetes Podcast 159](https://kubernetespodcast.com/episode/159-talos/) (search only). Cited in [node-os.md](node-os.md).

## kubevela.io

- [CUE 0.14 compatibility layer](https://kubevela.io/docs/next/upgrade-guides/v1.11/cue-compatibility-layer/). Cited in [cue.md](cue.md).

## learn.arm.com

- [Arm learning path](https://learn.arm.com/learning-paths/servers-and-cloud-computing/nested-virtualization/1-preparation/) (search only). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## lists.freedesktop.org

- [systemd-devel, 2020](https://lists.freedesktop.org/archives/systemd-devel/2020-May/044649.html) (search only). Cited in [node-os.md](node-os.md).

## litestream.io

- [Litestream, how it works](https://litestream.io/how-it-works/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## lkml.iu.edu

- [RFC cover letter](https://lkml.iu.edu/hypermail/linux/kernel/2402.3/02173.html). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## lucaberton.com

- [TalosCon recap](https://lucaberton.com/blog/taloscon-2026-amsterdam-day-1-recap/) (search only). Cited in [node-os.md](node-os.md).

## matduggan.com

- [What would a Kubernetes 2.0 look like](https://matduggan.com/what-would-a-kubernetes-2-0-look-like/). Cited in [design.md](../design.md).

## media.ccc.de

- [talk, All Systems Go 2024](https://media.ccc.de/v/all-systems-go-2024-251-reproducible-and-immutable-os-images-with-nixos) (search only). Cited in [node-os.md](node-os.md).

## mintlify.com

- [third-party docs mirror](https://mintlify.com/ubicloud/ubicloud/concepts/control-plane) (search only). Cited in [store-options.md](store-options.md).

## mozilla.org

- [MPL 2.0 FAQ](https://www.mozilla.org/en-US/MPL/2.0/FAQ/) (search only). Cited in [node-os.md](node-os.md).

## news.ycombinator.com

- [HN thread](https://news.ycombinator.com/item?id=44317825). Cited in [design.md](../design.md).

## northflank.com

- [Northflank blog](https://northflank.com/blog/kata-containers-vs-gvisor). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## openai.com

- [Scaling Kubernetes to 7,500 nodes](https://openai.com/index/scaling-kubernetes-to-7500-nodes/). Cited in [k8s-lessons.md](k8s-lessons.md).

## opensource.com

- [Google's Kelsey Hightower talks Kubernetes and community](https://opensource.com/article/18/1/kelsey-hightower-kubernetes-community). Cited in [k8s-lessons.md](k8s-lessons.md).

## philipotoole.com

- [rqlite 8.0](https://philipotoole.com/rqlite-8-0-large-dataset-support-and-core-feature-upgrades/). Cited in [sqlite-control-plane.md](sqlite-control-plane.md).

## pkl-lang.org

- [pkl-go evaluator](https://pkl-lang.org/go/0.8.0/evaluation.html). Cited in [cue.md](cue.md).

## prnewswire.com

- [press release](https://www.prnewswire.com/de/news-releases/sequoia-backed-cue-labs-the-company-behind-widely-adopted-cue-open-source-project-emerges-from-stealth-to-tackle-multi-billion-dollar-configuration-challenge-302599637.html). Cited in [cue.md](cue.md).

## ranger.uta.edu

- [PVM, SOSP 2023](https://ranger.uta.edu/~jrao/papers/sosp23.pdf). Cited in [isolation-without-kvm.md](isolation-without-kvm.md).

## runtimewire.com

- [Runtime Wire](https://runtimewire.com/article/yardi-buys-sidero-labs-talos-linux-hypervisor) (search only). Cited in [node-os.md](node-os.md).

## snowflake.com

- [Snowflake engineering](https://www.snowflake.com/en/blog/how-foundationdb-powers-snowflake-metadata-forward) (search only). Cited in [store-options.md](store-options.md).

## status.openai.com

- [OpenAI incident write-up, 11 December 2024](https://status.openai.com/incidents/ctrsv3lwd797/write-up). Cited in [k8s-lessons.md](k8s-lessons.md).

## stgraber.org

- [Graber, 2025](https://stgraber.org/2025/11/07/introducing-incusos/). Cited in [node-os.md](node-os.md).

## superfly.github.io

- [subscriptions API](https://superfly.github.io/corrosion/api/subscriptions.html). Cited in [store-options.md](store-options.md).

## support.akuity.io

- [Akuity knowledge base](https://support.akuity.io/kb/why-argo-cd-is-not-rendering-owner-references-in-the-ui). Cited in [combined-view.md](combined-view.md).

## support.hashicorp.com

- [Reconciling Nomad job status](https://support.hashicorp.com/hc/en-us/articles/29674092065939-Reconciling-Nomad-Job-Status-Ensuring-Consistency-Between-UI-and-CLI). Cited in [combined-view.md](combined-view.md).

## tapoueh.org

- [report](https://tapoueh.org/blog/2026/09/getting-ready-for-postgresql-19/) (search only). Cited in [store-options.md](store-options.md).

## thenewstack.io

- [Tim Hockin: Kubernetes Needs a Complexity Budget](https://thenewstack.io/tim-hockin-kubernetes-needs-a-complexity-budget/). Cited in [k8s-lessons.md](k8s-lessons.md).

## theregister.com

- ['Boringly reliable': Red Hat architect thinks Kubernetes is 'mostly done'](https://www.theregister.com/2020/06/17/kubernetes_clayton_coleman_interview/). Cited in [k8s-lessons.md](k8s-lessons.md).

## tip.cuelang.org

- [example guide](https://tip.cuelang.org/docs/draft/cldd/spotting-errors-earlier-docker-compose-files). Cited in [cue.md](cue.md).

## uapi-group.org

- [UAPI summit notes](https://uapi-group.org/docs/minutes/2024-09-24__image-based-linux-summit) (search only). Cited in [node-os.md](node-os.md).

## webull.com

- [press release](https://www.webull.com/news/15576613942412288) (search only). Cited in [node-os.md](node-os.md).

## wiki.nixos.org

- [NixOS wiki](https://wiki.nixos.org/wiki/NixOS-based_distributions) (search only). Cited in [node-os.md](node-os.md).

## x86.lol

- [Stecklina, 2024](https://x86.lol/generic/2024/08/28/systemd-sysupdate.html). Cited in [node-os.md](node-os.md).

## yugabyte.com

- [Yugabyte](https://www.yugabyte.com/blog/why-we-changed-yugabyte-db-licensing-to-100-open-source/) (search only). Cited in [store-options.md](store-options.md).

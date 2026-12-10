---
status: proposed
---

# Volumes come in three fixed classes, with no optional abilities

Fork, snapshot, live moves and scale to zero only mean something for stateful workloads if volumes can follow their instances, but requiring every volume to snapshot, clone and move would exclude shared file storage, databases on raw local disks, and very large volumes. A volume therefore belongs to one of three classes (portable, pinned, shared), each with fixed abilities that a provider implements fully or not at all. What a workload can do follows from the classes of its volumes and is stated in the plan when it is declared.

**A Shared volume exists on its own.** It is storage on another system, such as an NFS export, declared once as an object: its provider, its location, and one owner, a user ID and a group ID. The cluster attaches it and never creates or deletes it. A workload attaches it whole or at a path inside it, read-only or read-write. Every instance that writes to it writes as the volume's owner, whatever user its image asks for, so no instance writes to it as root. The plan lists every workload that can write to each Shared volume, and at which path. Hard links work between workloads that attach the same path, as a download client and a media server need when one hands files to the other without a copy.

A lost volume is never silently replaced: the system never reports success over lost data. Once a node has reported a volume made, the control plane tells the node that the volume exists. A node that cannot find it reports it missing and creates nothing, and the workload is held with a diagnosis until a person acknowledges the loss with `volume replace --empty`.

## Considered Options

- **One class with every ability mandatory.** Rejected: it leaves behind shared storage, raw-disk databases and large volumes.
- **Abilities optional per provider, as in Kubernetes' storage interface.** Rejected: what works is discovered when an operation fails, and snapshots end up inconsistent across providers.

## Consequences

- A volume lost by accident keeps its workload down until a person acknowledges the loss. In the first build the control plane, the fake node and the real node's agent hold to this.
- The set of classes is closed. A storage system that fits none of them cannot be offered as a volume.
- Cloud block storage qualifies as portable only with a stop-and-copy move, so each class has to state the cost of its move for the scheduler.
- Software that insists on running as its own user ID may not run on a Shared volume, because its writes are made as the volume's owner.
- A change one writer makes to a Shared volume is not announced to a reader. Under the Sandbox class gVisor sets up no notification of changes made outside the sandbox, so software that watches a folder for new files must scan it instead ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 1).
- Nothing on a Shared volume is snapshotted or forked, so a workload with one cannot be forked, and its memory image, if it sleeps, does not cover the volume.
- NFS under gVisor has open defects: unlinking one of several hard links leaves a `.nfsXXXX` file, so a recursive delete fails; some write errors at `fsync` and `close` are dropped; and an export that squashes root refuses user 0, which writing as the volume's owner avoids. Whether file locks reach the NFS server is not known ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 1). Hard links over NFS under gVisor are tested before Shared volumes are built ([build-plan.md](../build-plan.md)).
- Under the MicroVM class a Shared volume needs a filesystem shared into the guest. Cloud Hypervisor offers virtio-fs and Firecracker does not, which is one reason the MicroVM class runs on Cloud Hypervisor ([ADR 0013](0013-isolation-classes.md)).
- A memory image can be paired only with volumes that can be snapshotted in the pause. An instance with a Pinned volume, which has no snapshot, has nothing to pair an image with, so it sleeps by stopping and wakes cold ([ADR 0019](0019-portable-volumes-fencing-and-replication.md); [research/spike-memory-image-identity.md](../research/spike-memory-image-identity.md)).

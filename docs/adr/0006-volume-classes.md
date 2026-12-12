---
status: proposed
---

# Volumes come in three fixed classes, with no optional abilities

Fork, snapshot, live moves and scale to zero only mean something for stateful workloads if volumes can follow their instances, but requiring every volume to snapshot, clone and move would exclude shared file storage, databases on raw local disks, and very large volumes. A volume therefore belongs to one of three classes (portable, pinned, shared), each with fixed abilities that a provider implements fully or not at all. What a workload can do follows from the classes of its volumes and is stated in the plan when it is declared.

**A Shared volume exists on its own.** It is storage on another system, such as an NFS export, declared once as an object: its provider, its location, and one owner, a user ID and a group ID. The cluster attaches it and never creates or deletes it. A workload attaches it whole or at a path inside it, read-only or read-write. Every instance that writes to it writes as the volume's owner, whatever user its image asks for, so no instance writes to it as root. The plan lists every workload that can write to each Shared volume, and at which path. Hard links work between workloads that attach the same path, as a download client and a media server need when one hands files to the other without a copy.

**An NFS export for Sandbox instances maps every request to the volume's owner.** Under the Sandbox class, gVisor's sentry and gofer reach the node's NFS client as the node's root, whatever user the instance runs as. So the export decides whether a sandbox can write at all. On an export that squashes root, the NFS server's default, a sandbox cannot create a file, even as the volume's owner. On an export that maps every request to one anonymous user and group, set to the volume's owner (`all_squash,anonuid=<owner>,anongid=<owner>`), writes and hard links between sandboxes work, and the files are owned by the owner at the server. An export that does not squash root works too, but then the owner rule rests on the sandbox alone, so the export that maps to the owner is the one required. Shown with runsc release-20261130.0 and the first build's agent flags, on one VM ([experiments/x1-nfs-hard-links](../../experiments/x1-nfs-hard-links/README.md)).

A lost volume is never silently replaced: the system never reports success over lost data. Once a node has reported a volume made, the control plane tells the node that the volume exists. A node that cannot find it reports it missing and creates nothing, and the workload is held with a diagnosis until a person acknowledges the loss with `volume replace --empty`.

**A Pinned volume's data outlives its store.** A node labels each volume it makes ready with the volume's tenant path and name and its filesystem's UUID, as LVM tags in the first build. Told to make a new volume, a node first looks for a volume labelled with that name; if it finds one it makes nothing beside it and reports the volume missing, naming what it found. It adopts such a volume only with leave given at the node for that name, and only when it is the one candidate, is not open, mounted or attached, holds the labelled filesystem and is at least the declared size. It then renames it to the new identity and keeps the old one in a label. So a fresh store on the same machine gets a volume's data back by the node's label and the owner's leave, never as an empty volume made beside it.

**A database is restored from a dump with its writers held.** The workloads that write to it are held ([design.md](../design.md#workload-unit)) before anything touches the database, the dump is restored as one transaction, a restore that fails leaves them held and the database as it was, and only a changeset that names `hold: none` lets them write again.

## Considered Options

- **One class with every ability mandatory.** Rejected: it leaves behind shared storage, raw-disk databases and large volumes.
- **Abilities optional per provider, as in Kubernetes' storage interface.** Rejected: what works is discovered when an operation fails, and snapshots end up inconsistent across providers.

## Consequences

- A volume lost by accident keeps its workload down until a person acknowledges the loss. In the first build the control plane, the fake node and the real node's agent hold to this.
- A label is the node's own evidence and travels with the volume, not with the store. Costs: a volume made before labels existed has none, so a fresh store makes an empty volume beside it; a label does not follow a copy of the device to another volume group; and root on the node can copy a label onto another volume.
- A restore needs a way into the database. The first build has no way to run a command in an instance, so its restore runs through the node as root; and only one live workload may attach a Pinned volume, so a restore without root on the node makes the dump workload a one-shot job.
- The set of classes is closed. A storage system that fits none of them cannot be offered as a volume.
- Cloud block storage qualifies as portable only with a stop-and-copy move, so each class has to state the cost of its move for the scheduler.
- Software that insists on running as its own user ID may not run on a Shared volume, because its writes are made as the volume's owner.
- A change one writer makes to a Shared volume is not announced to a reader. Under the Sandbox class gVisor sets up no notification of changes made outside the sandbox, not even by another sandbox on the same mount, so software that watches a folder for new files must scan it instead. Without such notice, a reader on another node sees a new name after up to about 60 s, the NFS client's directory cache by default ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 1).
- Nothing on a Shared volume is snapshotted or forked, so a workload with one cannot be forked, and its memory image, if it sleeps, does not cover the volume.
- The cluster cannot read an NFS server's export options, so an export that squashes root is found when the first write fails, with `EACCES` or `EPERM`. Writing as user 0 is refused even on the export that maps to the owner.
- NFS under gVisor has open defects, even on the right export ([experiments/x1-nfs-hard-links](../../experiments/x1-nfs-hard-links/README.md); [research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 1):
  - Unlinking one of several hard links leaves a `.nfsXXXX` file that keeps the data, even after the last name is gone, until the sandbox stops. On one mount, a recursive delete of a folder that held such a file fails with `ENOTEMPTY`.
  - File locks, `fcntl` and `flock`, do not reach between two sandboxes: one takes a lock the other holds.
  - A `close` without `fsync` returns no error on a full export and the data is lost; `fsync` reports `ENOSPC`.
  - Over two mounts, standing for two nodes, the server can give a deleted file's inode number to a new file, and a sandbox that held the old file then gets `ESTALE` reading the new one, for at least 70 s. A host process does not.
  - Not run: two real nodes, a real NAS or another NFS server, mount options other than the kernel's defaults, a runsc release after 20261130.0, and the MicroVM class.
- Under the MicroVM class a Shared volume needs a filesystem shared into the guest. Cloud Hypervisor offers virtio-fs and Firecracker does not, which is one reason the MicroVM class runs on Cloud Hypervisor ([ADR 0013](0013-isolation-classes.md)).
- A memory image can be paired only with volumes that can be snapshotted in the pause. An instance with a Pinned volume, which has no snapshot, has nothing to pair an image with, so it sleeps by stopping and wakes cold ([ADR 0019](0019-portable-volumes-fencing-and-replication.md); [research/spike-memory-image-identity.md](../research/spike-memory-image-identity.md)).

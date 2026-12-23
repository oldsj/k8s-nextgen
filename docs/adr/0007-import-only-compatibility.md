---
status: proposed
---

# Kubernetes configuration is imported; the Kubernetes API is never emulated

Running existing Kubernetes operators would need an emulated Kubernetes API, and operators expect to write status onto objects they do not own and to be served several versions of a type at once, which contradicts one writer per object and one revision per kind. Compatibility is therefore one-way: a tool translates Kubernetes manifests and rendered Helm charts into changesets for the built-in kinds, and operators do not run. The project does not depend on adoption, so it can afford this.

## Considered Options

- **Import plus an emulated Kubernetes API good enough for operators.** Rejected: it means re-implementing, and keeping forever, the parts of Kubernetes this design removes.
- **No compatibility at all.** Rejected: import is cheap and removes the first obstacle to trying a real workload.

## Consequences

- Software built as Kubernetes controllers on custom types (Argo Workflows, Argo CD, Tekton, Kubeflow, cert-manager, every operator) does not run. Its function is covered by the core, re-expressed as kinds and controllers, or kept on a Kubernetes cluster alongside.
- Software that launches work through a pluggable launcher (an Airflow executor, a JupyterHub spawner) needs a new plugin, so the job interface has to stay sufficient for one: launch, watch, read logs, read the exit status, cancel.
- This is the largest group of users the design leaves behind.

## Not built yet

The importer.

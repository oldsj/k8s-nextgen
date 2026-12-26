# Stores of earlier releases

One small store for each release, as that release left it after a clean stop. `ng-server`'s test `core` starts `ngd` on a copy, which brings it forward in one finalize entry, rebuilds the store from its log alone, and compares the two databases' digests (ADR 0020).

- **`store-0`** stands for the release before the first. No release 0 shipped. Its seed is this release's without the kind `node_facts`, a node's `memory_overcommit`, a workload's `root_size`, `scratch` and `ports[].ipv4` with their copies in a placement, a placement's `limit` and `charge`, a volume's `from_backup`, `from_node` and `from_copy`, the fact `sandbox` of two diagnoses and `restore` of one, the diagnosis R0120 and the controller `records`, and with another default, another budget and one kind less that the controller `sessions` writes (`seed_before` in `crates/ng-server/tests/core/rig.rs`). It holds two tenants, a node, a volume, workloads with a file, a call that waits, one that waited and one that was deleted, a kind of a tenant's own carried through a rename, and an approval applied and so retired.

Once a release is installed anywhere, its store is never made again: a release that cannot carry it is wrong. Until then a change to the seed or to the store's format may leave `store-0` behind, and it is made again:

```sh
STORE=/a/new/folder cargo test -p ng-server --test core -- --ignored record
```

Keep `log/`, `state.clean` and `state.db` of what it makes.

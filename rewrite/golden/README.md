# Stores of earlier releases

One small store for each release, as that release left it after a clean stop. `tests/core/core.sh`, a step of the gate, opens a copy of each with this release, which brings it forward in one finalize entry, rebuilds it from its log alone, and compares the two databases' digests (ADR 0020).

- **`store-0`** stands for the release before the first. No release 0 shipped. Its seed is this release's without the kind `node_facts`, a node's `memory_overcommit` and the controller `records`, and with another default and another budget (`seed_before` in `tests/core/lib.rs`). It holds two tenants, a node, a volume, workloads with a file, a call that waits and one that was deleted, a kind of a tenant's own carried through a rename, and an approval applied.

Once a release is installed anywhere, its store is never made again: a release that cannot carry it is wrong. Until then a change to the seed or to the store's format may leave `store-0` behind, and it is made again:

```sh
cd rewrite/tests/core && cp ../../Cargo.lock . && cargo run --offline --bin make-store -- NEW_FOLDER
```

Keep `log/`, `state.clean` and `state.db` of what it makes.

# k8s-nextgen

A cluster orchestrator built around a transactional, typed, versioned state store. The name is a working name. It is meant to be better than Kubernetes for the people who run it: a change is planned before it is made, applied whole or not at all, and explained when it does not work.

**This is an experiment.** It has no release and no users, and anything in it may change. It backs up an application's volumes and restores them, but it cannot yet bring back a machine that is lost, so put nothing on it that you want to keep.

## What is here

- [rewrite/](rewrite/) is the platform, in Rust. Today it runs on one machine, amd64 or arm64: sandboxed workloads, volumes, secrets, and routes behind a sign-in. [rewrite/PLAN.md](rewrite/PLAN.md) says what is built, what is not, and which of its budgets it misses. The work is paused; [rewrite/STATUS.md](rewrite/STATUS.md) says where it stands.
- [docs/design.md](docs/design.md) is the design, [docs/adr/](docs/adr/) holds the decisions behind it, and [CONTEXT.md](CONTEXT.md) the terms.
- [experiments/](experiments/) holds the trials that the design rests on, among them an earlier build in Go, which is frozen.

## Try it

There is no bundle to download. You build one from a checkout, on Ubuntu 24.04, for the processor of the machine that builds it. It takes [rustup](https://rustup.rs) and these packages:

```sh
sudo apt-get update
sudo apt-get install --yes build-essential curl autoconf automake libtool pkg-config
```

From the top of the checkout:

```sh
export CARGO_TARGET_DIR=$HOME/nextgen-target
(cd rewrite && rustup toolchain install)
rewrite/bundle/programs.sh "$HOME/nextgen-programs"
rewrite/bundle/mkfs-erofs.sh "$HOME/nextgen-programs/mkfs.erofs"
rewrite/bundle/build.sh "$HOME/nextgen-programs" "$HOME/nextgen-$(dpkg --print-architecture).tar.gz"
```

Copy the file to a machine or a virtual machine that is for nothing else, since the install changes its network and its services. [Getting started](docs/getting-started.md) goes on from there, to a page behind a sign-in. [An application with data](docs/an-application.md) is the page after it.

## License

[Apache License 2.0](LICENSE), Copyright 2026 James Olds. Two files are not covered by it: [compose.yml](experiments/first-build/scripts/oneapp/compose.yml) is the example of [Vikunja](https://vikunja.io) and belongs to its authors, and [srcguard.c](experiments/network-spike/verify/ebpf/srcguard.c), a small program for the kernel, is under the GPL, as it says itself.

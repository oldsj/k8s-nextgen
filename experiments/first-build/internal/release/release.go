// Package release names this release: its version, which bootstrap records as the cluster
// version, and which the handshake will carry (ADR 0020).
package release

// Version is this release's version. A store records the cluster version at bootstrap.
const Version = 10

// The sandbox's memory (plans/stage4.md, decision 1). A declared memory size includes the
// sandbox's own memory, so the seed's memory minimum is the floor, and plan shows the share.
//
// Both were measured in stage 4 slice 1, on one arm64 VM, with the runs at the same time and
// under no traffic. Five of five runs were ready for 30 s with no kill at 32, 48, 64 and
// 96 MiB, so the plan's rule (the smallest such size, a power of two, at least twice the
// share) gives 32 MiB. The sandbox's own memory was 11 to 13 MiB at idle.
const (
	MemoryFloor  = 32 << 20 // bytes: the smallest memory a workload may declare
	SandboxShare = 12 << 20 // bytes: about how much of a declared size the sandbox itself uses
)

// RootfsWrites is how much an instance may write to its own root filesystem, in bytes. runsc
// keeps the writes in a file on the node's disk; past this a write fails with ENOSPC inside
// the instance (plans/stage4.md, "Build log: a limit on root filesystem writes").
const RootfsWrites = 512 << 20

// LogRotate is how large an instance's log grows while it runs, in bytes, before the
// supervisor moves it to log.1, replacing the older file. One older file is kept, so an
// instance's output takes at most twice this on the node's disk.
const LogRotate = 4 << 20

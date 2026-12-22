---
status: proposed
---

# The node link is one typed connection the node opens, versioned from the first release

Everything the control plane knows of a node, and everything a node is told, crosses one connection. The first build's protocol reached version 17 in the days it was built. It taught what the link has to say, and it carries the marks of how it grew: a node's whole assignment travels in one frame, so files were left out when it was full; a report has room for one execution of an instance, so nothing can say that the old one still answers while the next is pulled; an end is dropped once a report has shown it, so two kills at the wrong time lose it; and reasons are sentences that the control plane reads back. It is designed again, with that meaning and none of its bytes. No node that speaks the first build's protocol will be kept.

- **The node opens it, over TLS 1.3 under the baseline** ([ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md)), on the control plane's one port, under a protocol name of its own, with no HTTP between. The port speaks TLS on loopback too: a plain one exists only in a test build. The control plane is known by its authority's key, pinned when the machine joined: the join file carries `sha384:` and the hash of the authority's public key. The node is known by a P-384 key that never leaves it: its first message signs a fixed text, the connection's exporter (RFC 9266) and the message itself. A join file's secret is sent once, to a server already checked, to bind that key. The first message is at most 16 KiB, since whoever sends it has proved nothing yet, and says who the node is and what it can do. What it runs comes in the first report.
- **Messages are strict JSON in frames of at most 1 MiB.** An unknown field is refused. Whatever is larger, a declared file's content or an instance's output, goes on a second connection, by its digest or by its position, so that it never delays the first.
- **What a node should run is a set, sent in parts and applied whole.** The control plane sends the changes from the version the node has, or the whole set, between a start that names the version changed and an end that carries a digest of everything in it. The node acts only when its own digest agrees. So a set may be of any size, and no part of it is ever left out for room. One item must fit a frame: nothing that grows with the cluster is one item, and admission refuses a workload or a secret that would not fit.
- **What a node reports is its state, not what happened.** A report is sent when something changed, at most five a second, with a session and a number. Each execution has an identity of its own, and an instance may have several. The control plane counts a report only in the node's current session, for an instance placed on it, at the current generation ([ADR 0028](0028-evidence-outcomes-and-watches.md)).
- **An end is the exception, and is repeated until it is stored.** How an execution ended is written on the node's disk by its supervisor, sent until the control plane names it as stored, and removed once the node is no longer asked to run that instance at that generation. Until then the node reports the execution as ended. Without the second condition an agent that restarts just after the first would find a job in its set, no record of it, and run it again.
- **A failure is a code with figures** ([ADR 0017](0017-diagnoses-are-declared.md)).
- **A node publishes what it can enforce as facts**, and is sent nothing that rests on a fact it did not publish.
- **No message names a path, a command or a user on the node.** The control plane can ask only for typed things that the agent knows how to make: an instance, a volume, a gateway, a peer, a backup run. Whoever takes the control plane gets every sandboxed workload and no shell; whoever takes a node cannot reach another through it.

**It changes by whole versions.** Each version's messages are a module of their own, frozen when a release ships it. A description of each, with every message, field, type, refusal code, reason and the text the proof signs, is written by the build to a file kept in the repository, and the gate fails when they differ; the first build's pin left out the last three, and two of its versions differed only in those. A control plane speaks its own release's version and the one before. The first message names the one version it is written in; a control plane that does not speak it answers with those it does, in a form that never changes, and the node tries again. Frames recorded from each shipped version are decoded by every later release's gate, and a node one release behind is run against the new control plane before a release.

## Considered Options

- **Carry the first build's version 17.** It has run on real machines, and an install has been raised on it with its store kept. Rejected: each fault above is in its shape, so fixing them is a new protocol in any case, and it would bring the shapes of versions 10 to 16 with it.
- **gRPC, or Protocol Buffers alone.** Rejected: it brings an HTTP/2 stack and generated code into the program that runs as root, and its rule that an unknown field is skipped is the wrong one here: a node that skips a restore order makes the volume empty.
- **A compact binary form.** Not taken: a set of 26 instances is some tens of kilobytes, and a frame a person can read in a log has found faults. The codec is one function, so this can change with a version.
- **The node polls.** Rejected: a change would wait for the poll, or the node would never rest.
- **Trust on first use, for the control plane's key.** Rejected: it trusts whatever answers first, when an impostor is easiest.
- **A plain port on loopback beside the TLS one**, as the first build has for the owner's commands. Rejected: a local user who takes it while the control plane is down receives the tokens clients send, and a forwarded port makes a remote machine look local.
- **The control plane connects to nodes.** Rejected: a node behind a home router could not join, and every node would listen on a port as root.
- **Mutual TLS for the node.** Not taken: the port also serves people, who hold no certificate, and the proof bound to the connection gives the same.

## Consequences

- A field added is a version added. For a while after each release both ends carry two.
- A raise goes to the control plane first and to nodes after. A node two releases behind is refused, by name, and raised by hand.
- An end can be stored twice when an answer is lost, so storing is by the execution's identity and the second changes nothing.
- A node keeps the newest 20 ends of each instance. A node cut off for longer loses older ones, and each end it sends says how many before it were not kept. A count for the whole node was considered and refused: it names no instance, and nothing says when it has been stored, so it would be counted again with each repeat.
- An execution that no run of the control plane told a node of, because the control plane died between deciding and sending, is settled by the node's first report, which lists every execution it has a record of, ended ones too. A record is synced before its process starts, so an instance that is absent there has not run on that node, or its end is stored.
- With no control plane a node goes on running what it runs and restarts what ends, each start a new execution at the same generation. What it runs after a power cut with the control plane still away waits for a set kept sealed on its disk, which is not in the first release.

## Open

- **Live moves and memory images** need messages of their own between two nodes, beside this link. The set has room for an instance whose place changes while it runs, and nothing more is decided.

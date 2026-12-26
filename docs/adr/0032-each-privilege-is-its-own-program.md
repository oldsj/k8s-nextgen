---
status: proposed
---

# Each privilege is its own program, installed as one

One binary that is control plane, node agent, gateway, supervisor and command-line tool is easy to install. But then the process that runs as root on a node contains a web server, a database, a script engine and an image parser, and every supervisor of an instance maps all of it: 22 MiB resident each in the first build, for a job that needs almost nothing.

## Decision

The platform is several small programs, and what each may do is fixed by what it is:

| Program | Runs as | May |
|---|---|---|
| Control plane | A user of its own, with no capability | Read and write its store; accept connections; call certificate authorities, DNS providers and identity providers |
| Node agent | Root | Change its machine. It accepts no connection from any network |
| Supervisor, one for each execution | Root with no additional group, in a cgroup beside the instance's | Start `runsc` and stay the parent of gVisor's processes, keep the instance's output, write how it ended |
| Fetcher, one for each pull | A user of its own, with no capability | In two modes, reach a registry: for all of an image, or for the documents alone that show a login's right to an image the node has, or which image a tag names; in the third, with no network and no login, turn blobs into one image file |
| Edge: gateway and resolver | Two users of their own, with no capability | Serve on sockets the agent opened and handed over; the gateway connects to the instances its routes name, the resolver to the machine's name servers, and the node's rules refuse either anything else |
| Edge: relay to ports that listen on IPv4 alone | A user of its own, with no capability | Serve on the one socket the agent opened and handed over, and connect to those ports on its node; the node's rules refuse it anything else |
| `restic`, adopted, one for each step of a backup | A user of its own with one capability, to read every file | Read the one snapshot it is given, and send it to the backup target. It sees nothing else of the node |
| Command-line tool | The person who runs it; root for install, join and raise | What that person may. Source files are evaluated in a child of its own with an empty environment |

They are one release. One file is copied to a machine and one command makes a cluster; the programs are raised together, and two of different releases are never run together on one machine for longer than the raise takes. Where the design or a page says "one binary, one command", it now means one bundle and one command.

On a machine each bundle has a folder of its own, `/usr/local/lib/nextgen/b/N`, with its programs, its units and its sums. Two links say which bundle runs: `server` for the control plane, `node` for the agent, the drain and the command line, since a raise takes the one over before the other ([ADR 0020](0020-upgrades-expand-finalize-contract.md)). What an execution runs in, gVisor and the supervisor, is in `r/HASH`, named by its content: two bundles with the same gVisor share it, and nothing is started again for the second.

The programs that run as root contain no web server, no store, no script engine, no DNS library, no registry client and no archive reader. That is checked on the whole tree of what they link and not only on what they name, because a linked library's code can run before the program's first line. The list of outside crates in them is kept by hand, with versions, and a build that differs from the list fails.

What crosses from an unprivileged program to the agent is a typed message on a local socket or a file the agent checks, never a path, a command or a user name. The edge asks for its routes and certificates and says what it serves. The resolver says what a declared name was looked up as, and the agent decides which of those addresses it opens; neither can ask for any other change to the node.

**What is asked of the service manager.** On a node with systemd it starts the programs, restarts the agent, and has the drain run when the machine shuts down. It is asked for one thing more, by the agent itself: to undo a freeze of volumes after 9.5 s, by a transient timer, when what froze them and the agent are both stopped or gone ([ADR 0006](0006-volume-classes.md)). A node where systemd is not process 1 says that it makes no backups.

## Considered Options

- **One binary, each process confined by its unit and a system-call filter**. Rejected: a filter limits what a taken process may do and not what is in it, every supervisor pays for the whole binary, and nobody can say in one line what runs as root.
- **One binary that is several by the name it is called by.** Rejected for the same reasons; it only saves disk.
- **An agent with no root**, helped by a small root process that does each privileged act. Not taken now: nearly all of the agent's work is privileged, so the helper would have the agent's whole interface. What handles bytes from outside is what was moved out.
- **The supervisor inside the agent.** Rejected: instances would end with the agent.

## Consequences

- A bug in a parser of headers, names or images is in a process that holds no privilege on the node. A bug in the agent's link to the control plane is still a bug in a process that is root; its input is one typed protocol from an authenticated server.
- An execution's supervisor is about a megabyte (a budget, not measured), and stays up while the agent is replaced.
- More on disk: about 60 MiB for a machine with every program and about 25 MiB for one that is only a node. These are estimates. gVisor's `runsc` and the three sidecars it needs add 68 MiB on arm64, measured.
- The gateway needs its low ports opened by the agent, so a change of a gateway's address goes through the agent. A gateway process that crashes is started again with the same sockets, and connections wait in them.
- Whoever takes the gateway process still has the keys of the names it serves and sees their traffic. Whoever takes the control plane can place any sandboxed workload and read every secret. Neither gets a shell on a node by it.
- The relay carries connections between instances of every tenant on its node, and the gateway holds the certificates' keys and reads what strangers send. So they are two processes: whoever takes the relay reads, changes and cuts what it carries and has no key, and whoever takes the gateway reaches the instances its routes name and no others. Cost: one more process on a node with such a port.
- The fetcher and the edge run as user numbers that have no name on the node and own no file outside a folder of their own. Each fetch at a time has another number, so two fetchers cannot reach each other. The agent starts both, each in a cgroup with limits, and the edge goes on when the agent is replaced. The node's rules know these numbers: a fetcher reaches registries and the machine's name servers, and neither an instance nor the node itself, at any of its addresses.
- The edge puts a system-call filter on itself, and so does the fetcher: the step that reads what strangers packed can open no connection. The control plane refuses to start as root, whatever its unit says.
- A fetcher can write in its folder and nowhere else on the node, `/tmp` and shared memory included: every other mount is read-only to it. Only root enters the folder that holds the images, so a fetcher that has been taken reads neither another tenant's image nor what its config says. The resolver is held in the same way. It runs for as long as the node does, so what the machine unmounts goes from it too, or a disk would stay in use after it was let go of. The gateway and the relay are held so too. No read-only mount keeps a process from connecting to a socket, so of `/run`, where the machine's programs have theirs, these three see their own folder and nothing else. Limit: a socket elsewhere on the disk that lets any user connect, or one with an abstract name, is still within their reach.
- On the managed node, where the agent is the only userland, the same programs are in the image and the agent starts them in place of systemd ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)). Who undoes a freeze there when the agent is stopped is open: it has to be process 1, or something that process 1 started.
- The agent holds volumes still, and sends what it copied, by programs that it starts: itself under a word of its own for the first, `restic` for the second. `restic` is about 35 MiB of somebody else's code that reads whatever a tenant wrote and talks to a server outside. So of the node it has one capability, one snapshot, and no way to any other process, Unix socket or disk. It has the node's network, since the target is outside, and no rule of the node says where it may connect. Whoever takes it reads that one volume, and has the login of the target, which cannot delete, and the key of that volume's repository.
- The proxy for a tenant's calls ([ADR 0023](0023-networking.md)) is the edge program in a fourth role, inside the tenant's sandbox.

## Not built yet

The programs exist and the gate checks what links into the root ones. Not built ([rewrite/PLAN.md](../../rewrite/PLAN.md)):

- **The proxy for a tenant's calls,** and the managed node.

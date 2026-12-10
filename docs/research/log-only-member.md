# A third member that keeps only the log: ClickHouse's WalListener as evidence

Compiled on 2026-12-10. Sourcing: a plain link was opened on that date and the claim was checked against its text. Quotations are word for word. Statements marked "Inference" are this file's reading, not something a source says. A source that was named by another source and not opened is named in words, with no link.

This note records one write-up of a production design and its public discussion, and what they mean for three places in this design: how many full members the control plane's store needs, what a planned disruption must wait for, and how a volume class states what it survives.

## 1. What the article describes

The source is ClickHouse's engineering post [Why Postgres synchronous replication doesn't have to cost 3x](https://clickhouse.com/blog/why-postgres-synchronous-replication-doesnt-have-to-cost-3x), by Andrey Chudnovskiy and Gülçin Yıldırım Jelínek, with a page date of 9 December 2026. It describes a managed Postgres option with a primary, one full standby, and a small third party that persists the write-ahead log.

- **The third party holds the log and runs no database.** The component, WalListener, "receives the WAL stream and fsyncs it before acknowledging a commit." And: "It doesn't run a full Postgres engine, which is where most of the cost and capacity savings come from."
- **It is small.** It runs on "(typically about 1/16 of the primary's vCPUs, up to 2 vCPUs)".
- **Either of two parties acknowledges a commit.** In "two-acker mode: the standby and WalListener both receive the WAL stream", and "the primary confirms a commit as soon as either of them acknowledges it." The article contrasts this with the usual arrangement of two standbys, where "a commit is acknowledged once two of the three nodes have durably written the WAL".
- **When the standby is away, the listener is the only acknowledger, and it changes how it syncs.** "WalListener stops batching fsyncs and acknowledges each WAL record as soon as it’s on disk". It "continues operating in sole-acker mode until a new standby comes up."
- **Planned disruptions wait while only one party acknowledges.** "The Kubernetes operator holds off node drains, cluster upgrades and listener upgrades while the listener is in solo-acker mode."
- **The three parties are kept in different zones, and the rule is kept after a replacement.** The operator "Allows dynamic placement of the listeners on the availability zones alternative to the primary and standby." And: "If a replacement standby lands on the same AZ as the WalListener, the operator moves the listener to a different zone."
- **A failover may first replay what only the listener held.** When the primary fails and the standby is behind, "WalListener detects the primary failure and uploads the accumulated WAL segments to the archive." Then: "Failover machinery has the standby replay the uploaded WAL then promotes it without losing the most recent transactions."
- **The log is on local drives.** "We use locally attached NVMe, so commit latency and throughput remain consistently under 1ms, even when the standby is degraded."
- **The authors still recommend three full servers for availability.** "For business-critical workloads that need the strongest availability, we still recommend two standbys." With no hot standby ready when the primary fails, "it does mean downtime while a new primary comes up."
- **Prior art the article names.** Postgres's own "`pg_receivewal --synchronous` mode designed to support durability improvements since PostgreSQL 9.5", and "Shared-storage PostgreSQL offerings, such as Amazon Aurora, Databricks Lakebase, and Azure HorizonDB". None of those was opened for this note.

The article gives no failover time, no cost figure and no measurement of the commit latency it claims. It says a later post will cover the internals.

## 2. What the discussion adds

The source is the [Hacker News thread on the article](https://news.ycombinator.com/item?id=50835970), 18 comments when read. Two accounts appear to be the article's authors, by matching names; the thread does not confirm it.

- **It is a known shape.** One commenter: "This is mostly Spanners witness replica design." Another: "Looks like it's inspired by Neon's Safekeeper architecture", and "Both Neon's Safekeepers and ClickHouse's WalListener solve the exact same 3-AZ 2-of-3 WAL quorum problem on local NVMe." The thread links Neon's safekeeper protocol document, which was not opened here; this repository's own note on Neon is [neon.md](neon.md).
- **The strongest objection is about what is left after one failure.** "if you have a network disconnect and the witness promotes the standby, you are down to exactly 1 node."
- **The answer separates durability from availability.** An apparent author: "2 out of 3 failure like this loses availability but preserves durability."
- **Replay time is part of failover time.** The same account gives a rate, "it can be 200mb/s to 1GB/s of wal replay", for a set-up with full-page writes, and says the replay time "is added to failover time in case standby is behind."
- **Why not replicated network storage.** "Crash recovery can take quite a long time." "If you need failure recovery to happen in seconds and not minutes then a hot standby is better." And "those network storage layers are much slower than internal NvME."

## 3. Does the Raft library have such a member?

No, as of the pages read. The [etcd-io/raft README](https://github.com/etcd-io/raft) lists "Membership changes" among its features and names no member that holds a log without a state machine. A witness is proposed and not merged:

- [Issue 133, "Extended Raft algorithm with witness support"](https://github.com/etcd-io/raft/issues/133), opened in January 2024 and still open. It proposes a variant "designed for clusters with regular servers and a single witness". A maintainer wrote in March 2025: "We got stuck on merging #226, review or help split PR into smaller re-viewable chunks would be appriciated."
- [Pull request 168, "Extend Raft algorithm to support share witness"](https://github.com/etcd-io/raft/pull/168), a draft marked work in progress, with no review.

The library's source was not read for this note, so this rests on the README and the issue tracker.

## 4. What it means for this design

Each point below is inference from the sources above and from this repository's ADRs.

- **A log-only member fits this store better than it fits most.** In this design the Raft log is the durable record, and a member's database is a derived copy that is rebuilt from the log when it cannot be trusted ([ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)). A member that keeps the log and no database therefore holds everything that makes a write durable. Two full members and one log-only member would give a small installation three failure domains for the durability of a write, at the cost of two control-plane machines and a small third. It is not the volume's witness of [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md), which votes and holds no data.
- **What it would not give.** With one full member lost, one database remains. The control plane keeps deciding only while that member and the log-only member are both up, and nothing serves a read if the remaining full member is lost: availability is that of two members, durability that of three. This is the objection in the thread, and the authors' answer to it.
- **What stands in the way.** The library has no such member (section 3). An ordinary voter that runs no applier needs no library change, but Raft may elect it leader, and a leader here checks every constraint against the database before it proposes ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). It would have to decline to lead. Neither route has been tried.
- **A planned disruption should wait while it would remove the last acknowledging party.** The operator in the article holds off drains and upgrades in that state. The same rule for this design's Portable volumes: a drain or an upgrade the cluster starts does not take offline the node that holds a volume's only current copy.
- **Spread is a rule that keeps holding.** The article's operator moves the listener when a replacement lands beside it. A controller here is invoked again when what it reads changes ([ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md)), so the rule that a volume's copies and its witness sit on different nodes can be checked at every placement of a copy, not once.
- **Say what keeps writing and what holds the data, separately.** The dispute in the thread is between people counting two different things. A volume class, and a control plane's member set, should each state both: what must be up for writes to continue, and how many disks hold an acknowledged write.
- **Replay adds to recovery here too.** ADR 0009 already records that a start after an unclean stop replays every entry after the newest snapshot, at about 0.45 s per 1,000 small changesets, and leaves the bound open. The article's authors give the matching figure for Postgres and count it in failover time.
- **Local drives for the log.** The article puts the log on local NVMe for commit latency. This design's store and its default Portable provider both sit on local drives for the same reason; the article adds a production example and no measurement.

## Not verified

- No figure in the article was measured for this note, and the article shows none of its own measurements.
- That the two Hacker News accounts are the authors.
- The prior art the article and the thread name: `pg_receivewal --synchronous`, Aurora, Lakebase, HorizonDB, Spanner's witness replicas and Neon's safekeeper protocol. None was opened.
- Whether etcd-io/raft's source has anything toward a witness that its README and tracker do not show, and what the linked work outside that repository contains.
- Whether an ordinary voter with no applier can be kept from leading without harm to elections. Not tried.

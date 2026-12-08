---
status: proposed
---

# Outcomes and diagnoses are replicated, observations are matched to executions, and watches can reset

The central promise is an answer to "what did I approve, which parts took effect, and what evidence is left?" Three things decide whether that answer is reliable:

- **Where evidence lives.** If outcomes and diagnoses live with raw observations outside the log, a changeset's outcome and a diagnosis seen "since Tuesday" are lost or differ between replicas after a failover.
- **What identifies an execution.** Revision 7 is healthy on node A; the scheduler replaces the instance on node B without changing the declaration; A's last healthy report arrives after B's failure to start. Both carry revision 7, and the instance keeps its identity across moves, so a declaration's revision alone gives a fresh-looking, wrong answer.
- **How a watch recovers.** Two readiness changes can happen between two log entries, and a joined subscription changes when its target changes with no write to the subscribed row.

The decision:

- **Three places for evidence.**
  - **Outcomes and diagnosis transitions are decisions.** They are replicated through the log and compacted under decision retention ([ADR 0003](0003-declared-decisions-and-observed.md)). A changeset's outcome is opened in the same log entry as the changeset, so a crash or a lost client between the two cannot leave a changeset without one.
  - **An instance is a decision.** Its identity, placement, address and volume epoch grants are durable choices the control plane made. A restart is a new placement generation, decided after a backoff that is itself recorded, and the instance decision counts the failures in a row.
  - **Raw observations stay out of the log.** They are held by the leader, re-reported by nodes after a leader change, and expire to "unknown" under the view's rules.
- **Every observation names its execution.** A report carries the instance's placement generation, the node's session and a sequence number, besides the declaration's revision. Only evidence from the node the instance is placed on, in that node's current session, at the current placement generation, counts toward current health. A late report from an earlier placement is kept as history and ignored for health, so the view can honestly say zero instances are ready while a replacement starts.
- **The control plane orders each node's sessions, durably.** A report from a session the control plane has replaced is refused, and so is a report about an instance from a node it is not placed on. The order survives a control-plane restart, so a replaced session cannot register first after the restart and have its reports count ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- **Only fresh evidence decides.** An instance is ready, and a target converges, only on a recent report from its current execution, never on one from before an agent was away.
- **A diagnosis opens and ends as decisions, and is damped.** A diagnosis ends when the instance it names is ready, when another diagnosis replaces it, or when the workload is retired, and the end records which. The diagnoses of one workload open and end at a bounded rate, and the failures in a row are not reset by a brief ready, so a workload that flaps or crashes soon after it becomes ready backs off instead of writing to the log without limit.
- **An outcome has a terminal meaning.** Each changeset tracks an outcome per target. A target whose change is replaced by a later changeset before it converges is recorded as superseded, naming the changeset that first replaced it. When a target converges or fails, the outcome copies the evidence that decided it, so the answer survives the observations expiring. An outcome is a verdict at a time and a diagnosis is the current state: a later failure or recovery changes today's view and never rewrites whether yesterday's rollout completed.
- **Commit and convergence are separate acknowledgments.** Apply returns once the changeset is committed, then waits for convergence by default. Nothing after the proposal depends on the client staying connected. A client that loses the wait reads the outcome later by changeset or request ID ([ADR 0027](0027-admission-and-idempotent-requests.md)).
- **Watches have two guarantees.** A watch on declared objects and decisions is a durable change feed: it starts from a snapshot and a cursor, delivers whole transactions in order, and can resume from any cursor still within retention. A watch that includes observations is a current-state view: it can resume only while the leader that served it is still leading, and otherwise it gets an explicit reset and a new snapshot. Losing authorization, a store restore or a cursor outside retention also forces a reset. Joined subscriptions are re-evaluated when their target changes.

## Considered Options

- **All observations in the log.** Rejected: observations are the highest write rate in the system and would swamp the log. Nomad keeps only heartbeats off its log and still writes each allocation's status through it, batched every 50 ms ([state-model-prior-art.md](../research/state-model-prior-art.md)).
- **Outcomes computed on read from current observations.** Rejected: the answer for yesterday's changeset would change whenever today's state does, and disappear when observations expire.
- **Watches that silently skip intermediate observed states.** Rejected: a client cannot tell a skipped transition from one that never happened. A reset is honest.

## Consequences

- The observed store can lose everything on a leader change without losing an outcome, a diagnosis or a placement. Controllers already wait on a gap and do not act on it.
- The node agent protocol carries a session ID and a sequence number on every report, from the first build. It is defined once, in a typed schema the agent and the control plane are both built from, and tested with both: an agent and a control plane that disagree on one field's name and type silently turn off a diagnosis.
- Scenarios it must survive: commit, lose the reply, restart the leader, then read the outcome; a client that disconnects just after its changeset is proposed; a late healthy report from a node after its instance was moved; a report from a node the instance is not placed on; a control-plane restart while an agent on a replaced session still runs; two agents that claim one node; an instance that exits while its node's agent is down; a workload that flaps; a process that crashes a few seconds after each time it becomes ready; a disconnect between a watch's snapshot and its stream; a restart with an old cursor.
- The first end-to-end acceptance test: approve a change, lose the reply, lose the controller, replace the workload under the same name, reconnect the old node, and ask the restored system what happened to the original change. It should identify the original object, applied revision, controller decision, actual execution and any missing evidence.

## Open

- **What makes an outcome fail.** On the first diagnosis for its revision: the outcome reports a failure as soon as it is seen, but a rollout that fails once and then recovers stays failed while its workload runs. At a progress deadline, as Nomad does: a brief failure that recovers converges, but a real failure is reported only when the deadline passes.

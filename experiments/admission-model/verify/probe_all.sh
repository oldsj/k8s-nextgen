#!/usr/bin/env bash
# Runs every reachability probe against every passing variant except combined; writes probes.txt.
cd "$(dirname "$0")"
P="P_pipelined P_acceptOnPending P_quotaFull P_leaderChange P_lcInherit P_lcDrop P_admitOverInh P_retryInFlight P_rejected P_rejectedThenOk P_rejThenApplied P_replan P_apprApplied P_resolvedRef P_retiring P_gone P_expired P_expireAction P_policyChanged P_apprAfterPol P_decision P_apprAndDecision P_envDone OverlayOK"
for v in serial serial_big pipe_narrow pipe_rs pipe_rs_big leader_wait leader_rebuild2 reject_stored expire_hwm identity_id retire_g6_id retire_g7_refuse policy_strict_r policy_results_u policy_results_r decisions_admitted; do ./probe.sh $v $P; done > probes.txt 2>&1

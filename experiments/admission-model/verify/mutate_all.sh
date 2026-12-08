#!/usr/bin/env bash
# Runs every planted mutation against the variants where it is relevant; writes mutations.txt.
cd "$(dirname "$0")"
{
./mutate.sh M1_no_quota_check serial serial_big pipe_rs pipe_rs_big leader_rebuild2 reject_stored decisions_admitted
./mutate.sh M2_delete_refs_applied serial pipe_rs pipe_rs_big retire_g7_refuse retire_g6_id
./mutate.sh M3_forget_applied_result serial pipe_rs reject_stored expire_hwm
./mutate.sh M4_ref_to_retiring pipe_rs identity_id retire_g6_id retire_g7_refuse
./mutate.sh M5_skip_appr_recheck identity_id retire_g6_id policy_results_r decisions_admitted
./mutate.sh M6_decision_skips_admission decisions_admitted
./mutate.sh M7_dedupe_head_only serial pipe_rs pipe_rs_big
./mutate.sh M8_approvers_vs_applied policy_results_r policy_results_u
./mutate.sh M9_rows_differ_from_diff pipe_rs identity_id retire_g6_id
./mutate.sh M10_hwm_not_recorded expire_hwm
./mutate.sh M11_reject_reply_early pipe_rs reject_stored
./mutate.sh M12_retiring_frees_quota_at_admission pipe_rs reject_stored
./mutate.sh M13_holds_ignores_retiring pipe_rs reject_stored retire_g7_refuse
./mutate.sh M14_rebuild_skips_kept pipe_rs pipe_rs_big leader_rebuild2
} > mutations.txt 2>&1

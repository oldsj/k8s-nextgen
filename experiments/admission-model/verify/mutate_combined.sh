#!/usr/bin/env bash
# The key mutations against the combined variant; writes mutations_combined.txt.
cd "$(dirname "$0")"
for m in M1_no_quota_check M2_delete_refs_applied M3_forget_applied_result M4_ref_to_retiring M5_skip_appr_recheck M6_decision_skips_admission M7_dedupe_head_only M8_approvers_vs_applied M9_rows_differ_from_diff M14_rebuild_skips_kept; do
  ./mutate.sh $m combined
done > mutations_combined.txt 2>&1

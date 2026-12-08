#!/usr/bin/env bash
# Usage: ./mutate.sh MUTATION VARIANT...   plants one bug in a fresh copy of Admission.tla (mut/MUTATION/)
# and checks each named variant's cfg (cfg/VARIANT.cfg, the standard invariants) against it.
# Prints MUTATION VARIANT CAUGHT(<invariant>)|SURVIVED|ERR distinct. Short runs: 1 worker, boxed at 5 min.
cd "$(dirname "$0")"
m=$1; shift
d=mut/$m; rm -rf "$d"; mkdir -p "$d"; cp Admission.tla MC.tla "$d/"
case $m in
 M1_no_quota_check)      e='s/ELSE IF Used\(S\) \+ b\.uses > Quota THEN Fail\("quota"\)/ELSE IF FALSE THEN Fail("quota")/';;
 M2_delete_refs_applied) e='s/ELSE IF Referrers\(S, i\) # \{\} THEN Fail\("referenced"\)\n  ELSE Ok\(\{\[id \|-> i, rec \|-> \[S\.obj\[i\] EXCEPT !\.phase = "retiring"\]/ELSE IF Referrers([obj |-> db.obj, pol |-> db.pol], i) # {} THEN Fail("referenced")\n  ELSE Ok({[id |-> i, rec |-> [S.obj[i] EXCEPT !.phase = "retiring"]/';;
 M3_forget_applied_result) e='s/IF isReq \/\\ STORERESULT/IF isReq \/\\ e.kind = "reject"/';;
 M4_ref_to_retiring)     e='s/CanTarget\(S, i\) == S\.obj\[i\]\.phase = "live"/CanTarget(S, i) == S.obj[i].phase \\in {"live", "retiring"}/';;
 M5_skip_appr_recheck)   e='s/aok == ~m\.appr \\\/ ApprCheck\(S, r, e\)/aok == TRUE/';;
 M6_decision_skips_admission) e='s/S == AdmitState\(b\.name = "-" \/\\ b\.op = "create"\)\n         e == Eval\(S, b\)/S == AdmitState(b.name = "-" \/\\ b.op = "create")\n         e == IF b.name = "-" \/\\ nextId <= MaxIds THEN [ok |-> TRUE, rows |-> {[id |-> nextId, rec |-> Obj("-", b.uses)]}, dver |-> 0, dneed |-> 0, idd |-> NoDiff, why |-> "none", newid |-> TRUE] ELSE Eval(S, b)/';;
 M7_dedupe_head_only)    e='s/InPending\(r\) == \\E j \\in 1\.\.Len\(pending\) : pending\[j\]\.rid = r/InPending(r) == pending # <<>> \/\\ Head(pending).rid = r/';;
 M8_approvers_vs_applied) e='s/\[\] POLICYCHECK = "results" -> a\.approvers >= S\.pol\.need/[] POLICYCHECK = "results" -> a.approvers >= db.pol.need/';;
 M9_rows_differ_from_diff) e='s/rec == \[name \|-> b\.name, uses \|-> b\.uses, refName \|-> b\.ref, refId \|-> tid,/rec == [name |-> b.name, uses |-> b.uses, refName |-> b.ref, refId |-> IF rsv THEN nextId ELSE 0,/';;
 M10_hwm_not_recorded)   e='s/hwm\x27 = IF EXPIRE = "hwm" THEN \[hwm EXCEPT !\[r\[1\]\] = IF r\[2\] > \@ THEN r\[2\] ELSE \@\] ELSE hwm/hwm\x27 = hwm/';;
 M11_reject_reply_early) e='s/THEN \/\\ pending\x27 = Append\(pending, MkEntry\("reject", r, Fail\("x"\), m\.appr, res\)\)\n                    \/\\ msgs\x27 = msgs\n/THEN \/\\ pending\x27 = Append(pending, MkEntry("reject", r, Fail("x"), m.appr, res))\n                    \/\\ msgs\x27 = msgs \\cup {Reply(r, res)}\n/';;
 M12_retiring_frees_quota_at_admission) e='s/ELSE IF Used\(S\) \+ b\.uses > Quota/ELSE IF SumTo([i \\in Ids |-> IF S.obj[i].phase = "live" THEN S.obj[i].uses ELSE 0], MaxIds) + b.uses > Quota/';;
 M13_holds_ignores_retiring) e='s/Holds\(S, i\) == S\.obj\[i\]\.phase \\in \{"live", "retiring"\}/Holds(S, i) == S.obj[i].phase = "live"/';;
 M14_rebuild_skips_kept)  e='s/NEWLEADER = "rebuild"   -> ApplyAll\(Proj\(db\), kept\)/NEWLEADER = "rebuild"   -> ApplyAll(Proj(db), SubSeq(kept, 1, Len(kept) - 1))/';;
 *) echo "unknown mutation $m"; exit 2;;
esac
perl -0pi -e "$e" "$d/Admission.tla"
if cmp -s Admission.tla "$d/Admission.tla"; then echo "$m: substitution did not apply"; exit 3; fi
for v in "$@"; do
  cp "cfg/$v.cfg" "$d/$v.cfg"
  ( cd "$d" && timeout 300 java -XX:+UseParallelGC -Xmx2g -cp ../../../../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 1 -deadlock \
    -config "$v.cfg" -metadir "states_$v" MC.tla > "$v.log" 2>&1 )
  rc=$?
  ds=$(grep -oE '[0-9]+ distinct states found' "$d/$v.log" | tail -1 | cut -d' ' -f1)
  case $rc in 12) r="CAUGHT($(grep -oE 'Invariant [A-Za-z]+ is violated' "$d/$v.log" | head -1 | cut -d' ' -f2))";; 0) r=SURVIVED;; *) r="ERR($rc)";; esac
  echo "$m $v $r ds=$ds"
done

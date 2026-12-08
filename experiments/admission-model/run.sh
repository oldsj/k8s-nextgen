#!/usr/bin/env bash
# Reruns every variant (or the ones named: ./run.sh pipe applied_quota) and prints one line each.
# Each run: NAME | settings (K=V for numbers, strings, booleans; K<-Def for MC.tla definitions) | extra invariants
cd "$(dirname "$0")"
mkdir -p cfg out
INV="TypeOK QuotaOK NoDangling NameUnique ApplyIsApproved AtMostOnce OneResult"
DEFAULTS='Clients<-C2 Nodes<-N2 MaxIds=4 Quota=1 Script<-ScriptBasic EnvScript<-NoEnv InitObjs<-InitT
MaxPending=2 MaxLC=1 MaxExpire=0 SERIAL=FALSE AGAINST="overlay" NEWLEADER="rebuild" DEDUPE="overlay"
EARLYREPLY=FALSE REJECTSTORED=TRUE EXPIRE="none" DIFF="identity" POLICYCHECK="results"
DECISIONS="admitted" RETIRINGREF="refuse" RETIRINGNAME="refuse" RESINDIFF=FALSE STORERESULT=TRUE'
RUNS=(
"serial|SERIAL=TRUE|"
"pipe|REJECTSTORED=FALSE|"
"pipe_narrow|REJECTSTORED=FALSE|OneAppliedResult" 
"pipe_rs||"
"serial_big|SERIAL=TRUE MaxLC=2 MaxPending=3 MaxIds=5|"
"pipe_rs_big|MaxLC=2 MaxPending=3 MaxIds=5|"
"pipe_bug|STORERESULT=FALSE|"
"applied_quota|AGAINST=\"applied\" Script<-ScriptQuota InitObjs<-InitEmpty|"
"applied_ref|AGAINST=\"applied\" Script<-ScriptRef|"
"applied_name|AGAINST=\"applied\" Script<-ScriptName InitObjs<-InitEmpty|"
"leader_committed|NEWLEADER=\"committed\" Script<-ScriptQuota InitObjs<-InitEmpty|"
"leader_stale|NEWLEADER=\"stale\" MaxLC=2 Script<-ScriptQuota InitObjs<-InitEmpty|"
"leader_wait|NEWLEADER=\"wait\" MaxLC=2 Script<-ScriptQuota InitObjs<-InitEmpty|"
"leader_rebuild2|MaxLC=2 Script<-ScriptQuota InitObjs<-InitEmpty|"
"dedupe|DEDUPE=\"committed\" Clients<-C1 Script<-ScriptUpd|"
"earlyreply|EARLYREPLY=TRUE Script<-ScriptQuota InitObjs<-InitEmpty|"
"reject|REJECTSTORED=FALSE Clients<-C1 Script<-ScriptRej EnvScript<-EnvFree InitObjs<-InitTFull|"
"reject_stored|Clients<-C1 Script<-ScriptRej EnvScript<-EnvFree InitObjs<-InitTFull|"
"expire_forget|EXPIRE=\"forget\" MaxExpire=1 Clients<-C1 Script<-ScriptUpd|"
"expire_hwm|EXPIRE=\"hwm\" MaxExpire=1 Clients<-C1 Script<-ScriptUpd|"
"identity_name|DIFF=\"name\" Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRecreate|"
"identity_name_rsv|DIFF=\"name\" RESINDIFF=TRUE Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRecreate|"
"identity_id|Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRecreate|"
"retire_g6_name|DIFF=\"name\" Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRetire|"
"retire_g6_id|Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRetire|"
"retire_g7_allowref|RETIRINGREF=\"allow\" Script<-ScriptG7 EnvScript<-EnvRetire|"
"retire_g7_allowname|RETIRINGNAME=\"allow\" Script<-ScriptG7 EnvScript<-EnvRetire|"
"retire_g7_refuse|Script<-ScriptG7 EnvScript<-EnvRetire|"
"policy_strict_u|POLICYCHECK=\"strict\" Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvPolU InitObjs<-InitEmpty|NoUnrelatedInvalidation"
"policy_strict_r|POLICYCHECK=\"strict\" Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvPolR InitObjs<-InitEmpty|"
"policy_results_u|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvPolU InitObjs<-InitEmpty|NoUnrelatedInvalidation"
"policy_results_r|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvPolR InitObjs<-InitEmpty|"
"policy_nocount_r|POLICYCHECK=\"nocount\" Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvPolR InitObjs<-InitEmpty|"
"decisions_bypass|DECISIONS=\"bypass\" Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvDecide InitObjs<-InitEmpty|"
"decisions_admitted|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvDecide InitObjs<-InitEmpty|"
"combined|Quota=2 MaxLC=2 MaxPending=3 MaxIds=5 EXPIRE=\"hwm\" MaxExpire=1 Script<-ScriptAll EnvScript<-EnvAll|"
"combined_bug|NEWLEADER=\"committed\" Quota=2 MaxLC=2 MaxPending=3 MaxIds=5 EXPIRE=\"hwm\" MaxExpire=1 Script<-ScriptAll EnvScript<-EnvAll|"
"decisions_admitted_probe|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvDecide InitObjs<-InitEmpty|NoDecisionInvalidation"
)
mkcfg() { # name settings extra
  declare -A kv; local order=()
  for tok in $DEFAULTS $2; do k=${tok%%[=<]*}; [[ -z ${kv[$k]+x} ]] && order+=("$k"); kv[$k]=${tok#$k}; done
  { echo "SPECIFICATION Spec"; echo "CONSTANTS"
    for k in "${order[@]}"; do v=${kv[$k]}; if [[ $v == "<-"* ]]; then echo "  $k <- ${v#<-}"; else echo "  $k = ${v#=}"; fi; done
    local inv=$INV; [[ $3 == *OneAppliedResult* ]] && inv=${inv/ OneResult/}
    echo "INVARIANTS $inv $3"; } > "cfg/$1.cfg"
}
for line in "${RUNS[@]}"; do
  IFS='|' read -r name set extra <<< "$line"
  if [ $# -gt 0 ] && [[ " $* " != *" $name "* ]]; then continue; fi
  mkcfg "$name" "$set" "$extra"
  ./tlc.sh "$name" MC | tr '\n' ' '; echo
done

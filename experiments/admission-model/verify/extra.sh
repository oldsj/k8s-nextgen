#!/usr/bin/env bash
# Verifier extras (MCX.tla). Reruns every variant (or the ones named: ./run.sh pipe applied_quota) and prints one line each.
# Each run: NAME | settings (K=V for numbers, strings, booleans; K<-Def for MC.tla definitions) | extra invariants
cd "$(dirname "$0")"
mkdir -p cfg out
INV="TypeOK QuotaOK NoDangling NameUnique ApplyIsApproved AtMostOnce OneResult"
DEFAULTS='Clients<-C2 Nodes<-N2 MaxIds=4 Quota=1 Script<-ScriptBasic EnvScript<-NoEnv InitObjs<-InitT
MaxPending=2 MaxLC=1 MaxExpire=0 SERIAL=FALSE AGAINST="overlay" NEWLEADER="rebuild" DEDUPE="overlay"
EARLYREPLY=FALSE REJECTSTORED=TRUE EXPIRE="none" DIFF="identity" POLICYCHECK="results"
DECISIONS="admitted" RETIRINGREF="refuse" RETIRINGNAME="refuse" RESINDIFF=FALSE STORERESULT=TRUE'
RUNS=(
"serial_aswritten|SERIAL=TRUE REJECTSTORED=FALSE DEDUPE=\"committed\"|"
"serial_aswritten_quota|SERIAL=TRUE REJECTSTORED=FALSE DEDUPE=\"committed\" Script<-ScriptQuota InitObjs<-InitEmpty|"
"serial_aswritten_reject|SERIAL=TRUE REJECTSTORED=FALSE DEDUPE=\"committed\" Clients<-C1 Script<-ScriptRej EnvScript<-EnvFree InitObjs<-InitTFull|"
"serial_aswritten_dedupe|SERIAL=TRUE REJECTSTORED=FALSE DEDUPE=\"committed\" Clients<-C1 Script<-ScriptUpd|"
"serial_quota|SERIAL=TRUE Script<-ScriptQuota InitObjs<-InitEmpty|"
"pipe_quota|Script<-ScriptQuota InitObjs<-InitEmpty|"
"serial_leader_committed|SERIAL=TRUE NEWLEADER=\"committed\" Script<-ScriptQuota InitObjs<-InitEmpty|"
"decisions_charged|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvDecide0 InitObjs<-InitEmpty|NoDecisionInvalidation"
"decisions_declared_rival|Clients<-C1 Script<-ScriptApprQ EnvScript<-EnvDeclared InitObjs<-InitEmpty|"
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
  ./tlc.sh "$name" MCX | tr '\n' ' '; echo
done

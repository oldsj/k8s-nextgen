#!/usr/bin/env bash
# Verifier extras (MCX.tla). Reruns every variant (or the ones named: ./run.sh pipe applied_quota) and prints one line each.
# Each run: NAME | settings (K=V for numbers, strings, booleans; K<-Def for MC.tla definitions) | extra invariants
cd "$(dirname "$0")"
mkdir -p cfg out
INV="TypeOK QuotaOK NoDangling NameUnique ApplyIsApproved AtMostOnce OneResult"
[ "$1" = g7_allowname_liveunique ] && INV="TypeOK QuotaOK NoDangling ApplyIsApproved AtMostOnce OneResult"
DEFAULTS='Clients<-C2 Nodes<-N2 MaxIds=4 Quota=1 Script<-ScriptBasic EnvScript<-NoEnv InitObjs<-InitT
MaxPending=2 MaxLC=1 MaxExpire=0 SERIAL=FALSE AGAINST="overlay" NEWLEADER="rebuild" DEDUPE="overlay"
EARLYREPLY=FALSE REJECTSTORED=TRUE EXPIRE="none" DIFF="identity" POLICYCHECK="results"
DECISIONS="admitted" RETIRINGREF="refuse" RETIRINGNAME="refuse" RESINDIFF=FALSE STORERESULT=TRUE'
RUNS=(
"retire_g6_name_rsv|DIFF=\"name\" RESINDIFF=TRUE Clients<-C1 Script<-ScriptApprRef EnvScript<-EnvRetire|"
"g7_allowname_liveunique|RETIRINGNAME=\"allow\" Script<-ScriptG7 EnvScript<-EnvRetire|NameUniqueLive"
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

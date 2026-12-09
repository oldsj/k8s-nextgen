#!/bin/bash
# Typed references, slice 2: history and as-of reads of a workload's secrets and volumes
# (plans/typed-references.md, "What an independent verifier should attack", item 3). Each case
# prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice2-history.sh
#
# pg's mount and secret are repointed (db -> db2 -> db, sa -> sb -> sa), then pg and db are
# deleted and made again under the same names. At each index, get --at by name and by
# identity shows the references and targets get showed then; list --at shows the objects
# live then; the reference history agrees with store_refs.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
start "$W/h" || exit 2
tenant demo >/dev/null
secretset sa demo aaa
secretset sb demo bbb
cs demo "$(P volume db "$V")" "$(P volume db2 "$V")"
DB=$(idof volume db demo)
DB2=$(idof volume db2 demo)
SA=$(idof secret sa demo)
SB=$(idof secret sb demo)
pgput() { cs demo "$(P workload pg "$(wl "[$(m "$1" /data)]" "[$(s "$2" /run/secrets/x)]")")" "${@:3}"; }
pgput db sa
I1=$IDX
PG=$(idof workload pg demo)
pgput db2 sb
I2=$IDX
pgput db sa
I3=$IDX
cs demo "$(Dl volume db2)"
I4=$IDX
cs demo "$(Dl workload pg)" "$(Dl volume db)"
I5=$IDX
cs demo "$(P volume db "$V")"
NDB=$(idof volume db demo)
pgput db sb
I6=$IDX
NPG=$(idof workload pg demo)
note "indexes: pg db/sa $I1, db2/sb $I2, db/sa $I3, db2 deleted $I4, pg and db deleted $I5, new db and pg db/sb $I6"
[ -n "$I1" ] && [ -n "$I2" ] && [ -n "$I3" ] && [ -n "$I4" ] && [ -n "$I5" ] && [ -n "$I6" ] || { say "a step was refused: $OUT"; exit 2; }

# want AT REFS-LINE...: get workload pg --at AT by name shows each line.
check() {
	local at=$1 who=$2
	shift 2
	local r
	if [ "$who" = name ]; then r=$(refs workload pg --tenant demo --at "$at"); else r=$(refs --id "$who" --at "$at"); fi
	local miss=""
	for l in "$@"; do case $r in *"$l"*) ;; *) miss="$miss [$l]" ;; esac; done
	[ -z "$miss" ] && held "at $at ($who): $(say "$r" | tr '\n' ';')" || bad "at $at ($who): missing$miss; got: $(say "$r" | tr '\n' ';')"
}
check "$I1" name "mounts[0].volume -> db $DB" "secrets[0].secret -> sa $SA"
check "$I2" name "mounts[0].volume -> db2 $DB2" "secrets[0].secret -> sb $SB"
check "$I3" name "mounts[0].volume -> db $DB" "secrets[0].secret -> sa $SA"
check "$I4" "$PG" "mounts[0].volume -> db $DB" "secrets[0].secret -> sa $SA"
check "$I6" name "mounts[0].volume -> db $NDB" "secrets[0].secret -> sb $SB"
check "$I6" "$NPG" "mounts[0].volume -> db $NDB"
# The old pg after its delete: as of I5 and I6 it holds no reference (a retiring object's go).
r=$(refs --id "$PG" --at "$I6")
[ -z "$r" ] && held "the old pg as of $I6 holds no reference" || bad "the old pg as of $I6 still shows: $(say "$r" | tr '\n' ';')"
nx get --id "$PG" --at "$I6"
note "get --id old pg --at $I6: $(say "$OUT" | grep -E 'state|references|unknown' | head -3 | tr '\n' '|')"
# By name as of I5: pg is retiring then; the name lookup skips it.
nx get workload pg --tenant demo --at "$I5"
note "get workload pg --at $I5 (retiring then): exit $CODE $(say "$OUT" | head -2 | tr '\n' '|')"
# list --at at each index: which volumes were live.
for i in "$I3" "$I4" "$I5" "$I6"; do
	nx list volume --tenant demo --at "$i"
	note "list volume --at $i: $(say "$OUT" | grep -vE '^(as of|NAME|name)' | awk '{print $1, $NF}' | tr '\n' ';')"
done
nx list volume --tenant demo --at "$I4"
has "db2" && say "$OUT" | grep -E '^ *db2 ' | grep -q live && bad "list volume --at $I4 shows db2 live after its delete" || held "list volume --at $I4: db2 not live"
nx list workload --tenant demo --at "$I3"
say "$OUT" | grep -qE "pg" && held "list workload --at $I3 shows pg" || bad "list workload --at $I3: $OUT"
nx diff --from "$I1" --to "$I3" --id "$PG"
note "diff --id pg $I1..$I3: $(say "$OUT" | grep -E 'volume|secret|->' | head -4 | tr '\n' '|')"
stop
d=$(drift)
[ -z "$d" ] && held "reference history agrees with store_refs" || bad "drift: $d"
summary

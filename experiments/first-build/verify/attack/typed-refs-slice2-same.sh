#!/bin/bash
# Typed references, slice 2: same-changeset cases on a workload's secrets and volumes, what a
# decision writes, and what the node is given (plans/typed-references.md, "What an
# independent verifier should attack", items 2, 10 and 11). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen NEXTGEN_R2=/path/to/nextgen-r2 W=/empty/dir bash verify/attack/typed-refs-slice2-same.sh
#
# A. Same changeset, volumes: delete db with pg; delete db and rewrite pg to db2; delete db and
#    rewrite pg still naming it (another field changed, or the mounts reordered); delete db
#    and put db; db named in two mounts; two workloads on one volume.
# B. Same changeset, secrets: two workloads share one secret; one workload names one secret
#    twice; a secret's delete with its workloads.
# C. Delete and make again under one name, in two changesets: pg names the new db; get, the
#    stored reference and the node's assignment all carry the new identity.
# D. Decisions write no reference set (decision 9): with pg placed and run, store_refs holds
#    from a placement and an instance only their belongs-to rows.
# E. Nothing wired changes (decision 8): the fake node's recorded assignment for a workload
#    with two mounts, a file secret, an environment secret and a whole secret, under release
#    2 and under this build, identities and times masked, is the same.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
R3=$NEXTGEN

start "$W/a" || exit 2
tenant demo >/dev/null
secretset sa demo aaa
secretset sb demo bbb
cs demo "$(P volume db "$V")" "$(P volume db2 "$V")" "$(P volume db3 "$V")" \
	"$(P workload pg "$(wl "[$(m db /data)]" "[$(s sa /run/secrets/a)]")")"
committed || { say "setup refused: $OUT"; exit 2; }
DB=$(idof volume db demo)
DB2=$(idof volume db2 demo)
PG=$(idof workload pg demo)
L=$(last)

say "== A: volumes"
csplan demo "$(Dl volume db)" "$(P workload pg "$(wl "[$(m db /data)]" "[$(s sa /run/secrets/a2)]")")"
has 'error[R0304] pg.mounts[0].volume' && ok 0 "A1 delete db, rewrite pg's secrets only (still mounting db): refused R0304 $(has 'error[P0301]' && say 'and P0301')" || bad "A1 delete db with pg still mounting it: $OUT"
csplan demo "$(Dl volume db)" "$(P workload pg "$(wl "[$(m db2 /d2), $(m db /data)]" "[$(s sa /run/secrets/a)]")")"
has 'error[R0304] pg.mounts[1].volume' && ok 0 "A2 delete db, mounts reordered still naming db at [1]: refused R0304" || bad "A2 delete db with pg naming it at mounts[1]: $OUT"
csplan demo "$(Dl volume db)" "$(P volume db "$V")"
has 'error[' && ok 0 "A3 delete db and put db in one changeset: refused ($(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | sort -u | tr '\n' ' '))" || bad "A3 delete and put db: $OUT"
csplan demo "$(P workload w2 "$(wl "[$(m db2 /a), $(m db2 /b)]" "[]")")"
has 'error[' && ok 0 "A4 one workload naming db2 in two mounts: refused ($(say "$OUT" | grep error | head -1))" || bad "A4 db2 in two mounts: $OUT"
csplan demo "$(P workload w3 "$(wl "[$(m db /a)]" "[]")")"
has 'error[R0302]' && ok 0 "A5 a second workload mounting db: refused R0302" || bad "A5 second workload on db: $OUT"
cs demo "$(Dl volume db)" "$(P workload pg "$(wl "[$(m db2 /data)]" "[$(s sa /run/secrets/a)]")")"
committed && ok 0 "A6 delete db and rewrite pg to db2: committed at $IDX" || bad "A6 delete db and rewrite pg to db2: $OUT"
r=$(refs workload pg --tenant demo)
case $r in *"mounts[0].volume -> db2 $DB2"*) held "A7 pg's mounts[0].volume is db2 $DB2" ;; *) bad "A7 pg's references after A6: $r" ;; esac
nx delete volume db2 --tenant demo
has "error[P0301] db2: workload pg $PG depends on it through mounts[0].volume" && held "A8 delete db2 is refused P0301 naming pg" || bad "A8 delete db2: $OUT"

say "== B: secrets"
cs demo "$(P workload w4 "$(wl "[]" "[$(s sa /run/secrets/a), {\"secret\": \"sa\", \"field\": \"value\", \"deliver\": \"environment\", \"variable\": \"SA\"}]")")"
committed && held "B1 w4 names sa twice: committed" || bad "B1 w4 names sa twice: $OUT"
W4=$(idof workload w4 demo)
r=$(refs workload w4 --tenant demo)
n=$(say "$r" | grep -c "secrets\[[01]\].secret -> sa ")
[ "$n" = 2 ] && held "B2 w4 holds two references to sa, at [0] and [1]" || bad "B2 w4's references: $r"
nx delete secret sa --tenant demo
n=$(say "$OUT" | grep -c 'error\[P0301\] sa:')
has "workload pg $PG" && has "workload w4 $W4" && held "B3 delete sa is refused naming pg and w4 ($n P0301 lines)" || bad "B3 delete sa: $OUT"
cs demo "$(Dl secret sa)" "$(Dl workload pg)" "$(Dl workload w4)"
[ -z "$IDX" ] && has 'error[P0403]' && ! has 'error[P0301]' && held "B4 delete sa with both its workloads: refused P0403 only (secret deletes are not built)" || bad "B4: $OUT"
csplan demo "$(P workload w5 "$(wl "[]" "[$(s sb /run/secrets/b), {\"secret\": \"sb\", \"field\": \"value\", \"version\": 1, \"path\": \"/run/secrets/b2\"}]")")"
has 'error[' && held "B5 sb named twice with and without a version: refused ($(say "$OUT" | grep -o 'error\[[A-Z0-9]*\][^:]*' | head -1))" || note "B5 sb named twice, version on one only: $(say "$OUT" | grep -E 'error|sb' | head -3 | tr '\n' '|')"

say "== C: delete and make again under one name"
cs demo "$(Dl workload pg)" "$(Dl volume db2)"
committed || bad "C0 delete pg and db2: $OUT"
cs demo "$(P volume db2 "$V")" "$(P workload pg "$(wl "[$(m db2 /data)]" "[$(s sa /run/secrets/a)]")")"
committed || bad "C0 make db2 and pg again: $OUT"
NDB2=$(idof volume db2 demo)
NPG=$(idof workload pg demo)
[ "$NDB2" != "$DB2" ] && [ "$NPG" != "$PG" ] && held "C1 new identities: db2 $NDB2, pg $NPG" || bad "C1 identities did not change"
r=$(refs workload pg --tenant demo)
case $r in *"mounts[0].volume -> db2 $NDB2"*) held "C2 get shows pg -> the new db2" ;; *) bad "C2 pg's references: $r" ;; esac
stop
t=$(q "SELECT lower(hex(target)) FROM store_refs WHERE lower(hex(src)) = lower(replace('$NPG','-','')) AND target IS NOT NULL;" | tr '\n' ' ')
case $t in *"$(say "$NDB2" | tr -d '-')"*) held "C3 store_refs: pg's mount targets the new db2" ;; *) bad "C3 store_refs targets of pg: $t" ;; esac
d=$(drift)
[ -z "$d" ] && held "C4 reference history agrees with store_refs" || bad "C4 drift: $d"
start "$W/a" || exit 2
fake "$W/a.f" ""
waitlog "$W/a.f/log" '^volume demo/db2 attached$' 30 || note "the node did not attach db2: $(tail -3 "$W/a.f/log")"
waitlog "$W/a.f/log" 'pg/0' 10
sleep 2
stopfake
got=$(python3 -I -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(" ".join(v["volume"] for i in d["instances"] if i["assignment"]["workload_name"]=="pg" for v in i["assignment"]["volumes"]))' "$W/a.f/instances.json")
[ "$got" = "$NDB2" ] && held "C5 the node's assignment for pg attaches the new db2 $NDB2" || bad "C5 the node's assignment attaches: $got (new db2 $NDB2)"

say "== D: decisions write no reference set"
stop
rows=$(q "SELECT kr.name, r.field, r.obligation, count(*) FROM store_refs r JOIN store_objects o ON o.id = r.src JOIN store_kind_revs kr ON kr.id = o.kind_rev GROUP BY kr.name, r.field, r.obligation ORDER BY kr.name, r.field;")
note "store_refs by the referrer's kind (kind|field|obligation|rows): $(say "$rows" | tr '\n' ' ')"
pl=$(say "$rows" | grep -E '^(placement|instance)\|')
plf=$(say "$pl" | cut -d'|' -f1,2,3 | sort -u | wc -l | tr -d ' ')
mp=$(q "SELECT count(*) FROM store_refs r JOIN store_objects o ON o.id = r.src JOIN store_kind_revs kr ON kr.id = o.kind_rev WHERE kr.name = 'placement' AND r.obligation = (SELECT obligation FROM store_refs r2 JOIN store_objects o2 ON o2.id = r2.src JOIN store_kind_revs k2 ON k2.id = o2.kind_rev WHERE k2.name = 'workload' LIMIT 1);")
[ -n "$pl" ] && [ "$mp" = 0 ] && held "D1 placements and instances hold only belongs-to rows (no dependency row): $(say "$pl" | tr '\n' ' ')" || bad "D1 placement rows: $pl (dependency rows from placements: $mp)"
# Placement's copy check (seed): the copies take the ref sub-field type.
OUT=$("$NEXTGEN" debug seed --check 2>&1)
case $OUT in ok*) held "D2 debug seed --check: $OUT" ;; *) bad "D2 debug seed --check: $OUT" ;; esac

say "== E: what the node is given, release 2 and this build"
: "${NEXTGEN_R2:?give NEXTGEN_R2}"
EW='[{"volume": "va", "path": "/a"}, {"volume": "vb", "path": "/b"}]'
ES='[{"secret": "sa", "field": "value", "path": "/run/secrets/a"}, {"secret": "sb", "field": "value", "deliver": "environment", "variable": "SB"}, {"secret": "sc", "path": "/run/secrets/c"}]'
wire() { # BIN DIR: the masked assignment of workload e
	NEXTGEN=$1
	start "$2" || exit 2
	tenant demo >/dev/null
	secretset sa demo aaa
	secretset sb demo bbb
	secretset sc demo ccc
	cs demo "$(P volume va "$V")" "$(P volume vb "$V")" "$(P workload e "{$IMG, \"mounts\": $EW, \"secrets\": $ES, \"env\": {\"K\": \"v\"}}")"
	committed || { say "wire setup refused under $1: $OUT"; exit 2; }
	FAKEBIN=$R3 fake "$2.f" ""
	waitlog "$2.f/log" '^volume demo/vb attached$' 30 || note "no attach of vb: $(tail -3 "$2.f/log")"
	waitlog "$2.f/log" 'secret e/0' 10
	sleep 2
	stopfake
	stop
	grep -E '^(volume|secret) ' "$2.f/log" | sort -u >"$2.lines"
	python3 -I -c 'import json,re,sys
d=json.load(open(sys.argv[1]))
a=[i["assignment"] for i in d["instances"] if i["assignment"]["workload_name"]=="e"][0]
s=json.dumps(a,sort_keys=True,indent=1)
ids={}
def m(x):
    ids.setdefault(x.group(0),"ID%d"%len(ids)); return ids[x.group(0)]
s=re.sub(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",m,s)
s=re.sub(r"\"address\": \"[^\"]*\"","\"address\": \"ADDR\"",s)
print(s)' "$2.f/instances.json" >"$2.assign"
}
wire "$NEXTGEN_R2" "$W/e2"
wire "$R3" "$W/e3"
NEXTGEN=$R3
if diff "$W/e2.assign" "$W/e3.assign" >"$W/e.diff" && diff "$W/e2.lines" "$W/e3.lines" >>"$W/e.diff"; then
	held "E1 the node's assignment for e (2 mounts, file, environment and whole secrets) and its log lines are the same under release 2 and this build ($(wc -l <"$W/e3.assign" | tr -d ' ') lines)"
else
	bad "E1 the assignment differs: $(head -20 "$W/e.diff")"
fi
summary

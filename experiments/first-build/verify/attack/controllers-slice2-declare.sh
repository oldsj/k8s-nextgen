#!/bin/bash
# The controller model, slice 2, attack 6: a declaration as an attack surface. Who may write
# a `controller` object, and can a store be left where a seed controller no longer runs?
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-declare.sh
#
# D1. The root admin: a new declaration, a seed declaration with its reads widened, one with
#     its writes changed (which moves the order), and a delete. Each must be refused P0803
#     (or P0801, P0802) and write nothing.
# D2. An admin scoped to root/demo: the same in the root, and a `controller` object in its
#     own tenant.
# D3. The root admin adds a field to the seed kind `controller`, with a default step, as
#     slice 1's migration attack does to `workload`. If the migration is accepted, every
#     declaration is rewritten and has a new revision, while the running controllers hold the
#     old one. Then a workload is changed: does controller:instances still decide, and what
#     does the person see? Then the server is restarted: does it start, and decide?
. "$(dirname "$0")/controllers-slice2-common.sh"
B=$W/d
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P workload web "$(wl "[]" "[]")")"
node "$B.f" ""
waitconv web demo || { say "web never converged"; exit 2; }
LOW=$("$NEXTGEN" token add --file "$TOK" --person low --role admin --tenant root/demo | tail -1)
L0=$(last)
codes() { say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | sort -u | tr '\n' ' '; }
refused() { # refused WHAT WANT-CODES...: HELD if the last apply was refused with one of the codes and wrote nothing
	local what=$1 c got; shift
	got=$(codes)
	case $OUT in *"connection lost"*) say "$what: the server is gone: $OUT"; exit 2 ;; esac
	for c in "$@"; do case $got in *"$c"*) if [ "$(last)" = "$L0" ]; then held "$what: refused $got"; else bad "$what: refused $got and the last index moved"; fi; return ;; esac; done
	if [ "$(last)" = "$L0" ]; then note "$what: refused another way: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-220)"; held "$what: nothing written"; else bad "$what: written at $(last): $(say "$OUT" | head -3 | tr '\n' '|' | cut -c1-220)"; L0=$(last); fi
}
FINE='{"acts_on": ["workload"], "reads": [{"kind": "workload", "field": "image", "path": "self"}]}'
WIDE='{"runs": "runtime", "acts_on": ["workload", "volume", "secret"], "reads": [{"kind": "secret", "field": "*", "path": "self"}], "writes": ["instance", "placement", "volume_node"]}'
ORDER='{"runs": "runtime", "acts_on": ["workload"], "reads": [{"kind": "workload", "field": "image", "path": "self"}], "writes": ["instance"]}'
say "== D1: the root admin"
cs root "$(P controller fine "$FINE")"; refused "D1a a new declaration" P0803
cs root "$(P controller instances "$WIDE")"; refused "D1b the instances declaration with a read of every secret" P0803 P0802 P0801
cs root "$(P controller retirement "$ORDER")"; refused "D1c the retirement declaration made a writer of instance" P0803 P0801 P0802
nx delete controller instances --tenant root; refused "D1d a delete of the instances declaration" P0803
nx delete kind controller --tenant root; refused "D1e a delete of the kind controller" P05 P08
say "== D2: an admin scoped to root/demo"
f=$W/low.json
printf '{"changes": [%s]}\n' "$(P controller fine "$FINE")" >"$f"
asT "$LOW" apply -f "$f" --tenant root; refused "D2a a new declaration in the root" A0 P0803
asT "$LOW" apply -f "$f" --tenant root/demo; note "D2b says: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-260)"; refused "D2b a controller object in its own tenant" P0803 A0
printf '{"changes": [%s]}\n' "$(P workload lowweb "$(wl "[]" "[]")")" >"$W/lowweb.json"
asT "$LOW" plan -f "$W/lowweb.json" --tenant root/demo; note "D2b control: the scoped admin plans a workload in its own tenant: exit $CODE"
printf '{"changes": [%s]}\n' "$(P controller instances "$WIDE")" >"$f"
asT "$LOW" apply -f "$f" --tenant root; refused "D2c the instances declaration widened, in the root" A0 P0803
asT "$LOW" apply -f "$f" --tenant root/demo; refused "D2d an object named instances in its own tenant" P0803 A0
asT "$LOW" delete controller instances --tenant root; refused "D2e a delete of the instances declaration" A0 P0803
asT "$LOW" get controller instances --tenant root --field reads; note "D2f the scoped admin reads the instances declaration: exit $CODE: $(say "$OUT" | cut -c1-100)"
asT "$LOW" controllers --order; note "D2g the scoped admin runs controllers --order: exit $CODE: $(say "$OUT" | head -1 | cut -c1-100)"
asT "$LOW" audit; note "D2h the scoped admin runs audit: exit $CODE: $(say "$OUT" | head -1 | cut -c1-140)"
asT "$LOW" waits; note "D2i the scoped admin runs waits: exit $CODE: $(say "$OUT" | head -1 | cut -c1-140)"
say "== D3: the root admin migrates the seed kind controller"
nx get controller instances --tenant root --field rev; R0=$OUT
for fld in class converges copies diagnoses; do nx get kind controller --tenant root --field $fld; eval "K_$fld=\$OUT"; done
nx get kind controller --tenant root --field fields
FS=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"}); print(json.dumps(f))')
printf '{"changes": [{"op": "put", "kind": "kind", "name": "controller", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "zz", "value": "x"}]}}]}\n' \
	"$K_class" "$K_converges" "$K_copies" "$K_diagnoses" "$FS" >"$W/mig.json"
nx apply -f "$W/mig.json" --tenant root
note "D3 the migration: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -3 | tr '\n' '|' | cut -c1-300)"
if [ "$CODE" != 0 ]; then
	held "D3 a person's migration of the kind controller is refused: $(codes)"
else
	nx get controller instances --tenant root --field rev; R1=$OUT
	note "D3 the instances declaration's revision: $R0 before, $R1 after"
	G0=$(nx view workload web --tenant demo --field instance.generation; say "$OUT")
	cs demo "$(P workload web "{$IMG, \"env\": {\"A\": \"1\"}}")"
	CSW=$(changeset)
	sleep 6
	G1=$(nx view workload web --tenant demo --field instance.generation; say "$OUT")
	n=$(grep -c 'D0109' "$B.err" "$B.out" 2>/dev/null | awk -F: '{s+=$2} END {print s}')
	note "D3 web's env changed: generation $G0 -> $G1 after 6 s; its outcome reads \"$(outcome "$CSW" | cut -c1-80)\"; D0109 lines in the server's log: $n; controller_retries $(fig controller_retries)"
	note "D3 the server's log: $(grep -h 'D0109' "$B.err" "$B.out" 2>/dev/null | head -1 | cut -c1-300)"
	audit; note "D3 the audit scan: exit $CODE: $(say "$OUT" | tr '\n' '|' | cut -c1-300)"
	nx explain workload web --tenant demo; note "D3 explain workload web: $(say "$OUT" | tail -4 | tr '\n' '|' | cut -c1-300)"
	if [ "$G1" != "$G0" ]; then held "D3 after the migration controller:instances still decides (generation $G0 -> $G1)"; else bad "D3 a person's migration of the seed kind controller is accepted and stops every decision of the runtime's controllers: web's change is not acted on (generation stays $G0), each decision is refused D0109 and retried"; fi
	stopfake; kill9
	up "$B"; rc=$?
	if [ $rc != 0 ]; then bad "D3r after the migration the server does not start: $(tail -2 "$B.err" | tr '\n' '|' | cut -c1-300)"; else
		node "$B.f" ""
		if waitview 20 $((G0 + 1)) view workload web --tenant demo --field instance.generation; then held "D3r after a restart controller:instances decides again (generation $((G0 + 1)))"; else bad "D3r after a restart web is still at generation $(say "$OUT")"; fi
	fi
fi
stopfake; stop
summary

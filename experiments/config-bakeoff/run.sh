#!/bin/sh
# Re-runs the whole experiment and rewrites results/.
#   ./run.sh            everything
#   ./run.sh quick      skip the 1,000 and 10,000 workload timings
# Needs Go on PATH (go 1.26 was used) and the macOS /usr/bin/time.
set -u
mode=${1:-}
cd "$(dirname "$0")"

go build -o bakeoff . || exit 1
rm -rf results
mkdir -p results/output results/mistakes results/hostile results/timing

ext() { case "$1" in cue) echo cue ;; starlark) echo star ;; hcl) echo hcl ;; esac; }

# measure <outfile> <command...>: run under /usr/bin/time -l, keep the
# command's own output (lines cut at 300 characters) and append wall time and
# peak memory.
measure() {
	out=$1; shift
	/usr/bin/time -l "$@" > "$out.raw" 2>&1
	rc=$?
	{
		grep -vE '^ +[0-9.]+ +(real|maximum|average|page|swaps|block|messages|signals|voluntary|involuntary|instructions|cycles|peak)' "$out.raw" | cut -c1-300
		echo "[exit $rc; wall $(awk '/ real /{print $1}' "$out.raw")s; peak memory $(awk '/maximum resident set size/{printf "%.0f MiB", $1/1048576}' "$out.raw")]"
	} > "$out"
	rm -f "$out.raw"
}

echo "== 1. base and production output, compared across languages"
for lang in cue starlark hcl; do
	e=$(ext $lang)
	./bakeoff eval $lang configs/$lang/base.$e > results/output/base-$lang.json || echo "FAILED: base $lang"
	./bakeoff eval $lang configs/$lang/base.$e configs/$lang/prod.$e > results/output/prod-$lang.json || echo "FAILED: prod $lang"
done
for variant in base prod; do
	if cmp -s results/output/$variant-cue.json results/output/$variant-starlark.json &&
		cmp -s results/output/$variant-cue.json results/output/$variant-hcl.json; then
		echo "$variant: the three outputs are identical ($(shasum -a 256 results/output/$variant-cue.json | cut -c1-16))"
	else
		echo "$variant: OUTPUTS DIFFER"
	fi
done | tee results/output/comparison.txt

echo "== 2. the five mistakes"
for lang in cue starlark hcl; do
	e=$(ext $lang)
	for f in mistakes/$lang/*.$e; do
		n=$(basename "$f" .$e)
		case "$n" in
		5a*) set -- configs/$lang/base.$e "$f" ;; # a second file layered on the base
		*) set -- "$f" ;;
		esac
		{
			echo "\$ bakeoff eval $lang $*"
			./bakeoff eval $lang "$@" 2>&1
			echo "[exit $?]"
		} > results/mistakes/$lang-$n.txt
	done
done
# CUE mistake 4 again with the first way the reference check was written.
{
	echo "\$ bakeoff -cue-refs=or eval cue mistakes/cue/4-missing-reference.cue"
	./bakeoff -cue-refs=or eval cue mistakes/cue/4-missing-reference.cue 2>&1
	echo "[exit $?]"
} > results/mistakes/cue-4-missing-reference-or.txt
# And with the second way (a lookup in a hidden field), which lets it through.
{
	echo "\$ bakeoff -cue-refs=hidden eval cue mistakes/cue/4-missing-reference.cue | grep -B3 -A1 paymnts"
	./bakeoff -cue-refs=hidden eval cue mistakes/cue/4-missing-reference.cue 2>&1 | grep -B3 -A1 paymnts
	./bakeoff -cue-refs=hidden -quiet eval cue mistakes/cue/4-missing-reference.cue > /dev/null 2>&1
	echo "[exit $?]"
} > results/mistakes/cue-4-missing-reference-hidden.txt
grep -L '^\[exit 1\]' results/mistakes/*.txt | grep -v hidden | sed 's/^/NOT REJECTED: /'

echo "== 3. termination and sealing"
T="-timeout 20s -quiet"
for lang in cue starlark hcl; do
	e=$(ext $lang)
	for f in hostile/$lang/*.$e; do
		n=$(basename "$f" .$e)
		measure results/hostile/$lang-$n.txt ./bakeoff $T eval $lang "$f"
	done
done
# Starlark again with the step limit a real host would set.
measure results/hostile/starlark-t2b-long-for-steps.txt ./bakeoff $T -steps 10000000 eval starlark hostile/starlark/t2b-long-for.star
measure results/hostile/starlark-t3-doubling-steps.txt ./bakeoff $T -steps 10000000 eval starlark hostile/starlark/t3-doubling.star

echo "== 3b. layering edge cases"
mkdir -p results/layering
# CUE: the textbook way of writing the kind's defaults, kept for the record.
{
	echo "\$ bakeoff -cue-defaults=native eval cue configs/cue/base.cue"
	./bakeoff -cue-defaults=native eval cue configs/cue/base.cue 2>&1 | head -20
} > results/layering/cue-native-defaults.txt
# What the production layer does to a base that says api has 2 replicas.
for lang in cue starlark hcl; do
	e=$(ext $lang)
	sed -e 's/replicas: 3$/replicas: 2/' -e 's/replicas = 3,*$/replicas = 2,/' -e 's/^  replicas = 2,$/  replicas = 2/' configs/$lang/base.$e > results/layering/base-api-2.$e
	{
		echo "\$ bakeoff eval $lang base-api-2.$e configs/$lang/prod.$e    # base-api-2 is base with api's replicas set to 2"
		./bakeoff eval $lang results/layering/base-api-2.$e configs/$lang/prod.$e 2>&1 | grep -E 'replicas|rror|conflict|^ +[a-z<]|^    "name"'
	} > results/layering/prod-over-api-2-$lang.txt
	# Two workloads that call each other.
	{
		echo "\$ bakeoff eval $lang extras/mutual.$e"
		./bakeoff eval $lang extras/mutual.$e 2>&1 | grep -E 'rror|undefined|^ +[a-z<]|^    "name"'
		echo "[exit $(./bakeoff -quiet eval $lang extras/mutual.$e > /dev/null 2>&1; echo $?)]"
	} > results/layering/mutual-$lang.txt
done

echo "== 4. timing"
sizes="1000 10000"
[ "$mode" = quick ] && sizes=""
for lang in cue starlark hcl; do
	e=$(ext $lang)
	# base: five runs of the whole process; -time adds the evaluator's own time
	for i in 1 2 3 4 5; do
		measure results/timing/base-$lang-run$i.txt ./bakeoff -time -quiet eval $lang configs/$lang/base.$e
	done
	for n in $sizes; do
		./bakeoff gen $lang $n > results/timing/synthetic-$n.$e
		measure results/timing/synthetic-$n-$lang.txt ./bakeoff -time -timeout 600s -o results/timing/synthetic-$n-$lang.json eval $lang results/timing/synthetic-$n.$e
	done
done
for n in $sizes; do
	if cmp -s results/timing/synthetic-$n-cue.json results/timing/synthetic-$n-starlark.json &&
		cmp -s results/timing/synthetic-$n-cue.json results/timing/synthetic-$n-hcl.json; then
		echo "synthetic $n: the three outputs are identical ($(shasum -a 256 results/timing/synthetic-$n-cue.json | cut -c1-16), $(wc -c < results/timing/synthetic-$n-cue.json | tr -d ' ') bytes of JSON)"
	else
		echo "synthetic $n: OUTPUTS DIFFER"
	fi
done | tee results/timing/comparison.txt
if [ -n "$sizes" ]; then
	# CUE only: what the reference check costs, by the way it is written.
	# "or" at 10,000 is not run: it grows with the square of the size and was
	# estimated at about 3 minutes and 15 GB from the three sizes below.
	for n in 1000 2000 4000; do
		./bakeoff gen cue $n > results/timing/synthetic-$n.cue
		measure results/timing/cue-refs-or-$n.txt ./bakeoff -time -timeout 600s -quiet -cue-refs=or eval cue results/timing/synthetic-$n.cue
	done
	for n in 1000 10000; do
		measure results/timing/cue-refs-unchecked-$n.txt ./bakeoff -time -timeout 600s -quiet -cue-refs=unchecked eval cue results/timing/synthetic-$n.cue
	done
fi
# The generated configs and their JSON are large and reproducible; drop them.
rm -f results/timing/synthetic-*.cue results/timing/synthetic-*.star results/timing/synthetic-*.hcl results/timing/synthetic-*.json
for f in results/timing/*-*.txt; do
	echo "$(basename $f .txt): $(grep -E '^(evaluated in|bakeoff:|\[exit)' $f | tr '\n' ' ')"
done | grep -v '^comparison' > results/timing/summary.txt
cat results/timing/summary.txt

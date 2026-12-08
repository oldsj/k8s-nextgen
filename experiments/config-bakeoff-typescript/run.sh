#!/bin/sh
# Re-runs the TypeScript arm and rewrites results/. Every file under results/
# is the verbatim output of the command on its first line.
#
#   ./run.sh              everything except the slow parts
#   ./run.sh timing       also the 1,000 and 10,000 workload timings
#
# Needs: Go (GO=...), and for the type-checking half a native TypeScript 7
# compiler (TSC=...). See the write-up for the three ways to get one; the
# default is the released 7.0.2 binary from the local npm install.
set -u
cd "$(dirname "$0")"
GO=${GO:-/opt/homebrew/bin/go}
TSC=${TSC:-$PWD/npm-typescript/node_modules/@typescript/typescript-darwin-arm64/lib/tsc}
OTHER=../config-bakeoff/results/output

# The flags tsconfig.json sets, spelled out so one file can be checked at a time.
TSFLAGS="--ignoreConfig --noEmit --strict --target es2022 --lib es2022 --module esnext --moduleResolution bundler --pretty false"

$GO build -o tsconf . || exit 1
rm -rf results
mkdir -p results/output results/mistakes results/hostile results/types results/lint results/generated

# capture <file> <dir> <shown command> <real command...>: run in dir, record output and exit code.
capture() {
	out=$PWD/$1; dir=$2; shown=$3; shift 3
	{
		echo "\$ $shown"
		(cd "$dir" && "$@" 2>&1)
		echo "[exit $?]"
	} > "$out"
}
tsc_one() { # tsc_one <result file> <dir> <file.ts>
	capture "$1" "$2" "tsc \$TSFLAGS kinds.d.ts $3" "$TSC" $TSFLAGS kinds.d.ts "$3"
}

# ---- generated files
for d in configs mistakes hostile types-exploration; do ./tsconf init $d; done
./tsconf -int-ranges init types-exploration-int-ranges
./tsconf types > results/generated/kinds.d.ts
./tsconf prelude > results/generated/prelude.js
./tsconf js configs/plain/prod.ts > results/generated/prod-plain.bundle.js
./tsconf globals > results/generated/globals.txt

# ---- outputs, and the comparison with the other arm
for style in plain free; do
	for v in base prod; do
		./tsconf eval configs/$style/$v.ts > results/output/$v-$style.json
	done
done
{
	for v in base prod; do
		for style in plain free; do
			for lang in cue starlark hcl; do
				if [ ! -f $OTHER/$v-$lang.json ]; then echo "$v ($style): no $lang output to compare with"
				elif cmp -s $OTHER/$v-$lang.json results/output/$v-$style.json; then echo "$v ($style): identical to $lang"
				else echo "$v ($style): DIFFERS from $lang"; fi
			done
		done
	done
} > results/output/comparison.txt
capture results/output/typecheck-configs.txt configs "tsc -p ." "$TSC" -p . --pretty false

# ---- the five mistakes: type checker, then the Go host with no type checker
for f in mistakes/[0-9]*.ts; do
	name=$(basename $f .ts)
	tsc_one results/mistakes/$name.typecheck.txt mistakes $name.ts
	case $name in
	5a-*) capture results/mistakes/$name.runtime.txt . "tsconf -root . eval $f" ./tsconf -root . eval $f ;;
	*)    capture results/mistakes/$name.runtime.txt . "tsconf eval $f" ./tsconf eval $f ;;
	esac
done
capture results/mistakes/1-misspelled-field.runtime-json.txt . "tsconf -json-errors eval mistakes/1-misspelled-field.ts" ./tsconf -json-errors eval mistakes/1-misspelled-field.ts
capture results/mistakes/4b-missing-reference-by-name.runtime-allow-unresolved.txt . "tsconf -allow-unresolved -quiet eval mistakes/4b-missing-reference-by-name.ts" ./tsconf -allow-unresolved -quiet eval mistakes/4b-missing-reference-by-name.ts

# ---- how far the types go
for f in types-exploration/e*.ts; do
	name=$(basename $f .ts)
	tsc_one results/types/$name.typecheck.txt types-exploration $name.ts
	capture results/types/$name.runtime.txt . "tsconf eval $f" ./tsconf eval $f
done
tsc_one results/types/int-ranges-2-replicas-500.typecheck.txt types-exploration-int-ranges 2-replicas-500.ts
tsc_one results/types/int-ranges-r1-arithmetic.typecheck.txt types-exploration-int-ranges r1-arithmetic.ts
tsc_one results/types/int-ranges-prod-layer.typecheck.txt types-exploration-int-ranges plain/prod.ts

# ---- sealing and budget
for f in hostile/[st]*.ts; do
	name=$(basename $f .ts)
	capture results/hostile/$name.runtime.txt . "tsconf eval $f" ./tsconf eval $f
	tsc_one results/hostile/$name.typecheck.txt hostile $name.ts
done

# ---- the restricted-subset sketch
for style in plain free; do
	capture results/lint/$style-prod.txt . "tsconf lint configs/$style/prod.ts" ./tsconf lint configs/$style/prod.ts
done

capture results/lint/blind-spots.txt . "tsconf lint hostile/l1-lint-blind-spots.ts" ./tsconf lint hostile/l1-lint-blind-spots.ts

# ---- type checking inside a Go program: tsc compiled to WebAssembly, run by wazero
# (only if the spike and the module have been built; see the write-up)
if [ -x .bin/spike-tsc-wasm ] && [ -f .bin/tsc.wasm ]; then
	mkdir -p results/typecheck .bin/wazero-cache
	export WAZERO_CACHE=$PWD/.bin/wazero-cache
	capture results/typecheck/wasm-configs.txt . "spike-tsc-wasm tsc.wasm configs --pretty false" .bin/spike-tsc-wasm .bin/tsc.wasm configs --pretty false
	capture results/typecheck/wasm-mistakes.txt . "spike-tsc-wasm tsc.wasm mistakes --pretty false" .bin/spike-tsc-wasm .bin/tsc.wasm mistakes --pretty false
fi

# ---- the other engine: QuickJS in WebAssembly under wazero (only if the spike has been built)
# Each run is guarded by a 40 s alarm because the first version of the spike hung.
if [ -x .bin/spike-quickjs-wasm ]; then
	mkdir -p results/quickjs
	tmp=$(mktemp -d)
	./tsconf prelude > $tmp/prelude.js
	./tsconf gen plain 1000 > $tmp/plain-1000.ts
	./tsconf gen plain 10000 > $tmp/plain-10000.ts
	for src in configs/plain/prod.ts hostile/t1-infinite-loop.ts hostile/t2-recursion.ts hostile/t3-doubling-string.ts hostile/t3b-doubling-array.ts hostile/t3c-one-big-call.ts hostile/t4-many-objects.ts hostile/s3-clock.ts hostile/s4-random.ts $tmp/plain-1000.ts $tmp/plain-10000.ts; do
		name=$(basename $src .ts)
		./tsconf js $src > $tmp/$name.bundle.js
		{
			echo "\$ spike-quickjs-wasm prelude.js $name.bundle.js -quiet"
			perl -e 'alarm 40; exec @ARGV' /usr/bin/time -l .bin/spike-quickjs-wasm $tmp/prelude.js $tmp/$name.bundle.js -quiet 2>&1 |
				grep -E '^\[spike\]|^error|real|maximum resident' | cut -c1-300
		} > results/quickjs/$name.txt
	done
	rm -rf $tmp
fi

# ---- timings (slow)
if [ "${1:-}" = "timing" ]; then
	mkdir -p results/timing
	tmp=$(mktemp -d)
	{
		for n in 1000 10000; do
			./tsconf gen plain $n > $tmp/plain-$n.ts
			./tsconf gen loop $n > $tmp/loop-$n.ts
		done
		run() { # run <label> <file>: three runs; step times from -time, wall and peak memory from /usr/bin/time
			for i in 1 2 3; do
				/usr/bin/time -l ./tsconf -time -quiet -timeout 60s -max-heap 4096 eval $2 2> $tmp/t.txt
				steps=$(grep '^strip' $tmp/t.txt)
				wall=$(awk '/ real /{print $1}' $tmp/t.txt)
				rss=$(awk '/maximum resident set size/{printf "%.0f", $1/1048576}' $tmp/t.txt)
				echo "$1 | run $i | $steps | process wall ${wall}s | peak RSS ${rss} MiB"
			done
		}
		run "base (plain, 2 workloads)" configs/plain/base.ts
		run "prod layer (plain)" configs/plain/prod.ts
		run "1,000 workloads, written out" $tmp/plain-1000.ts
		run "1,000 workloads, a loop" $tmp/loop-1000.ts
		run "10,000 workloads, written out" $tmp/plain-10000.ts
		run "10,000 workloads, a loop" $tmp/loop-10000.ts
		echo
		echo "source size: $(wc -c < $tmp/plain-1000.ts) bytes (1,000 written out), $(wc -c < $tmp/plain-10000.ts) bytes (10,000 written out)"
		./tsconf init $tmp
		for n in 1000 10000; do
			start=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
			(cd $tmp && "$TSC" $TSFLAGS kinds.d.ts plain-$n.ts > /dev/null 2>&1); code=$?
			end=$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
			echo "type check of $n workloads written out (native tsc): $(echo "$end - $start" | bc)s, exit $code"
		done
	} > results/timing/timing.txt 2>&1
	rm -rf $tmp
fi
echo done

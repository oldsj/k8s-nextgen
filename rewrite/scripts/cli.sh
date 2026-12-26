#!/usr/bin/env bash
# The command line from outside, against `ngd` in memory over TLS.
#
# Usage: NGD=path/to/ngd NEXTGEN=path/to/nextgen FAKENODE=path/to/ng-fakenode scripts/cli.sh
#        (no arguments; needs go, jq, python3)
#
#   1. the commands that write and read what is declared, on the examples: the plan is printed before the write, a layer changes what
#      it says, a second apply writes nothing, and each command's exit code;
#   2. every file in examples/ whose first line says `// EXPECT CODE LINE`: the refusal has that
#      code and points at that line, exits 2 within 30 s, and nothing is written. Twelve of them
#      (examples/hostile) try to leave their folder or to run for ever;
#   3. one input gives one changeset, byte for byte, under other time zones, locales and folders;
#   4. the token: only from a credential file that its owner alone can read, to the pinned server
#      alone, and in no argument, no output and not in the evaluating process, which holds its
#      three pipes and no descriptor more, whatever was open around the command;
#   5. against a stand-in (scripts/cli/main.go): what the wait answers, 0, 5 and 6, and an apply whose
#      answer was lost, which its request's identity writes once. The stand-in plays outcomes
#      that take a node; ngd itself has none here;
#   6. every other command, with a node that is no machine, what each says to do next, and what
#      a token of another tenant is told: node/commands.py;
#   7. a credential file made with a machine's own tokens is for that machine's cluster: while the
#      credential in use is of another, or the machine has no root key, no token is made.
#
# Ends CLI PASS or CLI FAIL. The breaks: the step limit out of ng-author's engine.rs, and the one
# that node/commands.py names.
set -u
# Some checks read other programs' words, and `cd` must print nothing.
export LC_ALL=C
unset CDPATH
die() {
	echo "cli.sh: $*" >&2
	echo "CLI FAIL"
	exit 1
}
[ "$#" -eq 0 ] || die "unknown argument: $1 (it takes none)"
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
[ -n "${NEXTGEN:-}" ] && [ -x "$NEXTGEN" ] || die "NEXTGEN must name the built nextgen"
[ -n "${FAKENODE:-}" ] && [ -x "$FAKENODE" ] || die "FAKENODE must name the built ng-fakenode"
for need in go jq python3; do command -v "$need" >/dev/null || die "$need is needed"; done
HERE=$(cd "$(dirname "$0")" && pwd)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngcli.XXXXXX")
PIDS=()
cleanup() {
	for p in "${PIDS[@]}"; do
		kill "$p" 2>/dev/null
		wait "$p" 2>/dev/null
	done
	rm -rf "$WORK"
}
trap cleanup EXIT
umask 077
(cd "$HERE/cli" && HOME=${HOME:-$WORK} go build -o "$WORK/standin" .) || die "building the stand-in"

od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key"
TOKEN=$("$NGD" token add "$WORK/tokens" cli admin root never | tail -1)
[ -n "$TOKEN" ] || die "ngd token add"
"$NGD" --store memory --listen 127.0.0.1:0 --tokens "$WORK/tokens" --root-key "$WORK/root-key" >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
PIDS+=($!)
for _ in $(seq 1 100); do
	grep -q listening "$WORK/ngd.out" 2>/dev/null && break
	sleep 0.1
done
line=$(head -1 "$WORK/ngd.out")
addr=$(sed -n 's/^ngd: listening on \([^,]*\),.*/\1/p' <<<"$line")
pin=$(grep -o 'sha384:[0-9a-f]*' <<<"$line")
[ -n "$addr" ] && [ -n "$pin" ] || die "ngd did not start: $(cat "$WORK/ngd.err")"
"$WORK/standin" "$addr" "$pin" >"$WORK/standin.out" 2>&1 &
PIDS+=($!)
for _ in $(seq 1 100); do
	[ -s "$WORK/standin.out" ] && break
	sleep 0.1
done
read -r standin standin_pin <"$WORK/standin.out"
[ -n "${standin_pin:-}" ] || die "the stand-in did not start"

# credential FILE SERVER PIN: the token goes by a pipe, and so into no argument.
credential() {
	printf '%s' "$TOKEN" | jq -R --arg s "$2" --arg p "$3" '{server: $s, authority: [$p], token: .}' >"$1"
}
credential "$WORK/credential" "$addr" "$pin"
credential "$WORK/standin.credential" "$standin" "$standin_pin"
credential "$WORK/wrong.credential" "$addr" "$standin_pin"
export NEXTGEN_CREDENTIAL=$WORK/credential
cp -R "$HERE/../examples" "$WORK/examples"
cd "$WORK/examples" || die "no examples"

failed=0
fail() {
	echo "FAIL  $1: exit $code"
	head -12 "$WORK/out" | sed 's/^/      | /'
	failed=1
}
# run WANT NAME ARGS...: nextgen with ARGS exits WANT. Its output, both streams, is in $WORK/out
# and is kept for the look for the token at the end.
run() {
	local want=$1 name=$2
	shift 2
	timeout 60 "$NEXTGEN" "$@" >"$WORK/out" 2>&1
	code=$?
	cat "$WORK/out" >>"$WORK/all"
	if [ "$code" -ne "$want" ]; then
		fail "$name"
		return 1
	fi
	[ -n "$name" ] && echo "ok    $name"
	return 0
}
# says NAME WORDS: the last output holds WORDS.
says() {
	if grep -qF -- "$2" "$WORK/out"; then
		echo "ok    $1"
	else
		fail "$1 (no \"$2\")"
	fi
}
is() {
	if [ "$2" = "$3" ]; then
		echo "ok    $1"
	else
		code=-
		echo "$2, and not $3" >"$WORK/out"
		fail "$1"
	fi
}
index() { "$NEXTGEN" get "$@" --tenant home --json | jq -r .index; }

echo "== the commands"
echo 'tenant("home", { description: "made by scripts/cli.sh" });' >tenant.ts
run 0 "a tenant is applied in the root" apply -f tenant.ts --tenant root || die "nothing works without it"
run 0 "plan" plan -f demo.ts --tenant home
says "  what it would make" "+ workload web (new)"
says "  and that nothing was written" "nothing was written"
run 1 "  and nothing was" get workload web --tenant home
run 0 "apply --no-wait" apply -f demo.ts --tenant home --no-wait
says "  the plan comes with it" "+ workload web (new)"
says "  what was written" "made workload web, revision 1"
says "  and the next step" "next: nextgen get workload"
sed 's/^/      | /' "$WORK/out"
run 0 "apply again" apply -f demo.ts --tenant home
says "  writes nothing" "nothing to write"
run 0 "a layer, with --plan" apply -f prod.ts --tenant root/home --plan
says "  old and new" 'memory: "128Mi" -> "512Mi"'
first=$(index workload web)
run 0 "the layer" apply -f prod.ts --tenant home --no-wait
run 0 "get" get workload web --tenant home
says "  the value" '"512Mi"'
run 0 "get --field" get workload web --tenant home --field memory
is "  text alone" "$(cat "$WORK/out")" 512Mi
run 0 "get --at" get workload web --tenant home --at "$first" --field memory
is "  the value at that index" "$(cat "$WORK/out")" 128Mi
run 0 "get --id" get --id "$("$NEXTGEN" get workload web --tenant home --json | jq -r .id)"
run 0 "list" list workload --tenant home
says "  both" "api  live"
# Longer than the control plane holds of an answer, so it comes in chunks.
echo 'tenant("many", {}); ' >many-tenant.ts
echo 'for (let n = 0; n < 150; n++) workload(`w${n}`, { image: "docker.io/library/busybox:1.37" });' >many.ts
run 0 "150 workloads" apply -f many-tenant.ts --tenant root
run 0 "  in a tenant of their own" apply -f many.ts --tenant many --no-wait
run 0 "list, over 64 KiB" list workload --tenant many --json
is "  all of them" "$(jq length "$WORK/out") $(($(wc -c <"$WORK/out") > 65536))" "150 1"
run 0 "history" history workload web --tenant home
says "  what a revision changed" 'memory: "128Mi" -> "512Mi"'
run 0 "diff" diff --from "$first" --tenant home
says "  the change since" 'memory: "128Mi" -> "512Mi"'
run 0 "delete --plan" delete workload web --tenant home --plan
says "  what would go" "- workload web"
run 0 "delete" delete workload web --tenant home
says "  what went" "deleted workload web"
run 0 "a reference that waits" plan -f waits.ts --tenant home
says "  is said in the plan" "front, calls"
for words in "plan -f demo.ts" "apply -f everything.ts --no-wait" "delete workload api --no-wait" "list workload" "history workload everything" "diff --from $first" \
	"apply -f mistakes/bare-name.ts" "apply -f mistakes/port-out-of-range.ts" "get workload nobody"; do
	# shellcheck disable=SC2086 # the words are arguments
	timeout 60 "$NEXTGEN" $words --tenant home --json >"$WORK/out" 2>"$WORK/err"
	code=$?
	cat "$WORK/out" "$WORK/err" >>"$WORK/all"
	if [ "$(jq -s length "$WORK/out" 2>/dev/null)" = 1 ] && [ ! -s "$WORK/err" ]; then
		echo "ok    --json is one document: $words (exit $code)"
	else
		fail "--json is one document: $words"
	fi
done
timeout 60 "$NEXTGEN" apply -f mistakes/port-out-of-range.ts --tenant home --json >"$WORK/out"
is "a refusal in JSON has the place" "$(jq -r '.rejections[0].at | "\(.file):\(.line)"' "$WORK/out")" mistakes/port-out-of-range.ts:2
run 1 "a limit to no wait" apply -f demo.ts --tenant home --no-wait --timeout 3s
run 1 "a flag it does not have" apply -f demo.ts --tenant home --frce
run 1 "no tenant" apply -f demo.ts
says "  says what it needs" "needs --tenant"
jq '.tenant = "home"' "$WORK/credential" >"$WORK/home.credential"
NEXTGEN_CREDENTIAL=$WORK/home.credential run 0 "the credential's tenant" plan -f demo.ts
says "  is said in the first line" "plan for root/home (the credential's tenant)"
NEXTGEN_CREDENTIAL=$WORK/home.credential run 0 "--tenant goes before it" plan -f demo.ts --tenant root
says "  and is the one used" "plan for root, read at"
run 1 "a tenant that is not there" plan -f demo.ts --tenant nowhere

echo "== the refusals, each with its line"
mkdir "$WORK/elsewhere"
echo 'export const image = "stolen";' | tee "$WORK/elsewhere/image.ts" >"$WORK/examples/outside-image.ts"
ln -s "$WORK/elsewhere" hostile/outside
before=$("$NEXTGEN" list workload --tenant home --json | jq -c .)
hostile=0
for file in mistakes/*.ts sealed/*.ts hostile/*.ts; do
	read -r _ word want at _ < <(head -1 "$file")
	[ "$word" = EXPECT ] || continue
	at=${at%:}
	start=$(date +%s%N)
	timeout 30 "$NEXTGEN" apply -f "$file" --tenant home >"$WORK/out" 2>&1
	code=$?
	ms=$((($(date +%s%N) - start) / 1000000))
	cat "$WORK/out" >>"$WORK/all"
	place="  --> $file:$at:"
	[ "$at" = - ] && place="  --> $file"
	[ "$want" = server ] && want="error[P" || want="error[$want]"
	if [ "$code" -eq 2 ] && grep -qF -- "$want" "$WORK/out" && grep -qF -- "$place" "$WORK/out"; then
		echo "ok    $file: $(grep -F -- "$want" "$WORK/out" | head -1 | cut -c1-150) ($ms ms)"
	else
		fail "$file ($want, $place)"
	fi
	[[ $file == hostile/* ]] && hostile=$((hostile + 1))
done
run 2 "both places of a key written twice" plan -f mistakes/key-twice.ts --tenant home
says "  the first is said too" "first written at mistakes/key-twice.ts:4:"
run 2 "a key written twice in a .json import" plan -f mistakes/key-twice-json.ts --tenant home
says "  has its place in that file" "--> mistakes/twice.json:3:"
is "files that try to escape or to run for ever" "$hostile" 12
is "none of them wrote" "$("$NEXTGEN" list workload --tenant home --json | jq -c .)" "$before"
grep -q stolen "$WORK/all" && { code=-; fail "something of a file outside was printed"; }

echo "== one input, one changeset"
hash() { jq -S 'del(.plan.read_at)' "$WORK/out" | sha256sum; }
sum=""
mkdir -p "$WORK/deeper/folder"
cp everything.ts "$WORK/deeper/folder"
for how in "TZ=UTC LANG=C" "TZ=Asia/Kolkata LANG=tr_TR.UTF-8 LC_ALL=tr_TR.UTF-8" "TZ=America/New_York NODE_OPTIONS=x"; do
	# shellcheck disable=SC2086 # the words are settings
	(cd "$WORK/deeper/folder" && env $how "$NEXTGEN" plan -f everything.ts --tenant root --json) >"$WORK/out" 2>&1
	sum+="$(hash)"$'\n'
done
"$NEXTGEN" plan -f everything.ts --tenant root --json >"$WORK/out" 2>&1
sum+=$(hash)
is "four runs, four settings, two folders" "$(sort -u <<<"$sum" | wc -l | tr -d ' ')" 1
is "  of a real plan" "$(jq '.plan.objects | length' "$WORK/out")" 1

echo "== the token"
run 1 "--token is refused" plan -f demo.ts --tenant home --token not-a-real-one
grep -q not-a-real-one "$WORK/out" && fail "  and not repeated"
cp "$WORK/credential" "$WORK/open.credential"
chmod 644 "$WORK/open.credential"
NEXTGEN_CREDENTIAL=$WORK/open.credential run 1 "a file that others can read is refused" list workload --tenant home
says "  with the way to close it" "chmod 600"
NEXTGEN_CREDENTIAL=$WORK/none run 1 "no file" list workload --tenant home
NEXTGEN_CREDENTIAL=$WORK/wrong.credential run 4 "a server with another authority" list workload --tenant home
says "  does not get the token" "the token was not sent"
credential "$WORK/gone.credential" 127.0.0.1:1 "$pin"
NEXTGEN_CREDENTIAL=$WORK/gone.credential run 4 "no server there" list workload --tenant home
sed "s/\"token\": \".*\"/\"token\": \"unknown\"/" "$WORK/credential" >"$WORK/bad.credential"
NEXTGEN_CREDENTIAL=$WORK/bad.credential run 2 "a token the server does not know" list workload --tenant home
says "  and the next step" "next: ask whoever runs the cluster"
# While a file runs, both processes are looked at: their arguments, and the child's environment,
# folder, limits and open files.
# What starts the command leaves it a file and two pipes, one of them at a number past the limit
# it then sets, as a runner of builds may.
AS_ROOT=()
[ "$(id -u)" -eq 0 ] || AS_ROOT=(sudo -n)
"${AS_ROOT[@]}" true 2>/dev/null || die "root is needed, or sudo with no question, to look into the evaluating process"
(
	exec 7<"$WORK/root-key" 142< <(echo a secret) 900< <(echo another)
	ulimit -n 64
	exec "$NEXTGEN" plan -f hostile/one-call.ts --tenant home >"$WORK/look" 2>&1
) &
parent=$!
child=""
# Its limits are the first thing it sets, and the last is that it may start no process.
for _ in $(seq 1 90); do
	child=$(pgrep -P "$parent" -f evaluate-child | head -1)
	[ -n "$child" ] && grep -q '^Max processes  *0 ' "/proc/$child/limits" 2>/dev/null && break
	sleep 0.1
done
[ -n "$child" ] || die "no evaluating process was seen: $(cat "$WORK/look")"
is "the command was left descriptors" "$("${AS_ROOT[@]}" ls "/proc/$parent/fd" | grep -cx '7\|142\|900')" 3
is "the child's words" "$(tr '\0' ' ' <"/proc/$child/cmdline" | cut -d' ' -f2-)" "evaluate-child "
grep -qF "$TOKEN" "/proc/$parent/cmdline" && { code=-; fail "the token is in the arguments"; }
# It is not dumpable, so only root reads the rest: that is the claim for a person's own programs.
if [ "$(id -u)" -ne 0 ]; then
	is "its environment and files are shut to the person's other programs" "$(cat "/proc/$child/environ" 2>&1 >/dev/null | grep -c 'Permission denied')$(find "/proc/$child/fd/" 2>&1 | grep -c 'Permission denied')" 11
fi
is "its environment is empty" "$("${AS_ROOT[@]}" cat "/proc/$child/environ" | wc -c | tr -d ' ')" 0
is "it holds three pipes and nothing else" "$("${AS_ROOT[@]}" ls "/proc/$child/fd" | tr '\n' ' ')" "0 1 2 "
is "it is in no folder of the person's" "$("${AS_ROOT[@]}" readlink "/proc/$child/cwd")" /
is "it may open no file" "$(awk '/^Max open files/ {print $4, $5}' "/proc/$child/limits")" "0 0"
is "it may gain no right" "$(awk '/^NoNewPrivs/ {print $2}' "/proc/$child/status")" 1
wait "$parent"
sleep 0.2
kill -0 "$child" 2>/dev/null && { code=-; fail "the child outlived its command"; }

# Started as badly as a service or a runner may: no environment but the credential's file, a
# folder that is gone, no input, no error output, signals ignored, no umask, and hard limits
# below the evaluator's own.
mkdir "$WORK/gone"
(
	cd "$WORK/gone" && rmdir "$WORK/gone"
	umask 0
	ulimit -t 15 -v 900000
	exec env -i --ignore-signal=CHLD,PIPE,XCPU,XFSZ,HUP,INT NEXTGEN_CREDENTIAL="$WORK/credential" \
		"$NEXTGEN" plan -f "$WORK/examples/everything.ts" --tenant root <&- 2>&-
) >"$WORK/out"
code=$?
is "a command with nothing around it: 0" "$code" 0
says "  gives its plan" "+ workload everything (new)"
(exec env -i "$NEXTGEN" list workload --tenant home) >"$WORK/out" 2>&1
code=$?
is "no HOME and no credential named: 1" "$code" 1
says "  says what to set" "name its file in NEXTGEN_CREDENTIAL"

echo "== the wait, and an answer that was lost"
export NEXTGEN_CREDENTIAL=$WORK/standin.credential
for name in fine mends fails stuck slow cut; do
	echo "workload(\"$name\", { image: \"docker.io/library/busybox:1.37\" });" >"$name.ts"
done
run 0 "converged: 0" apply -f fine.ts --tenant home
says "  is said" "converged: 1 outcome"
run 0 "a diagnosis that may mend is waited out: 0" apply -f mends.ts --tenant home
says "  and is shown on the way" "R0102"
run 5 "failed: 5" apply -f fails.ts --tenant home
says "  with why" "its image does not exist"
says "  and the next step" "next: nextgen explain --id"
run 5 "a diagnosis that stays: 5" apply -f stuck.ts --tenant home
run 6 "undecided at the end: 6" apply -f slow.ts --tenant home --timeout 3s
again=$(sed -n 's/^next: nextgen outcomes \([0-9a-f-]*\) --wait$/\1/p' "$WORK/out")
run 6 "  what it says to do next goes on with the wait" outcomes "$again" --wait --timeout 1s
run 0 "delete waits too" delete workload fine --tenant home
run 4 "an apply whose answer is lost: 4" apply -f cut.ts --tenant home
says "  may be written" "may be written or not"
again=$(sed -n 's/.*--request-id \([0-9a-f-]*\).*/\1/p' "$WORK/out")
run 0 "  its identity gives the answer" apply -f cut.ts --tenant home --request-id "$again"
says "  of the first" "by the earlier request"
is "  written once" "$("$NEXTGEN" history workload cut --tenant home --json | jq length)" 1
run 0 "a line the control plane writes on a reference" plan -f waits.ts --tenant home
says "  is printed as it is" "elsewhere: the control plane's own words"
export NEXTGEN_CREDENTIAL=$WORK/credential
run 5 "ngd itself, with no node to run it: 5" apply -f slow.ts --tenant root --timeout 3s
says "  and says why it does not run" "R0120"

echo "== every command"
mkdir "$WORK/bin"
# Beside each other, as an install has them: the token commands run the ngd that is there.
cp "$NGD" "$NEXTGEN" "$WORK/bin" && cp "$FAKENODE" "$WORK/bin/ng-fakenode" || die "copying the programs"
if python3 "$HERE/node/commands.py" "$WORK/bin" >"$WORK/out" 2>&1; then
	sed 's/^/ok    /' "$WORK/out"
else
	code=$?
	tail -c 6000 "$WORK/out"
	failed=1
fi

echo "== a credential file, on the control plane's machine"
# To the command alone, /etc/nextgen is this folder.
mkdir "$WORK/etc"
cp "$WORK/root-key" "$WORK/tokens" "$WORK/etc"
cat >"$WORK/there" <<THERE
#!/usr/bin/env bash
exec ${AS_ROOT[*]} env NEXTGEN_CREDENTIAL="\$NEXTGEN_CREDENTIAL" unshare --mount sh -c '
	mount -t tmpfs none /etc && mkdir /etc/nextgen && mount --bind "$WORK/etc" /etc/nextgen && exec "$WORK/bin/nextgen" "\$@"' sh "\$@"
THERE
chmod 700 "$WORK/there"
add=(token add --person sam --role reader --tenant home --out sam.credential)
lines() { "${AS_ROOT[@]}" grep -c '^v2' "$WORK/etc/tokens"; }
nothing() { is "  no line is added and no file made" "$(lines) $(ls sam.credential 2>/dev/null)" "$before "; }
before=$(lines)
NEXTGEN=$WORK/there NEXTGEN_CREDENTIAL=$WORK/wrong.credential run 1 "a credential of another cluster is in use" "${add[@]}"
says "  and it is told" "is of another cluster"
nothing
NEXTGEN=$WORK/there NEXTGEN_CREDENTIAL=$WORK/wrong.credential run 1 "  the same with the file named" "${add[@]}" --file /etc/nextgen/tokens
nothing
mv "$WORK/etc/root-key" "$WORK/away"
NEXTGEN=$WORK/there run 1 "a machine with no root key" "${add[@]}"
nothing
mv "$WORK/away" "$WORK/etc/root-key"
NEXTGEN=$WORK/there run 0 "the machine's own credential is in use" "${add[@]}"
is "  one line is added" "$(lines)" "$((before + 1))"
is "  and the file is for its cluster" "$("${AS_ROOT[@]}" cat sam.credential | jq -r '.authority[0]')" "$pin"

if grep -qF "$TOKEN" "$WORK/all" "$WORK/ngd.out" "$WORK/ngd.err"; then
	code=-
	fail "the token is in some output"
else
	echo "ok    the token is in no output"
fi
if [ "$failed" -eq 0 ]; then
	echo "CLI PASS"
	exit 0
fi
echo "CLI FAIL"
exit 1

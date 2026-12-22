#!/usr/bin/env bash
# one-application.d/walk.sh, run by scripts/one-application.sh: group W0 of plans/one-application.md; each PASS line carries its
# slice's letter. A step that needs a machine says so and is skipped, by name, when its variable is
# not set; the steps on this computer always run. It exits 1 when a step fails, else 0.
#
#   scripts/one-application.sh
#
# The machines (scripts/oneapp/env.sh): ONEAPP_N_SSH and ONEAPP_D_SSH, each a command prefix that
# reaches a clean Ubuntu 24.04 test machine as a user with passwordless sudo, such as
# "ssh -F CONFIG HOST", from the environment or experiments/local.env. N has 2 CPUs, 2 GiB, 20 GiB
# and a second empty disk of 8 GiB; D has 2 CPUs, 2 GiB, 20 GiB. NEXTGEN, when set, is the binary
# for this computer; otherwise it is built here.
#
# ======== W0, the walk as it stands today ========
#   W0.self  on this computer: the harness's own files parse; the scorer's rules on a made-up walk;
#            the generated data the same at each run; ./m's hint and task lines; the declaration
#            planned and applied on a local server with no node, the upgrade's plan, where the
#            harness finds the application, and break 1 put and undone through the store
#   W0.0     N (ONEAPP_N_SSH): the documented install, then install --data with the empty disk as
#            hints/2.md gives it, then examples/tasks applied; each part timed; both workloads ready
#            in the one isolation class; a task written through the
#            application's API from the node, both workloads restarted, the task read back; the list
#            of what the declaration says that the compose example does not
#   W0.1     N and D, after W0.0 on the same N: the browser installed on D; the hosts line and the
#            root trusted as hints/3.md gives them; the private page loaded by its name with no
#            certificate warning; a code shown, admitted, and the page going on by itself to the
#            application; what the browser did that curl did not; the browser's install timed
#   W0.1n    N and D, after W0.1: the root's name constraint in that browser: a certificate the
#            root signs (the test hook authority test-sign) for a name outside the cluster's domain
#            is refused for its certificate, and one for a name inside it loads. ONEAPP_BREAK=nc
#            signs the outside listener's certificate for an inside name, and the step fails
#   W0.2     the walk (ONEAPP_WORK, default ${TMPDIR:-/tmp}/nextgen-oneapp/work, made by
#            scripts/oneapp/walk.sh and walked by a fresh agent): a task line for each task and an
#            output for each line
#   W0.3     N and D and the walk: walk.sh --check says done or not done for each task. With
#            ONEAPP_BREAK=1, the slice's break: the server's image put to a digest that does not
#            exist; --check then says tasks 3 to 9 are not done and names the workload; put back,
#            --check gives what it gave before
#   W0.4     the walk: the row for each task and in total (score.py)
#   W0.5     the walk: the three lists
#   W0.6     the walk, after W0.3: every place a secret's value appeared, or none
# W0.0 and W0.1 run on N and D before the walk; the supervisor makes both clean again before
# walk.sh prepares the walk. A later run of W0.2 to W0.6 needs only the machines' names, and the walk
# in ONEAPP_WORK.
# ======== end of W0's header ========
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
OA=$ROOT/scripts/oneapp
# shellcheck source=oneapp/env.sh
. "$OA/env.sh"
oneapp_env "$ROOT"
say() { printf '%s\n' "$*"; }
nfail=0 npass=0 nskip=0
pass() { npass=$((npass + 1)); say "PASS $*"; }
fail() { nfail=$((nfail + 1)); say "FAIL $*"; }
skip() { nskip=$((nskip + 1)); say "SKIP $*"; }
# A folder that could not be made stops the group: with T empty, the cleanup's copy would be of
# the computer's root folder.
T=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-oneapp.XXXXXX") && [ -n "$T" ] && [ -d "$T" ] ||
	{ say "FAIL W0: no temporary folder could be made under ${TMPDIR:-/tmp}: set TMPDIR to a folder that exists"; exit 1; }
SRVPID=""
# ONEAPP_KEEP=DIR keeps the run's own files there (the install's output, the traces, the facts).
cleanup() {
	[ -n "$SRVPID" ] && kill "$SRVPID" 2>/dev/null
	wait 2>/dev/null
	[ -n "$T" ] && [ -d "$T" ] || return 0
	[ -n "${ONEAPP_KEEP:-}" ] && mkdir -p "$ONEAPP_KEEP" && cp -R "$T/." "$ONEAPP_KEEP/" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT

# ================================ W0 ================================
WORK=${ONEAPP_WORK:-${TMPDIR:-/tmp}/nextgen-oneapp/work}
WORK=${WORK%/}
img() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/examples/tasks/images.json" "$1"; }
# shellcheck disable=SC2086 # command prefixes
onN() { $ONEAPP_N_SSH "$@"; }
# shellcheck disable=SC2086
onD() { $ONEAPP_D_SSH "$@"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
rootN() { onN "sudo bash -c \"\$(printf %s $(b64 "$1") | base64 -d)\""; }
qw() { local s="" a; for a in "$@"; do s="$s $(printf '%q' "$a")"; done; printf '%s' "$s"; }
askN() { rootN "NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) exec nextgen$(qw "$@") --dir /var/lib/nextgen/server"; }
now() { perl -MTime::HiRes=time -e 'printf "%.1f\n", time'; }
dt() { [ -n "$1" ] && [ -n "$2" ] && awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }' || printf 'never'; } # dt FROM TO: seconds

# ---- W0.self ----------------------------------------------------------------------------------
say ""
say "== W0.self the harness on this computer"
bad=""
for f in m b walk.sh target.sh env.sh; do bash -n "$OA/$f" 2>/dev/null || bad="$bad $f"; done
for f in b.py fill.py harness.py score.py; do python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$OA/$f" 2>/dev/null || bad="$bad $f"; done
[ -z "$bad" ] && pass "W0.self every file of scripts/oneapp parses (bash -n, and Python's own parser)" || fail "W0.self these do not parse:$bad"
sc=$(python3 -I "$OA/score.py" --selftest)
if printf '%s\n' "$sc" | grep -q '^selftest ok$'; then
	pass "W0.self the scorer's rules hold on a made-up walk ($(printf '%s\n' "$sc" | grep -c '^PASS') checks): commands, files, copied, retries, guesses, looks, hints, concepts, details, manual, minutes"
else
	fail "W0.self the scorer: $(printf '%s\n' "$sc" | grep '^FAIL' | head -3 | tr '\n' ' ')"
fi
d1=$(python3 -I "$OA/fill.py" --dry) d2=$(python3 -I "$OA/fill.py" --dry)
if [ "$d1" = "$d2" ] && printf '%s' "$d1" | grep -q '20 projects, 1000 tasks, 40 attachments of 524288 bytes'; then
	pass "W0.self the generated data is the same at each run: $(printf '%s\n' "$d1" | sed -n 2p)"
else
	fail "W0.self fill.py --dry: $(printf '%s' "$d1" | head -2 | tr '\n' ' ')"
fi
# ./m on this computer: a command, a task line, the hints of one task to their end.
mkdir -p "$T/m" && cp "$OA/m" "$T/m/m" && chmod 755 "$T/m/m"
printf 'ONEAPP_HINTS=%q\n' "$OA/hints" >"$T/m/m.env"
(
	cd "$T/m" || exit 1
	./m --local 'echo hello' >/dev/null
	./m --task 3 >/dev/null
	for _ in 1 2 3 4 5 6; do ./m --hint 3 >/dev/null; done
	./m --local 'false' >/dev/null
	true
)
st=$T/m/steps.tsv
h3=$(grep -c '^## 3\.' "$OA/hints/3.md")
got=$(awk -F'\t' '!/^#/ { print $4 "/" $5 "/" $6 "/" $7 }' "$st" | tr '\n' ' ')
want="local/0/0/echo hello task/0/3/task 3 $(for k in $(seq "$h3"); do printf 'hint/0/3/hint 3.%s ' "$k"; done)$(for _ in $(seq $((6 - h3))); do printf 'hint/0/3/hint 3.none '; done)local/1/3/false "
outs=$(find "$T/m/out" -name '*.txt' | wc -l | tr -d ' ')
if [ "$got" = "$want" ] && [ "$outs" = "$(grep -vc '^#' "$st")" ] && [ "$(head -1 "$st")" = "$(printf '#n\tbegan\tended\twhere\texit\ttask\tcommand')" ]; then
	pass "W0.self ./m writes steps.tsv with the task column: a command, a task line, each of task 3's $h3 hints and then \"no more hints\", an exit code kept; an output for each line"
else
	fail "W0.self ./m's lines: got [$got] want [$want], outputs $outs"
fi
# ./m --task N when the harness cannot make its change: with no harness named, and with a harness
# named whose machines m.env leaves empty. Each prints the stop line and exits non-zero; the
# harness's own log says why. The walk's m.env wins over the environment.
mkdir -p "$T/m2" "$T/m2.harness" "$T/m3" && cp "$OA/m" "$T/m2/m" && cp "$OA/m" "$T/m3/m"
printf 'ONEAPP_N_SSH=\nONEAPP_D_SSH=\nONEAPP_HINTS=%q\nONEAPP_WALK=%q\nONEAPP_HARNESS=%q\n' "$OA/hints" "$OA/walk.sh" "$T/m2.harness" >"$T/m2/m.env"
printf 'ONEAPP_HINTS=%q\n' "$OA/hints" >"$T/m3/m.env"
o2=$(cd "$T/m2" && ONEAPP_N_SSH="false" ONEAPP_D_SSH="false" bash ./m --task 4 2>&1) && r2=0 || r2=$?
o3=$(cd "$T/m3" && bash ./m --task 9 2>&1) && r3=0 || r3=$?
l2=$(cat "$T/m2.harness/before-4.log" 2>/dev/null)
x2=$(awk -F'\t' '!/^#/ { print $5 }' "$T/m2/steps.tsv" 2>/dev/null) x3=$(awk -F'\t' '!/^#/ { print $5 }' "$T/m3/steps.tsv" 2>/dev/null)
if [ "$r2" != 0 ] && [ "$r3" != 0 ] && [ "$x2" = "$r2" ] && [ "$x3" = "$r3" ] &&
	printf '%s' "$o2" | grep -q 'could not prepare task 4, so the walk stops here' && printf '%s' "$o3" | grep -q 'could not prepare task 9, so the walk stops here' &&
	printf '%s' "$l2" | grep -q 'does not name both machines'; then
	pass "W0.self ./m --task N says the walk stops and exits non-zero when the harness cannot make its change (exit $r2 with a harness whose m.env names no machines, though the environment does; exit $r3 with none named); steps.tsv keeps the exit"
else
	fail "W0.self ./m --task N when the harness cannot prepare: exits $r2 and $r3 (steps.tsv: $x2, $x3); outputs [$o2] [$o3]; the harness's log [$l2]"
fi
nohint=""
for k in 1 2 3 4 5 6 7 8 9; do
	f=$OA/hints/$k.md
	[ -f "$f" ] && grep -q "^## $k\.1\$" "$f" && grep -Eq 'scripts/|examples/|docs/' "$f" || nohint="$nohint $k"
done
[ -z "$nohint" ] && pass "W0.self each of hints/1.md to 9.md has its first hint and names what it was written from" || fail "W0.self hint sheets missing or naming no source:$nohint"

# The declaration, on a local server with no node.
BIN=${NEXTGEN:-}
if [ -z "$BIN" ]; then
	BIN=$T/nextgen
	nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen 2>"$T/build.err" || { fail "W0.self go build: $(tail -3 "$T/build.err")"; BIN=""; }
fi
if [ -n "$BIN" ]; then
	S=$T/srv
	mkdir -p "$S"
	"$BIN" token add --file "$S/tok" --person owner --role admin 2>/dev/null | tail -1 >"$S/owner.tok"
	chmod 600 "$S/owner.tok"
	"$BIN" server --dir "$S/d" --tokens "$S/tok" --secret-key "$S/key" --listen 127.0.0.1:0 >"$S/out" 2>"$S/err" &
	SRVPID=$!
	for _ in $(seq 100); do [ -s "$S/d/nextgen.addr" ] && break; sleep 0.1; done
	U="http://$(cat "$S/d/nextgen.addr" 2>/dev/null)"
	nx() { NEXTGEN_TOKEN=$(cat "$S/owner.tok") "$BIN" "$@" --server "$U" 2>&1; }
	cat >"$S/first.json" <<'EOF'
{"changes": [
  {"op": "put", "kind": "domain", "name": "home", "fields": {"domain": "home.internal", "certificates": "cluster"}},
  {"op": "put", "kind": "gateway", "name": "home", "fields": {"node": "node-1", "address": "192.0.2.10", "sign_in_host": "sign-in.home.internal"}},
  {"op": "put", "kind": "tenant", "name": "home", "fields": {"gateway": "home"}}]}
EOF
	o1=$(nx apply -f "$S/first.json" --tenant root --no-wait)
	nx secret generate tasks-db password --tenant root/home >/dev/null
	nx secret generate tasks secret --tenant root/home >/dev/null
	p=$(nx plan -f "$ROOT/examples/tasks/tasks.ts" --tenant root/home)
	news=$(printf '%s\n' "$p" | grep -cE '^\+ (workload tasks|workload tasks-db|volume tasks-db|volume tasks-files|route tasks) \(new\)')
	refused=$(printf '%s\n' "$p" | grep -E '^(error|refused)|R0[0-9]{3}|P0[0-9]{3}' | head -1)
	a=$(nx apply -f "$ROOT/examples/tasks/tasks.ts" --tenant root/home --no-wait)
	pu=$(nx plan -f "$ROOT/examples/tasks/tasks-upgraded.ts" --tenant root/home)
	changed=$(printf '%s\n' "$pu" | grep -E '^ +[a-z_]+ \(field [0-9]+\): ' | sed 's/ (field.*//; s/^ *//' | tr '\n' ' ')
	if [ "$news" = 5 ] && [ -z "$refused" ] && printf '%s' "$a" | grep -q 'committed' && [ "$changed" = "image " ] && printf '%s' "$pu" | grep -q "$(img upgraded)"; then
		pass "W0.self examples/tasks plans five new objects with no refusal and applies; tasks-upgraded.ts plans one change, the server's image, to $(img upgraded_tag) by digest"
	else
		fail "W0.self examples/tasks: new objects $news (want 5); refusal: ${refused:-none}; applied: $(printf '%s' "$a" | grep -c committed); the upgrade changes: [$changed]; first run: $(printf '%s' "$o1" | tail -1)"
	fi
	export NX="$BIN" NX_AT="--server $U"
	fd=$(NEXTGEN_TOKEN=$(cat "$S/owner.tok") python3 -I "$OA/harness.py" find tasks.home.internal | tr '\n' ' ')
	want="TENANT=root/home ROUTE=tasks SERVER=tasks DB=tasks-db FILES=tasks-files DBVOL=tasks-db DBSECRET=tasks-db DBFIELD=password APPSECRET=tasks DBUSER=vikunja DBNAME=vikunja "
	[ "$fd" = "$want" ] && pass "W0.self the harness finds the application from its route alone: $fd" || fail "W0.self harness.py find: [$fd], want [$want]"
	# Break 1 through the store, and put back: what walk.sh --break 1 and undo apply.
	hp() { NEXTGEN_TOKEN=$(cat "$S/owner.tok") python3 -I "$OA/harness.py" "$@"; }
	was=$(nx get workload tasks --tenant root/home --field image)
	calls=$(nx get workload tasks --tenant root/home --field calls)
	hp reput workload tasks root/home "image=\"$(img missing)\"" >"$S/b1.json"
	pb=$(nx plan -f "$S/b1.json" --tenant root/home | grep -E '^ +[a-z_]+ \(field [0-9]+\): ' | sed 's/^ *//')
	nx apply -f "$S/b1.json" --tenant root/home --no-wait >/dev/null
	now1=$(nx get workload tasks --tenant root/home --field image)
	hp reput workload tasks root/home -call:tasks-db >"$S/b2.json"
	pc=$(nx plan -f "$S/b2.json" --tenant root/home | grep -E '^ +[a-z_]+ \(field [0-9]+\): ' | sed 's/^ *//')
	hp reput workload tasks root/home "image=\"$was\"" "calls=$calls" >"$S/undo.json"
	nx apply -f "$S/undo.json" --tenant root/home --no-wait >/dev/null
	now2=$(nx get workload tasks --tenant root/home --field image)
	again=$(nx plan -f "$ROOT/examples/tasks/tasks.ts" --tenant root/home | grep -cE '^[~+-] ')
	case $pb in "image (field 1): \"$was\" -> \"$(img missing)\""*) okb=1 ;; *) okb=0 ;; esac
	case $pc in 'calls (field 4): ["tasks-db"] -> []'*) okc=1 ;; *) okc=0 ;; esac
	if [ $okb = 1 ] && [ $okc = 1 ] && [ "$now1" = "$(img missing)" ] && [ "$now2" = "$was" ] && [ "$again" = 0 ]; then
		pass "W0.self break 1 plans one change, the server's image to the missing digest, and is applied; break 2 plans one change, the call removed; undo puts the server back, and the declaration then plans no change"
	else
		fail "W0.self the breaks: break 1 plans [$pb], break 2 plans [$pc], image after break 1 $now1, after undo $now2, changes the declaration then plans: $again"
	fi
	kill "$SRVPID" 2>/dev/null
	wait "$SRVPID" 2>/dev/null
	SRVPID=""
	unset NX NX_AT
fi

# ---- W0.0 -------------------------------------------------------------------------------------
say ""
say "== W0.0 the application starts in the Sandbox class from the harness's own declaration (N)"
if [ -z "$ONEAPP_N_SSH" ]; then
	skip "W0.0: ONEAPP_N_SSH is not set (a clean machine N with a second empty disk of 8 GiB)"
else
	w00() {
		# shellcheck disable=SC2016
		dirty=$(onN 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen ~/nextgen; do [ -e "$p" ] && echo "$p"; done; true') || { echo "N does not answer"; return 1; }
		[ -z "$dirty" ] || { echo "N is not clean: $(printf '%s' "$dirty" | tr '\n' ' ')"; return 1; }
		disk=$(onN "lsblk -dnbo NAME,SIZE,TYPE | awk '\$3 == \"disk\" && \$2 >= 8000000000 { print \$1 }' | while read -r d; do [ \"\$(lsblk -no NAME /dev/\$d | wc -l)\" = 1 ] && [ -z \"\$(lsblk -no FSTYPE /dev/\$d | tr -d ' \n')\" ] && echo \$d; done | head -1")
		[ -n "$disk" ] || { echo "N has no empty second disk"; return 1; }
		case $(onN 'uname -m') in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) echo "N's architecture"; return 1 ;; esac
		ta=$(now)
		bundle=$(bash "$ROOT/scripts/first/bundle.sh" --arch "$arch" | tail -1)
		bn=$(basename "$bundle")
		tb=$(now)
		onN "cat > $bn" <"$bundle" || return 1
		tc=$(now)
		# The documented install (docs/getting-started.md, step 1), then hints/2.md's 2.2: install
		# again with --data and the empty disk, on the running cluster (slice I).
		nst=$(onN 'date +%s')
		onN "tar -xzf $bn && sudo ./nextgen/install" >"$T/install.out" 2>&1 || { echo "install: $(tail -3 "$T/install.out")"; return 1; }
		td=$(now)
		onN "sudo ./nextgen/install --data /dev/$disk" >"$T/data.out" 2>&1 || { echo "install --data /dev/$disk: $(tail -3 "$T/data.out")"; return 1; }
		te=$(now)
		for _ in $(seq 60); do [ -n "$(askN status --field leader 2>/dev/null)" ] && break; sleep 1; done
		onN 'mkdir -p ~/w00' && for f in app.ts images.json tasks.ts; do onN "cat > ~/w00/$f" <"$ROOT/examples/tasks/$f"; done
		onN 'sudo install -d -m 700 /var/tmp/oneapp-harness && sudo tee /var/tmp/oneapp-harness/harness.py >/dev/null' <"$OA/harness.py"
		askN secret generate tasks-db password --tenant root/home >/dev/null && askN secret generate tasks secret --tenant root/home >/dev/null || { echo "the secrets"; return 1; }
		# The apply runs while each workload's first ready is timed: its image's first pull and its
		# first start (Postgres makes its database; the server waits for it and migrates).
		tf=$(now)
		rootN "cd ~$(onN 'id -un') && NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) timeout 600 nextgen apply -f w00/tasks.ts --tenant root/home --wait --dir /var/lib/nextgen/server" >"$T/w00-apply.out" 2>&1 &
		apid=$!
		rdb="" rsv=""
		for _ in $(seq 600); do
			[ -z "$rdb" ] && [ "$(askN view workload tasks-db --tenant root/home --field ready 2>/dev/null)" = ready ] && rdb=$(now)
			[ -z "$rsv" ] && [ "$(askN view workload tasks --tenant root/home --field ready 2>/dev/null)" = ready ] && rsv=$(now)
			[ -n "$rdb" ] && [ -n "$rsv" ] && break
			sleep 1
		done
		wait "$apid"
		apc=$?
		ap=$(cat "$T/w00-apply.out")
		r1=$(askN view workload tasks-db --tenant root/home --field ready) r2=$(askN view workload tasks --tenant root/home --field ready)
		[ "$r1" = ready ] && [ "$r2" = ready ] || { echo "not ready: tasks-db $r1, tasks $r2 (apply exited $apc; $(printf '%s\n' "$ap" | grep -E 'R0[0-9]{3}' | head -1)); logs: $(askN logs workload tasks --tenant root/home --tail 5 2>&1 | tr '\n' ' ')"; return 1; }
		addr=$(askN view workload tasks --tenant root/home --field address)
		# A task written through the application's API from the node: an account with a password
		# made here, in a root-only folder in memory; only identifiers are printed.
		wr=$(rootN "set -e; t=/run/oneapp-w00; install -d -m 700 \$t; cd \$t
			head -c 18 /dev/urandom | base64 | tr -d '/+=' > pw
			python3 -I -c 'import json; p=open(\"pw\").read().strip(); json.dump({\"username\":\"walkcheck\",\"email\":\"walkcheck@example.invalid\",\"password\":p}, open(\"reg.json\",\"w\")); json.dump({\"username\":\"walkcheck\",\"password\":p}, open(\"login.json\",\"w\"))'
			u='http://[$addr]:3456/api/v1'
			curl -fsS -m 20 -H 'Content-Type: application/json' -d @reg.json \$u/register >/dev/null
			curl -fsS -m 20 -H 'Content-Type: application/json' -d @login.json \$u/login | python3 -I -c 'import json,sys; open(\"tok\",\"w\").write(json.load(sys.stdin)[\"token\"])'
			printf 'Authorization: Bearer %s\n' \"\$(cat tok)\" > auth.h; chmod 600 auth.h tok
			pid=\$(curl -fsS -m 20 -H @auth.h -H 'Content-Type: application/json' -X PUT -d '{\"title\":\"W0.0\"}' \$u/projects | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[\"id\"])')
			tid=\$(curl -fsS -m 20 -H @auth.h -H 'Content-Type: application/json' -X PUT -d '{\"title\":\"written from the node before a restart\"}' \$u/projects/\$pid/tasks | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[\"id\"])')
			echo \$tid > tid; echo \"project \$pid task \$tid\"" 2>&1) || { echo "the write through the API: $wr"; return 1; }
		# Both workloads restarted: one environment value added, whose effect is restart.
		# A restart keeps the instance and raises its generation, so the generation is compared.
		g1=$(askN view workload tasks-db --tenant root/home --field instance.generation) g2=$(askN view workload tasks --tenant root/home --field instance.generation)
		for w in tasks-db tasks; do
			rootN "export NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) NX=/usr/local/bin/nextgen NX_AT='--dir /var/lib/nextgen/server'
				e=\$(nextgen get workload $w --tenant root/home --field env --dir /var/lib/nextgen/server | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d[\"ONEAPP_RESTART\"]=\"1\"; print(json.dumps(d))')
				python3 -I /var/tmp/oneapp-harness/harness.py reput workload $w root/home \"env=\$e\" > /var/tmp/oneapp-harness/restart-$w.json
				nextgen apply -f /var/tmp/oneapp-harness/restart-$w.json --tenant root/home --no-wait --dir /var/lib/nextgen/server >/dev/null"
		done
		# Each until its generation has moved on and it is ready again.
		for w in tasks-db tasks; do
			was=$g1
			[ $w = tasks ] && was=$g2
			for _ in $(seq 300); do
				[ "$(askN view workload $w --tenant root/home --field instance.generation 2>/dev/null)" != "$was" ] && [ "$(askN view workload $w --tenant root/home --field ready 2>/dev/null)" = ready ] && break
				sleep 1
			done
		done
		h1=$(askN view workload tasks-db --tenant root/home --field instance.generation) h2=$(askN view workload tasks --tenant root/home --field instance.generation)
		addr=$(askN view workload tasks --tenant root/home --field address)
		back=$(rootN "cd /run/oneapp-w00 && curl -fsS -m 20 -H @auth.h 'http://[$addr]:3456/api/v1/tasks/'\$(cat tid) | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[\"title\"])'; rm -rf /run/oneapp-w00" 2>&1)
		facts="tasks-db as $(askN get workload tasks-db --tenant root/home --field user), $(askN view workload tasks-db --tenant root/home --field image_digest | cut -c1-40)...; tasks as $(askN get workload tasks --tenant root/home --field user), peak memory $(askN view workload tasks --tenant root/home --field memory_peak) bytes"
		# The class: the seed's one isolation class, and the sandboxes runsc runs on the node.
		cls="isolation $(askN get workload tasks-db --tenant root/home --field isolation) and $(askN get workload tasks --tenant root/home --field isolation); runsc sandboxes on N: $(onN "ps -eo args= | grep -c ^runsc-sandbox")"
		[ "$g1" != "$h1" ] && [ "$g2" != "$h2" ] || { echo "not both restarted: the generation of tasks-db $g1 -> $h1, of tasks $g2 -> $h2"; return 1; }
		[ "$back" = "written from the node before a restart" ] || { echo "the task read back after the restarts: $back ($wr)"; return 1; }
		{
			printf 'times: bundle built %s s, copied %s s, install %s s, install --data %s s; from apply, tasks-db ready %s s, tasks ready %s s (each with its first pull); apply --wait exited %s\n' \
				"$(dt "$ta" "$tb")" "$(dt "$tb" "$tc")" "$(dt "$tc" "$td")" "$(dt "$td" "$te")" "$(dt "$tf" "$rdb")" "$(dt "$tf" "$rsv")" "$apc"
			printf 'exits with a code that is not 0 in the agent'"'"'s journal, the first start and the restarts together (the server starts before its database answers and is started again): %s\n' "$(onN "sudo journalctl -u nextgen-agent --no-pager -o cat --since @$nst | grep -c '^exited .*: code [1-9]'")"
			printf 'free -m on N with the application up:\n'
			onN 'free -m'
		} >"$T/w00-facts.txt"
		echo "ok $wr; both restarted (generation of tasks-db $g1 -> $h1, of tasks $g2 -> $h2); $cls; $facts"
	}
	r=$(w00)
	if [ "${r#ok }" != "$r" ]; then
		say "   ${r#ok }"
		sed 's/^/   /' "$T/w00-facts.txt"
		say "   what the declaration had to say that the compose example does not (examples/tasks/app.ts):"
		sed -n '/What this says that/,/^import/p' "$ROOT/examples/tasks/app.ts" | grep '^//   ' | sed 's|^//   |     |'
		pass "W0.0 the application starts in the Sandbox class from the harness's own declaration: both workloads ready, a task written through its API from the node is read back after both workloads were restarted, and what the declaration had to say that the compose example does not is listed"
	else
		fail "W0.0 $r"
	fi
fi

# ---- W0.1 -------------------------------------------------------------------------------------
say ""
say "== W0.1 a headless browser on the device loads the private page (N and D)"
if [ -z "$ONEAPP_N_SSH" ] || [ -z "$ONEAPP_D_SSH" ]; then
	skip "W0.1: ONEAPP_N_SSH and ONEAPP_D_SSH are not both set (N after W0.0, and a clean device D)"
else
	w01() {
		[ "$(askN view workload tasks --tenant root/home --field ready 2>/dev/null)" = ready ] || { echo "the application from W0.0 is not ready on N"; return 1; }
		mkdir -p "$T/w01" && cp "$OA/b" "$T/w01/b" && printf 'ONEAPP_D_SSH=%q\n' "$ONEAPP_D_SSH" >"$T/w01/m.env"
		t0=$(now)
		ONEAPP_SRC=$OA bash "$T/w01/b" --install >"$T/w01/install.out" 2>&1 || { echo "the browser's install on D: $(tail -2 "$T/w01/install.out")"; return 1; }
		echo "the browser's install on D (b --install): $(dt "$t0" "$(now)") s" >"$T/w01/facts.txt"
		gw=$(askN get gateway home --tenant root --field address)
		askN authority root >"$T/w01/root.pem" 2>/dev/null
		# hints/3.md, 3.1 to 3.3: the names, the root as a file, the root trusted.
		onD "echo '$gw tasks.home.internal sign-in.home.internal' | sudo tee -a /etc/hosts >/dev/null" || return 1
		onD 'cat > ~/root.pem' <"$T/w01/root.pem" || return 1
		onD 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -yq libnss3-tools >/dev/null 2>&1 && mkdir -p ~/.pki/nssdb && { [ -f ~/.pki/nssdb/cert9.db ] || certutil -d sql:$HOME/.pki/nssdb -N --empty-password; } && certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n home.internal -i ~/root.pem' || { echo "trusting the root on D"; return 1; }
		bash "$T/w01/b" --harness stop >/dev/null 2>&1 # a browser started before the root was trusted would not read it
		tr1=$(bash "$T/w01/b" --harness trace https://tasks.home.internal/ 2>&1)
		printf '%s\n' "$tr1" >"$T/w01/trace1.txt"
		printf '%s' "$tr1" | grep -q 'ERR_CERT' && { echo "a certificate warning: $(printf '%s' "$tr1" | grep ERR_CERT | head -1)"; return 1; }
		op=$(cd "$T/w01" && ./b open https://tasks.home.internal/ 2>&1)
		code=$(printf '%s\n' "$op" | sed -n 's/.*sign-in admit \([A-Z0-9]\{8\}\).*/\1/p' | head -1)
		[ -n "$code" ] || { echo "no code shown: $(printf '%s' "$op" | head -4 | tr '\n' ' ')"; return 1; }
		askN sign-in admit "$code" --yes >/dev/null 2>&1 || { echo "the admit"; return 1; }
		wt=$(bash "$T/w01/b" --harness wait-at https://tasks.home.internal/ 30 2>&1)
		printf '%s\n' "$wt" >"$T/w01/wait.txt"
		printf '%s' "$wt" | grep -q '^the page went on by itself' || { echo "the page did not go on by itself: $(printf '%s' "$wt" | head -2 | tr '\n' ' ')"; return 1; }
		title=$(printf '%s\n' "$wt" | sed -n 's/^title: //p' | head -1)
		echo "ok code admitted; $(printf '%s' "$wt" | head -1); the page's title: $title"
	}
	r=$(w01)
	if [ "${r#ok }" != "$r" ]; then
		say "   ${r#ok }"
		say "   what the browser did that curl did not (its trace before the code, and the page after):"
		grep -E '^response |^reload|^at ' "$T/w01/trace1.txt" | sed 's/^/     /'
		say "     the root came from the user's own NSS store (~/.pki/nssdb), trusted with certutil; curl is told it with --cacert"
		say "     the name came from /etc/hosts; curl is told it with --resolve"
		say "     the redirect to the sign-in host was followed, and the cookies were kept per host by the browser itself; curl needs -L and a cookie file"
		say "     the sign-in page loaded itself again (its meta refresh) and went on to the application with no command; curl fetches again only when told"
		say "     the browser sent Sec-Fetch-Mode: navigate, which is what makes the gateway treat a request as a page load; curl sends Accept: text/html for it"
		sed 's/^/   /' "$T/w01/facts.txt"
		pass "W0.1 a headless browser on the device loads the private page by its name over HTTPS with no certificate warning, is shown a code, and reaches the application once the code is admitted; each thing a browser did that curl did not is listed"
		# W0.1n, the root's name constraint in this browser (decision 10 rests on it; slice D's check).
		# Two certificates signed by the same root through the test hook `nextgen authority test-sign`
		# (scripts/first-cert.sh, 5.4), one for a name outside the cluster's domain and one inside it,
		# each served by openssl on N on a port of its own; the device's browser, which trusts the
		# root, loads each by its name. The outside name must be refused for the certificate and not
		# for its name or its authority; the inside name, from the same kind of listener, must load.
		# ONEAPP_BREAK=nc, the step's break: the outside listener's certificate is signed for an
		# inside name, so the browser refuses it for its name, and the step must fail.
		w01n() {
			local outname=outside.example.com inname=inside.home.internal signout ro ri gw
			gw=$(askN get gateway home --tenant root --field address)
			[ -n "$gw" ] || { echo "no gateway address on N"; return 1; }
			signout=$outname
			[ "${ONEAPP_BREAK:-}" = nc ] && signout=nc-break.home.internal
			rootN "set -e; t=/run/oneapp-nc; cat \$t/*.pid 2>/dev/null | xargs -r kill 2>/dev/null || true; rm -rf \$t; install -d -m 700 \$t \$t/out \$t/in
				k=\$(sed -n 's/^NEXTGEN_SECRET_KEY=//p' /etc/nextgen/server.env) # the key the server is started with
				NEXTGEN_TEST_HOOKS=1 nextgen authority test-sign --dir /var/lib/nextgen/server --secret-key \$k --domain home.internal --name $signout --out \$t/out
				NEXTGEN_TEST_HOOKS=1 nextgen authority test-sign --dir /var/lib/nextgen/server --secret-key \$k --domain home.internal --name $inname --out \$t/in
				(cd \$t/out && exec openssl s_server -quiet -accept 8443 -cert chain.pem -key key.pem -www </dev/null >/dev/null 2>&1) &
				echo \$! > \$t/out.pid
				(cd \$t/in && exec openssl s_server -quiet -accept 8444 -cert chain.pem -key key.pem -www </dev/null >/dev/null 2>&1) &
				echo \$! > \$t/in.pid
				sleep 1" >"$T/w01/nc-sign.txt" 2>&1 || { echo "the test hook or openssl on N: $(tail -2 "$T/w01/nc-sign.txt" | tr '\n' ' ')"; return 1; }
			onD "grep -q ' $outname ' /etc/hosts || echo '$gw $outname $inname ' | sudo tee -a /etc/hosts >/dev/null" || return 1
			ro=$(bash "$T/w01/b" --harness trace "https://$outname:8443/" 2>&1)
			ri=$(bash "$T/w01/b" --harness trace "https://$inname:8444/" 2>&1)
			rootN "cat /run/oneapp-nc/*.pid 2>/dev/null | xargs -r kill 2>/dev/null; rm -rf /run/oneapp-nc" >/dev/null 2>&1
			printf '%s\n' "$ro" >"$T/w01/nc-out.txt"
			printf '%s\n' "$ri" >"$T/w01/nc-in.txt"
			eo=$(printf '%s\n' "$ro" | sed -n 's/^the browser did not load the page: \(ERR_[A-Z_]*\).*/\1/p' | head -1)
			ei=$(printf '%s\n' "$ri" | sed -n 's/^the browser did not load the page: //p' | head -1)
			[ -z "$ei" ] && printf '%s\n' "$ri" | grep -q '^response 200 GET' || { echo "the inside name, $inname, did not load: ${ei:-no 200}"; return 1; }
			case $eo in
			"") echo "THE BROWSER LOADED $outname, a name outside the root's constraint: $(printf '%s\n' "$ro" | grep '^response' | head -1)"; return 1 ;;
			ERR_CERT_COMMON_NAME_INVALID | ERR_CERT_AUTHORITY_INVALID) echo "$outname was refused for another reason than the constraint: $eo"; return 1 ;;
			ERR_CERT_*) echo "ok $outname refused: $eo; $inname, signed by the same root and served the same way, loaded (200)" ;;
			*) echo "$outname was not loaded, but not for its certificate: $eo"; return 1 ;;
			esac
		}
		r=$(w01n)
		if [ "${r#ok }" != "$r" ]; then
			say "   ${r#ok }"
			pass "W0.1n the device's browser refuses a certificate the cluster's root signed for a name outside its domain, and loads one it signed for a name inside it"
		else
			fail "W0.1n $r"
		fi
	else
		fail "W0.1 $r"
	fi
fi

# ---- W0.2 to W0.6: the walk -----------------------------------------------------------------
say ""
say "== W0.2 the walk ($WORK)"
walked=0
[ -f "$WORK/steps.tsv" ] && walked=1
if [ $walked = 0 ]; then
	skip "W0.2: no walk in $WORK (scripts/oneapp/walk.sh prepares it; a fresh agent walks it)"
else
	tasks=$(awk -F'\t' '!/^#/ && $4 == "task" { print $6 }' "$WORK/steps.tsv" | sort -un | tr '\n' ' ')
	lines=$(grep -vc '^#' "$WORK/steps.tsv")
	outs=$(awk -F'\t' '!/^#/ { print $1 }' "$WORK/steps.tsv" | while read -r n; do [ -f "$WORK/out/$n.txt" ] && echo "$n"; done | wc -l | tr -d ' ')
	hints=$(awk -F'\t' '!/^#/ && $4 == "hint"' "$WORK/steps.tsv" | wc -l | tr -d ' ')
	if [ "$tasks" = "1 2 3 4 5 6 7 8 9 " ] && [ "$outs" = "$lines" ]; then
		say "   $lines lines, $hints of them hints; a task line for each of the nine tasks"
		pass "W0.2 a fresh agent given the public documents, the task card and the hint sheet attempts every task; steps.tsv has a line for each command and each hint"
	else
		fail "W0.2 the tasks begun: [$tasks]; lines $lines, outputs $outs"
	fi
fi

say ""
say "== W0.3 the harness's own check"
if [ $walked = 0 ] || [ -z "$ONEAPP_N_SSH" ] || [ -z "$ONEAPP_D_SSH" ]; then
	skip "W0.3: needs the walk in $WORK and ONEAPP_N_SSH and ONEAPP_D_SSH"
else
	ck=$(bash "$OA/walk.sh" --check --work "$WORK" 2>&1)
	printf '%s\n' "$ck" | grep '^task [1-9]:' | sed 's/^/   /'
	nv=$(printf '%s\n' "$ck" | grep -cE '^task [1-9]: (done|not done)')
	if [ "$nv" = 9 ]; then
		pass "W0.3 the harness's own check says done or not done for each task, with none of the walker's commands"
	else
		fail "W0.3 the check gave $nv verdicts of 9: $(printf '%s\n' "$ck" | tail -3 | tr '\n' ' ')"
	fi
	if [ "${ONEAPP_BREAK:-}" = 1 ]; then
		say "   the break: the server's image put to a digest that does not exist"
		bash "$OA/walk.sh" --break 1 --work "$WORK" | sed 's/^/   /'
		sleep 30
		cb=$(bash "$OA/walk.sh" --check --work "$WORK" 2>&1)
		printf '%s\n' "$cb" | grep '^task [1-9]:' | sed 's/^/   /'
		nd=$(printf '%s\n' "$cb" | grep -E '^task [3-9]: not done: .*the workload [^ ]+ is not ready' | wc -l | tr -d ' ')
		bash "$OA/walk.sh" --break undo --work "$WORK" | sed 's/^/   /'
		for _ in $(seq 300); do bash "$OA/walk.sh" --check --work "$WORK" >"$T/again.txt" 2>&1; grep -q '^task 3: done' "$T/again.txt" && break; [ "$(printf '%s\n' "$ck" | grep -c '^task 3: done')" = 0 ] && break; sleep 5; done
		same=$(diff <(printf '%s\n' "$ck" | grep -oE '^task [1-9]: (done|not done)') <(grep -oE '^task [1-9]: (done|not done)' "$T/again.txt") | grep -c '^[<>]')
		if [ "$nd" = 7 ] && [ "$same" = 0 ]; then
			pass "W0.3 with the break, tasks 3 to 9 are not done and each names the workload; put back, the check gives what it gave before"
		else
			fail "W0.3 the break: $nd of tasks 3 to 9 not done naming the workload (want 7); after undo, $same verdicts differ"
		fi
	fi
fi

say ""
say "== W0.4 and W0.5 the row and the three lists"
if [ $walked = 0 ]; then
	skip "W0.4: no walk in $WORK"
	skip "W0.5: no walk in $WORK"
else
	row=$(python3 -I "$OA/score.py" "$WORK" "$OA/concepts.txt" 2>&1)
	printf '%s\n' "$row" | sed 's/^/   /'
	hdr="| Task | Done | Commands | Files | Copied | Retries | Guesses | Looks | Hints | Concepts | Details | Manual | Minutes | Thinking |"
	nrow=$(printf '%s\n' "$row" | grep -cE '^\| [1-9] \|')
	if printf '%s\n' "$row" | grep -qxF "$hdr" && [ "$nrow" = 9 ] && printf '%s\n' "$row" | grep -q '^| total |'; then
		pass "W0.4 the row is printed for each task and in total: commands, files, copied, retries, guesses, looks, hints, concepts, details, manual, minutes"
	else
		fail "W0.4 the row: header $(printf '%s\n' "$row" | grep -cxF "$hdr"), task rows $nrow, total $(printf '%s\n' "$row" | grep -c '^| total |')"
	fi
	if printf '%s\n' "$row" | grep -q '^Hints taken:$' && printf '%s\n' "$row" | grep -q '^Concepts, with the task that first needed each:$' && printf '%s\n' "$row" | grep -q '^Implementation details, with their commands:$'; then
		pass "W0.5 the three lists are printed: each hint with its task, each concept with the task that first needed it, each implementation detail with its command"
	else
		fail "W0.5 a list is missing from score.py's output"
	fi
fi

say ""
say "== W0.6 secrets' values"
if [ $walked = 0 ] || [ ! -f "$WORK/leaks.txt" ]; then
	skip "W0.6: no leak scan in $WORK (W0.3's check makes leaks.txt)"
else
	grep '^found ' "$WORK/leaks.txt" | sed 's/^/   /'
	n=$(grep -c '^found ' "$WORK/leaks.txt")
	if grep -q '^scan: ' "$WORK/leaks.txt"; then
		say "   $(grep '^scan: ' "$WORK/leaks.txt")"
		[ "$n" = 0 ] && say "   none did"
		pass "W0.6 every place a secret's value appeared in a command, a written file or an output is listed, or none did"
	else
		fail "W0.6 the scan did not finish: $(tail -2 "$WORK/leaks.txt" | tr '\n' ' ')"
	fi
fi
# ============================== end of W0 ==============================

say ""
say "one-application.sh: $npass passed, $nfail failed, $nskip skipped"
[ $nfail = 0 ]

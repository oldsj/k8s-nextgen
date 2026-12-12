#!/usr/bin/env bash
# The measurement of the first fifteen minutes (plans/first-fifteen-minutes.md, slice 1 and
# decision 15): a reader given only docs/getting-started.md, the bundle and ./m walks the page on
# a clean machine, and this script scores what was typed and checks the outcome with its own
# commands.
#
#   scripts/first/measure.sh [--bundle FILE] [--work DIR]      prepare a run; print the brief
#   scripts/first/measure.sh --check --work DIR [--by WHO]     score the run, check the machine
#   scripts/first/measure.sh --selftest                        the scoring, on this computer only
#
# FIRST_SSH, from the environment or experiments/local.env, is a command prefix that reaches the
# machine as a user with passwordless sudo, such as "ssh -F CONFIG HOST": the script runs
# `$FIRST_SSH 'COMMAND'`. Its value is written only into the work folder's m.env, never printed.
# Making, deleting and making the machine clean again are the supervisor's. With no FIRST_SSH,
# prepare and --check print SKIP with the reason and exit 0.
#
# prepare: refuses a machine that is not clean (any of the program, its settings, its store,
# runsc, skopeo, umoci, a bundle or ~/.m there already). Builds the bundle for the machine's
# architecture with scripts/first/bundle.sh unless --bundle is given. Makes the work folder (DIR,
# else a new folder under TMPDIR, printed) holding getting-started.md, the bundle, m, m.env,
# agent-brief.txt and run.env, and copies the bundle into the machine user's home folder, timed:
# the copy is in the row's minutes, as decision 16 counts it, and is not a step. With FIRST_AGENT
# set, it runs `$FIRST_AGENT WORK/agent-brief.txt` in the work folder and then --check --by agent.
# Without it, which is the usual case (plan, slice 1, "Could go wrong"), it prints the brief and
# the folder for the supervisor, who starts a fresh agent and then runs --check --by agent.
#
# --check: scores WORK/steps.tsv against the page with score.py (its header holds the rules), then
# checks the machine with its own commands, none of the agent's:
#   1.1 the bundle on the machine is the one prepared, and it unpacks in a fresh folder with its
#       sums checked
#   1.3 the cluster answers; the workload page in the tenant root/home, the one install declared,
#       converged; its page is fetched from the node at the address the view gives
#   1.4 it reboots the machine itself; once ssh answers it runs only the fetch, at the address read
#       before the reboot, until it answers; it prints the seconds from the kernel's start to the
#       answer, and to the agent's line that started the instance
#   1.5 the row, which it also writes to WORK/row.md
#   1.6 the parts of the outcome the page shows and the machine check does not, by name
#   1.2 PASS only with --by agent, when the page's last step exited 0 and nothing was stuck;
#       otherwise OPEN, with why. WHO is agent or builder (default builder).
# The pull is the time from the end of the apply step to the agent's first "started" line, both
# on the machine's clock (the laptop's step times are moved by the offset measured over ssh). Only a
# "started" line after the apply step began counts, so a journal kept from an earlier install on the
# same machine does not give a pull below zero.
# It leaves the machine rebooted, with the page served; nothing is removed. FIRST_STEPS="1.1 1.3"
# runs only those of the machine's sub-steps (default "1.1 1.3 1.4"); the scoring always runs.
#
# --selftest runs m locally on made-up steps and checks each scoring rule on them. precheck runs
# it. It needs no machine.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PAGE=$ROOT/../../docs/getting-started.md
mode=prepare work="" bundle="" by=builder
while [ $# -gt 0 ]; do
	case $1 in
	--check) mode=check; shift ;;
	--selftest) mode=selftest; shift ;;
	--work) work=$2; shift 2 ;;
	--bundle) bundle=$2; shift 2 ;;
	--by) by=$2; shift 2 ;;
	*) echo "usage: measure.sh [--bundle FILE] [--work DIR] | --check --work DIR [--by agent|builder] | --selftest" >&2; exit 1 ;;
	esac
done
case $by in agent | builder) ;; *) echo "measure.sh: --by is agent or builder" >&2; exit 1 ;; esac
say() { printf '%s\n' "$*"; }
die() { say "measure.sh: $*" >&2; exit 1; }
nfail=0
pass() { say "PASS $*"; }
failp() { say "FAIL $*"; nfail=$((nfail + 1)); }
now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
[ -f "$PAGE" ] || die "no page at $PAGE"

# ---- selftest: the scoring rules on a made-up run, with no machine -------------------------
if [ "$mode" = selftest ]; then
	T=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-measure-self.XXXXXX")
	trap 'rm -rf "$T"' EXIT
	cp "$HERE/m" "$T/m" && chmod 755 "$T/m"
	cat >"$T/page.md" <<'PAGE'
```sh
sudo ./nextgen/install
cat > page.ts <<'EOF'
a > b
EOF
printf 'fd%s\n' 00:1:2:3:4:5:6:7
curl "http://[ADDRESS]:8080/"
sudo reboot
sleep 0
curl "http://[ADDRESS]:8080/"
```
<!-- end of the path -->
<!-- placeholders: ADDRESS -->
```sh
echo after-the-end
```
PAGE
	# The steps, run through m with --local: a page command, a file by heredoc, a value printed,
	# the value copied by hand, a command the page does not give, the same again, the reboot's
	# stand-in, and the fetch the page gives twice.
	(
		cd "$T" || exit 1
		# The fetch must not reach the network: curl is a function here, exported to m's shell.
		# shellcheck disable=SC2329 # invoked by the shell m starts
		curl() { echo "fetched $*"; }
		export -f curl
		./m --local 'sudo() { "$@"; }; true ./nextgen/install' >/dev/null # a guess: not the page's text
		./m --local "cat > page.ts <<'EOF'
a > b
EOF" >/dev/null
		./m --local "printf 'fd%s\\n' 00:1:2:3:4:5:6:7" >/dev/null
		./m --local 'curl "http://[fd00:1:2:3:4:5:6:7]:8080/"' >/dev/null 2>&1
		./m --local 'ls -d .' >/dev/null
		./m --local 'ls -d .' >/dev/null
		./m --local 'exit 4' >/dev/null
		./m --local 'echo after-the-end' >/dev/null
	)
	got=$(python3 -I "$HERE/score.py" "$T/page.md" "$T")
	v() { printf '%s\n' "$got" | sed -n "s/^$1 //p"; }
	ok=1
	chk() { if [ "$(v "$1")" = "$2" ]; then say "PASS selftest $1 $2: $3"; else say "FAIL selftest $1 is $(v "$1"), want $2: $3"; ok=0; fi; }
	chk steps 8 "one step for each ./m"
	chk files 1 "the heredoc writes page.ts; the > inside its body is not a second file"
	chk copied 1 "the address printed by one step and typed into the next"
	chk retries 1 "ls run a second time"
	chk guesses 4 "the install's stand-in, ls, exit 4 and a command below the path's end are not the page's"
	rc7=$(awk -F'\t' '$1 == 7 { print $5 }' "$T/steps.tsv")
	if [ "$rc7" = 4 ]; then say "PASS selftest m records the exit code"; else say "FAIL selftest m recorded exit $rc7 for exit 4"; ok=0; fi
	printf 'the page did not say\n' >"$T/stuck.txt"
	got=$(python3 -I "$HERE/score.py" "$T/page.md" "$T")
	chk guesses 5 "stuck.txt counts one more"
	chk stuck yes "stuck.txt is read"
	[ $ok = 1 ] && { say "PASS selftest: the scoring rules hold on the made-up run"; exit 0; }
	exit 1
fi

# ---- the machine -----------------------------------------------------------------------------
if [ -z "${FIRST_SSH:-}" ] && [ -f "$ROOT/../local.env" ]; then
	# shellcheck disable=SC1091
	FIRST_SSH=$(. "$ROOT/../local.env" >/dev/null 2>&1; printf '%s' "${FIRST_SSH:-}")
fi
if [ -z "${FIRST_SSH:-}" ]; then
	say "SKIP measure ($mode): FIRST_SSH is not set: a clean machine reached by ssh as a user with sudo"
	exit 0
fi
# shellcheck disable=SC2086 # FIRST_SSH is a command prefix
on() { $FIRST_SSH "$@"; }
# As root on the machine, with the owner's token read from its file inside the shell, so it is in
# no command line: ask 'nextgen ARGS' runs the tool against the server's directory.
ask() { on "sudo sh -c 'NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) nextgen $* --dir /var/lib/nextgen/server'"; }

if [ "$mode" = prepare ]; then
	# shellcheck disable=SC2016 # expanded on the machine
	dirty=$(on 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /usr/local/bin/runsc ~/.m; do [ -e "$p" ] && echo "$p"; done
		for c in skopeo umoci; do command -v "$c" >/dev/null && echo "$c"; done
		ls -d ~/nextgen* 2>/dev/null; true') || die "the machine does not answer over FIRST_SSH"
	[ -z "$dirty" ] || die "the machine is not clean; it holds: $(printf '%s' "$dirty" | tr '\n' ' ')"
	march=$(on 'uname -m')
	case $march in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) die "the machine is $march" ;; esac
	if [ -z "$bundle" ]; then
		bundle=$(bash "$HERE/bundle.sh" --arch "$arch" | tail -1) || die "bundle.sh failed"
	fi
	[ -f "$bundle" ] || die "no bundle at $bundle"
	case $(basename "$bundle") in *-linux-$arch.tar.gz) ;; *) die "the bundle is not for $arch: $bundle" ;; esac
	if [ -z "$work" ]; then work=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-first.XXXXXX"); fi
	mkdir -p "$work"
	[ ! -e "$work/steps.tsv" ] || die "$work holds a run already"
	work=$(cd "$work" && pwd)
	bn=$(basename "$bundle")
	cp "$bundle" "$work/$bn"
	cp "$PAGE" "$work/getting-started.md"
	cp "$HERE/m" "$work/m" && chmod 755 "$work/m"
	(umask 077 && printf 'FIRST_SSH=%q\n' "$FIRST_SSH" >"$work/m.env")
	t0=$(now)
	on "cat > $bn" <"$work/$bn" || die "copying the bundle to the machine failed"
	t1=$(now)
	sum=$(shasum -a 256 "$work/$bn" | cut -d' ' -f1)
	rel=$(tar -xzOf "$work/$bn" nextgen/RELEASE | sed -n 's/^release //p')
	commit=$(tar -xzOf "$work/$bn" nextgen/RELEASE | sed -n 's/^commit //p')
	{
		printf 'bundle=%s\nsha256=%s\nrelease=%s\ncommit=%s\narch=%s\n' "$bn" "$sum" "$rel" "$commit" "$arch"
		printf 'copy_s=%s\n' "$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')"
		printf 'page_sha256=%s\nprepared=%s\n' "$(shasum -a 256 "$PAGE" | cut -d' ' -f1)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	} >"$work/run.env"
	cat >"$work/agent-brief.txt" <<BRIEF
You are measuring a written install path. Follow it exactly and ask nothing.

- The page: getting-started.md, in this folder. Read it top to bottom and do what it says.
- The machine is a fresh Ubuntu 24.04 machine. The bundle the page names is already in your home
  folder there: ~/$bn
- Run every command through ./m in this folder:
    ./m 'COMMAND'            runs COMMAND on the machine, in your home folder there. A cd and an
                             export carry over to the next ./m, as in one terminal.
    ./m --local 'COMMAND'    runs COMMAND on your own computer, for what the page says to do there.
  Type each command as the page gives it. Put a value in only where the page tells you to.
  ./m records every command and its output; nothing else you do is counted.
- Use nothing but this folder and ./m: no other files, no source code, no other documents, no
  web search, and no other way to reach the machine.
- Stop when you reach the page's last step. If the page does not tell you what to do, or a
  command fails and the page does not say why, write what was missing to stuck.txt in this folder,
  saying which step and why, and stop.
BRIEF
	say "prepared $work"
	say "  the bundle $bn ($(wc -c <"$work/$bn" | tr -d ' ') bytes, release $rel, commit $commit) is in the machine user's home folder; the copy took $(sed -n 's/^copy_s=//p' "$work/run.env") s"
	if [ -n "${FIRST_AGENT:-}" ]; then
		say "starting the agent: FIRST_AGENT"
		# shellcheck disable=SC2086
		(cd "$work" && $FIRST_AGENT "$work/agent-brief.txt") || say "the agent exited non-zero; scoring what was done"
		exec bash "$0" --check --work "$work" --by agent
	fi
	say "the brief for a fresh agent, in $work/agent-brief.txt:"
	sed 's/^/  | /' "$work/agent-brief.txt"
	say "start the agent in $work with that brief and nothing else; then run:"
	say "  scripts/first/measure.sh --check --work $work --by agent"
	exit 0
fi

# ---- --check ---------------------------------------------------------------------------------
[ -n "$work" ] && [ -f "$work/run.env" ] || die "--check needs --work DIR, a prepared folder"
[ -f "$work/steps.tsv" ] || die "$work/steps.tsv is missing: nothing was run through ./m"
rv() { sed -n "s/^$1=//p" "$work/run.env"; }
bn=$(rv bundle)
say "scoring $work/steps.tsv against getting-started.md"
sc=$(python3 -I "$HERE/score.py" "$work/getting-started.md" "$work") || die "score.py failed"
printf '%s\n' "$sc" | grep -E '^(step |stuck.txt)' | sed 's/^/  /'
sv() { printf '%s\n' "$sc" | sed -n "s/^$1 //p"; }
[ "$(rv page_sha256)" = "$(shasum -a 256 "$work/getting-started.md" | cut -d' ' -f1)" ] || say "  note: the work folder's page differs from the page at prepare"

# The offset of the machine's clock from this computer's, over one ssh round trip.
a=$(now)
m=$(on 'date +%s.%N' | cut -c1-14)
b=$(now)
off=$(awk -v a="$a" -v b="$b" -v m="$m" 'BEGIN { printf "%.3f", m - (a + b) / 2 }')
say "  the machine's clock is $off s from this computer's (one round trip: $(awk -v a="$a" -v b="$b" 'BEGIN { printf "%.2f", b - a }') s)"

# FIRST_STEPS chooses the machine's sub-steps (default all three), to run one again alone.
steps=${FIRST_STEPS:-1.1 1.3 1.4}
want() { case " $steps " in *" $1 "*) return 0 ;; esac; return 1; }

# 1.1
want=$(rv sha256)
got=$(on "sha256sum $bn" | cut -d' ' -f1)
if ! want 1.1; then
	say "  1.1 not run (FIRST_STEPS)"
elif [ "$got" = "$want" ] &&
	on "d=\$(mktemp -d) && tar -xzf $bn -C \"\$d\" && cd \"\$d/nextgen\" && sha256sum --quiet --strict -c SHA256SUMS; rc=\$?; rm -rf \"\$d\"; exit \$rc"; then
	pass "1.1 the bundle unpacks on the clean machine and its sums check ($bn, the one prepared)"
else
	failp "1.1 the bundle on the machine is not the one prepared, or its sums do not check"
fi

# 1.3
leader=$(ask status --field leader 2>/dev/null)
state="" addr="" body=""
for _ in $(seq 60); do
	state=$(ask view workload page --tenant root/home --field outcome.state 2>/dev/null)
	[ "$state" = converged ] && break
	sleep 2
done
addr=$(ask view workload page --tenant root/home --field address 2>/dev/null)
[ -n "$addr" ] && body=$(on "curl -fsS -m 5 'http://[$addr]:8080/'" 2>/dev/null)
if ! want 1.3; then
	say "  1.3 not run (FIRST_STEPS)"
elif [ -n "$leader" ] && [ "$state" = converged ] && [ -n "$body" ]; then
	pass "1.3 the script's own check: the cluster answers, the workload converged, the page is fetched from the node (it says \"$body\")"
else
	failp "1.3 the cluster answers: ${leader:-no}; the workload page in root/home: ${state:-no outcome}; the page: ${body:-not fetched}"
fi

# The pull: the apply step's end to the agent's first "started" line, on the machine's clock.
applied=$(awk -F'\t' '!/^#/ && $6 ~ /^(sudo )?nextgen apply / && $5 == 0 { print $3; exit }' "$work/steps.tsv")
began=$(awk -F'\t' '!/^#/ && $6 ~ /^(sudo )?nextgen apply / && $5 == 0 { print $2; exit }' "$work/steps.tsv")
after=$(awk -v b="${began:-0}" -v o="$off" 'BEGIN { printf "%.3f", b + o }')
started=$(on "sudo journalctl -u nextgen-agent -o short-unix --no-pager | awk -v t=$after '/ started / && \$1 >= t { print \$1; exit }'")
pull=none
if [ -n "$applied" ] && [ -n "$started" ]; then
	pull=$(awk -v s="$started" -v a="$applied" -v o="$off" 'BEGIN { printf "%.1f", s - (a + o) }')
fi
say "  the pull: $pull s from the apply's end to the instance's first start"

# 1.4: the script's own reboot. Only the fetch runs on the machine once ssh answers.
if ! want 1.4; then
	say "  1.4 not run (FIRST_STEPS)"
elif [ -n "$addr" ]; then
	t0=$(now)
	on 'sudo systemctl reboot' >/dev/null 2>&1
	sleep 3
	back=0
	for _ in $(seq 300); do
		on true >/dev/null 2>&1 && { back=1; break; }
		sleep 1
	done
	r=""
	[ $back = 1 ] && r=$(on "for i in \$(seq 240); do b=\$(curl -fsS -m 2 'http://[$addr]:8080/' 2>/dev/null) && { echo \"\$b|\$(cut -d' ' -f1 /proc/uptime)\"; exit 0; }; sleep 0.5; done; exit 1")
	t1=$(now)
	if [ -n "$r" ]; then
		up=${r##*|}
		st=$(on "sudo journalctl -b -u nextgen-agent -o short-monotonic --no-pager" | sed -n 's/^\[ *\([0-9.]*\)\].* started .*/\1/p' | head -1)
		pass "1.4 after a reboot the page is fetched again with no command but the fetch: at ${up} s from the kernel's start (the instance started at ${st:-?} s; firmware time not counted); $(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.0f", b - a }') s from the reboot command, by this computer's clock"
	else
		failp "1.4 after a reboot the page was not fetched within 2 minutes of ssh answering (ssh back: $back)"
	fi
else
	failp "1.4 no address to fetch after a reboot"
fi

# 1.5: the row.
copy=$(rv copy_s)
# Minutes as m:ss, so a part of a few seconds still reads.
mins() { awk -v s="$1" 'BEGIN { if (s == "none") print "none"; else { t = int(s + 0.5); printf "%d:%02d", t / 60, t % 60 } }'; }
total=$(awk -v b="$(sv busy_s)" -v c="$copy" 'BEGIN { printf "%.1f", b + c }')
row="| $(rv release) | $(rv commit) | $([ "$by" = agent ] && echo "a fresh agent" || echo "the builder, not a fresh agent") | $(sv steps) | $(sv files) | $(sv copied) | $(sv retries) | $(sv guesses) | $(mins "$total") | $(mins "$(sv install_s)") | $(mins "$pull") | $(mins "$(sv reboot_s)") | $(mins "$(sv thinking_s)") |"
printf '%s\n' "$row" >"$work/row.md"
pass "1.5 the row is printed: steps, files, copied values, retries, guesses, minutes, and the minutes inside install, the pull and the reboot"
say "  | Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |"
say "  $row"
say "  (seconds: total $total, of it the copy $copy, install $(sv install_s), pull $pull, reboot $(sv reboot_s); thinking $(sv thinking_s))"

# 1.6
pass "1.6 the parts this check does not make are named: the route, the refusal and the sign-in are the page's own steps (2, 4 and 5), checked by scripts/first-join.sh, not here; a browser on another device is not walked by anyone"

# 1.2
if [ "$by" = agent ] && [ "$(sv last)" = yes ] && [ "$(sv stuck)" = no ]; then
	pass "1.2 an agent given only the page reaches the page's last step; steps.tsv has a line for each command"
elif [ "$by" = agent ]; then
	failp "1.2 the agent did not reach the page's last step (last step reached: $(sv last); stuck: $(sv stuck))"
else
	say "OPEN 1.2 needs the supervisor's agent: this run was walked by the builder, not a fresh agent (its last step reached: $(sv last))"
fi
[ $nfail = 0 ] || exit 1
exit 0

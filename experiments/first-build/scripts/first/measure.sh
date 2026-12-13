#!/usr/bin/env bash
# The measurement of the first fifteen minutes (plans/first-fifteen-minutes.md, slice 1 and
# decision 15): a reader given only docs/getting-started.md, the bundle and ./m walks the page on
# a clean machine, and this script scores what was typed and checks the outcome with its own
# commands.
#
#   scripts/first/measure.sh [--bundle FILE] [--work DIR]      prepare a run; print the brief
#   scripts/first/measure.sh --check --work DIR [--by WHO]     score the run, check the machine
#   scripts/first/measure.sh --selftest                        the scoring, on this computer only
#   scripts/first/measure.sh --check --work DIR --section HEADING   score a walk of one section only
#
# --section HEADING scores WORK/steps.tsv against the section of the page under "## HEADING", to its
# "<!-- end of the section" marker (score.py's header), prints the steps, guesses and the commands'
# own time, and checks nothing on a machine. The section on a second machine is walked by
# scripts/second-node.sh, 7.1, which scores it so.
#
# FIRST_SSH, from the environment or experiments/local.env, is a command prefix that reaches the
# machine as a user with passwordless sudo, such as "ssh -F CONFIG HOST": the script runs
# `$FIRST_SSH 'COMMAND'`. Its value is written only into the work folder's m.env, never printed.
# Making, deleting and making the machine clean again are the supervisor's. With no FIRST_SSH,
# prepare and --check print SKIP with the reason and exit 0.
#
# prepare: refuses a machine that is not clean (any of the program, its settings, its store,
# runsc, skopeo, umoci, a bundle, ~/.m or a recorder there already). It starts the recorder (below). Builds the bundle for the machine's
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
#   1.7 the machine's outbound connections during the run (the plan's 9.7), from the recorder
#       below, listed by what they are and by name: PASS when each is the distribution's package
#       archive (a host of the machine's apt sources), the image registry of the page's image and
#       its blob store, the machine's own resolver, time source and DHCP server, or one of five
#       services the distribution reaches by itself, printed apart; FAIL naming any other.
#       scripts/first/egress.py holds the rules.
# The recorder: prepare, once the machine is found clean, writes one systemd unit,
# /etc/systemd/system/first-egress.service, enables and starts it. It runs the tcpdump the
# distribution ships on the "any" interface and keeps, in /var/log/first-egress/BOOT-ID.pcap, one
# file a boot: every DNS and UDP packet, the first packet of each TCP connection (IPv4 and IPv6) and
# ICMP echo requests; no payload of a TCP connection. It starts before the network at each boot, so
# connections after a reboot are recorded too. It installs no package and touches nothing install
# reads; the page's install finds nothing of it. 1.7 reads the files, saves what tcpdump prints of
# them in WORK/egress.txt and the facts it judges by in WORK/egress-facts.txt, then stops and
# disables the unit and removes it and the folder, so the machine holds nothing of the recorder
# after --check. With 1.7 not run, the recorder is left.
# It leaves the machine rebooted, with the page served; nothing else is removed. FIRST_STEPS="1.1 1.3"
# runs only those of the machine's sub-steps (default "1.1 1.3 1.4 1.7"); the scoring always runs.
#
# --selftest runs m locally on made-up steps and checks each scoring rule on them, and 1.7's rules
# on a made-up capture. precheck runs it. It needs no machine.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PAGE=$ROOT/../../docs/getting-started.md
mode=prepare work="" bundle="" by=builder sect=""
while [ $# -gt 0 ]; do
	case $1 in
	--check) mode=check; shift ;;
	--selftest) mode=selftest; shift ;;
	--work) work=$2; shift 2 ;;
	--bundle) bundle=$2; shift 2 ;;
	--by) by=$2; shift 2 ;;
	--section) sect=$2; shift 2 ;;
	*) echo "usage: measure.sh [--bundle FILE] [--work DIR] | --check --work DIR [--by agent|builder] [--section HEADING] | --selftest" >&2; exit 1 ;;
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
	# 1.7's rules on a made-up capture: an answer and a connection for the archive, one for
	# another name, and the resolver; the other name fails, named; without it the rest passes; one of
	# the distribution's own services then passes, printed apart.
	cat >"$T/eg.txt" <<'CAP'
1.0 lo    In  IP (proto UDP (17), length 99)
    127.0.0.53.53 > 127.0.0.1.4000: 7 1/0/1 archive.ubuntu.com. A 192.0.2.10 (60)
1.1 eth0  Out IP (proto UDP (17), length 64)
    10.0.0.5.4001 > 10.0.0.1.53: 8+ A? example.com. (29)
1.2 lo    In  IP (proto UDP (17), length 99)
    127.0.0.53.53 > 127.0.0.1.4002: 8 2/0/1 example.com. CNAME edge.example.net., edge.example.net. A 198.51.100.7 (60)
1.3 eth0  Out IP (proto TCP (6), length 60)
    10.0.0.5.4003 > 192.0.2.10.80: Flags [S], length 0
1.4 eth0  Out IP (proto TCP (6), length 60)
    10.0.0.5.4004 > 198.51.100.7.443: Flags [S], length 0
CAP
	printf 'default via 10.0.0.1 dev eth0 proto dhcp\nresolver 10.0.0.1\narchive archive.ubuntu.com\n' >"$T/eg.facts"
	printf '  image: "docker.io/library/busybox:1.37",\n' >"$T/eg.page"
	eg() { python3 -I "$HERE/egress.py" "$T/eg.txt" "$T/eg.facts" "$T/eg.page" | sed -n 's/^verdict //p'; }
	if [ "$(eg)" = "fail: example.com (1)" ]; then say "PASS selftest 1.7 a connection to another name fails, named by the name asked"; else say "FAIL selftest 1.7 gave '$(eg)' for a connection to example.com"; ok=0; fi
	head -n 8 "$T/eg.txt" >"$T/eg.short" && mv "$T/eg.short" "$T/eg.txt"
	case $(eg) in "pass: the cluster's install and pull reached only the package archive (archive.ubuntu.com); the operating system reached no service of its own;"*) say "PASS selftest 1.7 the archive and the resolver pass" ;; *) say "FAIL selftest 1.7 gave '$(eg)' for the archive and the resolver"; ok=0 ;; esac
	printf '%s\n' "1.5 lo    In  IP (proto UDP (17), length 99)" "    127.0.0.53.53 > 127.0.0.1.4005: 9 1/0/1 api.snapcraft.io. A 203.0.113.9 (60)" \
		"1.6 eth0  Out IP (proto TCP (6), length 60)" "    10.0.0.5.4006 > 203.0.113.9.443: Flags [S], length 0" >>"$T/eg.txt"
	case $(eg) in *"the operating system reached 1 service of its own (api.snapcraft.io)"*) say "PASS selftest 1.7 one of the distribution's own services passes, printed apart" ;; *) say "FAIL selftest 1.7 gave '$(eg)' for api.snapcraft.io"; ok=0 ;; esac
	# The section's marker: the same steps scored against one section of the page, "## Next: a
	# second machine" to its end marker; only its one command is the page's, and a command after
	# the marker is not.
	printf '%s\n' '## Next: a second machine' '```sh' 'ls -d .' '```' '<!-- end of the section: a second machine -->' '```sh' 'exit 4' '```' '## After' >>"$T/page.md"
	rm -f "$T/stuck.txt"
	got=$(python3 -I "$HERE/score.py" "$T/page.md" "$T" "Next: a second machine")
	chk page_commands 1 "the section holds one command, above its end marker"
	chk retries 1 "ls run a second time, against the section"
	chk guesses 6 "every step but the section's ls and its retry is a guess against the section"
	[ $ok = 1 ] && { say "PASS selftest: the scoring rules hold on the made-up run"; exit 0; }
	exit 1
fi

# ---- --check --section: one section's walk, scored; no machine ------------------------------
if [ "$mode" = check ] && [ -n "$sect" ]; then
	[ -n "$work" ] && [ -f "$work/steps.tsv" ] || die "--check --section needs --work DIR holding a steps.tsv"
	sc=$(python3 -I "$HERE/score.py" "$PAGE" "$work" "$sect") || die "score.py failed"
	printf '%s\n' "$sc" | grep -E '^(step |stuck.txt)' | sed 's/^/  /'
	sv() { printf '%s\n' "$sc" | sed -n "s/^$1 //p"; }
	say "the section \"$sect\": steps $(sv steps), guesses $(sv guesses), retries $(sv retries), copied $(sv copied), files $(sv files); the commands' own time $(sv busy_s) s"
	exit 0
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
# The recorder's folder and its capture filter (header, "The recorder"): every UDP and DNS packet, the
# first packet of each TCP connection over IPv4 and IPv6 (no extension headers), ICMP echo requests.
EG_DIR=/var/log/first-egress
EG_FILTER='udp or tcp port 53 or (tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn) or (ip6 and ip6[6] == 6 and ip6[53] & 0x12 == 0x02) or icmp[icmptype] == icmp-echo or (icmp6 and ip6[40] == 128)'

# As root on the machine, with the owner's token read from its file inside the shell, so it is in
# no command line: ask 'nextgen ARGS' runs the tool against the server's directory.
ask() { on "sudo sh -c 'NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) nextgen $* --dir /var/lib/nextgen/server'"; }

if [ "$mode" = prepare ]; then
	# shellcheck disable=SC2016 # expanded on the machine
	dirty=$(on 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /usr/local/bin/runsc ~/.m /etc/systemd/system/first-egress.service /var/log/first-egress; do [ -e "$p" ] && echo "$p"; done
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
	# The recorder of outbound connections, started before anything of the run reaches the
	# machine. The filter keeps no payload of a TCP connection: SYNs only, and DNS whole.
	egress=on
	if on 'command -v tcpdump >/dev/null'; then
		on "sudo mkdir -p -m 700 $EG_DIR && sudo tee /etc/systemd/system/first-egress.service >/dev/null" <<UNIT
[Unit]
Description=measure.sh: the outbound connections of a measured run (removed by its --check)
DefaultDependencies=no
After=local-fs.target
Before=network-pre.target
Wants=network-pre.target

[Service]
ExecStart=/usr/bin/tcpdump -i any -nn -s 1500 -U -Z root -w $EG_DIR/%b.pcap "$EG_FILTER"

[Install]
WantedBy=multi-user.target
UNIT
		on 'sudo systemctl daemon-reload && sudo systemctl enable --now -q first-egress.service' || die "the recorder did not start"
		sleep 1
		on 'systemctl is-active -q first-egress.service' || die "the recorder is not running: $(on 'systemctl status --no-pager first-egress.service 2>&1 | tail -3')"
		say "the recorder of outbound connections runs on the machine (first-egress.service); --check removes it"
	else
		egress=none
		say "no tcpdump on the machine: its outbound connections will not be recorded, and 1.7 will say so"
	fi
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
		printf 'egress=%s\n' "$egress"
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
steps=${FIRST_STEPS:-1.1 1.3 1.4 1.7}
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

# 1.7: the outbound connections, from the recorder prepare started; then the recorder is removed.
if ! want 1.7; then
	say "  1.7 not run (FIRST_STEPS); the recorder is left on the machine"
elif [ "$(rv egress)" != on ]; then
	failp "1.7 the machine's outbound connections were not recorded: it had no tcpdump at prepare"
else
	# What the recorder saw, boot by boot, and the facts the rules need, read before it goes.
	# shellcheck disable=SC2016 # expanded on the machine
	on 'boot=$(cat /proc/sys/kernel/random/boot_id | tr -d -); echo "# active $(systemctl is-active first-egress.service) boot $boot"
		for f in $(sudo ls -tr '"$EG_DIR"'); do echo "# file ${f%.pcap}"; sudo tcpdump -r '"$EG_DIR"'/"$f" -nn -v -tt 2>/dev/null; done' >"$work/egress.txt"
	# shellcheck disable=SC2016 # expanded on the machine
	facts=$(on 'ip -o route show default; ip -o -6 route show default
		sed -n "s/^nameserver /resolver /p" /run/systemd/resolve/resolv.conf
		sudo sed -n "s/^SERVER_ADDRESS=/dhcp /p" /run/systemd/netif/leases/* 2>/dev/null
		timedatectl show-timesync -p ServerAddress -p ServerName -p LinkNTPServers -p SystemNTPServers -p FallbackNTPServers --value | tr " " "\n" | sed "/^$/d; s/^/time /"
		grep -rhoE "^(URIs:|deb(-src)?( \[[^]]*\])?) +[a-z]+://[^/ ]+" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | sed -E "s#.*://#archive #"')
	printf "%s\n" "$facts" >"$work/egress-facts.txt"
	on 'sudo systemctl disable --now -q first-egress.service; sudo rm -f /etc/systemd/system/first-egress.service; sudo systemctl daemon-reload; sudo rm -rf '"$EG_DIR"
	left=$(on "systemctl is-active first-egress.service 2>/dev/null; ls -d /etc/systemd/system/first-egress.service $EG_DIR 2>/dev/null; true" | grep -Evx 'inactive|unknown')
	files=$(grep -c '^# file ' "$work/egress.txt")
	cur=$(sed -n 's/^# active .* boot //p' "$work/egress.txt")
	grep -q "^# file $cur\$" "$work/egress.txt" && atboot=yes || atboot=no
	list=$(python3 -I "$HERE/egress.py" "$work/egress.txt" "$work/egress-facts.txt" "$work/getting-started.md")
	verdict=$(printf '%s
' "$list" | sed -n 's/^verdict //p')
	say "  the recorder: $files boot(s) recorded, the current boot's included: $atboot; it was $(sed -n 's/^# active \([a-z]*\) .*/\1/p' "$work/egress.txt") when read; removed from the machine: $([ -z "$left" ] && echo yes || echo "no, left: $left")"
	printf '%s
' "$list" | grep -v '^verdict ' | sed 's/^/  /'
	if [ "${verdict%%:*}" = pass ] && [ "$atboot" = yes ] && [ -z "$left" ]; then
		pass "1.7 the machine reached no identity provider and wrote no DNS record, before or after a reboot: ${verdict#pass: } (the plan's 9.7)"
	else
		failp "1.7 the machine's outbound connections: ${verdict:-not judged}; the current boot recorded: $atboot; the recorder removed: $([ -z "$left" ] && echo yes || echo no)"
	fi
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

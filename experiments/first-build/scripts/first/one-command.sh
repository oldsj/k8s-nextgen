#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015 # commands quoted to run on the machine; A && B || C on purpose
# Slice 4 of plans/first-fifteen-minutes.md, "One command, and its undoing", shown on a clean
# machine: install from the bundle, install again, remove, install again, remove --purge.
#
#   scripts/first/one-command.sh [--bundle FILE] [--work DIR] [--row FILE]
#
# FIRST_SSH, from the environment or experiments/local.env, is a command prefix that reaches a
# clean Ubuntu 24.04 machine as a user with passwordless sudo, such as "ssh -F CONFIG HOST". With
# none, every step that needs the machine prints SKIP with the reason, and the script exits 0.
# The bundle is built for the machine's architecture with bundle.sh unless --bundle is given.
# WORK (a new folder under TMPDIR unless given) keeps each command's output and the lists.
# Nothing the script prints names the machine or its address: the address reads ADDRESS.
#
# In order, on the machine:
#   the list   before anything, as root: every path on the root filesystem but the folders the
#              system and its package manager change by themselves (find's -prune list below:
#              logs, caches, apt's lists and catalogue, dpkg's and PackageKit's databases, the
#              home folders, the transient units' files), the unit files, the users and
#              groups, the installed packages, and the programs in /usr/local and on the path
#   4.3        a copy of the unpacked bundle with one byte of bin/nextgen changed: install refuses,
#              names the file, and the list is as before
#   4.2        three checks made to fail (a listener on port 80 at the address, IPv6 turned off,
#              the disk under /var/lib filled to 1 GB free): install names all three, each with a
#              fix, and the list is as before; then the three are undone
#   4.1        sudo ./nextgen/install: exit 0; the node enrolled; gateway NAME declared at the
#              machine's address and served by the node; the minutes printed; no token in what
#              it printed
#   4.4        a page declared (busybox, as the getting-started page has it) and fetched from the
#              node; install again: it proposes nothing, restarts no unit, and the instance and
#              its supervisor are the same
#   4.5        remove: the store, the tokens and the secrets root key are there, the units, the
#              binary and every instance are gone; what it leaves is printed against the list;
#              install again: the same workload object converges and the page is fetched; the
#              secrets root key is the same
#   4.6        remove --purge with the wrong name typed back changes nothing; with the right one,
#              the list is as it was before the first install: no file, unit, user, package or
#              program that install added. What the system holds at runtime (forwarding sysctls,
#              nftables tables, links, mounts) is printed beside it and not judged
#   4.7        the measurement's row before this slice (slice 1's, from docs/getting-started.md)
#              and after (--row FILE, the row.md that scripts/first/measure.sh --check writes);
#              without --row it is OPEN
# It ends with the bundle's folder taken off the machine; the machine is left as the list was.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PAGE=$ROOT/../../docs/getting-started.md
bundle="" work="" rowfile=""
while [ $# -gt 0 ]; do
	case $1 in
	--bundle) bundle=$2; shift 2 ;;
	--work) work=$2; shift 2 ;;
	--row) rowfile=$2; shift 2 ;;
	*) echo "usage: scripts/first/one-command.sh [--bundle FILE] [--work DIR] [--row FILE]" >&2; exit 1 ;;
	esac
done
say() { printf '%s\n' "$*"; }
nfail=0
pass() { say "PASS $*"; }
failp() { say "FAIL $*"; nfail=$((nfail + 1)); }

row47() {
	before=$(grep -E '^\| 8 \| 46bfec0cab79 \|' "$PAGE" | head -2)
	say "  before this slice (slice 1, from docs/getting-started.md):"
	printf '%s\n' "$before" | sed 's/^/    /'
	if [ -n "$rowfile" ] && [ -s "$rowfile" ]; then
		say "  after it:"
		sed 's/^/    /' "$rowfile"
		pass "4.7 the measurement's row: steps and minutes before this slice and after"
	else
		say "OPEN 4.7 needs the row of a measured run after this slice: scripts/first/measure.sh, then --row WORK/row.md"
	fi
}

if [ -z "${FIRST_SSH:-}" ] && [ -f "$ROOT/../local.env" ]; then
	# shellcheck disable=SC1091
	FIRST_SSH=$(. "$ROOT/../local.env" >/dev/null 2>&1; printf '%s' "${FIRST_SSH:-}")
fi
if [ -z "${FIRST_SSH:-}" ]; then
	for s in 4.1 4.2 4.3 4.4 4.5 4.6; do say "SKIP $s: FIRST_SSH is not set: a clean machine reached by ssh as a user with sudo"; done
	row47
	exit 0
fi
# shellcheck disable=SC2086 # FIRST_SSH is a command prefix
on() { $FIRST_SSH "$@"; }
[ -n "$work" ] || work=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-one-command.XXXXXX")
mkdir -p "$work" && work=$(cd "$work" && pwd)
say "work folder: $work"

# The machine must be clean, as measure.sh's prepare says it.
# shellcheck disable=SC2016 # expanded on the machine
dirty=$(on 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /usr/local/bin/runsc ~/first4; do [ -e "$p" ] && echo "$p"; done
	for c in skopeo umoci; do command -v "$c" >/dev/null && echo "$c"; done; true') || { say "FAIL the machine does not answer over FIRST_SSH"; exit 1; }
[ -z "$dirty" ] || { say "FAIL the machine is not clean; it holds: $(printf '%s' "$dirty" | tr '\n' ' ')"; exit 1; }
case $(on 'uname -m') in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) say "FAIL the machine is not amd64 or arm64"; exit 1 ;; esac
if [ -z "$bundle" ]; then
	bundle=$(bash "$HERE/bundle.sh" --arch "$arch" --out "$work" | tail -1) || { say "FAIL bundle.sh"; exit 1; }
fi
bn=$(basename "$bundle")
on 'rm -rf ~/first4 && mkdir ~/first4' && on "cat > first4/$bn" <"$bundle" && on "cd first4 && tar -xzf $bn" ||
	{ say "FAIL copying or unpacking the bundle on the machine"; exit 1; }
# The address, read here and never printed: what install should find on its own.
addr=$(on "ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
[ -n "$addr" ] || { say "FAIL the machine has no IPv4 default route"; exit 1; }
hide() { sed "s/$(printf '%s' "$addr" | sed 's/\./\\./g')/ADDRESS/g"; }
name=home node=node-1

# The list: what is on the machine, as root.
# shellcheck disable=SC2016 # run on the machine
LIST='find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp -o -path /var/log -o -path /var/cache \
	-o -path /var/lib/apt -o -path /var/lib/dpkg -o -path /var/lib/systemd -o -path /var/lib/ucf -o -path /var/lib/cloud \
	-o -path /var/lib/snapd -o -path /var/snap -o -path /snap -o -path /var/lib/man-db -o -path /var/lib/update-notifier \
	-o -path /var/lib/ubuntu-advantage -o -path /var/lib/landscape -o -path /var/lib/private -o -path /var/lib/polkit-1 \
	-o -path /var/lib/swcatalog -o -path /var/lib/PackageKit -o -path /var/crash -o -path /var/backups -o -path /home -o -path /root -o -path "/var/tmp/systemd-private-*" \) -prune -o -print | sed "s/^/file /"
systemctl list-unit-files --no-legend --no-pager | awk "\$2 != \"transient\" { print \"unit \" \$1 }"
cut -d: -f1 /etc/passwd | sed "s/^/user /"; cut -d: -f1 /etc/group | sed "s/^/group /"
dpkg-query -W -f "\${db:Status-Abbrev} \${Package}\n" | awk "\$1 == \"ii\" { print \"package \" \$2 }"
for c in nextgen runsc skopeo umoci; do p=$(command -v $c) && echo "program $p"; done; true'
RUNTIME='sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.forwarding | sed "s/^/sysctl /"; nft list tables 2>/dev/null | sed "s/^/nft /"
ip -o link show | awk -F": " "{ sub(/@.*/, \"\", \$2); print \"link \" \$2 }"; findmnt -rn -o TARGET | sed "s/^/mount /"'
snap() { on "sudo sh -c '$(printf '%s' "$LIST" | sed "s/'/'\\\\''/g")'" | LC_ALL=C sort >"$work/$1.list"; }
runtime() { on "sudo sh -c '$(printf '%s' "$RUNTIME" | sed "s/'/'\\\\''/g")'" | LC_ALL=C sort >"$work/$1.rt"; }
# What B has that A has not, and A that B has not, with a path's descendants folded into it.
diffl() {
	python3 -I - "$work/$1.list" "$work/$2.list" <<'PY'
import sys
a = set(open(sys.argv[1]).read().splitlines())
b = set(open(sys.argv[2]).read().splitlines())
for sign, s in (("+", b - a), ("-", a - b)):
    files = sorted(x[5:] for x in s if x.startswith("file "))
    top, n = [], {}
    for f in files:
        if top and f.startswith(top[-1] + "/"):
            n[top[-1]] += 1
        else:
            top.append(f)
            n[f] = 0
    for f in top:
        print("%s file %s%s" % (sign, f, " (and %d below it)" % n[f] if n[f] else ""))
    for x in sorted(y for y in s if not y.startswith("file ")):
        print("%s %s" % (sign, x))
PY
}
snap s0
runtime s0
say "the list before install: $(grep -c '^file ' "$work/s0.list") paths, $(grep -c '^package ' "$work/s0.list") packages, $(grep -c '^unit ' "$work/s0.list") unit files, $(grep -c '^user ' "$work/s0.list") users"

# ---- 4.3 one byte changed ---------------------------------------------------------------------
on 'cd first4 && rm -rf bad && mkdir bad && cp -a nextgen bad/ && printf "\001" | dd of=bad/nextgen/bin/nextgen bs=1 seek=4096 conv=notrunc status=none' &&
	on 'cd first4 && sudo ./bad/nextgen/install' >"$work/4.3.out" 2>&1
rc=$?
on 'rm -rf first4/bad'
snap s43
d=$(diffl s0 s43)
if [ "$rc" != 0 ] && grep -q "sums do not check" "$work/4.3.out" && grep -q 'bin/nextgen: FAILED' "$work/4.3.out" && [ -z "$d" ]; then
	pass "4.3 a bundle with one byte changed is refused before anything is copied (exit $rc; it names bin/nextgen; the list is as before)"
else
	failp "4.3 exit $rc; output: $(tail -2 "$work/4.3.out" | tr '\n' ' '); the list changed by: $(printf '%s' "$d" | head -5 | tr '\n' ' ')"
fi

# ---- 4.2 three checks fail ----------------------------------------------------------------------
# A listener on port 80 at the address, IPv6 off, and /var/lib filled to 1 GB free.
on "sudo setsid nohup python3 -m http.server 80 --bind $addr >/dev/null 2>&1 < /dev/null & sleep 1
	sudo sysctl -qw net.ipv6.conf.all.disable_ipv6=1
	f=\$(df -Pk /var/lib | awk 'NR == 2 { print \$4 }'); sudo fallocate -l \$(( (f - 1000000) * 1024 )) /var/lib/first4-fill" >/dev/null 2>&1
snap s42a
on 'cd first4 && sudo ./nextgen/install' >"$work/4.2.out" 2>&1
rc=$?
snap s42b
on "sudo pkill -f '[h]ttp.server 80' ; sudo sysctl -qw net.ipv6.conf.all.disable_ipv6=0; sudo rm -f /var/lib/first4-fill; sleep 2" >/dev/null 2>&1
snap s42c
d=$(diffl s42a s42b)
nm=$(grep -c '^  missing' "$work/4.2.out")
nfix=$(grep -c '^           fix: ' "$work/4.2.out")
if [ "$rc" != 0 ] && [ "$nm" = 3 ] && [ "$nfix" = 3 ] && grep -q '^  missing  IPv6' "$work/4.2.out" &&
	grep -q '^  missing  2 GB free under /var/lib' "$work/4.2.out" && grep -q '^  missing  443 and 80 free at .*80 (python3)' "$work/4.2.out" &&
	grep -q 'nothing was changed' "$work/4.2.out" && [ -z "$d" ]; then
	pass "4.2 on a machine made to fail three checks, install lists all three with their fixes and changes nothing: no package, no file, no unit"
	grep -A1 '^  missing' "$work/4.2.out" | hide | sed 's/^/  /'
else
	failp "4.2 exit $rc, $nm missing, $nfix fixes; the list changed by: $(printf '%s' "$d" | head -5 | tr '\n' ' ')"
	hide <"$work/4.2.out" | sed 's/^/  | /'
fi
d=$(diffl s0 s42c)
[ -z "$d" ] || { failp "4.2's three failures were not undone: $(printf '%s' "$d" | head -3 | tr '\n' ' ')"; exit 1; }

# ---- 4.1 install ----------------------------------------------------------------------------------
t0=$(perl -MTime::HiRes=time -e 'printf "%.1f", time')
on 'cd first4 && sudo ./nextgen/install' >"$work/4.1.out" 2>&1
rc=$?
t1=$(perl -MTime::HiRes=time -e 'printf "%.1f", time')
sess=$(on "sudo nextgen node $node --field session" 2>/dev/null)
gwaddr=$(on "sudo nextgen get gateway $name --tenant root --field address" 2>/dev/null)
served=$(on "sudo nextgen node $node" 2>/dev/null | grep -c "gateway *$name served")
# The tokens are compared on the machine, so they never leave it.
leak=$(on "sudo sh -c 'sed -n s/^NEXTGEN_TOKEN=//p /etc/nextgen/agent.env > /run/first4.tok; cat /etc/nextgen/owner.token >> /run/first4.tok'
	cat > /tmp/first4.out; sudo grep -cF -f /run/first4.tok /tmp/first4.out; sudo rm -f /run/first4.tok /tmp/first4.out" <"$work/4.1.out")
done_line=$(grep '^install: done in ' "$work/4.1.out")
if [ "$rc" = 0 ] && [ -n "$sess" ] && [ "$gwaddr" = "$addr" ] && [ "$served" = 1 ] && [ -n "$done_line" ] && [ "${leak:-x}" = 0 ]; then
	pass "4.1 on the clean machine, sudo ./nextgen/install ends with the node enrolled and a gateway declared at the machine's address; the minutes are printed"
	say "  $done_line"
	say "  by this computer's clock, over ssh: $(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }') s; no token in its $(wc -l <"$work/4.1.out" | tr -d ' ') lines"
else
	failp "4.1 exit $rc; session: ${sess:-none}; gateway at the address: $([ "$gwaddr" = "$addr" ] && echo yes || echo "no (${gwaddr:-none})" | hide); served: $served; token lines in the output: ${leak:-?}; done line: ${done_line:-none}"
	hide <"$work/4.1.out" | tail -20 | sed 's/^/  | /'
fi

# ---- 4.4 install again ----------------------------------------------------------------------------
cat >"$work/page.ts" <<'EOF'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
EOF
on 'cat > first4/page.ts' <"$work/page.ts"
on "cd first4 && sudo nextgen apply -f page.ts --tenant $name" >"$work/apply.out" 2>&1
fetch() { # fetch: the page's state, then its body from the node, waiting up to 2 minutes
	local st="" a="" b=""
	# After a remove the stored outcome still reads converged while the new instance starts,
	# so the fetch is waited for too.
	for _ in $(seq 60); do
		st=$(on "sudo nextgen view workload page --tenant $name --field outcome.state" 2>/dev/null)
		a=$(on "sudo nextgen view workload page --tenant $name --field address" 2>/dev/null)
		b=""
		[ "$st" = converged ] && [ -n "$a" ] && b=$(on "curl -fsS -m 5 'http://[$a]:8080/'" 2>/dev/null)
		[ -n "$b" ] && break
		sleep 2
	done
	printf '%s|%s' "$st" "$b"
}
state() { # the instance, its supervisor processes, and when each unit last started
	on "sudo nextgen view workload page --tenant $name --field instance.id; sudo nextgen view workload page --tenant $name --field instance.generation
		pgrep -f '[n]extgen supervise ' | sort | tr '\n' ' '; echo
		for u in nextgen-server nextgen-agent nextgen-gateway nextgen-drain; do systemctl show -p ActiveEnterTimestampMonotonic --value \$u.service; done" 2>/dev/null
}
f=$(fetch)
wid=$(on "sudo nextgen get workload page --tenant $name --field id" 2>/dev/null)
if [ "${f#*|}" != hello ]; then
	failp "4.4 the page did not come up before the second install: ${f%%|*}, body ${f#*|}"
else
	before=$(state)
	on 'cd first4 && sudo ./nextgen/install' >"$work/4.4.out" 2>&1
	rc=$?
	after=$(state)
	if [ "$rc" = 0 ] && grep -q 'nothing is proposed' "$work/4.4.out" && ! grep -q 'committed at index' "$work/4.4.out" &&
		grep -q 'nothing restarted' "$work/4.4.out" && [ -n "$(printf '%s' "$before" | head -1)" ] && [ "$before" = "$after" ]; then
		pass "4.4 a second install proposes nothing and restarts no instance (the same instance, generation, supervisor and unit start times)"
		say "  $(grep '^install: done in ' "$work/4.4.out")"
	else
		failp "4.4 exit $rc; before: $(printf '%s' "$before" | tr '\n' ' '); after: $(printf '%s' "$after" | tr '\n' ' ')"
		hide <"$work/4.4.out" | tail -8 | sed 's/^/  | /'
	fi
fi

# ---- 4.5 remove, then install again ----------------------------------------------------------------
key0=$(on 'sudo sha256sum /etc/nextgen/secrets.key' | cut -d' ' -f1)
on 'cd first4 && sudo ./nextgen/install remove' >"$work/4.5a.out" 2>&1
rc=$?
kept=$(on 'for p in /var/lib/nextgen/server /etc/nextgen/secrets.key /etc/nextgen/owner.token /etc/nextgen/tokens; do sudo test -e $p && echo $p; done' | wc -l | tr -d ' ')
gone=$(on 'for p in /usr/local/bin/nextgen /etc/systemd/system/nextgen-agent.service; do test -e $p && echo $p; done; pgrep -f "[n]extgen (supervise|server|agent|gateway)"; sudo runsc --root /run/nextgen/runsc list -quiet 2>/dev/null; true')
snap s45
runtime s45
say "  what remove leaves, against the list before install:"
diffl s0 s45 | grep '^+' | awk '/^\+ file \/usr\/share\/(man|doc)\// { n++; next } { print "    " $0 } END { if (n) print "    + " n " manual and documentation files under /usr/share/man and /usr/share/doc" }'
on 'cd first4 && sudo ./nextgen/install' >"$work/4.5b.out" 2>&1
rc2=$?
f=$(fetch)
wid2=$(on "sudo nextgen get workload page --tenant $name --field id" 2>/dev/null)
key1=$(on 'sudo sha256sum /etc/nextgen/secrets.key' | cut -d' ' -f1)
if [ "$rc" = 0 ] && [ "$kept" = 4 ] && [ -z "$gone" ] && [ "$rc2" = 0 ] && [ "${f#*|}" = hello ] && [ -n "$wid" ] && [ "$wid" = "$wid2" ] && [ "$key0" = "$key1" ]; then
	pass "4.5 remove leaves the store and the key; a second install serves what was declared (workload page, the same object, converged and fetched; the same secrets root key)"
else
	failp "4.5 remove exit $rc, kept $kept of 4, left running or installed: $(printf '%s' "$gone" | tr '\n' ' '); install exit $rc2; page ${f%%|*} ${f#*|}; the same workload: $([ "$wid" = "$wid2" ] && echo yes || echo no); the same key: $([ "$key0" = "$key1" ] && echo yes || echo no)"
	hide <"$work/4.5b.out" | tail -8 | sed 's/^/  | /'
fi

# ---- 4.6 remove --purge ----------------------------------------------------------------------------
on 'cd first4 && printf "nothome\n" | sudo ./nextgen/install remove --purge' >"$work/4.6a.out" 2>&1
rc=$?
still=$(on 'test -x /usr/local/bin/nextgen && systemctl is-active --quiet nextgen-server && echo yes')
on "cd first4 && printf '$name\n' | sudo ./nextgen/install remove --purge" >"$work/4.6b.out" 2>&1
rc2=$?
snap s46
runtime s46
d=$(diffl s0 s46)
if [ "$rc" != 0 ] && [ "$still" = yes ] && grep -q 'nothing was changed' "$work/4.6a.out" && [ "$rc2" = 0 ] && [ -z "$d" ]; then
	pass "4.6 remove --purge leaves no file, unit, user, package or program that install added, checked against a list taken before the first install"
	say "  ($(grep -c . "$work/s0.list") lines in the list; the wrong name typed back changed nothing)"
	say "  $(grep '^removed the packages' "$work/4.6b.out")"
else
	failp "4.6 the wrong name: exit $rc, still installed: ${still:-no}; the right name: exit $rc2; against the list before install:"
	printf '%s\n' "$d" | head -30 | sed 's/^/    /'
fi
rt=$(diff "$work/s0.rt" "$work/s46.rt" | grep '^[<>]' | hide)
say "  at runtime, beside the list and not judged: ${rt:-the same as before install}" | head -12

on 'rm -rf ~/first4'
row47
[ "$nfail" = 0 ] || { say "FAILED: $nfail"; exit 1; }
say "PASS one-command: slice 4's steps hold on this machine"

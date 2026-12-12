#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2015 # commands quoted to run on the machine; A && B || C on purpose
# first-join.sh: slices 3 to 8 of plans/first-fifteen-minutes.md joined on one clean machine, as
# docs/getting-started.md walks them ("Build log: the join"). One install, the page of decision
# 12 applied with one command, a stranger refused, a browser admitted, a second person admitted
# and taken away, a reboot, and remove --purge.
#
#   scripts/first-join.sh [--bundle FILE] [--work DIR]
#
# FIRST_SSH, from the environment or experiments/local.env, is a command prefix that reaches a
# clean Ubuntu 24.04 machine as a user with passwordless sudo, such as "ssh -F CONFIG HOST". With
# none, every step prints SKIP with the reason and the script exits 0. The bundle is built for
# the machine's architecture with scripts/first/bundle.sh unless --bundle is given. WORK (a new
# folder under TMPDIR unless given) keeps each command's output. Nothing the script prints
# names the machine or its address: the address reads ADDRESS. No token is on a command line:
# the owner's is read by `sudo nextgen` from its file, the second person's from a credential
# file named by NEXTGEN_CREDENTIAL.
#
# On the machine, in ~/first-join, as the user FIRST_SSH logs in as:
#   the list  before anything, as root: one-command.sh's list (files outside the home folders,
#             unit files, users, groups, packages, programs)
#   J.1       sudo ./nextgen/install, then page.ts (two objects, seven lines, no who) and
#             `sudo nextgen apply -f page.ts` at a terminal (script(1) gives it one), with no
#             --tenant: apply exits 0 and ends "converged"; the route's plan printed its curl line
#             and its hosts line. From here every request is made with what those two lines say,
#             as printed: the curl line's options and URL, and a --resolve for each name of the
#             hosts line at its address (as a device with that hosts file finds the names)
#   J.2       `sudo nextgen authority root > root.pem`; a page load with no cookie (Accept:
#             text/html), resolved by the hosts line, is redirected (302) to
#             https://sign-in.NAME.internal/.nextgen/sign-in/code, which answers 200 with a code;
#             the curl line as printed, not a page load, gets 401 with no Location
#   J.3       `sudo nextgen sign-in admit CODE`, answered y; the same cookie file, with the curl
#             line and the page-load options its plan names, gets the page, its certificate
#             checked against root.pem; every hop a browser makes, from the first request to the
#             page, is printed with its status
#   J.4       a second person's token, with a credential file (`token add --role reader --out`);
#             their own cookie file shows a code, they admit it, the code page's next load goes
#             on to the page; their token is removed: their cookie file gets 401, the first
#             still gets the page
#   J.5       sudo systemctl reboot (as measure.sh does; the page says sudo reboot); then the
#             first cookie file gets the page with no command but the fetch; the seconds from
#             the reboot command are printed
#   J.6       remove --purge, the name typed back: the list is as it was before install
# It ends with ~/first-join taken off the machine.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
bundle="" work=""
while [ $# -gt 0 ]; do
	case $1 in
	--bundle) bundle=$2; shift 2 ;;
	--work) work=$2; shift 2 ;;
	*) echo "usage: scripts/first-join.sh [--bundle FILE] [--work DIR]" >&2; exit 1 ;;
	esac
done
say() { printf '%s\n' "$*"; }
nfail=0
pass() { say "PASS $*"; }
failp() { say "FAIL $*"; nfail=$((nfail + 1)); }

if [ -z "${FIRST_SSH:-}" ] && [ -f "$ROOT/../local.env" ]; then
	# shellcheck disable=SC1091
	FIRST_SSH=$(. "$ROOT/../local.env" >/dev/null 2>&1; printf '%s' "${FIRST_SSH:-}")
fi
if [ -z "${FIRST_SSH:-}" ]; then
	for s in J.1 J.2 J.3 J.4 J.5 J.6; do say "SKIP $s: FIRST_SSH is not set: a clean machine reached by ssh as a user with sudo"; done
	exit 0
fi
# shellcheck disable=SC2086 # FIRST_SSH is a command prefix
on() { $FIRST_SSH "$@"; }
[ -n "$work" ] || work=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-first-join.XXXXXX")
mkdir -p "$work" && work=$(cd "$work" && pwd)
say "work folder: $work"
name=home
host=page.$name.internal sih=sign-in.$name.internal

dirty=$(on 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /usr/local/bin/runsc ~/first-join; do [ -e "$p" ] && echo "$p"; done
	for c in skopeo umoci; do command -v "$c" >/dev/null && echo "$c"; done; true') || { say "FAIL the machine does not answer over FIRST_SSH"; exit 1; }
[ -z "$dirty" ] || { say "FAIL the machine is not clean; it holds: $(printf '%s' "$dirty" | tr '\n' ' ')"; exit 1; }
case $(on 'uname -m') in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) say "FAIL the machine is not amd64 or arm64"; exit 1 ;; esac
if [ -z "$bundle" ]; then
	bundle=$(bash "$HERE/first/bundle.sh" --arch "$arch" --out "$work" | tail -1) || { say "FAIL bundle.sh"; exit 1; }
fi
bn=$(basename "$bundle")
on 'mkdir ~/first-join' && on "cat > first-join/$bn" <"$bundle" && on "cd first-join && tar -xzf $bn" ||
	{ say "FAIL copying or unpacking the bundle on the machine"; exit 1; }
addr=$(on "ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
[ -n "$addr" ] || { say "FAIL the machine has no IPv4 default route"; exit 1; }
hide() { sed "s/$(printf '%s' "$addr" | sed 's/\./\\./g')/ADDRESS/g"; }

# The list, as one-command.sh takes it.
LIST='find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp -o -path /var/log -o -path /var/cache \
	-o -path /var/lib/apt -o -path /var/lib/dpkg -o -path /var/lib/systemd -o -path /var/lib/ucf -o -path /var/lib/cloud \
	-o -path /var/lib/snapd -o -path /var/snap -o -path /snap -o -path /var/lib/man-db -o -path /var/lib/update-notifier \
	-o -path /var/lib/ubuntu-advantage -o -path /var/lib/landscape -o -path /var/lib/private -o -path /var/lib/polkit-1 \
	-o -path /var/lib/swcatalog -o -path /var/lib/PackageKit -o -path /var/crash -o -path /var/backups -o -path /home -o -path /root -o -path "/var/tmp/systemd-private-*" \) -prune -o -print | sed "s/^/file /"
systemctl list-unit-files --no-legend --no-pager | awk "\$2 != \"transient\" { print \"unit \" \$1 }"
cut -d: -f1 /etc/passwd | sed "s/^/user /"; cut -d: -f1 /etc/group | sed "s/^/group /"
dpkg-query -W -f "\${db:Status-Abbrev} \${Package}\n" | awk "\$1 == \"ii\" { print \"package \" \$2 }"
for c in nextgen runsc skopeo umoci; do p=$(command -v $c) && echo "program $p"; done; true'
snap() { on "sudo sh -c '$(printf '%s' "$LIST" | sed "s/'/'\\\\''/g")'" | LC_ALL=C sort >"$work/$1.list"; }
snap s0
say "the list before install: $(grep -c '^file ' "$work/s0.list") paths, $(grep -c '^package ' "$work/s0.list") packages, $(grep -c '^unit ' "$work/s0.list") unit files"

# ---- J.1 one install, the page applied with one command ----------------------------------------
on 'cd first-join && sudo ./nextgen/install' >"$work/install.out" 2>&1
rc_install=$?
cat >"$work/page.ts" <<EOF
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
export const front = route("page", { host: "$host", to: page, port: 8080, certificate: "cluster" });
EOF
on 'cat > first-join/page.ts' <"$work/page.ts"
# At a terminal, as a person runs it: script(1) gives apply one, so it waits (slice 8).
on 'cd first-join && script -qefc "sudo nextgen apply -f page.ts" /dev/null' 2>&1 | tr -d '\r' >"$work/apply.out"
rc_apply=${PIPESTATUS[0]}
curlline=$(grep -m1 -- '--cacert root.pem --resolve' "$work/apply.out" | sed 's/^ *//')
hostsline=$(grep -A1 'hosts file holds this line' "$work/apply.out" | tail -1 | sed 's/^ *//')
objects=$(grep -c '^export const' "$work/page.ts")
lines=$(grep -c . "$work/page.ts")
if [ "$rc_install" = 0 ] && [ "$rc_apply" = 0 ] && grep -q '^converged' "$work/apply.out" && [ -n "$curlline" ] && [ -n "$hostsline" ] &&
	[ "$objects" = 2 ] && [ "$lines" = 7 ] && ! grep -q 'who' "$work/page.ts" && grep -q "domain $name" "$work/install.out"; then
	pass "J.1 after one install, the page of decision 12 ($objects objects, $lines lines, no who) applied with one command ends converged"
	say "  $(grep '^install: done in ' "$work/install.out")"
	grep -E '^(  )?(\+|~) (domain|gateway|tenant|workload|route) ' "$work/install.out" "$work/apply.out" | sed 's/^[^:]*:/  /' | hide | sort -u
	grep -E 'members|who:|admitted|sign in' "$work/apply.out" | head -4 | hide | sed 's/^ */  plan: /'
	say "  the curl line: $(printf '%s' "$curlline" | hide)"
	say "  the hosts line: $(printf '%s' "$hostsline" | hide)"
	grep -m1 'a page load is sent' "$work/apply.out" | hide | sed 's/^ */  plan: /'
	say "  $(grep '^converged' "$work/apply.out" | head -1)"
else
	failp "J.1 install exit $rc_install, apply exit $rc_apply; curl line: ${curlline:-none}; hosts line: ${hostsline:-none}; objects $objects, lines $lines"
	{ tail -12 "$work/install.out"; say "--- apply:"; tail -30 "$work/apply.out"; } | hide | sed 's/^/  | /'
	say "the rest needs the page; stopping. The machine is left as it is: delete it, or run remove --purge by hand"
	exit 1
fi

# The printed lines, as printed. The curl line is its options (cbase) and its URL (curlurl):
# each request below adds its own options before the URL. The hosts line is an address and
# names: a device with that line in its hosts file finds those names, and nothing else, so a
# page load gets one --resolve for each (hres), and none of its own.
cbase=${curlline% *} curlurl=${curlline##* }
read -r haddr hnames <<<"$hostsline"
case $haddr in *:*) haddr="[$haddr]" ;; esac
hres=""
for n in $hnames; do hres="$hres --resolve $n:443:$haddr"; done

# hop.sh JAR URL: one page load as a browser makes it, hop by hop, finding names by the hosts
# line only. Each hop's status and URL (a query shown by its length only), the cookies it sets;
# the last body in last.html, the last URL in last.url.
on "cat > first-join/hop.sh" <<EOF
#!/bin/bash
jar=\$1 url=\$2 n=0
while :; do
	r=\$(curl -sS -o last.html -D last.hdr -w '%{http_code} %{redirect_url}' --cacert root.pem \\
		$hres -b "\$jar" -c "\$jar" -H 'Accept: text/html' "\$url") || { echo "hop \$n: curl failed for \${url%%\\?*}"; exit 1; }
	code=\${r%% *} next=\${r#* }
	q=\${url#*\\?}; [ "\$q" = "\$url" ] && show=\$url || show="\${url%%\\?*}?(a query of \${#q} characters)"
	set=\$(tr -d '\\r' < last.hdr | sed -n 's/^[Ss]et-[Cc]ookie: \\([^=]*\\)=.*/\\1/p' | tr '\\n' ' ')
	printf '%s\\n' "\$url" > last.url
	echo "hop \$n: \$code \$show\${set:+ (sets: \$set)}"
	case \$code in 3??) [ -n "\$next" ] || break; url=\$next ;; *) break ;; esac
	n=\$((n + 1)); [ \$n -lt 10 ] || break
done
EOF

# ---- J.2 a stranger: redirected to the code page, or 401 -----------------------------------------
on 'cd first-join && sudo nextgen authority root > root.pem' 2>"$work/root.err"
rc_root=$?
stranger=$(on "cd first-join && $cbase -sS -o stranger.body -D stranger.hdr -w '%{http_code}' $curlurl" 2>&1)
loc=$(on 'cd first-join && tr -d "\r" < stranger.hdr | sed -n "s/^[Ll]ocation: //p"')
sbody=$(on 'cd first-join && cat stranger.body')
on "cd first-join && rm -f a.jar && bash hop.sh a.jar https://$host/" >"$work/j2.hops" 2>&1
code1=$(on 'cd first-join && sed -n "s/.*<strong id=\"code\">\([A-Z0-9]*\)<\/strong>.*/\1/p" last.html | head -1')
if [ "$rc_root" = 0 ] && [ "$stranger" = 401 ] && [ -z "$loc" ] && grep -q "^hop 0: 302 https://$host/" "$work/j2.hops" &&
	grep -q "^hop 1: 200 https://$sih/.nextgen/sign-in/code" "$work/j2.hops" && [ "${#code1}" = 8 ]; then
	pass "J.2 a request for the page with no cookie is redirected to the code page and a request that is not a page load gets 401"
	say "  authority root: $(head -1 "$work/root.err")"
	say "  not a page load: 401, no Location, body: $(printf '%s' "$sbody" | head -2 | tr '\n' ' ')"
	sed 's/^/  page load: /' "$work/j2.hops"
	say "  the code page shows a code of ${#code1} characters"
else
	failp "J.2 authority root exit $rc_root; not a page load: $stranger, Location '${loc}'; hops: $(tr '\n' ' ' <"$work/j2.hops"); code '${code1}'"
fi

# ---- J.3 admit, then the page --------------------------------------------------------------------
on "printf 'y\n' | sudo nextgen sign-in admit $code1" >"$work/admit1.out" 2>&1
rc_admit=$?
# The page's own line, as a person types it again after admit: the curl line as printed, with
# the page-load options its plan names (-H 'Accept: text/html', a cookie file, -L) and -s.
pagecmd="curl -s ${cbase#curl } -H 'Accept: text/html' -b a.jar -c a.jar -L $curlurl"
# Run with -v added, so that each hop's request and status are kept beside the body.
body3=$(on "cd first-join && $pagecmd -v 2>j3.trace")
on 'cd first-join && tr -d "\r" < j3.trace' | awk '
	/^> (GET|POST) / { path = $3; sub(/\?.*/, "?(a query)", path) }
	/^> Host: / { h = $3 }
	/^< HTTP\// { st = $3 }
	/^< [Ss]et-[Cc]ookie: / { c = $3; sub(/=.*/, "", c); sets = sets c " " }
	/^<[ \t]*$/ && st != "" { printf "hop %d: %s https://%s%s%s\n", n++, st, h, path, (sets != "" ? " (sets: " sets ")" : ""); st = ""; sets = "" }' >"$work/j3.hops"
if [ "$rc_admit" = 0 ] && [ "$body3" = hello ]; then
	pass "J.3 after nextgen sign-in admit CODE with the installed credential, the same cookie file gets the page, over HTTPS checked against nextgen authority root"
	sed 's/^/  admit: /' "$work/admit1.out" | grep -v '^  admit: $' | hide
	sed 's/^/  the page'"'"'s line again: /' "$work/j3.hops"
else
	failp "J.3 admit exit $rc_admit: $(tr '\n' ' ' <"$work/admit1.out"); the page's line printed: $(printf '%s' "$body3" | head -3 | tr '\n' ' ')"
fi

# ---- J.4 a second person, admitted and taken away -------------------------------------------------
on 'cd first-join && sudo nextgen token add --file /etc/nextgen/tokens --person second --role reader --out second.cred' >"$work/token.out" 2>&1
rc_tok=$?
ok=""
for _ in $(seq 50); do
	on 'cd first-join && NEXTGEN_CREDENTIAL=second.cred nextgen status --field last' >/dev/null 2>&1 && ok=1 && break
	sleep 0.2
done
on "cd first-join && rm -f b.jar && bash hop.sh b.jar https://$host/" >"$work/j4a.hops" 2>&1
code2=$(on 'cd first-join && sed -n "s/.*<strong id=\"code\">\([A-Z0-9]*\)<\/strong>.*/\1/p" last.html | head -1')
on "cd first-join && NEXTGEN_CREDENTIAL=second.cred nextgen sign-in admit $code2 --yes" >"$work/admit2.out" 2>&1
rc_admit2=$?
# The code page loads itself again (its meta refresh), as a browser does: from its own URL.
on 'cd first-join && bash hop.sh b.jar "$(cat last.url)"' >"$work/j4b.hops" 2>&1
body4=$(on 'cd first-join && cat last.html' 2>&1)
on 'cd first-join && sudo nextgen token remove --file /etc/nextgen/tokens --person second' >"$work/tokrm.out" 2>&1
rc_rm=$?
t0=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
gone="" b401=""
for _ in $(seq 60); do
	b401=$(on "cd first-join && $cbase -s -o /dev/null -w '%{http_code}' -b b.jar $curlurl" 2>/dev/null)
	[ "$b401" = 401 ] && gone=$(perl -MTime::HiRes=time -e "printf '%.1f', time - $t0") && break
	sleep 0.25
done
a_still=$(on "cd first-join && $pagecmd" 2>&1)
if [ "$rc_tok" = 0 ] && [ -n "$ok" ] && [ "${#code2}" = 8 ] && [ "$code2" != "$code1" ] && [ "$rc_admit2" = 0 ] && [ "$body4" = hello ] &&
	[ "$rc_rm" = 0 ] && [ "$b401" = 401 ] && [ "$a_still" = hello ]; then
	pass "J.4 a second person's token is added, they admit a second cookie file, their token is removed, and their cookie file gets 401 while the first still gets the page"
	sed 's/^/  admit (second): /' "$work/admit2.out" | grep -v ': $' | hide
	sed 's/^/  their page load: /' "$work/j4a.hops"
	sed 's/^/  the code page reloads: /' "$work/j4b.hops"
	say "  their cookie file got the page before the removal, and 401 ${gone} s after token remove returned (by this computer's clock, over ssh)"
else
	failp "J.4 token add exit $rc_tok, taken: ${ok:-no}; code '${code2}' (the first '${code1}'); admit exit $rc_admit2: $(tr '\n' ' ' <"$work/admit2.out"); page before removal: $(printf '%s' "$body4" | head -2 | tr '\n' ' '); remove exit $rc_rm; after: ${b401}; the first: $(printf '%s' "$a_still" | head -2 | tr '\n' ' ')"
fi

# ---- J.5 a reboot ----------------------------------------------------------------------------------
t0=$(perl -MTime::HiRes=time -e 'printf "%.1f", time')
on 'sudo systemctl reboot' >/dev/null 2>&1
sleep 5
body5="" tries=0
for _ in $(seq 120); do
	tries=$((tries + 1))
	body5=$(on "cd first-join && $pagecmd" 2>/dev/null) && [ "$body5" = hello ] && break
	sleep 2
done
t1=$(perl -MTime::HiRes=time -e 'printf "%.1f", time')
uptime_s=$(on 'cut -d" " -f1 /proc/uptime' 2>/dev/null)
if [ "$body5" = hello ]; then
	pass "J.5 after a reboot the first cookie file gets the page with no command but the fetch"
	say "  $(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.0f", b - a }') s from the reboot command to the page, by this computer's clock; the machine's uptime then ${uptime_s} s; $tries fetches"
else
	failp "J.5 the first cookie file after the reboot: $(printf '%s' "$body5" | head -3 | tr '\n' ' ')"
	on 'sudo journalctl -b -u nextgen-gateway -u nextgen-agent --no-pager | tail -20' 2>&1 | hide | sed 's/^/  | /'
fi

# ---- J.6 remove --purge ------------------------------------------------------------------------------
on "cd first-join && printf '$name\n' | sudo ./nextgen/install remove --purge" >"$work/purge.out" 2>&1
rc=$?
snap s6
d=$(python3 -I - "$work/s0.list" "$work/s6.list" <<'PY'
import sys
a = set(open(sys.argv[1]).read().splitlines())
b = set(open(sys.argv[2]).read().splitlines())
for sign, s in (("+", b - a), ("-", a - b)):
    for x in sorted(s):
        print(sign, x)
PY
)
if [ "$rc" = 0 ] && [ -z "$d" ]; then
	pass "J.6 remove --purge leaves the machine as the list taken before install"
	say "  ($(grep -c . "$work/s0.list") lines in the list) $(grep '^removed the packages' "$work/purge.out")"
else
	failp "J.6 remove --purge exit $rc; against the list before install:"
	printf '%s\n' "$d" | head -30 | sed 's/^/    /'
fi

on 'rm -rf ~/first-join'
[ "$nfail" = 0 ] || { say "FAILED: $nfail"; exit 1; }
say "PASS first-join: slices 3 to 8 hold together on this machine"

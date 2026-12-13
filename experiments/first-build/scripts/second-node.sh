#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# second-node.sh: release 12's slice D, the demonstration of two nodes (plans/release-12.md, "The
# demonstration: scripts/second-node.sh"), and the figures of slice M from the same run.
#
#   scripts/second-node.sh
#   SECOND_NODE_BREAK=1 scripts/second-node.sh    the plan's break: the path's device on the second
#                                                 machine set down by hand before 3.1, put back after
#
# It needs two fresh machines: SECOND_NODE_A_SSH and SECOND_NODE_B_SSH, two ssh hosts;
# SECOND_NODE_SSH_CONFIG, if set, the ssh configuration file for them; and SECOND_NODE_START_A and
# SECOND_NODE_START_B, each a command run on this computer that switches that machine on once it is
# off (5.4, 6.2). Each comes from the environment or from experiments/local.env, and none is
# printed: every address, host name and key is masked in what is printed. Each machine is a fresh
# Ubuntu 24.04 (amd64) with passwordless sudo, tcpdump, the network to fetch packages and one image,
# nothing of nextgen on it, and the two reach each other directly over IPv4 on TCP 7643 and UDP
# 51820. Without the four, the script prints SKIP and exits 0.
#
# What it does, in order. The first machine (A) is taken through docs/getting-started.md as far as
# the page (steps 1 to 3: the install, page.ts applied with --wait, root.pem and page.curl). The
# commands of the page's section on a second machine are typed through scripts/first/m into a work
# folder, as the measurement types them, so that 7.1 can score them; every other command is the
# script's own. The placement rule (least declared memory placed, ties by name) puts each workload
# where its step needs it: the memories below are chosen for that, and each placement is checked.
#   1.1  install node node-2 on A (through m): one new file in the user's folder, wireguard-tools
#        installed, and the summary's lines on what a second machine is not and on the baseline
#   1.2  the bundle and node-2.cred copied to B (the script's, timed, as the measurement copies the
#        bundle); unpacked and install --join (through m); nextgen node node-2 shows the key B's
#        path.key holds and B's address with the path's port
#   2.1  rn (cut_off replace-now, 128Mi, a public route) runs on node-2, and apply --wait says so
#   2.2  st (says nothing, 128Mi, a public route) runs on node-2; its plan lists cut_off "stay"
#   3.1  rn answers at its name through the gateway on A, checked against the cluster's root
#   3.2  a capture on A between the machines during twenty fetches of rn and st: only TCP 7643 and
#        UDP between the two 51820s; the pages' marker in none of it
#   4.1  tenant b; srv (home) and bsrv (b) on node-1, cli (home, calls srv and st), other (home, no
#        call) and bcli (b, calls bsrv) on node-2: cli reaches srv and bcli reaches bsrv by name; st
#        and other (home, no call to srv) and bcli reach neither srv nor bsrv by IPv6 address, nor
#        cli bsrv
#   4.2  both agents stopped; each check alone, the other two opened by hand, by its counter:
#        node-1's drop_in (st -> srv), node-2's drop_out (st -> srv), node-1's WireGuard (other ->
#        srv, other in no allowed address of node-1); the agents started again: both tables hold
#        their drop rules again, with no apply by hand
#   4.3  scripts/two-tenants.sh with scripts/two-tenants.d/75-othernode.sh only, on these two
#        machines: its N3.1 (the row net.othernode), N3.2 and N3.3
#   M    slice M's figures (second-node.md, "M. The measurements"): a call's latency and one
#        stream's throughput, local (cli -> st, both on node-2) against across (cli -> srv); the
#        CPU of both machines during each stream; each agent's memory before and after its path
#   5.1  what-if node node-2 silent: rn restarts on node-1, reason lost; st stays
#   5.2  B switched off from inside (sudo poweroff): rn answers again from node-1 within the bound,
#        the seconds printed with the pull apart; st does not answer, and its R0117 names node-2 and
#        the line cut_off: replace-now
#   5.3  what was decided is what 5.1 predicted: rn's generation and node, and every workload that
#        stayed
#   5.4  B switched on: node-2 rejoins on a new boot; B runs no copy of rn; st answers from node-2
#   5.5  r3 (replace-now, calls srv, a public route) on node-2; the machines cut off from each
#        other for 60 s by a table on B that drops A's address both ways: r3 is placed again on
#        node-1 while B's copy runs; after the cut B is sent no copy and stops it within the bound,
#        one execution is left, and a capture on A's path device holds no packet from r3's address
#   6.1  A rebooted (sudo reboot): rn, st and r3 answer through the gateway, the page answers on its
#        node, with no command; every workload's node and generation as before; where each runs
#   6.2  A switched off: from B nothing answers at A's gateway; A is then switched on again
#   7.1  the section's commands typed through m, scored by scripts/first/score.py against the
#        section of docs/getting-started.md: steps, guesses and minutes against eight, twelve and
#        none. The section's removal commands are among them. This is the script's mechanical walk,
#        not a fresh agent's
#   7.2  install remove on B, token remove and node remove on A (through m), install remove --purge
#        on A: neither machine holds anything the script or install made
#
# A step that fails prints FAIL and the script goes on where it can, so that a break shows every
# step it breaks; it exits 1 if any failed. Its work folder on each machine is /var/tmp/nextgen-second
# and the user's home folder (the bundle, node-2.cred, page.ts, root.pem, page.curl, ~/.m), all
# removed at 7.2. It switches each machine off once and on once, reboots A once, and never creates
# or deletes a machine. On this computer: a work folder under TMPDIR, removed after a pass.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
say() { printf '%s\n' "$*"; }
STEP=setup FAILED=0 DONE=0
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/second-node.XXXXXX")
MASK="s/^\$//"
# mk VALUE NAME: VALUE written NAME in everything printed (a value that is empty adds nothing)
mk() { [ -n "$1" ] && MASK="$MASK; s|$1|$2|g"; return 0; }
mask() { sed -e "$MASK"; }
step() { STEP=$1; say ""; say "== $1"; }
die() {
	say "FAIL in \"$STEP\": $*" | mask >&2
	say "work folder kept: $WORK" >&2
	exit 1
}
pass() { say "PASS $*" | mask; }
bad() { say "FAIL $*" | mask; FAILED=1; }
note() { say "  $*" | mask; }
CLEAN=""
# shellcheck disable=SC2329 # run by the trap
cleanup() {
	[ -n "$CLEAN" ] && [ -z "${NODE_KEEP:-}" ] && eval "$CLEAN"
	[ "$FAILED" = 0 ] && [ "$DONE" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 1' INT TERM

if [ -f "$ROOT/../local.env" ]; then
	for v in SECOND_NODE_A_SSH SECOND_NODE_B_SSH SECOND_NODE_SSH_CONFIG SECOND_NODE_START_A SECOND_NODE_START_B; do
		eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
	done
fi
if [ -z "${SECOND_NODE_A_SSH:-}" ] || [ -z "${SECOND_NODE_B_SSH:-}" ] || [ -z "${SECOND_NODE_START_A:-}" ] || [ -z "${SECOND_NODE_START_B:-}" ]; then
	say "SKIP 1.1 to 7.2: SECOND_NODE_A_SSH, SECOND_NODE_B_SSH, SECOND_NODE_START_A and SECOND_NODE_START_B are not all set: no machines"
	rm -rf "$WORK"
	exit 0
fi
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
[ -n "${SECOND_NODE_SSH_CONFIG:-}" ] && SSHO=(-F "$SECOND_NODE_SSH_CONFIG" "${SSHO[@]}")
# shellcheck disable=SC2029 # the commands are this script's, expanded here on purpose
sshA() { ssh "${SSHO[@]}" "$SECOND_NODE_A_SSH" "$@"; }
# shellcheck disable=SC2029
sshB() { ssh "${SSHO[@]}" "$SECOND_NODE_B_SSH" "$@"; }
NWD=/var/tmp/nextgen-second # the script's work folder on each machine
wA() { sshA "sudo -n bash $NWD/dlib.sh $(printf '%q ' "$@")"; }
wB() { sshB "sudo -n bash $NWD/dlib.sh $(printf '%q ' "$@")"; }
nx() { sshA "sudo -n nextgen $(printf '%q ' "$@")"; } # the command-line tool on A, as root (the owner)
vf() { nx view workload "$2" --tenant "$1" --field "$3" 2>/dev/null; }
eid() { printf '%s-%010d' "$(vf "$1" "$2" instance.id)" "$(vf "$1" "$2" instance.generation)"; }
now() { perl -MTime::HiRes=time -e 'printf "%.1f\n", time'; }
# power_on M: the command that switches machine M on, tried again while the machine is still going
# off; then until it answers over ssh
power_on() {
	local i=0 c
	eval "c=\$SECOND_NODE_START_$1"
	until eval "$c" >"$WORK/start-$1.out" 2>&1; do
		i=$((i + 1))
		[ $i -lt 12 ] || die "switching $1 on: $(tail -3 "$WORK/start-$1.out" | mask)"
		sleep 10
	done
	local end=$((SECONDS + 300))
	until "w$1" boot >/dev/null 2>&1; do [ $SECONDS -lt $end ] || die "$1 does not answer over ssh 300 s after it was switched on"; sleep 3; done
}
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.0f", b - a }'; }

# dlib.sh: run as root on each machine.
cat >"$WORK/dlib.sh" <<'SH'
W=/var/tmp/nextgen-second/w
AD=/var/lib/nextgen/agent
RS="runsc --root /run/nextgen/runsc"
mkdir -p $W
cmd=$1
shift
case $cmd in
fresh)
	[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
	for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /usr/local/bin/runsc; do [ -e $p ] && { echo "holds a nextgen install ($p)"; exit 0; }; done
	[ "$(uname -m)" = x86_64 ] || { echo "not amd64"; exit 0; }
	command -v tcpdump >/dev/null || { echo "no tcpdump"; exit 0; }
	echo "fresh $(ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p') $(hostname)"
	;;
boot) cat /proc/sys/kernel/random/boot_id ;;
iface) ip -o -4 route get "$1" | sed -n 's/.* dev \([^ ]*\).*/\1/p' ;;
pub) [ -f $AD/path.key ] && nextgen debug path key --dir $AD 2>/dev/null ;;
log) journalctl -u nextgen-agent.service --since "$1" -o short-unix 2>/dev/null ;;
now) date '+%Y-%m-%d %H:%M:%S' ;;
agent) systemctl "$1" nextgen-agent.service ;;
allowed) wg show nextgen-wg allowed-ips 2>/dev/null ;;
counter) nft list counter inet nextgen-path "$1" 2>/dev/null | awk '/packets/ {print $2}' ;;
rxfe) cat /sys/class/net/nextgen-wg/statistics/rx_frame_errors ;;
rules) nft list table inet nextgen-path 2>/dev/null | grep -oE 'counter name "drop_[a-z_]+" drop' | sort | uniq -c | tr -s ' ' | tr '\n' ';' ;;
ruledel) # ruledel CHAIN NAME: delete the rule that counts into NAME, by hand
	h=$(nft -a list chain inet nextgen-path "$1" | grep "counter name \"$2\" drop" | sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	[ -n "$h" ] || { echo "no rule counting $2 in $1"; exit 1; }
	nft delete rule inet nextgen-path "$1" handle "$h" && echo "deleted rule $h of $1 ($2)"
	;;
reapply)
	python3 -I -c 'import json, sys; json.dump(json.load(open(sys.argv[1]))["description"], open(sys.argv[2], "w"))' $AD/path.applied.json $W/desc.json &&
		nextgen debug path apply --dir $AD $W/desc.json
	;;
rx) e=$1; shift; $RS exec "$e" "$@" ;;
running) $RS list -quiet 2>/dev/null | grep -F -- "$1" ;; # the executions whose id holds $1
vethof) ip -6 route show "$1/128" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1 ;;
devdown) ip link set nextgen-wg down && echo "nextgen-wg set down" ;;
devup) ip link set nextgen-wg up && echo "nextgen-wg set up" ;;
cap)
	setsid -f tcpdump -i "$2" -nn -U -w "$W/$1.pcap" "$3" </dev/null >"$W/$1.cap.out" 2>&1
	for _ in $(seq 50); do grep -q listening "$W/$1.cap.out" && exit 0; sleep 0.1; done
	echo "tcpdump did not start: $(cat "$W/$1.cap.out")"; exit 1
	;;
capstop) pkill -INT -f "tcpdump -i .* -w $W/$1.pcap"; sleep 0.5 ;;
capcount) tcpdump -nn -r "$W/$1.pcap" ${2:+"$2"} 2>/dev/null | grep -c . ;;
capgrep) grep -c -a -F "$2" "$W/$1.pcap" || true ;;
cut) # cut ADDR: drop every packet to and from ADDR, in a table of its own
	nft -f - <<EOF
table inet nextgen-second-cut {
	chain in { type filter hook input priority -300; ip saddr $1 drop; }
	chain out { type filter hook output priority -300; ip daddr $1 drop; }
}
EOF
	echo "cut from $1"
	;;
uncut) nft delete table inet nextgen-second-cut 2>/dev/null; echo "cut ended" ;;
stat) head -1 /proc/stat ;;
rss) p=$(systemctl show -p MainPID --value nextgen-agent.service); sed -n 's/^VmRSS:[[:space:]]*//p' /proc/$p/status 2>/dev/null ;;
tcp) timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo open || echo closed ;;
left) # left HOME: what of nextgen, the run or its packages is on this machine
	h=$1
	for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /usr/local/bin/runsc /usr/local/lib/nextgen /run/nextgen /etc/systemd/system/nextgen-agent.service /etc/systemd/system/nextgen-server.service /etc/systemd/system/nextgen-gateway.service /etc/systemd/system/nextgen-drain.service $h/.m $h/nextgen $h/node-2.cred $h/page.ts $h/root.pem $h/page.curl; do [ -e "$p" ] && echo "$p"; done
	ls -d $h/nextgen-*.tar.gz 2>/dev/null
	[ -e /sys/class/net/nextgen-wg ] && echo "device nextgen-wg"
	ip -o link show 2>/dev/null | grep -oE 'ngh[0-9a-f]+' | head -3
	nft list tables 2>/dev/null | grep -E 'nextgen' | sed 's/^/nft /'
	for k in wireguard-tools skopeo umoci; do dpkg-query -W -f '${Status}' "$k" 2>/dev/null | grep -q 'install ok installed' && echo "package $k"; done
	ss -Huan 'sport = :51820' | grep -q . && echo "a socket on 51820"
	id nextgen-gw >/dev/null 2>&1 && echo "user nextgen-gw"
	true
	;;
clean)
	pkill -INT -f "tcpdump -i .* -w $W/" 2>/dev/null
	nft delete table inet nextgen-second-cut 2>/dev/null
	rm -rf --one-file-system /var/tmp/nextgen-second
	echo "captures and files removed"
	;;
*) echo "dlib.sh: no command $cmd"; exit 1 ;;
esac
SH

step "setup: two fresh machines, the bundle, A taken through docs/getting-started.md to its page"
for m in A B; do
	r=$("ssh$m" "mkdir -p $NWD && cat >$NWD/dlib.sh && sudo -n bash $NWD/dlib.sh fresh" <"$WORK/dlib.sh" 2>&1)
	case $r in "fresh "*) ;; *) die "machine $m refused: ${r:-does not answer over ssh}" ;; esac
	# shellcheck disable=SC2034 # h is read by the eval below
	read -r _ a h <<<"$r"
	eval "ADDR_$m=\$a HOST_$m=\$h"
done
[ -n "$ADDR_A" ] && [ -n "$ADDR_B" ] || die "a machine has no IPv4 default route"
mk "$ADDR_A" A-ADDRESS; mk "$ADDR_B" B-ADDRESS; mk "$HOST_A" A-HOST; mk "$HOST_B" B-HOST; mk "$SECOND_NODE_A_SSH" A-HOST; mk "$SECOND_NODE_B_SSH" B-HOST
HOME_A=$(sshA 'echo $HOME') HOME_B=$(sshB 'echo $HOME')
mk "$HOME_A" "~"; mk "$HOME_B" "~"
CLEAN="wA uncut >/dev/null 2>&1; wB uncut >/dev/null 2>&1"
LBIN=$WORK/nextgen-laptop
(cd "$ROOT" && nice -n 19 go build -p 2 -o "$LBIN" ./cmd/nextgen) || die "go build for this computer"
BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --out "$WORK" 2>"$WORK/bundle.err" | tail -1)
[ -f "$BUNDLE" ] || die "scripts/first/bundle.sh: $(tail -3 "$WORK/bundle.err")"
BN=$(basename "$BUNDLE")
note "the bundle: $BN"
sshA "cat >$BN && tar -xzf $BN" <"$BUNDLE" || die "copying the bundle to A"
OUT=$(sshA "sudo -n ./nextgen/install" 2>&1) || die "install on A: $(say "$OUT" | tail -5)"
note "A: $(say "$OUT" | grep '^install: done' | mask)"
RSS_A0=$(wA rss)
# The page of getting-started.md, step 2, word for word, and step 3's two files.
sshA "cat > page.ts" <<'EOF'
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  user: "1000",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
export const front = route("page", { host: "page.home.internal", to: page, port: 8080, certificate: "cluster" });
EOF
OUT=$(sshA "sudo -n nextgen apply -f page.ts --wait" 2>&1) || die "getting-started step 2, apply page.ts: $(say "$OUT" | tail -4)"
sshA 'sudo -n nextgen authority root > root.pem && cat > page.curl <<EOF
cacert = root.pem
resolve = page.home.internal:443:$(sudo -n nextgen get gateway home --tenant root --field address)
resolve = sign-in.home.internal:443:$(sudo -n nextgen get gateway home --tenant root --field address)
EOF' >/dev/null || die "getting-started step 3"
GW=$(nx get gateway home --tenant root --field address)
GWR=$GW
case $GW in *:*) GWR="[$GW]" ;; esac
note "getting-started steps 1 to 3 on A: the cluster, the page (on $(vf home page instance.node)), root.pem and page.curl; steps 4 to 6 (the stranger, the sign-in, the reboot) are not walked here: 6.1 reboots A"
# get NAME [PATH]: https://NAME.home.internal/PATH through the gateway on A, checked against the root
get() { sshA "curl -s -m 5 --cacert root.pem --resolve $1.home.internal:443:$GWR https://$1.home.internal/${2:-}"; }

# The walk (7.1): the section's commands typed through m, on A or on B as the section says.
WALK=$WORK/walk
mkdir -p "$WALK"
cp "$ROOT/scripts/first/m" "$WALK/m" && chmod 755 "$WALK/m"
SSHP="ssh $(printf '%q ' "${SSHO[@]}")"
(umask 077 && {
	printf 'if [ "${M_ON:-a}" = b ]; then FIRST_SSH=%q; else FIRST_SSH=%q; fi\n' "$SSHP $SECOND_NODE_B_SSH" "$SSHP $SECOND_NODE_A_SSH"
} >"$WALK/m.env")
mA() { (cd "$WALK" && M_ON=a ./m "$@"); }
mB() { (cd "$WALK" && M_ON=b ./m "$@"); }
COPY_S=0

# ---- 1. the second machine joins --------------------------------------------------------------
step "1.1 install node node-2 on the first machine"
before=$(sshA 'ls -A ~ | sort')
OUT=$(mA 'sudo ./nextgen/install node node-2' 2>&1)
rc=$?
after=$(sshA 'ls -A ~ | sort')
new=$(comm -13 <(say "$before") <(say "$after") | grep -vxE '\.m|\.sudo_as_admin_successful' | tr '\n' ' ')
mode=$(sshA 'stat -c "%a %U" node-2.cred 2>/dev/null')
wgA=$(sshA 'command -v wg' 2>/dev/null)
note "install node: exit $rc; new in the user's folder: ${new:-nothing} (mode ${mode:-none}); wg on A: ${wgA:-none}"
note "$(say "$OUT" | grep -E '^(install: from|made:|not:|path:)' | head -5 | mask | tr '\n' '|' | sed 's/|/ | /g')"
if [ "$rc" = 0 ] && [ "$new" = "node-2.cred " ] && [ "${mode% *}" = 600 ] && [ -n "$wgA" ] &&
	say "$OUT" | grep -q 'wireguard-tools' &&
	say "$OUT" | grep -q '^not:   a second machine is room for workloads, not a copy of the cluster' &&
	say "$OUT" | grep -q 'below the crypto baseline'; then
	pass "1.1 install node node-2 writes one file, installs wireguard-tools, and says what a second machine does not give and that the path is below the crypto baseline"
else
	bad "1.1 install node node-2 (above): $(say "$OUT" | tail -3 | mask)"
fi

step "1.2 install --join on the second machine"
t0=$(now)
sshB "cat >$BN" <"$BUNDLE" || die "copying the bundle to B"
sshA 'cat node-2.cred' | sshB 'umask 077 && cat > node-2.cred' || die "copying node-2.cred to B"
COPY_S=$(since "$t0")
RSS_B0=""
mB "tar -xzf $BN" >/dev/null 2>&1 || bad "1.2 unpacking the bundle on B"
OUT=$(mB 'sudo ./nextgen/install --join node-2.cred' 2>&1)
rc=$?
KEY_A=$(wA pub) KEY_B=$(wB pub)
mk "$KEY_A" KEY-A; mk "$KEY_B" KEY-B
RSS_B0=$(wB rss)
end=$((SECONDS + 60)) NODE2=""
until NODE2=$(nx node node-2 2>&1) && say "$NODE2" | grep -q "key $KEY_B; endpoint $ADDR_B:51820"; do
	[ $SECONDS -lt $end ] || break
	sleep 1
done
note "install --join: exit $rc; $(say "$OUT" | grep '^made:' | mask); the copy of the bundle and the file took $COPY_S s"
note "nextgen node node-2: $(say "$NODE2" | grep -E '^  (session|path|peers) ' | mask | tr -s ' ' | tr '\n' '|' | sed 's/|/ | /g')"
if [ "$rc" = 0 ] && [ -n "$KEY_B" ] && say "$NODE2" | grep -q "key $KEY_B; endpoint $ADDR_B:51820"; then
	pass "1.2 install --join on the second machine: node-2 is enrolled, and nextgen node node-2 shows the key and endpoint it published"
else
	bad "1.2 install --join (above): $(say "$OUT" | tail -3 | mask)"
fi

# ---- 2. two pages on node-2 -------------------------------------------------------------------
MARK="nextgen-second-marker-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
# put TENANT NAME FIELDS NODE [EXTRA]: a busybox workload applied with --wait, which must be placed on
# NODE; its apply's output in PUT_OUT
put() {
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","user":"1000",%s}}%s]}\n' "$2" "$3" "${5:-}" | sshA "cat >$NWD/$2.json"
	PUT_OUT=$(nx apply -f "$NWD/$2.json" --tenant "$1" --wait 2>&1) || die "apply of $1/$2: $(say "$PUT_OUT" | tail -4)"
	local got
	got=$(vf "$1" "$2" instance.node)
	[ "$got" = "$4" ] || die "$1/$2 was placed on ${got:-no node}, not $4: the steps need it there (least declared memory placed, ties by name)"
	note "$1/$2 placed on $got"
}
route() { printf ',{"op":"put","kind":"route","name":"%s","fields":{"host":"%s.home.internal","to":"%s","port":8080,"who":"public","certificate":"cluster"}}' "$1" "$1" "$1"; }
BIG='head -c 33554432 /dev/urandom >/tmp/big32 && '
page() { printf '"command":["sh","-c","%secho %s %s >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}]' "${3:-}" "$1" "$2"; }

step "2.1 a page that declares cut_off replace-now runs on node-2"
put home rn "$(page rn "$MARK")"',"memory":"128Mi","cut_off":"replace-now"' node-2 "$(route rn)"
conv=$(say "$PUT_OUT" | grep '^converged: workload rn ')
note "apply --wait: $(say "$conv" | mask)"
case $conv in *" on node-2") pass "2.1 a page that declares cut_off replace-now runs on node-2, and apply --wait says so" ;;
*) bad "2.1 apply --wait did not say rn runs on node-2: $(say "$PUT_OUT" | tail -3 | mask)" ;; esac

step "2.2 a page that says nothing runs on node-2; its plan names the line"
put home st "$(page st "$MARK" "$BIG")"',"memory":"128Mi"' node-2 "$(route st)"
cl=$(say "$PUT_OUT" | grep -E '^ +cut_off \(field [0-9]+\) = "stay"')
note "its plan: $(say "$cl" | tr -s ' ')"
note "the plan's words do not say what stay means while a node is silent: what-if (5.1) and R0117 (5.2) do"
if [ -n "$cl" ] && [ "$(vf home st instance.node)" = node-2 ]; then
	pass "2.2 a page that says nothing runs on node-2; its plan says it stays if its node is silent, and names the line"
else
	bad "2.2 st's plan lists no cut_off \"stay\" line, or st is not on node-2"
fi

# ---- 3. the page across the path --------------------------------------------------------------
end=$((SECONDS + 60))
until [ -n "$(wA allowed)" ] && [ -n "$(wB allowed)" ]; do
	[ $SECONDS -lt $end ] || die "60 s after the placements, a device lists no peer"
	sleep 1
done
step "3.1 the replace-now page answers at its name through the gateway on the first machine"
if [ -n "${SECOND_NODE_BREAK:-}" ]; then
	note "THE BREAK: $(wB devdown) on B, by hand"
fi
body="" t0=$SECONDS
end=$((SECONDS + 30))
until body=$(get rn) && [ "$body" = "rn $MARK" ]; do [ $SECONDS -lt $end ] || break; sleep 1; done
if [ "$body" = "rn $MARK" ]; then
	note "rn answered at https://rn.home.internal through A's gateway, its certificate checked against the cluster's root, in $((SECONDS - t0)) s"
	pass "3.1 the replace-now page answers at its name through the gateway on the first machine"
else
	bad "3.1 rn did not answer through the gateway in 30 s: '$(say "$body" | head -2 | mask)'"
fi
if [ -n "${SECOND_NODE_BREAK:-}" ]; then
	# A link set down loses its addresses and routes, and the agent applies its path only when its
	# set changes: a restart of B's agent makes it apply the whole path again.
	note "the break put back: $(wB devup), and B's agent restarted: $(wB agent restart && echo "done")"
	end=$((SECONDS + 60))
	until [ "$(get rn)" = "rn $MARK" ]; do [ $SECONDS -lt $end ] || break; sleep 1; done
	note "after it, rn answers: $([ "$(get rn)" = "rn $MARK" ] && echo yes || echo no)"
fi

step "3.2 a capture between the machines holds only the node link and the path"
IF_A=$(wA iface "$ADDR_B")
wA cap c32 "$IF_A" "ip and host $ADDR_B" >/dev/null || die "the capture on A"
ok=0
for _ in $(seq 10); do [ "$(get rn)" = "rn $MARK" ] && ok=$((ok + 1)); [ "$(get st)" = "st $MARK" ] && ok=$((ok + 1)); done
wA capstop c32
tot=$(wA capcount c32) tls=$(wA capcount c32 "tcp port 7643") udp=$(wA capcount c32 "udp src port 51820 and udp dst port 51820")
oth=$((tot - tls - udp)) mk=$(wA capgrep c32 "$MARK")
note "twenty fetches of rn and st: $ok answered; between A and B: $tot packets: $tls TCP on 7643, $udp UDP between the two 51820s, $oth other; the marker $mk times"
if [ "$ok" = 20 ] && [ "$oth" = 0 ] && [ "$udp" -gt 0 ] && [ "$mk" = 0 ]; then
	pass "3.2 a capture between the machines holds only the node link and the path; the page's marker is in none of it"
else
	bad "3.2 the capture between the machines (above)"
fi

# ---- 4. two tenants across --------------------------------------------------------------------
step "4.1 two tenants, one instance of each on each machine"
printf '{"changes":[{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by scripts/second-node.sh"}}]}\n' | sshA "cat >$NWD/tenant.json"
OUT=$(nx apply -f "$NWD/tenant.json" --tenant root 2>&1) || die "tenant b: $(say "$OUT" | tail -3)"
put home srv "$(page srv srv "$BIG")"',"memory":"128Mi"' node-1
put home cli "$(page cli cli)"',"memory":"128Mi","calls":["srv","st"]' node-2
put b bsrv "$(page bsrv bsrv)"',"memory":"128Mi"' node-1
put home other "$(page other other)"',"memory":"64Mi"' node-2
put b bcli "$(page bcli bcli)"',"memory":"64Mi","calls":["bsrv"]' node-2
N1=$(nx node node-1 --field address) N2=$(nx node node-2 --field address)
SRV6=$(vf home srv instance.address) BSRV6=$(vf b bsrv instance.address)
OTHER6=$(vf home other instance.address) R6=$(vf home rn instance.address) ST6=$(vf home st instance.address)
mk "$N1" N1; mk "$N2" N2; mk "$SRV6" SRV6; mk "$BSRV6" BSRV6; mk "$OTHER6" OTHER6; mk "$R6" RN6; mk "$ST6" ST6
# fetch TENANT NAME URL: wget in the instance's sandbox, on the machine of its node
fetch() {
	local n
	n=$(vf "$1" "$2" instance.node)
	if [ "$n" = node-1 ]; then wA rx "$(eid "$1" "$2")" wget -q -T 3 -O - "$3" 2>/dev/null; else wB rx "$(eid "$1" "$2")" wget -q -T 3 -O - "$3" 2>/dev/null; fi
}
end=$((SECONDS + 30))
until [ "$(fetch home cli http://srv:8080/)" = "srv srv" ]; do [ $SECONDS -lt $end ] || break; sleep 1; done
c1=$(fetch home cli http://srv:8080/) c2=$(fetch b bcli http://bsrv:8080/)
note "by name across: cli -> srv '$c1'; bcli -> bsrv '$c2'"
d0=$(wB counter drop_out) reached=""
for t in "home st srv $SRV6" "home other srv $SRV6" "b bcli srv $SRV6" "home st bsrv $BSRV6" "home other bsrv $BSRV6" "home cli bsrv $BSRV6"; do
	read -r tn w tw a <<<"$t"
	case $(fetch "$tn" "$w" "http://[$a]:8080/") in *"$tw $tw"*) reached="$reached $tn/$w->$tw" ;; esac
done
d1=$(wB counter drop_out)
note "by address across, with no call: st, other -> srv; bcli -> srv; st, other, cli -> bsrv: reached:${reached:- nothing}; node-2's drop_out +$((d1 - d0))"
if [ "$c1" = "srv srv" ] && [ "$c2" = "bsrv bsrv" ] && [ -z "$reached" ] && [ "$((d1 - d0))" -gt 0 ]; then
	pass "4.1 two tenants, one instance of each on each machine: a call declared inside a tenant crosses by name; the same tenant's instance with no call, and the other tenant's, reach nothing across"
else
	bad "4.1 two tenants across (above)"
fi

step "4.2 the three checks, with both agents stopped"
p1=0 p2=0 p3=0
wA agent stop || die "stopping A's agent"
wB agent stop || die "stopping B's agent"
wB ruledel forward drop_out >/dev/null || die "opening node-2's rule"
a0=$(wA counter drop_in)
fetch home st "http://[$SRV6]:8080/" >/dev/null || { a1=$(wA counter drop_in); [ "$a1" -gt "$a0" ] && p1=1; }
note "1. node-2's drop_out deleted by hand: st -> srv $([ $p1 = 1 ] && echo "dropped by node-1's drop_in (+$((a1 - a0)))" || echo "NOT dropped by node-1's drop_in")"
wB reapply >/dev/null || die "putting node-2's rules back"
wA ruledel forward drop_in >/dev/null || die "opening node-1's rule"
b0=$(wB counter drop_out)
fetch home st "http://[$SRV6]:8080/" >/dev/null || { b1=$(wB counter drop_out); [ "$b1" -gt "$b0" ] && p2=1; }
note "2. node-1's drop_in deleted, node-2's back: st -> srv $([ $p2 = 1 ] && echo "dropped by node-2's drop_out (+$((b1 - b0)))" || echo "NOT dropped by node-2's drop_out")"
wB ruledel forward drop_out >/dev/null || die "opening node-2's rule again"
vsrv=$(wA vethof "$SRV6")
wA cap c42 "$vsrv" "ip6 src $OTHER6" >/dev/null || die "the capture on srv's interface"
x0=$(wA rxfe)
fetch home other "http://[$SRV6]:8080/" >/dev/null || { x1=$(wA rxfe); wA capstop c42; seen=$(wA capcount c42); [ "$x1" -gt "$x0" ] && [ "$seen" = 0 ] && p3=1; }
wA capstop c42 2>/dev/null
note "3. both deleted, other (in no allowed address of node-1) -> srv: $([ $p3 = 1 ] && echo "dropped by node-1's WireGuard (rx_frame_errors +$((x1 - x0))), 0 packets at srv's interface" || echo "NOT dropped by WireGuard alone (${x0:-?} -> ${x1:-?}, ${seen:-?} at srv's interface)")"
ra0=$(wA rules) rb0=$(wB rules)
sa=$(wA now) sb=$(wB now)
{ wA agent start && wB agent start; } || die "starting the agents again"
end=$((SECONDS + 60))
until wA log "$sa" | grep -q welcomed && wB log "$sb" | grep -q welcomed; do [ $SECONDS -lt $end ] || break; sleep 1; done
sleep 3
ra1=$(wA rules) rb1=$(wB rules)
note "the drop rules opened: node-1 '$ra0', node-2 '$rb0'; after the agents' start: node-1 '$ra1', node-2 '$rb1'"
note "the agents' lines: A $(wA log "$sa" | grep -oE 'path: rules: [^(]*' | head -2 | tr '\n' ' ') B $(wB log "$sb" | grep -oE 'path: rules: [^(]*' | head -2 | tr '\n' ' ')"
case "$ra1|$rb1" in *drop_in*drop_node_out*drop_out*"|"*drop_in*drop_node_out*drop_out*) reloaded=1 ;; *) reloaded=0 ;; esac
if [ $p1 = 1 ] && [ $p2 = 1 ] && [ $p3 = 1 ] && [ $reloaded = 1 ] && [ "$ra1" != "$ra0" ] && [ "$rb1" != "$rb0" ]; then
	pass "4.2 the three checks, with both agents stopped: each, with the other two opened by hand, drops an undeclared call alone, named by its counter; the agents started again load their rules again"
else
	bad "4.2 the three checks (above)"
	wA reapply >/dev/null 2>&1
	wB reapply >/dev/null 2>&1
fi

step "4.3 outside naming the other machine's address (scripts/two-tenants.d/75-othernode.sh)"
OUT=$(TWO_TENANTS_FILES=75 NEXTGEN=$LBIN TWO_TENANTS_A_SSH="$SSHP $SECOND_NODE_A_SSH" TWO_TENANTS_B_SSH="$SSHP $SECOND_NODE_B_SSH" bash "$ROOT/scripts/two-tenants.sh" 2>&1)
rc=$?
say "$OUT" >"$WORK/two-tenants.out"
say "$OUT" | sed -n '/^=== 75-othernode.sh/,/^=== the rows/p' | grep -vE '^(=== |$)' | mask | sed 's/^/  | /'
say "$OUT" | grep -E '^  net\.(othernode|packet|outside)' | mask | sed 's/^/  | /'
if [ "$rc" = 0 ] && say "$OUT" | grep -q '^PASS N3.1 ' && say "$OUT" | grep -q '^PASS N3.2 ' && say "$OUT" | grep -q '^PASS N3.3 ' && say "$OUT" | grep -q '^  net.othernode: shown, PASS N3.1'; then
	pass "4.3 outside naming the other machine's address: nothing reaches it with nothing declared; it is reached, and listed in the plan, when declared"
else
	bad "4.3 two-tenants.sh with 75-othernode.sh exited $rc: $(say "$OUT" | grep -E 'FAIL|FINDING' | head -3 | mask)"
fi

# ---- M. slice M's figures ---------------------------------------------------------------------
step "M slice M's figures: local against across"
# rep TENANT NAME URL N: N fetches in one exec of the instance's sandbox; prints seconds by its /proc/uptime
rep() {
	wB rx "$(eid "$1" "$2")" sh -c "a=\$(cut -d' ' -f1 /proc/uptime); i=0; while [ \$i -lt $4 ]; do wget -q -T 5 -O /dev/null $3 || exit 1; i=\$((i+1)); done; b=\$(cut -d' ' -f1 /proc/uptime); echo \$a \$b" 2>/dev/null | awk '{ printf "%.2f", $2 - $1 }'
}
cpu() { awk '{ printf "%d %d", $2 + $3 + $4 + $7 + $8 + $9, $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9 }'; }
lat_l=$(rep home cli http://st:8080/ 50) lat_r=$(rep home cli http://srv:8080/ 50)
note "M latency: 50 fetches of a 25-byte page from cli on node-2, each a new wget: to st on node-2 $lat_l s, to srv on node-1 across $lat_r s; per call $(awk -v l="$lat_l" -v r="$lat_r" 'BEGIN { printf "%.1f ms local, %.1f ms across", l * 20, r * 20 }')"
for t in "local st" "across srv"; do
	read -r k w <<<"$t"
	sa0=$(wA stat | cpu) sb0=$(wB stat | cpu)
	s=$(rep home cli "http://$w:8080/big32" 1)
	sa1=$(wA stat | cpu) sb1=$(wB stat | cpu)
	note "M stream $k: 32 MiB from $w to cli in ${s:-?} s, $(awk -v s="$s" 'BEGIN { if (s > 0) printf "%.0f", 32 * 8.388608 / s; else print "?" }') Mbit/s; CPU busy over that window (from ssh, so a little wider): A $(awk -v a="$sa0" -v b="$sa1" 'BEGIN { split(a, x, " "); split(b, y, " "); if (y[2] > x[2]) printf "%.0f%%", 100 * (y[1] - x[1]) / (y[2] - x[2]) }'), B $(awk -v a="$sb0" -v b="$sb1" 'BEGIN { split(a, x, " "); split(b, y, " "); if (y[2] > x[2]) printf "%.0f%%", 100 * (y[1] - x[1]) / (y[2] - x[2]) }')"
done
note "M agent memory (VmRSS): node-1 ${RSS_A0:-?} after the install, before install node and any path; $(wA rss) now, with its path, its peer and five instances more"
note "M agent memory (VmRSS): node-2 ${RSS_B0:-?} just after its join, before any peer; $(wB rss) now, with its path and its peer"

# ---- 5. a machine away ------------------------------------------------------------------------
gens() { # every workload's node and generation, one line each
	local w
	for w in home/page home/rn home/st home/srv home/cli home/other b/bsrv b/bcli ${1:-}; do
		printf '%s %s %s\n' "$w" "$(vf "${w%/*}" "${w#*/}" instance.node)" "$(vf "${w%/*}" "${w#*/}" instance.generation)"
	done
}
step "5.1 what-if node node-2 silent"
WI=$(nx what-if node node-2 silent 2>&1)
G0=$(gens)
GRN=$(vf home rn instance.generation)
say "$WI" | grep -E '^  (restarts|stays|opens) ' | mask | sed 's/^/  | /'
wi_rn=$(say "$WI" | grep -c "^  restarts  rn/0 of root/home/rn: generation $GRN to $((GRN + 1)) on node node-1, reason lost")
wi_st=$(say "$WI" | grep -c '^  stays     st/0 of root/home/st: ')
if [ "$wi_rn" = 1 ] && [ "$wi_st" = 1 ] && [ "$(say "$WI" | grep -c '^  restarts ')" = 1 ]; then
	pass "5.1 what-if node node-2 silent names the replace-now page as placed again on node-1, and the other page as staying"
else
	bad "5.1 what-if node node-2 silent (above)"
fi

step "5.2 the second machine is switched off"
EID_RN1=$(eid home rn)
since_a=$(wA now)
t0=$(now)
sshB 'sudo -n systemctl poweroff' >/dev/null 2>&1
t_rn="" body=""
end=$((SECONDS + 240))
while [ $SECONDS -lt $end ]; do
	body=$(get rn)
	[ "$body" = "rn $MARK" ] && [ "$(vf home rn instance.node)" = node-1 ] && { t_rn=$(since "$t0"); break; }
	sleep 1
done
EID_RN2=$(eid home rn)
st_body=$(get st)
end=$((SECONDS + 60))
until [ "$(vf home st diagnosis.code)" = R0117 ]; do [ $SECONDS -lt $end ] || break; sleep 2; done
stv=$(nx view workload st --tenant home 2>&1)
# The pull, apart: the agent's lines on A for rn's new execution, from its first to "started".
pl=$(wA log "$since_a" | grep -F "${EID_RN2%-*}" | grep -iE 'pull|start' | head -4 | awk '{ $1 = substr($1, 1, 14); print }')
note "rn answered from node-1 ${t_rn:-not within 240} s after the poweroff command (the session expires 30 s after the node was last heard); its execution $(say "$EID_RN1" | tail -c 13) on node-2, now generation $(vf home rn instance.generation) on $(vf home rn instance.node)"
note "the pull, apart: rn's image is st's and the page's, busybox:1.37, already on node-1; A's agent lines for the new execution: $(say "$pl" | tr '\n' '|' | sed 's/|/ | /g' | cut -c1-400 | mask)"
note "st: '$(say "$st_body" | head -1 | cut -c1-80 | mask)'; its diagnosis: $(say "$stv" | grep -E 'R0117|cut_off' | head -3 | tr -s ' ' | mask | tr '\n' '|')"
BOUND52=${SECOND_NODE_BOUND_52:-90}
if [ -n "$t_rn" ] && [ "$t_rn" -le "$BOUND52" ] && [ "$st_body" != "st $MARK" ] && say "$stv" | grep -q 'R0117' && say "$stv" | grep -q 'node-2' && say "$stv" | grep -q 'cut_off: replace-now'; then
	pass "5.2 the second machine is switched off: the replace-now page answers again within 90 s, from node-1, with the seconds printed and the pull apart; the other page does not answer, and R0117 names node-2 and the line"
else
	bad "5.2 (above; the bound is $BOUND52 s)"
fi

step "5.3 what was decided is what 5.1 predicted"
G1=$(gens)
exp=$(say "$G0" | awk -v g="$GRN" '$1 == "home/rn" { $2 = "node-1"; $3 = g + 1 } { print }')
note "after: $(say "$G1" | tr '\n' ';' | sed 's/;/; /g')"
if [ "$G1" = "$exp" ]; then
	pass "5.3 what was decided is what 5.1 predicted"
else
	bad "5.3 predicted: $(say "$exp" | tr '\n' ';'); decided: $(say "$G1" | tr '\n' ';')"
fi

step "5.4 the second machine is switched on"
BOOT0=$(nx get node_session node-2 --tenant root --field boot 2>/dev/null)
power_on B
end=$((SECONDS + 180)) st_body=""
until st_body=$(get st) && [ "$st_body" = "st $MARK" ]; do [ $SECONDS -lt $end ] || break; sleep 2; done
BOOT1=$(nx get node_session node-2 --tenant root --field boot 2>/dev/null)
copy=$(wB running "${EID_RN1%-*}")
note "node-2's boot: $([ -n "$BOOT1" ] && [ "$BOOT1" != "$BOOT0" ] && echo new || echo "the same ($BOOT0 -> $BOOT1)"); on B, executions of rn: ${copy:-none}; st: '$(say "$st_body" | cut -c1-60 | mask)' on $(vf home st instance.node); rn on $(vf home rn instance.node)"
if [ -n "$BOOT1" ] && [ "$BOOT1" != "$BOOT0" ] && [ -z "$copy" ] && [ "$st_body" = "st $MARK" ] && [ "$(vf home st instance.node)" = node-2 ] && [ "$(vf home rn instance.node)" = node-1 ]; then
	pass "5.4 the second machine is switched on: node-2 rejoins on a new boot and runs no copy of the replace-now page; the other page answers again from node-2"
else
	bad "5.4 (above)"
fi

step "5.5 a third page, replace-now, on node-2; the machines cut off from each other for 60 s"
put home r3 '"command":["sh","-c","echo r3 '"$MARK"' >/tmp/index.html && (while true; do wget -q -T 1 -O /dev/null http://srv:8080/ ; sleep 1; done) & exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"128Mi","cut_off":"replace-now","calls":["srv"]' node-2 "$(route r3)"
end=$((SECONDS + 60))
until [ "$(get r3)" = "r3 $MARK" ]; do [ $SECONDS -lt $end ] || die "r3 did not answer through the gateway"; sleep 1; done
R36=$(vf home r3 instance.address) EID_R31=$(eid home r3)
mk "$R36" R3-6
t0=$(now)
wB cut "$ADDR_A" >/dev/null || die "the cut on B"
# The capture starts once the cut is in place: before it, r3 on node-2 calls srv across, as declared.
wA cap c55 nextgen-wg "ip6 src $R36" >/dev/null || die "the capture on A's path device"
CLEAN="$CLEAN; wB uncut >/dev/null 2>&1"
t_moved="" both=""
end=$((SECONDS + 58))
while [ $SECONDS -lt $end ]; do
	if [ -z "$t_moved" ] && [ "$(vf home r3 instance.node)" = node-1 ]; then
		t_moved=$(since "$t0")
		both=$(wB running "$EID_R31")
	fi
	sleep 1
done
while [ "$(since "$t0")" -lt 60 ]; do sleep 1; done
wB uncut >/dev/null
t1=$(now)
t_cut=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.0f", b - a }')
t_stop=""
end=$((SECONDS + 120))
while [ $SECONDS -lt $end ]; do
	[ -z "$(wB running "$EID_R31")" ] && { t_stop=$(since "$t1"); break; }
	sleep 1
done
sleep 2
wA capstop c55
from_b=$(wA capcount c55)
ex_a=$(wA running "${EID_R31%-*}" | grep -c .) ex_b=$(wB running "${EID_R31%-*}" | grep -c .)
note "the cut lasted $t_cut s; r3 placed again on node-1 at ${t_moved:-never} s, while B's copy ran: $([ -n "$both" ] && echo yes || echo no)"
note "after the cut: B's copy stopped ${t_stop:-not within 120} s after it ended; executions of r3: $ex_a on A, $ex_b on B; packets from r3's address on A's path device during the cut and after: $from_b"
note "r3 answers: '$(get r3 | cut -c1-40 | mask)'"
BOUND55=${SECOND_NODE_BOUND_55:-45}
if [ -n "$t_moved" ] && [ -n "$both" ] && [ -n "$t_stop" ] && [ "$t_stop" -le "$BOUND55" ] && [ "$ex_a" = 1 ] && [ "$ex_b" = 0 ] && [ "$from_b" = 0 ]; then
	pass "5.5 a third page, replace-now, on node-2; the machines cut off from each other for 60 s, both up: it is placed again on node-1 while node-2's copy runs on; when the cut ends, node-2 is sent no copy and stops it within 45 s, and one execution is left; no packet from node-2's copy reached an instance on node-1"
else
	bad "5.5 (above; the bound is $BOUND55 s)"
fi

# ---- 6. the first machine ---------------------------------------------------------------------
step "6.1 the first machine reboots"
G0=$(gens home/r3)
b0=$(wA boot)
PAGE6=$(vf home page instance.address)
t0=$(now)
sshA 'sudo -n systemctl reboot' >/dev/null 2>&1
sleep 10
end=$((SECONDS + 300))
until b1=$(wA boot 2>/dev/null) && [ -n "$b1" ] && [ "$b1" != "$b0" ]; do [ $SECONDS -lt $end ] || die "A did not come back within 300 s"; sleep 3; done
ans=""
end=$((SECONDS + 180))
while [ $SECONDS -lt $end ]; do
	ans=""
	for p in rn st r3; do [ "$(get $p)" = "$p $MARK" ] && ans="$ans $p"; done
	[ "$(sshA "curl -s -m 3 http://[$PAGE6]:8080/")" = hello ] && ans="$ans page"
	[ "$ans" = " rn st r3 page" ] && break
	sleep 2
done
t_all=$(since "$t0")
G1=$(gens home/r3)
note "answering ${t_all} s after the reboot command:${ans:- nothing}"
note "where each runs (workload, node, generation): $(say "$G1" | tr '\n' ';' | sed 's/;/; /g')"
# Nothing placed again: every workload on the node it was on. Its executions on node-1 ended with
# the reboot, so each starts again there, on its next generation.
note "on node-1, each started again on the same node as its next generation: $(paste -d' ' <(say "$G0") <(say "$G1") | awk '$2 == "node-1" { printf "%s %s to %s; ", $1, $3, $6 }')"
if [ "$ans" = " rn st r3 page" ] && [ "$(say "$G1" | cut -d' ' -f1,2)" = "$(say "$G0" | cut -d' ' -f1,2)" ]; then
	pass "6.1 the first machine reboots: every page answers with no command, and nothing was placed again; where each runs is printed"
else
	bad "6.1 before: $(say "$G0" | tr '\n' ';'); after: $(say "$G1" | tr '\n' ';')"
fi

step "6.2 with the first machine off"
sshA 'sudo -n systemctl poweroff' >/dev/null 2>&1
sleep 15
r62=$(sshB "curl -s -m 5 -k --resolve rn.home.internal:443:$GWR https://rn.home.internal/; echo \" exit \$?\"")
note "from B, rn at A's gateway: '$(say "$r62" | mask)'"
if ! say "$r62" | grep -q "$MARK"; then
	note "nothing answers with the first machine off: the control plane, the store and the gateway are on it. That is lose-the-machine's (plans/lose-the-machine.md), not this script's"
	pass "6.2 with the first machine off, nothing answers, and the script says so: that is lose-the-machine's"
else
	bad "6.2 rn answered with the first machine off"
fi
power_on A
end=$((SECONDS + 120))
until nx status --field leader >/dev/null 2>&1; do [ $SECONDS -lt $end ] || die "the cluster does not answer after A came back"; sleep 2; done
end=$((SECONDS + 60))
until [ "$(nx node node-2 --field session 2>/dev/null)" = open ] || nx node node-2 2>/dev/null | grep -q '^  session      open'; do [ $SECONDS -lt $end ] || break; sleep 2; done

# ---- 7. the walk, and what is left ------------------------------------------------------------
step "7 the section's removal, through m, and the cluster removed"
mB 'sudo ./nextgen/install remove' >/dev/null 2>&1 || bad "7.2 install remove on B"
mA 'sudo nextgen token remove --file /etc/nextgen/tokens --node node-2' >/dev/null 2>&1 || bad "7.2 token remove on A"
mA 'sudo nextgen node remove node-2' >/dev/null 2>&1 || bad "7.2 node remove on A"
OUT=$(sshA 'echo home | sudo -n ./nextgen/install remove --purge' 2>&1) || bad "7.2 install remove --purge on A: $(say "$OUT" | tail -3 | mask)"

step "7.1 the section of getting-started.md walked by the measurement"
PAGE=$ROOT/../../docs/getting-started.md
SEC="Optional: a second machine"
grep -q '^## Next: a second machine' "$PAGE" && SEC="Next: a second machine"
SC=$(python3 -I "$ROOT/scripts/first/score.py" "$PAGE" "$WALK" "$SEC") || bad "7.1 score.py failed"
say "$SC" | grep -E '^step ' | mask | sed 's/^/  /'
scv() { say "$SC" | sed -n "s/^$1 //p"; }
mins=$(awk -v b="$(scv busy_s)" -v c="$COPY_S" 'BEGIN { t = int(b + c + 0.5); printf "%d:%02d", t / 60, t % 60 }')
met="met"
[ "$(scv guesses)" = 0 ] && [ "$(scv steps)" -le 12 ] || met="not met"
note "the section \"$SEC\", $(scv page_commands) commands on the page: steps $(scv steps), guesses $(scv guesses), retries $(scv retries), copied $(scv copied), files $(scv files); minutes $mins (the commands' own time and the copy of the bundle and the file, $COPY_S s); against eight steps to the second page served, twelve to the end, and no guess: $met"
note "walked by this script's own commands, typed through m as the section gives them: a fresh agent's walk was not run"
pages_ok=$(awk -F'\t' '!/^#/ && $5 != 0 { n++ } END { print n + 0 }' "$WALK/steps.tsv")
if [ -n "$SC" ] && [ "$pages_ok" = 0 ]; then
	pass "7.1 the section of getting-started.md walked by the measurement: steps, guesses and minutes against eight, twelve and none"
else
	bad "7.1 $pages_ok of the walk's commands exited non-zero"
fi

step "7.2 nothing is left on either machine that the script made"
wA clean >/dev/null 2>&1
wB clean >/dev/null 2>&1
CLEAN=""
sshA 'rm -rf ~/.m ~/page.ts ~/root.pem ~/page.curl ~/node-2.cred ~/nextgen ~/nextgen-*.tar.gz ~/cookies.txt' 2>/dev/null
sshB 'rm -rf ~/.m ~/node-2.cred ~/nextgen ~/nextgen-*.tar.gz' 2>/dev/null
la=$(sshA "cat >/tmp/dlib.$$ && sudo -n bash /tmp/dlib.$$ left \$HOME; rm -f /tmp/dlib.$$; sudo -n rm -rf $NWD" <"$WORK/dlib.sh" 2>&1)
lb=$(sshB "cat >/tmp/dlib.$$ && sudo -n bash /tmp/dlib.$$ left \$HOME; rm -f /tmp/dlib.$$; sudo -n rm -rf $NWD" <"$WORK/dlib.sh" 2>&1)
note "left on A: ${la:-nothing}"
note "left on B: ${lb:-nothing}"
if [ -z "$la" ] && [ -z "$lb" ]; then
	pass "7.2 nothing is left on either machine that the script made"
else
	bad "7.2 left: A '$(say "$la" | tr '\n' ' ')' B '$(say "$lb" | tr '\n' ' ')'"
fi

DONE=1
say ""
[ "$FAILED" = 0 ] || { say "FAILED: at least one step failed (above)"; exit 1; }
say "second-node: 1.1 to 7.2 passed"
exit 0

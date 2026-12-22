#!/usr/bin/env bash
# shellcheck disable=SC2016 # commands quoted to run on a machine
# joincheck-machines.sh: an independent check of slice J (plans/second-node.md), items 4 and 5,
# and items 1 and 3 again with the real agent, on two fresh machines. It prints no token, no
# address and no host name: each token is looked for on the machine that holds it, and only
# where it was found is printed.
#
#   JC_A=HOST JC_B=HOST [JC_SSH_CONFIG=FILE] verify/attack/joincheck-machines.sh BUNDLE.tar.gz STEP
#
# STEP is setup (the bundle on both, a cluster on A), node (listeners before and after install
# node node-2 on A), join (the file to B through this machine, install --join on B), look (item 4
# and item 5), or real3 (the real agent away, a copy of the file with a new key from B).
set -u
BUNDLE=${1:?usage: joincheck-machines.sh BUNDLE STEP}
STEP=${2:?usage: joincheck-machines.sh BUNDLE STEP}
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR)
[ -n "${JC_SSH_CONFIG:-}" ] && SSHO=(-F "$JC_SSH_CONFIG" "${SSHO[@]}")
sA() { ssh "${SSHO[@]}" "$JC_A" "$@"; }
sB() { ssh "${SSHO[@]}" "$JC_B" "$@"; }
RD=/var/tmp/jc
ADDR_A=$(sA "ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
ADDR_B=$(sB "ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
MASK="s/$ADDR_A/A-ADDR/g; s/$ADDR_B/B-ADDR/g; s/$JC_A/A-HOST/g; s/$JC_B/B-HOST/g"
mask() { sed -e "$MASK"; }
say() { printf '%s\n' "$*" | mask; }
listeners() { sA "sudo -n ss -Htlnup | awk '{ print \$1, \$5, \$7 }' | sed 's/,pid=[0-9]*,fd=[0-9]*//g' | sort" | mask; }

case $STEP in
setup)
	for h in A B; do "s$h" "rm -rf $RD && mkdir -p $RD && cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE"; done
	sA "cd $RD && sudo -n ./nextgen/install" 2>&1 | tail -4 | mask
	say "-- A's listeners after install, before install node:"
	listeners
	;;
node)
	say "-- A's listeners before install node:"
	listeners >"$JC_OUT/listen.before"; cat "$JC_OUT/listen.before"
	sA "cd $RD && sudo -n ./nextgen/install node node-2" >"$JC_OUT/install-node.out" 2>&1
	echo "exit $?" >>"$JC_OUT/install-node.out"
	mask <"$JC_OUT/install-node.out"
	say "-- A's listeners after install node:"
	listeners >"$JC_OUT/listen.after"; cat "$JC_OUT/listen.after"
	say "-- diff:"; diff "$JC_OUT/listen.before" "$JC_OUT/listen.after"
	say "-- the token in install node's output, looked for on A:"
	sA "cd $RD && t=\$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"token\"])' node-2.cred) && sudo -n ./nextgen/install node node-2 2>&1 | grep -cF \"\$t\"; stat -c 'node-2.cred mode %a owner %U' node-2.cred"
	;;
join)
	umask 077
	scp "${SSHO[@]}" "$JC_A:$RD/node-2.cred" "$JC_OUT/node-2.cred" >/dev/null
	scp "${SSHO[@]}" "$JC_OUT/node-2.cred" "$JC_B:$RD/node-2.cred" >/dev/null
	say "install node's first output holds the token: $(grep -cF "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$JC_OUT/node-2.cred")" "$JC_OUT/install-node.out") lines"
	rm -f "$JC_OUT/node-2.cred"
	sB "stat -c 'on B after scp: mode %a owner %U' $RD/node-2.cred"
	sB "cd $RD && sudo -n ./nextgen/install --join node-2.cred" 2>&1 | tail -6 | mask
	;;
look)
	for h in A B; do
		say "== item 4 on $h"
		if [ $h = A ]; then f=$RD/node-2.cred; else f=/etc/nextgen/node.cred; fi
		"s$h" "sudo -n bash -s" <<EOF | mask
t=\$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' $f)
[ -n "\$t" ] || { echo "no token read from $f"; exit 0; }
echo "files holding node-2's token (as root, /etc /var /run /tmp /root /home):"
grep -rlsF "\$t" /etc /var/lib /var/log /var/tmp /var/cache /run /tmp /root /home 2>/dev/null | sed 's/^/  /'
echo "journal (whole, this boot): \$(journalctl -b --no-pager -o cat 2>/dev/null | grep -cF "\$t") lines with it"
echo "ps args of every process: \$(ps -eo args | grep -cF "\$t") with it (the grep itself excluded below)"
ps -eo pid,args | grep -F "\$t" | grep -v grep | cut -c1-60 | sed 's/^/  /'
n=0; e=0
for p in /proc/[0-9]*; do
	[ -r \$p/environ ] || continue
	n=\$((n+1))
	if tr '\0' '\n' <\$p/environ 2>/dev/null | grep -qF "\$t"; then e=\$((e+1)); echo "  environ of \$(basename \$p) (\$(tr '\0' ' ' <\$p/cmdline | cut -c1-50)) holds it"; fi
	if tr '\0' '\n' <\$p/cmdline 2>/dev/null | grep -qF "\$t"; then echo "  cmdline of \$(basename \$p) holds it"; fi
done
echo "environ and cmdline read for \$n processes; \$e environs hold it"
echo "nextgen processes and their users:"
ps -eo user,pid,args | grep -E '[n]extgen|[r]unsc' | cut -c1-110 | sed 's/^/  /'
echo "NEXTGEN_TOKEN in any nextgen process's environ (another node's or the owner's):"
for p in \$(pgrep -f '/usr/local/bin/nextgen'); do tr '\0' '\n' </proc/\$p/environ | grep -q '^NEXTGEN_TOKEN=.' && echo "  pid \$p (\$(tr '\0' ' ' </proc/\$p/cmdline | cut -c1-40)): NEXTGEN_TOKEN set, value not printed, environ mode \$(stat -c '%a %U' /proc/\$p/environ)"; done
echo "the credential files and their modes:"
for x in $RD/node-2.cred /etc/nextgen/node.cred /etc/nextgen/agent.env /etc/nextgen/tokens /etc/nextgen/owner.token; do [ -e \$x ] && stat -c '  %n mode %a owner %U' \$x; done
echo "agent.env names: \$(sed 's/=.*//' /etc/nextgen/agent.env | tr '\n' ' ')"
echo "shell histories: \$(ls -la /root/.bash_history /home/*/.bash_history 2>/dev/null | wc -l) files"
for hf in /root/.bash_history /home/*/.bash_history; do [ -e "\$hf" ] && echo "  \$hf: \$(grep -cF "\$t" "\$hf") lines with it"; done
EOF
	done
	say "== item 5: what B reaches on A, by port A listens on, and some more"
	ports=$(sA "sudo -n ss -Htln | awk '{ print \$4 }' | sed 's/.*://' | sort -un | tr '\n' ' '")
	for p in $ports 7600 7643; do
		r=$(sB "timeout 3 bash -c 'exec 3<>/dev/tcp/$ADDR_A/$p' 2>/dev/null && echo open || echo closed")
		say "  A:$p from B: $r"
	done
	say "  udp listeners on A: $(sA "sudo -n ss -Hulnp | awk '{ print \$4, \$6 }' | sed 's/,pid=[0-9]*,fd=[0-9]*//g' | tr '\n' ';'" | mask)"
	say "-- TLS from B to A:7643"
	say "  TLS 1.2: $(sB "echo | timeout 5 openssl s_client -connect $ADDR_A:7643 -tls1_2 2>&1 | grep -m1 -Ei 'alert|error|Cipher is|handshake' | cut -c1-110")"
	say "  TLS 1.3, openssl's default groups: $(sB "echo | timeout 5 openssl s_client -connect $ADDR_A:7643 -tls1_3 2>&1 | grep -m1 -Ei 'alert|error|Cipher is|handshake' | cut -c1-110")"
	say "  plain HTTP to the TLS port: $(sB "timeout 5 curl -s -m 4 http://$ADDR_A:7643/v1/status | head -c 100")"
	say "-- the API over TLS from B with the nextgen tool"
	pin=$(sA "sudo -n nextgen authority --dir /var/lib/nextgen/server --secret-key /etc/nextgen/secrets.key")
	say "  no token: $(sB "NEXTGEN_TOKEN=x nextgen status --server https://$ADDR_A:7643 --authority $pin 2>&1 | head -2 | tr '\n' ' ' | cut -c1-200")"
	for c in "status" "list workload --tenant home" "get tenant home --tenant root" "secret list --tenant home" "node node-1" "list node_session --tenant root" "logs page --tenant home" "token list" ; do
		say "  node-2's file, nextgen $c: $(sB "sudo -n env NEXTGEN_CREDENTIAL=/etc/nextgen/node.cred nextgen $c 2>&1 | head -2 | tr '\n' ' ' | cut -c1-200")"
	done
	say "  node-2's file, apply a workload in tenant home: $(sB "printf '%s' 'export const x = workload(\"x\", { image: \"docker.io/library/busybox:1.37\", command: [\"sleep\", \"1000\"] });' >/tmp/x.ts; sudo -n env NEXTGEN_CREDENTIAL=/etc/nextgen/node.cred nextgen apply -f /tmp/x.ts --tenant home 2>&1 | tail -2 | tr '\n' ' ' | cut -c1-200; rm -f /tmp/x.ts")"
	;;
real3)
	say "== item 3 with the real agent: B's agent stopped past the session's expiry, a copy of the file with a new key from B"
	k0=$(sA "sudo -n nextgen node node-2 --field key")
	say "  recorded key before: $k0"
	sB "sudo -n systemctl stop nextgen-agent"
	sleep 45
	say "  node-2 session after 45 s: '$(sA "sudo -n nextgen node node-2 --field session")'"
	out=$(sB "sudo -n bash -c 'rm -rf /var/tmp/jc/fk && mkdir -p /var/tmp/jc/fk && cd /var/tmp/jc && pin=\$(python3 -I -c \"import json; print(json.load(open(\\\"/etc/nextgen/node.cred\\\"))[\\\"authority\\\"])\") && srv=\$(python3 -I -c \"import json; print(json.load(open(\\\"/etc/nextgen/node.cred\\\"))[\\\"server\\\"])\") && NEXTGEN_TOKEN=\$(python3 -I -c \"import json; print(json.load(open(\\\"/etc/nextgen/node.cred\\\"))[\\\"token\\\"])\") timeout 12 nextgen fake run --server \$srv --authority \$pin --node node-2 --dir /var/tmp/jc/fk 2>&1 | grep -E \"^(welcomed|refused)\" | cut -c1-170 | sort | uniq -c | head -4'")
	say "$out" | sed 's/sha256:[0-9a-f]*/sha256:../g; s/^/  /'
	say "  recorded key after: $(sA "sudo -n nextgen node node-2 --field key") (same: $([ "$(sA "sudo -n nextgen node node-2 --field key")" = "$k0" ] && echo yes || echo NO))"
	sB "sudo -n rm -rf /var/tmp/jc/fk; sudo -n systemctl start nextgen-agent"
	sleep 8
	say "  B's agent started again: node-2 session '$(sA "sudo -n nextgen node node-2 --field session")'"
	;;
takeover)
	say "== item 3, the takeover with the real agent: install node on silent node-2, a new key takes it, B's real agent returns"
	say "  install node while node-2 is live: $(sA "sudo -n mkdir -p /var/tmp/jc2 && cd /var/tmp/jc2 && sudo -n /var/tmp/jc/nextgen/install node node-2 2>&1 | tail -1 | cut -c1-200")"
	sB "sudo -n systemctl stop nextgen-agent"
	sleep 40
	sA "cd /var/tmp/jc2 && sudo -n /var/tmp/jc/nextgen/install node node-2" 2>&1 | grep -E '^(note|made|opens)' | mask | sed 's/sha256:[0-9a-f]*/sha256:../g; s/^/  /'
	umask 077
	scp "${SSHO[@]}" "$JC_A:/var/tmp/jc2/node-2.cred" "$JC_OUT/take.cred" >/dev/null
	scp "${SSHO[@]}" "$JC_OUT/take.cred" "$JC_B:/var/tmp/jc/take.cred" >/dev/null
	rm -f "$JC_OUT/take.cred"
	sB "sudo -n bash -c 'rm -rf /var/tmp/jc/fk2 && mkdir -p /var/tmp/jc/fk2 && f=/var/tmp/jc/take.cred && NEXTGEN_TOKEN=\$(python3 -I -c \"import json,sys; print(json.load(open(sys.argv[1]))[\\\"token\\\"])\" \$f) setsid nohup /usr/local/bin/nextgen fake run --server \$(python3 -I -c \"import json,sys; print(json.load(open(sys.argv[1]))[\\\"server\\\"])\" \$f) --authority \$(python3 -I -c \"import json,sys; print(json.load(open(sys.argv[1]))[\\\"authority\\\"])\" \$f) --node node-2 --dir /var/tmp/jc/fk2 >/var/tmp/jc/fk2.log 2>&1 </dev/null & echo started'"
	sleep 8
	say "  the new key with the takeover file: $(sB "grep -cE '^welcomed' /var/tmp/jc/fk2.log") welcomes; recorded key now $(sA "sudo -n nextgen node node-2 --field key" | sed 's/sha256:\(.\{8\}\).*/sha256:\1../')"
	sB "sudo -n systemctl start nextgen-agent"
	sleep 10
	say "  B's real agent back: $(sB "systemctl is-active nextgen-agent"); its last lines: $(sB "sudo -n journalctl -u nextgen-agent -o cat --since '-15s' | grep -E 'refused|replaced|exit|stop' | tail -3 | cut -c1-150 | tr '\n' '|'")"
	say "  systemd restarts: $(sB "systemctl show -p NRestarts --value nextgen-agent"); ExecMainStatus $(sB "systemctl show -p ExecMainStatus --value nextgen-agent")"
	sB "sudo -n pkill -f 'fake run' ; sudo -n rm -rf /var/tmp/jc/fk2 /var/tmp/jc/take.cred"
	;;
esac

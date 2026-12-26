#!/usr/bin/env bash
# C2: restart after a power cut (plans/home-trial.md, "C2" and "Build log: C2"). Run on the
# laptop. It installs the server, the agent and the gateway on a machine that may be
# power-cycled, with a page behind a route and a certificate, and a counter that appends to a
# Pinned volume and answers only after fdatasync. Then it cuts power, six times by default, and
# checks after each cut, with nothing done by hand:
# - every acknowledged store write is there (each is a new tenant, recorded on the laptop as
#   the acknowledgement arrives);
# - every acknowledged counter value is on the volume (recorded on the laptop from the reply);
# - the page answers over HTTPS with the same certificate, and no new order was placed;
# - the instances run again, and the server recorded "node restarted" for them.
#
#   . ../local.env; scripts/home2-powercut.sh
#   CUTS="sysrq:idle hyperv:burst" scripts/home2-powercut.sh
#
# A cut is METHOD:MOMENT. METHOD is sysrq (the kernel's immediate reboot, from inside) or
# hyperv (Stop-VM -TurnOff -Force, then Start-VM, on the VM's host). MOMENT is idle,
# apply (store writes in flight) or burst (counter writes in flight).
#
# From local.env: TRIAL_SSH (the machine, root or passwordless sudo), TRIAL_VM (its name on the
# the outer hypervisor host) and SPIKE_HYPERV (the host's ssh alias). HOME2_VG is the machine's volume group
# (default nextgen). Names and addresses are never printed. It refuses STAGE4_VM, which must
# never be restarted, and anything reached through OrbStack.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
H=${TRIAL_SSH:-}
VMNAME=${TRIAL_VM:-}
HV=${SPIKE_HYPERV:-}
VG=${HOME2_VG:-nextgen}
CUTS=${CUTS:-"sysrq:idle sysrq:apply sysrq:burst hyperv:idle hyperv:apply hyperv:burst"}
RD=/var/tmp/nextgen-home2
say() { printf '%s\n' "$*"; }
STEP=""
WORK=""
LOOPS=""
fail() {
	say "FAIL in \"$STEP\": $*" >&2
	[ -n "$WORK" ] && say "laptop records kept in $WORK" >&2
	exit 1
}
[ -n "$H" ] || fail "TRIAL_SSH is not set (source experiments/local.env)"
case $H in *orb* | *"${STAGE4_VM:-no-stage4-vm}"*) fail "refusing: this script power-cycles its machine, and STAGE4_VM must never be restarted" ;; esac
[ -n "${STAGE4_VM:-}" ] && [ "$VMNAME" = "$STAGE4_VM" ] && fail "refusing: TRIAL_VM is STAGE4_VM"
case " $CUTS " in *hyperv*) [ -n "$VMNAME" ] && [ -n "$HV" ] || fail "hyperv cuts need TRIAL_VM and SPIKE_HYPERV" ;; esac

SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=2 -o ServerAliveCountMax=3"
r() { ssh $SSHO "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S bash $RD/scripts/home2-node.sh $*"; }
now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
WORK=$(mktemp -d "${TMPDIR:-/tmp}/home2.XXXXXX")
stoploops() {
	local p
	for p in $LOOPS; do kill "$p" 2>/dev/null; done
	wait $LOOPS 2>/dev/null
	LOOPS=""
}
trap stoploops EXIT

STEP="build and copy"
case $(ssh $SSHO "$H" uname -m) in
x86_64 | amd64) ARCH=amd64 ;;
aarch64 | arm64) ARCH=arm64 ;;
*) fail "the machine does not answer ssh, or is neither amd64 nor arm64" ;;
esac
hn=$(ssh $SSHO "$H" hostname)
[ -n "${STAGE4_VM:-}" ] && [ "$hn" = "$STAGE4_VM" ] && fail "refusing: the machine is STAGE4_VM"
BINL=$ROOT/bin/nextgen-linux-$ARCH
(cd "$ROOT" && GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || fail "go build"
{ tar -C "$ROOT" -cf - scripts/home2-node.sh scripts/home-trial examples/home1 examples/home2 |
	ssh $SSHO "$H" "rm -rf $RD && mkdir -p $RD/bin && tar -C $RD -xf -" &&
	ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL"; } || fail "copying to the machine"

STEP="setup"
say "== setup: the test bed, the installation, a domain with its certificate, the page and the counter"
r setup "$VG" >"$WORK/setup.txt" 2>&1 || fail "$(tail -5 "$WORK/setup.txt")"
ADDR=$(sed -n 's/^addr //p' "$WORK/setup.txt")
ZONE=$(sed -n 's/^zone //p' "$WORK/setup.txt")
ssh $SSHO "$H" "cat /var/tmp/nextgen-home2/issuing-root.pem" >"$WORK/root.pem" || fail "reading the issuing root"
PAGE=page.$ZONE
CTR=counter.$ZONE
cert() {
	openssl s_client -connect "$ADDR:443" -servername "$PAGE" </dev/null 2>/dev/null |
		openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}
page() { curl -s -m 3 -o /dev/null -w '%{http_code}' --cacert "$WORK/root.pem" --resolve "$PAGE:443:$ADDR" "https://$PAGE/"; }
bump() { curl -s -m 3 --cacert "$WORK/root.pem" --resolve "$CTR:443:$ADDR" "https://$CTR/cgi-bin/n"; }
# The gateway serves a route a moment after both workloads are ready: allow it 30 s.
for i in $(seq 1 30); do [ "$(page)" = 200 ] && break; [ "$i" = 30 ] && fail "the page does not answer from the laptop in 30 s"; sleep 1; done
FP=$(cert)
v=$(bump)
case $v in '' | *[!0-9]*) fail "the counter answered: $v" ;; esac
say "the page answers from the laptop over HTTPS; the counter is at $v"
: >"$WORK/counter.acks"
: >"$WORK/store.acks"

# counterloop: increments until killed; each acknowledged value on its own line.
counterloop() { while :; do v=$(bump) && case $v in '' | *[!0-9]*) ;; *) say "$v" >>"$WORK/counter.acks" ;; esac; done; }

n=0
for cut in $CUTS; do
	n=$((n + 1))
	method=${cut%%:*}
	moment=${cut#*:}
	STEP="cut $n ($method, $moment)"
	say ""
	say "== cut $n: $method, $moment"
	boot0=$(r facts | sed -n 's/^boot //p')
	[ -n "$boot0" ] || fail "no facts from the machine before the cut"
	case $moment in
	idle) ;;
	apply)
		ssh $SSHO "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S bash $RD/scripts/home2-node.sh applies c$n" |
			sed -n "s/^ack \([0-9][0-9]*\) [0-9][0-9.]*$/pc-c$n-\1/p" >>"$WORK/store.acks" & # whole lines only: a cut can tear the last
		LOOPS="$LOOPS $!"
		;;
	burst)
		counterloop &
		LOOPS="$LOOPS $!"
		;;
	*) fail "no moment $moment" ;;
	esac
	sleep 5
	t0=$(now_ms)
	case $method in
	sysrq)
		ssh $SSHO "$H" "S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n'; \$S sh -c 'echo 1 > /proc/sys/kernel/sysrq; echo b > /proc/sysrq-trigger'" >/dev/null 2>&1 &
		sleep 3
		kill $! 2>/dev/null
		;;
	hyperv)
		ssh -o BatchMode=yes "$HV" 'powershell -NoProfile -Command -' >"$WORK/hv.txt" 2>&1 <<EOF
Stop-VM -Name '$VMNAME' -TurnOff -Force
Start-VM -Name '$VMNAME'
EOF
		[ $? = 0 ] || fail "Stop-VM or Start-VM: $(tail -3 "$WORK/hv.txt")"
		;;
	*) fail "no method $method" ;;
	esac
	sleep 2
	stoploops
	acks_s=$(grep -c "^pc-c$n-" "$WORK/store.acks")
	acks_c=$(wc -l <"$WORK/counter.acks" | tr -d ' ')
	# Back: ssh answers with a new boot ID.
	until boot=$(r facts 2>/dev/null | sed -n 's/^boot //p') && [ -n "$boot" ] && [ "$boot" != "$boot0" ]; do
		[ $(($(now_ms) - t0)) -gt 600000 ] && fail "the machine is not back with a new boot within 10 min"
		sleep 2
	done
	t1=$(now_ms)
	until [ "$(page)" = 200 ]; do
		[ $(($(now_ms) - t0)) -gt 900000 ] && fail "the page does not answer within 15 min of the cut"
		sleep 0.5
	done
	t2=$(now_ms)
	until v=$(bump) && case $v in '' | *[!0-9]*) false ;; *) true ;; esac; do
		[ $(($(now_ms) - t0)) -gt 900000 ] && fail "the counter does not answer within 15 min of the cut"
		sleep 0.5
	done
	t3=$(now_ms)
	say "back: ssh with a new boot $(((t1 - t0) / 1000)) s after the cut; the page $(((t2 - t0) / 1000)) s; the counter $(((t3 - t0) / 1000)) s, now at $v"
	r facts >"$WORK/facts.$n"
	ok=1
	# The certificate: the same one, and no new order.
	[ "$(cert)" = "$FP" ] && say "the page is served with the same certificate" || { say "LOST: the certificate changed"; ok=0; }
	c=$(sed -n 's/^certificates //p' "$WORK/facts.$n")
	[ "$c" = 1 ] && say "1 certificate decision: no new order" || { say "a new order: $c certificate decisions"; ok=0; }
	# The store: every acknowledged tenant is there.
	r tenants >"$WORK/tenants.$n"
	lost=$(grep -vxF -f "$WORK/tenants.$n" "$WORK/store.acks")
	if [ -z "$lost" ]; then
		say "store: all $(wc -l <"$WORK/store.acks" | tr -d ' ') acknowledged writes are there ($acks_s acknowledged in this cut)"
	else
		say "LOST: acknowledged store writes missing after cut $n: $(printf '%s\n' "$lost" | tr '\n' ' ')"
		ok=0
	fi
	# The counter: contiguous from 1, and at least every acknowledged value.
	line=$(sed -n 's/^counter //p' "$WORK/facts.$n")
	max=$(sort -n "$WORK/counter.acks" | tail -1)
	last=$(printf '%s\n' "$line" | sed -n 's/.*last \([0-9]*\),.*/\1/p')
	case $line in *"contiguous from 1"*) ;; *)
		say "the counter file is not contiguous: $line"
		ok=0
		;;
	esac
	if [ -n "$max" ] && [ "${last:-0}" -lt "$max" ]; then
		say "LOST: the counter's last acknowledged value was $max; the volume holds up to $last"
		ok=0
	else
		say "counter: $line; the highest acknowledged value, ${max:-none}, is there ($acks_c acknowledged so far)"
	fi
	# The instances: running, and the reason the server recorded.
	grep -q '^ready page ready' "$WORK/facts.$n" && grep -q '^ready counter ready' "$WORK/facts.$n" || { say "not ready: $(grep '^ready' "$WORK/facts.$n" | tr '\n' ' ')"; ok=0; }
	rs=$(sed -n 's/^restarted //p' "$WORK/facts.$n")
	[ "${rs:-0}" -ge 2 ] && say "the server recorded $rs executions lost because the node restarted, e.g.: $(sed -n 's/^reason //p' "$WORK/facts.$n" | head -1 | sed 's/^[^ ]* //' | cut -c1-140)" ||
		{ say "the server did not record node restarted for both: $rs"; ok=0; }
	say "$(sed -n 's/^agent //p' "$WORK/facts.$n")"
	# Forwarding: off at first boot before the agent starts, and never on without the rules.
	fb=$(sed -n 's/^firstboot //p' "$WORK/facts.$n")
	fn=$(sed -n 's/^forwardnow //p' "$WORK/facts.$n")
	case $fb in "forward 0 marker no table no") say "before the agent started: $fb" ;; *) say "before the agent started: ${fb:-no probe line}: forwarding or rules were left on"; ok=0 ;; esac
	case $fn in "forward 1 marker yes table yes" | "forward 0 marker no table "*) say "after: $fn" ;; *) say "after: $fn: forwarding without the rules or the marker"; ok=0 ;; esac
	grep -q '^ready out ready' "$WORK/facts.$n" || { say "the outbound workload is not ready: $(grep '^ready out' "$WORK/facts.$n")"; ok=0; }
	[ "$ok" = 1 ] || fail "cut $n failed its checks (records in $WORK)"
	say "cut $n: pass"
done

STEP="clean"
r clean "$VG" | sed 's/^/clean: /'
say ""
say "PASS: $n cuts"
rm -rf "$WORK"

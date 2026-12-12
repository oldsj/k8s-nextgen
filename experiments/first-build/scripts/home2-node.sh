#!/usr/bin/env bash
# The machine's half of scripts/home2-powercut.sh (plans/home-trial.md, C2). Run as root on the
# machine that is power-cycled, from the directory the laptop copied: RD/scripts/home2-node.sh.
#
#   home2-node.sh setup VG     the test bed, the installation, the domain, the page and the counter
#   home2-node.sh facts        one line per fact, for the laptop to check after a cut
#   home2-node.sh applies TAG  put tenants pc-TAG-1, -2, ... until killed; "ack N" after each
#                              acknowledged apply
#   home2-node.sh tenants      the names of every tenant pc-*
#   home2-node.sh clean VG     remove all of it, and the test's logical volumes in VG
set -uo pipefail

RD=$(cd "$(dirname "$0")/.." && pwd)
BIN=${NEXTGEN:-$RD/bin/nextgen}
ST=/var/tmp/nextgen-home2 # state: the test bed's variables, filled examples, the issuing root
TB=$RD/scripts/home-trial/testbed.sh
INSTALL=$RD/scripts/home-trial/install.sh
NODE=node-1
say() { printf '%s\n' "$*"; }
die() {
	say "home2-node: $*" >&2
	exit 1
}
[ "$(id -u)" = 0 ] || die "run as root"
[ -e /etc/nextgen/live ] && die "refusing: /etc/nextgen/live marks this machine live"
OUT=""
nx() { OUT=$(NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" "$@" --server http://127.0.0.1:7600 2>&1); }
addr() { ip -4 -o addr show scope global | awk '{ split($4, a, "/"); print a[1]; exit }'; }

cmd=${1:-}
case $cmd in
setup)
	VG=${2:?volume group}
	for f in /etc/systemd/system/nextgen-server.service /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen; do
		[ -e "$f" ] && die "$f exists: the machine has an installation"
	done
	mkdir -p "$ST"
	NOVG=1
	[ "$VG" = testbed ] && NOVG=0 # the test bed's loop volume group, for a VM with no spare disk
	TESTBED_NO_VG=$NOVG bash "$TB" up >"$ST/tb.env" 2>"$ST/tb.err" || die "testbed.sh up: $(tail -3 "$ST/tb.err")"
	set -a
	. "$ST/tb.env"
	set +a
	[ "$VG" = testbed ] && VG=$TESTBED_VG
	vgs "$VG" >/dev/null 2>&1 || die "no volume group $VG"
	ADDR=$(addr)
	bash "$INSTALL" install --bin "$BIN" --node "$NODE" --volume-group "$VG" \
		--server-flags "--dns-authority $TESTBED_DNS:$TESTBED_DNS_PORT" >"$ST/install.out" 2>&1 || die "install.sh: $(tail -5 "$ST/install.out")"
	fill() {
		python3 -I - "$1" "$TESTBED_ZONE" "$TESTBED_DNS:$TESTBED_DNS_PORT" "$TESTBED_TSIG_NAME" "$TESTBED_ACME_DIRECTORY" \
			"$TESTBED_API_ROOT" "$NODE" "$ADDR" <<'EOF'
import json, sys
path, zone, dns, key, directory, root, node, addr = sys.argv[1:]
doc = json.load(open(path))
values = {"ZONE": zone, "DNS_SERVER": dns, "KEY_NAME": key, "DIRECTORY": directory,
          "ROOT_PEM": open(root).read(), "NODE": node, "ADDRESS": addr}
for c in doc["changes"]:
    for k, v in c["fields"].items():
        if isinstance(v, str) and v in values:
            c["fields"][k] = values[v]
print(json.dumps(doc))
EOF
	}
	fill "$RD/examples/home1/edge.json" >"$ST/edge.json"
	# The domain writes its routes' records (records: dns), so the records controller is in play.
	fill "$RD/examples/home1/domain.json" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["changes"][0]["fields"]["records"]="dns"; print(json.dumps(d))' >"$ST/domain.json"
	nx apply -f "$ST/edge.json" --tenant root || die "edge: $OUT"
	NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token) "$BIN" secret set tsig --tenant root --server http://127.0.0.1:7600 \
		<"$TESTBED_TSIG_SECRET_FILE" >/dev/null || die "secret set"
	nx apply -f "$ST/domain.json" --tenant root || die "domain: $OUT"
	nx apply -f "$RD/examples/home1/page.json" --tenant home || die "page: $OUT"
	nx apply -f "$RD/examples/home2/counter.json" --tenant home || die "counter: $OUT"
	# Outbound in play: a workload that declares the internet on 443 and a name, so the node
	# keeps its outbound rules, its resolver and IPv4 forwarding on through every cut. It sends
	# nothing.
	printf '%s' '{"changes":[{"op":"put","kind":"workload","name":"out","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","command":["sh","-c","exec sleep 2147483647"],"outside":[{"destination":"internet","port":443},{"destination":"example.org","port":443}]}}]}' >"$ST/out.json"
	nx apply -f "$ST/out.json" --tenant home || die "out: $OUT"
	# At every boot, before the agent starts: is IPv4 forwarding on, is the agent's marker
	# there, is its nft table there? One line per boot in boot-probe.
	cat >/etc/systemd/system/ng-boot-probe.service <<UNIT
[Unit]
Description=home2 trial: forwarding state before the agent starts
Before=nextgen-agent.service
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'printf "%%s forward %%s marker %%s table %%s\\n" "\$\$(cat /proc/sys/kernel/random/boot_id)" "\$\$(cat /proc/sys/net/ipv4/ip_forward)" "\$\$(test -e /run/nextgen/ipv4-forwarding && echo yes || echo no)" "\$\$(nft list table inet nextgen >/dev/null 2>&1 && echo yes || echo no)" >>$ST/boot-probe'
[Install]
WantedBy=multi-user.target
UNIT
	systemctl daemon-reload && systemctl enable ng-boot-probe.service >/dev/null 2>&1
	sync
	for i in $(seq 1 240); do
		nx decisions --from 1.0 --kind certificate --count
		c=$OUT
		nx view workload page --tenant home --field ready
		p=$OUT
		nx view workload counter --tenant home --field ready
		[ "$c" = 1 ] && [ "$p" = ready ] && [ "$OUT" = ready ] && break
		[ "$i" = 240 ] && die "not ready in 120 s: certificates $c, page ready $p, counter ready $OUT"
		sleep 0.5
	done
	cp "$TESTBED_ISSUING_ROOT" "$ST/issuing-root.pem"
	say "addr $ADDR"
	say "zone $TESTBED_ZONE"
	;;
facts)
	say "boot $(cat /proc/sys/kernel/random/boot_id)"
	say "uptime $(cut -d' ' -f1 /proc/uptime)"
	for u in nextgen-server nextgen-agent nextgen-gateway; do say "unit $u $(systemctl is-active $u)"; done
	nx decisions --from 1.0 --kind certificate --count
	say "certificates $OUT"
	for w in page counter; do
		nx view workload $w --tenant home --field ready
		say "ready $w $OUT"
		nx view workload $w --tenant home --field instance.generation
		say "generation $w $OUT"
	done
	say "restarted $(journalctl -b -u nextgen-server --no-pager -o cat | grep -c 'lost: node .* restarted')"
	journalctl -b -u nextgen-server --no-pager -o cat | grep 'lost: node .* restarted' | sed 's/^/reason /' | tail -2
	say "selfchecks $(journalctl -b -u nextgen-server --no-pager -o cat | grep -c 'DNS self-check through')"
	f=$(ls -d /var/lib/nextgen/agent/volumes/*/data 2>/dev/null | head -1)/n
	if [ -f "$f" ]; then
		say "counter $(awk 'NR != $1 { bad = NR } END { printf "%d lines, last %s, %s", NR, $1, bad ? "first break at line " bad : "contiguous from 1" }' "$f")"
	else
		say "counter none"
	fi
	say "mounted $(findmnt -rn -o TARGET | grep -c '/var/lib/nextgen/agent/volumes/')"
	b=$(cat /proc/sys/kernel/random/boot_id)
	say "firstboot $(sed -n "s/^$b //p" "$ST/boot-probe" 2>/dev/null | tail -1)"
	say "forwardnow forward $(cat /proc/sys/net/ipv4/ip_forward) marker $(test -e /run/nextgen/ipv4-forwarding && echo yes || echo no) table $(nft list table inet nextgen >/dev/null 2>&1 && echo yes || echo no)"
	nx view workload out --tenant home --field ready
	say "ready out $OUT"
	say "agent $(journalctl -b -u nextgen-agent --no-pager -o cat | grep -E '^(new boot|took back)' | tail -1)"
	;;
applies)
	tag=${2:?tag}
	# At most 400 a cut: with some 3,500 tenants the server refused to start (a read budget
	# of 10,000 rows on the tenant kind), which is not what this script tests.
	i=0
	while [ $i -lt "${3:-400}" ]; do
		i=$((i + 1))
		printf '{"changes":[{"op":"put","kind":"tenant","name":"pc-%s-%d","fields":{"description":"power-cut probe"}}]}' "$tag" "$i" >"$ST/probe.json"
		if nx apply -f "$ST/probe.json" --tenant root; then
			say "ack $i $(printf '%s\n' "$OUT" | sed -n 's/^committed at index //p')"
		fi
	done
	;;
tenants)
	nx list tenant --tenant root
	printf '%s\n' "$OUT" | grep -o 'pc-[a-z0-9]*-[0-9]*' | sort -u
	;;
clean)
	VG=${2:?volume group}
	bash "$INSTALL" remove --purge 2>&1 | tail -1
	systemctl disable ng-boot-probe.service >/dev/null 2>&1
	rm -f /etc/systemd/system/ng-boot-probe.service
	systemctl daemon-reload
	NOVG=1
	if [ "$VG" = testbed ]; then
		NOVG=0
		VG=ngtestbed
	fi
	for lv in $(lvs --noheadings -o lv_name "$VG" 2>/dev/null | grep -E '^ *ngv-'); do
		lvremove -q -y "$VG/$lv" >/dev/null && say "removed $VG/$lv"
	done
	TESTBED_NO_VG=$NOVG bash "$TB" down >/dev/null 2>&1 && say "the test bed is down"
	rm -rf "$ST"
	;;
*) die "usage: home2-node.sh setup VG | facts | applies TAG | tenants | clean VG" ;;
esac

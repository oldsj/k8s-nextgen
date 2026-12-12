#!/usr/bin/env bash
# first-gateway.sh: the gateway admits a browser (plans/first-fifteen-minutes.md, slice 6, and
# "Build log: slice 6"). A gateway with a built-in sign-in (node protocol 14) shows a browser a
# code at its sign-in host, lets the browser in once a sign-in with that code is in its
# snapshot, serves a members route only to its members, and treats a cookie whose sign-in left
# the snapshot as no cookie. Shown with the gateway alone, through its snapshot test hook
# (NEXTGEN_TEST_HOOKS=1): no control plane, no agent, no provider. Browsers are curl cookie jars.
#
#   scripts/first-gateway.sh                         # builds the binary; macOS or Linux
#   NEXTGEN=/path/to/nextgen scripts/first-gateway.sh
#   . ../local.env; FIRST_GATEWAY_SSH=$MICROVM_SSH scripts/first-gateway.sh
#                                                    # 6.7's second half on that Linux machine
#
# Everything runs on loopback as ordinary processes: the gateway on two addresses, 127.0.0.1
# and ::1, one process, ports 28643 and 28680; three apps (`nextgen debug oidc-echo`) on
# 127.0.0.1:28681 to 28684. The snapshot is written by the script: a public route, two
# signed-in routes, a members route listing one person, and the gateway's built-in sign-in
# entry with the live sign-ins the script admits. "Admit" here is the script adding a live
# sign-in with the code the page showed, which is what slice 7's control plane will send.
#
# 6.7 runs scripts/home-sign-in.sh in its hook mode, which needs Linux: here when this is Linux;
# else on the machine FIRST_GATEWAY_SSH names (root or passwordless sudo), in
# /var/tmp/nextgen-first-gateway, which it removes after; else it prints NOT SHOWN.
#
# It needs bash 3.2, curl, openssl, python3, and go unless NEXTGEN is given. Each check prints
# one PASS or FAIL line; the exit status is 0 only when nothing failed.
#
# What it relies on from nextgen: the gateway's "loaded:" line; "sign-in refused: ROUTE: not a
# member"; the code page's `<strong id="code">CODE</strong>`; oidc-echo's ": request " lines and
# its echo of the request head.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ZONE=first.test
R1=web.$ZONE R2=two.$ZONE RM=mem.$ZONE PUB=pub.$ZONE S=sign-in.$ZONE
GWS=28643 GWP=28680 A1=28681 A2=28682 A3=28683 A4=28684
RD=/var/tmp/nextgen-first-gateway

W=$(mktemp -d "${TMPDIR:-/tmp}/first-gateway.XXXXXX")
mkdir -p "$W/hdr"
chmod 755 "$W"
PIDS=""
cleanup() {
	for p in $PIDS; do kill "$p" 2>/dev/null; done
	[ "${KEEP:-}" = 1 ] && echo "kept $W" || rm -rf "$W"
}
trap cleanup EXIT

PASSN=0 FAILN=0
pass() { PASSN=$((PASSN + 1)); echo "PASS $*"; }
fail() { FAILN=$((FAILN + 1)); echo "FAIL $*"; }
die() { echo "FAIL setup: $*" >&2; KEEP=1; exit 1; }

if [ -z "${NEXTGEN:-}" ]; then
	BIN=$ROOT/bin/nextgen-first-gateway
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || die "go build"
else
	BIN=$NEXTGEN
fi
for c in curl openssl python3; do command -v $c >/dev/null 2>&1 || die "no $c"; done

# ---- curl: each jar is one browser ------------------------------------------------------
CT=()
for h in $R1 $R2 $RM $PUB $S; do CT+=(--connect-to "$h:443:127.0.0.1:$GWS"); done
CT6=()
for h in $R1 $R2 $RM $PUB $S; do CT6+=(--connect-to "$h:443:[::1]:$GWS"); done
cu() { curl -sS --max-time 10 --cacert "$W/ca.pem" "${CT[@]}" "$@"; }
N=0 H=/dev/null B=/dev/null CODE=""
# req CURL-ARGS: one request, no redirect followed; headers in $H, body in $B, status in $CODE.
req() {
	N=$((N + 1))
	H=$W/hdr/$N.h B=$W/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$W/curl.err") || true
}
loc() { tr -d '\r' <"$H" | awk 'tolower($1)=="location:"{print $2}' | tail -1; }
pagecode() { sed -n 's/.*<strong id="code">\([A-Z0-9]*\)<\/strong>.*/\1/p' "$B" | head -1; }
PAGE=(-H 'Accept: text/html' -H 'Sec-Fetch-Mode: navigate')
reqs() { grep -c ': request ' "$W/app$1.log"; }
gwlog() { cat "$W/gw.log"; }

# visit JAR URL: a page load, then every redirect followed by hand, each a page load with the
# jar, until an answer that is not a redirect. HOPS lists "status host" for each hop.
visit() {
	local jar=$1 url=$2 i
	HOPS=""
	for i in 1 2 3 4 5 6; do
		req -b "$jar" -c "$jar" "${PAGE[@]}" "$url"
		HOPS="$HOPS $CODE:$(printf '%s' "$url" | sed 's|https://\([^/]*\).*|\1|')"
		case $CODE in 302 | 303) url=$(loc) ;; *) return 0 ;; esac
	done
}

# ---- the snapshot -------------------------------------------------------------------------
# Live sign-ins are lines of $W/live: ID PERSON NAME ENDS CODE.
P1=$(python3 -I -c 'import uuid; print(uuid.uuid4())') P2=$(python3 -I -c 'import uuid; print(uuid.uuid4())')
K1=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
ids() { python3 -I -c 'import uuid; print(uuid.uuid4())'; }
RID1=$(ids) RID2=$(ids) RIDM=$(ids)
: >"$W/live"
snapshot() {
	python3 -I - "$W" "$ZONE" "$S" "$K1" "$P1" "$R1:$RID1:$A1" "$R2:$RID2:$A2" "$RM:$RIDM:$A3" "$PUB::$A4" <<'PY'
import json, sys
w, zone, s, key, p1 = sys.argv[1:6]
r1, r2, rm, pub = [a.split(":") for a in sys.argv[6:10]]
def route(name, r, who, members=None):
    d = {"name": "root/" + name, "host": r[0], "who": who, "backends": [{"addr": "127.0.0.1:" + r[2], "ready": True}]}
    if r[1]:
        d["id"] = r[1]
    if members is not None:
        d["members"] = members
    return d
live = []
for line in open(w + "/live"):
    f = line.split()
    if f:
        live.append({"id": f[0], "person": f[1], "person_name": f[2], "ends": f[3], "code": f[4]})
gws, sis = [], []
for name, addr in (("home", "127.0.0.1"), ("home6", "::1")):
    gws.append({"name": name, "address": addr,
                "routes": [route("pub", pub, "public")],
                "signed_in_routes": [route("web", r1, "signed-in"), route("two", r2, "signed-in")],
                "member_routes": [route("mem", rm, "members", [p1])]})
    sis.append({"gateway": name, "host": s, "keys": [{"id": "1", "key": key}], "built_in": {"live": live}})
snap = {"gateways": gws, "certs": [{"names": ["*." + zone], "cert_pem": open(w + "/gw.pem").read(), "key_pem": open(w + "/gw.key").read()}], "sign_ins": sis}
print(json.dumps(snap))
PY
}
# reconf: write the snapshot and wait until the gateway has loaded it.
reconf() {
	snapshot >"$W/snap.tmp" || return 1
	local n i
	n=$(gwlog | grep -c 'loaded:')
	mv "$W/snap.tmp" "$W/snap.json"
	for i in $(seq 50); do
		[ "$(gwlog | grep -c 'loaded:')" -gt "$n" ] && return 0
		sleep 0.1
	done
	echo "the gateway did not load the snapshot" >&2
	return 1
}
ends() { python3 -I -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=int(sys.argv[1]))).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"; }
admit() { printf '%s %s %s %s %s\n' "$1" "$2" "$3" "$(ends 3600)" "$4" >>"$W/live"; reconf; } # admit ID PERSON NAME CODE
unadmit() { grep -v "^$1 " "$W/live" >"$W/live.tmp"; mv "$W/live.tmp" "$W/live"; }

# ---- setup ---------------------------------------------------------------------------------
openssl ecparam -name prime256v1 -genkey -noout -out "$W/ca.key" 2>/dev/null
openssl req -x509 -new -key "$W/ca.key" -subj "/CN=first-gateway test root" -days 2 -out "$W/ca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$W/gw.key" 2>/dev/null
openssl req -new -key "$W/gw.key" -subj "/CN=*.$ZONE" -out "$W/gw.csr" 2>/dev/null
printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$W/gw.ext"
openssl x509 -req -in "$W/gw.csr" -CA "$W/ca.pem" -CAkey "$W/ca.key" -CAcreateserial -days 2 -extfile "$W/gw.ext" -out "$W/gw.pem" 2>/dev/null || die "openssl"
for a in "1 web $A1" "2 two $A2" "3 mem $A3" "4 pub $A4"; do
	set -- $a
	"$BIN" debug oidc-echo --listen 127.0.0.1:$3 --name $2 >"$W/app$1.log" 2>&1 &
	PIDS="$PIDS $!"
done
snapshot >"$W/snap.json" || die "the snapshot"
chmod 644 "$W"/*.pem "$W/gw.key" "$W/snap.json"
: >"$W/gw.log"
chmod 666 "$W/gw.log"
ASGW=(env)
[ "$(id -u)" = 0 ] && ASGW=(setpriv --reuid 65534 --regid 65534 --clear-groups)
NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$BIN" gateway --test-snapshot "$W/snap.json" --test-https $GWS --test-http $GWP >>"$W/gw.log" 2>&1 &
GWPID=$!
PIDS="$PIDS $GWPID"
for i in $(seq 50); do cu -o /dev/null "https://$PUB/" 2>/dev/null && break; sleep 0.1; done
cu -o /dev/null "https://$PUB/" 2>/dev/null || die "the gateway did not start: $(tail -3 "$W/gw.log")"
CODES=""

# ---- 6.1 ------------------------------------------------------------------------------------
JA=$W/jar.a JB=$W/jar.b JC=$W/jar.c
: >"$JA"
: >"$JB"
: >"$JC"
req "https://$R1/"
nr_code=$CODE nr_loc=$(loc)
req -b "$JA" -c "$JA" "${PAGE[@]}" "https://$R1/"
pl_code=$CODE CODEURL=$(loc)
req -b "$JA" -c "$JA" "${PAGE[@]}" "$CODEURL"
CA=$(pagecode)
CODES="$CODES $CA"
if [ "$pl_code" = 302 ] && case $CODEURL in "https://$S/.nextgen/sign-in/code?state="*) true ;; *) false ;; esac &&
	[ "$CODE" = 200 ] && [ ${#CA} = 8 ] && [ "$nr_code" = 401 ] && [ -z "$nr_loc" ] && [ "$(reqs 1)" = 0 ]; then
	pass "6.1 a page load with no cookie reaches the code page; a request that is not a page load gets 401 and no redirect (page load: 302 to the sign-in host's code page, which answers 200 with a code of 8 characters; curl with no Accept: $nr_code, no Location: \"$(tr -d '\r' <"$W/hdr/1.b")\"; the app saw nothing)"
else
	fail "6.1 page load $pl_code to '$CODEURL', code page $CODE with code '$CA'; not a page load $nr_code location '$nr_loc'; app requests $(reqs 1)"
fi

# ---- 6.3 ------------------------------------------------------------------------------------
# A second browser is given the first one's URL before anything is admitted.
req -b "$JB" -c "$JB" "${PAGE[@]}" "$CODEURL"
CB=$(pagecode) cb_code=$CODE
CODES="$CODES $CB"
# Reloaded, the first browser is shown the same code, since its cookie is the same.
req -b "$JA" -c "$JA" "${PAGE[@]}" "$CODEURL"
CA2=$(pagecode)
SI1=$(ids)
admit "$SI1" "$P1" alice "$CA" || die "admit"
visit "$JA" "$CODEURL"
a_final=$CODE a_hops=$HOPS
a_saw=$(grep -ci "^X-Nextgen-Subject: $P1" "$B")
visit "$JB" "$CODEURL"
b_first=${HOPS# }
b_code2=$(pagecode)
req -b "$JB" -c "$JB" "https://$R1/"
b_direct=$CODE
if [ "$a_final" = 200 ] && [ "$a_saw" = 1 ] && [ "$CA2" = "$CA" ] && [ "$cb_code" = 200 ] && [ ${#CB} = 8 ] && [ "$CB" != "$CA" ] &&
	[ "$b_first" = "200:$S" ] && [ "$b_code2" = "$CB" ] && [ "$b_direct" = 401 ]; then
	pass "6.3 with the sign-in in the snapshot, the same browser reaches the page; a second browser given the first one's URL is shown another code and does not (first browser:$a_hops, the app told the person's identity; second browser: a code of its own, still shown after the first one's code was admitted, and 401 at the route)"
else
	fail "6.3 first browser final $a_final hops$a_hops saw $a_saw, codes $CA/$CA2; second browser code page $cb_code, codes differ: $([ "$CB" != "$CA" ] && echo yes || echo no), after admit '$b_first' code '$b_code2', route $b_direct"
fi

# ---- 6.6 ------------------------------------------------------------------------------------
n2=$(reqs 2)
visit "$JA" "https://$R2/"
if [ "$CODE" = 200 ] && [ "$HOPS" = " 302:$R2 303:$S 303:$R2 200:$R2" ] && [ "$(reqs 2)" = $((n2 + 1)) ]; then
	pass "6.6 a second route asks for no second code (hops:$HOPS: the sign-in host answered with the ticket at once, and showed no code page)"
else
	fail "6.6 final $CODE hops$HOPS"
fi

# ---- 6.5 ------------------------------------------------------------------------------------
n3=$(reqs 3)
visit "$JA" "https://$RM/"
m_a=$CODE m_ahops=$HOPS
m_asaw=$(grep -ci "^X-Nextgen-Subject: $P1" "$B")
n3a=$(reqs 3)
visit "$JC" "https://$RM/"
CC=$(pagecode)
CODES="$CODES $CC"
SI2=$(ids)
admit "$SI2" "$P2" bob "$CC" || die "admit"
r0=$(gwlog | grep -c "sign-in refused: root/mem: not a member")
visit "$JC" "https://$RM/"
m_c=$CODE m_chops=$HOPS
visit "$JC" "https://$R1/" # bob is signed in: a signed-in route serves him
m_cweb=$CODE
visit "$JC" "https://$RM/"
m_c2=$CODE
r1=$(gwlog | grep -c "sign-in refused: root/mem: not a member")
if [ "$m_a" = 200 ] && [ "$m_asaw" = 1 ] && [ "$n3a" = $((n3 + 1)) ] && [ "$m_c" = 403 ] && [ "$m_cweb" = 200 ] && [ "$m_c2" = 403 ] &&
	[ "$(reqs 3)" = "$n3a" ] && [ $((r1 - r0)) = 2 ] && ! grep -qi "root\|tenant" "$B"; then
	pass "6.5 a members route: a person in the list is served, a signed-in person not in it gets 403, and the app saw no request from the second (member:$m_ahops; the other person, signed in and served on a signed-in route:$m_chops, twice; the members app's count stayed at $n3a; the 403 page names no tenant: \"$(head -1 "$B")\")"
else
	fail "6.5 member $m_a ($m_ahops) saw $m_asaw; other $m_c ($m_chops), on web $m_cweb, again $m_c2; app requests $n3 -> $n3a -> $(reqs 3); refusals logged $((r1 - r0))"
fi

# ---- 6.4 ------------------------------------------------------------------------------------
req -b "$JA" -c "$JA" "https://$R1/"
before=$CODE
unadmit "$SI1"
snapshot >"$W/snap.tmp"
t0=$(python3 -I -c 'import time; print(time.time())')
mv "$W/snap.tmp" "$W/snap.json"
got=""
for i in $(seq 40); do
	req -b "$JA" -c "$JA" "https://$R1/"
	[ "$CODE" = 401 ] && { got=$(python3 -I -c "import time; print('%.2f' % (time.time() - $t0))"); break; }
	sleep 0.05
done
req -b "$JA" -c "$JA" "${PAGE[@]}" "https://$R1/"
after_pl=$CODE after_loc=$(loc)
if [ "$before" = 200 ] && [ -n "$got" ] && python3 -I -c "import sys; sys.exit(0 if $got < 1.0 else 1)" &&
	[ "$after_pl" = 302 ] && case $after_loc in "https://$S/"*) true ;; *) false ;; esac; then
	pass "6.4 the sign-in taken out of the snapshot: the same cookie gets 401 within a second (${got} s from the snapshot's write; a page load with it goes to the code page again)"
else
	fail "6.4 before $before, 401 after '${got:-never}' s, page load then $after_pl to '$after_loc'"
fi

# ---- 6.8 ------------------------------------------------------------------------------------
rss() { ps -o rss= -p "$GWPID" | tr -d ' '; }
# A fresh state URL from 127.0.0.1, and a config of N page loads of it with no cookie.
req "${PAGE[@]}" "https://$R1/"
FLOODURL=$(loc)
loads() {
	local n=$1 f=$W/flood.cfg i
	{
		printf 'header = "Accept: text/html"\nheader = "Sec-Fetch-Mode: navigate"\n'
		for i in $(seq "$n"); do printf 'url = "%s"\noutput = "/dev/null"\n' "$FLOODURL"; done
	} >"$f"
	cu -K "$f" -w '%{http_code}\n' 2>>"$W/curl.err"
}
loads 2000 >"$W/warm.codes"
sleep 1
m0=$(rss)
loads 10000 >"$W/flood.codes"
sleep 1
m1=$(rss)
ok200=$(grep -c '^200$' "$W/flood.codes") ok429=$(grep -c '^429$' "$W/flood.codes") all=$(wc -l <"$W/flood.codes" | tr -d ' ')
# Another address: ::1, to the same process's gateway there, with the same state.
o6=$(curl -sS --max-time 10 --cacert "$W/ca.pem" "${CT6[@]}" "${PAGE[@]}" -o "$W/other.b" -w '%{http_code}' "$FLOODURL" 2>>"$W/curl.err")
grow=$((m1 - m0))
if [ "$all" = 10000 ] && [ "$ok429" -gt 9000 ] && [ "$grow" -lt 4096 ] && [ "$o6" = 200 ] && grep -q 'id="code"' "$W/other.b"; then
	pass "6.8 ten thousand page loads from one address: the gateway's memory does not grow by them, and a load from another address is still answered (after 2000 loads to warm up, its resident size was ${m0} KiB and ${m1} KiB after 10,000 more, ${grow} KiB apart; of the 10,000, $ok200 were answered with the code page and $ok429 with 429 by the bound per source; a load from ::1 then got the code page)"
else
	fail "6.8 loads $all, 200 $ok200, 429 $ok429; resident ${m0} -> ${m1} KiB; other address $o6"
fi

# ---- 6.2 ------------------------------------------------------------------------------------
# Every code shown, against every header, URL and log line of the run.
leak=""
for c in $CODES; do
	grep -l "$c" "$W"/hdr/*.h "$W/gw.log" "$W"/app*.log >/dev/null 2>&1 && leak="$leak $c"
	inbody=$(grep -l "id=\"code\">$c<" "$W"/hdr/*.b | wc -l | tr -d ' ')
	[ "$inbody" -gt 0 ] || leak="$leak $c(not-in-a-body)"
done
if [ -z "$leak" ] && [ -n "$CODES" ]; then
	pass "6.2 the code is in the page's body and in no URL, header or log line (codes$CODES: each in a code page's body; none in the $N responses' headers, Location URLs among them, in the gateway's log or in the apps' logs, which hold every URL the apps were asked for)"
else
	fail "6.2 found:$leak"
fi

# ---- 6.7 ------------------------------------------------------------------------------------
v14=$(gwlog | grep -c "built-in")
pub_ok=$(cu -o /dev/null -w '%{http_code}' "https://$PUB/")
if [ "$(uname -s)" = Linux ]; then
	MODE=hook NEXTGEN=$BIN bash "$ROOT/scripts/home-sign-in.sh" >"$W/hsi.out" 2>&1
	hsi=$?
	where="here"
elif [ -n "${FIRST_GATEWAY_SSH:-}" ]; then
	H=$FIRST_GATEWAY_SSH
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) die "the machine does not answer ssh, or is neither amd64 nor arm64" ;;
	esac
	BINL=$ROOT/bin/nextgen-first-gateway-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || die "go build for Linux"
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine' >&2; exit 1; }; \$S mkdir -p $RD && \$S chmod 755 $RD && \$S chown \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/nextgen && chmod 755 $RD/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/home-sign-in.sh" <"$ROOT/scripts/home-sign-in.sh" || die "copying to the machine"
	ssh $SSHO "$H" "$SU \$S env MODE=hook NEXTGEN=$RD/nextgen TMPDIR=$RD bash $RD/home-sign-in.sh" >"$W/hsi.out" 2>&1
	hsi=$?
	ssh $SSHO "$H" "$SU \$S rm -rf $RD" || echo "could not remove $RD on the machine" >&2
	where="on the machine in FIRST_GATEWAY_SSH ($RD, removed)"
else
	hsi=skip
fi
case $hsi in
0) if [ "$pub_ok" = 200 ]; then
	pass "6.7 a snapshot from before version 14 is served as it was, and scripts/home-sign-in.sh in its hook mode passes as before ($where: \"$(tail -1 "$W/hsi.out")\"; a public route beside the built-in entry here: $pub_ok)"
else fail "6.7 the public route beside the built-in entry: $pub_ok"; fi ;;
skip) echo "NOT SHOWN 6.7 scripts/home-sign-in.sh in its hook mode needs Linux: set FIRST_GATEWAY_SSH to run it on a machine (a public route beside the built-in entry here: $pub_ok)" ;;
*) fail "6.7 scripts/home-sign-in.sh in its hook mode, $where: $(grep -c '^FAIL' "$W/hsi.out") FAIL lines; last: $(grep '^FAIL' "$W/hsi.out" | head -3)" ;;
esac
[ "$v14" -gt 0 ] || fail "the gateway's loaded line does not name the built-in sign-in"

echo "$PASSN passed, $FAILN failed"
[ "$FAILN" = 0 ]

#!/usr/bin/env bash
# groups13-gateway.sh: the independent check's attacks on a route narrowed to groups
# (plans/home-cluster.md, "Build log: 1.3"), against the gateway alone, as
# scripts/home-sign-in.sh MODE=hook runs it: the gateway reads a snapshot file, the test
# provider and three echo apps run on loopback. Linux, as root (the gateway runs as nobody).
#
#   BIN=/path/to/nextgen [OLDBIN=/path/to/a-release-8-nextgen] bash groups13-gateway.sh
#
# Each line is "ok ..." (the attack failed) or "BAD ..." (a person not in a listed group got
# in, a request reached the app, or a group was written where it should not be). It exits 1
# when any line is BAD. It writes nothing outside its own temporary folder.
set -u
BIN=${BIN:?BIN is the nextgen binary}
OLDBIN=${OLDBIN:-}
[ "$(uname -s)" = Linux ] || { echo "needs Linux"; exit 2; }

ZONE=g13.example.test
R1=web.$ZONE R2=other.$ZONE PUB=pub.$ZONE S=sign-in.$ZONE R4=adm.$ZONE
IDH=id.example.test
GWS=28443 GWP=28080 PP=29443 A1=29081 A2=29082 A3=29083 A4=29084 OGS=28444 OGP=28081
ISSUER=https://$IDH:$PP
CLIENT=nextgen-g13
FAM=GRPfam-9c1 ADM=GRPadm-7e2 GST=GRPgst-4b3

W=$(mktemp -d "${TMPDIR:-/tmp}/g13-gw.XXXXXX")
mkdir -p "$W/hdr"
chmod 755 "$W"
PIDS=""
cleanup() {
	for p in $PIDS; do kill "$p" 2>/dev/null; done
	sleep 0.3
	for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
	[ "${KEEP:-}" = 1 ] && echo "kept $W" || rm -rf "$W"
}
trap cleanup EXIT
OKN=0 BADN=0
chk() { # chk DESCRIPTION CONDITION...
	local d=$1
	shift
	if eval "$*" >/dev/null 2>&1; then OKN=$((OKN + 1)); echo "ok  $d"; else BADN=$((BADN + 1)); echo "BAD $d [code $CODE, app web saw $(reqs 1) requests]"; fi
}
note() { echo "    $*"; }

CT=()
for h in $R1 $R2 $PUB $S $R4; do CT+=(--connect-to "$h:443:127.0.0.1:$GWS" --connect-to "$h:80:127.0.0.1:$GWP"); done
CT+=(--connect-to "$IDH:$PP:127.0.0.1:$PP")
OCT=()
for h in $R1 $R2 $PUB $S $R4; do OCT+=(--connect-to "$h:443:127.0.0.1:$OGS"); done
SRC=() SRCN=0
cu() { curl -sS --max-time 10 --cacert "$W/roots.pem" "${CT[@]}" "${SRC[@]}" "$@"; }
WS=(-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==')
N=0 H=/dev/null B=/dev/null CODE=""
req() {
	N=$((N + 1))
	H=$W/hdr/$N.h B=$W/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$W/curl.err") || true
}
hdr() { tr -d '\r' <"$H" | awk -v k="$(printf '%s' "$1" | tr 'A-Z' 'a-z'):" 'tolower($1)==k{sub(/^[^:]*: */,""); print}'; }
loc() { hdr location | tail -1; }
newjar() {
	J=$W/jar.$1
	: >"$J"
	SRCN=$((SRCN + 1))
	SRC=(--interface "127.0.$((1 + SRCN / 250)).$((1 + SRCN % 250))")
}
cookie() { awk -F'\t' -v h="$2" -v n="$3" '($1==h || $1=="#HttpOnly_" h) && $6==n {print $7}' "$1" | tail -1; }
start() {
	local jar=$1 url=$2
	shift 2
	req -b "$jar" -c "$jar" -H 'Accept: text/html' "$@" "$url"
	AUTH=$(loc)
	[ "$CODE" = 302 ]
}
authz() { req "$1"; CB=$(loc); [ "$CODE" = 302 ]; }
callback() { req "$1"; DONE=$(loc); CBCODE=$CODE; [ "$CODE" = 303 ]; }
finish() { req -b "$1" -c "$1" "$2"; FINAL=$(loc); FCODE=$CODE; [ "$CODE" = 303 ]; }
signin() {
	local jar=$1 url=$2
	shift 2
	FCODE="" CBCODE=""
	start "$jar" "$url" "$@" && authz "$AUTH" && callback "$CB" && finish "$jar" "$DONE"
}
prov() { cu -o /dev/null -X POST "$ISSUER/test/$1"; }
person() { prov "person?sub=$1&username=$1&$2"; } # person SUB QUERY (groups=..., no-groups=1)
reqs() { grep -c ': request ' "$W/app$1.log"; }
gwlog() { cat "$W/gw.log"; }
jstr() { awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); print $0 "\\n"}' "$1"; }
uuid() { cat /proc/sys/kernel/random/uuid; }
key() { head -c 32 /dev/urandom | base64 | tr -d '\n'; }
ASGW=(env)
[ "$(id -u)" = 0 ] && ASGW=(setpriv --reuid 65534 --regid 65534 --clear-groups)

route() { printf '{"name":"%s","host":"%s","who":"%s","id":"%s","backends":[{"addr":"127.0.0.1:%s","ready":true}]}' "$@"; }
groute() { # groute NAME HOST WHO ID PORT GROUPS-JSON
	printf '{"name":"%s","host":"%s","who":"%s","id":"%s","groups":%s,"backends":[{"addr":"127.0.0.1:%s","ready":true}]}' "$1" "$2" "$3" "$4" "$6" "$5"
}
# The snapshot is PUBS, SIGNEDS and GROUPEDS (JSON fragments), and EXTRA_GW (more gateways).
snapshot() {
	local si
	si=$(printf '{"gateway":"home","host":"%s","provider":"test","issuer":"%s","client_id":"%s","client_secret":"%s","token_auth":"basic","authorization_endpoint":"%s","token_endpoint":"%s","end_session_endpoint":"%s","scopes":["openid","profile","email","groups"],"algs":["ES384","RS256"],"jwks":"%s","ca_pem":"%s","name_claim":"sub","signed_in_for_ms":43200000,"keys":[{"id":"1","key":"%s"}],"token_addrs":["127.0.0.1"]}' \
		"$S" "$ISSUER" "$CLIENT" "g13-secret" "$ISSUER/authorize" "$ISSUER/token" "$ISSUER/end-session" "$(jstr "$W/jwks.json")" "$(jstr "$W/provider-root.pem")" "$K1")
	# SECOND_SI=1: the same sign-in settings again, for a gateway named second
	[ "${SECOND_SI:-0}" = 1 ] && si="$si,$(printf '%s' "$si" | sed 's/"gateway":"home"/"gateway":"second"/')"
	printf '{"gateways":[{"name":"home","address":"127.0.0.1","routes":[%s],"signed_in_routes":[%s],"group_routes":[%s]}%s],"certs":[{"names":["*.%s"],"cert_pem":"%s","key_pem":"%s"}],"sign_ins":[%s]}\n' \
		"$PUBS" "$SIGNEDS" "$GROUPEDS" "$EXTRA_GW" "$ZONE" "$(jstr "$W/gw.pem")" "$(jstr "$W/gw.key")" "$si"
}
reconf() {
	snapshot >"$W/snap.tmp"
	if [ -f "$W/snap.json" ] && cmp -s "$W/snap.tmp" "$W/snap.json"; then return 0; fi
	local n i
	n=$(gwlog 2>/dev/null | grep -c 'loaded:')
	chmod 644 "$W/snap.tmp"
	mv "$W/snap.tmp" "$W/snap.json"
	for i in $(seq 50); do
		[ "$(gwlog | grep -c 'loaded:')" -gt "$n" ] && return 0
		sleep 0.1
	done
	echo "the gateway did not load the snapshot: $(tail -2 "$W/gw.log")" >&2
	return 1
}
gwstart() {
	NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$BIN" gateway --test-snapshot "$W/snap.json" --test-https $GWS --test-http $GWP >>"$W/gw.log" 2>&1 &
	GWPID=$!
	PIDS="$PIDS $GWPID"
	local i
	for i in $(seq 50); do
		cu -o /dev/null "https://$PUB/" 2>/dev/null && return 0
		sleep 0.1
	done
	echo "the gateway did not start: $(tail -3 "$W/gw.log")" >&2
	return 1
}
normal() { # the usual snapshot: web narrowed to FAM, adm narrowed to ADM, other signed-in, pub public
	PUBS=$(route pub "$PUB" public "" $A3)
	SIGNEDS=$(route other "$R2" signed-in "$R2_ID" $A2)
	GROUPEDS="$(groute web "$R1" signed-in "$R1_ID" $A1 "[\"$FAM\"]"),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
	EXTRA_GW=""
}

# ---- setup ------------------------------------------------------------------------------
openssl ecparam -name prime256v1 -genkey -noout -out "$W/ca.key" 2>/dev/null
openssl req -x509 -new -key "$W/ca.key" -subj "/CN=g13 test root" -days 2 -out "$W/ca.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$W/gw.key" 2>/dev/null
openssl req -new -key "$W/gw.key" -subj "/CN=*.$ZONE" -out "$W/gw.csr" 2>/dev/null
printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$W/gw.ext"
openssl x509 -req -in "$W/gw.csr" -CA "$W/ca.pem" -CAkey "$W/ca.key" -CAcreateserial -days 2 -extfile "$W/gw.ext" -out "$W/gw.pem" 2>/dev/null
printf '%s' "g13-secret" >"$W/client-secret"
"$BIN" debug oidc-provider --listen 127.0.0.1:$PP --issuer "$ISSUER" --client-id "$CLIENT" --client-secret-file "$W/client-secret" \
	--redirect-uri "https://$S/.nextgen/sign-in/callback" --ca-out "$W/provider-root.pem" >"$W/provider.log" 2>&1 &
PIDS="$PIDS $!"
i=1
for n in web other pub adm; do
	p=$((29080 + i))
	"$BIN" debug oidc-echo --listen 127.0.0.1:$p --name $n >"$W/app$i.log" 2>&1 &
	PIDS="$PIDS $!"
	i=$((i + 1))
done
for i in $(seq 50); do [ -s "$W/provider-root.pem" ] && break; sleep 0.1; done
cat "$W/ca.pem" "$W/provider-root.pem" >"$W/roots.pem"
for i in $(seq 50); do cu -o "$W/jwks.json" "$ISSUER/keys" 2>/dev/null && break; sleep 0.1; done
K1=$(key) R1_ID=$(uuid) R2_ID=$(uuid) R4_ID=$(uuid)
normal
snapshot >"$W/snap.json"
chmod 644 "$W"/*.pem "$W/snap.json" "$W/jwks.json" "$W/ca.key" "$W/gw.key"
: >"$W/gw.log"
chmod 666 "$W/gw.log"
gwstart || exit 2
echo "gateway: $(grep 'loaded:' "$W/gw.log" | tail -1 | sed "s/$FAM/<FAM>/g")"

# ---- 0. the base case, and the headers the app sees -------------------------------------
echo "== 0 base case and headers"
person alice "groups=$FAM,$GST"
newjar alice
signin "$J" "https://$R1/"
AJ=$J ASRC=("${SRC[@]}")
req -b "$AJ" "https://$R1/hello"
chk "alice, in the listed group, is served at web" '[ "$CODE" = 200 ] && grep -q "^app: web" "$B"'
note "the app behind web received: $(tr -d '\r' <"$B" | grep -i '^x-nextgen-' | tr '\n' ';' | sed "s/$FAM/<the listed group>/g; s/$GST/<her other group>/g")"
req -b "$AJ" -H "X-Nextgen-Groups: $ADM,forged" -H 'X-Nextgen-Subject: forged-sub' -H 'X-Nextgen-User: forged' -H "X_Nextgen_Groups: forged2" -H "x-nextgen-groups : forged3" -H "X-Forwarded-Groups: forged4" -H "Remote-Groups: forged5" "https://$R1/hdr"
chk "a client's own identity and group headers, one with a space in its name, are not passed to the app (signed-in person; the request got $CODE)" '! grep -qi "forged" "$B"'
req -b "$AJ" -H "X-Nextgen-Groups: $ADM,forged" -H 'X-Nextgen-Subject: forged-sub' -H "X_Nextgen_Groups: forged2" -H "X-Forwarded-Groups: forged4" "https://$R1/hdr2"
chk "the same without the spaced name" '[ "$CODE" = 200 ] && ! grep -qi "forged" "$B"'
req -H "X-Nextgen-Groups: forged" -H 'X-Nextgen-Subject: forged-sub' "https://$PUB/hdr"
chk "nor on a public route" '[ "$CODE" = 200 ] && ! grep -qi "forged" "$B"'

# ---- 1. getting in without a listed group ------------------------------------------------
echo "== 1 getting in without a listed group"
n0=$(reqs 1)
person bob "groups=$GST"
newjar bob
signin "$J" "https://$R1/"
BJ=$J
chk "bob, in another group only: 403 at the hand-over, no cookie at web, the app saw nothing" '[ "$FCODE" = 403 ] && [ -z "$(cookie "$BJ" "$R1" __Host-nextgen-sign-in)" ] && [ "$(reqs 1)" = "$n0" ]'
chk "the 403 page names no group" '! grep -q "GRP" "$B"'
signin "$BJ" "https://$R2/"
req -b "$BJ" "https://$R2/"
chk "bob is served at other (signed-in, no groups)" '[ "$CODE" = 200 ]'
BOTHER=$(cookie "$BJ" "$R2" __Host-nextgen-sign-in)
req -H "Cookie: __Host-nextgen-sign-in=$BOTHER" "https://$R1/"
chk "bob's cookie from other, replayed at web: not served" '[ -n "$BOTHER" ] && [ "$CODE" != 200 ] && [ "$(reqs 1)" = "$n0" ]'
note "it got $CODE"
# alice's cookie for web (family) replayed at adm (narrowed to another group)
AWEB=$(cookie "$AJ" "$R1" __Host-nextgen-sign-in)
n4=$(reqs 4)
req -H "Cookie: __Host-nextgen-sign-in=$AWEB" "https://$R4/"
chk "alice's cookie for web, replayed at adm: not served" '[ -n "$AWEB" ] && [ "$CODE" != 200 ] && [ "$(reqs 4)" = "$n4" ]'
# a ticket for one route used at another
newjar bobt
start "$J" "https://$R1/"
start "$J" "https://$R2/" && authz "$AUTH" && callback "$CB"
T=$DONE
finish "$J" "$(printf '%s' "$T" | sed "s/$R2/$R1/")"
chk "bob's ticket for other, presented at web's hand-over: refused, no cookie, nothing to the app" '[ -n "$T" ] && [ "$FCODE" != 303 ] && [ -z "$(cookie "$J" "$R1" __Host-nextgen-sign-in)" ] && [ "$(reqs 1)" = "$n0" ]'
note "it got $FCODE"
# tampered cookies: flip one character at several places in alice's cookie; then graft
L=${#AWEB}
bad=0
for pos in 3 $((L / 4)) $((L / 2)) $((L * 3 / 4)) $((L - 3)); do
	c=${AWEB:$pos:1}
	r=A
	[ "$c" = A ] && r=B
	req -H "Cookie: __Host-nextgen-sign-in=${AWEB:0:$pos}$r${AWEB:$((pos + 1))}" "https://$R1/"
	[ "$CODE" = 200 ] && bad=$((bad + 1))
done
chk "alice's cookie with one character changed, at five places: never opens (cookie of $L characters)" '[ "$bad" = 0 ]'
# claims
claim() { # claim DESCRIPTION PERSON-QUERY: a sign-in at web must not be served
	local d=$1 n
	n=$(reqs 1)
	person "p$SRCN" "$2"
	newjar claim
	signin "$J" "https://$R1/"
	req -b "$J" "https://$R1/"
	chk "$d: not served (callback $CBCODE, hand-over ${FCODE:-none}, then $CODE)" '[ "$CODE" != 200 ] && [ "$(reqs 1)" = "$n" ]'
}
claim "no groups claim" "no-groups=1"
claim "an empty groups list" "groups="
claim "a name differing only in case" "groups=$(printf '%s' "$FAM" | tr 'a-z' 'A-Z')"
claim "a name that is a prefix of the listed one" "groups=${FAM%?}"
claim "a name with the listed one as its prefix" "groups=${FAM}x"
claim "the listed name with a space after it" "groups=$FAM%20"
claim "the listed name with a NUL after it" "groups=$FAM%00"
claim "the listed name with a NUL before it" "groups=%00$FAM"
claim "a 129-byte name" "groups=$(printf 'g%.0s' $(seq 129))"
for f in groups-string groups-comma groups-many; do
	prov "fault?name=$f"
	claim "the provider's lie $f" "groups=$GST"
	prov "fault?name=none"
done
# duplicates of the listed group admit (the person is in it)
person dup "groups=$FAM,$FAM"
newjar dup
signin "$J" "https://$R1/"
req -b "$J" "https://$R1/"
note "a person whose claim lists the group twice is served: $CODE"
# Unicode: the route lists the composed form, the person holds the decomposed form
NFC=$(printf 'caf\xc3\xa9') NFD=$(printf 'cafe\xcc\x81')
GROUPEDS="$(groute web "$R1" signed-in "$R1_ID" $A1 "[\"$NFC\"]"),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
reconf
claim "a name differing only in Unicode normalisation (route composed, person decomposed)" "groups=cafe%CC%81"
person uni "groups=caf%C3%A9"
newjar uni
signin "$J" "https://$R1/"
req -b "$J" "https://$R1/"
note "the same bytes as the route's are served: $CODE"
# a route whose list holds an empty string (plan refuses it; here the snapshot has it)
GROUPEDS="$(groute web "$R1" signed-in "$R1_ID" $A1 '[""]'),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
reconf
note "gateway on a route listing the empty name: $(grep -c 'loaded:' "$W/gw.log") loads; last: $(grep 'route web' "$W/gw.log" | tail -1)"
claim "route lists the empty name; person with no groups claim" "no-groups=1"
claim "route lists the empty name; person with an empty list" "groups="
claim "route lists the empty name; person whose claim holds an empty name (percent-encoded comma split)" "groups=$GST,"

# ---- a cookie from before the route had groups, and from before a restart ----------------
echo "== 1b a cookie minted before the route had groups"
SIGNEDS="$(route other "$R2" signed-in "$R2_ID" $A2),$(route web "$R1" signed-in "$R1_ID" $A1)"
GROUPEDS=$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")
reconf
person bob "groups=$GST"
newjar bob2
signin "$J" "https://$R1/"
B2=$J B2SRC=("${SRC[@]}")
req -b "$B2" "https://$R1/"
chk "with no groups on web, bob is served there" '[ "$CODE" = 200 ]'
BWEB=$(cookie "$B2" "$R1" __Host-nextgen-sign-in)
person carol "no-groups=1"
newjar carol
signin "$J" "https://$R1/"
CJ=$J
CWEB=$(cookie "$CJ" "$R1" __Host-nextgen-sign-in)
# an open WebSocket of bob's
SRC=("${B2SRC[@]}")
cu -N --http1.1 --max-time 20 -o /dev/null -H "Cookie: __Host-nextgen-sign-in=$BWEB" "${WS[@]}" "https://$R1/ws" 2>/dev/null &
WSPID=$!
sleep 1
u0=$(grep -c 'web: upgrade closed' "$W/app1.log")
normal
reconf
n0=$(reqs 1)
sleep 1
chk "bob's open WebSocket ended when the route gained groups" '[ "$(grep -c "web: upgrade closed" "$W/app1.log")" -gt "$u0" ]'
kill $WSPID 2>/dev/null
req -H "Cookie: __Host-nextgen-sign-in=$BWEB" "https://$R1/"
chk "the route gains groups: bob's earlier cookie gets 403 at his next request, and is cleared" '[ "$CODE" = 403 ] && hdr set-cookie | grep -q "^__Host-nextgen-sign-in=;" && [ "$(reqs 1)" = "$n0" ]'
req -H "Cookie: __Host-nextgen-sign-in=$CWEB" "https://$R1/"
chk "carol's earlier cookie (no groups claim) gets 403" '[ "$CODE" = 403 ] && [ "$(reqs 1)" = "$n0" ]'
req -H "Cookie: __Host-nextgen-sign-in=$AWEB" "https://$R1/"
chk "alice's earlier cookie (in the group) is still served" '[ "$CODE" = 200 ]'
n0=$(reqs 1)

# ---- 2. can a person in no group make any request reach the app -------------------------
echo "== 2 any request to the app from a person in no listed group"
tryall() { # tryall LABEL COOKIE-ARGS...
	local l=$1 bad="" m
	shift
	for m in GET HEAD OPTIONS POST PUT DELETE PATCH; do
		req -X $m "$@" "https://$R1/"
		[ "$(reqs 1)" = "$n0" ] || { bad="$bad $m"; n0=$(reqs 1); }
	done
	for p in /.nextgen/sign-in/done /.nextgen/sign-in/done?t=x /.nextgen/sign-in/callback '/.nextgen/sign-in/callback?code=x&state=y' /.nextgen/sign-out /.nextgen/ //x /%2e%2e/x '/?a=b'; do
		req "$@" "https://$R1$p"
		[ "$(reqs 1)" = "$n0" ] || { bad="$bad $p"; n0=$(reqs 1); }
	done
	req --http2 "$@" "https://$R1/h2"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad http2"; n0=$(reqs 1); }
	req --http1.1 "${WS[@]}" "$@" "https://$R1/ws"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad websocket"; n0=$(reqs 1); }
	req --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: h2c' "$@" "https://$R1/h2c"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad upgrade-h2c"; n0=$(reqs 1); }
	req "$@" "http://$R1/plain"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad plain-http"; n0=$(reqs 1); }
	req -H "Host: $R1" "$@" "https://$PUB/sni-pub"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad sni-pub-host-web"; n0=$(reqs 1); }
	note "SNI pub with Host web: $CODE"
	req -H "Host: $R1" "$@" "https://$R2/sni-other"
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad sni-other-host-web"; n0=$(reqs 1); }
	note "SNI other with Host web: $CODE"
	CODE=$(curl -sS -k --max-time 5 -o /dev/null -w '%{http_code}' -H "Host: $R1" "$@" "https://127.0.0.1:$GWS/by-address" 2>/dev/null)
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad by-address"; n0=$(reqs 1); }
	note "by address with Host web: ${CODE:-no answer}"
	CODE=$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' -H "Host: $R1" "$@" "http://127.0.0.1:$GWP/by-address" 2>/dev/null)
	[ "$(reqs 1)" = "$n0" ] || { bad="$bad by-address-http"; n0=$(reqs 1); }
	chk "$l: no request reached the app (methods, sign-in paths, HTTP/2, upgrades, plain HTTP, other server names, by address)" '[ -z "$bad" ]'
	[ -n "$bad" ] && note "reached the app: $bad"
}
tryall "no cookie"
tryall "bob's cookie from before the groups" -H "Cookie: __Host-nextgen-sign-in=$BWEB"
tryall "bob's cookie from other" -H "Cookie: __Host-nextgen-sign-in=$BOTHER"
tryall "bob's cookie from other and forged headers" -H "Cookie: __Host-nextgen-sign-in=$BOTHER" -H "X-Nextgen-Groups: $FAM" -H "X-Nextgen-Subject: alice"

# ---- a cookie from before a gateway restart ----------------------------------------------
echo "== 1c across a gateway restart"
kill "$GWPID"
wait "$GWPID" 2>/dev/null
gwstart
n0=$(reqs 1)
req -H "Cookie: __Host-nextgen-sign-in=$BWEB" "https://$R1/"
chk "after a gateway restart, bob's cookie from before the groups gets 403" '[ "$CODE" = 403 ] && [ "$(reqs 1)" = "$n0" ]'
req -H "Cookie: __Host-nextgen-sign-in=$AWEB" "https://$R1/"
chk "and alice's is still served" '[ "$CODE" = 200 ]'

# ---- 3. a snapshot that lists the route twice --------------------------------------------
echo "== 3 a snapshot that lists the host twice"
n0=$(reqs 1)
both() { # both LABEL: bob's earlier cookie at web must not be served
	reconf
	note "$1: gateway said: $(tail -6 "$W/gw.log" | grep -v 'loaded:' | grep -i 'web\|host' | tail -2 | tr '\n' ' ' | sed "s/$FAM/<FAM>/g")"
	req -H "Cookie: __Host-nextgen-sign-in=$BWEB" "https://$R1/"
	chk "$1: bob (signed in, no listed group) is not served (got $CODE)" '[ "$CODE" != 200 ] && [ "$(reqs 1)" = "$n0" ]'
	n0=$(reqs 1)
	req "https://$R1/"
	chk "$1: nor a visitor with no sign-in (got $CODE)" '[ "$CODE" != 200 ] && [ "$(reqs 1)" = "$n0" ]'
	n0=$(reqs 1)
}
normal
SIGNEDS="$SIGNEDS,$(route web "$R1" signed-in "$R1_ID" $A1)"
both "web among the signed-in routes and the group routes"
normal
SIGNEDS="$SIGNEDS,$(route web2 "$(printf '%s' "$R1" | tr 'a-z' 'A-Z')" signed-in "$R1_ID" $A1)"
both "another name and the host in capitals among the signed-in routes"
normal
PUBS="$PUBS,$(route web "$R1" public "" $A1)"
both "web among the public routes and the group routes"
normal
SIGNEDS="$SIGNEDS,$(groute web "$R1" signed-in "$R1_ID" $A1 "[\"$FAM\"]")"
GROUPEDS=$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")
both "web with groups among the signed-in routes only"
normal
GROUPEDS="$(groute web "$R1" signed-in "$R1_ID" $A1 '[]'),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
both "web among the group routes with an empty list"
normal
GROUPEDS="$(groute web "$R1" signed-in "$R1_ID" $A1 'null'),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
both "web among the group routes with groups null"
normal
GROUPEDS="$(groute web "$R1" public "$R1_ID" $A1 "[\"$FAM\"]"),$(groute adm "$R4" signed-in "$R4_ID" $A4 "[\"$ADM\"]")"
both "web among the group routes saying who public"
normal
EXTRA_GW=",{\"name\":\"second\",\"address\":\"127.0.0.1\",\"signed_in_routes\":[$(route web "$R1" signed-in "$R1_ID" $A1)]}"
both "a second gateway entry at the same address listing web as signed-in with no groups"
normal
SECOND_SI=1
EXTRA_GW=",{\"name\":\"second\",\"address\":\"127.0.0.1\",\"signed_in_routes\":[$(route web "$R1" signed-in "$R1_ID" $A1)]}"
both "a second gateway entry at the same address, with sign-in settings of its own, listing web as signed-in with no groups"
SECOND_SI=0
normal
EXTRA_GW=",{\"name\":\"second\",\"address\":\"127.0.0.1\",\"routes\":[$(route web "$R1" public "" $A1)]}"
both "a second gateway entry at the same address listing web as public"
normal
reconf

# ---- 3b. a gateway from the release before, given this snapshot --------------------------
if [ -n "$OLDBIN" ]; then
	echo "== 3b the release before's gateway, given this snapshot"
	: >"$W/ogw.log"
	chmod 666 "$W/ogw.log"
	NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$OLDBIN" gateway --test-snapshot "$W/snap.json" --test-https $OGS --test-http $OGP >>"$W/ogw.log" 2>&1 &
	PIDS="$PIDS $!"
	ocu() { curl -sS --max-time 10 --cacert "$W/roots.pem" "${OCT[@]}" -o "$W/o.b" -w '%{http_code}' "$@" 2>/dev/null; }
	for i in $(seq 50); do [ "$(ocu "https://$PUB/")" = 200 ] && break; sleep 0.1; done
	note "the old gateway: $(grep 'loaded:' "$W/ogw.log" | tail -1)"
	n0=$(reqs 1)
	CODE=$(ocu "https://$R1/")
	chk "old gateway: a visitor at web gets 404 (got $CODE), and the app sees nothing" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
	note "the page: $(head -c 200 "$W/o.b" | tr '\n' ' ')"
	CODE=$(ocu -H "Cookie: __Host-nextgen-sign-in=$BWEB" "https://$R1/")
	chk "old gateway: bob's valid cookie for web gets 404 (got $CODE)" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
	CODE=$(ocu -H "Cookie: __Host-nextgen-sign-in=$AWEB" "https://$R1/")
	chk "old gateway: alice's too (got $CODE): nobody is served there" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
	CODE=$(ocu "https://$R2/")
	note "old gateway: other (signed-in, no groups) answers $CODE; pub answers $(ocu "https://$PUB/")"
fi

# ---- 6. what is logged -------------------------------------------------------------------
echo "== 6 what the gateway logged"
chk "the gateway's log names no group, of a person or of a route" '! grep -q "GRP\|caf" "$W/gw.log"'
grep -n "GRP\|caf" "$W/gw.log" | head -3 | sed 's/^/    /'
note "refusal lines: $(grep -c 'sign-in refused: .*in none of the route' "$W/gw.log"); a sample: $(grep 'in none of the route' "$W/gw.log" | tail -1)"
note "the provider's log names groups: $(grep -c 'GRP' "$W/provider.log") lines (the test provider is not the product)"
if [ "${KEEPLOG:-}" = 1 ]; then cp "$W/gw.log" "${TMPDIR:-/tmp}/g13-gw.log"; fi

echo ""
echo "$OKN ok, $BADN BAD"
[ "$BADN" = 0 ]

#!/usr/bin/env bash
# Sign-in at the gateway (plans/c4-sign-in.md): the gateway's half, shown with no person and
# no browser. A test person signs in through `nextgen debug oidc-provider`, the app receives
# who they are in headers, a second route's host gets its own cookie, and then the attacks of
# the plan's "Threats" list that need no browser are run. Each check prints one PASS or FAIL
# line; the last line is the count, and the exit status is 0 only when nothing failed.
#
#   NEXTGEN=/path/to/nextgen scripts/home-sign-in.sh
#   OLD_NEXTGEN=/path/to/an-older-nextgen   optional: a gateway from before sign-in, for the
#                                           check that it answers 404 on a signed-in route
#   KEEP=1                                  keep the work directory and its logs
#
# MODE=hook (the only mode built): everything runs here, on loopback, as ordinary processes.
# The gateway takes its snapshot from a file through its test hook (NEXTGEN_TEST_HOOKS=1),
# listens on high ports and needs no agent, no control plane and no capability. It refuses to
# run as root, so as root it is started as `nobody`. Linux, bash, curl, openssl, awk.
#
# MODE=node is for later, when the control plane sends sign-in settings (protocol version 9):
# the same checks against an installed node. What changes then is setup(), reconf(), gwlog()
# and gwrestart(); the checks use only those and the curl helpers.
set -u
MODE=${MODE:-hook}
if [ "$MODE" != hook ]; then
	echo "SKIP home-sign-in: MODE=$MODE is not built; it needs the control-plane half of plans/c4-sign-in.md"
	exit 0
fi
BIN=${NEXTGEN:?set NEXTGEN to a nextgen binary}
[ "$(uname -s)" = Linux ] || { echo "SKIP home-sign-in: MODE=hook needs Linux"; exit 0; }

ZONE=trial.example.test
R1=web.$ZONE R2=other.$ZONE PUB=pub.$ZONE S=sign-in.$ZONE
IDH=id.example.test # resolves nowhere: the gateway reaches it only through token_addrs
GWS=18443 GWP=18080 PP=19443 A1=19081 A2=19082 A3=19083 OGS=18444 OGP=18081
ISSUER=https://$IDH:$PP
CLIENT=nextgen-trial
SECRET='SECRET-MARKER s3cr+t%41:&=/x' # the characters RFC 6749's form-encoding exists for

W=$(mktemp -d "${TMPDIR:-/tmp}/home-sign-in.XXXXXX")
mkdir -p "$W/hdr"
chmod 755 "$W"
PIDS=""
cleanup() {
	for p in $PIDS; do kill "$p" 2>/dev/null; done
	[ "${KEEP:-}" = 1 ] && echo "kept $W" || rm -rf "$W"
}
trap cleanup EXIT

PASSN=0 FAILN=0 SKIPN=0
pass() { PASSN=$((PASSN + 1)); echo "PASS $*"; }
fail() { FAILN=$((FAILN + 1)); echo "FAIL $*"; }
skip() { SKIPN=$((SKIPN + 1)); echo "NOT SHOWN $*"; }
# t DESCRIPTION COMMAND: one PASS or FAIL line from a shell condition.
t() {
	local d=$1
	shift
	if eval "$*" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}

# ---- curl -------------------------------------------------------------------------------
CT=()
for h in $R1 $R2 $PUB $S; do CT+=(--connect-to "$h:443:127.0.0.1:$GWS" --connect-to "$h:80:127.0.0.1:$GWP"); done
CT+=(--connect-to "$IDH:$PP:127.0.0.1:$PP")
cu() { curl -sS --max-time 10 --cacert "$W/roots.pem" "${CT[@]}" "$@"; }
N=0 H=/dev/null B=/dev/null CODE=""
# req CURL-ARGS: one request, redirects not followed; headers in $H, body in $B, status in $CODE.
req() {
	N=$((N + 1))
	H=$W/hdr/$N.h B=$W/hdr/$N.b
	CODE=$(cu -o "$B" -D "$H" -w '%{http_code}' "$@" 2>>"$W/curl.err") || true
}
hdr() { tr -d '\r' <"$H" | awk -v k="$(printf '%s' "$1" | tr 'A-Z' 'a-z'):" 'tolower($1)==k{sub(/^[^:]*: */,""); print}'; }
loc() { hdr location | tail -1; }
setc() { hdr set-cookie | grep "^$1=" | tail -1; }
param() { printf '%s' "$1" | sed 's/^[^?]*?//' | tr '&' '\n' | awk -F= -v k="$2" '$1==k{print substr($0,length(k)+2)}'; }
newjar() { J=$W/jar.$1; : >"$J"; }
# cookie JAR HOST NAME: a cookie's value in a curl jar.
cookie() { awk -F'\t' -v h="$2" -v n="$3" '($1==h || $1=="#HttpOnly_" h) && $6==n {print $7}' "$1" | tail -1; }
saw() { grep -qi -- "$1" "$B"; }          # the app's echo of the request it received has this
sawline() { tr -d '\r' <"$B" | grep -qix -- "$1"; } # ... has exactly this line

# The four hops of a sign-in, one function each, so a check can stop or meddle between them.
start() { # start JAR URL [curl args]: a page load at R; AUTH is where it is sent
	local jar=$1 url=$2
	shift 2
	req -b "$jar" -c "$jar" -H 'Accept: text/html' "$@" "$url"
	AUTH=$(loc)
	[ "$CODE" = 302 ]
}
authz() { req "$1"; CB=$(loc); [ "$CODE" = 302 ]; }                     # at the provider
callback() { req "$1"; DONE=$(loc); CBCODE=$CODE; [ "$CODE" = 303 ]; }  # at the sign-in host
finish() { req -b "$1" -c "$1" "$2"; FINAL=$(loc); [ "$CODE" = 303 ]; } # the hand-over at R
signin() { # signin JAR URL [curl args for the first request]
	local jar=$1 url=$2
	shift 2
	start "$jar" "$url" "$@" && authz "$AUTH" && callback "$CB" && finish "$jar" "$DONE"
}

# ---- the provider, the apps and the gateway ---------------------------------------------
prov() { cu -o /dev/null -X POST "$ISSUER/test/$1"; }
fault() { prov "fault?name=$1"; }
tokens() { cu "$ISSUER/test/count"; }
reqs() { grep -c ': request ' "$W/app$1.log"; }
gwlog() { cat "$W/gw.log"; }
refused() { gwlog | grep -c "sign-in refused: .*: $1"; }
jstr() { awk 'BEGIN{ORS=""} {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); print $0 "\\n"}' "$1"; }
uuid() { cat /proc/sys/kernel/random/uuid; }
key() { head -c 32 /dev/urandom | base64 | tr -d '\n'; }
# The gateway refuses to run as root, so root starts it as nobody. ASGW is a prefix, not a
# function, so that $! is the gateway's own process and a kill reaches it.
ASGW=(env)
[ "$(id -u)" = 0 ] && ASGW=(setpriv --reuid 65534 --regid 65534 --clear-groups)

# The snapshot is written from these; a check changes one and calls reconf.
snapvars() {
	K1=$(key) K2=$(key) K3=$(key)
	SI_KEYS="{\"id\":\"1\",\"key\":\"$K1\"}" SI_LIFE=43200000 SI_NAME=sub SI_AUTH=basic SI_CLIENT=$CLIENT SI_SECRET=$SECRET
	SI_AUTHZ=$ISSUER/authorize SI_TOKEN=$ISSUER/token SI_CA=$W/provider-root.pem SI_ADDRS='"127.0.0.1"' SI_ALGS='"ES384","RS256"'
	CERT_KEY=$W/gw.key SI_ON=1 R1_ID=$(uuid) R2_ID=$(uuid) R1_LIST=signed R1_WHO=signed-in EXTRA_PUBLIC="" EXTRA_SIGNED=""
}
route() { printf '{"name":"%s","host":"%s","who":"%s","id":"%s","backends":[{"addr":"127.0.0.1:%s","ready":true}]}' "$@"; }
snapshot() {
	local pub signed si=""
	pub=$(route pub "$PUB" public "" $A3)$EXTRA_PUBLIC
	signed=$(route other "$R2" signed-in "$R2_ID" $A2)$EXTRA_SIGNED
	if [ "$R1_LIST" = signed ]; then signed="$signed,$(route web "$R1" "$R1_WHO" "$R1_ID" $A1)"; else pub="$pub,$(route web "$R1" "$R1_WHO" "$R1_ID" $A1)"; fi
	[ "$SI_ON" = 1 ] && si=$(printf '{"gateway":"home","host":"%s","provider":"test","issuer":"%s","client_id":"%s","client_secret":"%s","token_auth":"%s","authorization_endpoint":"%s","token_endpoint":"%s","end_session_endpoint":"%s","scopes":["openid","profile","email","groups"],"algs":[%s],"jwks":"%s","ca_pem":"%s","name_claim":"%s","signed_in_for_ms":%s,"keys":[%s],"token_addrs":[%s]}' \
		"$S" "$ISSUER" "$SI_CLIENT" "$SI_SECRET" "$SI_AUTH" "$SI_AUTHZ" "$SI_TOKEN" "$ISSUER/end-session" "$SI_ALGS" "$(jstr "$W/jwks.json")" "$(jstr "$SI_CA")" "$SI_NAME" "$SI_LIFE" "$SI_KEYS" "$SI_ADDRS")
	printf '{"gateways":[{"name":"home","address":"127.0.0.1","routes":[%s],"signed_in_routes":[%s]}],"certs":[{"names":["*.%s"],"cert_pem":"%s","key_pem":"%s"}],"sign_ins":[%s]}\n' \
		"$pub" "$signed" "$ZONE" "$(jstr "$W/gw.pem")" "$(jstr "$CERT_KEY")" "$si"
}
# reconf: write the snapshot and wait until the gateway has loaded it.
reconf() {
	snapshot >"$W/snap.tmp"
	if [ -f "$W/snap.json" ] && cmp -s "$W/snap.tmp" "$W/snap.json"; then return 0; fi
	local n i
	n=$(gwlog 2>/dev/null | grep -c 'loaded:')
	mv "$W/snap.tmp" "$W/snap.json"
	for i in $(seq 50); do
		[ "$(gwlog | grep -c 'loaded:')" -gt "$n" ] && return 0
		sleep 0.1
	done
	echo "the gateway did not load the snapshot" >&2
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
gwrestart() {
	kill "$GWPID" && wait "$GWPID" 2>/dev/null
	kill -0 "$GWPID" 2>/dev/null && return 1
	gwstart
}

setup() {
	# The gateway's certificate, as a domain's wildcard would be.
	openssl ecparam -name prime256v1 -genkey -noout -out "$W/ca.key" 2>/dev/null
	openssl req -x509 -new -key "$W/ca.key" -subj "/CN=home-sign-in test root" -days 2 -out "$W/ca.pem" 2>/dev/null
	openssl ecparam -name prime256v1 -genkey -noout -out "$W/gw.key" 2>/dev/null
	openssl req -new -key "$W/gw.key" -subj "/CN=*.$ZONE" -out "$W/gw.csr" 2>/dev/null
	printf 'subjectAltName=DNS:*.%s\n' "$ZONE" >"$W/gw.ext"
	openssl x509 -req -in "$W/gw.csr" -CA "$W/ca.pem" -CAkey "$W/ca.key" -CAcreateserial -days 2 -extfile "$W/gw.ext" -out "$W/gw.pem" 2>/dev/null
	printf '%s' "$SECRET" >"$W/client-secret"
	"$BIN" debug oidc-provider --listen 127.0.0.1:$PP --issuer "$ISSUER" --client-id "$CLIENT" --client-secret-file "$W/client-secret" \
		--redirect-uri "https://$S/.nextgen/sign-in/callback" --ca-out "$W/provider-root.pem" >"$W/provider.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A1 --name web >"$W/app1.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A2 --name other >"$W/app2.log" 2>&1 &
	PIDS="$PIDS $!"
	"$BIN" debug oidc-echo --listen 127.0.0.1:$A3 --name pub >"$W/app3.log" 2>&1 &
	PIDS="$PIDS $!"
	local i
	for i in $(seq 50); do [ -s "$W/provider-root.pem" ] && break; sleep 0.1; done
	cat "$W/ca.pem" "$W/provider-root.pem" >"$W/roots.pem"
	for i in $(seq 50); do cu -o "$W/jwks.json" "$ISSUER/keys" 2>/dev/null && break; sleep 0.1; done
	# What the control plane will do: read the provider's own description. Here the script
	# does it, and checks the endpoints it is about to hand the gateway.
	cu "$ISSUER/.well-known/openid-configuration" >"$W/discovery.json" || return 1
	grep -q "\"token_endpoint\":\"$ISSUER/token\"" "$W/discovery.json" || return 1
	snapvars
	snapshot >"$W/snap.json"
	chmod 644 "$W"/*.pem "$W/snap.json" "$W/jwks.json" "$W/ca.key"
	: >"$W/gw.log"
	chmod 666 "$W/gw.log"
	gwstart
}

echo "== setup: a test provider, three apps and the gateway, all on loopback"
setup || { echo "FAIL setup"; exit 1; }
echo "   work directory $W; gateway as uid $("${ASGW[@]}" id -u)"

# ---- 1. A request with no sign-in -------------------------------------------------------
echo "== 1. no sign-in"
n0=$(reqs 1)
req "https://$R1/"
t "a request that is not a page load gets 401 and no redirect" '[ "$CODE" = 401 ] && [ -z "$(loc)" ] && grep -q "sign-in required: open https://$R1/ in a browser" "$B"'
t "the 401 carries no-store, no-referrer, nosniff and HSTS, and sets no cookie" '[ "$(hdr cache-control)" = no-store ] && [ "$(hdr referrer-policy)" = no-referrer ] && [ "$(hdr x-content-type-options)" = nosniff ] && [ "$(hdr strict-transport-security)" = "max-age=31536000" ] && [ -z "$(hdr set-cookie)" ]'
req -X POST -H 'Accept: text/html' -d a=b "https://$R1/form"
t "a POST that accepts text/html gets 401, not a redirect" '[ "$CODE" = 401 ]'
req -H 'Accept: text/html' -H 'Sec-Fetch-Mode: cors' "https://$R1/"
t "a fetch (Sec-Fetch-Mode: cors) that accepts text/html gets 401" '[ "$CODE" = 401 ]'
req --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket' "https://$R1/ws"
t "a WebSocket upgrade with no cookie gets 401" '[ "$CODE" = 401 ]'
newjar a
start "$J" "https://$R1/some/path?q=1"
t "a page load gets 302 to the provider's authorization endpoint" '[ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ]'
t "... with response_type=code, the client, S256 PKCE, a state, a nonce and the callback on the sign-in host" '[ "$(param "$AUTH" response_type)" = code ] && [ "$(param "$AUTH" client_id)" = "$CLIENT" ] && [ "$(param "$AUTH" code_challenge_method)" = S256 ] && [ -n "$(param "$AUTH" state)" ] && [ -n "$(param "$AUTH" nonce)" ] && [ "$(param "$AUTH" code_challenge | wc -c)" -ge 43 ] && [ "$(param "$AUTH" redirect_uri)" = "https%3A%2F%2F$S%2F.nextgen%2Fsign-in%2Fcallback" ]'
t "... and nothing else: no prompt, no max_age" '! printf %s "$AUTH" | grep -Eq "[?&](prompt|max_age|login_hint)="'
c=$(setc __Host-nextgen-sign-in-start)
t "the start cookie: __Host- name, Path=/, Max-Age=600, HttpOnly, Secure, SameSite=Lax, no Domain" 'printf %s "$c" | grep -q "; Path=/; Max-Age=600; HttpOnly; Secure; SameSite=Lax$" && ! printf %s "$c" | grep -qi domain'
t "the app received none of these requests" '[ "$(reqs 1)" = "$n0" ]'

# ---- 2. A sign-in, and what the app receives ---------------------------------------------
echo "== 2. a test person signs in"
authz "$AUTH"
t "the provider sends the browser to the callback on the sign-in host with a code" '[ "${CB%%\?*}" = "https://$S/.nextgen/sign-in/callback" ] && [ -n "$(param "$CB" code)" ]'
CB1=$CB
callback "$CB"
t "the callback answers 303 to the route's host with a ticket, and sets no cookie on the sign-in host" '[ "$CODE" = 303 ] && [ "${DONE%%\?*}" = "https://$R1/.nextgen/sign-in/done" ] && [ -n "$(param "$DONE" t)" ] && [ -z "$(hdr set-cookie)" ]'
DONE1=$DONE
finish "$J" "$DONE"
t "the hand-over answers 303 to the path first asked for, query included" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/some/path?q=1" ]'
c=$(setc __Host-nextgen-sign-in)
t "the sign-in cookie: __Host- name, Path=/, Max-Age=43200 (12 h), HttpOnly, Secure, SameSite=Lax, no Domain" 'printf %s "$c" | grep -q "; Path=/; Max-Age=43200; HttpOnly; Secure; SameSite=Lax$" && ! printf %s "$c" | grep -qi domain'
t "the start cookie is cleared with the same attributes" 'setc __Host-nextgen-sign-in-start | grep -q "^__Host-nextgen-sign-in-start=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax$"'
JA=$J
COOKIE1=$(cookie "$JA" $R1 __Host-nextgen-sign-in)
req -b "$JA" "$FINAL"
t "the page then loads: 200 from the app, at the same path" '[ "$CODE" = 200 ] && saw "^GET /some/path?q=1 HTTP/1.1" && saw "^app: web"'
t "the app received X-Nextgen-User, -Subject, -Issuer, -Email and -Groups with the test person's values" 'sawline "X-Nextgen-User: test-person-1" && sawline "X-Nextgen-Subject: test-person-1" && sawline "X-Nextgen-Issuer: $ISSUER" && sawline "X-Nextgen-Email: tester@example.test" && sawline "X-Nextgen-Groups: family,admins"'
t "the app received no cookie of the gateway's" '! saw "__Host-nextgen"'
echo "   the app saw the request come from: $(grep '^remote:' "$B" | cut -d' ' -f2)"
req -H "Cookie: mine=1; __Host-nextgen-sign-in=$COOKIE1; __HOST-NEXTGEN-other=x; theirs=2" "https://$R1/"
t "the app's own cookies pass, and only the gateway's are removed from the Cookie header" '[ "$CODE" = 200 ] && sawline "Cookie: mine=1; theirs=2"'
req -b "$JA" --http2 "https://$R1/"
h2=$(head -1 "$H" | tr -d '\r ')
req -b "$JA" --http1.1 "https://$R1/"
t "the same over HTTP/2 and over HTTP/1.1" '[ "$h2" = "HTTP/2200" ] && head -1 "$H" | grep -q "^HTTP/1.1 200" && sawline "X-Nextgen-User: test-person-1"'
t "the gateway logged one line for the sign-in: the route and the subject" '[ "$(gwlog | grep -c "^gateway: signed in: web: test-person-1$")" = 1 ]'

# ---- 3. Forged identity headers ----------------------------------------------------------
echo "== 3. forged identity headers (threat 5)"
FORGED=(-H 'X-Nextgen-User: forged1' -H 'x-nextgen-user: forged2' -H 'X_Nextgen_User: forged3' -H 'X-Nextgen_User: forged4'
	-H 'X-Nextgen-Subject: forged5' -H 'x_nextgen_groups: forged6' -H 'X-NEXTGEN-EMAIL: forged7' -H 'X-Nextgen-Issuer: forged8'
	-H 'X-Nextgen-Anything: forged9' -H 'Remote-User: forged10' -H 'Remote_User: forged11' -H 'REMOTE_GROUPS: forged12'
	-H 'X-Forwarded-User: forged13' -H 'X_Forwarded_User: forged14' -H 'X-Forwarded-Email: forged15' -H 'x_forwarded_groups: forged16'
	-H 'X-Auth-Request-User: forged17' -H 'X_Auth_Request_Email: forged18' -H 'X-Auth-Request-Anything: forged19'
	-H 'X_Remote_User: forged20' -H 'X_WEBAUTH_USER: forged21' -H 'X-Webauth-Role: forged22' -H 'X-Nextgen-User: forged23'
	-H 'X-Forwarded-Preferred-Username: forged24' -H 'X_Forwarded_Access_Token: forged25' -H 'Remote-Name: forged26' -H 'Remote_Email: forged27')
for proto in --http1.1 --http2; do
	req -b "$JA" $proto "${FORGED[@]}" "https://$R1/"
	t "signed-in route, ${proto#--}: 27 forged headers in every spelling; the app sees none, and the gateway's own once each" '[ "$CODE" = 200 ] && ! saw forged && [ "$(grep -ci "^x[-_]nextgen[-_]user:" "$B")" = 1 ] && sawline "X-Nextgen-User: test-person-1" && [ "$(grep -ci "nextgen[-_]" "$B")" = 5 ]'
	req $proto "${FORGED[@]}" -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$PUB/"
	t "public route, ${proto#--}: the same headers; the app sees none, no identity header at all, and no gateway cookie" '[ "$CODE" = 200 ] && saw "^app: pub" && ! saw forged && ! saw nextgen'
done
req -b "$JA" --http1.1 -H 'Connection: close, X-Nextgen-User, X-Nextgen-Subject' "https://$R1/"
t "a Connection header that names X-Nextgen-User does not remove the gateway's" 'sawline "X-Nextgen-User: test-person-1" && sawline "X-Nextgen-Subject: test-person-1"'
out=$(printf 'GET / HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nX-Nextgen-User : forged\r\nConnection: close\r\n\r\n' "$R1" "$COOKIE1" | openssl s_client -quiet -connect 127.0.0.1:$GWS -servername $R1 -CAfile "$W/roots.pem" 2>/dev/null | tr -d '\r')
t "a header name with a space before the colon is refused whole: 400" 'printf %s "$out" | head -1 | grep -q "^HTTP/1.1 400" && ! printf %s "$out" | grep -q "^app:"'
out=$(printf 'GET / HTTP/1.1\r\nHost: %s\r\nCookie: __Host-nextgen-sign-in=%s\r\nAccept: x\r\n X-Nextgen-User: forged\r\nConnection: close\r\n\r\n' "$R1" "$COOKIE1" | openssl s_client -quiet -connect 127.0.0.1:$GWS -servername $R1 -CAfile "$W/roots.pem" 2>/dev/null | tr -d '\r')
t "a header line that starts with a space is folded into the header before it, never a header of its own" 'printf %s "$out" | grep -q "^X-Nextgen-User: test-person-1$" && [ "$(printf %s "$out" | grep -ci "^x-nextgen-user:")" = 1 ]'

# ---- 4. A second route's host -------------------------------------------------------------
echo "== 4. a second route's host, and one route's cookie on another (threats 2 and 3)"
tk=$(tokens)
req -b "$JA" "https://$R2/"
t "the first host's cookie is not sent to the second host, which answers 401" '[ "$CODE" = 401 ]'
signin "$JA" "https://$R2/two"
t "the second host signs the same browser in through the hand-over, with one more code redeemed" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R2/two" ] && [ "$(tokens)" = $((tk + 1)) ]'
COOKIE2=$(cookie "$JA" $R2 __Host-nextgen-sign-in)
t "each host has its own cookie, and they differ" '[ -n "$COOKIE1" ] && [ -n "$COOKIE2" ] && [ "$COOKIE1" != "$COOKIE2" ]'
req -b "$JA" "https://$R2/two"
t "the second app received the person's headers and no gateway cookie" '[ "$CODE" = 200 ] && saw "^app: other" && sawline "X-Nextgen-User: test-person-1" && ! saw "__Host-nextgen"'
n2=$(reqs 2)
req -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$R2/"
t "route web's cookie presented by hand to route other counts as no cookie: 401, and the app receives nothing" '[ "$CODE" = 401 ] && [ "$(reqs 2)" = "$n2" ]'
req -H "Cookie: __Host-nextgen-sign-in=$COOKIE2" "https://$R1/"
t "and route other's cookie on route web: 401" '[ "$CODE" = 401 ]'
req -b "$JA" "https://$R1/set-cookie"
t "an app's Set-Cookie under the gateway's names is removed, in three spellings; its own cookie passes" '[ "$CODE" = 200 ] && [ "$(hdr set-cookie)" = "app=kept; Path=/" ]'

# ---- 5. Replays ---------------------------------------------------------------------------
echo "== 5. replays: a code, a state, a ticket (threats 6, 7, 8)"
tk=$(tokens)
req "$CB1"
t "the same callback address a second time: 400, and no call to the provider" '[ "$CODE" = 400 ] && [ -z "$(loc)" ] && [ "$(tokens)" = "$tk" ]'
st=$(param "$CB1" state)
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB1" code)&state=$(printf %s "$st" | sed 's/\(.\{40\}\)/\1%0A/')"
t "the used state respelt with a line feed inside it: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
req "https://$S/.nextgen/sign-in/callback?code=abc&state=v1.1.$(head -c 120 /dev/urandom | base64 | tr -d '\n=' | tr '+/' '-_')"
t "a state the gateway did not issue (random): 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
req "https://$S/.nextgen/sign-in/callback?code=abc"
t "a callback with no state: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
newjar b
start "$J" "https://$R1/" && authz "$AUTH"
CBB=$CB
st=$(param "$CB" state)
flip=$(printf %s "$st" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB" code)&state=$flip"
t "a real state with one character changed: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
last=$(printf %s "$st" | awk '{c=substr($0,length($0),1); r=(c=="A")?"B":"A"; print substr($0,1,length($0)-1) r}')
req "https://$S/.nextgen/sign-in/callback?code=$(param "$CB" code)&state=$last"
t "a real state with its last character changed: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
old=$SI_KEYS
SI_KEYS="{\"id\":\"1\",\"key\":\"$K3\"}"; reconf
newjar c
start "$J" "https://$R1/" && authz "$AUTH"
CBX=$CB
SI_KEYS=$old; reconf
req "$CBX"
t "a state sealed under another gateway key, with the same key id: 400, no call" '[ "$CODE" = 400 ] && [ "$(tokens)" = "$tk" ]'
callback "$CBB" # jar b's untouched state still works after all of that
t "the untouched state then works once" '[ "$CODE" = 303 ]'
DONEB=$DONE JB=$W/jar.b
newjar d
req -b "$J" -c "$J" "$DONEB"
t "its ticket presented by a browser that did not start it: 400, not started in this browser, no cookie" '[ "$CODE" = 400 ] && grep -q "this sign-in was not started in this browser" "$B" && [ -z "$(setc __Host-nextgen-sign-in)" ]'
start "$J" "https://$R1/"
req -b "$J" -c "$J" "$DONEB"
t "... and by a browser with a start cookie of its own on that host: 400, no cookie" '[ "$CODE" = 400 ] && [ -z "$(setc __Host-nextgen-sign-in)" ]'
req -b "$JB" "https://$R2/.nextgen/sign-in/done?t=$(param "$DONEB" t)"
t "a ticket for route web sent to route other's done path: 400" '[ "$CODE" = 400 ]'
req -b "$JB" "https://$R1/.nextgen/sign-in/done?t=$(param "$DONE1" t)x"
t "a ticket with a character added: 400" '[ "$CODE" = 400 ]'
finish "$JB" "$DONEB"
t "the browser that started it then finishes with the same ticket" '[ "$CODE" = 303 ] && [ -n "$(cookie "$JB" $R1 __Host-nextgen-sign-in)" ]'
req -b "$JB" -c "$JB" "$DONEB"
t "the ticket again in that browser, now signed in: 303 to / on the host, and no new cookie" '[ "$CODE" = 303 ] && [ "$(loc)" = "https://$R1/" ] && [ -z "$(hdr set-cookie)" ]'
stops=$(gwlog | grep -c "^gateway: stopping")
gwrestart
t "the gateway restarts (one process stopped, a new one serves), and the earlier cookie still opens" '[ "$(gwlog | grep -c "^gateway: stopping")" = $((stops + 1)) ] && req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
tk=$(tokens)
req "$CB1"
t "after the restart the first callback address is refused by the provider instead: 502, one call, no ticket" '[ "$CODE" = 502 ] && [ -z "$(loc)" ] && [ "$(tokens)" = $((tk + 1)) ]'

# ---- 6. Steering a code across routes -----------------------------------------------------
echo "== 6. a code steered from one route to another (threat 4)"
steer() { # two browsers start, one on each route; the code is asked for with B's state and A's challenge and nonce
	newjar e; start "$J" "https://$R1/"; A=$AUTH
	newjar f; start "$J" "https://$R2/"; Bq=$AUTH
	authz "$ISSUER/authorize?response_type=code&client_id=$CLIENT&redirect_uri=$(param "$A" redirect_uri)&scope=openid&state=$(param "$Bq" state)&nonce=$(param "$A" nonce)&code_challenge=$(param "$A" code_challenge)&code_challenge_method=S256"
	callback "$CB"
}
steer
t "the callback fails at the code exchange (the state's verifier is not the code's): 502, no ticket for any route" '[ "$CBCODE" = 502 ] && [ -z "$DONE" ]'
fault no-pkce
r0=$(refused nonce)
steer
fault none
t "with a provider that does not check PKCE, the gateway's own nonce check refuses it: 403, reason nonce, no ticket" '[ "$CBCODE" = 403 ] && [ -z "$DONE" ] && [ "$(refused nonce)" = $((r0 + 1)) ]'

# ---- 7. Open redirects --------------------------------------------------------------------
echo "== 7. open redirects (threat 1)"
for p in '//evil.example/x' '/%5Cevil.example' '/\evil.example' '/%2F%2Fevil.example' '/x?next=https://evil.example/&rd=//evil.example'; do
	newjar g
	signin "$J" "https://$R1$p" --path-as-is
	t "a sign-in started at $p ends on the route's own host" '[ "$CODE" = 303 ] && case "$FINAL" in "https://$R1/"*) true;; *) false;; esac && ! printf %s "$FINAL" | grep -q "^https://$R1[^/]" && ! printf %s "$FINAL" | grep -qF "\\"'
done
newjar h
start "$J" "https://$R1/" -H 'X-Forwarded-Host: evil.example' -H 'X-Forwarded-Proto: http' -H 'Forwarded: host=evil.example'
t "X-Forwarded-Host and Forwarded on the start change nothing: the redirect URI is still the sign-in host's" '[ "$(param "$AUTH" redirect_uri)" = "https%3A%2F%2F$S%2F.nextgen%2Fsign-in%2Fcallback" ]'
authz "$AUTH"
callback "$CB&rd=https://evil.example/&redirect_uri=https://evil.example/&return_to=//evil.example&next=https://evil.example/"
t "redirect parameters on the callback are ignored: it still answers 303 to the route's done path" '[ "$CODE" = 303 ] && [ "${DONE%%\?*}" = "https://$R1/.nextgen/sign-in/done" ] && ! printf %s "$DONE" | grep -q evil'
finish "$J" "$DONE&rd=https://evil.example/&redirect_uri=https://evil.example/&return=//evil.example&next=https://evil.example/"
t "redirect parameters on the done path are ignored: 303 to the path first asked for" '[ "$CODE" = 303 ] && [ "$FINAL" = "https://$R1/" ]'
req -b "$J" "https://$R1/.nextgen/sign-out?rd=https://evil.example/&redirect_uri=https://evil.example/&post_logout_redirect_uri=https://evil.example/&next=//evil.example"
t "redirect parameters on sign-out are ignored: a plain page, no redirect" '[ "$CODE" = 200 ] && [ -z "$(loc)" ] && ! grep -q evil "$B"'
newjar i
start "$J" "https://$R1/"
req "$(printf %s "$AUTH" | sed 's#redirect_uri=[^&]*#redirect_uri=https%3A%2F%2Fevil.example%2Fcb#')"
t "a hand-edited redirect_uri is refused by the provider with no redirect, so no code leaves" '[ "$CODE" = 400 ] && [ -z "$(loc)" ]'
t "no redirect in this whole run names another host than the routes', the sign-in host's and the provider's" '! cat "$W"/hdr/*.h | tr -d "\r" | grep -i "^location:" | grep -Ev "^[Ll]ocation: https://($R1|$R2|$S|$IDH:$PP)/"'

# ---- 8. Plain HTTP ------------------------------------------------------------------------
echo "== 8. plain HTTP (threat 10)"
req -H 'Accept: text/html' "http://$R1/x?y=1"
t "a page load over http gets 308 to https, and no cookie" '[ "$CODE" = 308 ] && [ "$(loc)" = "https://$R1/x?y=1" ] && [ -z "$(hdr set-cookie)" ]'
tk=$(tokens)
req "http://$S/.nextgen/sign-in/callback?code=x&state=y"
t "the callback over http gets 308 to https; nothing is processed and no call is made" '[ "$CODE" = 308 ] && [ "$(loc)" = "https://$S/.nextgen/sign-in/callback?code=x&state=y" ] && [ -z "$(hdr set-cookie)" ] && [ "$(tokens)" = "$tk" ]'
for f in SI_TOKEN SI_AUTHZ; do
	eval "old=\$$f"
	eval "$f=http://$IDH:$PP/x"; reconf
	n0=$(reqs 1)
	req -b "$JA" -H 'Accept: text/html' "https://$R1/"
	t "settings with an http:// ${f#SI_} endpoint are refused whole: the signed-in route answers 503, cookie or not, and the app receives nothing" '[ "$CODE" = 503 ] && grep -q "sign-in is not ready" "$B" && [ "$(reqs 1)" = "$n0" ]'
	eval "$f=\$old"; reconf
done

# ---- 9. A lying provider ------------------------------------------------------------------
echo "== 9. a lying provider (threat 9, and each line of D5)"
# lie FAULT STATUS REASON: one sign-in attempt under one lie.
lie() {
	local f=$1 want=$2 reason=$3 n0 r0
	fault "$f"
	n0=$(reqs 1) r0=$(refused "$reason")
	newjar lie
	start "$J" "https://$R1/" && authz "$AUTH"
	callback "$CB"
	fault none
	if [ "$CBCODE" = "$want" ] && [ -z "$DONE" ] && [ -z "$(hdr set-cookie)" ] && [ "$(refused "$reason")" = $((r0 + 1)) ] && [ "$(reqs 1)" = "$n0" ] && ! grep -q DESCRIPTION-MARKER "$B"; then
		pass "lie $f: $(grep -h "^$f:" "$W/faults" | cut -d' ' -f2-): refused, $want, reason $reason, no ticket, no cookie, nothing to the app"
	else
		fail "lie $f: status $CBCODE (want $want), ticket '${DONE:+issued}', reason $reason logged $(($(refused "$reason") - r0)) times"
	fi
}
for f in iss aud azp azp-other nonce no-nonce expired iat-future iat-old alg-none hs256 unknown-key unknown-kid bad-signature sub-control sub-empty groups-many groups-comma groups-string no-id-token token-redirect token-500 email-unverified no-kid error reuse-code no-pkce; do
	cu -X POST "$ISSUER/test/fault?name=$f" >>"$W/faults"
done
fault none
lie iss 403 iss
lie aud 403 aud
lie azp 403 aud
lie azp-other 403 aud
lie nonce 403 nonce
lie no-nonce 403 nonce
lie expired 403 time
lie iat-future 403 time
lie iat-old 403 time
lie alg-none 403 alg
lie hs256 403 alg
lie unknown-key 403 signature
lie unknown-kid 403 signature
lie bad-signature 403 signature
lie sub-control 403 sub
lie sub-empty 403 sub
lie groups-many 403 size
lie groups-comma 403 claim
lie groups-string 403 claim
lie no-id-token 502 exchange
lie token-redirect 502 exchange
lie token-500 502 exchange
fault error
newjar err
start "$J" "https://$R1/" && authz "$AUTH"
callback "$CB"
fault none
t "the provider sends an error back: a page with its code, never its description, and no ticket" '[ "$CBCODE" = 403 ] && grep -q "the identity provider refused the sign-in: access_denied" "$B" && ! grep -q DESCRIPTION-MARKER "$B" && [ -z "$DONE" ]'
fault reuse-code
newjar reuse
start "$J" "https://$R1/" && authz "$AUTH"
tk=$(tokens)
callback "$CB"; first=$CBCODE
req "$CB"
fault none
t "a provider that redeems a code twice: the gateway's own list refuses the second callback, with one call made" '[ "$first" = 303 ] && [ "$CODE" = 400 ] && [ "$(tokens)" = $((tk + 1)) ]'
old=$SI_SECRET; SI_SECRET=wrong; reconf
newjar ws
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
SI_SECRET=$old; reconf
t "a wrong client secret: the exchange fails, 502, no ticket" '[ "$CBCODE" = 502 ] && [ -z "$DONE" ]'
old=$SI_CA; SI_CA=$W/ca.pem; reconf
r0=$(refused 'exchange (certificate)')
newjar wc
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
SI_CA=$old; reconf
t "a token endpoint whose certificate is not under the system's roots or ca_pem: 502, logged as certificate" '[ "$CBCODE" = 502 ] && [ "$(refused "exchange (certificate)")" = $((r0 + 1)) ]'
old=$SI_ADDRS; SI_ADDRS=''; reconf
r0=$(refused 'exchange (connect)')
newjar na
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
req -b "$JA" "https://$R1/"
SI_ADDRS=$old; reconf
t "with no address for the token endpoint (the agent could not resolve it): a new sign-in fails, 502, and a sign-in already made still opens" '[ "$CBCODE" = 502 ] && [ "$(refused "exchange (connect)")" = $((r0 + 1)) ] && [ "$CODE" = 200 ]'
old=$SI_ALGS; SI_ALGS='"RS256"'; reconf
r0=$(refused alg)
newjar wa
start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"
SI_ALGS=$old; reconf
t "an honest ES384 token when the settings allow only RS256: 403, reason alg" '[ "$CBCODE" = 403 ] && [ "$(refused alg)" = $((r0 + 1)) ]'
old=$SI_ALGS; SI_ALGS='"none","HS256"'; reconf
req -b "$JA" "https://$R1/"
SI_ALGS=$old; reconf
t "settings that allow only none and HS256 are refused whole: 503" '[ "$CODE" = 503 ]'
fault no-kid
newjar nk; signin "$J" "https://$R1/"; fault none
t "a token with no kid is accepted, because the key set holds exactly one key" '[ "$CODE" = 303 ]'
fault email-unverified
newjar eu; signin "$J" "https://$R1/"; fault none
req -b "$J" "https://$R1/"
t "an unverified email signs in, and the app receives no X-Nextgen-Email" '[ "$CODE" = 200 ] && sawline "X-Nextgen-User: test-person-1" && ! saw "x-nextgen-email"'
SI_NAME=email; reconf
fault email-unverified
r0=$(refused claim)
newjar en; start "$J" "https://$R1/" && authz "$AUTH"; callback "$CB"; fault none
t "name_claim email with an unverified email: refused, 403, with a page that names the claim" '[ "$CBCODE" = 403 ] && grep -q "no usable email claim" "$B" && [ "$(refused claim)" = $((r0 + 1)) ]'
newjar en2; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
t "name_claim email with a verified one: X-Nextgen-User is the email, X-Nextgen-Subject still the subject" 'sawline "X-Nextgen-User: tester@example.test" && sawline "X-Nextgen-Subject: test-person-1"'
SI_NAME=preferred_username; reconf
newjar pu; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
t "name_claim preferred_username: X-Nextgen-User is that name" 'sawline "X-Nextgen-User: tester" && sawline "X-Nextgen-Subject: test-person-1"'
SI_NAME=sub; reconf
prov "person?sub=test-person-2&email=two@example.test"
newjar p2; signin "$J" "https://$R1/"; req -b "$J" "https://$R1/"
prov "person?sub=test-person-1&username=tester&email=tester@example.test"
t "a second person in a second browser is that person to the app" 'sawline "X-Nextgen-User: test-person-2" && sawline "X-Nextgen-Email: two@example.test"'
req -b "$JA" "https://$R1/"
t "and the first browser is still the first person" 'sawline "X-Nextgen-User: test-person-1"'
SI_AUTH=post; reconf
newjar post; signin "$J" "https://$R1/"
SI_AUTH=basic; reconf
t "token_auth post, the secret in the body: a sign-in works (basic, with a secret of + % : & = and a space, is every other sign-in here)" '[ "$CODE" = 303 ]'
newjar clean; signin "$J" "https://$R1/"
t "with no lie, a clean sign-in works again" '[ "$CODE" = 303 ] && req -b "$J" "https://$R1/" && [ "$CODE" = 200 ]'

# ---- 10. Tampered and expired cookies, keys, and what a sign-in is bound to ----------------
echo "== 10. tampered and expired cookies; rotation; what a sign-in is bound to"
bad() { req -H "Cookie: __Host-nextgen-sign-in=$1" "https://$R1/"; [ "$CODE" = 401 ]; }
mid=$(printf %s "$COOKIE1" | awk '{m=int(length($0)/2); c=substr($0,m,1); r=(c=="A")?"B":"A"; print substr($0,1,m-1) r substr($0,m+1)}')
t "a cookie with one character changed: 401" 'bad "$mid"'
t "a cookie cut short: 401" 'bad "${COOKIE1%????????}"'
t "a cookie with its key id changed: 401" 'bad "v1.2.${COOKIE1#v1.1.}"'
t "a cookie with a character added: 401" 'bad "${COOKIE1}A"'
t "the start cookie's value sent as the sign-in cookie: 401" 'bad "$(cookie "$W/jar.i" $R1 __Host-nextgen-sign-in-start)"'
t "a ticket's value sent as the sign-in cookie: 401" 'bad "$(param "$DONE1" t)"'
t "the untouched cookie still opens" 'req -H "Cookie: __Host-nextgen-sign-in=$COOKIE1" "https://$R1/" && [ "$CODE" = 200 ]'
SI_KEYS="{\"id\":\"2\",\"key\":\"$K2\"},{\"id\":\"1\",\"key\":\"$K1\"}"; reconf
t "after one key rotation the old cookie still opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
newjar k2; signin "$J" "https://$R1/"; JK2=$J
t "a new sign-in is sealed under the new key" 'case "$(cookie "$JK2" $R1 __Host-nextgen-sign-in)" in v1.2.*) true;; *) false;; esac'
SI_KEYS="{\"id\":\"3\",\"key\":\"$K3\"},{\"id\":\"2\",\"key\":\"$K2\"}"; reconf
t "after a second rotation the oldest cookie is refused and the middle one opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ] && req -b "$JK2" "https://$R1/" && [ "$CODE" = 200 ]'
SI_KEYS="{\"id\":\"1\",\"key\":\"$K1\"}"; reconf
old=$R1_ID; R1_ID=$(uuid); reconf
t "a route deleted and made again (a new identity) refuses the old route's cookie, same name and host" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ]'
R1_ID=$old; reconf
R1_LIST=public R1_WHO=public; reconf
req "https://$R1/"
t "the route changed to public: anyone reaches the app, which receives no identity header even with a cookie" '[ "$CODE" = 200 ] && req -b "$JA" "https://$R1/" && ! saw nextgen'
R1_LIST=signed R1_WHO=signed-in; reconf
t "changed back to signed-in: no cookie is 401, and the old cookie opens, since the identity did not change" 'req "https://$R1/" && [ "$CODE" = 401 ] && req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
old=$SI_CLIENT; SI_CLIENT=another-client; reconf
t "a changed provider (another client ID) ends every sign-in" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 401 ]'
SI_CLIENT=$old; reconf
t "a 12-hour sign-in holds an upgraded connection open (5 s watched)" 'cu --http1.1 -N --max-time 5 -o /dev/null -b "$JA" -H "Connection: Upgrade" -H "Upgrade: echo" "https://$R1/ws" 2>/dev/null; [ $? = 28 ]'
SI_LIFE=4000; reconf
newjar short; signin "$J" "https://$R1/deep/page?x=1"; JS=$J
t "with signed_in_for 4 s the cookie's Max-Age is 4" 'setc __Host-nextgen-sign-in | grep -q "; Max-Age=4; "'
t0=$(date +%s)
cu --http1.1 -N --max-time 20 -o /dev/null -b "$JS" -H 'Connection: Upgrade' -H 'Upgrade: echo' "https://$R1/ws" 2>/dev/null
rc=$? t1=$(date +%s)
t "an upgraded connection opened under it is closed when the sign-in ends (after $((t1 - t0)) s, not the 20 s watched)" '[ $rc != 28 ] && [ $((t1 - t0)) -le 6 ] && grep -q "upgrade closed after" "$W/app1.log"'
sleep 1
req -b "$JS" "https://$R1/deep/page?x=1"
t "the expired cookie: a request that is not a page load gets 401" '[ "$CODE" = 401 ]'
start "$JS" "https://$R1/deep/page?x=1"
t "the expired cookie: a page load is sent to sign in again" '[ "$CODE" = 302 ] && [ "${AUTH%%\?*}" = "$ISSUER/authorize" ]'
authz "$AUTH" && callback "$CB" && finish "$JS" "$DONE"
t "... and comes back to the same path" '[ "$FINAL" = "https://$R1/deep/page?x=1" ]'
SI_LIFE=43200000; reconf

# ---- 11. Sign-out -------------------------------------------------------------------------
echo "== 11. sign-out"
newjar out; signin "$J" "https://$R1/"; JO=$J
req -b "$JO" -H 'Sec-Fetch-Site: cross-site' "https://$R1/.nextgen/sign-out"
t "sign-out asked for by another site: 403, and the cookie is not cleared" '[ "$CODE" = 403 ] && [ -z "$(hdr set-cookie)" ]'
req -b "$JO" -H 'Sec-Fetch-Site: same-site' "https://$R1/.nextgen/sign-out"
t "sign-out asked for by a sibling host (same-site): 403" '[ "$CODE" = 403 ]'
n0=$(reqs 1)
req -b "$JO" -c "$JO" -H 'Sec-Fetch-Site: same-origin' "https://$R1/.nextgen/sign-out"
t "sign-out: a plain page, the cookie cleared with the same attributes, a line for the provider's own sign-out, nothing to the app" '[ "$CODE" = 200 ] && grep -q "^signed out of $R1$" "$B" && setc __Host-nextgen-sign-in | grep -q "^__Host-nextgen-sign-in=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Lax$" && grep -q "sign out at the provider too: $ISSUER/end-session" "$B" && [ "$(reqs 1)" = "$n0" ]'
req -b "$JO" "https://$R1/"
t "the browser then has no sign-in on that host: 401" '[ "$CODE" = 401 ] && [ -z "$(cookie "$JO" $R1 __Host-nextgen-sign-in)" ]'
req -b "$JA" "https://$R2/two"
t "a sign-in on another host is untouched by it" '[ "$CODE" = 200 ]'

# ---- 12. Fail closed ----------------------------------------------------------------------
echo "== 12. fail closed, the sign-in host and the reserved path (threats 13 and 14)"
n0=$(reqs 1)
for p in / /.nextgen/sign-out /.nextgen/sign-in/done /.nextgen/sign-in/callbackx /.nextgen/; do
	req -b "$JA" -H 'Accept: text/html' "https://$S$p"
	[ "$CODE" = 404 ] || break
done
t "the sign-in host answers 404 on every path but the callback" '[ "$CODE" = 404 ] && [ "$p" = /.nextgen/ ]'
req -X POST "https://$S/.nextgen/sign-in/callback"
t "the callback takes GET only: a POST is 405" '[ "$CODE" = 405 ]'
EXTRA_PUBLIC=,$(route squat "$S" public "" $A1) EXTRA_SIGNED=,$(route squat2 "$S" signed-in "$(uuid)" $A1); reconf
req -H 'Accept: text/html' "https://$S/"
t "a route at the sign-in host, public or signed-in, is not served there: 404, nothing to its app" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
EXTRA_PUBLIC=,$(route wrong1 "wrong1.$ZONE" signed-in "$(uuid)" $A1),$(route wrong2 "wrong2.$ZONE" members "" $A1) EXTRA_SIGNED=,$(route wrong3 "wrong3.$ZONE" public "" $A1),$(route wrong4 "wrong4.$ZONE" members "$(uuid)" $A1),$(route wrong5 "wrong5.$ZONE" signed-in "" $A1); reconf
codes=""
for h in wrong1 wrong2 wrong3 wrong4 wrong5; do
	req --connect-to "$h.$ZONE:443:127.0.0.1:$GWS" -H 'Accept: text/html' -b "$JA" "https://$h.$ZONE/"
	codes="$codes$CODE "
done
t "routes whose who does not fit their list are not served (404), and a signed-in route with no identity answers 503: $codes" '[ "$codes" = "404 404 404 404 503 " ] && [ "$(reqs 1)" = "$n0" ]'
EXTRA_PUBLIC="" EXTRA_SIGNED=""; reconf
req -b "$JA" "https://$R1/.nextgen/other"
t "the reserved path on a route's host is the gateway's: 404, nothing to the app" '[ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
req -b "$JA" --path-as-is "https://$R1/%2enextgen/sign-in/done"
t "the reserved path spelt /%2enextgen/ is the gateway's too: nothing to the app" '[ "$CODE" = 400 ] && [ "$(reqs 1)" = "$n0" ]'
SI_ON=0; reconf
req -b "$JA" -H 'Accept: text/html' "https://$R1/"
c1=$CODE
req "https://$S/.nextgen/sign-in/callback?code=x&state=y"
t "with no sign-in settings (the provider's check never passed): 503 on the route, cookie or not; 404 at the sign-in host; nothing to the app" '[ "$c1" = 503 ] && [ "$CODE" = 404 ] && [ "$(reqs 1)" = "$n0" ]'
req "https://$PUB/"
t "... while the public route is served as before" '[ "$CODE" = 200 ]'
SI_ON=1; reconf
t "the settings back: the earlier cookie opens" 'req -b "$JA" "https://$R1/" && [ "$CODE" = 200 ]'
CERT_KEY=$W/ca.key; reconf
req -b "$JA" "https://$R1/"
t "a snapshot whose certificate pair does not match is skipped and logged, and the certificate held before keeps serving" '[ "$CODE" = 200 ] && gwlog | grep -q "private key does not match public key; skipped" && gwlog | tail -3 | grep -q "kept from before"'
CERT_KEY=$W/gw.key; reconf
if [ -n "${OLD_NEXTGEN:-}" ]; then
	NEXTGEN_TEST_HOOKS=1 "${ASGW[@]}" "$OLD_NEXTGEN" gateway --test-snapshot "$W/snap.json" --test-https $OGS --test-http $OGP >"$W/old-gw.log" 2>&1 &
	PIDS="$PIDS $!"
	sleep 1.5
	n0=$(reqs 1)
	old() { curl -sS --max-time 10 --cacert "$W/roots.pem" --connect-to "$1:443:127.0.0.1:$OGS" -o /dev/null -w '%{http_code}' -b "$JA" -H 'Accept: text/html' "https://$1/"; }
	t "a gateway from before sign-in, given this snapshot: 404 for the signed-in route, never the app; the public route is served" '[ "$(old $R1)" = 404 ] && [ "$(old $R2)" = 404 ] && [ "$(old $PUB)" = 200 ] && [ "$(reqs 1)" = "$n0" ]'
else
	skip "a gateway from before sign-in, given this snapshot (set OLD_NEXTGEN)"
fi

# ---- 13. Every cookie, and nothing secret in a log ------------------------------------------
echo "== 13. every Set-Cookie of the run, and the logs (threats 10 and 12)"
all=$(cat "$W"/hdr/*.h | tr -d '\r' | grep -i '^set-cookie:' | grep -v '^[Ss]et-[Cc]ookie: app=kept' | sort -u)
t "every Set-Cookie the gateway sent ($(printf '%s\n' "$all" | wc -l | tr -d ' ') distinct) has a __Host- name, Path=/, HttpOnly, Secure, SameSite=Lax and no Domain" '[ -n "$all" ] && ! printf "%s\n" "$all" | grep -Ev "^[Ss]et-[Cc]ookie: __Host-nextgen-sign-in(-start)?=[A-Za-z0-9._-]*; Path=/; Max-Age=[0-9]+; HttpOnly; Secure; SameSite=Lax$"'
code1=$(param "$CB1" code)
leak() { cat "$W/gw.log" "$W"/app?.log | grep -cF -- "$1"; }
t "the gateway's log and the apps' logs hold no client secret, gateway key, code, state, ticket, cookie value or token" '[ "$(leak SECRET-MARKER)" = 0 ] && [ "$(leak "$K1")" = 0 ] && [ "$(leak "$code1")" = 0 ] && [ "$(leak "$(param "$CB1" state)")" = 0 ] && [ "$(leak "$(param "$DONE1" t)")" = 0 ] && [ "$(leak "$COOKIE1")" = 0 ] && [ "$(leak eyJ)" = 0 ] && [ "$(leak ACCESS-TOKEN-MARKER)" = 0 ] && [ "$(leak REFRESH-TOKEN-MARKER)" = 0 ] && [ "$(leak DESCRIPTION-MARKER)" = 0 ] && [ "$(leak "v1.1.")" = 0 ]'
t "the gateway's command line and environment hold no secret" '! tr "\0" "\n" </proc/$GWPID/cmdline | grep -q SECRET-MARKER && ! (tr "\0" "\n" </proc/$GWPID/environ 2>/dev/null | grep -q SECRET-MARKER)'
t "the provider's log holds paths only: no code and no secret" '! grep -qF -- "$code1" "$W/provider.log" && ! grep -q SECRET-MARKER "$W/provider.log"'
t "every refusal the gateway logged gave a reason from the fixed list" '! gwlog | grep "sign-in refused:" | grep -Ev ": (state|used|route|exchange|alg|signature|iss|aud|time|nonce|sub|claim|size|browser|provider|busy)( \(.*\))?$"'

echo "== not shown here: everything that needs a real browser (the __Host- and SameSite rules, a service worker, the redirect chain as a browser runs it), a provider this project did not write, a state or ticket past its own expiry, and the node's rules"
echo "$PASSN passed, $FAILN failed, $SKIPN not shown, in $SECONDS s"
[ "$FAILN" = 0 ]

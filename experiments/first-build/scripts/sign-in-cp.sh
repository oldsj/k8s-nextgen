#!/usr/bin/env bash
# sign-in-cp.sh: the control plane's half of sign-in at the gateway (plans/c4-sign-in.md,
# "Build log: C4 (control plane)"), with fake nodes and no gateway. It shows the plan-time
# refusals, the provider's recorded description and keys, the sign-in key and its rotation,
# what a node is sent and which node is sent it, each diagnosis, and that no secret or key is
# in the store, the kept log or any output.
#
#   NEXTGEN=bin/nextgen scripts/sign-in-cp.sh
#   NEXTGEN=... OIDC_STANDIN=/path/to/oidc-standin scripts/sign-in-cp.sh   # without go
#   SIGNIN_PORT=19443 ...        # three loopback ports from here: the test provider, the
#                                # stand-in, and one nothing listens on
#
# It needs bash 3.2 and python3. The provider is `nextgen debug oidc-provider`. Its lies are
# about ID tokens, so the lies about a description and a key set come from
# verify/oidc-standin, which the script builds unless OIDC_STANDIN names one.
set -u

cd "$(dirname "$0")/.."
BIN=${NEXTGEN:-bin/nextgen}
TMPROOT=${TMPDIR:-/tmp}
WORK=$(mktemp -d "${TMPROOT%/}/sign-in-cp.XXXXXX")
PRIV=$WORK.private # what holds values on purpose: the provider's secret file, the fakes' dumps. Never searched, removed at exit.
mkdir -p "$PRIV" && chmod 700 "$PRIV"
TOK=$WORK/tokens
D=$WORK/main
P0=${SIGNIN_PORT:-19443}
ISS="https://127.0.0.1:$P0"
ISS2="https://127.0.0.1:$((P0 + 1))"
DEAD="https://127.0.0.1:$((P0 + 2))"
PIDS=""
STEP=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() { for p in $PIDS; do kill -9 "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf "$PRIV"; }
trap cleanup EXIT

OUT=""
CODE=0
# nx WANT ARGS...: a client command as the owner. Every output is kept in outputs.log, which
# the last step searches.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	printf '$ nextgen %s\n%s\n' "$*" "$OUT" >>"$WORK/outputs.log"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
lacks() { case $OUT in *"$1"*) fail "${2:-output} has \"$1\": $OUT" ;; esac; }
show() { say "$OUT" | grep -E "$1" | sed 's/^/    /'; }
waitfor() {
	local secs=$1 pat=$2 i=0
	shift 2
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -gt $((secs * 2)) ] && fail "after $secs s, nextgen $* shows no /$pat/: $OUT"
		sleep 0.5
	done
}
# inlog SECS FILE PATTERN: wait for a line in a log.
inlog() {
	local i=0
	until grep -Eq -- "$3" "$2" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt $(($1 * 2)) ] && fail "after $1 s, $2 has no /$3/: $(tail -20 "$2" 2>/dev/null)"
		sleep 0.5
	done
}
# listening SECS LOG PID: wait for a provider's "listening" line.
listening() { inlog "$1" "$2" 'listening|ready|serving' ; kill -0 "$3" 2>/dev/null || fail "it exited: $(cat "$2")"; }
last() { nx 0 status --field last; say "$OUT"; }
id() { nx 0 get "$2" "$3" --tenant "$1" --field id; say "$OUT"; }
# put FILE KIND NAME FIELDS-JSON
put() { printf '{"changes":[{"op":"put","kind":"%s","name":"%s","fields":%s}]}' "$2" "$3" "$4" >"$WORK/$1.json"; }
# idp FILE ISSUER CA-FILE ROTATIONS [NAME]: an identity provider.
idp() {
	python3 -I - "$2" "$3" "$4" "${5:-home}" <<'PY' >"$WORK/$1.json"
import json, sys
issuer, ca, rot, name = sys.argv[1:]
f = {"issuer": issuer, "client_id": "nextgen-test", "client_secret": "oidc", "key_rotations": int(rot)}
if ca:
    f["ca"] = open(ca).read()
print(json.dumps({"changes": [{"op": "put", "kind": "identity_provider", "name": name, "fields": f}]}))
PY
}
# fake NAME [FLAGS...]: a fake node; its log is $WORK/NAME/log, what it was sent $PRIV/NAME.json.
fake() {
	local name=$1 tok
	shift
	mkdir -p "$WORK/$name"
	tok=$(eval "printf '%s' \"\$TOKEN_$(say "$name" | tr - _)\"")
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$name" --dir "$WORK/$name" \
		--script page=listen:8080,open=listen:8080,old=listen:8080 --test-sign-ins-out "$PRIV/$name.json" "$@" >>"$WORK/$name/log" 2>&1 &
	PIDS="$PIDS $!"
}

STANDIN=${OIDC_STANDIN:-$WORK/oidc-standin}
[ -n "${OIDC_STANDIN:-}" ] || go build -o "$STANDIN" ./verify/oidc-standin || fail "build verify/oidc-standin, or set OIDC_STANDIN"
"$BIN" debug protocol --check >/dev/null || fail "the node protocol's schema is not the pinned one"

TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_fake_a=$("$BIN" token add --file "$TOK" --node fake-a | tail -1)
TOKEN_fake_b=$("$BIN" token add --file "$TOK" --node fake-b | tail -1)
TOKEN_fake_c=$("$BIN" token add --file "$TOK" --node fake-c | tail -1)
TOKEN_fake_d=$("$BIN" token add --file "$TOK" --node fake-d | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_fake_c" ] || fail "token add printed no token"
SECRET1="first-client-secret-$RANDOM$RANDOM$RANDOM"
SECRET2="second-and-longer-client-secret-$RANDOM$RANDOM$RANDOM"
printf '%s' "$SECRET1" >"$PRIV/client-secret"

# The control plane, with the sign-in controller's refresh and first retry at 3 s (10 min and
# 1 min otherwise).
mkdir -p "$D"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_REFRESH=3s NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err" &
SPID=$!
PIDS="$PIDS $SPID"
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$SPID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready within 30 s"
	sleep 0.1
done
URL="http://$(cat "$D/nextgen.addr")"
# The test provider, and the stand-in that lies about its description and keys.
"$BIN" debug oidc-provider --listen "127.0.0.1:$P0" --issuer "$ISS" --client-id nextgen-test --client-secret-file "$PRIV/client-secret" \
	--redirect-uri "https://sign-in.d.example.com/.nextgen/sign-in/callback" --ca-out "$WORK/provider-root.pem" >"$WORK/provider.log" 2>&1 &
PPID1=$!
PIDS="$PIDS $PPID1"
echo good >"$WORK/mode"
"$STANDIN" --listen "127.0.0.1:$((P0 + 1))" --ca-out "$WORK/standin-root.pem" --mode-file "$WORK/mode" >"$WORK/standin.log" 2>&1 &
SIPID=$!
PIDS="$PIDS $SIPID"
inlog 10 "$WORK/standin.log" listening
i=0
until [ -s "$WORK/provider-root.pem" ]; do
	i=$((i + 1))
	[ $i -gt 100 ] && fail "the test provider wrote no root: $(cat "$WORK/provider.log")"
	sleep 0.1
done
sleep 0.5

step "1. Before a provider is declared: what plan refuses"
sed 's/NAME/app/' examples/stage2/tenant.json >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" >"$PRIV/in"; nx 0 secret set tsig --tenant root <"$PRIV/in"
printf '{"changes":[
	{"op":"put","kind":"gateway","name":"gw","fields":{"node":"fake-a","address":"192.0.2.10"}},
	{"op":"put","kind":"gateway","name":"gw2","fields":{"node":"fake-b","address":"192.0.2.11"}},
	{"op":"put","kind":"gateway","name":"gw3","fields":{"node":"fake-c","address":"192.0.2.12"}},
	{"op":"put","kind":"domain","name":"d","fields":{"domain":"d.example.com","dns":"rfc2136","credential":"tsig","dns_server":"127.0.0.1:1","dns_key_name":"k"}}]}' >"$WORK/edge.json"
nx 0 apply -f "$WORK/edge.json" --tenant root
printf '{"changes":[
	{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
	{"op":"put","kind":"workload","name":"open","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
	{"op":"put","kind":"workload","name":"old","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
	{"op":"put","kind":"route","name":"open","fields":{"host":"open.d.example.com","to":"open","port":8080,"who":"public","gateway":"gw2"}}]}' >"$WORK/apps.json"
nx 0 apply -f "$WORK/apps.json" --tenant app
route() { put "$1" route "$2" "{\"host\":\"$3\",\"to\":\"$2\",\"port\":8080,\"who\":\"$4\",\"gateway\":\"$5\"}"; }
route page page page.d.example.com signed-in gw
nx 2 plan -f "$WORK/page.json" --tenant app
# With no provider a signed-in route is the built-in sign-in (plans/first-fifteen-minutes.md,
# slice 7), which needs its gateway's sign-in host; groups need a provider.
need "error[R0211] page.who: gateway gw has no sign-in host" "a signed-in route with no provider, on a gateway with no sign-in host"
show 'R0211|help'
put groups route page '{"host":"page.d.example.com","to":"page","port":8080,"who":"signed-in","gateway":"gw","groups":["staff"]}'
nx 2 plan -f "$WORK/groups.json" --tenant app
need "error[R0210] page.groups: groups are read from an identity provider, and none is declared" "a signed-in route naming groups with no provider"
show 'R0210'
route members page page.d.example.com members gw
nx 2 plan -f "$WORK/members.json" --tenant app
need "error[R0211] page.who: gateway gw has no sign-in host" "who members, on a gateway with no sign-in host"
show 'R0211'
idp idp "$ISS" "$WORK/provider-root.pem" 0
nx 2 plan -f "$WORK/idp.json" --tenant app
need "error[P0209]" "an identity provider outside the root tenant"
show 'P0209'
nx 2 plan -f "$WORK/idp.json" --tenant root
need "error[P0501]" "a client secret that is not set"
show 'P0501'
printf '%s' "$SECRET1" >"$PRIV/in"; nx 0 secret set oidc --tenant root <"$PRIV/in"
idp bad "http://127.0.0.1:$P0" "" 0
nx 2 plan -f "$WORK/bad.json" --tenant root
need "error[P0104] home.issuer" "an issuer over plain HTTP"
show 'P0104'
python3 -I - "$WORK/idp.json" >"$WORK/badca.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["changes"][0]["fields"]["ca"] = "not a certificate"; print(json.dumps(c))
PY
nx 2 plan -f "$WORK/badca.json" --tenant root
need "error[P0104] home.ca" "a ca that is not PEM"
show 'P0104'

step "2. The provider is declared, read, and recorded"
nx 0 plan -f "$WORK/idp.json" --tenant root
need "checked: the control plane reads $ISS/.well-known/openid-configuration" "the provider's plan"
need "(default)" "the provider's plan marks its defaults"
need "secret oidc field value: version 1, the client secret" "the provider's plan"
say "the plan of the identity provider:"
say "$OUT" | sed 's/^/    /'
nx 0 apply -f "$WORK/idp.json" --tenant root
PID_IDP=$(id root identity_provider home)
waitfor 20 'provider_metadata' decisions --from 1.0 --target "$PID_IDP" --kind provider_metadata
need "public signing keys" "the recorded decision"
need "ES384" "the recorded decision"
say "the decision, by controller:sign-in:"
show 'provider_metadata'
idp second "$ISS2" "$WORK/standin-root.pem" 0 other
nx 2 plan -f "$WORK/second.json" --tenant root
need "error[R0605] other: home is already the cluster's identity provider" "a second provider"
show 'R0605'

step "3. The sign-in key: made by the control plane, shown to nobody"
waitfor 20 'sign-in-key' secret show sign-in-key --tenant root
say "$OUT" | sed 's/^/    /'
need "made by controller:sign-in: the control plane's own" "who made the sign-in key"
# The control plane's own secrets: nobody else writes or reads one, nothing names one, and
# their names are reserved whether or not the secret exists yet.
printf 'x' >"$PRIV/in"
for cmd in "secret reveal sign-in-key" "secret set sign-in-key" "secret set sign-in-key --stage" "secret roll sign-in-key" "secret destroy sign-in-key --version 1" \
	"secret generate sign-in-key" "secret set tls-anything" "secret set tls-d" "secret generate acme-account"; do
	nx any $cmd --tenant root <"$PRIV/in"
	[ "$CODE" != 0 ] || fail "the owner's $cmd was not refused"
	need "error[P0507]" "the owner's $cmd"
	say "$cmd, as the owner:"
	show 'P0507' | head -1 | cut -c1-260
done
nx 0 secret show sign-in-key --tenant root
need "latest: v1" "the sign-in key after the refused commands"
ref() { printf '{"changes":[{"op":"put","kind":"workload","name":"keythief","fields":{"image":"docker.io/library/busybox:1.37","secrets":[{"secret":"%s","field":"value","path":"/run/secrets/k"}]}}]}' "$1" >"$WORK/thief.json"; }
for sn in sign-in-key tls-d tls-not-made-yet acme-account; do
	ref "$sn"
	nx 2 plan -f "$WORK/thief.json" --tenant root
	need "error[P0507] keythief.secrets[0].secret: secret $sn is the control plane's own" "a root workload that names $sn"
done
say "a workload in the root tenant that names sign-in-key, tls-d, tls-not-made-yet or acme-account:"
show 'P0507|help'
nx any apply -f "$WORK/thief.json" --tenant root
[ "$CODE" != 0 ] || fail "a workload that names a control plane secret was applied"
put credthief domain d2 '{"domain":"d2.example.com","dns":"rfc2136","credential":"sign-in-key","dns_server":"127.0.0.1:1","dns_key_name":"k"}'
nx 2 plan -f "$WORK/credthief.json" --tenant root
need "error[P0507] d2.credential" "a domain whose credential is the sign-in key"
python3 -I - "$WORK/idp.json" >"$WORK/idpthief.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["changes"][0]["fields"]["client_secret"] = "sign-in-key"; print(json.dumps(c))
PY
nx 2 plan -f "$WORK/idpthief.json" --tenant root
need "error[P0507] home.client_secret" "an identity provider whose client secret is the sign-in key"
say "a domain's credential and the provider's client secret that name it are refused the same way (P0507)"
grep -q "the sign-in key, secret sign-in-key, is at version 1 of 1" "$D.out" "$D.err" || fail "the server's log has no line for the key"

step "4. A gateway's sign-in host, and a signed-in route: refusals, then the plan"
nx 2 plan -f "$WORK/page.json" --tenant app
need "error[R0211] page.who: gateway gw has no sign-in host" "a signed-in route on a gateway with no sign-in host"
need "sign-in.d.example.com" "R0211's suggestion"
need "https://sign-in.d.example.com/.nextgen/sign-in/callback" "R0211's redirect URI"
show 'R0211|help'
gwput() { put "$1" gateway "$2" "{\"node\":\"$3\",\"address\":\"$4\",\"sign_in_host\":\"$5\"}"; }
gwput gwbad gw fake-a 192.0.2.10 sign-in.elsewhere.example
nx 2 plan -f "$WORK/gwbad.json" --tenant root
need "error[R0701] gw.sign_in_host: sign-in host sign-in.elsewhere.example is not one label below a declared domain that obtains certificates" "a sign-in host outside every domain"
show 'R0701|help'
gwput gwbad gw fake-a 192.0.2.10 open.d.example.com
nx 2 plan -f "$WORK/gwbad.json" --tenant root
need "error[R0702] gw.sign_in_host: open.d.example.com is already routed by" "a sign-in host that is a route's host"
show 'R0702'
gwput gw gw fake-a 192.0.2.10 sign-in.d.example.com
nx 0 plan -f "$WORK/gw.json" --tenant root
need "register https://sign-in.d.example.com/.nextgen/sign-in/callback at the identity provider, once" "the gateway's plan"
say "the plan of the gateway's sign-in host:"
show 'sign-in|register'
nx 0 apply -f "$WORK/gw.json" --tenant root
gwput gw3 gw3 fake-c 192.0.2.12 sign-in.d.example.com
nx 2 plan -f "$WORK/gw3.json" --tenant root
need "is already gateway gw's sign-in host" "two gateways with one sign-in host"
gwput gw3 gw3 fake-c 192.0.2.12 login.d.example.com
nx 0 apply -f "$WORK/gw3.json" --tenant root
route taken open sign-in.d.example.com public gw2
nx 2 plan -f "$WORK/taken.json" --tenant app
need "error[R0209] open.host: sign-in.d.example.com is gateway gw's sign-in host" "a route at a sign-in host"
show 'R0209'
nx 0 plan -f "$WORK/page.json" --tenant app
need "who: signed-in" "the route's plan"
need "(default)" "the route's plan marks its defaults"
need "a node whose agent does not enforce sign-in is not sent this route" "the route's plan"
say "the plan of a signed-in route:"
say "$OUT" | sed 's/^/    /'
nx 0 apply -f "$WORK/page.json" --tenant app
route old old old.d.example.com signed-in gw3
nx 0 apply -f "$WORK/old.json" --tenant app

step "5. Two nodes: only the one whose gateway serves a signed-in route is sent the secret and keys"
fake fake-a
fake fake-b
inlog 20 "$WORK/fake-a/log" '^sign-in gw: host sign-in.d.example.com, provider home'
inlog 20 "$WORK/fake-b/log" 'route app/open open.d.example.com'
say "fake-a, whose gateway gw serves the signed-in route app/page, prints:"
grep -A4 '^sign-in gw' "$WORK/fake-a/log" | tail -5 | sed 's/^/    /'
grep -q "1 keys held, client secret held (${#SECRET1} bytes)" "$WORK/fake-a/log" || fail "fake-a's line lacks the key and the secret's size"
grep -q "route app/page page.d.example.com -> page port 8080, who signed-in" "$WORK/fake-a/log" || fail "fake-a has no signed-in route"
grep -q 'it carries no identity' "$WORK/fake-a/log" && fail "a route was sent with no identity"
grep -q 'sign-in' "$WORK/fake-b/log" && fail "fake-b, with only a public route, was sent a sign-in: $(grep sign-in "$WORK/fake-b/log")"
[ "$(cat "$PRIV/fake-b.json")" = "[]" ] || fail "fake-b was sent sign-ins"
python3 -I - "$PRIV/fake-a.json" "$PRIV/client-secret" <<'PY' || fail "what fake-a was sent is not what the gateway's half needs"
import base64, json, re, sys
s = json.load(open(sys.argv[1]))
assert len(s) == 1, s
s = s[0]
assert s["client_secret"] == open(sys.argv[2]).read(), "the client secret is not the one set"
assert s["host"] == "sign-in.d.example.com" and s["gateway"] == "gw" and s["provider"] == "home"
assert s["token_auth"] in ("basic", "post") and s["name_claim"] == "sub" and s["signed_in_for_ms"] == 12 * 3600 * 1000
assert "openid" in s["scopes"] and s["algs"] == ["ES384"], (s["scopes"], s["algs"])
for e in ("authorization_endpoint", "token_endpoint"):
    assert s[e].startswith(s["issuer"] + "/"), s[e]
ks = json.loads(s["jwks"])["keys"]
assert len(ks) == 1 and set(ks[0]) <= {"kty", "kid", "alg", "use", "crv", "x", "y"}, ks
assert "BEGIN CERTIFICATE" in s["ca_pem"]
assert len(s["keys"]) == 1 and re.fullmatch("[0-9]+", s["keys"][0]["id"]) and len(base64.b64decode(s["keys"][0]["key"], validate=True)) == 32
PY
say "fake-a was sent the client secret as set, one 32-byte gateway key, the provider's endpoints on its own origin and its one public key; fake-b, with one public route, was sent no sign-in"
say "fake-b's log has no sign-in line; its gateway:"
grep -E '^gateway|^  route' "$WORK/fake-b/log" | tail -2 | sed 's/^/    /'
# A node whose agent does not say it enforces sign-in.
fake fake-c --capability 1
inlog 20 "$WORK/fake-c/log" 'gateway gw3 .* 0 routes'
grep -q 'sign-in\|signed-in' "$WORK/fake-c/log" && fail "fake-c, which does not enforce sign-in, was sent a signed-in route or a sign-in"
[ "$(cat "$PRIV/fake-c.json")" = "[]" ] || fail "fake-c was sent sign-ins"
waitfor 20 'not served' node fake-c
need "route app/old (old.d.example.com, who signed-in) on gateway gw3 is not sent to node fake-c and not served there: its agent does not support sign-in yet" "nextgen node fake-c"
say "fake-c says capability 1, as an agent from before sign-in does. It is sent no signed-in route and no sign-in; \`nextgen node fake-c\` says:"
show 'not served'
RID=$(id app route old)
waitfor 20 'R0212 open' decisions --from 1.0 --target "$RID" --kind diagnosis
say "and the route has a diagnosis:"
show 'R0212'

step "6. A new client secret: its plan names the identity provider, and the node is sent it"
printf '%s' "$SECRET2" >"$PRIV/in"; nx 0 secret set oidc --tenant root --plan <"$PRIV/in"
need "identity_provider home" "the plan of secret set"
need "each gateway that serves a signed-in route is sent the new client secret" "the plan of secret set"
say "the plan of \`secret set oidc\`:"
say "$OUT" | sed 's/^/    /'
printf '%s' "$SECRET2" >"$PRIV/in"; nx 0 secret set oidc --tenant root <"$PRIV/in"
inlog 20 "$WORK/fake-a/log" "client secret held \(${#SECRET2} bytes\)"
python3 -I -c 'import json,sys; assert json.load(open(sys.argv[1]))[0]["client_secret"] == sys.argv[2]' "$PRIV/fake-a.json" "$SECRET2" || fail "fake-a does not hold the new client secret"
say "fake-a now holds a client secret of ${#SECRET2} bytes, the new one"
nx 0 secret show oidc --tenant root
need "identity_provider home" "secret show names who runs the version"
show 'identity_provider'

# Where a secret may be delivered: files below /run/secrets/ only, none inside another's
# directory, and no variable the loader or the shell acts on (nodeproto/secretrule.go, which
# the node applies again).
printf '%s' "an-ordinary-value" >"$PRIV/in"; nx 0 secret set appkey --tenant app <"$PRIV/in"
deliver() { printf '{"changes":[{"op":"put","kind":"workload","name":"reader","fields":{"image":"docker.io/library/busybox:1.37","secrets":%s}}]}' "$1" >"$WORK/reader.json"; nx "$2" plan -f "$WORK/reader.json" --tenant app; }
deliver '[{"secret":"appkey","field":"value","path":"/etc/passwd"}]' 2
need "error[P0504] reader.secrets[0].path" "a secret file at /etc/passwd"
need "is not below /run/secrets/" "a secret file at /etc/passwd"
show 'P0504'
deliver '[{"secret":"appkey","path":"/etc"}]' 2
need "is not below /run/secrets/" "a whole secret as a directory at /etc"
deliver '[{"secret":"appkey","path":"/run/secrets/a"},{"secret":"appkey","field":"value","path":"/run/secrets/a/b"}]' 2
need "error[P0504] reader.secrets" "a secret file inside another delivery's directory"
show 'P0504'
deliver '[{"secret":"appkey","field":"value","deliver":"environment","variable":"LD_PRELOAD"}]' 2
need "error[P0504] reader.secrets" "a secret in LD_PRELOAD"
show 'P0504'
deliver '[{"secret":"appkey","field":"value","deliver":"environment","variable":"PATH"}]' 2
need "error[P0504] reader.secrets" "a secret in PATH"
deliver '[{"secret":"appkey","field":"value","path":"/run/secrets/appkey"},{"secret":"appkey","field":"value","deliver":"environment","variable":"APP_KEY"}]' 0
say "a file below /run/secrets/ and a variable named APP_KEY are accepted"

step "7. Rotating the sign-in key: key_rotations rises by one"
KEY1=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[0]["keys"][0]["key"])' "$PRIV/fake-a.json")
idp rot "$ISS" "$WORK/provider-root.pem" 1
nx 0 plan -f "$WORK/rot.json" --tenant root
need "the sign-in key is rotated once: sign-ins made before it keep working, since the previous key is sent for 12h more" "the rotation's plan"
show 'rotated'
nx 0 apply -f "$WORK/rot.json" --tenant root
inlog 20 "$WORK/fake-a/log" 'gateway keys, newest first: version 2 \(32 bytes\), version 1 \(32 bytes\)'
grep 'gateway keys' "$WORK/fake-a/log" | tail -1 | sed 's/^/    fake-a: /'
python3 -I - "$PRIV/fake-a.json" "$KEY1" <<'PY' || fail "after a rotation fake-a does not hold the new key and then the old one"
import json, sys
k = json.load(open(sys.argv[1]))[0]["keys"]
assert [x["id"] for x in k] == ["2", "1"] and k[1]["key"] == sys.argv[2] and k[0]["key"] != k[1]["key"]
PY
say "the old gateway key is still sent, second, so cookies sealed under it keep opening for one sign-in lifetime"
idp down "$ISS" "$WORK/provider-root.pem" 0
nx 2 plan -f "$WORK/down.json" --tenant root
need "error[P0104] home.key_rotations" "key_rotations lowered"
show 'P0104'
idp jump "$ISS" "$WORK/provider-root.pem" 500
nx 2 plan -f "$WORK/jump.json" --tenant root
need "error[P0104] home.key_rotations: key_rotations is 1 and rises by one a change, to 2" "key_rotations raised by 499"
show 'P0104'
sed 's/"key_rotations": 1/"key_rotations": 1, "signed_in_for": "1h"/' "$WORK/rot.json" >"$WORK/shorter.json"
nx 0 plan -f "$WORK/shorter.json" --tenant root
need "signed_in_for changes from 12h to 1h for sign-ins made from now on; a sign-in already made keeps its 12h" "the plan of a shorter lifetime"
need "a rotation ends older sign-ins up to 11h early" "the plan of a shorter lifetime"
say "the plan of a shorter signed_in_for:"
show 'signed_in_for changes|after a rotation'

step "8. A provider that fails: each diagnosis, and the last good description stays in use"
idp standin "$ISS2" "$WORK/standin-root.pem" 1
nx 0 plan -f "$WORK/standin.json" --tenant root
need "every sign-in ends: a sign-in is bound to the issuer and the client ID, and this changes one" "the plan of a new issuer"
show 'every sign-in ends'
FROM=$(last)
nx 0 apply -f "$WORK/standin.json" --tenant root
waitfor 20 "read $ISS2" decisions --from "$FROM" --target "$PID_IDP" --kind provider_metadata
need "RS256 ES256" "the algorithms kept: the provider's list without HS256 and none"
show 'provider_metadata'
inlog 20 "$WORK/fake-a/log" "provider home \($ISS2\)"
python3 -I - "$PRIV/fake-a.json" <<'PY' || fail "what is sent of the stand-in's description is not filtered"
import json, sys
s = json.load(open(sys.argv[1]))[0]
assert s["algs"] == ["RS256", "ES256"] or s["algs"] == ["ES256", "RS256"], s["algs"]
assert s["token_auth"] == "post" and s["scopes"] == ["openid", "profile", "email", "groups"], (s["token_auth"], s["scopes"])
k = json.loads(s["jwks"])["keys"]
assert len(k) == 1 and "x5u" not in k[0], k
PY
say "from a provider that lists ES256, RS256, HS256 and none, the node is sent ES256 and RS256; the key's x5u member is not passed on"
# fault MODE CODE TEXT: the stand-in lies, the diagnosis opens, the node keeps its sign-in, the lie stops, the diagnosis ends.
fault() {
	FROM=$(last)
	echo "$1" >"$WORK/mode"
	waitfor 30 "$2 open" decisions --from "$FROM" --target "$PID_IDP" --kind diagnosis
	need "$3" "the diagnosis for $1"
	need "its gateways keep using what was read at" "the diagnosis for $1"
	say "$1:"
	say "$OUT" | grep "$2 open" | sed 's/ \[.*//; s/^/    /' | cut -c1-420
	python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); assert len(s) == 1 and s[0]["issuer"] == sys.argv[2] and len(s[0]["keys"]) == 2' "$PRIV/fake-a.json" "$ISS2" ||
		fail "fake-a lost its sign-in while the provider failed"
	[ "$1" = stopped ] && return
	echo good >"$WORK/mode"
	waitfor 60 "$2 ended ready" decisions --from "$FROM" --target "$PID_IDP" --kind diagnosis
}
fault wrong-issuer R0602 "it says its issuer is https://accounts.elsewhere.example, and $ISS2 is declared"
fault big R0601 "its answer is over the limit of 1048576 bytes"
fault weak-keys R0604 "none of its 4 keys can be used"
fault hs-only R0603 "it does not offer an ID token signing algorithm among"
fault redirect R0601 'it answered 302, a redirect; no redirect is followed'
fault other-origin R0603 "only the issuer's own origin, $ISS2, is asked or sent to"
grep -q "elsewhere" "$WORK/standin.log" && fail "the stand-in logged a request it should never get"
kill -9 "$SIPID" 2>/dev/null
wait "$SIPID" 2>/dev/null
echo stopped >"$WORK/mode"
FROM=$(last)
waitfor 30 "R0601 open" decisions --from "$FROM" --target "$PID_IDP" --kind diagnosis
need "the provider could not be reached over verified TLS; the control plane's log says why" "the diagnosis for a provider that is down"
case $OUT in *"connection refused"* | *"dial tcp"*) fail "the diagnosis carries a connection's result: $OUT" ;; esac
say "stopped (nothing listens at the issuer):"
say "$OUT" | grep "R0601 open" | sed 's/ \[.*//; s/^/    /' | cut -c1-420
inlog 30 "$D.out" 'identity provider home: R0601.*failure 3 in a row, next check in 12s'
say "the retries back off, 3 s doubling here (1 min doubling to 1 h without the test setting):"
grep -h 'identity provider home: R0601.*in a row' "$D.out" | tail -3 | sed 's/^.*controller:sign-in/    controller:sign-in/' | cut -c1-200
python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); assert len(s) == 1 and len(s[0]["keys"]) == 2' "$PRIV/fake-a.json" || fail "fake-a lost its sign-in while the provider was down"
say "fake-a still holds its sign-in, from the description read before"
# A provider that was never read: an issuer nothing listens at. The node's sign-in goes, and the route answers 503 there.
idp dead "$DEAD" "" 1
FROM=$(last)
nx 0 apply -f "$WORK/dead.json" --tenant root
waitfor 30 "R0601 open" decisions --from "$FROM" --target "$PID_IDP" --kind diagnosis
need "signed-in routes on its gateways answer 503 until this passes" "the diagnosis for a provider never read"
say "an issuer that was never read:"
say "$OUT" | grep "R0601 open" | sed 's/ \[.*//; s/^/    /' | cut -c1-420
i=0
until [ "$(cat "$PRIV/fake-a.json")" = "[]" ]; do
	i=$((i + 1))
	[ $i -gt 60 ] && fail "fake-a still holds a sign-in for an issuer whose description was never read"
	sleep 0.5
done
say "fake-a holds no sign-in now: a description read for another issuer is not used"
idp back "$ISS" "$WORK/provider-root.pem" 1
FROM=$(last)
nx 0 apply -f "$WORK/back.json" --tenant root
waitfor 30 "R0601 ended ready" decisions --from "$FROM" --target "$PID_IDP" --kind diagnosis
i=0
until grep -q "\"issuer\":\"$ISS\"" "$PRIV/fake-a.json"; do
	i=$((i + 1))
	[ $i -gt 60 ] && fail "fake-a was not sent its sign-in again"
	sleep 0.5
done
say "back at the test provider: read at once, R0601 ends, and fake-a holds its sign-in again"

step "9. A store from before these rules: a key someone chose, and a workload that names the key"
# A second control plane. A test hook lets plan accept what it now refuses, as a store written
# before the rules may hold it: the owner's own secret under the name sign-in-key, and a root
# workload that names it. Then the hook goes, and the control plane must not use either.
D1=$D
D=$WORK/before
CHOSEN="a-key-the-owner-chose-$RANDOM$RANDOM$RANDOM-0123456789abcdef0123456789abcdef"
# serve2 ENV...: the second control plane, at the same address each time.
LISTEN2=""
serve2() {
	rm -f "$D/nextgen.addr"
	mkdir -p "$D"
	env NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_REFRESH=3s "$@" "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" $LISTEN2 >>"$D.out" 2>>"$D.err" &
	S2PID=$!
	PIDS="$PIDS $S2PID"
	i=0
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$S2PID" 2>/dev/null || fail "the second server exited while starting: $(tail -3 "$D.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the second server was not ready within 30 s"
		sleep 0.1
	done
	LISTEN2="--listen $(cat "$D/nextgen.addr")"
}
serve2 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 NEXTGEN_TEST_SKIP_OWN_SECRET_CHECK=1
printf '%s' "$CHOSEN" >"$PRIV/in"; nx 0 secret set sign-in-key --tenant root <"$PRIV/in"
printf '%s' "$SECRET1" >"$PRIV/in"; nx 0 secret set oidc --tenant root <"$PRIV/in"
idp idp2 "$ISS" "$WORK/provider-root.pem" 0
nx 0 apply -f "$WORK/idp2.json" --tenant root
PID2=$(id root identity_provider home)
waitfor 20 'R0606 open' decisions --from 1.0 --target "$PID2" --kind diagnosis
need "secret sign-in-key in the root tenant was made by owner, not by the control plane, so it is not used" "the diagnosis for a key someone chose"
say "the control plane finds a secret named sign-in-key that the owner made. It does not use it:"
say "$OUT" | grep 'R0606 open' | sed 's/ \[.*//; s/^/    /' | cut -c1-420
kill -TERM "$S2PID"; wait "$S2PID" 2>/dev/null
serve2 # no hook that relaxes a rule: loopback is refused too
nx 0 secret show sign-in-key --tenant root
need "not made by controller:sign-in, which this name is reserved for: it is not used" "secret show for a key someone chose"
show 'not made by'
printf 'x' >"$PRIV/in"; nx any secret set sign-in-key --tenant root <"$PRIV/in"
need "error[P0507]" "a new version of the owner's secret under the reserved name"
need "takes no new version" "a new version of the owner's secret under the reserved name"
nx 0 secret destroy sign-in-key --version 1 --tenant root
say "the owner destroys the version they chose (the one command that is allowed on it); the control plane then makes its own:"
waitfor 20 "made by controller:sign-in: the control plane's own" secret show sign-in-key --tenant root
need "latest: v2" "the control plane's own key after the owner's version"
say "$OUT" | sed 's/^/    /' | cut -c1-240
nx any secret reveal sign-in-key --tenant root
need "error[P0507]" "revealing the key the control plane made"
# A workload that names the key, as a store from before the rule may hold one: the hook lets
# plan accept it, and then the hook goes again. It is given no value, and says so.
kill -TERM "$S2PID"; wait "$S2PID" 2>/dev/null
serve2 NEXTGEN_TEST_SKIP_OWN_SECRET_CHECK=1
ref sign-in-key
nx 0 apply -f "$WORK/thief.json" --tenant root
kill -TERM "$S2PID"; wait "$S2PID" 2>/dev/null
serve2
URL2="http://$(cat "$D/nextgen.addr")"
mkdir -p "$WORK/fake-d"
NEXTGEN_TOKEN="$TOKEN_fake_d" "$BIN" fake run --server "$URL2" --node fake-d --dir "$WORK/fake-d" --script keythief=listen:8080 >>"$WORK/fake-d/log" 2>&1 &
PIDS="$PIDS $!"
inlog 30 "$WORK/fake-d/log" "sign-in-key version [0-9]+: not sent: secret sign-in-key is the control plane's own, of controller:sign-in, and is given to no workload"
grep -q 'sign-in-key version [0-9]* (value' "$WORK/fake-d/log" && fail "the workload was sent the sign-in key: $(grep sign-in-key "$WORK/fake-d/log")"
say "a workload from before the rule that names sign-in-key is sent no value; its node logs:"
grep 'not sent' "$WORK/fake-d/log" | tail -1 | sed 's/^/    /' | cut -c1-300
# Rotation is not blocked by that workload.
idp rot2 "$ISS" "$WORK/provider-root.pem" 1
nx 0 apply -f "$WORK/rot2.json" --tenant root
waitfor 20 'latest: v3' secret show sign-in-key --tenant root
say "with that workload still declared, a rotation goes through: the key is at v3"
# The issuer is a loopback address, and this control plane has no test hook for it.
waitfor 30 'R0601 open' decisions --from 1.0 --target "$PID2" --kind diagnosis
need "the issuer's host resolves only to addresses the control plane does not connect to (loopback)" "the diagnosis for a loopback issuer"
say "without the test hook, an issuer on loopback is never connected to:"
say "$OUT" | grep 'R0601 open' | tail -1 | sed 's/ \[.*//; s/^/    /' | cut -c1-420
kill -TERM "$S2PID"; wait "$S2PID" 2>/dev/null
D=$D1

step "10. No secret and no key is in the store, the kept log or any output"
nx any log read --from 1
nx 0 get identity_provider home --tenant root
nx 0 history --id "$PID_IDP"
nx 0 decisions --from 1.0
cat >"$PRIV/pats.py" <<'PY'
import base64, json, sys
vals = {sys.argv[1], sys.argv[2], sys.argv[4], sys.argv[5]}
for k in json.load(open(sys.argv[3]))[0]["keys"]:
    vals.add(k["key"])
out = set()
for v in vals:
    out.add(v)
    raw = v.encode()
    for pad in (b"", b"x", b"xx"):  # base64 at each alignment, without the bytes the neighbours change
        e = base64.b64encode(pad + raw).decode()
        out.add(e[4 if pad else 0:len(e) - 4])
    try:
        out.add(base64.b64decode(v, validate=True).hex())
    except Exception:
        pass
print("\n".join(sorted(out)))
PY
PATS=$(python3 -I "$PRIV/pats.py" "$SECRET1" "$SECRET2" "$PRIV/fake-a.json" "$KEY1" "$CHOSEN")
[ -n "$PATS" ] || fail "no patterns to search for"
hits=$(grep -rlF -- "$PATS" "$WORK" 2>/dev/null)
[ -z "$hits" ] || fail "a client secret or a gateway key is in: $hits"
say "searched every file under the work directory (the store, its kept log and snapshots, the sealed secrets file, the server's log, the three fake nodes' logs and state, the providers' logs, and every command's output, log read, get, history and decisions included) for $(say "$PATS" | wc -l | tr -d ' ') patterns: both client secrets, the key the owner chose in step 9 and the two gateway keys sent, as text, as base64 at each alignment, and the keys as hex. None is there."
say "not searched for: the sign-in key itself. Nothing outside the control plane can read it; the keys derived from it were searched for."
grep -hE 'sign-in|client secret' "$D.out" "$D.err" | grep -vE 'controller:sign-in|not sent|not served' | head -3

say ""
say "sign-in-cp: every step passed"
rm -rf "$WORK"

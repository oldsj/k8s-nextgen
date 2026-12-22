#!/usr/bin/env bash
# one-application.d/device.sh, run by scripts/one-application.sh: group D of plans/one-application.md,
# another device (decision 10). Each PASS line carries the slice's letter and the plan's words. The
# steps on this computer always run; a step that needs the machines names them and is skipped, by
# name, when they are not set. It exits 1 when a step fails, else 0.
#
#   scripts/one-application.sh D
#   ONEAPP_BREAK=root scripts/one-application.sh D    # the slice's break: D.1 must fail
#
# The machines (scripts/oneapp/env.sh), as for group W0: ONEAPP_N_SSH and ONEAPP_D_SSH, each a
# command prefix that reaches a test machine as a user with passwordless sudo, from the environment
# or experiments/local.env. N is the node after W0.0: the application of examples/tasks ready
# behind gateway home, with the built-in sign-in. D is the device, with the browser of
# scripts/oneapp/b; b --install is run when it is not there. NEXTGEN, when set, is the binary for
# this computer; otherwise it is built here.
#
# ======== D, another device ========
#   D.1p  on this computer: a server, a fake node, and the gateway in its test mode on loopback
#         ports, handed what the fake node was sent. The plan of a route under the cluster's own
#         domain names where the gateway serves the root and the root's fingerprint, the one
#         `authority root` prints; a token whose line is the route's tenant, which may not read
#         the domain, is shown the same lines.
#   D.1   on this computer, curl as the device: GET of the plan's address on the gateway's port
#         80 is the root, byte for byte what `authority root` prints, so with its fingerprint, at
#         any host; HEAD the same; any other method 405; every other path, a query, a near
#         spelling, an absolute address and a host with no route 404; a routed host's other paths
#         the 308 to HTTPS, and a target that does not begin with / 400. ONEAPP_BREAK=root, the
#         slice's break: the gateway is handed another cluster's certificate for the route, so the
#         root it serves is that cluster's, and D.1 fails on the fingerprint.
#   D.1   again on N and D when both are set: D fetches the root from N's gateway with curl and
#         compares its fingerprint with the one `authority root` prints on N; other paths 404.
#   D.2   N and D: W0.1's trusted root and hosts line taken off D, and the browser's profile made
#         new; the hosts line added and the root FETCHED in D.1 trusted; the application loaded
#         by its name with no certificate warning; a code shown, admitted on N, and the page
#         going on by itself.
#   D.3   N and D, inside D.2 before and after the admit: a second Chromium profile on D (a
#         folder of its own, the same user's root store) opens the address the first profile's
#         code page is at, its state included, with the first profile's code added to the
#         address, since the page has no field to type a code into. It is shown a code of its
#         own; after the first code is admitted it is still not signed in, at the code page and
#         at the application.
#   D.4   N and D, after D.2: in the first profile, through the gateway: an account made on the
#         application's register endpoint and signed in on its own login page; a project's page
#         that shows a task made after it was opened; an upload of 5 MiB to a task and its
#         download, the same bytes.
#   D.5   N and D, after D.4: N rebooted; once the application is ready again, the same profile
#         opens it, signed in at the gateway and in the application, with no command.
# ======== end of D's header ========
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT" || exit 1
OA=$ROOT/scripts/oneapp
# shellcheck source=../oneapp/env.sh
. "$OA/env.sh"
oneapp_env "$ROOT"
say() { printf '%s\n' "$*"; }
nfail=0 npass=0 nskip=0
pass() { npass=$((npass + 1)); say "PASS $*"; }
fail() { nfail=$((nfail + 1)); say "FAIL $*"; }
skip() { nskip=$((nskip + 1)); say "SKIP $*"; }
summary() { say ""; say "one-application.sh: $npass passed, $nfail failed, $nskip skipped"; }
# A folder that could not be made stops the group: with T empty, the cleanup's copy would be of
# the computer's root folder.
T=$(mktemp -d "${TMPDIR:-/tmp}/nextgen-oneapp-d.XXXXXX") && [ -n "$T" ] && [ -d "$T" ] ||
	{ say "FAIL D: no temporary folder could be made under ${TMPDIR:-/tmp}: set TMPDIR to a folder that exists"; exit 1; }
PIDS=""
# ONEAPP_KEEP=DIR keeps the run's own files there.
cleanup() {
	local p
	for p in $PIDS; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ -n "$T" ] && [ -d "$T" ] || return 0
	[ -n "${ONEAPP_KEEP:-}" ] && mkdir -p "$ONEAPP_KEEP" && cp -R "$T/." "$ONEAPP_KEEP/" 2>/dev/null
	rm -rf "$T"
}
trap cleanup EXIT
# die: the frame on this computer could not be set up; the group stops there.
die() { fail "$*"; summary; exit 1; }
sha() { python3 -I -c 'import hashlib, ssl, sys; print("sha256:" + hashlib.sha256(ssl.PEM_cert_to_DER_cert(open(sys.argv[1]).read())).hexdigest())' "$1"; }
port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
fpof() { sed -n 's/.*, \(sha256:[0-9a-f]\{64\}\), valid until .*/\1/p' "$1" | head -1; } # the fingerprint authority root's line names
inlog() { # inlog SECS FILE TEXT: wait until FILE holds TEXT
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && return 1
		sleep 0.2
	done
}

# The two scripts the browser steps run on the device, beside b.py and fill.py in /opt/oneapp-b.
# Each is parsed here at every run, though only the machine steps run them.
cat >"$T/d3.py" <<'PY'
"""d3.py: slice D's D.3 on the device (scripts/one-application.d/device.sh sends it beside b.py).

A second Chromium profile: its own folder, the same user, so the same root store (~/.pki/nssdb).

  before URL CODE   open URL, the address the first profile's code page is at with its state,
                    with &code=CODE added (the page has no field to type a code into); print the
                    code this profile is shown; exit 0 when it has one and it is not CODE
  after URL CODE    the same once CODE is admitted, then the application; exit 0 only when
                    neither goes on to the application across two of the page's own reloads
"""

import os
import sys

from playwright.sync_api import sync_playwright

PROFILE = os.path.expanduser("~/.oneapp-b/profile2")
APP = "https://tasks.home.internal/"


def shown(page):
    try:
        return page.inner_text("#code", timeout=5000).strip()
    except Exception:
        return ""


def went_on(page, seconds):
    """Wait inside Playwright (a sleep would read a stale address) for the page to reach APP."""
    try:
        page.wait_for_url(lambda u: u.startswith(APP), timeout=seconds * 1000, wait_until="commit")
        return True
    except Exception:
        return False


def main():
    mode, url, code1 = sys.argv[1], sys.argv[2], sys.argv[3]
    typed = url + ("&" if "?" in url else "?") + "code=" + code1
    with sync_playwright() as p:
        ctx = p.chromium.launch_persistent_context(PROFILE, executable_path=p.chromium.executable_path,
                                                   headless=False, args=["--headless=new", "--no-sandbox"])
        try:
            page = ctx.new_page()
            page.goto(typed, wait_until="domcontentloaded", timeout=60000)
            c = shown(page)
            print("the code page with the first code in its address: at %s, shown %s"
                  % (page.url.split("?")[0], "a code of its own" if c and c != code1 else repr(c)))
            if mode == "before":
                return 0 if c and c != code1 else 1
            if went_on(page, 12):
                print("THE SECOND PROFILE WENT ON TO THE APPLICATION from the code page: %s" % page.url)
                return 1
            again = shown(page)
            page.goto(APP, wait_until="domcontentloaded", timeout=60000)
            if page.url.startswith(APP) or went_on(page, 12):
                print("THE SECOND PROFILE OPENED THE APPLICATION: %s" % page.url)
                return 1
            print("after the first code was admitted: still at the code page, shown %s; the application sent it to %s"
                  % ("a code of its own" if again and again != code1 else repr(again), page.url.split("?")[0]))
            return 0 if again != code1 else 1
        finally:
            ctx.close()


if __name__ == "__main__":
    sys.exit(main())
PY
cat >"$T/d4.py" <<'PY'
"""d4.py: slice D's D.4 on the device, in the first profile: b.py's browser, over its debugging port.
Every request is the application page's own fetch (fill.FETCH), so it goes through the browser's
trust, its gateway cookie and the gateway. The account's password is made here and never printed.

  d4.py URL    URL is the application's address, https://tasks.home.internal
"""

import base64
import hashlib
import json
import os
import random
import secrets
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import b  # noqa: E402  b.py beside it: the same browser and profile
import fill  # noqa: E402

from playwright.sync_api import sync_playwright  # noqa: E402

FIVE = 5 * 1024 * 1024


def main():
    app = sys.argv[1].rstrip("/")
    with sync_playwright() as p:
        b.ensure(p)
        browser = p.chromium.connect_over_cdp(b.CDP)
        ctx = browser.contexts[0] if browser.contexts else browser.new_context()
        page = ctx.new_page()

        def call(method, path, body=None, file=None, token=None, ok=(200, 201)):
            r = page.evaluate(fill.FETCH, {"url": app + "/api/v1" + path, "method": method, "token": token,
                                           "body": json.dumps(body) if body is not None else None, "file": file})
            if r["status"] not in ok:
                raise SystemExit("%s %s answered HTTP %d through the gateway" % (method, path, r["status"]))
            return r["json"] if "json" in r else base64.b64decode(r.get("b64", ""))

        try:
            page.goto(app + "/", wait_until="domcontentloaded", timeout=60000)
            if not page.url.startswith(app):
                raise SystemExit("the gateway sent the browser to %s: it is not signed in" % page.url)
            # Its own sign-in: an account on its register endpoint, then its own login page.
            user = "device" + secrets.token_hex(4)
            pw = secrets.token_urlsafe(18)
            call("POST", "/register", {"username": user, "email": user + "@example.invalid", "password": pw})
            page.goto(app + "/login", wait_until="domcontentloaded", timeout=60000)
            page.locator("#username").fill(user, timeout=30000)
            page.locator("#password").fill(pw, timeout=30000)
            page.locator("button", has_text="Login").first.click(timeout=30000)
            page.wait_for_function("() => !!window.localStorage.getItem('token')", timeout=30000)
            token = page.evaluate("() => window.localStorage.getItem('token')")
            me = call("GET", "/user", token=token)
            if me.get("username") != user:
                raise SystemExit("the login page signed in someone else")
            print("its own sign-in: an account made on its register endpoint, signed in on its login page")
            # A page that updates: a project's page shows a task made after the page was open.
            pid = call("PUT", "/projects", {"title": "D.4 from the device"}, token=token)["id"]
            t1 = call("PUT", "/projects/%d/tasks" % pid, {"title": "D.4 first task"}, token=token)["id"]
            page.goto(app + "/projects/%d" % pid, wait_until="domcontentloaded", timeout=60000)
            page.get_by_text("D.4 first task").first.wait_for(timeout=30000)
            call("PUT", "/projects/%d/tasks" % pid, {"title": "D.4 second task, made after the page was open"}, token=token)
            page.reload(wait_until="domcontentloaded", timeout=60000)
            page.get_by_text("D.4 second task, made after the page was open").first.wait_for(timeout=30000)
            print("a page that updates: project %d's page shows a task made after it was opened" % pid)
            # An upload of 5 MiB and its download.
            body = random.Random(20261213).randbytes(FIVE)
            call("PUT", "/tasks/%d/attachments" % t1, file={"name": "five-mib.bin", "b64": base64.b64encode(body).decode()}, token=token)
            atts = call("GET", "/tasks/%d" % t1, token=token).get("attachments") or []
            aid = [a["id"] for a in atts if (a.get("file") or {}).get("name") == "five-mib.bin"]
            if not aid:
                raise SystemExit("the upload is not among the task's attachments")
            got = call("GET", "/tasks/%d/attachments/%d" % (t1, aid[0]), token=token)
            want, have = hashlib.sha256(body).hexdigest(), hashlib.sha256(got).hexdigest()
            if have != want:
                raise SystemExit("the download is not the upload: %d bytes, sha256 %s, want %s" % (len(got), have, want))
            print("an upload of %d bytes and its download: the same bytes, sha256 %s" % (len(body), want[:16]))
            return 0
        finally:
            page.close()


if __name__ == "__main__":
    sys.exit(main())
PY
for f in d3.py d4.py; do
	python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$T/$f" 2>"$T/parse.err" || die "D: the device's $f does not parse: $(tail -1 "$T/parse.err")"
done

# ================================ on this computer ================================
BIN=${NEXTGEN:-}
if [ -z "$BIN" ]; then
	BIN=$T/nextgen
	nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen 2>"$T/build.err" || die "D go build: $(tail -3 "$T/build.err")"
fi
DOMAIN=home.internal HOST=tasks.home.internal SIH=sign-in.home.internal NODE=dnode
TOK=$T/tok S=$T/srv A=$T/agent SENT=$T/sent.json
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$T/node.tok"
[ -n "$TOKEN_owner" ] && [ -s "$T/node.tok" ] || die "D: token add printed no token"
serve() { # serve DIR KEY: a server on DIR, its root key in KEY; its pid in SPID once it serves
	local i=0
	mkdir -p "$1"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$1" --tokens "$TOK" --secret-key "$2" --listen 127.0.0.1:0 >>"$1.out" 2>>"$1.err" &
	SPID=$!
	PIDS="$PIDS $SPID"
	until [ -s "$1/nextgen.addr" ]; do
		kill -0 "$SPID" 2>/dev/null || die "D: the server exited while starting: $(tail -3 "$1.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && die "D: the server is not ready within 30 s: $(tail -3 "$1.err")"
		sleep 0.1
	done
}
nx() { # nx TOKEN WANT ARGS...: a client command against the server; its output in OUT
	local tok=$1 want=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$S" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || die "D: nextgen $* exited $CODE, want $want: $OUT"
}
serve "$S" "$T/srv.key"
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$T/node.tok")" "$BIN" fake run --server "http://$(cat "$S/nextgen.addr")" --node "$NODE" --dir "$A" \
	--test-gateways-out "$SENT" >"$A.out" 2>&1 &
PIDS="$PIDS $!"
inlog 15 "$A.out" "welcome" || die "D: the fake node was not welcomed: $(tail -3 "$A.out")"
cat >"$T/first.json" <<EOF
{"changes":[
 {"op":"put","kind":"gateway","name":"home","fields":{"node":"$NODE","address":"127.0.0.1","sign_in_host":"$SIH"}},
 {"op":"put","kind":"tenant","name":"home","fields":{"description":"made by scripts/one-application.d/device.sh","gateway":"home"}},
 {"op":"put","kind":"domain","name":"home","fields":{"domain":"$DOMAIN","certificates":"cluster"}}]}
EOF
cat >"$T/route.json" <<EOF
{"changes":[
 {"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","command":["sh","-c","exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}]}},
 {"op":"put","kind":"route","name":"tasks","fields":{"host":"$HOST","to":"page","port":8080,"certificate":"cluster","who":"members"}}]}
EOF
nx "$TOKEN_owner" 0 apply -f "$T/first.json" --tenant root
end=$((SECONDS + 15))
until nx "$TOKEN_owner" any get certificate home --tenant root --field serial && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && die "D: no certificate for domain home 15 s after its commit: $OUT"
	sleep 0.2
done
(cd "$T" && NEXTGEN_TOKEN=$TOKEN_owner "$BIN" authority root --dir "$S" >root.pem 2>root.err) || die "D: authority root: $(cat "$T/root.err")"
AFP=$(fpof "$T/root.err")
[ -n "$AFP" ] && [ "$AFP" = "$(sha "$T/root.pem")" ] || die "D: authority root's line names \"$AFP\", and the root it printed is $(sha "$T/root.pem"): $(cat "$T/root.err")"

# ---- D.1p ---------------------------------------------------------------------------------------
say ""
say "== D.1p the plan of a route names where the gateway serves the root, and its fingerprint (this computer)"
lines() { # lines PLAN: the plan's root address, fingerprint and hosts line into RURL, RFP and HOSTS
	RURL=$(say "$1" | sed -n 's|^ *the device fetches the root from the gateway, over plain HTTP on port 80: \(http://[^ ]*\)$|\1|p' | head -1)
	RFP=$(say "$1" | sed -n 's/^ *its fingerprint, which `nextgen authority root` prints on the node: \(sha256:[0-9a-f]\{64\}\)$/\1/p' | head -1)
	HOSTS=$(say "$1" | sed -n '/hosts file holds this line:/{n;s/^ *//;p;}' | head -1)
}
nx "$TOKEN_owner" 0 plan -f "$T/route.json" --tenant home
OWNERPLAN=$OUT
lines "$OWNERPLAN"
OURL=$RURL OFP=$RFP OHOSTS=$HOSTS
TOKEN_home=$("$BIN" token add --file "$TOK" --person tenantadmin --role admin --tenant home | tail -1)
[ -n "$TOKEN_home" ] || die "D: token add for tenant home printed no token"
end=$((SECONDS + 20))
until nx "$TOKEN_home" any list workload --tenant home && [ "$CODE" = 0 ]; do
	[ "$SECONDS" -ge "$end" ] && die "D: the token on tenant home reads nothing after 20 s: $OUT"
	sleep 0.2
done
nx "$TOKEN_home" any get domain home --tenant root
DOMREAD="exit $CODE: $(say "$OUT" | head -1)"
[ "$CODE" = 0 ] && DOMREAD="exit 0 (it may read the domain)"
nx "$TOKEN_home" 0 plan -f "$T/route.json" --tenant home
lines "$OUT"
r=""
[ "$OURL" = "http://127.0.0.1/.nextgen/root.pem" ] || r="the owner's plan names the root's address as \"$OURL\""
[ -z "$r" ] && [ "$OFP" != "$AFP" ] && r="the owner's plan names the fingerprint \"$OFP\"; authority root prints $AFP"
[ -z "$r" ] && [ "$OHOSTS" != "127.0.0.1 $HOST $SIH" ] && r="the owner's plan's hosts line is \"$OHOSTS\""
[ -z "$r" ] && { [ "$RURL" != "$OURL" ] || [ "$RFP" != "$OFP" ] || [ "$HOSTS" != "$OHOSTS" ]; } && r="the tenant's token is shown other lines: \"$RURL\" \"$RFP\" \"$HOSTS\""
if [ -z "$r" ]; then
	say "$OWNERPLAN" | sed -n '/hosts file holds this line:/,/trust the file only if/p' | sed 's/^ */   /'
	say "   authority root: $(cat "$T/root.err")"
	say "   a token on tenant home alone reads the domain in the root tenant: $DOMREAD; its plan of the route shows the same three lines"
	pass "D.1p the plan of a route names where the gateway serves the root and the fingerprint authority root prints, and a token on the route's tenant alone is shown the same"
else
	fail "D.1p $r: $OWNERPLAN"
fi

# The route applied; the gateway handed what the fake node was sent, every route as served.
nx "$TOKEN_owner" 0 apply -f "$T/route.json" --tenant home
end=$((SECONDS + 15))
until python3 -I - "$SENT" "$HOST" "$DOMAIN" <<'PY'; do
import json, sys
try:
    s = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
r = any(x.get("host") == sys.argv[2] for g in s.get("gateways") or [] for k in ("routes", "signed_in_routes", "member_routes", "group_routes") for x in g.get(k) or [])
c = any(x.get("domain") == sys.argv[3] and x.get("key_pem") for x in s.get("certificates") or [])
sys.exit(0 if r and c else 1)
PY
	[ "$SECONDS" -ge "$end" ] && die "D: the fake node was not sent route $HOST and the certificate of $DOMAIN in 15 s: $(tail -3 "$A.out")"
	sleep 0.2
done
# ONEAPP_BREAK=root: another cluster, a server on another root key, signs the route's name, and
# the gateway is handed that certificate in place of this cluster's.
OTHER=""
if [ "${ONEAPP_BREAK:-}" = root ]; then
	serve "$T/other" "$T/other.key" # only to make its sealed root key; stopped at once
	kill -TERM "$SPID" 2>/dev/null
	wait "$SPID" 2>/dev/null
	mkdir -p "$T/other-cert"
	NEXTGEN_TEST_HOOKS=1 "$BIN" authority test-sign --dir "$T/other" --secret-key "$T/other.key" --domain "$DOMAIN" --name "$HOST" --out "$T/other-cert" >"$T/other-sign.out" 2>&1 ||
		die "D: the break's other cluster could not sign: $(cat "$T/other-sign.out")"
	OTHER=$T/other-cert
	say ""
	say "ONEAPP_BREAK=root: the gateway is handed another cluster's certificate for $HOST (root $(sha "$OTHER/root.pem")) in place of this cluster's"
fi
python3 -I - "$SENT" "$OTHER" "$HOST" >"$T/snap.json" <<'PY' || die "D: the gateway's snapshot"
import json, sys
sent, other, host = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
gws, certs = [], []
for g in sent.get("gateways") or []:
    routes = [{"name": r["name"], "host": r["host"], "who": "public", "id": "",
               "backends": [{"addr": "127.0.0.1:9", "ready": True}]}
              for k in ("routes", "signed_in_routes", "member_routes", "group_routes") for r in g.get(k) or []]
    gws.append({"name": g["name"], "address": "127.0.0.1", "routes": routes})
if other:
    certs.append({"names": [host], "cert_pem": open(other + "/chain.pem").read(), "key_pem": open(other + "/key.pem").read()})
else:
    for c in sent.get("certificates") or []:
        certs.append({"names": c["names"], "cert_pem": c["chain_pem"], "key_pem": c["key_pem"]})
print(json.dumps({"gateways": gws, "certs": certs}))
PY
chmod 600 "$T/snap.json"
P80=$(port) P443=$(port)
NEXTGEN_TEST_HOOKS=1 "$BIN" gateway --test-snapshot "$T/snap.json" --test-https "$P443" --test-http "$P80" >"$T/gw.log" 2>&1 &
PIDS="$PIDS $!"
inlog 10 "$T/gw.log" "loaded:" || die "D: the gateway did not load its snapshot: $(tail -3 "$T/gw.log")"

# ---- D.1 on this computer -------------------------------------------------------------------------
say ""
say "== D.1 the device fetches the root from the gateway on port 80 (this computer: curl, the gateway in its test mode)"
# get CODE-VAR ARGS...: curl at the gateway's port 80, the URL's port 80 mapped to it; the body in
# $T/body, the headers in $T/hdr.
get() {
	local v=$1
	shift
	eval "$v=\$(curl --path-as-is -s -m 10 -o \"\$T/body\" -D \"\$T/hdr\" -w '%{http_code}' --connect-to 127.0.0.1:80:127.0.0.1:$P80 --connect-to $HOST:80:127.0.0.1:$P80 \"\$@\")"
}
hdr() { tr -d '\r' <"$T/hdr" | awk -v k="$1" '{ i = index($0, ":"); if (i && tolower(substr($0, 1, i - 1)) == k) { print substr($0, i + 2); exit } }'; }
d1() {
	local c got p bad="" n=0
	[ -n "$OURL" ] || { echo "the plan named no address for the root"; return 1; }
	get c "$OURL"
	[ "$c" = 200 ] || { echo "GET $OURL: HTTP $c: $(head -c 200 "$T/body")"; return 1; }
	got=$(sha "$T/body" 2>/dev/null)
	[ "$got" = "$AFP" ] || { echo "the root the gateway serves is ${got:-not a certificate}; authority root prints $AFP"; return 1; }
	cmp -s "$T/body" "$T/root.pem" || { echo "the body is not byte for byte what authority root prints"; return 1; }
	[ "$(hdr content-type)" = application/x-x509-ca-cert ] || { echo "its type is \"$(hdr content-type)\""; return 1; }
	for h in nothing.example "$HOST" "$SIH"; do
		get c -H "Host: $h" "$OURL"
		[ "$c" = 200 ] && cmp -s "$T/body" "$T/root.pem" || { echo "GET $OURL with Host $h: HTTP $c"; return 1; }
	done
	c=$(curl -s -m 10 -I -o /dev/null -w '%{http_code} %{size_download}' --connect-to "127.0.0.1:80:127.0.0.1:$P80" "$OURL")
	[ "$c" = "200 0" ] || { echo "HEAD $OURL: HTTP and bytes $c"; return 1; }
	for m in POST PUT DELETE OPTIONS; do
		get c -X "$m" "$OURL"
		[ "$c" = 405 ] && [ "$(hdr allow)" = "GET, HEAD" ] || { echo "$m $OURL: HTTP $c, Allow \"$(hdr allow)\""; return 1; }
	done
	for p in / /index.html /root.pem '/.nextgen/root.pem?x=1' /.nextgen/root.pem/ /.nextgen/ /.nextgen \
		/.nextgen/root.der /.nextgen/ROOT.pem //.nextgen/root.pem /.nextgen//root.pem /.nextgen/./root.pem /x/../.nextgen/root.pem \
		/.nextgen/%72oot.pem /.nextgen/sign-in/code /.well-known/acme-challenge/x; do
		get c "http://127.0.0.1$p"
		n=$((n + 1))
		[ "$c" = 404 ] && [ "$(cat "$T/body")" = "not found" ] || bad="$bad $p:$c"
	done
	get c --request-target "http://127.0.0.1$(printf '%s' "$OURL" | sed 's|^http://[^/]*||')" "http://127.0.0.1/"
	n=$((n + 1))
	[ "$c" = 404 ] || bad="$bad absolute-form:$c"
	[ -z "$bad" ] || { echo "not 404 \"not found\":$bad"; return 1; }
	get c "http://$HOST/anything?q=1"
	[ "$c" = 308 ] && [ "$(hdr location)" = "https://$HOST/anything?q=1" ] || { echo "a routed host's other path: HTTP $c to \"$(hdr location)\""; return 1; }
	get c "http://$HOST/.nextgen/root.pem"
	[ "$c" = 200 ] || { echo "the root at a routed host: HTTP $c"; return 1; }
	# A request line whose target does not begin with "/": the redirect would append it to the
	# routed host and name another one. It must be 400 with no Location.
	get c --request-target 'x:.evil.example/' "http://$HOST/"
	[ "$c" = 400 ] && [ -z "$(hdr location)" ] || { echo "a target not beginning with / at a routed host: HTTP $c to \"$(hdr location)\""; return 1; }
	echo "ok GET of the plan's $OURL is $AFP, byte for byte what authority root prints, type application/x-x509-ca-cert, at hosts 127.0.0.1, nothing.example, $HOST and $SIH; HEAD 200; POST, PUT, DELETE and OPTIONS 405 with Allow: GET, HEAD; $n other requests at a host with no route 404 \"not found\" (other paths, a query, a trailing slash, near spellings, an encoded letter, dot segments, the sign-in path, an absolute address); a routed host's other path 308 to HTTPS; a target not beginning with / 400 with no Location"
}
r=$(d1)
if [ "${r#ok }" != "$r" ]; then
	say "   ${r#ok }"
	say "   the gateway's log: $(grep -o 'root: [^;]*' "$T/gw.log" | tail -1)"
	pass "D.1 the device fetches the root from the gateway on port 80, and its fingerprint is the one authority root prints; any other path on port 80 with no route gets 404"
else
	fail "D.1 $r"
fi

# ================================ on N and D ================================
# shellcheck disable=SC2086 # command prefixes
onN() { $ONEAPP_N_SSH "$@"; }
# shellcheck disable=SC2086
onD() { $ONEAPP_D_SSH "$@"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
rootN() { onN "sudo bash -c \"\$(printf %s $(b64 "$1") | base64 -d)\""; }
qw() { local s="" a; for a in "$@"; do s="$s $(printf '%q' "$a")"; done; printf '%s' "$s"; }
askN() { rootN "NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) exec nextgen$(qw "$@") --dir /var/lib/nextgen/server"; }
APP=https://$HOST
say ""
say "== D.1 on N and D, D.2 to D.5: the browser on the device (N and D)"
if [ -z "$ONEAPP_N_SSH" ] || [ -z "$ONEAPP_D_SSH" ]; then
	skip "D.1 on N and D, D.2, D.3, D.4, D.5: ONEAPP_N_SSH and ONEAPP_D_SSH are not both set (N after W0.0, and a device D)"
	summary
	[ $nfail = 0 ]
	exit
fi
mkdir -p "$T/b" && cp "$OA/b" "$T/b/b" && printf 'ONEAPP_D_SSH=%q\n' "$ONEAPP_D_SSH" >"$T/b/m.env"
bh() { bash "$T/b/b" --harness "$@"; }
m_d1() {
	local gw u fpN fpD c p bad=""
	[ "$(askN view workload tasks --tenant root/home --field ready 2>/dev/null)" = ready ] || { echo "the application from W0.0 is not ready on N"; return 1; }
	gw=$(askN get gateway home --tenant root --field address)
	[ -n "$gw" ] || { echo "no gateway address on N"; return 1; }
	u="http://$gw/.nextgen/root.pem"
	case $gw in *:*) u="http://[$gw]/.nextgen/root.pem" ;; esac
	fpN=$(askN authority root 2>&1 >/dev/null | sed -n 's/.*, \(sha256:[0-9a-f]\{64\}\), valid until .*/\1/p' | head -1)
	[ -n "$fpN" ] || { echo "authority root on N named no fingerprint"; return 1; }
	local fu=$u
	if [ "${ONEAPP_BREAK:-}" = root ]; then
		# The break on the machines: the file swapped on the way. The real gateway serves only the
		# chains the control plane sends it, so it cannot be handed another cluster's root without a
		# change to the product; instead a stand-in on N, on port 8080, serves at the same path a
		# root of the same shape (self-signed, an authority, a critical constraint to
		# home.internal) that this cluster never made, and D fetches it from there. D.1 must fail on
		# the fingerprint.
		rootN "set -e; t=/run/oneapp-d-break; [ -f \$t/pid ] && kill \$(cat \$t/pid) 2>/dev/null || true; rm -rf \$t; install -d -m 755 \$t \$t/w \$t/w/.nextgen
			printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nnameConstraints=critical,permitted;DNS:home.internal\n' >\$t/ext
			openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -subj '/CN=another cluster' -keyout \$t/key -out \$t/w/.nextgen/root.pem -extensions v3 -config <(printf '[req]\ndistinguished_name=d\n[d]\n[v3]\n'; cat \$t/ext) 2>/dev/null
			(cd \$t/w && exec python3 -m http.server 8080 --bind 0.0.0.0 </dev/null >/dev/null 2>&1) & echo \$! >\$t/pid; sleep 1" >/dev/null 2>&1 || { echo "the break's stand-in on N"; return 1; }
		fu="http://$gw:8080/.nextgen/root.pem"
		case $gw in *:*) fu="http://[$gw]:8080/.nextgen/root.pem" ;; esac
		echo "BREAK: D fetches the root from a stand-in on N that serves another root at the same path ($fu)" >&2
	fi
	c=$(onD "rm -f ~/root.pem; curl -s -m 10 -o ~/root.pem -w '%{http_code}' '$fu'")
	[ "${ONEAPP_BREAK:-}" = root ] && rootN 't=/run/oneapp-d-break; [ -f $t/pid ] && kill $(cat $t/pid) 2>/dev/null; rm -rf $t' >/dev/null 2>&1
	[ "$c" = 200 ] || { echo "D's GET $u: HTTP $c"; return 1; }
	fpD=sha256:$(onD 'openssl x509 -in ~/root.pem -outform DER | sha256sum | cut -d" " -f1')
	[ "$fpD" = "$fpN" ] || { echo "the root D fetched is $fpD; authority root on N prints $fpN"; return 1; }
	for p in / /index.html '/.nextgen/root.pem?x=1' /.nextgen/root.pem/ /.nextgen/ /.nextgen/sign-in/code; do
		c=$(onD "curl --path-as-is -s -m 10 -o /dev/null -w '%{http_code}' '${u%/.nextgen/root.pem}$p'")
		[ "$c" = 404 ] || bad="$bad $p:$c"
	done
	[ -z "$bad" ] || { echo "not 404 at N's address:$bad"; return 1; }
	echo "$gw" >"$T/gw"
	echo "ok D fetched $u: $fpD, the fingerprint authority root prints on N; 6 other paths at N's address 404"
}
r=$(m_d1)
D1M=0
if [ "${r#ok }" != "$r" ]; then
	say "   on N and D: ${r#ok }"
	pass "D.1 the device fetches the root from the gateway on port 80, and its fingerprint is the one authority root prints; any other path on port 80 with no route gets 404"
	D1M=1
else
	fail "D.1 on N and D: $r"
fi
# D.2, with D.3's two halves inside it: the second profile is shown its own code before the admit,
# and is still not signed in after it.
m_d2() {
	local gw op code at wt
	gw=$(cat "$T/gw")
	onD '[ -x /opt/oneapp-b/venv/bin/python3 ]' || ONEAPP_SRC=$OA bash "$T/b/b" --install >"$T/b/install.out" 2>&1 || { echo "the browser's install on D: $(tail -2 "$T/b/install.out")"; return 1; }
	onD 'cat > /opt/oneapp-b/d3.py' <"$T/d3.py" && onD 'cat > /opt/oneapp-b/d4.py' <"$T/d4.py" || return 1
	# W0.1's root and hosts line off D, and both profiles new.
	bh stop >/dev/null 2>&1
	# shellcheck disable=SC2016 # expanded on D
	onD 'certutil -d sql:$HOME/.pki/nssdb -D -n home.internal >/dev/null 2>&1; sudo sed -i "/ tasks\.home\.internal/d" /etc/hosts; rm -rf ~/.oneapp-b/profile ~/.oneapp-b/profile2' || return 1
	# The hosts line as the route's plan gives it, and the root fetched in D.1 trusted.
	onD "echo '$gw $HOST $SIH' | sudo tee -a /etc/hosts >/dev/null" || return 1
	# shellcheck disable=SC2016
	onD 'sudo DEBIAN_FRONTEND=noninteractive apt-get install -yq libnss3-tools >/dev/null 2>&1 && mkdir -p ~/.pki/nssdb && { [ -f ~/.pki/nssdb/cert9.db ] || certutil -d sql:$HOME/.pki/nssdb -N --empty-password; } && certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n home.internal -i ~/root.pem' || { echo "trusting the fetched root on D"; return 1; }
	bh trace "$APP/" >"$T/b/trace.txt" 2>&1
	grep -q 'ERR_CERT' "$T/b/trace.txt" && { echo "a certificate warning: $(grep ERR_CERT "$T/b/trace.txt" | head -1)"; return 1; }
	op=$(cd "$T/b" && ./b open "$APP/" 2>&1)
	code=$(printf '%s\n' "$op" | sed -n 's/.*sign-in admit \([A-Z0-9]\{8\}\).*/\1/p' | head -1)
	at=$(printf '%s\n' "$op" | sed -n 's/^address: //p' | head -1)
	[ -n "$code" ] && [ -n "$at" ] || { echo "no code shown: $(printf '%s' "$op" | head -4 | tr '\n' ' ')"; return 1; }
	onD "/opt/oneapp-b/venv/bin/python3 -I /opt/oneapp-b/d3.py before $(printf '%q' "$at") $code" >"$T/d3a.txt" 2>&1
	echo $? >"$T/d3a.rc"
	askN sign-in admit "$code" --yes >/dev/null 2>&1 || { echo "the admit"; return 1; }
	wt=$(bh wait-at "$APP/" 30 2>&1)
	printf '%s' "$wt" | grep -q '^the page went on by itself' || { echo "the page did not go on by itself: $(printf '%s' "$wt" | head -2 | tr '\n' ' ')"; return 1; }
	onD "/opt/oneapp-b/venv/bin/python3 -I /opt/oneapp-b/d3.py after $(printf '%q' "$at") $code" >"$T/d3b.txt" 2>&1
	echo $? >"$T/d3b.rc"
	echo "ok the fetched root trusted and the hosts line added; no certificate warning; a code shown and admitted on N; $(printf '%s' "$wt" | head -1)"
}
D2=0
if [ $D1M = 1 ]; then
	r=$(m_d2)
	if [ "${r#ok }" != "$r" ]; then
		say "   ${r#ok }"
		pass "D.2 with the root trusted and the hosts line added, the browser loads the application with no warning, is shown a code, and after admit reaches the application with no further command"
		D2=1
	else
		fail "D.2 $r"
	fi
else
	skip "D.2: D.1 on N and D did not pass, so D has no fetched root to trust"
fi
if [ -f "$T/d3a.rc" ] && [ -f "$T/d3b.rc" ]; then
	sed 's/^/   /' "$T/d3a.txt" "$T/d3b.txt"
	if [ "$(cat "$T/d3a.rc")" = 0 ] && [ "$(cat "$T/d3b.rc")" = 0 ]; then
		pass "D.3 a second browser profile that types the first one's code is not signed in"
	else
		fail "D.3 the second profile, before the admit (exit $(cat "$T/d3a.rc")) and after (exit $(cat "$T/d3b.rc")): above"
	fi
else
	skip "D.3: D.2 did not reach the admit"
fi
if [ $D2 = 1 ]; then
	r=$(onD "/opt/oneapp-b/venv/bin/python3 -I /opt/oneapp-b/d4.py $APP" 2>&1)
	if [ $? = 0 ]; then
		printf '%s\n' "$r" | sed 's/^/   /'
		pass "D.4 the application works through the gateway in the browser: its own sign-in, a page that updates, an upload of 5 MiB and its download"
		# D.5: N rebooted, then the same profile.
		m_d5() {
			local s
			onN 'sudo systemctl reboot' >/dev/null 2>&1
			sleep 15
			for _ in $(seq 60); do onN true >/dev/null 2>&1 && break; sleep 5; done
			for _ in $(seq 120); do [ "$(askN view workload tasks --tenant root/home --field ready 2>/dev/null)" = ready ] && break; sleep 5; done
			[ "$(askN view workload tasks --tenant root/home --field ready 2>/dev/null)" = ready ] || { echo "the application is not ready 10 minutes after the reboot"; return 1; }
			s=$(bh signed-in "$APP/" 2>&1) || { echo "after the reboot: $(printf '%s' "$s" | tr '\n' ' ')"; return 1; }
			echo "ok after the reboot: $(printf '%s' "$s" | tr '\n' ' ')"
		}
		r=$(m_d5)
		if [ "${r#ok }" != "$r" ]; then
			say "   ${r#ok }"
			pass "D.5 after a reboot of the node the same profile opens the application with no command"
		else
			fail "D.5 $r"
		fi
	else
		fail "D.4 $(printf '%s' "$r" | tail -2 | tr '\n' ' ')"
		skip "D.5: D.4 did not pass"
	fi
else
	skip "D.4, D.5: D.2 did not pass"
fi
bh stop >/dev/null 2>&1
summary
[ $nfail = 0 ]

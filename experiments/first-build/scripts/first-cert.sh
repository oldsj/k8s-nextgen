#!/usr/bin/env bash
# first-cert.sh: slice 5 of plans/first-fifteen-minutes.md, "A certificate from the cluster
# authority", on this machine with a fake node. A domain whose certificates are "cluster" is the
# cluster's own domain: the control plane issues its shared certificate from the route
# authority, whose key is derived from the secrets root key and whose root vouches only for
# names under the domain.
#
#   scripts/first-cert.sh
#   NEXTGEN=/path/to/nextgen scripts/first-cert.sh      # a prebuilt binary; nothing is built or vetted
#
# A server, a fake node (`nextgen fake run`, which writes what it is sent to a file under a test
# hook), the built-in gateway in its test mode (`nextgen gateway --test-snapshot`, serving that
# file's gateways and certificates on loopback) and a stand-in for the page's instance (Python's
# http.server on loopback) run here. Every port is loopback and chosen free at the start. The
# gateway listens on a high port in place of 443, since a user who is not root cannot listen on
# 443 at a loopback address here: so the plan's curl line is run as printed with one option
# appended, --connect-to HOST:443:127.0.0.1:PORT, which says where port 443 is. On a machine
# whose gateway has 443 the line runs alone; that is 5.8's run, on the clean machine.
#
# 5.1 The first-run changeset as slice 4's install will hold it with this slice (a gateway, a
#     tenant's default and the domain home.internal with certificates cluster), applied; the
#     certificate decision must exist within 10 s, issued by the route authority. No outside
#     call: the server logs no DNS self-check and no ACME order, the decision names no ACME
#     directory or account, and no ACME account key was made.
# 5.2 A public route page.home.internal with certificate cluster; the curl line its plan
#     printed, after `nextgen authority root > root.pem`, returns the page. Its plan's curl line
#     and hosts line name only the route's host, and it prints no record line.
# 5.3 The same line without --cacert fails on the certificate (curl's exit 60).
# 5.4 `nextgen authority test-sign` (a test hook) signs a certificate for bank.example.com with
#     the same route authority; the gateway serves it; two clients that trust the root refuse
#     it: curl, and Python's ssl module. The same gateway serves page.home.internal to both.
# 5.5 plan refuses certificate cluster on a route outside the domain (R0215), and shared, or no
#     certificate line, on a route inside it (R0216), each with the fix; the store does not move.
# R0704, the code the slice asks for (decision 18), not a PASS line: a gateway declared at an
#     address the node does not hold gets an open R0704 naming the node and both addresses; set
#     to an address the node serves, the diagnosis ends.
# 5.6 After a server restart, and after a restore of a backup with the same root key, the
#     server logs the root it derived, equal to the one printed before, and `authority root`
#     prints a root under which the certificate served before still validates.
# 5.7 The domain's plan and the route's plan each state the limits.
# 5.8 The measurement's row: a gap here. It needs the clean machine and slice 4's install.
# 5.9 (plan1) Gateway home is given the sign-in host sign-in.home.internal. The plan of a members
#     route club.home.internal prints a curl line that resolves both names, a hosts line that
#     holds both, and a line saying a page load is sent to the sign-in host, which shows a code
#     that `nextgen sign-in admit CODE` admits; the plan of a public route open.home.internal
#     through the same gateway prints its lines as in 5.2, with neither. Neither prints a record
#     line. Plan only: nothing is applied. first-join.sh runs such lines on a real node.
#
# It needs bash 3.2, python3, curl, and go unless NEXTGEN is given. It prints each step's result
# and on any failure the step, and exits 1. It removes its work folder after a pass.
#
# What it relies on from nextgen:
#   - the route plan's lines "certificate: cluster, ...", "  its limits: trusted only where the
#     cluster's root is installed, ...", "  no DNS holds HOST: ...", a line that is the curl
#     command alone, and the line after "... its hosts file holds this line:";
#   - the domain plan's "certificates: cluster: ..." and "  its limits: ..." lines;
#   - the server's line "controller:certificates: domain NAME: the route authority's root for
#     DOMAIN is sha256:HEX, derived from the secrets root key", once a start;
#   - error[R0215] and error[R0216] with their help lines;
#   - the fake node's --test-gateways-out FILE (NEXTGEN_TEST_HOOKS=1) and the gateway's
#     "loaded:" line.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/first-cert.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
TOK=$WORK/tokens
D=$WORK/main A=$WORK/agent
NODE=fake-a
DOMAIN=home.internal HOST=page.home.internal OUTSIDE=bank.example.com
PAGE_TEXT="hello from scripts/first-cert.sh"
STEP="" PID="" NPID="" WPID="" G1="" G2="" PASSED=0 OUT="" CODE=0 TOKEN_owner=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $G2 $G1 $WPID $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.3
	for p in $G2 $G1 $WPID $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

port() { python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
start() { # start DIR: a server on DIR with DIR.secrets.key, waiting until it serves
	local dir=$1 i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$KEY" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	until [ -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s: $(tail -3 "$dir.err")"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
nx() { # nx WANT ARGS...: a client command against $D with the owner's token; output in $OUT
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
inlog() { # inlog SECS FILE TEXT: wait until FILE holds TEXT
	local end=$((SECONDS + $1))
	until grep -qF -- "$3" "$2" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "\"$3\" is not in $(basename "$2") after $1 s: $(tail -3 "$2")"
		sleep 0.2
	done
}
sha() { python3 -I -c 'import hashlib, ssl, sys; print("sha256:" + hashlib.sha256(ssl.PEM_cert_to_DER_cert(open(sys.argv[1]).read())).hexdigest())' "$1"; }
gateway() { # gateway SNAPSHOT HTTPS HTTP LOG: the built-in gateway in its test mode; its pid in GPID
	NEXTGEN_TEST_HOOKS=1 "$BIN" gateway --test-snapshot "$1" --test-https "$2" --test-http "$3" >"$4" 2>&1 &
	GPID=$!
	inlog 10 "$4" "loaded:"
}
# pyclient CAFILE HOST PORT: Python's ssl module, trusting CAFILE alone, asks for / with SNI
# HOST at 127.0.0.1:PORT. It prints the body, or "refused: " and the reason, and exits 0 or 1.
pyclient() {
	python3 -I - "$@" <<'PY'
import socket, ssl, sys
ca, host, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
ctx = ssl.create_default_context(cafile=ca)
try:
    with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
        with ctx.wrap_socket(s, server_hostname=host) as t:
            t.sendall(("GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n" % host).encode())
            data = b""
            while True:
                b = t.recv(65536)
                if not b:
                    break
                data += b
    print(data.split(b"\r\n\r\n", 1)[-1].decode(errors="replace").strip())
except ssl.SSLError as e:
    print("refused: %s" % e)
    sys.exit(1)
PY
}

cat >"$WORK/first.py" <<'PY'
import json, sys

cmd, args = sys.argv[1], sys.argv[2:]

def out(*changes):
    print(json.dumps({"changes": list(changes)}))

def put(kind, name, fields):
    return {"op": "put", "kind": kind, "name": name, "fields": fields}

if cmd == "first-run":  # first-run NODE ADDRESS: the first-run changeset as slice 4's install holds it, with the domain
    out(put("gateway", "home", {"node": args[0], "address": args[1]}),
        put("tenant", "home", {"description": "made by scripts/first-cert.sh", "gateway": "home"}),
        put("domain", "home", {"domain": "home.internal", "certificates": "cluster"}))
elif cmd == "page":  # page HOST [CERTIFICATE]: the page's workload and its public route; no CERTIFICATE leaves the line out
    f = {"host": args[0], "to": "page", "port": 8080, "who": "public"}
    if len(args) > 1:
        f["certificate"] = args[1]
    out(put("workload", "page", {"image": "docker.io/library/busybox:1.37",
                                 "command": ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
                                 "ports": [{"port": 8080}]}),
        put("route", "page" if args[0] == "page.home.internal" else "other", f))
elif cmd == "snapshot":  # snapshot SENT PAGEPORT [CHAIN KEY NAME]: the gateway's snapshot from what the fake node was sent
    sent = json.load(open(args[0]))
    gws, certs = [], []
    for g in sent.get("gateways") or []:
        routes = [{"name": r["name"], "host": r["host"], "who": "public", "id": "",
                   "backends": [{"addr": "127.0.0.1:" + args[1], "ready": True}]}
                  for r in g.get("routes") or [] if r.get("who") == "public"]
        gws.append({"name": g["name"], "address": "127.0.0.1", "routes": routes})
    for c in sent.get("certificates") or []:
        certs.append({"names": c["names"], "cert_pem": c["chain_pem"], "key_pem": c["key_pem"]})
    if len(args) > 2:  # one more certificate and a public route at its name, on the first gateway
        certs.append({"names": [args[4]], "cert_pem": open(args[2]).read(), "key_pem": open(args[3]).read()})
        gws[0]["routes"].append({"name": "home/outside", "host": args[4], "who": "public", "id": "",
                                 "backends": [{"addr": "127.0.0.1:" + args[1], "ready": True}]})
    print(json.dumps({"gateways": gws, "certs": certs}))
elif cmd == "sent":  # sent FILE HOST DOMAIN: "yes" when the fake node was sent a public route at HOST and DOMAIN's certificate with its key
    try:
        sent = json.load(open(args[0]))
    except Exception:
        print("no"); sys.exit(0)
    route = any(r.get("host") == args[1] for g in sent.get("gateways") or [] for r in g.get("routes") or [])
    cert = any(c.get("domain") == args[2] and c.get("key_pem") for c in sent.get("certificates") or [])
    print("yes" if route and cert else "no")
elif cmd == "leaf":  # leaf FILE DOMAIN: the leaf of DOMAIN's certificate the fake node was sent, PEM
    sent = json.load(open(args[0]))
    for c in sent.get("certificates") or []:
        if c.get("domain") == args[1]:
            pem = c["chain_pem"]
            print(pem[:pem.index("-----END CERTIFICATE-----") + len("-----END CERTIFICATE-----")])
else:
    sys.exit("first.py: unknown command " + cmd)
PY
py() { python3 -I "$WORK/first.py" "$@"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m); $(curl --version | head -1 | cut -d' ' -f1-2) and Python's ssl module as the clients"

step "setup"
KEY=$WORK/main.secrets.key
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
"$BIN" token add --file "$TOK" --node "$NODE" | tail -1 >"$WORK/token.node"
[ -n "$TOKEN_owner" ] && [ -s "$WORK/token.node" ] || fail "token add printed no token"
start "$D"
SENT=$WORK/sent.json
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TOKEN="$(cat "$WORK/token.node")" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
	--test-gateways-out "$SENT" >"$A.out" 2>&1 &
NPID=$!
inlog 15 "$A.out" "welcome"
PAGE=$(port) H1=$(port) P1=$(port) H2=$(port) P2=$(port)
mkdir -p "$WORK/www" "$WORK/outside"
say "$PAGE_TEXT" >"$WORK/www/index.html"
python3 -I -m http.server "$PAGE" --bind 127.0.0.1 --directory "$WORK/www" >"$WORK/www.out" 2>&1 &
WPID=$!
say "a server, the fake node $NODE, and the page's stand-in on 127.0.0.1:$PAGE"

step "5.1 the first-run changeset declares the domain"
py first-run "$NODE" 127.0.0.1 >"$WORK/first-run.json"
nx 0 plan -f "$WORK/first-run.json" --tenant root
DOMPLAN=$OUT
nx 0 apply -f "$WORK/first-run.json" --tenant root
T0=$(python3 -I -c 'import time; print(time.time())')
end=$((SECONDS + 10))
until nx any get certificate home --tenant root --field serial && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "no certificate decision for domain home 10 s after the commit: $OUT; $(grep certificates "$D.out" | tail -3)"
	sleep 0.1
done
SECS=$(python3 -I -c "import time; print('%.1f' % (time.time() - $T0))")
nx 0 get certificate home --tenant root
CERT=$OUT
field() { # field NAME WANT: the certificate decision's field, as get --field prints it
	nx 0 get certificate home --tenant root --field "$1"
	[ "$OUT" = "$2" ] || fail "the certificate decision's $1 is \"$OUT\", want \"$2\": $CERT"
}
field issuer "CN=nextgen route authority $DOMAIN"
field directory cluster
field account ""
field renew_by two-thirds
field names "[\"*.$DOMAIN\",\"$DOMAIN\"]"
grep -E "controller:certificates: domain home: .*(self-check|order|ACME)" "$D.out" | grep -v "with no outside call" && fail "the server logged a DNS self-check or an ACME order for domain home"
nx 0 secret list --tenant root
has "acme-account" && fail "an ACME account key was made: $OUT"
need "tls-home" "secret list"
say "the certificate decision for home exists $SECS s after apply returned:"
say "$CERT" | grep -E '^ *[0-9]+ (names|issuer|not_before|not_after|renew_at|directory|account) ' | sed 's/^ */    /'
say "no DNS self-check or ACME order in the server's log; no secret acme-account; the key is secret tls-home"
say "PASS 5.1 the first-run changeset declares the domain, and its certificate decision exists within seconds with no outside call"

step "5.2 a public route under the domain, and the curl line its plan prints"
py page "$HOST" cluster >"$WORK/page.json"
nx 0 plan -f "$WORK/page.json" --tenant home
ROUTEPLAN=$OUT
CURL=$(say "$ROUTEPLAN" | sed -n 's/^ *\(curl --cacert .*\)$/\1/p' | head -1)
HOSTS=$(say "$ROUTEPLAN" | sed -n '/hosts file holds this line:/{n;s/^ *//;p;}' | head -1)
[ "$CURL" = "curl --cacert root.pem --resolve $HOST:443:127.0.0.1 https://$HOST/" ] || fail "the plan's curl line is \"$CURL\": $ROUTEPLAN"
[ "$HOSTS" = "127.0.0.1 $HOST" ] || fail "the plan's hosts line is \"$HOSTS\": $ROUTEPLAN"
say "$ROUTEPLAN" | grep -q '^ *record: ' && fail "the plan of a route under the cluster's own domain prints a record line: $(say "$ROUTEPLAN" | grep '^ *record: ')"
say "$ROUTEPLAN" | grep -q 'a page load is sent' && fail "the plan of a public route says a page load is sent to a sign-in host: $ROUTEPLAN"
nx 0 apply -f "$WORK/page.json" --tenant home
end=$((SECONDS + 15))
until [ "$(py sent "$SENT" "$HOST" "$DOMAIN")" = yes ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the fake node was not sent route $HOST and the certificate of $DOMAIN in 15 s: $(tail -5 "$A.out")"
	sleep 0.2
done
py snapshot "$SENT" "$PAGE" >"$WORK/snap1.json" && chmod 600 "$WORK/snap1.json"
gateway "$WORK/snap1.json" "$H1" "$P1" "$WORK/g1.out"
G1=$GPID
py leaf "$SENT" "$DOMAIN" >"$WORK/served-leaf.pem"
(cd "$WORK" && NEXTGEN_TOKEN=$TOKEN_owner "$BIN" authority root --dir "$D" >root.pem 2>root.err) || fail "authority root: $(cat "$WORK/root.err")"
ROOTSHA=$(sha "$WORK/root.pem")
say "authority root: $(cat "$WORK/root.err")"
say "the plan's curl line: $CURL"
say "run as printed, with --connect-to $HOST:443:127.0.0.1:$H1 appended (the gateway's port in place of 443)"
read -r -a words <<<"$CURL"
OUT=$(cd "$WORK" && "${words[@]}" --silent --show-error --connect-to "$HOST:443:127.0.0.1:$H1" 2>&1)
CODE=$?
[ "$CODE" = 0 ] && [ "$OUT" = "$PAGE_TEXT" ] || fail "the curl line exited $CODE: $OUT"
say "  -> exit 0: $OUT"
say "PASS 5.2 a public route under it is served: the curl line the plan printed, copied as it is, returns the page with the certificate checked"

step "5.3 the same request without --cacert"
OUT=$(cd "$WORK" && curl --silent --show-error --resolve "$HOST:443:127.0.0.1" --connect-to "$HOST:443:127.0.0.1:$H1" "https://$HOST/" 2>&1)
CODE=$?
[ "$CODE" = 60 ] || fail "curl without --cacert exited $CODE, want 60 (the certificate): $OUT"
case $OUT in *"$PAGE_TEXT"*) fail "curl without --cacert printed the page" ;; esac
say "  -> exit 60: $(say "$OUT" | head -1)"
say "PASS 5.3 the same request without --cacert fails on the certificate"

step "5.4 a certificate for a name outside the domain, signed by the same route authority"
OUT=$(NEXTGEN_TEST_HOOKS=1 "$BIN" authority test-sign --dir "$D" --secret-key "$KEY" --domain "$DOMAIN" --name "$OUTSIDE" --out "$WORK/outside" 2>&1) ||
	fail "authority test-sign: $OUT"
say "$OUT"
cmp -s "$WORK/outside/root.pem" "$WORK/root.pem" || fail "the test hook's root is not the root authority root printed"
py snapshot "$SENT" "$PAGE" "$WORK/outside/chain.pem" "$WORK/outside/key.pem" "$OUTSIDE" >"$WORK/snap2.json" && chmod 600 "$WORK/snap2.json"
gateway "$WORK/snap2.json" "$H2" "$P2" "$WORK/g2.out"
G2=$GPID
OUT=$(curl --silent --show-error --cacert "$WORK/root.pem" --resolve "$HOST:$H2:127.0.0.1" "https://$HOST:$H2/" 2>&1) ||
	fail "control: curl to $HOST through the second gateway, trusting the root: $OUT"
[ "$OUT" = "$PAGE_TEXT" ] || fail "control: curl to $HOST printed $OUT"
OUT=$(pyclient "$WORK/root.pem" "$HOST" "$H2") || fail "control: Python's ssl to $HOST: $OUT"
say "  control: through the same gateway, $HOST is served to curl and to Python's ssl, each trusting the root alone"
OUT=$(curl --silent --show-error --cacert "$WORK/root.pem" --resolve "$OUTSIDE:$H2:127.0.0.1" "https://$OUTSIDE:$H2/" 2>&1)
CODE=$?
[ "$CODE" = 60 ] || fail "curl trusting the root exited $CODE for $OUTSIDE, want 60 (the certificate): $OUT"
case $OUT in *"$PAGE_TEXT"*) fail "curl trusting the root printed the page at $OUTSIDE" ;; esac
say "  curl -> exit 60: $(say "$OUT" | head -1)"
OUT=$(pyclient "$WORK/root.pem" "$OUTSIDE" "$H2") && fail "Python's ssl trusting the root accepted $OUTSIDE: $OUT"
say "  Python's ssl -> $OUT"
say "PASS 5.4 a certificate the route authority signs for a name outside the domain is refused by a client that trusts the root"

step "5.5 certificate cluster outside the domain, and shared inside it, at plan"
nx 0 status --field last
B4=$OUT
py page page.example.com cluster >"$WORK/outside.json"
nx 2 plan -f "$WORK/outside.json" --tenant home
need "error[R0215]" "plan of certificate cluster on page.example.com"
need "page.example.com is not under $DOMAIN, the cluster's own domain" "R0215"
need "move the route under $DOMAIN" "R0215's fix"
say "$OUT" | grep -A1 "error\[R0215\]" | sed 's/^/  /'
py page other.home.internal shared >"$WORK/shared.json"
nx 2 plan -f "$WORK/shared.json" --tenant home
need "error[R0216]" "plan of certificate shared on other.home.internal"
need "add certificate: \"cluster\" to the route" "R0216's fix"
say "$OUT" | grep -A1 "error\[R0216\]" | sed 's/^/  /'
py page other.home.internal >"$WORK/none.json"
nx 2 plan -f "$WORK/none.json" --tenant home
need "error[R0216]" "plan of a route with no certificate line on other.home.internal"
say "  with no certificate line (the default, shared): R0216 as well"
nx 0 status --field last
[ "$OUT" = "$B4" ] || fail "the store's index moved from $B4 to $OUT"
say "PASS 5.5 certificate cluster on a route outside the domain, and shared on a route inside it, are each refused at plan with the fix"

step "R0704 a gateway at an address its node does not hold (decision 18)"
# Not one of the slice's PASS lines: the code it asks for. The fake node refuses a gateway at
# 192.0.2.99 as the agent refuses an address the machine does not hold.
printf '{"changes":[{"op":"put","kind":"gateway","name":"away","fields":{"node":"%s","address":"%s"}}]}\n' "$NODE" 192.0.2.99 >"$WORK/away.json"
nx 0 apply -f "$WORK/away.json" --tenant root
dstate() { # dstate: the code and state fields of gateway away's diagnosis, as "CODE STATE"
	nx any get diagnosis away --tenant root
	OUT=$(say "$OUT" | sed -n 's/^ *[0-9]* code  *"\(.*\)"$/\1/p; s/^ *[0-9]* state  *"\(.*\)"$/\1/p' | tr '\n' ' ')
	OUT=${OUT% }
}
end=$((SECONDS + 15))
until dstate && [ "$OUT" = "R0704 open" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "no open R0704 on gateway away 15 s after it was declared at 192.0.2.99: $OUT"
	sleep 0.2
done
nx 0 get diagnosis away --tenant root --field facts
need '"address":"192.0.2.99"' "R0704's facts"
need '"node":"fake-a"' "R0704's facts"
say "  gateway away at 192.0.2.99: R0704 open, facts $OUT"
printf '{"changes":[{"op":"put","kind":"gateway","name":"away","fields":{"node":"%s","address":"%s"}}]}\n' "$NODE" 127.0.0.2 >"$WORK/away.json"
nx 0 apply -f "$WORK/away.json" --tenant root
end=$((SECONDS + 15))
until dstate && [ "$OUT" = "R0704 ended" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "R0704 on gateway away did not end 15 s after its address was set to 127.0.0.2: $OUT"
	sleep 0.2
done
nx 0 get diagnosis away --tenant root --field end_reason
say "  set to 127.0.0.2, which the node serves: R0704 ended ($OUT)"
say "SHOWN R0704 opens on a gateway whose node does not hold its address, and ends when the node serves it"

step "5.6 after a server restart, and after a restore with the same root key"
ROOTLINE="the route authority's root for $DOMAIN is $ROOTSHA, derived from the secrets root key"
grep -qF -- "$ROOTLINE" "$D.out" || fail "the first server did not log \"$ROOTLINE\": $(grep 'route authority' "$D.out" | tail -2)"
validates() { # validates ROOTFILE WHAT: the gateway still serves the certificate served before; it validates under ROOTFILE
	cmp -s "$1" "$WORK/root.pem" || fail "$2: authority root printed another root"
	OUT=$(curl --silent --show-error --cacert "$1" --resolve "$HOST:443:127.0.0.1" --connect-to "$HOST:443:127.0.0.1:$H1" "https://$HOST/" 2>&1) ||
		fail "$2: the certificate served before does not validate under the root printed now: $OUT"
	[ "$OUT" = "$PAGE_TEXT" ] || fail "$2: curl printed $OUT"
}
nx 0 snapshot
n0=$(wc -l <"$D.out")
stop
start "$D"
end=$((SECONDS + 15))
until tail -n +$((n0 + 1)) "$D.out" | grep -qF -- "$ROOTLINE"; do
	[ "$SECONDS" -ge "$end" ] && fail "after the restart the server did not log \"$ROOTLINE\" in 15 s: $(tail -n +$((n0 + 1)) "$D.out" | grep 'route authority' | tail -2)"
	sleep 0.2
done
(cd "$WORK" && NEXTGEN_TOKEN=$TOKEN_owner "$BIN" authority root --dir "$D" >root-restart.pem 2>/dev/null) || fail "authority root after the restart"
validates "$WORK/root-restart.pem" "after the restart"
say "  restart: the server derived $ROOTSHA again; authority root prints the same root, and the served certificate validates under it"
# A backup in the form backup.sh gives one, made by hand as scripts/stage3.sh does on macOS: the
# stopped server's newest snapshot and log, its sealed file, the token file, a MANIFEST and its MAC.
nx 0 snapshot
stop
BK=$WORK/backup
mkdir -p "$BK/server/snap" "$BK/server/raft/history"
SNAP=$(cd "$D/snap" && ls -- *.snap | sort | tail -1)
SNAP=${SNAP%.snap}
cp -p "$D/snap/$SNAP.snap" "$D/snap/$SNAP.data" "$BK/server/snap/" || fail "copy the snapshot"
cp -p "$D"/raft/*.seg "$BK/server/raft/" || fail "copy the log"
for f in "$D"/raft/history/*.seg "$D/raft/retained" "$D/secrets.sealed"; do
	case $f in
	*/history/*) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/history/" ;;
	*/retained) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/" ;;
	*) [ -f "$f" ] && cp -p "$f" "$BK/server/" ;;
	esac
done
cp -p "$TOK" "$BK/tokens"
OUT=$("$BIN" log verify --dir "$BK/server") || fail "log verify on the backup: $OUT"
LAST=$(say "$OUT" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
sum256() { if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }
{
	say "snapshot_index $((16#$SNAP))"
	say "log_last $LAST"
	say "made $(date -u +%Y%m%dT%H%M%SZ)"
	(cd "$BK" && find . -type f ! -name MANIFEST | sort | while read -r f; do sum256 "$f"; done)
} >"$BK/MANIFEST"
OUT=$("$BIN" backup mac --dir "$BK" --secret-key "$KEY" 2>&1) || fail "backup mac: $OUT"
R=$WORK/restored
OUT=$("$BIN" restore --from "$BK" --secret-key "$KEY" --dir "$R" --tokens "$WORK/restored.tokens" --node-kept "$NODE" 2>&1) || fail "restore: $OUT"
D=$R
TOK=$WORK/restored.tokens
start "$D"
inlog 15 "$D.out" "$ROOTLINE"
(cd "$WORK" && NEXTGEN_TOKEN=$TOKEN_owner "$BIN" authority root --dir "$D" >root-restore.pem 2>/dev/null) || fail "authority root after the restore"
validates "$WORK/root-restore.pem" "after the restore"
nx 0 status
has "restored" || say "  (status of the restored control plane does not say restored: $OUT)"
say "  restore: a new store from the backup, with the same root key; the server derived $ROOTSHA; authority root prints the same root, and the served certificate validates under it"
say "PASS 5.6 after a server restart and after a restore with the same root key, authority root prints a root that validates the certificate served before"

step "5.7 the limits in the plans"
OUT=$DOMPLAN
need "certificates: cluster: controller:certificates issues one certificate for *.$DOMAIN and $DOMAIN from the cluster's route authority at once, with no outside call" "the domain's plan"
need "its limits: trusted only where the cluster's root is installed" "the domain's plan"
need "the root vouches only for names under $DOMAIN, by a name constraint" "the domain's plan"
need "no DNS holds a name under $DOMAIN" "the domain's plan"
say "$OUT" | grep -A3 "certificates: cluster:" | sed 's/^ */    /'
OUT=$ROUTEPLAN
need "certificate: cluster, *.$DOMAIN of domain home, the cluster's own domain, issued by the cluster's route authority" "the route's plan"
need "its limits: trusted only where the cluster's root is installed, and a browser elsewhere warns; the root vouches only for names under $DOMAIN" "the route's plan"
need "no DNS holds $HOST: the cluster writes no record for it" "the route's plan"
say "$OUT" | grep -A6 "certificate: cluster," | sed 's/^ */    /'
say "PASS 5.7 the domain's plan and the route's plan each state the limits"

step "5.8 the measurement's row"
say "GAP 5.8 the measurement's row: it needs the clean machine and slice 4's install, which writes the first-run changeset; not run on this machine"

step "5.9 a members route's curl line and hosts line name the sign-in host"
SIH=sign-in.$DOMAIN CLUB=club.$DOMAIN OPEN=open.$DOMAIN
printf '{"changes":[{"op":"put","kind":"gateway","name":"home","fields":{"node":"%s","address":"127.0.0.1","sign_in_host":"%s"}}]}\n' "$NODE" "$SIH" >"$WORK/gw-sih.json"
nx 0 apply -f "$WORK/gw-sih.json" --tenant root
route1() { # route1 NAME HOST WHO: one route to page under the cluster's own domain
	printf '{"changes":[{"op":"put","kind":"route","name":"%s","fields":{"host":"%s","to":"page","port":8080,"certificate":"cluster","who":"%s"}}]}\n' "$1" "$2" "$3"
}
lines() { # lines PLAN: the curl line and the hosts line of PLAN, into CURL and HOSTS
	CURL=$(say "$1" | sed -n 's/^ *\(curl --cacert .*\)$/\1/p' | head -1)
	HOSTS=$(say "$1" | sed -n '/hosts file holds this line:/{n;s/^ *//;p;}' | head -1)
}
route1 club "$CLUB" members >"$WORK/club.json"
nx 0 plan -f "$WORK/club.json" --tenant home
CLUBPLAN=$OUT
lines "$CLUBPLAN"
[ "$CURL" = "curl --cacert root.pem --resolve $CLUB:443:127.0.0.1 --resolve $SIH:443:127.0.0.1 https://$CLUB/" ] || fail "the members route's curl line is \"$CURL\": $CLUBPLAN"
[ "$HOSTS" = "127.0.0.1 $CLUB $SIH" ] || fail "the members route's hosts line is \"$HOSTS\": $CLUBPLAN"
OUT=$CLUBPLAN
need "a page load is sent to the sign-in host $SIH, which shows a code, and \`nextgen sign-in admit CODE\` admits that browser" "the members route's plan"
say "$CLUBPLAN" | grep -q '^ *record: ' && fail "the members route's plan prints a record line: $(say "$CLUBPLAN" | grep '^ *record: ')"
say "  members route $CLUB, through gateway home with sign-in host $SIH:"
say "$CLUBPLAN" | grep -E '^ *(curl --cacert|a page load is sent|127\.0\.0\.1 )' | sed 's/^ */    /'
route1 open "$OPEN" public >"$WORK/open.json"
nx 0 plan -f "$WORK/open.json" --tenant home
OPENPLAN=$OUT
lines "$OPENPLAN"
[ "$CURL" = "curl --cacert root.pem --resolve $OPEN:443:127.0.0.1 https://$OPEN/" ] || fail "the public route's curl line is \"$CURL\": $OPENPLAN"
[ "$HOSTS" = "127.0.0.1 $OPEN" ] || fail "the public route's hosts line is \"$HOSTS\": $OPENPLAN"
say "$OPENPLAN" | grep -qE '^ *record: |a page load is sent' && fail "the public route's plan prints a record line or a sign-in line: $OPENPLAN"
say "  public route $OPEN, through the same gateway: $CURL; hosts line $HOSTS"
say "PASS 5.9 a members route's plan prints a curl line and a hosts line that name the sign-in host, and what a page load meets there; a public route's lines are as before"

PASSED=1
say ""
say "slice 5 on this machine: 5.1 to 5.7 shown, and R0704; 5.8 is a gap; 5.9 (plan1) shown"

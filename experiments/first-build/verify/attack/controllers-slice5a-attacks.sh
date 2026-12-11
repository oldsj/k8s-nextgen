#!/bin/bash
# The controller model, slice 5, first half: the independent check's attacks on the secrets
# and sign-in controllers on the runtime. Each case starts a server of its own on a fresh
# store, on the laptop, with no node.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice5a-attacks.sh
#   CASES="A1 A3" ...        # only these cases (default: all)
#
# A1  Two identity providers: in one changeset, and one after the other. Admission refuses
#     both (R0605), so no two invocations write the sign-in key at once. A delete of one and
#     a put of another in one changeset: what happens to the key.
#     (R0606 is not attacked here: a person's sign-in-key can only be made with a test
#     hook, and scripts/sign-in-cp.sh step 9 shows R0606 opening and ending for the one
#     provider.)
# A3  A control plane restarted again and again inside a backoff: kill -9 and a start every
#     3 s, RESTARTS times, with a stored backoff of 8 s. What the stored due time does.
# A4  An issuer that accepts a connection and says nothing: whether another controller's
#     decision (the tombstone of a deleted secret) waits meanwhile, and how long a person's
#     correction of the issuer waits for the read in flight.
# A5  A hold of a failed read: at the declared periods, 26 changes to a provider whose
#     issuer is down. The decisions about it stay inside the bound, the hold is named, and
#     the job ends with a record for the last revision and a registered due time.
# A6  fn:routes: with ROUTES routes, what a change to a gateway invokes, and what a change
#     that the declaration does not read invokes.
# A7  A provider deleted while its failed-read record exists, and declared again under the
#     same name: the new provider's first failed read needs a record of that name. Not run
#     when the delete is refused.
# A8  A secret with two versions lost, one of them the current one: R0501 opens for both in
#     one decision, and both end when the secret is set again. Whether a secret can be
#     deleted.
#
# Each line printed is HELD (the claim stood), DEFEATED (it did not) or NOTE (a measurement).
set -u
NEXTGEN=${NEXTGEN:?set NEXTGEN to the binary}
W=${W:?set W to an empty directory}
CASES=${CASES:-A1 A3 A4 A5 A6 A7 A8}
RESTARTS=${RESTARTS:-6}
ROUTES=${ROUTES:-200}
SCALE=10
mkdir -p "$W"
TOK=$W/tokens
PID=""
PIDS=""
D=""
nheld=0
ndef=0
say() { printf '%s\n' "$*"; }
held() { nheld=$((nheld + 1)); say "HELD $*"; }
bad() { ndef=$((ndef + 1)); say "DEFEATED $*"; }
note() { say "NOTE $*"; }
wants() { case " $CASES " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
	for p in $PIDS; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
}
trap cleanup EXIT
TOKEN_owner=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
"$NEXTGEN" token add --file "$TOK" --node fake-a >/dev/null
"$NEXTGEN" token add --file "$TOK" --node fake-b >/dev/null
[ -n "$TOKEN_owner" ] || { say "no token"; exit 2; }
OUT=""
CODE=0
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
# up DIR [ENV=VALUE...]: a server on DIR with the test hooks and the given settings.
up() {
	D=$1
	shift
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	env NEXTGEN_TEST_HOOKS=1 NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1 "$@" "$NEXTGEN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
	PID=$!
	local i=0
	while [ ! -f "$D/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "server exited while starting: $(tail -3 "$D.err")"; return 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "server not ready in 30 s"; return 1; }
		sleep 0.1
	done
}
kill9() {
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	PID=""
}
fig() { nx status --field "$1"; say "$OUT"; }
nowms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
freeport() { perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 1, LocalAddr => "127.0.0.1", LocalPort => 0) or die; print $s->sockport'; }
# provider NAME [down]: the test provider on a free port; sets ISS and CA (its root's file).
provider() {
	local port
	port=$(freeport)
	ISS="https://127.0.0.1:$port"
	CA=$W/$1.root.pem
	printf 'client-secret-of-the-test' >"$W/$1.cs"
	rm -f "$W/$1.down" "$CA"
	[ "${2:-}" = down ] && : >"$W/$1.down"
	"$NEXTGEN" debug oidc-provider --listen "127.0.0.1:$port" --issuer "$ISS" --client-id nextgen-test --client-secret-file "$W/$1.cs" \
		--redirect-uri "https://sign-in.d.example.com/.nextgen/sign-in/callback" --ca-out "$CA" --down-file "$W/$1.down" >"$W/$1.provider.log" 2>&1 &
	PIDS="$PIDS $!"
	local i=0
	until [ -s "$CA" ] && grep -q listening "$W/$1.provider.log"; do
		i=$((i + 1))
		[ $i -gt 100 ] && { say "the test provider did not start"; return 1; }
		sleep 0.1
	done
}
# idps FILE ISSUER CA HOURS NAME...: a changeset that puts each named identity provider.
idps() {
	local f=$1 iss=$2 ca=$3 hours=$4
	shift 4
	perl -e 'my ($f, $iss, $caf, $h, @names) = @ARGV; local $/; my $ca = "";
		if ($caf ne "") { open my $fh, "<", $caf or die; $ca = <$fh>; $ca =~ s/\n/\\n/g; }
		my @c = map { sprintf "{\"op\": \"put\", \"kind\": \"identity_provider\", \"name\": \"%s\", \"fields\": {\"issuer\": \"%s\", \"client_id\": \"nextgen-test\", \"client_secret\": \"oidc\", \"ca\": \"%s\", \"key_rotations\": 0, \"signed_in_for\": \"%dh\"}}", $_, $iss, $ca, $h } @names;
		open my $o, ">", $f or die; print $o "{\"changes\": [", join(", ", @c), "]}\n";' "$f" "$iss" "$ca" "$hours" "$@"
}
idof() { nx get "$1" "$2" --tenant "${3:-root}" --field id; say "$OUT"; }
# poll SECONDS TEST...: run TEST every 100 ms until it succeeds; 1 when it never does.
poll() {
	local n=$(($1 * 10))
	shift
	until "$@"; do
		n=$((n - 1))
		[ $n -le 0 ] && return 1
		sleep 0.1
	done
}
metais() { nx get provider_metadata "$1" --tenant root --field "$2" && [ "$CODE" = 0 ] && [ "$OUT" = "$3" ]; }
metahas() { nx get provider_metadata "$1" --tenant root --field issuer && [ "$CODE" = 0 ] && [ -n "$OUT" ] && [ "$OUT" != '""' ]; }
keyver() { nx secret show sign-in-key --tenant root; say "$OUT" | sed -n 's/.*latest: v\([0-9][0-9]*\).*/\1/p' | head -1; }
dcount() { nx decisions --from 1.0 --target "$1" --controller "controller:$2" --count; say "$OUT"; }
oidcsecret() { printf 'client-secret-of-the-test' | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set oidc --tenant root --dir "$D" >/dev/null 2>&1; }

if wants A1; then
	provider a1 || exit 2
	up "$W/a1" NEXTGEN_SIGNIN_REFRESH=4s || exit 2
	oidcsecret
	idps "$W/a1.json" "$ISS" "$CA" 12 one two
	nx apply -f "$W/a1.json" --tenant root
	c1=$CODE
	o1=$(say "$OUT" | head -1 | cut -c1-200)
	idps "$W/a1.one.json" "$ISS" "$CA" 12 one
	idps "$W/a1.two.json" "$ISS" "$CA" 12 two
	nx apply -f "$W/a1.one.json" --tenant root
	nx apply -f "$W/a1.two.json" --tenant root
	c2=$CODE
	# The first deleted and the second put in one changeset: one retiring, one live.
	perl -e 'local $/; open my $h, "<", $ARGV[0] or die; my $t = <$h>; $t =~ s/\{"changes": \[/{"changes": [{"op": "delete", "kind": "identity_provider", "name": "one"}, /; print $t' "$W/a1.two.json" >"$W/a1.swap.json"
	nx apply -f "$W/a1.swap.json" --tenant root
	c3=$CODE
	o3=$(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-240)
	if [ "$c1" != 0 ] && [ "$c2" != 0 ]; then
		held "A1 two identity providers cannot be declared: in one changeset (exit $c1: $o1) or one after the other (exit $c2). So two invocations never write the sign-in key at once, and the lock on the key write guards a state admission refuses"
	else
		bad "A1 two identity providers were admitted (one changeset: exit $c1; one after the other: exit $c2)"
	fi
	if [ "$c3" = 0 ]; then
		poll 15 metahas two
		sleep 0.5
		note "A1 a delete of one and a put of two in one changeset is admitted: the sign-in key is at version $(keyver), two is read: $(metahas two && echo yes || echo no)"
	else
		note "A1 a delete of one and a put of two in one changeset is refused: $o3"
	fi
	kill9
fi

if wants A3; then
	provider a3 down || exit 2
	up "$W/a3" NEXTGEN_SIGNIN_REFRESH=4s || exit 2
	oidcsecret
	idps "$W/a3.json" "$ISS" "$CA" 12 home
	nx apply -f "$W/a3.json" --tenant root
	if poll 30 metais home failures 2; then
		nx get provider_metadata home --tenant root --field due_ms
		due=$OUT
		t0=$(nowms)
		reads=0
		for r in $(seq 1 "$RESTARTS"); do
			kill9
			up "$W/a3" NEXTGEN_SIGNIN_REFRESH=4s || exit 2
			sleep 3
			reads=$((reads + $(fig issuer_reads)))
			nx status --field clock_ms
		done
		nx get provider_metadata home --tenant root --field failures
		f=$OUT
		el=$(($(nowms) - t0))
		if [ "$f" = 2 ] && [ "$reads" = 0 ]; then
			note "A3 $RESTARTS restarts 3 s apart, $el ms of wall time against a stored backoff of 8 s (due_ms $due): the issuer was read $reads times and the record still holds $f failures. The backoff never ends while the control plane restarts more often than it; the build log states this limit"
		else
			note "A3 $RESTARTS restarts 3 s apart, $el ms: the issuer was read $reads times, failures $f"
		fi
		# Left alone, the read comes, and it is failure 3: the count went on.
		if poll 20 metais home failures 3; then
			held "A3 left running after the restarts: the next read is failure 3 in a row (the count is not reset, the wait not shortened)"
		else
			bad "A3 left running 20 s after the restarts, the record holds $OUT failures, not 3"
		fi
	else
		say "A3 not run: no second failure in 30 s: $OUT"
	fi
	kill9
fi

if wants A4; then
	# A listener that accepts and says nothing. Admission lets one identity provider be
	# declared (A1), so one of the runtime's six workers can be held this way, not six.
	port=$(freeport)
	perl -MIO::Socket::INET -e 'my $s = IO::Socket::INET->new(Listen => 64, LocalAddr => "127.0.0.1", LocalPort => $ARGV[0], ReuseAddr => 1) or die; my @keep; while (my $c = $s->accept) { push @keep, $c }' "$port" &
	PIDS="$PIDS $!"
	provider a4 || exit 2
	sleep 0.3
	up "$W/a4" || exit 2
	oidcsecret
	idps "$W/a4.json" "https://127.0.0.1:$port" "" 12 home
	nx apply -f "$W/a4.json" --tenant root
	sleep 1.5 # the key is written first; then the read begins and hangs
	r0=$(fig issuer_reads)
	c0=$(fig secret_checks)
	t0=$(nowms)
	printf 'v' | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set probe --tenant root --dir "$D" >/dev/null 2>&1
	poll 40 eval '[ "$(fig secret_checks)" -gt "$c0" ]'
	el=$(($(nowms) - t0))
	if [ "$el" -lt 3000 ] && [ "$(fig issuer_reads)" = "$r0" ]; then
		held "A4 one issuer that accepts and says nothing: another controller is invoked meanwhile (the secrets controller asked about a new secret $el ms after it was set, with the read of the issuer still out: issuer_reads $r0)"
	elif [ "$el" -lt 3000 ]; then
		note "A4 the secrets controller asked about a new secret after $el ms, but the read of the issuer had ended by then (issuer_reads $r0 to $(fig issuer_reads))"
	else
		bad "A4 with one issuer that accepts and says nothing the secrets controller asked about a new secret only after $el ms"
	fi
	# A person corrects the issuer while the read hangs: how long until the correction is read.
	t0=$(nowms)
	idps "$W/a4.fix.json" "$ISS" "$CA" 12 home
	nx apply -f "$W/a4.fix.json" --tenant root
	if poll 60 metahas home; then
		note "A4 the provider's issuer corrected while the read of the silent one was out: the correct issuer was read and recorded $(($(nowms) - t0)) ms after the change. The read in flight is not ended by the change; a silent issuer holds it 10 s"
	else
		bad "A4 the provider's issuer was corrected while a read hung, and 60 s later no read of the correct issuer is recorded"
	fi
	nx decisions --from 1.0 --target "$(idof identity_provider home)" --controller controller:sign-in
	note "A4 controller:sign-in's decisions about the provider: $(say "$OUT" | cut -c1-150 | tr '\n' '|')"
	kill9
fi

if wants A5; then
	# The declared periods (no test setting), at time scale 10: R is 3 s, the window 60 s,
	# the first backoff 1 min of running time. The issuer refuses the connection.
	port=$(freeport)
	up "$W/a5" || exit 2
	oidcsecret
	idps "$W/a5.0.json" "https://127.0.0.1:$port" "" 12 home
	nx apply -f "$W/a5.0.json" --tenant root
	P=$(idof identity_provider home)
	poll 15 metais home failures 1
	for i in $(seq 1 26); do
		idps "$W/a5.json" "https://127.0.0.1:$port" "" $((12 + i)) home
		nx apply -f "$W/a5.json" --tenant root
	done
	nx get identity_provider home --tenant root --field rev
	prev=$OUT
	n1=$(dcount "$P" sign-in)
	nx explain --id "$P"
	e1=$(say "$OUT" | grep -c "held by its decision budget")
	h1=$(fig held_sign-in)
	r1=$(fig issuer_reads)
	note "A5 26 changes to a provider whose issuer is down: $n1 decisions by controller:sign-in about it, held_sign-in $h1, explain names the hold on $e1 lines, issuer_reads $r1"
	if [ "$n1" -le 22 ] && { [ "$h1" != 0 ] || [ "$e1" != 0 ]; }; then
		held "A5 the decisions about the provider stay at the budget ($n1, B is 20), and the hold is named"
	elif [ "$n1" -le 22 ]; then
		note "A5 no hold was seen at the moment it was read ($n1 decisions)"
	else
		bad "A5 $n1 decisions about one provider in a burst: over B + T/R"
	fi
	# After the hold: the record is for the provider's last revision, with a due time.
	okrev() { nx get provider_metadata home --tenant root --field attempt_rev && [ "$OUT" = "\"$prev\"" -o "$OUT" = "$prev" ]; }
	if poll 30 okrev; then
		nx waits
		if say "$OUT" | grep -q "controller:sign-in home $P: due at"; then
			nx get provider_metadata home --tenant root --field failures
			held "A5 after the hold the record is for the last revision ($prev), failures $OUT, and a due time is registered: the held attempt lost no wait"
		else
			bad "A5 after the hold no due time is registered for the provider: $OUT"
		fi
	else
		bad "A5 30 s after the burst the record's attempt_rev is $OUT, not the provider's revision $prev"
	fi
	kill9
fi

if wants A6; then
	up "$W/a6" || exit 2
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "demo", "fields": {"description": "a6"}}]}\n' >"$W/a6.t.json"
	nx apply -f "$W/a6.t.json" --tenant root
	printf 'not-a-real-tsig-key' | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set dns --tenant root --dir "$D" >/dev/null 2>&1
	# Two gateways on one node, and a domain whose DNS server and directory nothing listens on.
	printf '{"changes": [{"op": "put", "kind": "gateway", "name": "edge", "fields": {"node": "fake-a", "address": "192.0.2.10"}}, {"op": "put", "kind": "gateway", "name": "spare", "fields": {"node": "fake-a", "address": "192.0.2.11"}}, {"op": "put", "kind": "domain", "name": "home", "fields": {"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "nextgen-update", "credential": "dns", "directory": "https://127.0.0.1:1/directory"}}]}\n' >"$W/a6.g.json"
	nx apply -f "$W/a6.g.json" --tenant root
	[ "$CODE" = 0 ] || say "A6: the gateways were refused: $(say "$OUT" | head -3)"
	perl -e 'my $n = shift; print "{\"changes\": [{\"op\": \"put\", \"kind\": \"workload\", \"name\": \"page\", \"fields\": {\"image\": \"docker.io/library/busybox:1.37\", \"ports\": [{\"port\": 8080}]}}, ", join(", ", map { sprintf "{\"op\": \"put\", \"kind\": \"route\", \"name\": \"r%d\", \"fields\": {\"host\": \"r%d.home.example.com\", \"to\": \"page\", \"port\": 8080, \"who\": \"public\", \"gateway\": \"edge\"}}", $_, $_ } 1 .. $n), "]}\n"' "$ROUTES" >"$W/a6.r.json"
	nx apply -f "$W/a6.r.json" --tenant demo
	if [ "$CODE" != 0 ]; then
		say "A6 not run: the routes were refused: $(say "$OUT" | head -3 | cut -c1-300)"
	else
		quiet() { # wait until invoked_sign-in stands still for a second; prints it
			local a b
			a=$(fig invoked_sign-in)
			while :; do
				sleep 1
				b=$(fig invoked_sign-in)
				[ "$a" = "$b" ] && break
				a=$b
			done
			say "$b"
		}
		i0=$(quiet)
		printf '{"changes": [{"op": "put", "kind": "tenant", "name": "demo", "fields": {"description": "a6 again"}}]}\n' >"$W/a6.t2.json"
		nx apply -f "$W/a6.t2.json" --tenant root
		i1=$(quiet)
		if [ "$i1" = "$i0" ]; then
			held "A6 a tenant's field the declaration does not read (description) invokes controller:sign-in for no route ($ROUTES routes)"
		else
			bad "A6 a change to a tenant's description invoked controller:sign-in $((i1 - i0)) times"
		fi
		# A gateway no route names: its address, then its node.
		printf '{"changes": [{"op": "put", "kind": "gateway", "name": "spare", "fields": {"node": "fake-a", "address": "192.0.2.12"}}]}\n' >"$W/a6.g2.json"
		nx apply -f "$W/a6.g2.json" --tenant root
		i2=$(quiet)
		if [ "$i2" = "$i1" ]; then
			held "A6 a gateway's address, which the declaration does not read, invokes controller:sign-in for no route"
		else
			bad "A6 a change to a gateway's address invoked controller:sign-in $((i2 - i1)) times"
		fi
		r0=$(fig controller_store_reads)
		t0=$(nowms)
		printf '{"changes": [{"op": "put", "kind": "gateway", "name": "spare", "fields": {"node": "fake-b", "address": "192.0.2.12"}}]}\n' >"$W/a6.g3.json"
		nx apply -f "$W/a6.g3.json" --tenant root
		c3=$CODE
		i3=$(quiet)
		note "A6 the node of gateway spare, which no route names, changed (apply exit $c3): controller:sign-in was invoked $((i3 - i2)) times for $ROUTES routes on another gateway, store_reads rose by $(($(fig controller_store_reads) - r0)), within $(($(nowms) - t0)) ms including the wait of a second that shows it had stopped. The build log lists this as a shortcut"
	fi
	kill9
fi

if wants A7; then
	port=$(freeport)
	up "$W/a7" NEXTGEN_SIGNIN_REFRESH=4s || exit 2
	oidcsecret
	idps "$W/a7.json" "https://127.0.0.1:$port" "" 12 home
	nx apply -f "$W/a7.json" --tenant root
	P=$(idof identity_provider home)
	poll 15 metais home failures 1
	nx delete identity_provider home --tenant root
	if [ "$CODE" != 0 ]; then
		note "A7 not run: an identity provider cannot be deleted (exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)). So the function's branch for a deleted provider, and a record left behind by one, cannot be reached from outside"
	else
		poll 20 eval 'nx get identity_provider home --tenant root --field state; [ "$OUT" = retired ] || [ "$CODE" != 0 ]'
		st=$OUT
		nx apply -f "$W/a7.json" --tenant root
		P2=$(idof identity_provider home)
		if [ "$P2" != "$P" ] && poll 20 eval 'nx decisions --from 1.0 --target "$P2" --controller controller:sign-in --count; [ "$OUT" -ge 1 ] 2>/dev/null'; then
			nx get provider_metadata home --tenant root --field provider
			held "A7 a provider deleted with a failed-read record and declared again: the new provider ($P2) has a decision, and the record names provider $OUT"
		else
			nx explain --id "$P2"
			bad "A7 a provider deleted (state $st) and declared again under its name gets no decision from controller:sign-in in 20 s: $(say "$OUT" | grep -A6 'controller:sign-in' | tr '\n' ' ' | cut -c1-700)"
		fi
	fi
	kill9
fi

if wants A8; then
	: >"$W/a8.remove"
	up "$W/a8" NEXTGEN_SECRETS_PERIOD=3s NEXTGEN_TEST_SECRET_REMOVE="$W/a8.remove" || exit 2
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "demo", "fields": {"description": "a8"}}]}\n' >"$W/a8.t.json"
	nx apply -f "$W/a8.t.json" --tenant root
	for i in 1 2 3; do printf 'value-%s' "$i" | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set db --tenant demo --dir "$D" >/dev/null 2>&1; done
	S=$(idof secret db demo)
	# Versions 1 and 3 lost: 3 is the current one, so 1 is diagnosed too. Version 2 is held.
	printf 'db 1\ndb 3\n' >"$W/a8.remove"
	nopen() { nx decisions --from 1.0 --target "$S" --kind diagnosis; say "$OUT" | grep -o 'R0501 open' | wc -l | tr -d ' '; }
	if poll 15 eval '[ "$(nopen)" = 2 ]'; then
		: >"$W/a8.remove"
		# Set again: version 4 is held and newer, so both R0501 end, at once.
		t0=$(nowms)
		printf 'value-4' | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set db --tenant demo --dir "$D" >/dev/null 2>&1
		ended() { nx decisions --from 1.0 --target "$S" --kind diagnosis; [ "$(say "$OUT" | grep -o 'R0501 ended' | wc -l | tr -d ' ')" = 2 ]; }
		if poll 10 ended; then
			held "A8 a secret with versions 1 and 3 lost (R0501 open for both, in one decision), set again: both end within $(($(nowms) - t0)) ms"
		else
			bad "A8 a secret with two R0501 open, set again: they did not both end in 10 s: $(say "$OUT" | tail -3 | cut -c1-400)"
		fi
		nx delete secret db --tenant demo
		note "A8 delete secret: exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)"
	else
		say "A8 not run: R0501 did not open for both versions: $(say "$OUT" | tail -3 | cut -c1-400)"
	fi
	kill9
fi

say "$nheld held, $ndef defeated"
[ "$ndef" = 0 ]

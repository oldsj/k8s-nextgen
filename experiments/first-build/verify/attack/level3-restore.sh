#!/usr/bin/env bash
# Level 3 attacks on restore and on what stands around it. First seen at commit 126c8e2,
# where all four cases printed DEFEATED; written again for the rules of 887c4e1, where a
# backup's MANIFEST ends with the root key's id and a MAC (`nextgen backup mac`).
#
# Five cases, each printing HELD or DEFEATED (1 to 4 were DEFEATED at 126c8e2; 5 is new):
#   1. A backup that lies. Whoever can write to the backup's directory, and does not hold
#      the root key, adds one line to its token file (the SHA-256 of a token they chose,
#      under the owner's name) and writes the MANIFEST again, four ways: with no MAC; with
#      the genuine backup's last two lines put back; sealed with `nextgen backup mac` under
#      a key of their own; and that with the genuine key's id written in. DEFEATED if any
#      restores without --accept-unauthenticated.
#   2. --node-lost with the old agent alive. The good backup is restored with --node-lost.
#      An agent holding the node's old token and old key then connects. DEFEATED if it is
#      welcomed or sent the workload's secret, or if a replacement agent with a token made
#      after the restore is kept out.
#   3. A restore ended by a signal (TERM, HUP, and KILL, which no program can catch).
#      DEFEATED if anything left beside the store holds the secrets root key.
#   4. A node's token removed while its session is open. DEFEATED if a workload applied
#      afterwards has its secret sent to that node.
#   5. --node-lost with --tokens left out. Restore then writes the token file to its default,
#      DIR/tokens, and says the lost node's agent is refused. The server here reads another
#      token file, as one set up by install.sh does, and that file still holds the node's
#      line. DEFEATED if the node given as lost is welcomed back and sent the secret.
#
# Everything runs here on loopback as ordinary processes: a server, fake nodes (`nextgen fake
# run`), and a backup made by hand in the layout scripts/home-trial/backup.sh writes. No name,
# address or domain of any real environment is here.
#
#   level3-restore.sh PATH_TO_NEXTGEN        (PORT=27700 by default)
#
# Needs bash, awk, sed, od, and sha256sum or shasum. Linux or macOS.
set -u
BIN=${1:?usage: level3-restore.sh PATH_TO_NEXTGEN}
PORT=${PORT:-27700}
W=$(mktemp -d "${TMPDIR:-/tmp}/level3-restore.XXXXXX"); PIDS=""
cleanup() { for p in $PIDS; do kill "$p" 2>/dev/null; done; sleep 0.3; for p in $PIDS; do kill -9 "$p" 2>/dev/null; done; rm -rf "$W"; }
trap cleanup EXIT
if command -v sha256sum >/dev/null 2>&1; then sha() { sha256sum "$@"; }; else sha() { shasum -a 256 "$@"; }; fi
D=$W/srv TOKF=$W/tokens KEY=$W/keys/root.key
mkdir -p "$W/keys"
OWNER=$("$BIN" token add --file "$TOKF" --person owner --role admin | tail -1)
NTOK=$("$BIN" token add --file "$TOKF" --node n1 | tail -1); OLDTOK=$NTOK
URL=http://127.0.0.1:$PORT
startsrv() {
	"$BIN" server --dir "$D" --listen 127.0.0.1:$PORT --tokens "$TOKF" --secret-key "$KEY" >>"$W/srv.log" 2>&1 &
	SPID=$!; PIDS="$PIDS $SPID"
	for i in $(seq 100); do NEXTGEN_TOKEN=$OWNER "$BIN" status --server $URL >/dev/null 2>&1 && return 0; sleep 0.1; done
	echo "the server did not start: $(tail -3 "$W/srv.log")"; exit 2
}
stopsrv() { kill "$SPID" 2>/dev/null; for i in $(seq 50); do kill -0 "$SPID" 2>/dev/null || return 0; sleep 0.1; done; kill -9 "$SPID"; }
nx() { NEXTGEN_TOKEN=$OWNER "$BIN" "$@" --server $URL 2>&1; }
fake() { "$BIN" fake run --server $URL --node n1 --token "$NTOK" --dir "$W/$1" >>"$W/$1.log" 2>&1 & eval "FPID_$1=$!"; PIDS="$PIDS $!"; }
manifest() { # manifest DIR: write the MANIFEST over what DIR holds now, as backup.sh does
	{ echo "snapshot_index $IDX"; echo "log_last $LAST"; echo "made 20260101T000000Z"
		(cd "$1" && find . -type f ! -name MANIFEST -print0 | sort -z | xargs -0 $(command -v sha256sum || echo shasum -a 256)); } >"$1/MANIFEST"
	chmod -R go-rwx "$1"
}
wl() { printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","command":["sleep","3600"],"secrets":[{"secret":"db","field":"value","path":"/run/secrets/db"}]}}]}' "$1" >"$W/$1.json"; nx apply -f "$W/$1.json" --tenant root >/dev/null; }

startsrv
printf 'a-household-secret' | nx secret set db value=- --tenant root >/dev/null
wl app
fake old; sleep 2
# The backup, by hand.
B=$W/bk/nextgen-good
NEXTGEN_TOKEN=$OWNER "$BIN" snapshot --dir "$D" >/dev/null 2>&1 || nx snapshot >/dev/null
mkdir -p "$B/server/snap" "$B/server/raft/history"
name=$(cd "$D/snap" && ls -- *.snap | sort | tail -1); name=${name%.snap}
cp -p "$D/snap/$name.snap" "$D/snap/$name.data" "$B/server/snap/"
cp -p "$D"/raft/*.seg "$B/server/raft/" 2>/dev/null; cp -p "$D"/raft/history/*.seg "$B/server/raft/history/" 2>/dev/null
[ -f "$D/raft/retained" ] && cp -p "$D/raft/retained" "$B/server/raft/"
[ -f "$D/secrets.sealed" ] && cp -p "$D/secrets.sealed" "$B/server/"
cp -p "$TOKF" "$B/tokens"
IDX=$((16#$name)); LAST=$("$BIN" log verify --dir "$B/server" 2>&1 | sed -n 's/^log ok: indexes \([0-9]*\)\.\.\([0-9]*\) .*/\2/p')
manifest "$B"
"$BIN" backup mac --dir "$B" --secret-key "$KEY" || exit 2 # the good backup is authenticated, as backup.sh makes it


echo "== 4. A node's token removed while its session is open"
"$BIN" token remove --file "$TOKF" --node n1 2>&1 | head -1 | sed 's/^/   /'
sleep 3
wl late; sleep 3
if grep -q 'secret late/0' "$W/old.log"; then
	echo "   $(nx node n1 | sed -n 3p | sed 's/^ *//')"
	echo "DEFEATED 4: the node whose token was removed kept its session and was sent the secret of a workload applied afterwards"
else echo "HELD 4: nothing was sent to the node after its token was removed (server: $(grep -i -E 'token.*(gone|removed|no longer)|ended' "$W/srv.log" | tail -1 | cut -d' ' -f2- | cut -c1-110))"; fi

echo "== 3. A restore ended by a signal"
KHEX=$(tr -d ' \n' <"$KEY")
haskey() { # haskey DIR: a file under DIR holds the root key, as its file or as its hex
	[ -d "$1" ] || return 1
	find "$1" -type f -exec cmp -s {} "$KEY" \; -print 2>/dev/null | grep -q . && return 0
	grep -rqa -- "$KHEX" "$1" 2>/dev/null
}
left="" caught=0 killed=0
for sig in TERM HUP KILL; do for d in 0.01 0.02 0.03 0.04 0.05 0.07 0.09 0.12 0.15 0.2 0.3; do
	rm -rf "$W/t3"
	"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$W/t3/srv" --node-lost n1 >/dev/null 2>&1 & rp=$!
	sleep $d; kill -$sig $rp 2>/dev/null; wait $rp 2>/dev/null
	for s in "$W"/t3/.srv.restore-*; do
		[ -e "$s" ] || continue
		if [ "$sig" = KILL ]; then killed=$((killed+1)); else caught=$((caught+1)); fi # TERM and HUP are caught: nothing should stay
	done
	haskey "$W/t3" && { left="SIG$sig after $d s"; break 2; }
done; done
if [ -n "$left" ]; then echo "DEFEATED 3: $left, a file beside the store holds the root key"
else
	rm -rf "$W/t3"; "$BIN" restore --from "$B" --secret-key "$KEY" --dir "$W/t3/srv" --node-lost n1 >/dev/null 2>&1 & rp=$!
	sleep 0.05; kill -KILL $rp 2>/dev/null; wait $rp 2>/dev/null
	"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$W/t3/srv" --node-lost n1 --replace >/dev/null 2>&1
	n=$(ls -d "$W"/t3/.srv.restore-* 2>/dev/null | wc -l | tr -d ' ')
	echo "HELD 3: no copy of the key was left in 33 tries. Scratch directories left after TERM or HUP: $caught; after KILL, which cannot be caught: $killed, none holding the key; after a KILL and then a whole restore: $n"
fi

echo "== 1. A backup that lies"
T=$W/bk/nextgen-tampered; EVIL=a-token-the-attacker-chose-0123456789abcdef
EVILSHA=$(printf '%s' "$EVIL" | sha | cut -c1-64)
od -An -tx1 -N32 /dev/urandom | tr -d ' \n' >"$W/evil.key"; echo >>"$W/evil.key"; chmod 600 "$W/evil.key"
GENUINE_ID=$(sed -n 's/^key_id //p' "$B/MANIFEST")
won=""
for how in no-mac old-mac own-key own-key-genuine-id; do
	rm -rf "$T" "$W/t1"; cp -Rp "$B" "$T"
	grep '"type":"person"' "$T/tokens" | head -1 | sed "s/\"sha256\":\"[0-9a-f]*\"/\"sha256\":\"$EVILSHA\"/" >>"$T/tokens"
	manifest "$T"
	case $how in
	old-mac) tail -2 "$B/MANIFEST" >>"$T/MANIFEST" ;;
	own-key*) "$BIN" backup mac --dir "$T" --secret-key "$W/evil.key" >/dev/null 2>&1 || echo "   (backup mac under another key failed)" ;;
	esac
	[ $how = own-key-genuine-id ] && { sed "s/^key_id .*/key_id $GENUINE_ID/" "$T/MANIFEST" >"$T/M2" && mv "$T/M2" "$T/MANIFEST"; }
	out=$("$BIN" restore --from "$T" --secret-key "$KEY" --dir "$W/t1/srv" --tokens "$W/t1/tokens" --node-lost n1 2>&1)
	if echo "$out" | grep -q '^RESTORED' || grep -qs "$EVILSHA" "$W/t1/tokens"; then won="$won $how"
	else echo "   $how: refused: $(echo "$out" | grep 'restore:' | head -1 | cut -c1-120)"; fi
done
if [ -n "$won" ]; then echo "DEFEATED 1: the tampered backup restored and its token file holds the token its writer chose:$won"
else echo "HELD 1: none of the four restored"; fi

echo "== 2. --node-lost, and the old agent is alive"
stopsrv
kill "$FPID_old" 2>/dev/null
"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$D" --tokens "$TOKF" --replace --node-lost n1 >"$W/restore2.out" 2>&1 || { echo "the restore failed: $(tail -2 "$W/restore2.out")"; exit 2; }
before=$(grep -c 'secret app/0' "$W/old.log"); mark=$(wc -l <"$W/srv.log")
startsrv
NTOK=$OLDTOK; fake old; sleep 4 # the lost node's agent: its old token, and its old key in its own directory
opened=$(tail -n +$((mark+1)) "$W/srv.log" | grep -c 'session .* opened for')
after=$(grep -c 'secret app/0' "$W/old.log")
echo "   old agent: $(tail -1 "$W/old.log" | cut -c1-150)"
echo "   server: $(tail -n +$((mark+1)) "$W/srv.log" | grep -E 'n1' | head -2 | cut -d' ' -f2- | cut -c1-160 | tr '\n' ';')"
NTOK=$("$BIN" token add --file "$TOKF" --node n1 | tail -1)
fake new; sleep 5
echo "   replacement: $(NEXTGEN_TOKEN=$OWNER "$BIN" node n1 --server $URL 2>&1 | sed -n 3p | sed 's/^ *//' | cut -c1-110)"
if [ "$opened" != 0 ] || [ "$after" != "$before" ]; then
	echo "DEFEATED 2: the node given as lost was welcomed back after the restore (sessions opened: $opened; secrets sent to it: $before before, $after after)"
elif ! grep -q 'secret app/0' "$W/new.log"; then
	echo "DEFEATED 2: the old agent was refused, and the replacement was not given the workload: $(tail -1 "$W/new.log" | cut -c1-140)"
else echo "HELD 2: the old agent was refused and the replacement, with a token made after the restore, runs the workload"; fi

echo "== 5. --node-lost with --tokens left out, and the server reads its own token file"
stopsrv
"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$D" --replace --node-lost n1 >"$W/restore5.out" 2>&1 || { echo "the restore failed: $(tail -2 "$W/restore5.out")"; exit 2; }
grep 'Left out' "$W/restore5.out" | head -1 | cut -c1-120 | sed 's/^ */   restore: /'
before=$(grep -c 'secret app/0' "$W/new.log"); mark=$(wc -l <"$W/srv.log")
startsrv; sleep 6 # the agent "new" is the node given as lost this time; nobody made it a token since
after=$(grep -c 'secret app/0' "$W/new.log")
opened=$(tail -n +$((mark+1)) "$W/srv.log" | grep -c 'session .* opened for')
if [ "$after" != "$before" ] || [ "$opened" != 0 ]; then
	echo "DEFEATED 5: the node given as lost was welcomed back (sessions opened: $opened; secrets sent to it: $before before, $after after): its line was left out of $(basename "$D")/tokens only, not of the file the server reads"
else echo "HELD 5: the node given as lost was not welcomed back"; fi

#!/usr/bin/env bash
# Level 3 attacks on restore and on what stands around it. Seen at commit 126c8e2.
#
# Four cases, each printing HELD or DEFEATED:
#   1. A backup that lies. Whoever can write to the backup's directory adds one line to its
#      token file (the SHA-256 of a token they chose, under the owner's name) and writes the
#      MANIFEST again. `nextgen restore` checks files against the MANIFEST, and nothing checks
#      the MANIFEST, so the restore succeeds, its summary lists "person owner" once, and the
#      chosen token is an administrator of the restored installation.
#   2. --node-lost with the old agent alive. The restore says the node's recorded session
#      ended and a new agent takes the name at once. The old agent, with the node's token and
#      its old key, reconnects first, is welcomed under its old incarnation, is sent the
#      workload's secret, and the replacement agent is refused S0101 for as long as it stays.
#   3. A restore ended by a signal (a closed terminal, a dropped ssh session, kill). The
#      scratch directory beside the store keeps a copy of the secrets root key, and no later
#      restore removes it.
#   4. A node's token removed while its session is open. `token remove --node` says a running
#      server refuses the token from its next request; the open session stays, and a workload
#      applied afterwards is placed there and its secret sent.
#
# Everything runs here on loopback as ordinary processes: a server, fake nodes (`nextgen fake
# run`), and a backup made by hand in the layout scripts/home-trial/backup.sh writes. No name,
# address or domain of any real environment is here.
#
#   level3-restore.sh PATH_TO_NEXTGEN        (PORT=27700 by default)
#
# Needs bash, awk, sed, and sha256sum or shasum. Linux or macOS.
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
NTOK=$("$BIN" token add --file "$TOKF" --node n1 | tail -1)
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

echo "== 4. A node's token removed while its session is open"
T4TOK=$W/tokens.before; cp -p "$TOKF" "$T4TOK"
"$BIN" token remove --file "$TOKF" --node n1 2>&1 | head -1 | sed 's/^/   /'
sleep 3
wl late; sleep 3
if grep -q 'secret late/0' "$W/old.log"; then
	echo "   $(nx node n1 | sed -n 3p | sed 's/^ *//')"
	echo "DEFEATED 4: the node whose token was removed kept its session and was sent the secret of a workload applied afterwards"
else echo "HELD 4: nothing was sent to the node after its token was removed"; fi
cp -p "$T4TOK" "$TOKF"; sleep 1.2 # the token back, for the cases below

echo "== 3. A restore ended by a signal"
left=""
for sig in TERM HUP; do for d in 0.01 0.02 0.03 0.04 0.05 0.07 0.09 0.12 0.15 0.2 0.3; do
	"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$W/t3/srv" --node-lost n1 >/dev/null 2>&1 & rp=$!
	sleep $d; kill -$sig $rp 2>/dev/null; wait $rp 2>/dev/null
	for s in "$W"/t3/.srv.restore-*; do [ -e "$s/key" ] && cmp -s "$s/key" "$KEY" && left="SIG$sig after $d s"; done
	[ -n "$left" ] && break 2
	rm -rf "$W/t3"
done; done
if [ -n "$left" ]; then
	"$BIN" restore --from "$B" --secret-key "$KEY" --dir "$W/t3/srv" --node-lost n1 >/dev/null 2>&1
	if ls "$W"/t3/.srv.restore-*/key >/dev/null 2>&1; then echo "DEFEATED 3: $left a copy of the root key stays in a scratch directory beside the store, and the next restore leaves it there"
	else echo "HELD 3: the next restore removed the leftover copy of the key"; fi
else echo "HELD 3 (or not hit): no copy of the key was left in 22 tries"; fi

echo "== 1. A backup that lies, with a MANIFEST that matches"
cp -Rp "$B" "$W/bk/nextgen-tampered"
EVIL=a-token-the-attacker-chose-0123456789abcdef
grep '"type":"person"' "$W/bk/nextgen-tampered/tokens" | head -1 | sed "s/\"sha256\":\"[0-9a-f]*\"/\"sha256\":\"$(printf '%s' "$EVIL" | sha | cut -c1-64)\"/" >>"$W/bk/nextgen-tampered/tokens"
manifest "$W/bk/nextgen-tampered"
stopsrv
out=$("$BIN" restore --from "$W/bk/nextgen-tampered" --secret-key "$KEY" --dir "$D" --tokens "$TOKF" --replace --node-lost n1 2>&1)
echo "$out" | grep -E 'The token file holds' | cut -c1-110 | sed 's/^/   /'
startsrv
if echo "$out" | grep -q '^RESTORED' && NEXTGEN_TOKEN=$EVIL "$BIN" secret show db --tenant root --server $URL 2>&1 | grep -q 'secret root/db'; then
	echo "DEFEATED 1: the tampered backup restored, and the token its writer chose is an administrator"
else echo "HELD 1: $(echo "$out" | grep 'restore:' | head -1 | cut -c1-140)"; fi

echo "== 2. --node-lost, and the old agent is alive"
sleep 3
fake new; sleep 3
if grep -q 'ended at the restore' "$W/srv.log" && tail -3 "$W/new.log" | grep -q 'refused S0101' && grep -c 'secret app/0' "$W/old.log" | grep -qv '^1$'; then
	echo "   server: $(grep 'ended at the restore' "$W/srv.log" | tail -1 | cut -d' ' -f2- | cut -c1-150)"
	echo "   replacement agent: $(tail -1 "$W/new.log" | cut -c1-150)"
	echo "DEFEATED 2: the node given as lost reconnected under its old incarnation, was sent the secret again, and keeps the replacement out"
else echo "HELD 2: the old agent was not welcomed back: $(tail -1 "$W/old.log" | cut -c1-140)"; fi

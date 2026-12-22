#!/bin/bash
# restore-drill.sh: restores a backup made by backup.sh into an empty directory, starts a
# server on it, and shows that it is whole (plans/home-trial.md, C6, "The control plane").
#
#   restore-drill.sh --from BACKUP --into EMPTY_DIR --secret-key FILE [--bin PATH]
#                    [--listen 127.0.0.1:0] [--keep-running]
#                    [--node-kept NAME]... [--node-lost NAME]...
#
# Step 1 is `nextgen restore` into EMPTY_DIR: the same command a real restore runs, with
# another --dir and --tokens. It asks, for each node the backup records, whether the node is
# kept or lost; for a drill, where no agent connects, either answer does: give --node-kept.
# Without an answer the command's refusal names the nodes.
#
# The restored copy is held, and this drill never lifts the hold (`nextgen restore live`): it
# is a copy, so its server writes nothing outside the machine, whatever flags it is given.
#
# BACKUP is one nextgen-<time>/ directory. FILE is the secrets root key, restored from the
# owner's password manager; the drill never copies or prints it, and refuses a key inside
# the backup. NEXTGEN_TOKEN is the owner's token (also from the password manager); without
# it the drill adds a token for the person "drill" to the restored token file, which
# enrolment at start writes into the store as one changeset.
#
# It shows, in order:
#   1. `nextgen restore`: every file matches the backup's MANIFEST, the key opens the sealed
#      file, and every secret version the store names opens, before anything is put in place;
#   2. the server starts on the copy, and its applied index is at least the snapshot's;
#   3. the objects: the tenants, and in each the objects of the common kinds, counted;
#   4. the secret versions: `secret reveal --version N` for each, its output to /dev/null
#      (nothing is printed), and no secret has an open R0501, which the secrets controller
#      opens at start for each version the provider does not hold. Reveal is the writer's
#      alone, and the control plane's own secrets are shown to nobody: those refusals (P0401,
#      P0507) are counted, not failed. For them the proof is the server's start, which refuses
#      a root key that does not open the sealed file, and a delivery to a workload.
# Step 4 reads values through reveal, which records the reveal in the store; it runs after
# the index is shown. A version that does not open, or is missing, is already refused by
# step 1, by name, before the server exists; step 4 stays as a second look through the API.
#
# A real restore is one command, with the units stopped first:
#   nextgen restore --from BACKUP --secret-key FILE --secret-key-to /etc/nextgen/secrets.key \
#       --dir /var/lib/nextgen/server --tokens /etc/nextgen/tokens [--replace] --node-lost NAME
# It ends by printing what the backup does not hold and the command for each.
set -uo pipefail

say() { printf '%s\n' "$*"; }
die() { printf 'restore-drill: %s\n' "$*" >&2; exit 1; }

from="" into="" key="" bin=/usr/local/bin/nextgen listen=127.0.0.1:0 keeprunning=0 nodes=""
while [ $# -gt 0 ]; do
	case $1 in
	--from) from=$2; shift 2 ;;
	--into) into=$2; shift 2 ;;
	--secret-key) key=$2; shift 2 ;;
	--bin) bin=$2; shift 2 ;;
	--listen) listen=$2; shift 2 ;;
	--keep-running) keeprunning=1; shift ;;
	--node-kept | --node-lost) nodes="$nodes $1 $2"; shift 2 ;;
	*) die "usage: restore-drill.sh --from BACKUP --into EMPTY_DIR --secret-key FILE [--bin PATH] [--listen ADDR] [--keep-running]" ;;
	esac
done
[ -f "$from/MANIFEST" ] || die "$from is not a backup (no MANIFEST)"
[ -f "$key" ] || die "--secret-key: no file $key"
mkdir -p "$into"
[ -z "$(ls -A "$into")" ] || die "$into is not empty"
rf=$(cd "$from" && pwd -P)
case "$(cd "$(dirname "$key")" && pwd -P)/" in "$rf"/*) die "the key $key is inside the backup: a backup must not hold it" ;; esac

failed=0
bad() { say "FAIL: $*"; failed=1; }

say "1. the files"
snapidx=$(sed -n 's/^snapshot_index //p' "$from/MANIFEST")
# The command, in place of the hand copy: it checks the files, the key and every secret
# version before it puts anything in place, and sets owners and modes.
# shellcheck disable=SC2086
"$bin" restore --from "$from" --secret-key "$key" --dir "$into/server" --tokens "$into/tokens" $nodes >"$into/restore.out" 2>&1 ||
	die "nextgen restore refused: $(cat "$into/restore.out")"
sed -n '/^[123]\. /s/^/   /p' "$into/restore.out"
say "   the snapshot is at index $snapidx"

say "2. the server"
if [ -z "${NEXTGEN_TOKEN:-}" ]; then
	NEXTGEN_TOKEN=$("$bin" token add --file "$into/tokens" --person drill --role admin | tail -1)
	say "   no NEXTGEN_TOKEN: added a token for the person drill to the restored token file"
fi
export NEXTGEN_TOKEN
"$bin" server --dir "$into/server" --tokens "$into/tokens" --secret-key "$key" --listen "$listen" >"$into/server.out" 2>"$into/server.err" &
pid=$!
stopserver() { [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null && wait "$pid" 2>/dev/null; pid=""; }
[ "$keeprunning" = 1 ] || trap stopserver EXIT
i=0
until [ -s "$into/server/nextgen.addr" ]; do
	kill -0 "$pid" 2>/dev/null || die "the server exited while starting: $(tail -3 "$into/server.err")"
	i=$((i + 1))
	[ $i -gt 600 ] && die "the server did not listen within 60 s"
	sleep 0.1
done
nx() { "$bin" "$@" --dir "$into/server"; }
applied=$(nx status --field applied)
say "   started; applied index $applied, snapshot index $snapidx"
[ "$applied" -ge "$snapidx" ] || bad "applied index $applied is below the snapshot's $snapidx"

say "3. the objects"
total=0
tenants() { # the tenant paths under $1, depth first
	local t
	for t in $(nx list tenant --tenant "$1" | awk '$NF == "live" {print $1}'); do
		[ "$t" = "${1##*/}" ] && continue
		say "$1/$t"
		tenants "$1/$t"
	done
}
for t in root $(tenants root); do
	line=""
	for k in workload volume route domain gateway secret; do
		n=$(nx list "$k" --tenant "$t" 2>/dev/null | awk '$NF == "live"' | wc -l)
		[ "$n" -gt 0 ] && line="$line $k $n," && total=$((total + n))
	done
	say "   $t:${line%,}"
done
say "   $total objects of those kinds"

say "4. the secret versions"
opened=0 shut=0
for t in root $(tenants root); do
	for s in $(nx secret list --tenant "$t" --json 2>/dev/null | sed -n 's/^    "name": "\(.*\)",$/\1/p'); do
		for n in $(nx secret show "$s" --tenant "$t" --json | sed -n 's/^ *"n": \([0-9]*\),$/\1/p'); do
			rc=0
			nx secret reveal "$s" --tenant "$t" --version "$n" --json >/dev/null 2>"$into/reveal.err" || rc=1
			# A version of more than one field is refused unnamed (S0406, "has N fields; name one:
			# a, b"): each field is revealed by name, and the version opens when every field does.
			# No value is printed.
			fl=$(sed -n 's/.*S0406.* fields; name one: //p' "$into/reveal.err" | head -1)
			if [ "$rc" = 1 ] && [ -n "$fl" ]; then
				rc=0
				for f in $(printf '%s' "$fl" | tr ',' ' '); do
					nx secret reveal "$s" "$f" --tenant "$t" --version "$n" --json >/dev/null 2>"$into/reveal.err" || { rc=1; break; }
				done
			fi
			if [ "$rc" = 0 ]; then
				opened=$((opened + 1))
			elif grep -qE 'P0401|P0507' "$into/reveal.err"; then
				# Reveal is the writer's alone (P0401), and the control plane's own secrets are
				# shown to nobody (P0507): a refusal by rule, not a value that does not open. The
				# key itself was checked at start against the sealed file.
				shut=$((shut + 1))
			else
				bad "secret $s version $n in $t does not open: $(head -1 "$into/reveal.err")"
			fi
		done
		if nx explain secret "$s" --tenant "$t" 2>/dev/null | grep -q 'R0501'; then
			bad "secret $s in $t has R0501 open: the provider lacks a version the store names"
		fi
	done
done
say "   $opened secret versions open; $shut not shown to this token by rule (another writer's, or the control plane's own); none lacks its value (no R0501)"

if [ "$failed" = 0 ]; then
	say "RESTORED: index $applied, $total objects, $opened secret versions open, $shut not shown by rule; the root key opened the sealed file at start"
else
	say "NOT RESTORED WHOLE: see the FAIL lines"
fi
if [ "$keeprunning" = 1 ]; then
	say "the server runs on $into/server (pid $pid)"
fi
exit "$failed"

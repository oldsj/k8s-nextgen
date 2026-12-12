#!/bin/bash
# backup.sh: copies the control plane to a target directory while the server runs
# (plans/home-trial.md, C6, "The control plane"). nextgen-backup.timer runs it.
#
#   backup.sh [--target DIR] [--repo URL --credential FILE [--cacert FILE] [--restic PATH]
#             [--cache DIR]] [--dir /var/lib/nextgen/server] [--tokens /etc/nextgen/tokens]
#             [--agent-dir /var/lib/nextgen/agent] [--secret-key FILE] [--bin PATH] [--keep N]
#             [--owner-token /etc/nextgen/owner.token] [--staging DIR]
#
# The owner's token ($NEXTGEN_TOKEN, else --owner-token's file) asks the server for a snapshot.
#
# Two targets, either or both (plans/lose-the-machine.md, slice L4):
#   --target DIR   a directory: the backup is copied there and kept, the newest --keep of them.
#                  Its default is NEXTGEN_BACKUP_TARGET.
#   --repo URL     the store's own repository at a backup target off the machine, a restic REST
#                  server (https://host/path, or http:// to this machine for a test), written
#                  with --credential's USER:PASSWORD. Its default is NEXTGEN_BACKUP_REPO, and
#                  NEXTGEN_BACKUP_CREDENTIAL, NEXTGEN_BACKUP_CA and NEXTGEN_RESTIC give the
#                  others' (nextgen-backup.service reads them from /etc/nextgen/backup.env).
# With --repo, the last stage is `nextgen backup push`: the sealed backup, checked in its
# directory target (or, with no --target, the staging copy, removed after), goes to the
# repository under the store's own key, derived from the root key, so the store's contents are
# encrypted at the target; the push writes backup.last in the store's directory, ok or not
# with one line. A push that fails fails the run, after the directory's backup is made.
# Without --repo the run says the backup has not left the machine. With neither it makes
# nothing and says so.
#
# Each run makes TARGET/nextgen-<UTC time>/ holding:
#   server/snap/<index>.snap, .data   the newest log snapshot: the whole store at that index
#   server/raft/history/*.seg         the sealed log segments, and raft/retained if present
#   server/raft/*.seg                 the live log segments, as far as they were written
#   server/secrets.sealed             the secrets provider's sealed file
#   tokens                            the token file (hashes of the tokens, not the tokens)
#   agent/key, agent/incarnation      this machine's node key, if --agent-dir holds one
#   MANIFEST                          the snapshot's index, the log's last, every file's SHA-256,
#                                     then the root key's id and a MAC of all of it
#
# The MANIFEST is authenticated. Its last two lines are written by `nextgen backup mac`: the
# id of the secrets root key and an HMAC-SHA-256 of the MANIFEST under a key derived from the
# root key. `nextgen restore` checks it with the key the owner supplies before it reads
# anything else, so a backup that someone without the key wrote or changed is refused. The
# key itself is read here and never copied: this script must run where the key is readable
# (nextgen-backup.service runs it as root, the key's owner).
#
# Where it is built. The MAC says the key's holder sealed these files, so the files must be
# the ones this script read, and nobody else may write them before they are sealed. The
# backup is therefore built, checked, hashed and sealed in a staging directory that only
# this user can write: a new directory, mode 0700, beside the store's directory on the control
# plane's own disk (--staging names another parent). The script refuses a staging parent that
# another user can write. Only the sealed backup goes to the target: it is copied to
# TARGET/.partial-<time>, every file there is checked against the sealed MANIFEST, and the
# copy is renamed to TARGET/nextgen-<time>. The sealed backup stays in the staging directory
# until the copy checks out: a copy that something else changed while it was written is
# removed and made again, 3 times at most, and then the run fails with no backup. A writer of
# the target can still remove or spoil a backup once it has its name, and restore then refuses
# it; they can no longer get a line of theirs sealed.
# The cost, the same whether the target is on the control plane's filesystem or another: the
# backup's bytes are written twice and read once more for the check, and the control plane's
# disk needs room for one whole backup while a run lasts. It is always a copy, never a rename:
# a rename would hand the target the only sealed copy before it was checked.
#
# A restored control plane that nobody has said is the live one makes no backup (the store's
# directory holds a marker that says held): its backups would land beside the live one's.
#
# The live segments are copied as well as the sealed ones: the server will not start from a
# snapshot alone, since the log's hard state (its commit index) is in the live segments. They
# also carry the changes after the snapshot.
#
# It never copies the secrets root key, and refuses a target that would hold it: the key's
# file inside the target, or the target inside the store's directory. After the copy, no
# file in the backup may equal the key. The key is kept apart, in the owner's password
# manager; without it the backup's secrets cannot be read.
#
# Consistency. The server first takes a log snapshot (`nextgen snapshot`), if it is running.
#   - A snapshot's .data is renamed into snap/ complete before its .snap is written, and
#     neither changes after; the .snap records the .data's size and SHA-256, and the copy is
#     checked against them.
#   - A sealed segment is renamed into raft/history/ whole and never written again.
#   - A live segment is only appended to. Its copy is a prefix: every record carries a CRC,
#     so a record cut by the copy is a torn tail, which the server cuts at its next start,
#     exactly as after a power cut. Every whole record chains from the one before.
#   - `nextgen log verify` checks the copied records and chain, and the copy is kept only if
#     the log runs without a gap from the snapshot's index on.
#   So the copy is the store at some index at or after the snapshot: the state a crash at
#   that moment would leave, which the server recovers from by design.
#   - secrets.sealed is replaced by rename, so a copy reads one whole version of it. It is
#     copied after the log, so it holds every secret version the copied log names, unless a
#     `secret destroy` ran in between (the restored store then shows R0501 for it).
# The server removes old snapshots (it keeps 2), and, past --log-keep-age, old sealed
# segments; a snapshot removed during the copy, or a gap, makes the copy start again, up to
# 3 times.
#
# Limits. Changes committed after the copy are not in it; the timer's period bounds what a
# restore loses. The token file is copied with cp; a `token add` during the copy could tear
# it (the restore drill reads it). owner.token and agent.env hold tokens themselves and are
# not copied: after a restore, use the owner's token kept in the password manager.
set -euo pipefail

say() { printf '%s\n' "$*"; }
die() { printf 'backup: %s\n' "$*" >&2; exit 1; }
# A file's owner, mode (octal, as GNU stat's %a) and size: GNU stat on Linux, where the
# install runs it; BSD stat where GNU's is not (a test on a laptop).
fowner() { stat -c %u "$1" 2>/dev/null || stat -f %u "$1"; }
fmode() { stat -c %a "$1" 2>/dev/null || printf '%o\n' "$((8#$(stat -f %Mp%Lp "$1")))"; }
fsize() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1"; }

target=${NEXTGEN_BACKUP_TARGET:-} dir=/var/lib/nextgen/server tokens=/etc/nextgen/tokens agentdir=/var/lib/nextgen/agent
key="" bin=/usr/local/bin/nextgen keep=14 ownertok=/etc/nextgen/owner.token staging=""
repo=${NEXTGEN_BACKUP_REPO:-} cred=${NEXTGEN_BACKUP_CREDENTIAL:-} cacert=${NEXTGEN_BACKUP_CA:-}
restic=${NEXTGEN_RESTIC:-} cache=""
while [ $# -gt 0 ]; do
	case $1 in
	--target) target=$2; shift 2 ;;
	--repo) repo=$2; shift 2 ;;
	--credential) cred=$2; shift 2 ;;
	--cacert) cacert=$2; shift 2 ;;
	--restic) restic=$2; shift 2 ;;
	--cache) cache=$2; shift 2 ;;
	--dir) dir=$2; shift 2 ;;
	--tokens) tokens=$2; shift 2 ;;
	--agent-dir) agentdir=$2; shift 2 ;;
	--secret-key) key=$2; shift 2 ;;
	--bin) bin=$2; shift 2 ;;
	--keep) keep=$2; shift 2 ;;
	--owner-token) ownertok=$2; shift 2 ;;
	--staging) staging=$2; shift 2 ;;
	*) die "usage: backup.sh [--target DIR] [--repo URL --credential F [--cacert F] [--restic PATH] [--cache D]] [--dir D] [--tokens F] [--agent-dir D] [--secret-key F] [--bin PATH] [--keep N] [--owner-token F] [--staging DIR]" ;;
	esac
done
[ -n "$target" ] || [ -n "$repo" ] || die "no backup made: no backup target is set (--target DIR, or NEXTGEN_BACKUP_TARGET; --repo URL, or NEXTGEN_BACKUP_REPO). The store is on this machine only"
[ -z "$repo" ] || [ -n "$cred" ] || die "--repo is given without --credential (NEXTGEN_BACKUP_CREDENTIAL): the target's USER:PASSWORD file"
[ -d "$dir/snap" ] || die "$dir is not a store's directory (no snap/)"
if [ -z "$key" ] && [ -r /etc/nextgen/server.env ]; then
	key=$(sed -n 's/^NEXTGEN_SECRET_KEY=//p' /etc/nextgen/server.env)
fi
[ -n "$key" ] || die "the secrets root key's path is unknown: give --secret-key (it is read to authenticate the backup's MANIFEST and to check the backup does not hold it)"
[ -r "$key" ] || die "the secrets root key $key is not readable by this user: the backup's MANIFEST is authenticated under it, so run the backup as the key's owner"

# A restored control plane that is still held writes nothing outside the machine.
if grep -qs '"held": *true' "$dir/restored"; then
	die "this control plane was restored and is held: it makes no backup until a person says it is the live one (nextgen restore live)"
fi

# The refusals: a target that would hold the root key.
rd=$(cd "$dir" && pwd -P)
rt=""
if [ -n "$target" ]; then
	mkdir -p "$target"
	rt=$(cd "$target" && pwd -P)
	case "$rt/" in "$rd"/*) die "the target $target is inside the store's directory $dir" ;; esac
	if [ -e "$key" ]; then
		rk=$(cd "$(dirname "$key")" && pwd -P)/$(basename "$key")
		case "$rk" in "$rt"/*) die "the target $target would hold the secrets root key $key: keep the key apart from the backup" ;; esac
	fi
fi

# The snapshot, if the server runs: the backup is then the store as of now.
if [ -z "${NEXTGEN_TOKEN:-}" ] && [ -r "$ownertok" ]; then
	NEXTGEN_TOKEN=$(cat "$ownertok")
fi
if [ -s "$dir/nextgen.addr" ] && [ -n "${NEXTGEN_TOKEN:-}" ]; then
	NEXTGEN_TOKEN=$NEXTGEN_TOKEN "$bin" snapshot --dir "$dir" || die "the server did not take a snapshot"
else
	say "no snapshot asked for (the server is not running, or no owner token): copying the newest one on disk"
fi

# The staging directory: made new by mktemp, mode 0700, under a path no other user can
# write (so nobody can rename it away or put another in its place). The backup is built and
# sealed in it; the target sees only the sealed backup.
stamp=$(date -u +%Y%m%dT%H%M%SZ)
[ -n "$staging" ] || staging=$(dirname "$rd")
[ -d "$staging" ] || die "the staging directory $staging is not there"
sp=$(cd "$staging" && pwd -P)
if [ -n "$rt" ]; then
	case "$sp/" in "$rt"/*) die "the staging directory $staging is inside the target: the backup must be sealed where only this user can write" ;; esac
fi
me=$(id -u)
p=$sp
while :; do
	own=$(fowner "$p"); mode=$(fmode "$p")
	if [ "$own" != "$me" ] && [ "$own" != 0 ]; then die "the staging directory's path: $p belongs to user $own, who could put another directory in its place; give --staging a directory only this user can write"; fi
	om=$((8#$mode))
	if [ $((om & 8#022)) -ne 0 ] && [ $((om & 8#1000)) -eq 0 ]; then die "the staging directory's path: $p (mode $mode) can be written by other users; give --staging a directory only this user can write"; fi
	[ "$p" = / ] && break
	p=$(dirname "$p")
done
stage=$(mktemp -d "$sp/.nextgen-backup.XXXXXXXX") || die "no staging directory could be made under $sp"
dest=""
[ -z "$rt" ] || dest="$rt/.partial-$stamp"
trap 'rm -rf "$stage" ${dest:+"$dest"}' EXIT
[ "$(fowner "$stage") $(fmode "$stage")" = "$me 700" ] || die "the staging directory $stage is not this user's with mode 0700"
part="$stage/b"
mkdir "$part"

# The newest snapshot, then the log: sealed segments, then live ones. A try is kept when the
# snapshot's data matches the size and SHA-256 its .snap records, and the copied log verifies
# and runs without a gap from the snapshot's index on.
snapidx="" segs=0 logline=""
for try in 1 2 3; do
	rm -rf "$part/server"
	mkdir -p "$part/server/snap" "$part/server/raft/history"
	newest=$(cd "$dir/snap" && ls -- *.snap 2>/dev/null | sort | tail -1 || true)
	[ -n "$newest" ] || die "$dir/snap holds no snapshot: the server has not taken one yet"
	name=${newest%.snap}
	if ! cp -p "$dir/snap/$name.snap" "$dir/snap/$name.data" "$part/server/snap/" 2>/dev/null; then
		say "snapshot $name removed during the copy (try $try of 3)"
		continue
	fi
	want=$(LC_ALL=C grep -ao '"sha256":"[0-9a-f]*"' "$part/server/snap/$name.snap" | head -1 | cut -d'"' -f4)
	size=$(LC_ALL=C grep -ao '"size":[0-9]*' "$part/server/snap/$name.snap" | head -1 | cut -d: -f2)
	got=$(sha256sum "$part/server/snap/$name.data" | cut -d' ' -f1)
	if [ -z "$want" ] || [ "$want" != "$got" ] || [ "$size" != "$(fsize "$part/server/snap/$name.data")" ]; then
		say "snapshot $name does not match its record (try $try of 3)"
		continue
	fi
	idx=$((16#$name))
	for s in $(cd "$dir/raft/history" 2>/dev/null && ls -- *.seg 2>/dev/null); do
		cp -p "$dir/raft/history/$s" "$part/server/raft/history/" 2>/dev/null || true # removed by retention
	done
	if [ -f "$dir/raft/retained" ]; then cp -p "$dir/raft/retained" "$part/server/raft/"; fi
	for s in $(cd "$dir/raft" && ls -- *.seg 2>/dev/null); do
		# A live segment sealed during the copy was renamed whole into history/.
		cp -p "$dir/raft/$s" "$part/server/raft/" 2>/dev/null || cp -p "$dir/raft/history/$s" "$part/server/raft/history/" 2>/dev/null || true
	done
	if ! logline=$("$bin" log verify --dir "$part/server" 2>&1); then
		say "the copied log does not verify (try $try of 3): $logline"
		continue
	fi
	first=$(say "$logline" | sed -n 's/^log ok: indexes \([0-9]*\)\.\.\([0-9]*\) .*/\1/p')
	last=$(say "$logline" | sed -n 's/^log ok: indexes \([0-9]*\)\.\.\([0-9]*\) .*/\2/p')
	if [ -z "$first" ] || [ "$first" -gt $((idx + 1)) ] || [ "$last" -lt "$idx" ]; then
		say "the copied log, indexes $first..$last, does not run on from the snapshot at $idx (try $try of 3)"
		continue
	fi
	snapidx=$idx
	segs=$(find "$part/server/raft" -name '*.seg' | wc -l | tr -d ' ')
	break
done
[ -n "$snapidx" ] || die "no consistent copy in 3 tries"

# After the snapshot: the provider's file, the token file and the node key.
[ -f "$dir/secrets.sealed" ] && cp -p "$dir/secrets.sealed" "$part/server/"
cp -p "$tokens" "$part/tokens"
if [ -f "$agentdir/key" ]; then
	mkdir -p "$part/agent"
	cp -p "$agentdir/key" "$part/agent/"
	[ -f "$agentdir/incarnation" ] && cp -p "$agentdir/incarnation" "$part/agent/"
fi

# No file in the backup may equal the root key.
if [ -r "$key" ]; then
	while IFS= read -r -d '' f; do
		cmp -s "$f" "$key" && die "$f equals the secrets root key; the backup is removed"
	done < <(find "$part" -type f -print0)
fi

{
	say "snapshot_index $snapidx"
	say "log_last $last"
	say "made $stamp"
	(cd "$part" && find . -type f ! -name MANIFEST -print0 | sort -z | xargs -0 sha256sum)
} >"$part/MANIFEST"
# The MAC, last: it covers every line above it, so every file's name and SHA-256.
"$bin" backup mac --dir "$part" --secret-key "$key" || die "the MANIFEST could not be authenticated; the backup is removed"
chmod -R go-rwx "$part"
# Sealed. Only now does it leave the staging directory. The copy on the target is checked
# against the sealed MANIFEST before it gets its name: this guards the move, and restore
# checks the same again under the key.
if [ -n "$rt" ]; then
	sealed=$(sha256sum "$part/MANIFEST" | cut -d' ' -f1)
	named=$(grep -cE '^[0-9a-f]{64}  \./' "$part/MANIFEST")
	good=""
	for try in 1 2 3; do
		rm -rf "$dest"
		cp -a "$part" "$dest" || die "the sealed backup could not be copied to $rt"
		if [ "$(sha256sum "$dest/MANIFEST" 2>/dev/null | cut -d' ' -f1)" = "$sealed" ] &&
			(cd "$dest" && grep -E '^[0-9a-f]{64}  \./' MANIFEST | sha256sum --check --quiet --strict - >/dev/null 2>&1) &&
			[ "$(cd "$dest" && find . ! -type d ! -name MANIFEST | wc -l | tr -d ' ')" = "$named" ]; then
			good=1
			break
		fi
		say "the copy at $dest does not match the sealed backup: something else wrote to the target while it was copied (try $try of 3)"
	done
	[ -n "$good" ] || die "the copy on the target was changed 3 times while it was written, so no backup was made: something else writes $rt"
	if mv --version >/dev/null 2>&1; then
		mv -T "$dest" "$rt/nextgen-$stamp"
	else
		[ ! -e "$rt/nextgen-$stamp" ] || die "$rt/nextgen-$stamp is there already"
		mv "$dest" "$rt/nextgen-$stamp"
	fi
	say "backup $rt/nextgen-$stamp: snapshot at index $snapidx, log indexes $first..$last in $segs segments, $(du -sh "$rt/nextgen-$stamp" | cut -f1)"

	# Keep the newest N.
	ls -d "$rt"/nextgen-* 2>/dev/null | sort | awk -v k="$keep" '{l[NR] = $0} END {for (i = 1; i <= NR - k; i++) print l[i]}' | while read -r old; do rm -rf "$old"; done
fi

# The last stage: off the machine. The sealed backup in the staging directory, the same bytes
# the directory target was just checked against and writable by this user only, goes to the
# store's repository at the target. `nextgen backup push` checks it under the root key again
# before it sends anything, and writes backup.last. The staging directory is removed at exit.
if [ -z "$repo" ]; then
	say "the backup has not left the machine: no target off the machine is set (--repo, or NEXTGEN_BACKUP_REPO in /etc/nextgen/backup.env), so a lost disk loses it with the store"
	exit 0
fi
pa=(backup push --from "$part" --dir "$dir" --target "$repo" --credential "$cred" --secret-key "$key" --cache "${cache:-$(dirname "$rd")/backup-cache}")
[ -z "$cacert" ] || pa+=(--cacert "$cacert")
[ -z "$restic" ] || pa+=(--restic "$restic")
# The push reads this store's identity and the backup target's continues from the server, with
# the owner's token (in the environment, never on the command line): one store writes the
# store's repository, as one writes each volume's (plans/lose-the-machine.md, "Build log:
# losefix"). With no server answering it sends nothing, and backup.last says why.
NEXTGEN_TOKEN=${NEXTGEN_TOKEN:-} "$bin" "${pa[@]}" || die "the backup did not leave the machine${rt:+ (the backup in $rt is made)}: backup.last in $dir says why"

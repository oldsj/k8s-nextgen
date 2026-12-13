#!/usr/bin/env bash
# target.sh: the walk's backup storage on the device D (plans/one-application.md, "The walk",
# Where): restic's REST server over HTTPS, append-only, with a generated credential, standing for
# a disk elsewhere in the house. It is scripts/home-trial/backup-target.sh's `target up`, run with
# the device as its target machine, and then the three files a person holds for their own storage,
# written for the walker:
#
#   scripts/oneapp/target.sh --dir HARNESS/target --storage WORK/storage
#
#   HARNESS/target   the target's folder as backup-target.sh keeps it (its authority's key, the
#                    server's certificate, the credential); the harness's, never the walker's
#   WORK/storage     address  the repository's address, https://ADDRESS:8000/cluster
#                    ca.pem   the authority that signed the server's certificate
#                    credential.env  two lines, username=... and password=..., the form
#                             `nextgen secret import NAME --env-file FILE` reads
#
# The machine is ONEAPP_D_SSH (scripts/oneapp/env.sh), a prefix of the form "ssh [-F CONFIG] HOST",
# since backup-target.sh takes a host alias and a configuration file. The device's address, as
# the node reaches it, is its first IPv4 address; it is written into the storage files and
# printed nowhere. The password is moved from file to file and never printed.
# Run twice, backup-target.sh finds the target up and changes nothing.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
# shellcheck source=env.sh
. "$HERE/env.sh"
die() { echo "target.sh: $*" >&2; exit 1; }
DIR="" STORAGE=""
while [ $# -gt 0 ]; do
	case $1 in
	--dir) DIR=$2; shift 2 ;;
	--storage) STORAGE=$2; shift 2 ;;
	*) die "usage: target.sh --dir HARNESS/target --storage WORK/storage" ;;
	esac
done
[ -n "$DIR" ] && [ -n "$STORAGE" ] || die "usage: target.sh --dir HARNESS/target --storage WORK/storage"
oneapp_env "$ROOT"
[ -n "$ONEAPP_D_SSH" ] || die "ONEAPP_D_SSH is not set: the device"
read -r host cfg <<<"$(oneapp_alias "$ONEAPP_D_SSH")"
[ -n "${host:-}" ] || die "ONEAPP_D_SSH is not of the form \"ssh [-F CONFIG] HOST\", which backup-target.sh needs"
# shellcheck disable=SC2086 # a command prefix
addr=$($ONEAPP_D_SSH "hostname -I" | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -1)
[ -n "$addr" ] || die "the device has no IPv4 address, or does not answer"

env BAK_TARGET_SSH="$host" BAK_SSH_CONFIG="${cfg:-}" \
	bash "$ROOT/scripts/home-trial/backup-target.sh" target up --dir "$DIR" --name "$addr" --port 8000 --yes || die "backup-target.sh target up failed (above)"
[ -f "$DIR/credential" ] && [ -f "$DIR/ca.pem" ] && [ -f "$DIR/target.env" ] || die "$DIR holds no target after target up"
port=$(sed -n 's/^PORT=//p' "$DIR/target.env")
(
	umask 077
	mkdir -p "$STORAGE" || exit 1
	user=$(cut -d: -f1 "$DIR/credential")
	printf 'https://%s:%s/%s\n' "$addr" "${port:-8000}" "$user" >"$STORAGE/address"
	cp "$DIR/ca.pem" "$STORAGE/ca.pem"
	{ printf 'username='; cut -d: -f1 "$DIR/credential" | tr -d '\n'; printf '\npassword='; cut -d: -f2- "$DIR/credential" | tr -d '\n'; printf '\n'; } >"$STORAGE/credential.env"
) || die "writing $STORAGE"
echo "target.sh: the storage is up on the device; the walker's three files are in $STORAGE (address, ca.pem, credential.env)"

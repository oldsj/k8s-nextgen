#!/usr/bin/env bash
# The token maker for the first build: the runner's -token-cmd. The first build makes a token
# only on the control plane's machine, in its token file (`nextgen token add`), and the server
# enrols it within a second; no API request makes one. This script is that one step outside
# the API, so that a case can still make a second actor.
#
#   tokens-first-build.sh add PERSON ROLE TENANT EXPIRES   # prints the token on its last line
#   tokens-first-build.sh remove TOKEN                     # removes that token's one line
#
# It reads two variables: NEXTGEN, the nextgen binary, and NEXTGEN_TOKENS, the server's
# --tokens file. TENANT is a tenant path that starts at root. EXPIRES is Ns, Nm, Nh, Nd or
# never.
set -eu
: "${NEXTGEN:?the nextgen binary}" "${NEXTGEN_TOKENS:?the server token file}"
case ${1:-} in
add)
	[ $# = 5 ] || { echo "usage: $0 add PERSON ROLE TENANT EXPIRES" >&2; exit 2; }
	"$NEXTGEN" token add --file "$NEXTGEN_TOKENS" --person "$2" --role "$3" --tenant "$4" --expires "$5" | tail -1
	;;
remove)
	[ $# = 2 ] || { echo "usage: $0 remove TOKEN" >&2; exit 2; }
	h=$(printf '%s' "$2" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-64)
	"$NEXTGEN" token remove --file "$NEXTGEN_TOKENS" --hash "$h" >/dev/null
	;;
*)
	echo "usage: $0 add PERSON ROLE TENANT EXPIRES | remove TOKEN" >&2
	exit 2
	;;
esac

# env.sh: sourced by scripts/oneapp/walk.sh, target.sh and scripts/one-application.sh. It sets the walk's
# two machines, each a command prefix that reaches it as a user with passwordless sudo, such as
# "ssh -F CONFIG HOST", as FIRST_SSH and experiments/local.env's *_SSH lines are:
#
#   ONEAPP_N_SSH   the node N: 2 CPUs, 2 GiB, 20 GiB, and a second empty disk of 8 GiB
#   ONEAPP_D_SSH   the device D: 2 CPUs, 2 GiB, 20 GiB
#
# Each is taken from the environment, else from experiments/local.env read by its absolute path:
# this checkout's, else the main checkout's (a worktree has none of its own). A value is never
# printed. oneapp_alias PREFIX prints the host alias and the configuration file of a prefix of the
# form "ssh [-F CONFIG] HOST", for scripts/home-trial/backup-target.sh, which takes those.
oneapp_env() {
	local root=$1 f="" c v k
	f=$(cd "$root/.." && pwd)/local.env
	if [ ! -f "$f" ]; then
		c=$(git -C "$root" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && f=$(dirname "$c")/experiments/local.env
	fi
	for k in ONEAPP_N_SSH ONEAPP_D_SSH; do
		eval "v=\${$k:-}"
		if [ -z "$v" ] && [ -f "$f" ]; then
			v=$(sed -n "s/^$k=//p" "$f" | tail -1)
			v=${v#\"} v=${v%\"}
			eval "$k=\$v"
		fi
	done
	export ONEAPP_N_SSH ONEAPP_D_SSH
}
oneapp_alias() { # oneapp_alias PREFIX: "HOST CONFIG" (CONFIG may be empty), or nothing
	# shellcheck disable=SC2086 # split on purpose
	set -- $1
	[ "${1:-}" = ssh ] || return 1
	shift
	local cfg=""
	while [ $# -gt 1 ]; do
		case $1 in
		-F) cfg=$2; shift 2 ;;
		*) return 1 ;;
		esac
	done
	[ $# -eq 1 ] || return 1
	printf '%s %s\n' "$1" "$cfg"
}

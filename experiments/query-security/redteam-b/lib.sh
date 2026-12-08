# Sourced by the repro scripts. Builds qs and the harness into a temp dir and
# copies the fixture there, so nothing in the track folder changes.
set -e
RB=$(cd "$(dirname "$0")" && pwd)
QSDIR=$(dirname "$RB")
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
[ -f "$QSDIR/run/qs.db" ] || (cd "$QSDIR" && go build -o "$W/qs-seed" . && "$W/qs-seed" seed)
(cd "$QSDIR" && go build -o "$W/qs" .)
(cd "$RB/harness" && go build -o "$W/harness" .)
cp "$QSDIR/run/qs.db" "$W/qs.db"
export QS_DB="$W/qs.db"
# q ACTOR MODE SQL: one qs call, timed from outside, killed at 30 s.
q() {
	t0=$(perl -MTime::HiRes=time -e 'print time')
	timeout -s KILL 30 "$W/qs" query --actor "$1" --mode "$2" "$3" 2>&1 | tail -2 | tr '\n' ' '
	perl -MTime::HiRes=time -e 'printf " [wall %.0f ms]\n", 1000*(time-$ARGV[0])' "$t0"
}

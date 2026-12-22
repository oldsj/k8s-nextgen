#!/usr/bin/env bash
# controller:outcomes, Go and Rust, on the same generated cases (PLAN.md, slice C4).
#
# The Go half lays scripts/twin/outcomes_twin_test.go into the first build's controllers
# package with `go test -overlay`, so no file of the first build changes. It drives the first
# build's own reconcileOutcome over generated cases, from a fixed seed, and prints each case's
# inputs and what the function said as one line. The Rust half (ng-decide's example twin) reads
# the inputs, asks ng_decide::outcomes::decide, and prints the same form. The two files must be
# equal line for line. The script then counts the cases per branch of the Go function.
#
# Usage: CARGO_TARGET_DIR=/a/folder/outside/the/tree scripts/twin.sh [flags]
#   --cases N          cases to generate (default 5000)
#   --seed S           the generator's seed (default 1); the same seed gives the same cases
#   --first-build DIR  the first build's module (default: experiments/first-build beside rewrite/)
#   --go-file FILE     take the Go half's lines from FILE, made by the same test elsewhere, and
#                      run no Go here
#   --break            build the Rust half with the feature break-deadline (one condition of the
#                      port changed): the answers must differ
# GO names the go command (default: go on the PATH). Go's caches are its own (GOMODCACHE,
# GOCACHE), as the environment sets them.
#
# Last line: TWIN SAME n, TWIN DIFFER k of n, or TWIN FAIL and why the twin could not run.
set -uo pipefail

fail() {
    echo "twin: $1" >&2
    echo "TWIN FAIL: $1"
    exit 1
}

# The time in ms, for the halves' times.
ms() { echo $(($(date +%s%N) / 1000000)); }
took() { awk -v a="$1" -v b="$(ms)" 'BEGIN { printf "%.2f", (b - a) / 1000 }'; }

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CASES=5000
SEED=1
FIRST="$ROOT/../experiments/first-build"
GOFILE=""
FEATURES=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --cases) [ "$#" -ge 2 ] || fail "--cases needs a number"; CASES=$2; shift 2 ;;
        --seed) [ "$#" -ge 2 ] || fail "--seed needs a number"; SEED=$2; shift 2 ;;
        --first-build) [ "$#" -ge 2 ] || fail "--first-build needs a folder"; FIRST=$2; shift 2 ;;
        --go-file) [ "$#" -ge 2 ] || fail "--go-file needs a file"; GOFILE=$2; shift 2 ;;
        --break) FEATURES=(--features break-deadline); shift ;;
        *) fail "unknown argument: $1" ;;
    esac
done
case "$CASES$SEED" in
    *[!0-9]*) fail "--cases and --seed take whole numbers" ;;
esac
for tool in cargo python3 timeout; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found"
done
[ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set: build output goes to a folder outside the tree"
mkdir -p "$CARGO_TARGET_DIR" || fail "cannot make $CARGO_TARGET_DIR"
TARGET=$(cd "$CARGO_TARGET_DIR" && pwd)
case "$TARGET/" in
    "$ROOT"/*) fail "CARGO_TARGET_DIR is inside the tree: $TARGET" ;;
esac

WORK=$(mktemp -d "${TMPDIR:-/tmp}/twin.XXXXXX") || fail "cannot make a work folder"

# The Go half.
start=$(ms)
if [ -n "$GOFILE" ]; then
    [ -s "$GOFILE" ] || fail "no lines in $GOFILE"
    cp "$GOFILE" "$WORK/go.txt" || fail "cannot read $GOFILE"
    echo "twin: the Go half's lines from $GOFILE; no Go run here"
else
    GO=${GO:-go}
    command -v "$GO" >/dev/null 2>&1 || fail "go not found (GO=$GO)"
    [ -f "$FIRST/go.mod" ] || fail "no first build at $FIRST (--first-build)"
    FIRST=$(cd "$FIRST" && pwd)
    printf '{"Replace":{"%s":"%s"}}\n' "$FIRST/internal/controllers/zz_ng_twin_test.go" \
        "$ROOT/scripts/twin/outcomes_twin_test.go" >"$WORK/overlay.json"
    echo "twin: the Go half: the first build at commit $(git -C "$FIRST" rev-parse --short HEAD 2>/dev/null || echo "unknown (not a git checkout)"), $($GO version)"
    if ! (cd "$FIRST" && TWIN_OUT="$WORK/go.txt" TWIN_CASES="$CASES" TWIN_SEED="$SEED" timeout 1800 \
        "$GO" test -overlay "$WORK/overlay.json" -run '^TestNgTwinOutcomes$' -count=1 ./internal/controllers \
        >"$WORK/go-test.out" 2>&1); then
        tail -20 "$WORK/go-test.out"
        fail "the Go half did not run (kept in $WORK)"
    fi
fi
go_s=$(took "$start")
n=$(wc -l <"$WORK/go.txt" | tr -d ' ')
[ "$n" -gt 0 ] || fail "the Go half printed no case"

# The Rust half.
start=$(ms)
(cd "$ROOT" && timeout 1800 cargo build -q --release -p ng-decide --example twin ${FEATURES[@]+"${FEATURES[@]}"}) ||
    fail "the Rust half did not build"
build_s=$(took "$start")
start=$(ms)
cut -f1 "$WORK/go.txt" | timeout 600 "$TARGET/release/examples/twin" >"$WORK/rust.txt" ||
    fail "the Rust half did not run (kept in $WORK)"
rust_s=$(took "$start")
echo "twin: $n cases; Go half ${go_s} s (build and run), Rust half built in ${build_s} s, ran in ${rust_s} s"

# The branches of the Go function the cases reached, from the Go half's answers: cases per
# branch (a case that fails and keeps a due time counts under both).
python3 -I - "$WORK/go.txt" <<'PY'
import collections, re, sys, urllib.parse

def unesc(v):
    return urllib.parse.unquote_to_bytes(v.replace("+", " ")).decode()

BRANCHES = [
    "retired, nothing progressing", "retired, converged", "retiring, nothing progressing",
    "retiring, waits for the deadline", "retiring, nothing holds it", "retiring, failed, held by",
    "retiring, failed, held by, cut at 700", "live, not a workload", "live, no outcome",
    "live, outcome decided", "held, converged, none placed", "held, converged, instance stopped",
    "job done, converged", "ready for the settle time, converged", "waits for the deadline",
    "waits for the settle time and the deadline", "failed, a due time for the settle time kept",
    "failed, diagnosis copied", "failed, no generation started", "failed, held, stop not reported",
    "failed, no instance", "failed, backoff", "failed, lost its node", "failed, no counted report",
    "failed, report unknown", "failed, ready less than the settle time", "failed, not ready",
]
count = collections.Counter()
for line in open(sys.argv[1], encoding="utf-8"):
    said = line.rstrip("\n").split("\t", 1)[1].split(" ")
    ds, dues, idle = [], [], []
    for t in said:
        k, _, v = t.partition("=")
        vals = [unesc(x) for x in v.split(",")]
        if k == "d":
            ds.append(vals)
        elif k == "due":
            dues.append(vals)
        elif k == "idle":
            idle.append(vals[0])
    labels = []
    for why in idle:
        for pat, lab in [("is retired, and no outcome", "retired, nothing progressing"),
                         ("is retiring, and no outcome", "retiring, nothing progressing"),
                         ("nothing holds", "retiring, nothing holds it"),
                         ("is not a workload", "live, not a workload"),
                         ("has no outcome", "live, no outcome"),
                         ("a decided outcome never changes", "live, outcome decided")]:
            if pat in why:
                labels.append(lab)
    for d in ds:
        state, reason, why = d[2], d[3], d[5]
        if "the tombstone is written" in why:
            labels.append("retired, converged")
        elif "not retired within" in why:
            labels.append("retiring, failed, held by, cut at 700" if reason.endswith('..."') else "retiring, failed, held by")
        elif state == '"converged"' and ": held (" in why:
            labels.append("held, converged, none placed" if "none was placed" in why else "held, converged, instance stopped")
        elif state == '"converged"' and "the job finished" in why:
            labels.append("job done, converged")
        elif state == '"converged"' and ": ready for " in why:
            labels.append("ready for the settle time, converged")
        elif state == '"failed"':
            for pat, lab in [("error[", "failed, diagnosis copied"),
                             ("no generation of revision", "failed, no generation started"),
                             ("the workload is held", "failed, held, stop not reported"),
                             ("no instance placed", "failed, no instance"),
                             ("ended; waiting to restart", "failed, backoff"),
                             ("lost its node", "failed, lost its node"),
                             ("no counted report about", "failed, no counted report"),
                             ("no counted report since", "failed, report unknown"),
                             ("less than the settle time", "failed, ready less than the settle time"),
                             ("not ready (session", "failed, not ready")]:
                if pat in why:
                    labels.append(lab)
                    break
            if dues:
                labels.append("failed, a due time for the settle time kept")
    if not ds:
        forms = [d[3] for d in dues]
        if forms == ["entry"]:
            labels.append("retiring, waits for the deadline" if "its delete fails" in dues[0][4] else "waits for the deadline")
        elif forms == ["report", "entry"]:
            labels.append("waits for the settle time and the deadline")
        elif forms:
            labels.append("dues of another shape: " + ",".join(forms))
    if not labels:
        labels.append("an answer of another shape")
    count.update(set(labels))
reached = [b for b in BRANCHES if count[b]]
for b in BRANCHES:
    print(f"twin: {count[b]:5d}  {b}")
for b in sorted(set(count) - set(BRANCHES)):
    print(f"twin: {count[b]:5d}  {b} (not a branch listed)")
print(f"twin: branches reached: {len(reached)} of {len(BRANCHES)}" +
      ("" if len(reached) == len(BRANCHES) else "; not reached: " + "; ".join(b for b in BRANCHES if not count[b])))
PY

if cmp -s "$WORK/go.txt" "$WORK/rust.txt"; then
    rm -rf "$WORK"
    echo "TWIN SAME $n"
    exit 0
fi
paste -d '\n' "$WORK/go.txt" "$WORK/rust.txt" | paste - - | awk -F '\t' '$1 != $3 || $2 != $4' >"$WORK/differ.txt"
k=$(wc -l <"$WORK/differ.txt" | tr -d ' ')
echo "twin: $k of $n cases differ; the first five, each case's inputs, then Go's answer and Rust's:"
head -5 "$WORK/differ.txt" | awk -F '\t' '{ print "twin: " $1; print "twin:   go:   " $2; print "twin:   rust: " $4 }'
echo "twin: both files kept in $WORK"
echo "TWIN DIFFER $k of $n"
exit 1

#!/usr/bin/env bash
# The Rust build beside the Go build: same machine, same cases, same client (the goal's R4).
#
#   CARGO_TARGET_DIR=/a/folder/outside/the/tree scripts/measure.sh [flags]
#     --first-build DIR  the first build's module (default: experiments/first-build beside rewrite/)
#     --cases DIR        the conformance cases (default: experiments/conformance/cases)
#     --only go|rust     measure one build only
#     --warm             build in CARGO_TARGET_DIR and Go's own cache, not from clean; the build
#                        row then says "warm" and is not a build time from clean
#     --programs DIR     builds nothing: DIR holds ngd with its plain listener, and harness, built
#                        from its folder. Only the Rust build, and only what
#                        scripts/budget.sh takes: 2, 3 and 5, with a line `row ID VALUE` for each of its rows
#     --entries N        applies written before the kill -9 of the start row (default 5000)
#     --out FILE         append each figure to FILE as it is taken, so a cut loses nothing
#   GO names the go command (default: go on the PATH).
#
# Linux only (it reads /proc). Both servers listen on 127.0.0.1, ports 27900 to 27999, on a
# store on disk in a fresh folder, and are stopped by their process id. One client for both:
# the conformance runner (experiments/conformance) and scripts/harness, which speak only the
# HTTP API. Each figure is one run. For each build it takes:
#   1. every case on a fresh server, the one written to an ADR included (it fails on both):
#      pass count and wall time;
#   2. one small apply in sequence, 200 times: median and 90th percentile;
#   3. applies a second with 1, 8 and 32 clients, 10 s each, each client with its own token
#      and its own tenant;
#   4. one object read by name, 1,000 times, and a list of 1,000 objects, 20 times;
#   5. a start after kill -9 on a store written by --entries applies: from the exec to the
#      first 200 of GET /v1/status;
#   6. resident memory 1 s after the start of 2 to 4 and after the load of 3; the binary's size;
#   7. the build time and the lines of code of what does the same job on each side.
# Before each timed step it lists other processes that build or load the machine (cargo, rustc,
# go, ngstore, loadgen, ngd, nextgen) that are not its own, so a figure taken beside another job
# says so. It ends with the table, then MEASURE DONE, or MEASURE FAIL and why.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIRST="$ROOT/../experiments/first-build"
CASES="$ROOT/../experiments/conformance/cases"
ONLY=""
WARM=0
PROGRAMS=""
ENTRIES=5000
OUT=""

fail() {
    echo "measure: $1" >&2
    echo "MEASURE FAIL: $1"
    exit 1
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --first-build) [ "$#" -ge 2 ] || fail "--first-build needs a folder"; FIRST=$2; shift 2 ;;
        --cases) [ "$#" -ge 2 ] || fail "--cases needs a folder"; CASES=$2; shift 2 ;;
        --only) [ "$#" -ge 2 ] || fail "--only needs go or rust"; ONLY=$2; shift 2 ;;
        --warm) WARM=1; shift ;;
        --programs) [ "$#" -ge 2 ] || fail "--programs needs a folder"; PROGRAMS=$2 ONLY=rust; shift 2 ;;
        --entries) [ "$#" -ge 2 ] || fail "--entries needs a number"; ENTRIES=$2; shift 2 ;;
        --out) [ "$#" -ge 2 ] || fail "--out needs a file"; OUT=$2; shift 2 ;;
        *) fail "unknown argument: $1" ;;
    esac
done
case "$ONLY" in "" | go | rust) ;; *) fail "--only takes go or rust" ;; esac
case "$ENTRIES" in "" | *[!0-9]*) fail "--entries takes a whole number" ;; esac
[ -r /proc/self/status ] || fail "this script reads /proc: run it on Linux"
GO=${GO:-go}
needs=(python3 timeout curl)
[ -n "$PROGRAMS" ] || needs+=(cargo "$GO")
for tool in "${needs[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool not found"
done
if [ -z "$PROGRAMS" ]; then
    [ -n "${CARGO_TARGET_DIR:-}" ] || fail "CARGO_TARGET_DIR is not set: build output goes to a folder outside the tree"
    mkdir -p "$CARGO_TARGET_DIR" || fail "cannot make $CARGO_TARGET_DIR"
    TARGET=$(cd "$CARGO_TARGET_DIR" && pwd)
    case "$TARGET/" in "$ROOT"/*) fail "CARGO_TARGET_DIR is inside the tree: $TARGET" ;; esac
    [ -f "$FIRST/go.mod" ] || fail "no first build at $FIRST"
    FIRST=$(cd "$FIRST" && pwd)
    [ -d "$CASES" ] || fail "no cases at $CASES"
    CASES=$(cd "$CASES" && pwd)
    CONF=$(cd "$CASES/.." && pwd)
    [ -f "$CONF/tokens-first-build.sh" ] || fail "no tokens-first-build.sh beside the cases"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/measure.XXXXXX") || fail "cannot make a work folder"
RES=$WORK/results
: >"$RES"
PIDS=()
cleanup() {
    for p in ${PIDS[@]+"${PIDS[@]}"}; do
        kill -9 "$p" 2>/dev/null
    done
}
trap cleanup EXIT

# put KEY VALUE: one figure, kept for the table and appended to --out.
put() {
    printf '%s\t%s\n' "$1" "$2" >>"$RES"
    [ -z "$OUT" ] || printf '%s %s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$1" "$2" "$(others)" >>"$OUT"
    echo "measure: $1: $2"
}
# others: processes that build or load the machine and are not this script's.
others() {
    local mine=" $$ ${PIDS[*]-} "
    ps -eo pid=,comm=,args= 2>/dev/null | awk -v mine="$mine" '
        $2 ~ /^(cargo|rustc|go|ngstore|loadgen|ngd|nextgen|conformance|harness)$/ && index(mine, " " $1 " ") == 0 {
            printf "%s%s(%s)", sep, $2, $1; sep = " " }' | grep -v "^$" || true
}
beside() {
    local o
    o=$(others)
    [ -z "$o" ] || echo "measure: beside this step: $o" >&2
    printf '%s' "$o"
}
ms() { echo $(($(date +%s%N) / 1000000)); }
since() { awk -v a="$1" -v b="$(ms)" 'BEGIN { printf "%.1f", (b - a) / 1000 }'; }
# rss PID: resident size, and how much of it is the heap and how much mapped files.
rss() {
    awk '/^(VmRSS|RssAnon|RssFile|RssShmem):/ { v[$1] = $2 / 1024 }
        END { printf "%.1f MiB (heap and stacks %.1f, files %.1f, shared %.1f)", v["VmRSS:"], v["RssAnon:"], v["RssFile:"], v["RssShmem:"] }' \
        "/proc/$1/status" 2>/dev/null
}
free_port() {
    for p in $(seq 27900 27999); do
        [ "$p" = "${1:-}" ] && continue
        (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || { echo "$p"; return; }
    done
}

# row ID VALUE: a figure as scripts/budget.sh reads it.
row() { [ -z "$PROGRAMS" ] || printf 'row\t%s\t%s\n' "$1" "$2"; }

# --- Builds (row 7) and the client ---------------------------------------------------------
if [ -n "$PROGRAMS" ]; then
    install -m 755 "$PROGRAMS"/{ngd,harness} "$WORK/" || fail "no ngd and harness in $PROGRAMS"
    H=$WORK/harness
else
    echo "measure: the first build at $FIRST ($(git -C "$FIRST" rev-parse --short HEAD 2>/dev/null || echo "not a git checkout")), the rewrite at $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "not a git checkout")"
    echo "measure: machine: $(nproc) CPUs, $(awk '/MemTotal/ { printf "%.1f GiB", $2 / 1048576 }' /proc/meminfo), $(uname -sr)"
    (cd "$CONF" && "$GO" build -o "$WORK/conformance" .) || fail "go build of the runner"
    (cd "$ROOT/scripts/harness" && "$GO" build -o "$WORK/harness" .) || fail "go build of the harness"
    H=$WORK/harness

    if [ "$ONLY" != rust ]; then
        (cd "$FIRST" && "$GO" mod download) || fail "go mod download of the first build"
        o=$(beside)
        start=$(ms)
        if [ "$WARM" = 1 ]; then
            (cd "$FIRST" && "$GO" build -o "$WORK/nextgen" ./cmd/nextgen) || fail "go build of the first build"
            put go.build "$(since "$start") s, warm (Go's own cache)${o:+; beside $o}"
        else
            (cd "$FIRST" && GOCACHE=$WORK/gocache "$GO" build -o "$WORK/nextgen" ./cmd/nextgen) || fail "go build of the first build"
            put go.build "$(since "$start") s from clean (an empty build cache; modules downloaded before)${o:+; beside $o}"
            rm -rf "$WORK/gocache"
        fi
    fi
    if [ "$ONLY" != go ]; then
        o=$(beside)
        start=$(ms)
        if [ "$WARM" = 1 ]; then
            (cd "$ROOT" && cargo build -q --release --locked -p ng-server --features plain-listener) || fail "cargo build of ngd"
            cp "$TARGET/release/ngd" "$WORK/ngd"
            put rust.build "$(since "$start") s, warm ($TARGET)${o:+; beside $o}"
        else
            (cd "$ROOT" && CARGO_TARGET_DIR=$WORK/clean-target cargo build -q --release --locked -p ng-server --features plain-listener) ||
                fail "cargo build of ngd"
            cp "$WORK/clean-target/release/ngd" "$WORK/ngd"
            put rust.build "$(since "$start") s from clean (an empty target folder; crates downloaded before)${o:+; beside $o}"
            rm -rf "$WORK/clean-target"
        fi
    fi
    for b in nextgen ngd; do
        [ -x "$WORK/$b" ] || continue
        k=go
        [ "$b" = ngd ] && k=rust
        size=$(stat -c %s "$WORK/$b")
        stripped=""
        if command -v strip >/dev/null 2>&1; then
            cp "$WORK/$b" "$WORK/$b.stripped" && strip "$WORK/$b.stripped" 2>/dev/null &&
                stripped=", $(awk -v s="$(stat -c %s "$WORK/$b.stripped")" 'BEGIN { printf "%.1f", s / 1048576 }') MiB stripped"
            rm -f "$WORK/$b.stripped"
        fi
        put "$k.binary" "$(awk -v s="$size" 'BEGIN { printf "%.1f", s / 1048576 }') MiB as built$stripped"
    done

    # Lines of code: lines that are not blank and not only a comment, tests left out (Go's
    # _test.go files; Rust's tests/ folders and everything from a `#[cfg(test)]` at the start of
    # a line to the end of its file).
    python3 -I - "$FIRST" "$ROOT" "$RES" <<'PY'
import os, sys
first, root, res = sys.argv[1:4]
def count(base, paths, ext, skip=()):
    n = 0
    for p in paths:
        top = os.path.join(base, p)
        files = [top] if os.path.isfile(top) else [os.path.join(d, f) for d, _, fs in os.walk(top) for f in fs]
        for f in files:
            if not f.endswith(ext) or f.endswith("_test.go") or "/tests/" in f or "/target/" in f:
                continue
            if any(os.path.relpath(f, base).startswith(k) for k in skip):
                continue
            for line in open(f, encoding="utf-8", errors="replace"):
                if ext == ".rs" and line.startswith("#[cfg(test)]"):
                    break
                s = line.strip()
                if s and not s.startswith("//"):
                    n += 1
    return n
# The same job: a store member on disk with its log and its database, admission, the
# authorization of tokens and the scoped reads, the kinds, and the HTTP API with its server.
# The Go packages also hold features the Rust build has not got; the narrower count leaves
# out the files that are only those, and the store's own check (as ng-storecheck is left out).
go_same = ["internal/store", "internal/admission", "internal/authz", "internal/kinds", "internal/entry",
           "internal/rev", "internal/ident", "internal/api", "cmd/nextgen/server.go"]
go_not = ["internal/store/conformance/", "internal/api/client.go", "internal/api/backups.go",
          "internal/api/logs.go", "internal/api/nodes.go", "internal/api/signin.go",
          "internal/api/volumes.go", "internal/api/whatif.go", "internal/admission/routes.go",
          "internal/admission/signin.go", "internal/admission/backups.go", "internal/admission/files.go"]
rust_same = ["crates/ng-model", "crates/ng-storeapi", "crates/ng-seglog", "crates/ng-sqlstate",
             "crates/ng-member", "crates/ng-kinds", "crates/ng-authz", "crates/ng-admission",
             "crates/ng-api", "crates/ng-server"]
with open(res, "a") as out:
    out.write("go.lines\t%d in %s; %d of them without %s; %d in the whole first build\n" % (
        count(first, go_same, ".go"), " ".join(go_same), count(first, go_same, ".go", go_not),
        " ".join(go_not), count(first, ["."], ".go")))
    out.write("rust.lines\t%d in %s; %d in the whole workspace\n" % (
        count(root, rust_same, ".rs"), " ".join(c.split("/")[1] for c in rust_same), count(root, ["crates"], ".rs")))
PY
    grep -E '^(go|rust)\.lines' "$RES" | sed 's/^/measure: /; s/\t/: /'
fi

# --- Servers -------------------------------------------------------------------------------
# serve KIND DIR [CLIENTS]: makes a token file with the root token (its person "conformance",
# as the cases expect) and CLIENTS more, and starts the server on a store in DIR with harness
# start. Sets PORT, PID, TOKEN_FILE, TOKENS32, TOKCMD, READY_MS.
serve() {
    local kind=$1 dir=$2 clients=${3:-0}
    mkdir -p "$dir/cp"
    PORT=$(free_port)
    [ -n "$PORT" ] || fail "no free port from 27900 to 27999"
    TOKENS32=$dir/tokens32
    : >"$TOKENS32"
    if [ "$kind" = go ]; then
        TOKFILE=$dir/tokens
        "$WORK/nextgen" token add --file "$TOKFILE" --person conformance --role admin --expires never | tail -1 >"$dir/token" ||
            fail "nextgen token add"
        for k in $(seq 1 "$clients"); do
            "$WORK/nextgen" token add --file "$TOKFILE" --person "client$k" --role admin --expires never | tail -1 >>"$TOKENS32" ||
                fail "nextgen token add"
        done
        TOKCMD=$CONF/tokens-first-build.sh
        FORM=(-first-build)
        SERVER=("$WORK/nextgen" server --dir "$dir/cp" --listen "127.0.0.1:$PORT" --tokens "$TOKFILE" --secret-key "$dir/secrets.key")
    else
        TOKFILE=$dir/tokens
        : >"$TOKFILE"
        chmod 600 "$TOKFILE"
        "$WORK/ngd" token add "$TOKFILE" conformance admin root never | tail -1 >"$dir/token" || fail "ngd token add"
        for k in $(seq 1 "$clients"); do
            "$WORK/ngd" token add "$TOKFILE" "client$k" admin root never | tail -1 >>"$TOKENS32" || fail "ngd token add"
        done
        cat >"$dir/tokens.sh" <<TOK
#!/usr/bin/env bash
op=\$1; shift
exec "$WORK/ngd" token "\$op" "$TOKFILE" "\$@"
TOK
        chmod +x "$dir/tokens.sh"
        TOKCMD=$dir/tokens.sh
        FORM=()
        (umask 077 && od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$dir/root-key")
        SERVER=("$WORK/ngd" --store "$dir/store" --root-key "$dir/root-key" --listen "127.0.0.1:$PORT" --tokens "$TOKFILE" --plain)
    fi
    TOKEN_FILE=$dir/token
    [ -s "$TOKEN_FILE" ] || fail "$kind: no root token"
    up "$dir"
}
# up DIR: starts SERVER on PORT and waits for its first good answer.
up() {
    local line
    line=$("$H" start -addr "http://127.0.0.1:$PORT" -token-file "$TOKEN_FILE" -out "$1/server.out" -err "$1/server.err" -- "${SERVER[@]}") ||
        fail "the server did not start: $(tail -3 "$1/server.err")"
    PID=$(echo "$line" | sed -n 's/^start: pid \([0-9]*\),.*/\1/p')
    READY_MS=$(echo "$line" | sed -n 's/.*first good answer \([0-9.]*\) ms.*/\1/p')
    [ -n "$PID" ] || fail "no process id from: $line"
    PIDS+=("$PID")
}
# down SIG: stops PID with SIG and waits until it has gone (SIGKILL after 15 s).
down() {
    kill "-$1" "$PID" 2>/dev/null
    for _ in $(seq 1 150); do
        kill -0 "$PID" 2>/dev/null || return 0
        sleep 0.1
    done
    kill -9 "$PID" 2>/dev/null
    sleep 0.2
}
last() {
    curl -s -H "Authorization: Bearer $(cat "$TOKEN_FILE")" "http://127.0.0.1:$PORT/v1/status" |
        python3 -I -c '
import json, sys
v = str(next((f["value"] for f in json.load(sys.stdin) if f["name"] == "last"), "?"))
print(v.split(".")[-1])  # ngd shows the index as generation.index' 2>/dev/null || echo "?"
}

measure_one() {
    local kind=$1 dir line o
    # Row 1: every case, on a fresh server.
    if [ -z "$PROGRAMS" ]; then
        dir=$WORK/$kind-cases
        serve "$kind" "$dir"
        o=$(beside)
        start=$(ms)
        NEXTGEN=$WORK/nextgen NEXTGEN_TOKENS=$dir/tokens "$WORK/conformance" -addr "http://127.0.0.1:$PORT" \
            -token-file "$TOKEN_FILE" -token-cmd "$TOKCMD" "${FORM[@]}" "$CASES"/*.json >"$dir/run.out" 2>&1
        took=$(since "$start")
        line=$(grep -E '^conformance: [0-9]+ of [0-9]+ cases pass' "$dir/run.out" | tail -1)
        put "$kind.cases" "${line#conformance: } in $took s, of which the runner's own waiting is at least 74 s; the store holds $(last) entries after${o:+; beside $o}"
        grep '^FAIL' "$dir/run.out" | head -5 | sed "s/^/measure: $kind: /"
        down TERM
    fi

    # Rows 2, 3, 4 and 6, on one fresh server.
    dir=$WORK/$kind-load
    serve "$kind" "$dir" 32
    put "$kind.start.fresh" "first good answer $READY_MS ms after the exec, on an empty store"
    row s1.empty "$READY_MS"
    sleep 1
    put "$kind.rss.idle" "$(rss "$PID") 1 s after the start"
    o=$(beside)
    line=$("$H" apply-time -addr "http://127.0.0.1:$PORT" -token-file "$TOKEN_FILE" -n 200) || fail "$kind: apply-time"
    put "$kind.apply" "${line#apply-time: }${o:+; beside $o}"
    row a1 "$(sed 's/.*: median \([0-9.]*\) ms.*/\1/' <<<"$line")"
    for c in 1 8 32; do
        o=$(beside)
        before=$(last)
        line=$("$H" apply-load -addr "http://127.0.0.1:$PORT" -token-file "$TOKEN_FILE" -tokens "$TOKENS32" -clients "$c" -seconds 10) ||
            fail "$kind: apply-load $c"
        put "$kind.load.$c" "${line#apply-load: }; entries $before to $(last)${o:+; beside $o}"
        [ "$c" != 1 ] || row a2 "$(sed 's/.* applies, \([0-9.]*\) a second.*/\1/' <<<"$line")"
    done
    put "$kind.rss.load" "$(rss "$PID") after the load"
    o=$(beside)
    line=$("$H" read-time -addr "http://127.0.0.1:$PORT" -token-file "$TOKEN_FILE" -objects 1000 -n 1000 -lists 20) ||
        fail "$kind: read-time"
    put "$kind.read" "${line#read-time: }${o:+; beside $o}"
    put "$kind.rss.end" "$(rss "$PID") after the reads"
    down TERM

    # Row 5: a start after kill -9 on a store written by ENTRIES applies.
    dir=$WORK/$kind-start
    serve "$kind" "$dir" 8
    line=$("$H" apply-load -addr "http://127.0.0.1:$PORT" -token-file "$TOKEN_FILE" -tokens "$TOKENS32" -clients 8 -count "$ENTRIES" -seconds 3600) ||
        fail "$kind: the writes before the kill"
    n=$(last)
    down KILL
    o=$(beside)
    up "$dir"
    put "$kind.start.kill" "first good answer $READY_MS ms after the exec, after kill -9 with $n entries (written by: ${line#apply-load: }); $(last) entries after the start${o:+; beside $o}"
    row s1.kill "$READY_MS"
    put "$kind.rss.started" "$(rss "$PID") just after that start"
    du -sh "$dir" | awk -v k="$kind" '{ print "measure: " k ": the store folder is " $1 }'
    down TERM
}

[ "$ONLY" = rust ] || measure_one go
[ "$ONLY" = go ] || measure_one rust

# --- The table -----------------------------------------------------------------------------
python3 -I - "$RES" <<'PY'
import sys
r = {}
for line in open(sys.argv[1], encoding="utf-8"):
    k, _, v = line.rstrip("\n").partition("\t")
    r[k] = v
rows = [("1. Every case", "cases"), ("2. One apply, 200 in sequence", "apply"),
        ("3. Applies, 1 client, 10 s", "load.1"), ("3. Applies, 8 clients, 10 s", "load.8"),
        ("3. Applies, 32 clients, 10 s", "load.32"), ("4. Reads", "read"),
        ("5. Start after kill -9", "start.kill"), ("   Start on an empty store", "start.fresh"),
        ("6. Resident, 1 s after start", "rss.idle"), ("6. Resident, after the load", "rss.load"),
        ("6. Resident, after the reads", "rss.end"), ("6. Resident, after the start of 5", "rss.started"),
        ("6. Binary", "binary"), ("7. Build", "build"), ("7. Lines of code", "lines")]
print()
print("Each figure is one run on this machine. Go is the first build, Rust is ngd --store DIR, a test build on its plain listener.")
for title, key in rows:
    print(f"\n{title}")
    for side in ("go", "rust"):
        v = r.get(f"{side}.{key}")
        if v is not None:
            print(f"  {side:4} {v}")
PY
rm -rf "$WORK"
echo "MEASURE DONE"

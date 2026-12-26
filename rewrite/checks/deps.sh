#!/usr/bin/env bash
# Holds the crate boundaries of FOUNDATION.md and of PLAN.md, section 1, "Crates".
#
# From `cargo metadata` and the root Cargo.toml, for every direct edge, normal, build and test:
#   - edges between workspace crates are an allow table: an edge not in it fails, and so does a
#     crate the table does not list, or one it lists that is missing;
#   - external crates are free for any crate, if the root `[workspace.dependencies]` declares
#     them and the crate names them at that version, but for those that one crate alone may name
#     and those a crate may never name (the tables below).
#
# From `cargo tree`, for the two programs that run as root, over their whole trees on amd64 and
# arm64, each resolved alone as it is built to ship:
#   - ng-agent's holds none of the crates in NOT_IN_AGENT;
#   - checks/root-crates.txt lists every external crate in both, with its version. A list that
#     differs from the trees fails: a new crate that runs as root is a line in a diff.
#
# From the source: `unsafe` is forbidden at the root of every crate but ng-seglog and
# ng-sqlstate; and ng-decide has `#![no_std]`, no `extern crate` other than
# `extern crate alloc;`, no `static` and no `unsafe`.
#
# Usage: checks/deps.sh   (no arguments; needs cargo and python3 3.11 or later)
set -uo pipefail

if [ "$#" -ne 0 ]; then
    echo "deps.sh: unknown argument: $1 (it takes none)" >&2
    echo "DEPS FAIL"
    exit 2
fi
for tool in cargo python3; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "deps.sh: $tool not found" >&2
        echo "DEPS FAIL"
        exit 2
    fi
done

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK=$(mktemp -d)
META=$WORK/metadata
trap 'rm -rf "$WORK"' EXIT

if ! cargo metadata --format-version 1 --no-deps --locked --manifest-path "$ROOT/Cargo.toml" >"$META"; then
    echo "deps.sh: cargo metadata failed" >&2
    echo "DEPS FAIL"
    exit 1
fi

for program in ng-agent ng-super; do
    for arch in x86_64 aarch64; do
        if ! cargo tree --locked --manifest-path "$ROOT/Cargo.toml" -p "$program" -e normal \
            --target "$arch-unknown-linux-gnu" --prefix none --no-dedupe -f '{p}' >"$WORK/$program.$arch"; then
            echo "deps.sh: cargo tree failed for $program on $arch" >&2
            echo "DEPS FAIL"
            exit 1
        fi
    done
done

python3 -I - "$META" "$ROOT" "$WORK" <<'PY'
import fnmatch, json, os, re, sys, tomllib

# Track C's crates other than ng-server.
TRACK_C = {"ng-memstore", "ng-storecheck", "ng-kinds", "ng-authz", "ng-admission", "ng-api",
           "ng-decide"}
# Edges between workspace crates: dependencies, not test dependencies.
ALLOWED = {
    "ng-model":      set(),
    "ng-storeapi":   {"ng-model"},
    "ng-seglog":     set(),
    "ng-sqlstate":   {"ng-model", "ng-storeapi"},
    "ng-member":     {"ng-model", "ng-storeapi", "ng-seglog", "ng-sqlstate"},
    "ng-storebin":   {"ng-model", "ng-storeapi", "ng-member"},
    "ng-memstore":   {"ng-model", "ng-storeapi"},
    "ng-storecheck": {"ng-model", "ng-storeapi"},
    "ng-kinds":      {"ng-model"},
    "ng-authz":      {"ng-model", "ng-storeapi", "ng-kinds"},
    # The sets that are backed up together are worked out by one function, for a run and for a plan.
    "ng-admission":  {"ng-model", "ng-storeapi", "ng-kinds", "ng-authz", "ng-decide"},
    # ng-api calls the crate that owns an area, and hands on its ng-apitypes values.
    "ng-api":        {"ng-model", "ng-kinds", "ng-authz", "ng-admission", "ng-apitypes",
                      "ng-session", "ng-secrets", "ng-outside", "ng-view"},
    "ng-decide":     set(),
    "ng-server":     TRACK_C | {"ng-model", "ng-storeapi", "ng-member", "ng-crypto", "ng-control",
                      "ng-session", "ng-secrets", "ng-outside", "ng-view", "ng-nodeproto"},
    "ng-nodeproto":  {"ng-model"},
    "ng-apitypes":   {"ng-model"},
    "ng-crypto":     set(),
    "ng-control":    {"ng-model", "ng-storeapi", "ng-kinds", "ng-admission", "ng-decide", "ng-nodeproto"},
    "ng-session":    {"ng-model", "ng-kinds", "ng-control", "ng-secrets", "ng-nodeproto", "ng-crypto"},
    "ng-secrets":    {"ng-model", "ng-kinds", "ng-admission", "ng-control", "ng-crypto", "ng-apitypes"},
    "ng-outside":    {"ng-model", "ng-kinds", "ng-control", "ng-decide", "ng-secrets", "ng-nodeproto", "ng-crypto", "ng-apitypes"},
    "ng-view":       {"ng-model", "ng-kinds", "ng-authz", "ng-control", "ng-decide", "ng-nodeproto", "ng-apitypes"},
    "ng-agent":      {"ng-model", "ng-nodeproto", "ng-crypto", "ng-sandbox", "ng-nodenet", "ng-volume", "ng-confine"},
    "ng-sandbox":    {"ng-model", "ng-nodeproto"},
    "ng-nodenet":    {"ng-model", "ng-nodeproto"},
    "ng-volume":     {"ng-model", "ng-nodeproto"},
    "ng-super":      set(),
    "ng-confine":    set(),
    "ng-fetch":      {"ng-model", "ng-nodeproto", "ng-crypto", "ng-confine"},
    "ng-edge":       {"ng-model", "ng-nodeproto", "ng-crypto", "ng-confine"},
    "ng-author":     {"ng-apitypes"},
    "ng-install":    {"ng-model", "ng-apitypes", "ng-crypto", "ng-nodeproto"},
    "ng-cli":        {"ng-apitypes", "ng-crypto", "ng-author", "ng-install"},
    "ng-fakenode":   {"ng-model", "ng-nodeproto", "ng-crypto"},
}
# Test dependencies beyond the table: each store runs the store's checks in its own tests, and
# ngd's tests hold the API's types to its answers, the seed's version to the applier's, and
# admission's limits to what one message to a node holds. The runtime and a node's set are tried
# over the store in memory. The fetcher's tests hold which host it asks to which images a login is
# given for.
DEV_ALSO = {
    "ng-member":   {"ng-storecheck"},
    "ng-memstore": {"ng-storecheck"},
    "ng-server":   {"ng-apitypes", "ng-sqlstate"},
    "ng-control":  {"ng-authz", "ng-memstore"},
    "ng-session":  {"ng-admission", "ng-authz", "ng-memstore"},
    "ng-fetch":    {"ng-kinds"},
}
# ng-api never names these directly, so a handler cannot name an unscoped read.
API_NEVER = {"ng-storeapi", "ng-memstore", "ng-member", "ng-sqlstate", "ng-seglog",
             "ng-storecheck", "ng-storebin"}
ONLY_NAMED_BY = {
    "openraft": "ng-member", "rusqlite": "ng-sqlstate",
    "rustls": "ng-crypto", "tokio-rustls": "ng-crypto", "rustls-webpki": "ng-crypto",
    "aws-lc-rs": "ng-crypto", "rcgen": "ng-crypto",
    "oci-client": "ng-fetch", "tar": "ng-fetch", "instant-acme": "ng-outside",
    "rquickjs": "ng-author", "swc_ts_fast_strip": "ng-author",
    "swc_common": "ng-author", "swc_ecma_parser": "ng-author", "close_fds": "ng-author",
}
# The node's resolver reads DNS messages, and ng-outside sends them to the servers of a domain.
NAMED_BY_TWO = {"hickory-proto": {"ng-edge", "ng-outside"}}
BANNED = {"ng-seglog": {"tokio", "openraft", "rusqlite"}}
# What a program that runs as root never links: servers, databases, script engines, parsers of
# what others wrote, and an async runtime (the agent is threads and `poll`).
NOT_IN_AGENT = ["axum", "hyper", "openraft", "rusqlite", "oci-client", "hickory-*", "rquickjs",
                "swc_*", "tar", "tokio"]
MAY_BE_UNSAFE = {"ng-seglog", "ng-sqlstate"}

meta = json.load(open(sys.argv[1]))
ROOT, WORK = sys.argv[2], sys.argv[3]
root = tomllib.load(open(os.path.join(ROOT, "Cargo.toml"), "rb"))
members = set(meta["workspace_members"])
pkgs = [p for p in meta["packages"] if p["id"] in members]
names = {p["name"] for p in pkgs}
fails = []

# The external crates the root declares, with the requirement cargo reports for each.
declared = {}
for dep, spec in root.get("workspace", {}).get("dependencies", {}).items():
    if isinstance(spec, dict) and "path" in spec:
        continue
    req = spec if isinstance(spec, str) else spec.get("version", "")
    declared[dep] = req if req[:1] in "=<>~^*" else "^" + req

for n in sorted(names - ALLOWED.keys()):
    fails.append(f"{n}: a workspace crate the plan's table does not list")
for n in sorted(ALLOWED.keys() - names):
    fails.append(f"{n}: listed in the plan's table and missing from the workspace")

for p in sorted(pkgs, key=lambda p: p["name"]):
    src = p["name"]
    for d in p["dependencies"]:
        dep, kind = d["name"], d["kind"] or "normal"
        edge = f"{src} -> {dep} ({kind})"
        if dep in ONLY_NAMED_BY and src != ONLY_NAMED_BY[dep]:
            fails.append(f"{edge}: only {ONLY_NAMED_BY[dep]} may name {dep}")
        elif src not in NAMED_BY_TWO.get(dep, {src}):
            fails.append(f"{edge}: only {' and '.join(sorted(NAMED_BY_TWO[dep]))} may name {dep}")
        elif src == "ng-super" and dep != "rustix":
            fails.append(f"{edge}: ng-super may name rustix and nothing else")
        elif src == "ng-decide":
            fails.append(f"{edge}: ng-decide may depend on nothing")
        elif dep in BANNED.get(src, set()):
            fails.append(f"{edge}: {src} may not name {dep}")
        elif src == "ng-api" and dep in API_NEVER:
            fails.append(f"{edge}: ng-api may not depend on ng-storeapi or a store crate")
        elif dep in names:
            if dep in ALLOWED.get(src, set()):
                pass
            elif kind == "dev" and dep in DEV_ALSO.get(src, set()):
                pass
            else:
                fails.append(f"{edge}: an edge between workspace crates the table does not allow")
        elif dep not in declared:
            fails.append(f"{edge}: not declared in the root [workspace.dependencies]; adding one is a request in a hand-back")
        elif d["req"] != declared[dep]:
            fails.append(f"{edge}: named at {d['req']}, the root declares {declared[dep]}; name it with `workspace = true`")

# The programs that run as root: every external crate in their trees, against the list.
found = set()
for program in ("ng-agent", "ng-super"):
    for arch in ("x86_64", "aarch64"):
        for line in open(os.path.join(WORK, f"{program}.{arch}")):
            crate, version = line.split()[:2]
            if crate not in names:
                found.add(f"{program} {crate} {version.removeprefix('v')}")
for line in sorted(found):
    program, crate, _ = line.split()
    if program == "ng-agent" and any(fnmatch.fnmatch(crate, ban) for ban in NOT_IN_AGENT):
        fails.append(f"ng-agent's tree holds {crate}, which may not run as root there (`cargo tree -p ng-agent -e normal -i {crate}` says why)")
listed = {line.strip() for line in open(os.path.join(ROOT, "checks", "root-crates.txt"))}
listed = {line for line in listed if line and not line.startswith("#")}
for line in sorted(found - listed):
    fails.append(f"checks/root-crates.txt lacks a crate that runs as root: {line}")
for line in sorted(listed - found):
    fails.append(f"checks/root-crates.txt lists what no root program holds: {line}")

# `unsafe` is forbidden at the root of every library and program, but for the two crates.
for p in pkgs:
    if p["name"] in MAY_BE_UNSAFE:
        continue
    for t in p["targets"]:
        if {"lib", "bin", "proc-macro"} & set(t["kind"]):
            lines = {l.strip() for l in open(t["src_path"], encoding="utf-8")}
            if "#![forbid(unsafe_code)]" not in lines:
                fails.append(f"{p['name']}: no `#![forbid(unsafe_code)]` in {os.path.relpath(t['src_path'], ROOT)}")

# ng-decide's source: the holes the core spike named, and the attribute that keeps std out.
decide = [p for p in pkgs if p["name"] == "ng-decide"]
if decide:
    base = os.path.dirname(decide[0]["manifest_path"])
    holes = [
        (re.compile(r"(?<!')\bstatic\b"), "static"),
        (re.compile(r"\bunsafe\b"), "unsafe"),
    ]
    extern = re.compile(r"\bextern\s+crate\b")
    no_std = False
    for dirpath, _, files in os.walk(base):
        if os.path.basename(dirpath) == "target":
            continue
        for f in sorted(files):
            if not f.endswith(".rs"):
                continue
            path = os.path.join(dirpath, f)
            rel = os.path.relpath(path, base)
            for i, line in enumerate(open(path, encoding="utf-8"), 1):
                code = line.split("//", 1)[0]
                if rel == os.path.join("src", "lib.rs") and code.strip() == "#![no_std]":
                    no_std = True
                if extern.search(code) and code.strip() != "extern crate alloc;":
                    fails.append(f"ng-decide {rel}:{i}: `extern crate` other than `extern crate alloc;` in ng-decide's source")
                for rx, what in holes:
                    if rx.search(code):
                        fails.append(f"ng-decide {rel}:{i}: `{what}` in ng-decide's source")
    if not no_std:
        fails.append("ng-decide src/lib.rs: no `#![no_std]` line")

for f in fails:
    print(f"deps: {f}")
edges = sum(len(p["dependencies"]) for p in pkgs)
print(f"deps: {len(pkgs)} crates, {edges} edges, {len(found)} crates that run as root, {len(fails)} failures")
sys.exit(1 if fails else 0)
PY
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "DEPS PASS"
else
    echo "DEPS FAIL"
fi
exit "$rc"

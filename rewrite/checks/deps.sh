#!/usr/bin/env bash
# Holds the crate boundaries of PLAN.md, section "The crates", from `cargo metadata` and the
# root Cargo.toml.
#
# Edges between workspace crates are an allow table: an edge not in it fails. External crates
# are free for any crate, if the root `[workspace.dependencies]` declares them and the crate
# names them at that version, with these bans: only ng-member names openraft; only
# ng-sqlstate names rusqlite; ng-decide has no dependency at all; ng-seglog names no tokio,
# openraft or rusqlite. Also fails on a workspace crate the table does not list (or one it
# lists that is missing), and, in ng-decide's source, on `extern crate` other than
# `extern crate alloc;`, on `static`, on `unsafe` and on a missing `#![no_std]`.
# Normal, build and dev dependencies all count.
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
META=$(mktemp)
trap 'rm -f "$META"' EXIT

if ! cargo metadata --format-version 1 --no-deps --locked --manifest-path "$ROOT/Cargo.toml" >"$META"; then
    echo "deps.sh: cargo metadata failed" >&2
    echo "DEPS FAIL"
    exit 1
fi

python3 -I - "$META" "$ROOT/Cargo.toml" <<'PY'
import json, os, re, sys, tomllib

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
    "ng-admission":  {"ng-model", "ng-storeapi", "ng-kinds", "ng-authz"},
    "ng-api":        {"ng-model", "ng-kinds", "ng-authz", "ng-admission"},
    "ng-decide":     set(),
    "ng-server":     TRACK_C | {"ng-model", "ng-storeapi", "ng-member"},
}
# Test dependencies beyond the table: PLAN.md, "Track S calls it [ng-storecheck] against the
# real store from its own tests", and a check either store fails is fixed in that store.
DEV_ALSO = {
    "ng-member":   {"ng-storecheck"},
    "ng-memstore": {"ng-storecheck"},
}
# ng-api never names these directly, so a handler cannot name an unscoped read.
API_NEVER = {"ng-storeapi", "ng-memstore", "ng-member", "ng-sqlstate", "ng-seglog",
             "ng-storecheck", "ng-storebin"}
ONLY_NAMED_BY = {"openraft": "ng-member", "rusqlite": "ng-sqlstate"}
BANNED = {"ng-seglog": {"tokio", "openraft", "rusqlite"}}

meta = json.load(open(sys.argv[1]))
root = tomllib.load(open(sys.argv[2], "rb"))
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
print(f"deps: {len(pkgs)} crates, {edges} edges checked, {len(fails)} failures")
sys.exit(1 if fails else 0)
PY
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "DEPS PASS"
else
    echo "DEPS FAIL"
fi
exit "$rc"

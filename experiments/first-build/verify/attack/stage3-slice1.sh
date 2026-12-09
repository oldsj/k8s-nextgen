#!/usr/bin/env bash
# Stage 3, slice 1 attacks: a store survives a newer release (plans/stage3.md, "Verifiers").
# Each case prints HELD or DEFEATED.
#   1. A crash at every crash point during a release's first start on an older store, then a
#      restart that trusts state.db (--db-check off) and one that rebuilds it from the log.
#      The release (BX) makes every compatible change at once: a new kind, a defaulted field
#      inserted mid-list, an index added, an index dropped, a diagnosis added and one
#      reworded, and a new controller's actor. DEFEATED if any restart's database differs from
#      the uncrashed one (cluster version, kind revisions, columns and their defaults,
#      indexes, actors, objects as `get` prints them).
#   2. A release that adds a field to the kind that describes kinds (KK), alone and with a
#      new kind (KKN). DEFEATED if the plan is accepted and a write then fails to apply: the
#      finalize entry (KKN) or a tenant's kind declaration afterwards (KK).
#   3. A release with one compatible change and six refused ones (R). DEFEATED if the store's
#      entries, last entry or database change, or A cannot open it afterwards.
#
# Everything runs on loopback as ordinary processes, in a fresh temporary directory. Needs
# python3 (with sqlite3) and the source tree.
#
#   verify/attack/stage3-slice1.sh            (CASES="1 2 3" by default)
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
EX=$ROOT/examples/stage1
KD=$ROOT/internal/kinds
REL=$ROOT/internal/release/release.go
TMPROOT=${TMPDIR:-/tmp}
W=$(mktemp -d "${TMPROOT%/}/s3s1.XXXXXX")
CASES=${CASES:-"1 2 3"}
PID=""
say() { printf '%s\n' "$*"; }
cleanup() { if [ -n "$PID" ]; then kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; fi; }
trap cleanup EXIT
fail() { say "ERROR: $* (work directory kept: $W)" >&2; cleanup; exit 2; }
wants() { case " $CASES " in *" $1 "*) return 0 ;; esac; return 1; }

# Overlays, as scripts/stage3.sh step 1 builds its binaries.
OV=$W/ov
mkdir -p "$OV" "$W/bin"
# The overlay is one release above this tree's (release 2 when written; 3 since typed
# references, slice 2).
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$REL")
RB=$((RA + 1))
sed "s/^const Version = $RA\$/const Version = $RB/" "$REL" >"$OV/release3.go"
cat >"$OV/helpers.go" <<'EOF'
package kinds

import (
	"bytes"
	"encoding/json"
)

func vEditDef(kind string, edit func(map[string]any)) {
	for i := range seedKinds {
		if seedKinds[i].name != kind {
			continue
		}
		d := json.NewDecoder(bytes.NewReader([]byte(seedKinds[i].def)))
		d.UseNumber()
		var def map[string]any
		if err := d.Decode(&def); err != nil {
			panic(err)
		}
		edit(def)
		b, _ := json.Marshal(def)
		seedKinds[i].def = string(b)
		return
	}
	panic("overlay: no seed kind " + kind)
}
func vEdit(kind string, edit func([]any) []any) {
	vEditDef(kind, func(def map[string]any) { def["fields"] = edit(def["fields"].([]any)) })
}
func vField(fs []any, name string) map[string]any {
	for _, f := range fs {
		if m := f.(map[string]any); m["name"] == name {
			return m
		}
	}
	panic("overlay: no field " + name)
}
func vInsert(fs []any, after, field string) []any {
	var f any
	if err := json.Unmarshal([]byte(field), &f); err != nil {
		panic(err)
	}
	for i, x := range fs {
		if x.(map[string]any)["name"] == after {
			return append(fs[:i+1:i+1], append([]any{f}, fs[i+1:]...)...)
		}
	}
	panic("overlay: no field " + after)
}
func vRemove(fs []any, name string) []any {
	for i, x := range fs {
		if x.(map[string]any)["name"] == name {
			return append(fs[:i:i], fs[i+1:]...)
		}
	}
	panic("overlay: no field " + name)
}
func vNewKind() {
	seedKinds = append(seedKinds, struct{ name, def string }{"release_note",
		`{"class":"declared","converges":"commit","fields":[{"name":"note","type":{"base":"string","max_len":200},"default":"","effect":"live"}]}`})
}
EOF
cat >"$OV/seed_bx.go" <<'EOF'
package kinds

func init() {
	vEdit("domain", func(fs []any) []any {
		return vInsert(fs, "records_credential", `{"name":"keep_records","type":{"base":"list","elem":{"base":"string","max_len":300}},"default":[],"effect":"live"}`)
	})
	vEdit("workload", func(fs []any) []any { vField(fs, "image")["indexed"] = true; return fs })
	vEdit("route", func(fs []any) []any { delete(vField(fs, "host"), "indexed"); return fs })
	vEditDef("workload", func(def map[string]any) {
		ds := def["diagnoses"].([]any)
		ds[0].(map[string]any)["help"] = "reworded: check the image's name and tag"
		def["diagnoses"] = append(ds, map[string]any{"code": "R0199", "title": "an added diagnosis",
			"facts":   []any{map[string]any{"name": "workload", "type": map[string]any{"base": "string"}, "required": true}},
			"message": "{workload}: added", "help": "none"})
	})
	vNewKind()
	Controllers = append(Controllers, "notes")
}
EOF
cat >"$OV/seed_r.go" <<'EOF'
package kinds

func init() {
	vEdit("domain", func(fs []any) []any {
		return vInsert(fs, "records_credential", `{"name":"keep_records","type":{"base":"list","elem":{"base":"string","max_len":300}},"default":[],"effect":"live"}`)
	})
	vNewKind()
	vEdit("workload", func(fs []any) []any { vField(fs, "stop_grace")["default"] = "20s"; return fs })
	vEdit("tenant", func(fs []any) []any { vField(fs, "description")["type"] = map[string]any{"base": "int"}; return fs })
	vEdit("secret", func(fs []any) []any { return vRemove(fs, "provider") })
	vEdit("volume", func(fs []any) []any {
		vField(fs, "class")["type"] = map[string]any{"base": "enum", "values": []any{"portable", "pinned"}}
		return vInsert(fs, "replacements", `{"name":"owner","type":{"base":"string","max_len":63},"required":true,"effect":"live"}`)
	})
	vEditDef("workload", func(def map[string]any) { def["diagnoses"] = def["diagnoses"].([]any)[1:] })
}
EOF
printf 'package kinds\n\nfunc init() { vNewKind() }\n' >"$OV/seed_newkind.go"
# The kind that describes kinds with an eighth field; KindRev.Values() left as it is.
sed -e 's|^\t\tNextField: 8,$|\t\tNextField: 9,|' \
	-e 's|^\t\t\t{ID: KindFieldMigration, Name: "migration".*$|&\n\t\t\t{ID: 8, Name: "added_notes", Type: Type{Base: "list", Elem: \&Type{Base: "string"}}, Default: ptr(JSONValue([]byte("[]"))), Effect: "live"},|' \
	"$KD/kindkind.go" >"$OV/kindkind_kk.go"
grep -q added_notes "$OV/kindkind_kk.go" || fail "the kindkind.go overlay changed nothing"
H="\"$KD/aaa_v_helpers.go\": \"$OV/helpers.go\", \"$REL\": \"$OV/release3.go\""
mk() { printf '{"Replace": {%s}}\n' "$2" >"$OV/$1.json"; }
mk bx "$H, \"$KD/aab_v_bx.go\": \"$OV/seed_bx.go\""
mk r "$H, \"$KD/aab_v_r.go\": \"$OV/seed_r.go\""
mk kk "$H, \"$KD/kindkind.go\": \"$OV/kindkind_kk.go\""
mk kkn "$H, \"$KD/kindkind.go\": \"$OV/kindkind_kk.go\", \"$KD/aab_v_newkind.go\": \"$OV/seed_newkind.go\""
(cd "$ROOT" && go build -o "$W/bin/a" ./cmd/nextgen) || fail "build a"
for x in bx r kk kkn; do (cd "$ROOT" && go build -overlay "$OV/$x.json" -o "$W/bin/$x" ./cmd/nextgen) || fail "build $x"; done
A=$W/bin/a
TOK=$W/tokens
TOKEN=$("$A" token add --file "$TOK" --person owner --role admin | tail -1)

# A normalized dump of a stopped store's database.
cat >"$W/dump.py" <<'EOF'
import json, os, re, shutil, sqlite3, sys, tempfile
d = sys.argv[1]
tmp = tempfile.mkdtemp()
for suf in ("", "-wal"):
    if os.path.exists(os.path.join(d, "state.db" + suf)):
        shutil.copy(os.path.join(d, "state.db" + suf), os.path.join(tmp, "state.db" + suf))
db = sqlite3.connect(os.path.join(tmp, "state.db"))
q = lambda s: db.execute(s).fetchall()
out = ["cluster_version %s" % q("SELECT cluster_version FROM store_info")[0][0],
       "failed_entries %s" % q("SELECT idx, reason FROM store_failed_entries")]
revs = {r[0].hex(): (r[1], r[2], json.loads(r[3])) for r in q("SELECT id, name, n, def FROM store_kind_revs")}
lab = lambda h: "%s#%d" % revs[h][:2] if h in revs else "?"
for h, (name, n, dfn) in sorted(revs.items(), key=lambda x: x[1][:2]):
    out.append("rev %s#%d extends=%s fields=%s diags=%s" % (name, n, lab((dfn.get("extends") or "").replace("-", "")),
        [(f["id"], f["name"]) for f in dfn["fields"]], [x["code"] for x in dfn.get("diagnoses") or []]))
norm = lambda s: re.sub(r"([kh])_([0-9a-f]{32})", lambda m: m.group(1) + "_" + lab(m.group(2)), s or "")
schema = q("SELECT type, name, sql FROM sqlite_master")
out.append("schema_objects %d" % len(schema))
for typ, name, sql in sorted(schema, key=lambda r: (r[0], norm(r[1]))):
    if typ == "table" and re.match(r"[kh]_[0-9a-f]{32}$", name):
        out.append("table %s %s" % (norm(name), [(c[1], c[2], c[4]) for c in q("PRAGMA table_xinfo(%s)" % name)][10:]))
    elif typ == "index" and name.startswith("k_"):
        out.append("index " + norm(sql))
print("\n".join(out))
shutil.rmtree(tmp)
EOF
dump() { python3 -I "$W/dump.py" "$1"; }
entries() { "$A" log read --dir "$1" --from 1 | grep -c '"entry":'; }
lastentry() { "$A" log read --dir "$1" --from 1 | grep '"entry":' | tail -1; }
start() {
	local bin=$1 dir=$2 i=0
	shift 2
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { wait "$PID"; PID=""; return 1; }
		i=$((i + 1)); [ $i -gt 300 ] && fail "not ready within 30 s"
		sleep 0.1
	done
}
stop() { kill -TERM "$PID"; wait "$PID"; PID=""; }
# run BIN DIR [FLAGS]: a start that should end by itself; CODE is its exit, or "served".
run() {
	local bin=$1 dir=$2 i=0
	shift 2
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while kill -0 "$PID" 2>/dev/null; do
		if [ -f "$dir/nextgen.addr" ]; then stop; CODE=served; return; fi
		i=$((i + 1)); [ $i -gt 300 ] && fail "still running after 30 s"
		sleep 0.1
	done
	wait "$PID"; CODE=$?; PID=""
}
nx() { local bin=$1 dir=$2; shift 2; OUT=$(NEXTGEN_TOKEN=$TOKEN "$bin" "$@" --dir "$dir" 2>&1); CODE=$?; }
objs() { # objs BIN DIR: every object of S as get prints it, without its kind line (a kind revision identity is new at each plan)
	local k n t
	while read -r k n t; do nx "$1" "$2" get "$k" "$n" --tenant "$t"; say "$OUT" | grep -v "^  kind "; done <<EOF
tenant demo root
workload front demo
workload back demo
domain s root
EOF
}
copyS() { rm -rf "$W/$1"; cp -R "$W/s0" "$W/$1" && cp "$W/s0.secrets.key" "$W/$1.secrets.key"; say "$W/$1"; }

# S, made by A: a tenant, two workloads (front at two revisions), a domain.
S=$W/s0
mkdir -p "$S"
start "$A" "$S" || fail "A did not start"
sed "s/NAME/demo/" "$EX/tenant.json" >"$W/demo.json"
sed 's/busybox:1.37/busybox:1.36/' "$EX/front.json" >"$W/front2.json"
printf '{"changes": [{"op": "put", "kind": "domain", "name": "s", "fields": {"domain": "s.example.test", "certificates": "none"}}]}\n' >"$W/domain.json"
nx "$A" "$S" apply -f "$W/demo.json" --tenant root || fail "apply: $OUT"
for f in "$EX/front.json" "$EX/back.json" "$W/front2.json"; do nx "$A" "$S" apply -f "$f" --tenant demo || fail "apply: $OUT"; done
nx "$A" "$S" apply -f "$W/domain.json" --tenant root || fail "apply: $OUT"
stop
dump "$S" >"$W/s0.dump"

if wants 1; then
	say "== 1. crashes in the finalize entry's apply"
	d=$(copyS base)
	start "$W/bin/bx" "$d" || fail "BX did not start on S: $(tail -3 "$d.err")"
	objs "$W/bin/bx" "$d" >"$W/base.objs"
	stop
	dump "$d" >"$W/base.dump"
	grep -q "cluster_version $RB" "$W/base.dump" || fail "BX did not bring S forward"
	bad=0
	for cp in log-synced@1 log-synced@2 apply-before@1 apply-before@2 apply-mid@1 apply-mid@2 apply-rows@1 apply-after@1 apply-after@2 snapshot-copied@1 snapshot-copied@2 snapshot-published@1 snapshot-published@2; do
		for how in off rebuild; do
			n=c-${cp%@*}-${cp#*@}-$how
			d=$(copyS "$n")
			NEXTGEN_CRASH=$cp run "$W/bin/bx" "$d" --snapshot-every 1
			fl="--db-check off"; [ $how = rebuild ] && fl=""
			# shellcheck disable=SC2086
			if ! start "$W/bin/bx" "$d" $fl; then say "   $n: the restart failed: $(tail -1 "$d.err")"; bad=1; continue; fi
			objs "$W/bin/bx" "$d" >"$W/$n.objs"
			stop
			if dump "$d" | diff "$W/base.dump" - >/dev/null && diff "$W/base.objs" "$W/$n.objs" >/dev/null; then
				say "   $n: the same as without the crash"
			else
				say "   $n: DIFFERS"; bad=1
			fi
		done
	done
	[ $bad = 0 ] && say "1. HELD" || say "1. DEFEATED"
fi

if wants 2; then
	say "== 2. a field added to the kind that describes kinds"
	d=$(copyS kkn)
	run "$W/bin/kkn" "$d"
	say "   KKN (that and a new kind) on S: exit $CODE: $(grep -v '^raft' "$d.err" | tail -1)"
	kkn=$(dump "$d" | grep '^failed_entries')
	d=$(copyS kk)
	start "$W/bin/kk" "$d" || fail "KK did not start on S: $(tail -3 "$d.err")"
	sed "s/NAME/thing/" "$EX/thing.json" >"$W/thing.json"
	nx "$W/bin/kk" "$d" apply -f "$W/thing.json" --tenant demo
	say "   KK brought S forward; then tenant demo declares a kind: exit $CODE: $(say "$OUT" | tail -1)"
	stop
	kk=$(dump "$d" | grep '^failed_entries')
	say "   KKN's store: $kkn"
	say "   KK's store:  $kk"
	case "$kkn$kk" in *"insert lacks"*) say "2. DEFEATED" ;; *) say "2. HELD" ;; esac
fi

if wants 3; then
	say "== 3. refused changes write nothing"
	d=$(copyS r)
	e0=$(entries "$d"); l0=$(lastentry "$d")
	run "$W/bin/r" "$d"
	grep 'error\[' "$d.out"
	say "   R on S: exit $CODE: $(grep -v '^raft' "$d.err" | tail -1)"
	bad=0
	[ "$CODE" = 1 ] || bad=1
	[ "$(entries "$d")" = "$e0" ] && [ "$(lastentry "$d")" = "$l0" ] || { say "   the log's store entries changed"; bad=1; }
	dump "$d" | diff "$W/s0.dump" - >/dev/null || { say "   the database changed"; bad=1; }
	start "$A" "$d" || { say "   A cannot open it: $(tail -1 "$d.err")"; bad=1; }
	[ -n "$PID" ] && stop
	[ $bad = 0 ] && say "3. HELD" || say "3. DEFEATED"
fi
rm -rf "$W"

#!/bin/bash
# Slice 3 attack 9: references across migrations, on a copy of the base store. (a) The target
# kind team is converted (lead to a list); tickets still refer to team t1, and its delete must
# still be refused. (b) One changeset drops ticket.team and deletes team t1. (c) Two kinds
# rewritten in one changeset. Reference drift is checked after each.
# Usage: NEXTGEN=... W=... bash slice3_refs.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/refs"
start "$W/refs" || exit 1
TL='{"name": "lead", "type": {"base": "list", "elem": {"base": "string", "max_len": 64}}, "default": [], "effect": "live"}'
printf '{"changes": [{"op": "put", "kind": "kind", "name": "team", "fields": {"class": "declared", "fields": [%s], "migration": [{"step": "convert", "field": "lead", "fallback": []}]}}]}\n' "$TL" >"$W/team2.json"
nx apply -f "$W/team2.json" --tenant demo
say "-- (a) team lead to a list: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | tr '\n' ';')"
nx get ticket t1 --tenant demo
say "   t1's references: $(say "$OUT" | grep -- '->' | tr -s ' ')"
nx get team t1 --tenant demo
say "   team t1: $(say "$OUT" | grep -E 'lead|kind revision' | tr -s ' ' | tr '\n' ';')"
printf '{"changes": [{"op": "delete", "kind": "team", "name": "t1"}]}\n' >"$W/delteam.json"
nx plan -f "$W/delteam.json" --tenant demo
say "   delete team t1 after: exit $CODE: $(say "$OUT" | grep -E 'error|^- ' | head -2 | tr '\n' ';' | cut -c1-200)"
printf '{"changes": [{"op": "put", "kind": "ticket", "name": "n1", "fields": {"size": "1", "team": "t1"}}]}\n' >"$W/n1.json"
nx apply -f "$W/n1.json" --tenant demo
nx get ticket n1 --tenant demo
say "   a new ticket's reference to t1: $(say "$OUT" | grep -- '->' | tr -s ' ')"
# (b) Drop ticket.team and delete team t1 in one changeset.
F='{"name": "size", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}, {"name": "note", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}'
printf '{"changes": [{"op": "put", "kind": "kind", "name": "ticket", "fields": {"class": "declared", "fields": [%s], "migration": [{"step": "drop", "field": "team"}]}}, {"op": "delete", "kind": "team", "name": "t1"}]}\n' "$F" >"$W/dropdel.json"
nx plan -f "$W/dropdel.json" --tenant demo
say "-- (b) drop ticket.team and delete team t1 together: exit $CODE: $(say "$OUT" | grep -E 'error|^- |objects rewritten$' | head -3 | tr '\n' ';' | cut -c1-300)"
# (c) Two kinds rewritten in one changeset: team lead back to a string, and ticket size to int.
T2='{"name": "lead", "type": {"base": "string", "max_len": 64}, "default": "", "effect": "live"}'
TK='{"name": "size", "type": {"base": "int"}, "required": true, "effect": "live"}, {"name": "team", "type": {"base": "ref", "ref": "team"}, "required": true, "effect": "live"}, {"name": "note", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}'
printf '{"changes": [{"op": "put", "kind": "kind", "name": "team", "fields": {"class": "declared", "fields": [%s], "migration": [{"step": "convert", "field": "lead", "fallback": ""}]}}, {"op": "put", "kind": "kind", "name": "ticket", "fields": {"class": "declared", "fields": [%s], "migration": [{"step": "convert", "field": "size", "fallback": 0}]}}]}\n' "$T2" "$TK" >"$W/two.json"
nx apply -f "$W/two.json" --tenant demo
say "-- (c) two kinds rewritten in one changeset: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | tr '\n' ';' | cut -c1-300)"
say "   $(counts ticket | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
say "   $(counts team | tr '\n' ';' | sed 's/ (tables[^;]*//g; s/ (extends[^;]*//g')"
nx get team t1 --tenant demo
say "   team t1: $(say "$OUT" | grep -E 'lead' | tr -s ' ' | tr '\n' ';')"
say "   failed_entries $(field failed_entries)"
stop
say "-- reference drift: $(D=$W/refs drift | wc -l | tr -d ' ')"
copy "$W/refs" "$W/refs-rb"
rm -f "$W/refs-rb/CLEAN"
start "$W/refs-rb" || exit 1
stop
# Start the original once more as left, so both have started the same number of times.
start "$W/refs" --db-check quick || exit 1
stop
dumpdb "$W/refs" >"$W/refs.dump"
dumpdb "$W/refs-rb" >"$W/refs-rb.dump"
cmp -s "$W/refs.dump" "$W/refs-rb.dump" && say "-- the database rebuilt from the log matches, table for table ($(wc -l <"$W/refs.dump" | tr -d ' ') lines)" ||
	say "-- the rebuilt database differs: $(diff "$W/refs.dump" "$W/refs-rb.dump" | head -6 | tr '\n' '|' | cut -c1-400)"
grep -h "rebuil" "$W/refs-rb.out" "$W/refs-rb.err" | head -2

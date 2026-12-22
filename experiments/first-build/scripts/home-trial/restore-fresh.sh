#!/usr/bin/env bash
# restore-fresh.sh: a lost machine's cluster brought back on this fresh machine, from the three
# things a person keeps (plans/lose-the-machine.md, decision 3 and slice L8). Run as root.
#
#   restore-fresh.sh --key FILE --declarations DIR --credential FILE --run NAME [--run NAME]...
#                    [--bin PATH] [--node NAME] [--volume-group VG] [--store-repo URL]
#                    [--server-env FILE] [--wait SECS]
#
# The three things: --key, the recovery key (the secrets root key's file, the hand copy);
# --declarations, the saved declarations; --credential, the target's credential, one line
# USER:PASSWORD, which may read. The target's address and its certificate authority are in the
# declarations, in the backup_target of root.json.
#
# DIR holds one file for each tenant, named by the tenant's path with "." for "/": root.json
# (the tenants under the root, and the backup_target) and root.home.json (that tenant's
# volumes and workloads). Each is a changeset of puts, as `nextgen apply -f` takes it. Only
# tenants directly under the root are read.
#
# It runs decision 3's steps 1 to 6 in order, printing each command as a person would type it
# (lines that start with "$ ") and, after each step, the seconds it took. It stops before the
# lift: it prints the lift and `backup continue` and runs neither. Nothing is lifted by a script.
#
#   1. The recovery key: its identifier, then `nextgen backup fetch` of the store's newest
#      backup (the store's repository is the target's address with /store, unless --store-repo),
#      and which store wrote it. A wrong key stops here, with nothing on this machine changed.
#   2. Install, with the key at /etc/nextgen/secrets.key and the fetched secrets.sealed beside
#      the new store as secrets.adopt (install.sh install --backup; the node enrols, new).
#      --server-env FILE adds its lines to /etc/nextgen/server.env, such as a test period.
#   3. The tenants of root.json, then `secret adopt` in the root and in each tenant, then
#      root.json whole (the backup target, whose credential is now adopted).
#   4. `nextgen apply --recover --run NAME...` on each tenant's file: every volume backed up is
#      made from its newest backup, and every workload not named is held.
#   5. Wait, up to --wait seconds (900): each volume made from its backup, each named workload
#      ready. A volume that is not made (R0112) stops it, with the node's words.
#   6. The checks a script can make: each volume names its backup, when that was taken and the
#      store that wrote it, and how long before this check; each named workload is ready. The
#      application's own check (row counts and the like) is the person's. Then the lift's
#      changeset is written for each tenant, and the commands are printed.
#
# It refuses a machine marked live (/etc/nextgen/live) or one that has an installation
# (/etc/nextgen or /var/lib/nextgen). It works in /var/lib/nextgen-restore. --bin is the
# Linux binary (default: nextgen beside this script's folder, as in the bundle,
# ../bin/nextgen; else /usr/local/bin/nextgen); install.sh is the one beside this script.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
say() { printf '%s\n' "$*"; }
die() { say "restore-fresh: $*" >&2; exit 1; }
show() { say "\$ $*"; }
run() { show "$@"; "$@"; }
now() { date +%s.%N | cut -c1-14; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f", b - a }'; }

key="" decl="" cred="" bin="" node=node-1 vg="" store_repo="" server_env="" wait=900 runs=()
while [ $# -gt 0 ]; do
	case $1 in
	--key) key=$2; shift 2 ;;
	--declarations) decl=$2; shift 2 ;;
	--credential) cred=$2; shift 2 ;;
	--run) runs+=("$2"); shift 2 ;;
	--bin) bin=$2; shift 2 ;;
	--node) node=$2; shift 2 ;;
	--volume-group) vg=$2; shift 2 ;;
	--store-repo) store_repo=$2; shift 2 ;;
	--server-env) server_env=$2; shift 2 ;;
	--wait) wait=$2; shift 2 ;;
	*) die "unknown flag $1 (see the header of this script)" ;;
	esac
done
[ "$(id -u)" = 0 ] || die "run as root"
[ -n "$key" ] && [ -f "$key" ] || die "--key FILE: the recovery key (the secrets root key's file)"
[ -n "$decl" ] && [ -f "$decl/root.json" ] || die "--declarations DIR: the saved declarations, with root.json"
[ -n "$cred" ] && [ -f "$cred" ] || die "--credential FILE: the target's credential, USER:PASSWORD"
[ ${#runs[@]} -gt 0 ] || die "--run NAME: name each database, which starts on its restored volume"
[ -e /etc/nextgen/live ] && die "refusing: /etc/nextgen/live marks this machine live"
{ [ -e /etc/nextgen ] || [ -e /var/lib/nextgen ]; } && die "refusing: this machine has an installation (/etc/nextgen or /var/lib/nextgen); a restore goes onto a fresh machine"
if [ -z "$bin" ]; then
	if [ -x "$here/../bin/nextgen" ]; then bin=$here/../bin/nextgen; else bin=/usr/local/bin/nextgen; fi
fi
[ -x "$bin" ] || die "--bin PATH: the Linux binary"
W=/var/lib/nextgen-restore
[ -e "$W" ] && die "refusing: $W is there, from an earlier run; look at it and move it aside"
mkdir -m 700 "$W"

# The target, from the saved backup_target: its address, and its authority into a file.
python3 -I - "$decl/root.json" "$W" <<'PY' || die "root.json holds no backup_target with an address"
import json, sys
for c in json.load(open(sys.argv[1]))["changes"]:
    if c.get("op") == "put" and c.get("kind") == "backup_target":
        f = c["fields"]
        open(sys.argv[2] + "/address", "w").write(f["address"])
        if f.get("ca"):
            open(sys.argv[2] + "/ca.pem", "w").write(f["ca"])
        break
else:
    sys.exit(1)
PY
address=$(cat "$W/address")
store_repo=${store_repo:-${address%/}/store}
cacert=()
[ -f "$W/ca.pem" ] && cacert=(--cacert "$W/ca.pem")
# The tenants: one file each under the root, named root.NAME.json.
tenants=()
for f in "$decl"/root.*.json; do
	[ -f "$f" ] || continue
	n=${f##*/root.}
	tenants+=("${n%.json}")
done

t0=$(now) ts=$t0
part() { local t; t=$(now); say "   step $1 took $(secs "$ts" "$t") s"; ts=$t; }

say "== 1 the recovery key, and the store's newest backup"
run "$bin" backup key check --secret-key "$key"
show "$bin" backup fetch --target "$store_repo" --credential "$cred" --secret-key "$key" ${cacert[@]+"${cacert[@]}"} --to "$W/store"
if ! fetched=$("$bin" backup fetch --target "$store_repo" --credential "$cred" --secret-key "$key" ${cacert[@]+"${cacert[@]}"} --to "$W/store" 2>&1); then
	say "$fetched"
	rm -rf "$W"
	die "the store's backup did not come back (above); nothing on this machine was changed. A wrong key stops here"
fi
say "$fetched"
[ -f "$W/store/server/secrets.sealed" ] || die "the fetched backup holds no server/secrets.sealed"
# Which store wrote the backup taken: the lost machine's, or a store that carried on from it. A
# store that tried a restore and was abandoned cannot have written it unless a person ran backup
# continue on it, since a store sends nothing to a repository another store wrote last.
store_by=$(say "$fetched" | sed -n 's/.*, written by store \([0-9a-f-]*\) .*/\1/p' | head -1)
if [ -n "$store_by" ]; then
	say "   the store's newest backup was written by store $store_by: its secrets are the ones adopted below; if that is not the lost machine's store, stop here and look at the backups (nextgen backup list --repo store=$store_repo ...)"
else
	say "   the store's newest backup names no store that wrote it (one made before backups were tagged)"
fi
part 1

say "== 2 install, with the key and the earlier store's sealed secrets to adopt"
run install -d -m 700 /etc/nextgen /var/lib/nextgen /var/lib/nextgen/server
run install -m 600 "$key" /etc/nextgen/secrets.key
run install -m 600 "$W/store/server/secrets.sealed" /var/lib/nextgen/server/secrets.adopt
run bash "$here/install.sh" install --bin "$bin" --node "$node" ${vg:+--volume-group "$vg"} --secret-key /etc/nextgen/secrets.key --backup
if [ -n "$server_env" ]; then
	show "cat $server_env >> /etc/nextgen/server.env && systemctl restart nextgen-server nextgen-agent"
	cat "$server_env" >>/etc/nextgen/server.env
	systemctl restart nextgen-server && systemctl restart nextgen-agent
fi
up=0
for _ in $(seq 120); do nextgen status >/dev/null 2>&1 && up=1 && break; sleep 0.5; done
[ "$up" = 1 ] || die "the new server does not answer"
part 2

say "== 3 the tenants, the secrets adopted, then the backup target"
python3 -I -c 'import json, sys
c = json.load(open(sys.argv[1]))["changes"]
print(json.dumps({"changes": [x for x in c if x.get("kind") == "tenant"]}))' "$decl/root.json" >"$W/tenants.json"
show nextgen apply -f "$W/tenants.json" --tenant root --no-wait "   # root.json's tenants alone, so that their secrets can be adopted first"
nextgen apply -f "$W/tenants.json" --tenant root --no-wait >"$W/tenants.out" 2>&1 || { cat "$W/tenants.out"; die "the tenants were not declared"; }
tail -2 "$W/tenants.out"
# secret adopt prints names and versions, never a value.
run nextgen secret adopt --tenant root
for t in "${tenants[@]}"; do run nextgen secret adopt --tenant "root/$t"; done
run nextgen apply -f "$decl/root.json" --tenant root --no-wait
part 3

say "== 4 apply --recover: each volume made from its newest backup, each workload not named held"
for t in "${tenants[@]}"; do
	f=$decl/root.$t.json
	rr=()
	for r in "${runs[@]}"; do
		python3 -I -c 'import json, sys
sys.exit(0 if any(c.get("kind") == "workload" and c["name"] == sys.argv[2] for c in json.load(open(sys.argv[1]))["changes"]) else 1)' "$f" "$r" && rr+=(--run "$r")
	done
	run nextgen apply --recover ${rr[@]+"${rr[@]}"} -f "$f" --tenant "root/$t" --no-wait
done
part 4

say "== 5 wait: each volume made from its backup, each named workload ready"
# vols: "TENANT NAME" for each volume put whose backup is not off.
vols=$(for t in "${tenants[@]}"; do python3 -I -c 'import json, sys
for c in json.load(open(sys.argv[1]))["changes"]:
    if c.get("kind") == "volume" and c.get("op") == "put" and c["fields"].get("backup", "on") != "off":
        print(sys.argv[2], c["name"])' "$decl/root.$t.json" "$t"; done)
field() { nextgen get "$1" "$2" --tenant "$3" --field "$4" 2>/dev/null | sed 's/^"\(.*\)"$/\1/'; }
end=$((SECONDS + wait))
while read -r t v; do
	[ -n "$v" ] || continue
	show "nextgen get volume_backup $v --tenant root/$t --field made_from    # until it names a backup"
	until m=$(field volume_backup "$v" "root/$t" made_from) && [ -n "$m" ]; do
		e=$(field volume_backup "$v" "root/$t" last_error || true)
		[ "$SECONDS" -ge "$end" ] && die "volume root/$t/$v is not made from a backup after $wait s${e:+: $e}"
		sleep 1
	done
done <<EOF
$vols
EOF
for t in "${tenants[@]}"; do
	for r in "${runs[@]}"; do
		nextgen get workload "$r" --tenant "root/$t" >/dev/null 2>&1 || continue
		show "nextgen view workload $r --tenant root/$t --field ready    # until ready"
		until [ "$(nextgen view workload "$r" --tenant "root/$t" --field ready 2>/dev/null)" = ready ]; do
			if [ "$SECONDS" -ge "$end" ]; then
				nextgen view workload "$r" --tenant "root/$t" 2>&1 | tail -8 >&2
				die "$r in root/$t is not ready after $wait s"
			fi
			sleep 1
		done
	done
done
part 5

say "== 6 the checks, before the lift"
# The stores whose backups this one carries on from: the store's own repository's writer, then
# each volume's.
stores=${store_by:+ $store_by}
while read -r t v; do
	[ -n "$v" ] || continue
	m=$(field volume_backup "$v" "root/$t" made_from) at=$(field volume_backup "$v" "root/$t" made_from_at) by=$(field volume_backup "$v" "root/$t" made_from_store)
	age=$(python3 -I -c 'import datetime, re, sys
t = datetime.datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", sys.argv[1].replace("Z", "+00:00")))
print(int((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds()))' "$at" 2>/dev/null || say "?")
	say "   volume root/$t/$v: made from backup $m, taken $at by store $by; $age s before this check: writes after it are not in it"
	case " $stores " in *" $by "*) ;; *) stores="$stores $by" ;; esac
done <<EOF
$vols
EOF
for t in "${tenants[@]}"; do
	for r in "${runs[@]}"; do
		nextgen get workload "$r" --tenant "root/$t" >/dev/null 2>&1 && say "   workload root/$t/$r: ready"
	done
done
say "   the application's own check is yours: row counts, a page that loads, the newest record you know of"
part 6
say "   steps 1 to 6 took $(secs "$t0" "$(now)") s"

# The lift: each tenant's held workloads, put again with hold none.
for t in "${tenants[@]}"; do
	python3 -I - "$decl/root.$t.json" "$W/lift.root.$t.json" "${runs[@]}" <<'PY'
import json, sys
src, dst, runs = sys.argv[1], sys.argv[2], sys.argv[3:]
out = []
for c in json.load(open(src))["changes"]:
    if c.get("op") == "put" and c.get("kind") == "workload" and c["name"] not in runs:
        c = json.loads(json.dumps(c))
        c["fields"]["hold"] = "none"
        out.append(c)
json.dump({"changes": out}, open(dst, "w"), indent=1)
PY
done
say ""
say "== stopped before the lift. When the checks above and your own pass:"
say "   7. the lift, a changeset that names hold: none; its plan says what starts:"
for t in "${tenants[@]}"; do
	say "      nextgen plan -f $W/lift.root.$t.json --tenant root/$t"
	say "      nextgen apply -f $W/lift.root.$t.json --tenant root/$t"
done
say "   8. once the lost machine is known to be gone, carry on its backups (the volumes' and the store's own):"
for s in $stores; do say "      nextgen backup continue --store $s"; done

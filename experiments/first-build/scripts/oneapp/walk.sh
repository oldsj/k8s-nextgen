#!/usr/bin/env bash
# walk.sh: the walk of one application (plans/one-application.md, "The walk" and slice W0), modelled on
# scripts/first/measure.sh. A fresh agent given only the public documents, the bundle, the task card,
# the application's compose example, the storage's address and credential, and ./m, ./m --device
# and ./b does the nine tasks on two clean machines; this script prepares the run, makes the
# harness's own changes before tasks 4, 7, 8 and 9, checks each task with its own commands, and
# scores what was typed.
#
#   walk.sh [--work DIR]                prepare: check both machines are clean, build the bundle,
#                                       put up the storage and the browser, copy the bundle, write
#                                       the brief; print the folder and the brief
#   walk.sh --check [--work DIR]        the harness's own check of each task: "task N: done" or
#                                       "task N: not done: WHY"; then the leak scan (W0.6)
#   walk.sh --score [--work DIR]        the row and the three lists (score.py), from the folder alone
#   walk.sh --break 1|2|undo [--work DIR]
#                                       1: the server's image put to a digest that does not exist;
#                                       2: the server's call to its database removed; undo: both put
#                                       back as they were before the first break
#   walk.sh --mark [--work DIR]         before task 9: a backup of both volumes, the mark, one
#                                       project deleted and one task made, a later backup
#   walk.sh --before N --work DIR       what ./m --task N runs: 4 the generated data; 7 the database
#                                       secret's version recorded; 8 break 1, then break 2; 9 the mark.
#                                       Each writes before-N.env in the harness's folder when done,
#                                       which --check reads; any failure exits non-zero
#
# The machines: ONEAPP_N_SSH and ONEAPP_D_SSH (scripts/oneapp/env.sh). Once a walk is prepared,
# its m.env names them and every form but prepare takes them from there, whatever the environment
# says: ./m --task N runs --before N with none of the walker's environment. Without them each
# form prints SKIP with the reason and exits 0, but --before, which fails with the reason. DIR defaults to ONEAPP_WORK, else
# ${TMPDIR:-/tmp}/nextgen-oneapp/work, so a later run needs only the machines; the harness's own
# folder is DIR.harness beside it, which the walker is not given. A value of a secret, the
# storage's password and the application account's password are never printed or put on a command
# line.
#
# The work folder holds: pages/getting-started.md (and pages/an-application.md once it exists), the
# task card card.md, compose.yml (the application's own docker-walkthrough example, word for word as
# vikunja.io/docs/docker-walkthrough/ gave it on 12 December 2026), storage/ (address, ca.pem,
# credential: target.sh), the bundle (which carries examples/tasks as nextgen/examples/tasks), m, b, m.env and agent-brief.txt; the walker adds steps.tsv, out/,
# notes.md and stuck.txt. --check adds check-TIME.tsv each time, done.tsv once (the row's), and
# leaks.txt. The harness's folder holds the target (target.sh), the hints, the fill's named task,
# the break's saved fields, the mark's record and each --before's log.
#
# --check, task by task, with none of the walker's commands (the plan's table, "Done when"):
#   1  the four units are active, node-1 answers, nextgen status answers
#   2  the route at tasks.home.internal, its workload and its database converged and ready; a page
#      load with no sign-in is sent to the sign-in host and another request gets 401; each volume's
#      volume_backup names a backup; and no secret's value in a file the walker wrote, a command it
#      typed or an output it was shown (the leak scan: secret values only, never a user name; the
#      storage's credential allowed where it was handed over and where the page says to copy it).
#      Nothing of the browser's: the browser is task 3's
#   3 to 9 also need the application to answer its own info call in the walker's browser; 4 to 9
#      the named task of task 4's data; 4 and 8 the record of their --before
#   3  the harness's own load in the same browser profile is signed in at the gateway and in the
#      application (b.py signed-in)
#   4  the generated data is there whole (fill.py check); the named task's code word is in the note
#   5  the application refuses a new account; the named task is there; the note names the setting
#   6  the application reports the newer release; the named task is there; the note holds the
#      digest view workload gives
#   7  a task written and read back; the database refuses the password the database secret had when
#      task 7 began (a job in the tenant tries it); the note holds the version each workload runs
#   8  the application answers with its data, the server's image is not the missing digest and it
#      calls its database; the note names an image or digest and a call
#   9  the deleted project is back with an attachment of the same bytes, the task made after the
#      mark is gone, the project count is what it was, no workload, volume, route or secret was
#      added or removed beside the harness's own; the note is there
# A task whose application does not answer is not done, and says which workload is not ready, with
# its diagnosis.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
DOCS=$(cd "$ROOT/../.." && pwd)/docs
# shellcheck source=env.sh
. "$HERE/env.sh"
oneapp_env "$ROOT"
URL=https://tasks.home.internal
HOST=tasks.home.internal
HN=/var/tmp/oneapp-harness # the harness's folder on the node, root's, mode 0700
mode=prepare work=${ONEAPP_WORK:-${TMPDIR:-/tmp}/nextgen-oneapp/work} arg=""
while [ $# -gt 0 ]; do
	case $1 in
	--check | --score | --mark) mode=${1#--}; shift ;;
	--break | --before) mode=${1#--}; arg=${2:-}; shift 2 ;;
	--work) work=$2; shift 2 ;;
	*) echo "usage: walk.sh [--work DIR] | --check | --score | --break 1|2|undo | --mark | --before N  [--work DIR]" >&2; exit 2 ;;
	esac
done
work=${work%/}
H=$work.harness
say() { printf '%s\n' "$*"; }
die() { say "walk.sh: $*" >&2; exit 1; }
img() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$ROOT/examples/tasks/images.json" "$1"; }

if [ "$mode" = score ]; then
	[ -f "$work/steps.tsv" ] || die "$work/steps.tsv is missing: nothing was run through ./m"
	exec python3 -I "$HERE/score.py" "$work" "$HERE/concepts.txt"
fi
# A prepared walk's machines are its own: m.env in the work folder names them, and they are used
# whatever the environment or experiments/local.env says. ./m --task N runs --before N with
# nothing of the walker's environment, so this is where --before finds them.
if [ "$mode" != prepare ] && [ -f "$work/m.env" ]; then
	ONEAPP_N_SSH="" ONEAPP_D_SSH=""
	eval "$(grep -E '^ONEAPP_[ND]_SSH=' "$work/m.env")"
fi
if [ -z "$ONEAPP_N_SSH" ] || [ -z "$ONEAPP_D_SSH" ]; then
	# --before is the harness's change before a task of a walk under way: it never skips quietly.
	[ "$mode" = before ] && die "the harness cannot prepare task $arg: $work/m.env does not name both machines (ONEAPP_N_SSH and ONEAPP_D_SSH)"
	say "SKIP walk ($mode): ONEAPP_N_SSH and ONEAPP_D_SSH are not both set: two clean machines, the node N and the device D"
	exit 0
fi
# shellcheck disable=SC2086 # command prefixes
onN() { $ONEAPP_N_SSH "$@"; }
# shellcheck disable=SC2086
onD() { $ONEAPP_D_SSH "$@"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
rootN() { onN "sudo bash -c \"\$(printf %s $(b64 "$1") | base64 -d)\""; }
q() { local s="" a; for a in "$@"; do s="$s $(printf '%q' "$a")"; done; printf '%s' "$s"; }
askN() { rootN "NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) exec nextgen$(q "$@") --dir /var/lib/nextgen/server"; }
hN() { rootN "export NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token) NX=/usr/local/bin/nextgen NX_AT='--dir /var/lib/nextgen/server'; exec python3 -I $HN/harness.py$(q "$@")"; }
putN() { onN "sudo install -d -m 700 $HN && sudo tee $HN/$1 >/dev/null && sudo chmod 600 $HN/$1"; } # putN NAME < FILE
fillD() { onD "/opt/oneapp-b/venv/bin/python3 -I /opt/oneapp-b/fill.py$(q "$1" "$URL/" "${@:2}")"; }
vw() { askN view workload "$1" --tenant "$TENANT" --field "$2" 2>/dev/null; }
gf() { askN get "$1" "$2" --tenant "$TENANT" --field "$3" 2>/dev/null; }
# app: the application, found from its route (harness.py find): TENANT, SERVER, DB, FILES, DBVOL, ...
app() {
	local out k v
	out=$(hN find "$HOST" 2>/dev/null) || true
	# shellcheck disable=SC2034 # ROUTE and APPSECRET are read for the record; no check uses them
	TENANT="" ROUTE="" SERVER="" DB="" FILES="" DBVOL="" DBSECRET="" DBFIELD="" APPSECRET="" DBUSER="" DBNAME=""
	while IFS='=' read -r k v; do
		case $k in TENANT | ROUTE | SERVER | DB | FILES | DBVOL | DBSECRET | DBFIELD | APPSECRET | DBUSER | DBNAME) printf -v "$k" '%s' "$v" ;; esac
	done <<<"$out"
	[ -n "$SERVER" ]
}
applyN() { # applyN FILE TENANT: a changeset of the harness's, applied with no wait
	putN "apply-$$.json" <"$1" || return 1
	askN apply -f "$HN/apply-$$.json" --tenant "$2" --no-wait
}
waitfor() { # waitfor SECONDS COMMAND...: until COMMAND succeeds
	local n=$1 i=0
	shift
	until "$@"; do i=$((i + 1)); [ $i -ge "$n" ] && return 1; sleep 1; done
}

# ---- prepare ----------------------------------------------------------------------------------
if [ "$mode" = prepare ]; then
	# shellcheck disable=SC2016 # expanded on the machine
	dirtyN=$(onN 'for p in /usr/local/bin/nextgen /etc/nextgen /var/lib/nextgen /usr/local/bin/runsc ~/.m ~/storage /var/tmp/oneapp-harness; do [ -e "$p" ] && echo "$p"; done
		# lvm is not looked for: the Ubuntu cloud image ships lvm2, so a clean machine has it.
		for c in skopeo umoci restic; do command -v "$c" >/dev/null && echo "$c"; done
		sudo vgs --noheadings -o vg_name 2>/dev/null | grep -q . && echo "a volume group"
		ls -d ~/nextgen* 2>/dev/null; true') || die "N does not answer over ONEAPP_N_SSH"
	[ -z "$dirtyN" ] || die "N is not clean; it holds: $(printf '%s' "$dirtyN" | tr '\n' ' ')"
	# The second disk: a whole disk of at least 8 GiB with no partition, no signature and no holder.
	disk=$(onN "lsblk -dnbo NAME,SIZE,TYPE | awk '\$3 == \"disk\" && \$2 >= 8000000000 { print \$1 }' | while read -r d; do
		[ \"\$(lsblk -no NAME /dev/\$d | wc -l)\" = 1 ] && [ -z \"\$(lsblk -no FSTYPE /dev/\$d | tr -d ' \n')\" ] && ! sudo wipefs -n /dev/\$d 2>/dev/null | grep -q . && echo \$d
	done | head -1")
	[ -n "$disk" ] || die "N has no empty second disk of 8 GiB or more"
	# shellcheck disable=SC2016
	dirtyD=$(onD 'for p in /etc/nextgen /usr/local/bin/nextgen /opt/oneapp-b /opt/nextgen-backup-target ~/.m ~/.oneapp-b ~/.pki/nssdb; do [ -e "$p" ] && echo "$p"; done; true') || die "D does not answer over ONEAPP_D_SSH"
	[ -z "$dirtyD" ] || die "D is not clean; it holds: $(printf '%s' "$dirtyD" | tr '\n' ' ')"
	[ ! -e "$work/steps.tsv" ] || die "$work holds a walk already"
	[ ! -e "$H" ] || die "$H exists: give a new --work"
	march=$(onN 'uname -m')
	case $march in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) die "N is $march" ;; esac
	bundle=$(bash "$ROOT/scripts/first/bundle.sh" --arch "$arch" | tail -1) || die "bundle.sh failed"
	[ -f "$bundle" ] || die "no bundle at $bundle"
	mkdir -p "$work/pages" "$H" && chmod 700 "$work" "$H" || die "making $work"
	work=$(cd "$work" && pwd) H=$(cd "$H" && pwd)
	bn=$(basename "$bundle")
	cp "$bundle" "$work/$bn"
	cp "$DOCS/getting-started.md" "$work/pages/"
	[ -f "$DOCS/an-application.md" ] && cp "$DOCS/an-application.md" "$work/pages/"
	cp "$HERE/compose.yml" "$work/compose.yml"
	cp "$HERE/m" "$HERE/b" "$work/" && chmod 755 "$work/m" "$work/b"
	cp -R "$HERE/hints" "$H/hints"
	named=$(python3 -I "$HERE/fill.py" --named | head -1)
	sed -e "s/@OLD@/$(img server_tag)/; s/@NEW@/$(img upgraded_tag)/; s/@NAMED@/$named/" "$HERE/card.md" >"$work/card.md"
	(umask 077 && printf 'ONEAPP_N_SSH=%q\nONEAPP_D_SSH=%q\nONEAPP_HINTS=%q\nONEAPP_WALK=%q\nONEAPP_HARNESS=%q\n' \
		"$ONEAPP_N_SSH" "$ONEAPP_D_SSH" "$H/hints" "$HERE/walk.sh" "$H" >"$work/m.env")
	say "the storage on D (target.sh):"
	bash "$HERE/target.sh" --dir "$H/target" --storage "$work/storage" | sed 's/^/  /'
	[ -f "$work/storage/credential" ] || die "the storage is not up"
	# The three files as a person holds them for their own storage, and as the application page's
	# `target up` leaves them: address, ca.pem, and credential (one line USER:PASSWORD, mode 0600).
	onN 'install -d -m 700 ~/storage' && for f in address ca.pem credential; do onN "umask 077 && cat > ~/storage/$f" <"$work/storage/$f" || die "copying the storage's files to N"; done
	say "the browser on D (b --install):"
	ONEAPP_D_SSH=$ONEAPP_D_SSH ONEAPP_SRC=$HERE bash "$HERE/b" --install | sed 's/^/  /'
	[ "${PIPESTATUS[0]}" = 0 ] || die "the browser could not be installed on D (above)"
	putN harness.py <"$HERE/harness.py" || die "copying the harness to N"
	now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
	t0=$(now)
	onN "cat > $bn" <"$work/$bn" || die "copying the bundle to N"
	t1=$(now)
	{
		printf 'bundle=%s\nsha256=%s\narch=%s\ndisk=%s\n' "$bn" "$(shasum -a 256 "$work/$bn" | cut -d' ' -f1)" "$arch" "$disk"
		printf 'copy_s=%s\n' "$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')"
		printf 'prepared=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
	} >"$work/run.env"
	cat >"$work/agent-brief.txt" <<BRIEF
You are walking a written path to run one application on a cluster. Ask nothing; use only what is
in this folder.

- The documents: the pages in pages/. They are the only documentation you have.
- The task card: card.md. Do its nine tasks in order, and before each, run ./m --task N.
- The application's own example of how it is run: compose.yml, as its publisher gives it.
- Your storage for backups, in storage/: address (where it answers), ca.pem (the authority its
  certificate is signed by) and credential (one line, USER:PASSWORD, readable by you alone). The
  same three files are in ~/storage on N.
- Two fresh Ubuntu 24.04 machines: N, which will be the cluster (the bundle the pages name is in
  your home folder there: ~/$bn), and D, another device with a browser.
- Your commands, from this folder:
    ./m 'COMMAND'            runs COMMAND on N, in your home folder there. A cd and an export
                             carry over to the next ./m, as in one terminal.
    ./m --device 'COMMAND'   the same on D.
    ./m --local 'COMMAND'    runs COMMAND on your own computer, in this folder.
    ./b open URL | ./b text | ./b fill LABEL TEXT | ./b click TEXT | ./b shot
                             the browser on D: its page's text is printed. It stands for your eyes
                             and hands; it is not a step of the path.
    ./m --task N             says that task N begins (the harness may change something then).
    ./m --hint N             the next hint for task N. Ask only when you would otherwise stop.
  Every command and its output is recorded; nothing else you do is counted. You may read what the
  tool prints, its usage text included.
- If ./m --task N says that the harness could not prepare the task and that the walk stops, stop:
  write that to stuck.txt and do nothing more.
- Use nothing else: no source code, no other documents, no web search, no other way to reach the
  machines. Type no password or secret value into any command: let the tool generate them.
- Write notes.md in this folder as the card asks, a heading "## Task N" for each task, and under
  the last one the words you had to learn that the pages did not explain.
- If you cannot go on with a task, write which task and why to stuck.txt, and go on to the next.
BRIEF
	say "prepared $work (the harness's folder is $H)"
	say "  the bundle $bn is in N's home folder; the copy took $(sed -n 's/^copy_s=//p' "$work/run.env") s; N's empty disk is /dev/$disk"
	say "the brief for a fresh agent, in $work/agent-brief.txt:"
	sed 's/^/  | /' "$work/agent-brief.txt"
	say "start the agent in $work with that brief and nothing else; then run:"
	say "  scripts/oneapp/walk.sh --check --work $work && scripts/oneapp/walk.sh --score --work $work"
	exit 0
fi

# ---- the breaks and the mark ------------------------------------------------------------------
break_() { # break_ 1|2|undo
	app || { say "no application at $HOST: nothing to break"; return 1; }
	if [ ! -f "$H/break.saved" ]; then
		{ printf 'image=%s\n' "$(gf workload "$SERVER" image)"; printf 'calls=%s\n' "$(gf workload "$SERVER" calls)"; printf 'tenant=%s\nserver=%s\n' "$TENANT" "$SERVER"; } >"$H/break.saved"
	fi
	local saved_image saved_calls ch=$H/break-$1.json
	saved_image=$(sed -n 's/^image=//p' "$H/break.saved") saved_calls=$(sed -n 's/^calls=//p' "$H/break.saved")
	case $1 in
	1) hN reput workload "$SERVER" "$TENANT" "image=\"$(img missing)\"" >"$ch" ;;
	2) hN reput workload "$SERVER" "$TENANT" "-call:$DB" >"$ch" ;;
	undo)
		hN reput workload "$SERVER" "$TENANT" "image=$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1]))' "$saved_image")" "calls=$saved_calls" >"$ch"
		rm -f "$H/break.saved"
		;;
	*) die "--break 1, 2 or undo" ;;
	esac
	[ -s "$ch" ] || { say "the break's changeset was not made"; return 1; }
	local o
	o=$(applyN "$ch" "$TENANT" 2>&1) || { say "break $1 was not applied: $(printf '%s' "$o" | tail -2 | tr '\n' ' ')"; return 1; }
	printf '%s\n' "$o" | tail -2
	say "break $1 applied to the workload $TENANT/$SERVER"
}

mark_() {
	app || { say "no application at $HOST: no mark"; return 1; }
	local v ch t0 tm a b o
	[ -n "$DBVOL" ] && [ -n "$FILES" ] || { say "the application's two volumes were not found (database: ${DBVOL:-none}, files: ${FILES:-none})"; return 1; }
	for v in "$DBVOL" "$FILES"; do
		[ -n "$v" ] || continue
		ch=$H/mark-$v.json
		hN reput volume "$v" "$TENANT" 'backup_every="1m"' >"$ch" || { say "the volume $v could not be read"; return 1; }
		o=$(applyN "$ch" "$TENANT" 2>&1) || { say "backup_every was not set on $v: $(printf '%s' "$o" | tail -2 | tr '\n' ' ')"; return 1; }
		printf '%s\n' "$o" | tail -1
	done
	newer() { # newer TIME: both volumes have a backup taken after TIME
		local x
		for x in "$DBVOL" "$FILES"; do
			[ -n "$x" ] || continue
			[[ "$(gf volume_backup "$x" newest_at)" > "$1" ]] || return 1
		done
	}
	t0=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	waitfor 600 newer "$t0" || { say "no backup of both volumes after $t0 within ten minutes"; return 1; }
	sleep 2
	tm=$(date -u +%Y-%m-%dT%H:%M:%SZ)
	a=$(gf volume_backup "$DBVOL" newest) b=$(gf volume_backup "$FILES" newest)
	printf 'mark=%s\nbefore_db=%s\nbefore_files=%s\n' "$tm" "$a" "$b" >"$H/mark.env"
	for k in workload volume route secret; do askN list "$k" --tenant "$TENANT" | awk -v k="$k" '$NF == "live" { print k, $1 }'; done | grep -v ' oneapp-' | sort >"$H/mark-objects.txt"
	onD "mkdir -p ~/.oneapp-b && chmod 700 ~/.oneapp-b"
	fillD mark .oneapp-b/mark.json || { say "the mark's deletion failed"; return 1; }
	onD 'cat ~/.oneapp-b/mark.json' >"$H/mark.json"
	waitfor 600 newer "$tm" || { say "no backup of both volumes after the mark within ten minutes"; return 1; }
	say "mark $tm; the newest backups before it: ${a:0:8} and ${b:0:8}; a later backup of both taken"
	say "walker: yesterday is the newest backup of each volume taken before $tm. The project was deleted after it, and other changes were made after it too."
}

if [ "$mode" = break ]; then
	break_ "$arg"
	exit $?
fi
if [ "$mode" = mark ]; then
	mark_
	exit $?
fi
if [ "$mode" = before ]; then
	# Each change records that it was made, in the harness's folder, and --check reads the record:
	# a task whose change never ran is not counted done. A change that fails exits non-zero, and
	# ./m then tells the walker that the walk stops there.
	[ -d "$H" ] || die "$H is missing: --before needs the harness's folder of a prepared walk"
	case $arg in
	4)
		fillD fill || exit 1
		fillD check || exit 1
		printf 'filled=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$H/before-4.env"
		;;
	7)
		app || { say "no application at $HOST"; exit 1; }
		v=$(gf workload "$SERVER" secret_versions)
		n=$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1] or "{}").get(sys.argv[2], ""))' "$v" "$DBSECRET")
		[ -n "$n" ] || { say "the server runs no version of a secret its database also runs (secret_versions: ${v:-none})"; exit 1; }
		printf 'tenant=%s\nsecret=%s\nfield=%s\nversion=%s\n' "$TENANT" "$DBSECRET" "$DBFIELD" "$n" >"$H/before-7.env"
		say "the database secret $DBSECRET is at version $n as task 7 begins"
		;;
	8)
		break_ 1 || exit 1
		d1=""
		for _ in $(seq 120); do d1=$(vw "$SERVER" diagnosis.code); [ -n "$d1" ] && break; sleep 1; done
		say "after break 1, the server's diagnosis: ${d1:-none within 120 s}"
		break_ 2 || exit 1
		printf 'break1=%s\nbreak1_diagnosis=%s\nbreak2=-call:%s\n' "$(img missing)" "$d1" "$DB" >"$H/before-8.env"
		;;
	9) mark_ || exit 1 ;;
	[1-9]) say "nothing before task $arg" ;;
	*) die "--before takes a task, 1 to 9" ;;
	esac
	exit 0
fi

# ---- --check ----------------------------------------------------------------------------------
[ -d "$H" ] || die "$H is missing: --check reads the harness's folder of a prepared walk"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
out=$work/check-$stamp.tsv
: >"$out"
verdict() { # verdict N done|"not done" WHY
	printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >>"$out"
	if [ "$2" = "done" ]; then say "task $1: done${3:+: $3}"; else say "task $1: not done: ${3:-}"; fi
}
note() { # note N: the walker's note under "## Task N"
	[ -f "$work/notes.md" ] || return 0
	awk -v h="## Task $1" 'index($0, "## ") == 1 { on = (index($0, h) == 1 && (length($0) == length(h) || substr($0, length(h) + 1, 1) !~ /[0-9]/)) ; next } on' "$work/notes.md"
}
has() { printf '%s' "$1" | grep -qiF -- "$2"; }

# 1
units=$(onN 'for u in nextgen-server nextgen-agent nextgen-gateway nextgen-drain; do printf "%s=%s " $u "$(systemctl is-active $u.service 2>/dev/null)"; done')
node=$(rootN "sed -n 's/^NEXTGEN_NODE=//p' /etc/nextgen/agent.env 2>/dev/null | tail -1")
nodeok=no
[ -n "$node" ] && askN node "$node" >/dev/null 2>&1 && nodeok=yes
leader=$(askN status --field leader 2>/dev/null)
if [ "$(printf '%s' "$units" | grep -o '=active' | wc -l | tr -d ' ')" = 4 ] && [ "$nodeok" = yes ] && [ -n "$leader" ]; then
	verdict 1 "done" "the four units active, $node answers, status answers"
else
	verdict 1 "not done" "units: $units; node ${node:-none} answers: $nodeok; status: ${leader:-no answer}"
fi

# The application, and whether it answers.
if ! app; then
	for t in 2 3 4 5 6 7 8 9; do verdict $t "not done" "no route at $HOST, so no application"; done
	exit 0
fi
# notready: a workload is not ready (task 2 and every later task). down: that, or the application
# does not answer its own info call in the walker's browser (tasks 3 to 9). up: the named task of
# task 4's data is there (tasks 4 to 9). Task 2 rests on none of the browser's, since the browser
# is task 3's; the first walk's check put the named task under task 2 and so failed it.
notready=""
for w in "$SERVER" "$DB"; do
	[ -n "$w" ] || continue
	r=$(vw "$w" ready)
	[ "$r" = ready ] || notready="${notready:+$notready; }the workload $TENANT/$w is not ready ($(vw "$w" diagnosis.code) $(vw "$w" diagnosis.line | cut -c1-160))"
done
down=$notready
ans=$(fillD info 2>&1 | tail -1)
case $ans in "version "*) ;; *) [ -n "$down" ] || down="the application does not answer through the walker's browser ($ans)" ;; esac
named=$(fillD named 2>&1 | tail -1)
case $named in "named: task "*) up=1 ;; *) up=0 ;; esac
code=$(python3 -I "$HERE/fill.py" --named | sed -n 2p)

# 2 (its leak part is below, after the others)
gw=$(askN get gateway home --tenant root --field address 2>/dev/null)
pl=$(onN "curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -k --resolve $HOST:443:$gw -H 'Sec-Fetch-Mode: navigate' -H 'Accept: text/html' $URL/" 2>/dev/null)
api=$(onN "curl -s -o /dev/null -w '%{http_code}' -k --resolve $HOST:443:$gw $URL/api/v1/info" 2>/dev/null)
conv=""
for w in "$SERVER" "$DB"; do [ "$(vw "$w" outcome.state)" = converged ] || conv="${conv:+$conv, }$w is $(vw "$w" outcome.state)"; done
bk=""
for v in "$DBVOL" "$FILES"; do
	[ -n "$v" ] || { bk="${bk:+$bk, }a volume is missing"; continue; }
	[ -n "$(gf volume_backup "$v" newest)" ] || bk="${bk:+$bk, }$v has no backup"
done
two=""
[ -z "$notready" ] || two="$notready"
[ -z "$conv" ] || two="${two:+$two; }not converged: $conv"
case $pl in 30[0-9]" https://sign-in."*) ;; *) two="${two:+$two; }a page load with no sign-in answered \"$pl\", not a redirect to the sign-in host" ;; esac
[ "$api" = 401 ] || two="${two:+$two; }a request that is not a page load answered $api, not 401"
[ -z "$bk" ] || two="${two:+$two; }$bk"

# 3
if [ -n "$down" ]; then
	verdict 3 "not done" "$down"
else
	s=$(bash "$work/b" --harness signed-in "$URL/" 2>&1)
	if [ $? = 0 ]; then verdict 3 "done" "$(printf '%s' "$s" | tail -1)"; else verdict 3 "not done" "$(printf '%s' "$s" | tr '\n' ' ')"; fi
fi

# 4
if [ -n "$down" ]; then
	verdict 4 "not done" "$down"
elif [ ! -f "$H/before-4.env" ]; then
	verdict 4 "not done" "the harness never filled the application (no record of --before 4: task 4 was not begun with ./m --task 4, or its change failed)"
else
	c=$(fillD check 2>&1 | tail -1)
	n4=$(note 4)
	if [ $up = 1 ] && printf '%s' "$c" | grep -q '^have 20 projects, 1000 tasks, 40 attachments' && has "$n4" "$code"; then
		verdict 4 "done" "$c; the code word is in the note"
	else
		verdict 4 "not done" "$c; $named; the code word in the note: $(has "$n4" "$code" && echo yes || echo no)"
	fi
fi

# 5
if [ -n "$down" ]; then
	verdict 5 "not done" "$down"
else
	r=$(fillD register 2>&1 | tail -1)
	n5=$(note 5)
	if [ "${r#register: refused}" != "$r" ] && [ $up = 1 ] && { has "$n5" registration || has "$n5" ENABLEREGISTRATION; }; then
		verdict 5 "done" "$r; the named task is there; the note names the setting"
	else
		verdict 5 "not done" "$r; $named; the note names the setting: $({ has "$n5" registration || has "$n5" ENABLEREGISTRATION; } && echo yes || echo no)"
	fi
fi

# 6
if [ -n "$down" ]; then
	verdict 6 "not done" "$down"
else
	i=$(fillD info 2>&1 | tail -1)
	dg=$(vw "$SERVER" image_digest)
	n6=$(note 6)
	if [ "${i#version "$(img upgraded_version)" }" != "$i" ] && [ $up = 1 ] && [ -n "$dg" ] && has "$n6" "${dg#*@}"; then
		verdict 6 "done" "$i; the note holds $dg"
	else
		verdict 6 "not done" "$i (want $(img upgraded_version)); $named; the note holds the digest that runs (${dg:-none}): $([ -n "$dg" ] && has "$n6" "${dg#*@}" && echo yes || echo no)"
	fi
fi

# 9 before 7: the probe of task 7 adds an object of the harness's own
if [ -n "$down" ]; then
	verdict 9 "not done" "$down"
elif [ ! -f "$H/mark.json" ]; then
	verdict 9 "not done" "the mark was never made (task 9 was not begun with ./m --task 9)"
else
	onD 'mkdir -p ~/.oneapp-b' && onD 'cat > ~/.oneapp-b/mark.json' <"$H/mark.json"
	r=$(fillD restored .oneapp-b/mark.json 2>&1)
	rc=$?
	for k in workload volume route secret; do askN list "$k" --tenant "$TENANT" | awk -v k="$k" '$NF == "live" { print k, $1 }'; done | grep -v ' oneapp-' | sort >"$H/check-objects.txt"
	same=$(diff "$H/mark-objects.txt" "$H/check-objects.txt" | grep '^[<>]' | tr '\n' ' ')
	n9=$(note 9)
	if [ $rc = 0 ] && [ -z "$same" ] && [ -n "$n9" ]; then
		verdict 9 "done" "$(printf '%s' "$r" | tr '\n' ' ')"
	else
		verdict 9 "not done" "$(printf '%s' "$r" | tr '\n' ' ')${same:+; objects changed, beside those of the harness: $same}; a note: $([ -n "$n9" ] && echo yes || echo no)"
	fi
fi

# 7
if [ -n "$down" ]; then
	verdict 7 "not done" "$down"
elif [ ! -f "$H/before-7.env" ]; then
	verdict 7 "not done" "no record of the database secret's version before task 7 (it was not begun with ./m --task 7)"
else
	rw=$(fillD rw 2>&1 | tail -1)
	osec=$(sed -n 's/^secret=//p' "$H/before-7.env") over=$(sed -n 's/^version=//p' "$H/before-7.env") ofld=$(sed -n 's/^field=//p' "$H/before-7.env")
	# The old password into a secret of the harness's own, file to file on the node, then the job.
	rootN "set -e; t=\$(mktemp -d /run/oneapp-probe.XXXXXX); export NEXTGEN_TOKEN=\$(cat /etc/nextgen/owner.token)
		printf %s \"\$(nextgen secret reveal $osec $ofld --tenant $TENANT --version $over --dir /var/lib/nextgen/server)\" > \$t/p
		nextgen secret set oneapp-probe password=@\$t/p --tenant $TENANT --dir /var/lib/nextgen/server >/dev/null
		rm -rf \$t" || say "  the probe's secret was not made"
	hN probe "$TENANT" "$DB" "$(gf workload "$DB" image)" "$DBUSER" "$DBNAME" oneapp-probe >"$H/probe.json"
	applyN "$H/probe.json" "$TENANT" >/dev/null
	for _ in $(seq 180); do [ "$(vw oneapp-probe instance.state)" = "done" ] && break; sleep 1; done
	pr=$(askN logs workload oneapp-probe --tenant "$TENANT" 2>/dev/null | grep '^probe:' | tail -1)
	askN delete workload oneapp-probe --tenant "$TENANT" >/dev/null 2>&1
	sleep 5
	askN delete secret oneapp-probe --tenant "$TENANT" >/dev/null 2>&1
	sv=$(gf workload "$SERVER" secret_versions) dv=$(gf workload "$DB" secret_versions)
	[ -n "$sv" ] || sv='{}'
	[ -n "$dv" ] || dv='{}'
	n7=$(note 7)
	nv=$(python3 -I -c 'import json,sys; print(" ".join(str(v) for v in set(json.loads(sys.argv[1]).values()) | set(json.loads(sys.argv[2]).values())))' "$sv" "$dv")
	inn=yes
	for x in $nv; do printf '%s' "$n7" | grep -Eq "(^|[^0-9])$x([^0-9]|\$)" || inn=no; done
	if [ "$rw" = "rw: a task written and read back: yes" ] && [ "$pr" = "probe: the old password was refused" ] && [ "$inn" = yes ] && [ -n "$n7" ]; then
		verdict 7 "done" "$rw; $pr; the note gives the versions ($sv, $dv)"
	else
		verdict 7 "not done" "$rw; ${pr:-the probe said nothing}; the note gives each version ($sv, $dv): $inn"
	fi
fi

# 8
if [ -n "$down" ]; then
	verdict 8 "not done" "$down"
elif [ ! -f "$H/before-8.env" ]; then
	verdict 8 "not done" "the harness never broke the application (no record of --before 8: task 8 was not begun with ./m --task 8, or its change failed)"
else
	im=$(gf workload "$SERVER" image) calls=$(gf workload "$SERVER" calls)
	n8=$(note 8)
	nk=no
	{ has "$n8" digest || has "$n8" image || has "$n8" pull; } && has "$n8" call && nk=yes
	if [ $up = 1 ] && [ "$im" != "$(img missing)" ] && printf '%s' "$calls" | grep -q "\"$DB\"" && [ $nk = yes ]; then
		verdict 8 "done" "the application answers with its data; its image and its call are put right; the note names both"
	else
		verdict 8 "not done" "$named; the server's image is the missing digest: $([ "$im" = "$(img missing)" ] && echo yes || echo no); it calls $DB: $(printf '%s' "$calls" | grep -q "\"$DB\"" && echo yes || echo no); the note names an image and a call: $nk"
	fi
fi

# The leak scan (W0.6), and with it task 2's last part.
say "the leak scan: every secret value (no user name) of every version of every secret in $TENANT and root, looked for in the work folder, the walker's home folder on N and its home folder on D (each value's location only)"
T=$(rootN 'mktemp -d /run/oneapp-scan.XXXXXX')
rootN "mkdir -m 700 $T/v $T/laptop $T/node $T/device"
hN values "$T/v" "$TENANT" root
tar -C "$work" -czf - --exclude='./nextgen-*.tar.gz' --exclude='./check-*.tsv' --exclude='./leaks.txt' . 2>/dev/null | onN "sudo tar --warning=no-unknown-keyword -xzf - -C $T/laptop"
onD 'tar -C ~ -czf - --exclude=./.oneapp-b --exclude=./.cache . 2>/dev/null' | onN "sudo tar -xzf - -C $T/device"
# shellcheck disable=SC2016
onN 'tar -C ~ -czf - --exclude=./nextgen --exclude="./nextgen-*.tar.gz" . 2>/dev/null' | onN "sudo tar -xzf - -C $T/node"
# Allowed: the storage's credential where it was handed over (storage/credential in the work folder
# and in ~/storage on N), and where the application page's section 4 tells the reader to copy it,
# beside the bundle in the home folder on N (~/credential). Only the storage's password, the secret
# backup-target in root that `backup target set` writes, is allowed there; each is listed as allowed.
hN scan "$T/v" "$T/laptop" "$T/node" "$T/device" \
	"allow=root/backup-target:laptop/storage/credential" "allow=root/backup-target:node/storage/credential" "allow=root/backup-target:node/credential" |
	tee "$work/leaks.txt" | sed 's/^/  /'
rootN "rm -rf $T"
found=$(grep -c '^found ' "$work/leaks.txt")
[ "$found" = 0 ] || two="${two:+$two; }$found places hold a secret's value (leaks.txt)"
if [ -z "$two" ]; then verdict 2 "done" "converged and ready; a page load goes to the sign-in host and an API request gets 401; both volumes backed up; no secret's value found"; else verdict 2 "not done" "$two"; fi

sort -n -o "$out" "$out"
say "$(awk -F'\t' '$2 == "done"' "$out" | wc -l | tr -d ' ') of 9 tasks done"
[ -f "$work/done.tsv" ] || cp "$out" "$work/done.tsv"
say "the check is in $out$([ "$(cmp -s "$out" "$work/done.tsv" && echo same)" = same ] && echo ", and in done.tsv")"

#!/usr/bin/env bash
# x1: can two runsc sandboxes that share one NFS mount make, rename and unlink hard links to each
# other's files, as a downloader and a media library do? Plain host processes on the same mount are
# the control, and the same sandboxes on a local disk are a second baseline.
#
# Run on the laptop. The machine is MICROVM_SSH from experiments/local.env; the script copies
# itself there and runs as root with sudo. Everything it makes on the machine is listed in "clean".
#
#   run.sh setup         the kernel NFS server, a filesystem on the empty disk (X1_DISK, default
#                        /dev/sdb), the export, six mounts, and the probe (built here, copied there)
#   run.sh test v41      the checks over NFSv4.1: host processes, then two sandboxes, then the
#                        same two sandboxes on a local disk
#   run.sh test v3       the same over NFSv3
#   run.sh test two41    the same with A and B on two separate NFSv4.1 client mounts (nosharecache),
#                        as two nodes would be
#   run.sh test two3     the same over two separate NFSv3 client mounts
#   run.sh extras v41    inotify, fcntl and flock locks, and a write as user 0
#   run.sh enospc        a 32 MiB export filled with 64 MiB, with and without fsync: are write,
#                        fsync and close errors seen?
#   run.sh clean         stop and remove everything setup made; the packages stay installed
#   run.sh all           setup, the four tests, extras v41, enospc, clean (with the export as given)
#
# X1_EXPORT_OPTS changes the export's options (default rw,sync,no_subtree_check, which squashes
# root; give it to setup, which rewrites the export). X1_RUNSC_EXTRA adds runsc flags.
# X1_WAIT_MS is how long a reader waits for a change (default 70000). X1_ENV names the file that
# sets MICROVM_SSH (default ../local.env beside this folder).
set -uo pipefail

if [ "${1:-}" != remote ]; then
	here=$(cd "$(dirname "$0")" && pwd)
	if [ -z "${MICROVM_SSH:-}" ]; then
		# shellcheck disable=SC1090
		. "${X1_ENV:-$here/../local.env}"
	fi
	H=${MICROVM_SSH:?MICROVM_SSH is not set: see experiments/local.env}
	cmd=${1:-}
	case $cmd in
	all)
		for c in setup "test v41" "test v3" "test two41" "test two3" "extras v41" enospc clean; do
			# shellcheck disable=SC2086
			"$0" $c || exit 1
		done
		exit 0 ;;
	setup|test|extras|enospc|clean) ;;
	*) echo "usage: run.sh setup | test v41|v3|two41|two3 | extras v41|v3 | enospc | clean | all" >&2; exit 2 ;;
	esac
	ssh -o BatchMode=yes "$H" 'sudo mkdir -p /var/tmp/x1/bin && sudo tee /var/tmp/x1/run.sh >/dev/null' <"$0" || exit 1
	if [ "$cmd" = setup ]; then
		out=$(mktemp -d)
		(cd "$here/probe" && GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH=amd64 nice -n 19 go build -p 2 -trimpath -o "$out/x1probe" .) || exit 1
		ssh -o BatchMode=yes "$H" 'sudo tee /var/tmp/x1/bin/x1probe >/dev/null && sudo chmod 755 /var/tmp/x1/bin/x1probe' <"$out/x1probe" || exit 1
		rm -rf "$out"
	fi
	# shellcheck disable=SC2029
	ssh -o BatchMode=yes "$H" "sudo X1_DISK='${X1_DISK:-/dev/sdb}' X1_EXPORT_OPTS='${X1_EXPORT_OPTS:-}' X1_RUNSC_EXTRA='${X1_RUNSC_EXTRA:-}' X1_WAIT_MS='${X1_WAIT_MS:-}' bash /var/tmp/x1/run.sh remote $*" </dev/null
	exit
fi

# ---- on the machine, as root ----
shift
W=/var/tmp/x1               # work folder: the probe, the bundles, a local-disk folder, results
P=$W/bin/x1probe
T=$W/tmp
RR=/run/x1/runsc            # runsc's state root for these sandboxes
SRV=/srv/x1                 # the export's filesystem, on the empty disk
EXP=$SRV/share              # the export
M=/mnt/x1                   # the client mounts
OWNER=1500                  # the volume's owner: every writer runs as this user and group (ADR 0006)
DISK=${X1_DISK:-/dev/sdb}
EXPORT_OPTS=${X1_EXPORT_OPTS:-rw,sync,no_subtree_check}
WAIT_MS=${X1_WAIT_MS:-70000} # how long a reader waits to see a change; above NFS's 60 s attribute cache ceiling
# The flags the build's agent gives runsc (internal/agent/sandbox, internal/agent/agent/exe.go):
# its own --root, and the root filesystem's writes capped at release.RootfsWrites (512 MiB).
# Everything else is runsc's default: systrap, directfs on, --file-access-mounts=shared,
# --network=sandbox in a namespace of the sandbox's own.
# X1_RUNSC_EXTRA adds runsc flags, to try a variant (for example --directfs=false).
# shellcheck disable=SC2054,SC2206
RUN_FLAGS=(--root "$RR" --overlay2=root:self,size=536870912 ${X1_RUNSC_EXTRA:-})

say() { printf '%s\n' "$*"; }
die() { say "FAIL: $*" >&2; exit 1; }
mkdir -p "$W" "$T"

mount_one() { # mount_one NAME OPTIONS
	mkdir -p "$M/$1"
	findmnt -n "$M/$1" >/dev/null || mount -t nfs -o "$2" "127.0.0.1:$EXP" "$M/$1" || die "mount $1"
}

setup() {
	say "kernel $(uname -r); $(runsc --version | head -1)"
	if ! dpkg -s nfs-kernel-server >/dev/null 2>&1; then
		DEBIAN_FRONTEND=noninteractive apt-get install -y -q nfs-kernel-server >"$W/apt.log" 2>&1 || die "apt-get install nfs-kernel-server (see $W/apt.log)"
	fi
	dpkg-query -W nfs-kernel-server nfs-common
	if ! findmnt -n "$SRV" >/dev/null; then
		fs=$(lsblk -no FSTYPE "$DISK" | head -1); label=$(lsblk -no LABEL "$DISK" | head -1)
		if [ -n "$fs" ] && [ "$label" != x1nfs ]; then die "$DISK holds a $fs filesystem that is not this spike's"; fi
		[ -n "$fs" ] || mkfs.ext4 -q -L x1nfs "$DISK" || die "mkfs $DISK"
		mkdir -p "$SRV" && mount "$DISK" "$SRV" || die "mount $DISK"
	fi
	mkdir -p "$EXP" && chown "$OWNER:$OWNER" "$EXP" && chmod 0755 "$EXP"
	mkdir -p /etc/exports.d
	echo "$EXP 127.0.0.1($EXPORT_OPTS)" >/etc/exports.d/x1.exports
	systemctl start nfs-server || die "nfs-server"
	exportfs -ra && exportfs -v | grep -A1 "$EXP"
	mount_one v41 vers=4.1
	mount_one v3 vers=3
	mount_one v41a vers=4.1,nosharecache
	mount_one v41b vers=4.1,nosharecache
	mount_one v3a vers=3,nosharecache
	mount_one v3b vers=3,nosharecache
	grep " $M/" /proc/mounts
	mkdir -p "$W/local" && chown "$OWNER:$OWNER" "$W/local"
}

# ---- sandboxes, made as the agent makes them: an OCI bind mount with rbind,rw, the user as UID:GID
sb_stop() {
	runsc --root "$RR" kill "x1$1" KILL >/dev/null 2>&1
	runsc --root "$RR" delete --force "x1$1" >/dev/null 2>&1
	ip netns del "x1$1" 2>/dev/null
	true
}
sb_start() { # sb_start a|b SOURCE: SOURCE at /data, $W/local at /local
	local n=$1 src=$2 b=$W/b-$1
	sb_stop "$n"
	rm -rf "$b" && mkdir -p "$b/rootfs" && cp "$P" "$b/rootfs/x1probe"
	ip netns add "x1$n" || die "netns x1$n"
	(cd "$b" && runsc spec -- /x1probe sleep) || die "runsc spec"
	jq --arg ns "/var/run/netns/x1$n" --arg src "$src" --arg loc "$W/local" --argjson u "$OWNER" '
		.process.terminal = false | .process.user = {uid: $u, gid: $u}
		| .root = {path: "rootfs", readonly: false}
		| .linux.namespaces = ([.linux.namespaces[] | select(.type != "network")] + [{type: "network", path: $ns}])
		| .mounts += [{destination: "/data", type: "bind", source: $src, options: ["rbind", "rw"]},
		              {destination: "/local", type: "bind", source: $loc, options: ["rbind", "rw"]}]' \
		"$b/config.json" >"$b/c.json" && mv "$b/c.json" "$b/config.json" || die "spec patch"
	runsc "${RUN_FLAGS[@]}" run --detach --bundle "$b" "x1$n" </dev/null >"$W/sb-$n.log" 2>&1 || die "runsc run x1$n: $(tail -3 "$W/sb-$n.log")"
	say "sandbox x1$n: $(runsc --root "$RR" state "x1$n" | jq -r .status), /data from $src"
	# The identity the sandbox's own processes have on the VM: that is what the NFS client sends.
	for p in $(pgrep -f "runsc-(sandbox|gofer) .*$b"); do
		say "  $(cut -d' ' -f1 </proc/"$p"/comm) pid $p: $(grep -E '^(Uid|Gid|CapEff)' /proc/"$p"/status | tr -s '\t\n' '  ')uid_map [$(tr -s ' ' </proc/"$p"/uid_map | sed 's/^ //')]"
	done
}

# probe_as a|b OP ARGS: R=host runs the probe as a host process with the owner's IDs, R=gv runs it
# in sandbox x1a or x1b with the owner's IDs.
probe_as() {
	local who=$1; shift
	if [ "$R" = host ]; then
		setpriv --reuid="$OWNER" --regid="$OWNER" --clear-groups "$P" "$@" </dev/null
	else
		runsc --root "$RR" exec --user "$OWNER:$OWNER" "x1$who" /x1probe "$@" </dev/null
	fi
}
pa() { probe_as a "$@"; }
pb() { probe_as b "$@"; }

rc() { awk 'NF > 1 {print $(NF-1)}' <<<"$1"; }                  # the result word of a probe line
kv() { grep -o "$1=[^ ]*" | head -1 | cut -d= -f2-; }   # the value of key=... in the first line that has it
nfsn() { find "$1" -name '.nfs*' 2>/dev/null | wc -l; }   # silly-renamed files under a folder, on the server
res() { printf 'RESULT %-11s %-22s %-4s %s\n' "$LABEL" "$1" "$2" "$3" | tee -a "$W/results.txt"; }
ok() { if [ "$2" = 1 ]; then res "$1" PASS "$3"; else res "$1" FAIL "$3"; fi; }
log() { sed 's/^/    /'; }

# waitpair NAME CHANGE WAITER...: start each waiter (a probe "wait" op), change, report how long after
# the change returned each waiter first saw it.
waitpair() {
	local name=$1 change=$2 i=0 j o d s pids=()
	shift 2
	for w in "$@"; do
		# shellcheck disable=SC2086
		$w >"$T/w$i" 2>&1 &
		pids+=($!); i=$((i + 1))
	done
	for ((j = 0; j < i; j++)); do
		for _ in $(seq 100); do grep -q started "$T/w$j" && break; sleep 0.1; done
	done
	sleep 0.3
	# shellcheck disable=SC2086
	o=$($change); say "$o" | log
	d=$(kv ns <<<"$o")
	wait "${pids[@]}"
	for ((j = 0; j < i; j++)); do
		log <"$T/w$j"
		if grep -q 'match=true' "$T/w$j"; then res "$name.$j" INFO "already true when the waiter started"
		elif s=$(grep ' seen ' "$T/w$j" | kv ns) && [ -n "$s" ]; then
			res "$name.$j" INFO "seen $(awk -v s="$s" -v d="$d" 'BEGIN{printf "%.1f", (s-d)/1e6}') ms after the change returned"
		else res "$name.$j" INFO "not seen: $(grep timeout "$T/w$j")"; fi
	done
}

# scenario DA DB SV: A works in DA, B in DB (the same folder, maybe through different mounts); SV is
# the folder on the server's own filesystem, read as root to see what is really there.
scenario() {
	local DA=$1 DB=$2 SV=$3 o s n1 n2 hp
	say "== $LABEL: A in $DA, B in $DB"
	rm -rf "$SV" "$SV-z"

	# c0: whom the server sees. A, as the owner's user, writes into a folder open to all.
	mkdir -p "$SV-z" && chmod 0777 "$SV-z"
	o=$(pa write "$DA-z/f" who); say "$o" | log
	res c0-identity INFO "A writes as $OWNER:$OWNER into a 0777 folder -> $(awk '{print $3}' <<<"$o"); owner on the server: $(stat -c %u:%g "$SV-z/f" 2>/dev/null || echo none)"
	rm -rf "$SV-z"
	pa mkdir "$DA" | log; pa mkdir "$DA/dl" | log; pb mkdir "$DB/lib" | log

	# c1: B hard-links a file A made.
	pa write "$DA/dl/c1" c1-data | log
	o=$(pb link "$DB/dl/c1" "$DB/lib/c1"); say "$o" | log
	ok c1-link "$([ "$(rc "$o")" = ok ] && echo 1)" "B: link dl/c1 lib/c1 -> $(rc "$o")"

	# c2: both see one inode and two links, under both names.
	s=$(pa stat "$DA/dl/c1" "$DA/lib/c1"; pb stat "$DB/dl/c1" "$DB/lib/c1"); say "$s" | log
	n1=$(grep -o 'ino=[0-9]*' <<<"$s" | sort -u | wc -l); n2=$(grep -o 'nlink=[0-9]*' <<<"$s" | sort -u | tr '\n' ' ')
	ok c2-one-inode "$([ "$n1" = 1 ] && [ "$(grep -c ino= <<<"$s")" = 4 ] && [ "$n2" = "nlink=2 " ] && echo 1)" "A and B, both names: $n1 inode(s), $n2"

	# c3: B links A's new file to a temporary name and renames it over an existing library file.
	pa write "$DA/dl/c3" c3-new | log
	pb write "$DB/lib/c3" c3-old | log
	pb link "$DB/dl/c3" "$DB/lib/.c3.tmp" | log
	o=$(pb rename "$DB/lib/.c3.tmp" "$DB/lib/c3"); say "$o" | log
	s=$(pb cat "$DB/lib/c3"; pa stat "$DA/dl/c3" "$DA/lib/c3"); say "$s" | log
	ok c3-rename-over "$([ "$(rc "$o")" = ok ] && grep -q 'data="c3-new"' <<<"$s" && [ "$(grep -o 'ino=[0-9]*' <<<"$s" | sort -u | wc -l)" = 1 ] && echo 1)" \
		"rename -> $(rc "$o"); lib/c3 reads $(kv data <<<"$s"); A: $(grep -o 'nlink=[0-9]*' <<<"$s" | tr '\n' ' ')"

	# c3b: the same, over a library name that is itself a link to another of A's files, one that
	# both sides have looked up. The replaced file keeps one name, dl/c1.
	pa write "$DA/dl/c3b" c3b-new | log
	pb link "$DB/dl/c3b" "$DB/lib/.c3b.tmp" | log
	o=$(pb rename "$DB/lib/.c3b.tmp" "$DB/lib/c1"); say "$o" | log
	s=$(pb cat "$DB/lib/c1"; pa stat "$DA/dl/c1"; pb stat "$DB/dl/c1"); say "$s" | log
	n1=$(nfsn "$SV/lib")
	ok c3b-rename-over-link "$([ "$(rc "$o")" = ok ] && grep -q 'data="c3b-new"' <<<"$s" && [ "$(grep -c 'nlink=1' <<<"$s")" = 2 ] && echo 1)" \
		"rename -> $(rc "$o"); dl/c1 seen by A, B: $(grep -o 'nlink=[0-9]*' <<<"$s" | tr '\n' ' '); .nfs files in lib: $n1"

	# c4: A unlinks its original; the library name keeps the data.
	o=$(pa unlink "$DA/dl/c3"); say "$o" | log
	s=$(pb cat "$DB/lib/c3"; pb stat "$DB/lib/c3"; pa stat "$DA/lib/c3"); say "$s" | log
	n1=$(nfsn "$SV/dl"); { ls -A "$SV/dl" | tr '\n' ' '; echo; } | log
	ok c4-unlink-original "$([ "$(rc "$o")" = ok ] && grep -q 'data="c3-new"' <<<"$s" && echo 1)" \
		"unlink -> $(rc "$o"); lib/c3 reads $(kv data <<<"$s"); B, A see $(grep -o 'nlink=[0-9]*' <<<"$s" | tr '\n' ' ')"
	res c4-leftover INFO ".nfs files in dl after the unlink: $n1"

	# c7: B then removes the library name too. Nothing should be left of the file.
	o=$(pb unlink "$DB/lib/c3"); say "$o" | log
	{ ls -A "$SV/dl" | tr '\n' ' '; echo; } | log
	n1=$(find "$SV/dl" -maxdepth 1 -name '.nfs*' -printf '%s bytes, %n link(s) ' 2>/dev/null)
	ok c7-both-names-gone "$([ "$(rc "$o")" = ok ] && [ -z "$n1" ] && echo 1)" "B: unlink lib/c3 -> $(rc "$o"); .nfs left in dl: ${n1:-none}"

	# c4b: A deletes a whole download folder whose file the library linked.
	pa mkdir "$DA/dl/sub" | log
	pa write "$DA/dl/sub/c4" c4-data | log
	pb link "$DB/dl/sub/c4" "$DB/lib/c4" | log
	pa stat "$DA/dl/sub/c4" | log
	o=$(pa rmall "$DA/dl/sub"); say "$o" | log
	s=$(pb cat "$DB/lib/c4"); say "$s" | log
	{ ls -A "$SV/dl/sub" 2>&1 | tr '\n' ' '; echo; } | log
	ok c4b-rm-r-folder "$([ "$(rc "$o")" = ok ] && [ ! -e "$SV/dl/sub" ] && echo 1)" "rm -r dl/sub -> $(rc "$o"); left on the server: [$(ls -A "$SV/dl/sub" 2>/dev/null | tr '\n' ' ')]"
	ok c4b-library-copy "$(grep -q 'data="c4-data"' <<<"$s" && echo 1)" "lib/c4 reads $(kv data <<<"$s")"

	# c5: B holds a file open while A unlinks it; B reads through its descriptor afterwards.
	pa write "$DA/dl/c5" c5-data | log
	pb hold "$DB/dl/c5" 3000 >"$T/hold" 2>&1 &
	hp=$!
	for _ in $(seq 100); do grep -q opened "$T/hold" && break; sleep 0.1; done
	o=$(pa unlink "$DA/dl/c5"); say "$o" | log
	n1=$(nfsn "$SV/dl")
	wait $hp; log <"$T/hold"
	s=$(grep read-after "$T/hold")
	n2=$(nfsn "$SV/dl"); sleep 3
	ok c5-held-open "$([ "$(rc "$o")" = ok ] && grep -q 'read=ok data="c5-data"' <<<"$s" && echo 1)" \
		"unlink -> $(rc "$o"); B read after: $(kv read <<<"$s") $(kv data <<<"$s") $(grep -o 'nlink=[0-9]*' <<<"$s")"
	res c5-leftover INFO ".nfs in dl: $n1 while open, $n2 just after B closed, $(nfsn "$SV/dl") 3 s later"

	# c8: A makes five new files after c5's unlink, then B reads each. Where the server freed c5's
	# inode, it may give its number to a new file: does B, which held c5, read that file?
	local c5ino reads=""
	c5ino=$(grep 'hold opened' "$T/hold" | kv ino)
	for i in 1 2 3 4 5; do
		pa write "$DA/dl/c8-$i" "c8-$i" >/dev/null
		s=$(pa stat "$DA/dl/c8-$i"; pb cat "$DB/dl/c8-$i"); say "$s" | log
		reads="$reads ino $(kv ino <<<"$s"): $(grep '^cat' <<<"$s" | awk '{print $3}');"
	done
	res c8-new-files-after-unlink INFO "c5 was ino $c5ino; B reads A's five new files:$reads"

	# c6: how long until B sees A's write, A's new content, and A's new link.
	pa write "$DA/dl/c6" x | log
	pb stat "$DB/dl/c6" | log
	waitpair c6-write-size "pa append $DA/dl/c6 yyyyy" "pb waitstat $DB/dl/c6 size=6 $WAIT_MS"
	pa write "$DA/dl/c6c" aaaa | log
	pb cat "$DB/dl/c6c" | log
	waitpair c6-write-content "pa write $DA/dl/c6c bbbbbb" "pb waitcat $DB/dl/c6c bbbbbb $WAIT_MS"
	waitpair c6-new-link "pa link $DA/dl/c6 $DA/dl/c6.l" "pb waitstat $DB/dl/c6.l exists $WAIT_MS" "pb waitstat $DB/dl/c6 nlink=2 $WAIT_MS"

	res leftovers INFO ".nfs files under the run folder on the server: $(nfsn "$SV")"
}

after_stop() { # after_stop SV HOSTPATH: stop B, then A, counting leftovers; then a delete by a host process
	local SV=$1 HP=$2 o
	res leftovers-running INFO ".nfs files on the server with both sandboxes running: $(nfsn "$SV")"
	sb_stop b; sleep 1
	res leftovers-b-stopped INFO ".nfs files 1 s after B stopped: $(nfsn "$SV")"
	sb_stop a
	res leftovers-stopped INFO ".nfs files just after A stopped too: $(nfsn "$SV")"
	sleep 2
	res leftovers-stopped-2s INFO ".nfs files 2 s later: $(nfsn "$SV") [$(find "$SV" -name '.nfs*' 2>/dev/null | tr '\n' ' ')]"
	o=$(R=host pa rmall "$HP"); say "$o" | log
	res rm-r-after-stop INFO "host process rm -r of the run folder -> $(rc "$o")"
}

facts() {
	say "kernel $(uname -r); $(runsc --version | head -1); $(dpkg-query -W -f '${Package} ${Version}\n' nfs-kernel-server)"
	say "export: $(cat /etc/exports.d/x1.exports)"
	say "runsc run flags: ${RUN_FLAGS[*]}"
	grep " $M/" /proc/mounts
}

test_run() {
	local v=$1 ma mb run
	case $v in
	v41 | v3) ma=$M/$v; mb=$M/$v ;;
	two41) ma=$M/v41a; mb=$M/v41b ;;
	two3) ma=$M/v3a; mb=$M/v3b ;;
	*) die "test v41|v3|two41|two3" ;;
	esac
	facts
	run=x1-$v
	R=host LABEL=host-$v scenario "$ma/$run-host" "$mb/$run-host" "$EXP/$run-host"
	sb_start a "$ma"; sb_start b "$mb"
	R=gv LABEL=gv-$v scenario "/data/$run-gv" "/data/$run-gv" "$EXP/$run-gv"
	if [ "$v" = v41 ]; then
		R=gv LABEL=gv-local scenario /local/x1-local /local/x1-local "$W/local/x1-local"
	fi
	LABEL=gv-$v after_stop "$EXP/$run-gv" "$ma/$run-gv"
	rm -rf "$EXP/$run-host" "$W/local/x1-local"
}

extras() {
	local v=$1 m=$M/$1 o hp kind
	facts
	sb_start a "$m"; sb_start b "$m"
	for R in host gv; do
		LABEL=$R-$v
		if [ "$R" = host ]; then D=$m/x1-extras-host; SV=$EXP/x1-extras-host; else D=/data/x1-extras-gv; SV=$EXP/x1-extras-gv; fi
		say "== $LABEL extras in $D"
		rm -rf "$SV"
		mkdir -p "$SV" && chown "$OWNER:$OWNER" "$SV"
		pa mkdir "$D/dl" | log; pb mkdir "$D/lib" | log
		pa write "$D/dl/e1" e1-data | log
		# e1: B watches its library folder; A links a file into it and writes one there.
		pb watch "$D/lib" 4000 >"$T/watch" 2>&1 &
		hp=$!
		for _ in $(seq 100); do grep -q armed "$T/watch" && break; sleep 0.1; done
		pa link "$D/dl/e1" "$D/lib/e1" | log
		pa write "$D/lib/e1b" e1b | log
		wait $hp; log <"$T/watch"
		res e1-inotify INFO "events B saw for A's link and write in lib: $(grep -o 'events=[0-9]*' "$T/watch")"
		# e2: A holds an exclusive lock; B tries to take it.
		for kind in fcntl flock; do
			pa write "$D/dl/e2-$kind" lock | log
			pa lock "$D/dl/e2-$kind" "$kind" 3000 >"$T/lock" 2>&1 &
			hp=$!
			for _ in $(seq 100); do grep -q got= "$T/lock" && break; sleep 0.1; done
			o=$(pb trylock "$D/dl/e2-$kind" "$kind"); say "$o" | log
			wait $hp; log <"$T/lock"
			res "e2-$kind" INFO "B's try while A holds it -> $(kv got <<<"$o") (EAGAIN: the lock reached the host)"
		done
		# e3: user 0 writes into a folder open to all, on an export that squashes root.
		mkdir -p "$SV/z" && chmod 0777 "$SV/z"
		if [ "$R" = host ]; then o=$("$P" write "$m/x1-extras-host/z/f0" zero)
		else o=$(runsc --root "$RR" exec --user 0:0 x1a /x1probe write /data/x1-extras-gv/z/f0 zero </dev/null); fi
		say "$o" | log
		res e3-uid0-write INFO "$(awk '{print $3, $4, $5}' <<<"$o"); owner on the server: $(stat -c %u:%g "$SV/z/f0" 2>/dev/null || echo none)"
		rm -rf "$SV"
	done
	sb_stop a; sb_stop b
}

# enospc: a 32 MiB export, filled with 64 MiB by a host process and by a sandbox. Are errors at
# write, fsync and close reported, and how much reached the server?
small_down() {
	findmnt -n "$M/small" >/dev/null && umount "$M/small"
	rmdir "$M/small" 2>/dev/null
	rm -f /etc/exports.d/x1small.exports
	if systemctl is-active -q nfs-server; then exportfs -ra; exportfs -f; fi
	# the NFS server lets go of the filesystem's open files a moment after the export goes
	for _ in 1 2 3 4 5 6 7 8 9 10; do findmnt -n "$SRV/small" >/dev/null || break; umount "$SRV/small" 2>/dev/null || sleep 1; done
	rmdir "$SRV/small" 2>/dev/null
	rm -f "$SRV/small.img"
}
enospc() {
	local img=$SRV/small.img sm=$SRV/small m=$M/small o
	facts
	small_down
	truncate -s 32M "$img" && mkfs.ext4 -q -L x1small "$img" && mkdir -p "$sm" && mount -o loop "$img" "$sm" || die "small filesystem"
	chown "$OWNER:$OWNER" "$sm"
	echo "$sm 127.0.0.1(rw,sync,no_subtree_check,all_squash,anonuid=$OWNER,anongid=$OWNER)" >/etc/exports.d/x1small.exports
	exportfs -ra
	mkdir -p "$m" && mount -t nfs -o vers=4.1 "127.0.0.1:$sm" "$m" || die "mount small"
	say "small export: $(df -h "$sm" | awk 'NR==2{print $2" size, "$4" free"}')"
	sb_start a "$m"
	for R in host gv; do
		LABEL=$R-small
		for how in sync nosync; do
			if [ "$R" = host ]; then o=$(pa fill "$m/$R-$how.bin" 64 "$how"); else o=$(pa fill "/data/$R-$how.bin" 64 "$how"); fi
			say "$o" | log
			res "e4-enospc-$how" INFO "$(cut -d' ' -f3- <<<"$o"); on the server: $(stat -c %s "$sm/$R-$how.bin") bytes"
			rm -f "$sm/$R-$how.bin"
		done
	done
	sb_stop a
	small_down
}

clean() {
	small_down
	sb_stop a; sb_stop b
	# runsc leaves a namespace file bind-mounted in its root (null-netns)
	findmnt -rn -o TARGET | grep "^$RR/" | xargs -r -n1 umount
	rm -rf "$RR" /run/x1
	for d in v41 v3 v41a v41b v3a v3b; do findmnt -n "$M/$d" >/dev/null && umount "$M/$d"; rmdir "$M/$d" 2>/dev/null; done
	rmdir "$M" 2>/dev/null
	rm -f /etc/exports.d/x1.exports
	if systemctl is-active -q nfs-server; then exportfs -ra; fi
	systemctl stop nfs-server nfsdcld rpcbind.socket rpcbind rpc-statd rpc-statd-notify nfs-blkmap 2>/dev/null
	systemctl disable -q nfs-server rpcbind.socket rpcbind nfs-blkmap 2>/dev/null
	# with the server stopped, nothing holds the filesystems any more
	while findmnt -n "$SRV/small" >/dev/null; do umount "$SRV/small" || break; done
	findmnt -n "$SRV" >/dev/null && umount "$SRV"
	rmdir "$SRV" 2>/dev/null
	if [ "$(blkid -p -o value -s LABEL "$DISK" 2>/dev/null)" = x1nfs ]; then wipefs -q -a "$DISK"; fi
	# the server's module lets go a moment after its filesystem is unmounted
	umount /proc/fs/nfsd 2>/dev/null
	for _ in 1 2 3 4 5; do lsmod | grep -q '^nfsd ' || break; modprobe -r nfsd 2>/dev/null || sleep 1; done
	rm -rf "$W"
	say "left: $DISK $(blkid -p "$DISK" >/dev/null 2>&1 && echo 'has a signature' || echo 'is blank'); nfs units active: $(systemctl list-units --state=active --no-legend 'nfs*' 'rpc*' | awk '{print $1}' | tr '\n' ' ')"
}

case ${1:-} in
setup) setup ;;
test) test_run "${2:-v41}" ;;
extras) extras "${2:-v41}" ;;
enospc) enospc ;;
clean) clean ;;
*) die "unknown command ${1:-}" ;;
esac

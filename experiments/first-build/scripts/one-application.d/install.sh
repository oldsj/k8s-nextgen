#!/usr/bin/env bash
# shellcheck disable=SC2016,SC1090 # commands quoted to run on a machine; install sourced by a path
# one-application.d/install.sh, run by scripts/one-application.sh: group I of plans/one-application.md. Each PASS
# line carries its slice's letter. A step that runs on the laptop always runs; a step that needs a
# machine prints SKIP, by name, when its variables are not set, and the script still exits 0.
#
#   scripts/one-application.sh        every group
#   scripts/one-application.sh I      slice I only
#
# ==== Slice I, a node that holds data (install --data) =========================================
#
# I.0, on the laptop, with no root and no disk: both install scripts parse; install sourced
# defines its data functions and stops; data_verdict, given the facts data_probe would print for
# each kind of disk, takes an empty disk and the node's own group and refuses every other kind by
# name; data_size reads SIZE as whole GiB.
#
# I.1 to I.5 run on one machine, in this order: I.1, I.3, I.2, I.5, then the group on the data
# disk is taken away by this script, then I.4, which reboots the machine once. They need:
#   ONEAPP_I_SSH       the machine, as an ssh host
#   ONEAPP_I_DISK      its empty data disk, as a device path (such as /dev/sdb)
#   ONEAPP_SSH_CONFIG  if set, the ssh configuration file to read for it
# each from the environment or experiments/local.env, none printed. The machine: a fresh Ubuntu
# 24.04 (amd64), 2 CPUs, 2 GiB, a 20 GiB system disk and an empty second disk of 8 GiB,
# passwordless sudo, and the network for Ubuntu's archive, the gVisor release and two images
# (busybox and Postgres). The script refuses a machine marked live or with an installation, and a
# data disk that holds anything (its own read-only check, before it changes anything). It never
# creates, starts, stops or deletes a machine; it reboots it once (I.4). Its work folder there is
# /var/tmp/nextgen-oai; it leaves the cluster installed with --data file:4G at the end: give the
# machine back fresh (delete it).
#
#   I.1  install with no --data; a page with a public route; Postgres on a Pinned volume declared:
#        apply --wait ends with the node's line that names install --data
#   I.3  six loop devices of 1 GiB made by this script: a GPT, an ext4, an ext4 mounted read-only, a volume
#        group ngother, a link to the ext4, stale bytes in the last mebibyte; install --data on each
#        (once with its flags in another order) is refused in step 2, names what it found, and the
#        first and last mebibyte of each are what they were; so are the data disk's, the install
#        record and the agent's settings
#   I.2  install --data DISK on the running cluster: the page's instance is the same and answers,
#        the volume is made, Postgres starts on it and says so; a marker is written on the volume
#   I.5  remove --purge keeps the group and its logical volume and says so; install --data DISK
#        --adopt-volume home/pg-data takes the group as it is; Postgres, declared again, starts on
#        the old data ("Skipping initialization") and the marker is there
#   I.4  (the group on the disk removed by the script) install with no --data, the page, then
#        install --data file:4G on the running cluster: as I.2; a reboot; Postgres is back on its
#        data with no command
#
# ONEAPP_BREAK=fscheck takes the filesystem clause out of install's data_verdict (the line marked
# "I.3 break"), in a copy for I.0 and in the bundle on the machine (its SHA256SUMS line rewritten):
# I.0 fails on the ext4 facts (printed; the machine's steps still run), and I.3 on the ext4 disk,
# where the run stops, each because the words do not name the
# filesystem. On the machine two more layers stand: the first mebibyte of an ext4 disk is not zero,
# and pvcreate -qq answers no to wiping a signature; so the disk's bytes are expected unchanged.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
GROUPS_WANTED=${1:-all}
case $GROUPS_WANTED in all | I) ;; *) echo "usage: scripts/one-application.sh [I]" >&2; exit 1 ;; esac
say() { printf '%s\n' "$*"; }
STEP=setup PASSED=0 BROKE0=0
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/one-application.XXXXXX")
MASK="s/^//"
step() { STEP=$1; say ""; say "== $1"; }
note() { say "   $*"; }
pass() { say "PASS $*"; }
fail() {
	say "FAIL in step \"$STEP\": $*" | sed "$MASK" >&2
	say "work folder kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() { [ "$PASSED" = 1 ] && rm -rf "$WORK"; }
trap cleanup EXIT

# ==== Slice I ===================================================================================
group_I_laptop() {
	step "I.0 on the laptop: the decision on a disk, from its facts alone"
	local inst=$ROOT/scripts/first/install got n=0
	bash -n "$ROOT/scripts/first/install" || fail "scripts/first/install does not parse"
	bash -n "$ROOT/scripts/home-trial/install.sh" || fail "scripts/home-trial/install.sh does not parse"
	if [ "${ONEAPP_BREAK:-}" = fscheck ]; then
		sed '/# I.3 break: the filesystem check$/d' "$inst" >"$WORK/install.broken"
		cmp -s "$inst" "$WORK/install.broken" && fail "ONEAPP_BREAK=fscheck: no line marked \"I.3 break\" in scripts/first/install"
		inst=$WORK/install.broken
		note "BREAK: the filesystem clause is out of data_verdict (a copy of install in the work folder)"
	fi
	# verdict WANT FACTS...: data_verdict on FACTS must print a line holding WANT
	verdict() {
		local want=$1
		shift
		got=$(printf '%s\n' "$@" | (. "$inst" && data_verdict) 2>&1)
		case $got in
		*"$want"*) n=$((n + 1)) ;;
		*)
			# Under the break, I.0's failure is printed and the machine's steps still run, so that
			# one run shows the break at both levels; the run still ends in a FAIL.
			[ "${ONEAPP_BREAK:-}" = fscheck ] || fail "facts [$(printf '%s; ' "$@")]: data_verdict printed \"$got\", which lacks \"$want\""
			say "FAIL in step \"$STEP\" (the break; the machine's steps run on): facts [$(printf '%s; ' "$@")]: data_verdict printed \"$got\", which lacks \"$want\""
			BROKE0=1
			;;
		esac
	}
	local d="given /dev/sdb" e="dev /dev/sdb" b="block yes" s="size 8589934592"
	verdict "empty" "$d" "$e" "$b" "$s"
	verdict "a partition table (gpt)" "$d" "$e" "$b" "$s" "pttype gpt" "nonzero first" "nonzero last"
	verdict "a filesystem or another signature (ext4)" "$d" "$e" "$b" "$s" "fstype ext4" "nonzero first"
	verdict "it is mounted, or something on it is (/mnt/x)" "$d" "$e" "$b" "$s" "fstype ext4" "mount /mnt/x" "busy Device or resource busy" "nonzero first"
	verdict "it has partitions or devices on it (/dev/sdb1)" "$d" "$e" "$b" "$s" "pttype gpt" "child /dev/sdb1" "nonzero first"
	verdict "the volume group ngother" "$d" "$e" "$b" "$s" "fstype LVM2_member" "pv ngother" "nonzero first"
	verdict "lvm2 is not installed to say whose" "$d" "$e" "$b" "$s" "fstype LVM2_member" "nolvm yes" "nonzero first"
	verdict "ours" "$d" "$e" "$b" "$s" "fstype LVM2_member" "pv nextgen" "child /dev/mapper/nextgen-ngv--x" "holder dm-0" "nonzero first"
	verdict "a filesystem or another signature (ext4)" "given /dev/disk/by-id/x" "dev /dev/sdc" "$b" "$s" "fstype ext4" "nonzero first"
	verdict "it is not a block device" "given /dev/nothing" "dev /dev/nothing" "block no"
	verdict "its last mebibyte holds bytes that are not zero" "$d" "$e" "$b" "$s" "nonzero last"
	verdict "a volume group named nextgen is on this machine already, on /dev/sdc" "$d" "$e" "$b" "$s" "ourvg-on /dev/sdc"
	verdict "it is smaller than 1 GiB" "$d" "$e" "$b" "size 104857600"
	verdict "it could not be read whole" "$d" "$e" "$b" "$s" "unreadable first"
	verdict "it is in use as swap" "$d" "$e" "$b" "$s" "fstype swap" "swap yes" "nonzero first"
	# data_size: whole GiB from 1 to 1024
	local good bad
	good=$( (. "$inst" && data_size 8G && echo && data_size 8GiB && echo && data_size 1024G) 2>&1)
	[ "$good" = "$(printf '8589934592\n8589934592\n1099511627776')" ] || fail "data_size of 8G, 8GiB and 1024G printed: $good"
	for bad in 0G 08G 8 8T abc G 1025G -1G; do
		(. "$inst" && data_size "$bad") >/dev/null 2>&1 && fail "data_size took $bad"
	done
	[ "$BROKE0" = 0 ] || return 0
	note "$n sets of facts decided as expected; data_size took 8G, 8GiB and 1024G and refused 0G 08G 8 8T abc G 1025G -1G"
	pass "I.0 on the laptop: install's decision on a disk, from its facts alone, takes an empty disk and the node's own group and refuses each other kind by name (a partition table, a filesystem, a mount, partitions on it, another group, a physical volume lvm2 cannot name, a link to a filesystem, not a block device, stale bytes, the group on another disk, too small, unreadable, swap); SIZE is whole GiB; both install scripts parse"
}

# The machine's helper, run there as root: sudo bash $RD/h VERB ARGS
helper_I() {
	cat <<'EOF'
set -u
RD=/var/tmp/nextgen-oai
I3=$RD/i3
case $1 in
fresh) # fresh DISK: refuses a machine marked live or installed, and a data disk that holds anything
	[ -e /etc/nextgen/live ] && { echo "marked live (/etc/nextgen/live)"; exit 0; }
	for p in /etc/nextgen /var/lib/nextgen /usr/local/bin/nextgen /var/lib/nextgen-data; do [ -e $p ] && { echo "has an installation ($p)"; exit 0; }; done
	[ "$(uname -m)" = x86_64 ] || { echo "not amd64"; exit 0; }
	. /etc/os-release; [ "$ID $VERSION_ID" = "ubuntu 24.04" ] || { echo "not Ubuntu 24.04"; exit 0; }
	[ -b "$2" ] || { echo "the data disk is not a block device"; exit 0; }
	[ "$(lsblk -n -o NAME "$2" | wc -l)" = 1 ] || { echo "the data disk has partitions or devices on it"; exit 0; }
	[ -z "$(blkid -p "$2" 2>/dev/null)" ] || { echo "the data disk holds a signature"; exit 0; }
	findmnt -rn -S "$2" >/dev/null && { echo "the data disk is mounted"; exit 0; }
	echo "fresh $(ip -o -4 route get 192.0.2.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
	;;
fp) # fp DEV: the SHA-256 of its first and of its last mebibyte
	s=$(blockdev --getsize64 "$2")
	printf '%s %s\n' "$(dd if="$2" bs=1M count=1 status=none | sha256sum | cut -c1-16)" \
		"$(dd if="$2" bs=1M count=1 iflag=skip_bytes skip=$((s - 1048576)) status=none | sha256sum | cut -c1-16)"
	;;
state) # what a refused install must not change
	printf '%s %s\n' "$(sha256sum /etc/nextgen/bundle.record 2>/dev/null | cut -c1-16)" "$(grep '^NEXTGEN_VOLUME_GROUP=' /etc/nextgen/agent.env 2>/dev/null)"
	;;
cases) # six disks that hold something, each a loop device on a sparse file of 1 GiB, the least
	# install takes, so that no disk is refused for its size alone
	mkdir -p "$I3/mnt"
	if ! command -v vgcreate >/dev/null; then
		DEBIAN_FRONTEND=noninteractive apt-get install -yq --no-install-recommends lvm2 >"$I3/apt.out" 2>&1 || { echo "apt-get install lvm2 failed"; exit 1; }
		echo "note lvm2 installed by this step, for the volume group ngother"
	fi
	for c in pt fs mnt vg stale; do
		truncate -s 1G "$I3/$c.img"
		l=$(losetup --find --show "$I3/$c.img") || exit 1
		case $c in
		pt) printf 'label: gpt\n' | sfdisk -q "$l" >/dev/null ;;
		fs) mkfs.ext4 -q -E lazy_itable_init=0,lazy_journal_init=0 "$l" ;;
		mnt) mkfs.ext4 -q -E lazy_itable_init=0,lazy_journal_init=0 "$l" && mount -o ro,noload "$l" "$I3/mnt" ;;
		vg) pvcreate -qq "$l" && vgcreate -qq ngother "$l" ;;
		stale) head -c 4096 /dev/urandom | dd of="$l" bs=4096 seek=$((1024 * 256 - 1)) conv=notrunc status=none ;;
		esac || { echo "making the $c disk failed"; exit 1; }
		echo "disk $c $l"
		[ "$c" = fs ] && ln -sfn "$l" "$I3/disk-link" && echo "disk link $I3/disk-link"
	done
	udevadm settle 2>/dev/null || true
	;;
uncases)
	umount "$I3/mnt" 2>/dev/null
	vgremove -ff -qq ngother 2>/dev/null
	for f in "$I3"/*.img; do for l in $(losetup -nO NAME -j "$f"); do losetup -d "$l"; done; done
	rm -rf "$I3"
	;;
vol) # vol NAME: where the volume labelled NAME is mounted on the node, and its old identity
	nextgen agent volumes --volume-group nextgen --json | python3 -I -c 'import json, sys
for l in json.load(sys.stdin) or []:
    if l["name"] == sys.argv[1] and not l["aside"]:
        print(l["mounted"], l["was"] or "-", l["lv"])' "$2"
	;;
mark) # mark NAME VALUE: VALUE in the file oai-marker at the root of the volume's filesystem
	m=$(bash "$0" vol "$2" | awk '{ print $1 }')
	[ -n "$m" ] && [ -d "$m" ] || { echo "volume $2 is not mounted"; exit 1; }
	printf '%s\n' "$3" >"$m/oai-marker" && sync && echo "marked"
	;;
readmark)
	m=$(bash "$0" vol "$2" | awk '{ print $1 }')
	cat "$m/oai-marker" 2>/dev/null
	;;
probe) # probe start GW | probe stop: the page fetched every half second while install runs
	if [ "$2" = start ]; then
		nohup bash -c 'while :; do curl -s -o /dev/null -m 2 -w "%{http_code}\n" --cacert '"$RD"'/root.pem --resolve page.home.internal:443:'"$3"' https://page.home.internal/; sleep 0.5; done' >"$RD/probe.out" 2>&1 &
		echo $! >"$RD/probe.pid"
	else
		kill "$(cat "$RD/probe.pid")" 2>/dev/null
		printf '%s fetches, %s not 200\n' "$(grep -c . "$RD/probe.out")" "$(grep -vc '^200$' "$RD/probe.out")"
	fi
	;;
teardown) # teardown DISK: the group on the data disk taken away, by this script and not by install
	vgremove -ff -qq nextgen && pvremove -ff -qq "$2" && wipefs -q -a "$2" && echo "removed"
	;;
boot) cat /proc/sys/kernel/random/boot_id ;;
esac
EOF
}

group_I_machine() {
	if [ -f "$ROOT/../local.env" ]; then
		for v in ONEAPP_I_SSH ONEAPP_I_DISK ONEAPP_SSH_CONFIG; do
			eval "[ -n \"\${$v:-}\" ]" || eval "$v=\$(sed -n 's/^\\(export \\)\\{0,1\\}$v=//p' \"\$ROOT/../local.env\" | tail -1 | tr -d '\"')"
		done
	fi
	if [ -z "${ONEAPP_I_SSH:-}" ] || [ -z "${ONEAPP_I_DISK:-}" ]; then
		say ""
		for s in I.1 I.3 I.2 I.5 I.4; do say "SKIP $s: ONEAPP_I_SSH and ONEAPP_I_DISK are not set: no machine"; done
		return 0
	fi
	local RD=/var/tmp/nextgen-oai DISK=$ONEAPP_I_DISK OUT CODE r ADDR GW BUNDLE MARK MARKV MARK4 e0 e1 p0 c st0 st1 dfp0 b0 n
	SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -o LogLevel=ERROR)
	[ -n "${ONEAPP_SSH_CONFIG:-}" ] && SSHO=(-F "$ONEAPP_SSH_CONFIG" "${SSHO[@]}")
	# shellcheck disable=SC2029 # expanded here on purpose
	si() { ssh "${SSHO[@]}" "$ONEAPP_I_SSH" "$@"; }
	h() { si "sudo -n bash $RD/h $(printf '%q ' "$@")"; }
	# ri ARGS: one command as root in the work folder; its output in OUT, its status in CODE
	ri() { OUT=$(si "cd $RD && sudo -n $(printf '%q ' "$@")" 2>&1); CODE=$?; }
	nx() { OUT=$(si "sudo -n nextgen $(printf '%q ' "$@")" 2>&1); CODE=$?; }
	vf() { si "sudo -n nextgen view workload $(printf '%q' "$2") --tenant $(printf '%q' "$1") --field $(printf '%q' "$3")" 2>/dev/null; }
	eid() { printf '%s-%s' "$(vf home "$1" instance.id)" "$(vf home "$1" instance.generation)"; }
	waitready() { # waitready NAME SECS
		local end=$((SECONDS + $2))
		until [ "$(vf home "$1" ready)" = ready ]; do [ $SECONDS -lt $end ] || return 1; sleep 2; done
	}
	pageget() { si "curl -s -m 10 --cacert $RD/root.pem --resolve page.home.internal:443:$GW https://page.home.internal/"; }
	put() { si "cat >$RD/$1"; } # put NAME: standard input to the work folder

	step "I setup: the machine is fresh and its data disk empty; the bundle"
	si "mkdir -p $RD && cat >$RD/h" < <(helper_I) || fail "the machine does not answer over ssh"
	r=$(h fresh "$DISK" 2>&1)
	case $r in "fresh "*) ADDR=${r#fresh } ;; *) fail "the machine refused: ${r:-no answer}; nothing was changed" ;; esac
	[ -n "$ADDR" ] || fail "the machine has no IPv4 default route"
	MASK="s/$ADDR/ADDRESS/g; s/$ONEAPP_I_SSH/MACHINE/g"
	BUNDLE=$(cd "$ROOT" && bash scripts/first/bundle.sh --out "$WORK" 2>"$WORK/bundle.err" | tail -1)
	[ -f "$BUNDLE" ] || fail "scripts/first/bundle.sh: $(tail -3 "$WORK/bundle.err")"
	si "cat >$RD/b.tar.gz && cd $RD && tar xzf b.tar.gz" <"$BUNDLE" || fail "copying the bundle"
	if [ "${ONEAPP_BREAK:-}" = fscheck ]; then
		si "cd $RD/nextgen && grep -q '# I.3 break: the filesystem check\$' install && sed -i '/# I.3 break: the filesystem check\$/d' install && sed -i '/  install\$/d' SHA256SUMS && sha256sum install >>SHA256SUMS" ||
			fail "ONEAPP_BREAK=fscheck: the line was not taken out of the bundle's install"
		note "BREAK: the filesystem clause is out of data_verdict in the bundle on the machine"
	fi
	python3 -I - "$ROOT/examples/postgres/postgres.json" <<'PY' | put pg.json || fail "pg.json"
import json, sys
cs = json.load(open(sys.argv[1]))
keep = [c for c in cs["changes"] if (c["kind"], c["name"]) in (("volume", "pg-data"), ("workload", "pg"))]
assert len(keep) == 2
print(json.dumps({"changes": keep}))
PY
	MARK="nextgen-oai-page-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
	printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","command":["sh","-c","echo %s >/tmp/index.html && exec httpd -f -p 8080 -h /tmp"],"ports":[{"port":8080}],"memory":"128Mi"}},{"op":"put","kind":"route","name":"page","fields":{"host":"page.home.internal","to":"page","port":8080,"who":"public","certificate":"cluster"}}]}\n' "$MARK" | put page.json
	note "the machine is fresh; its data disk is empty; the bundle is unpacked in its work folder"

	# ---- I.1 -----------------------------------------------------------------------------------
	step "I.1 with no --data, a declared volume names the install command that adds data"
	ri ./nextgen/install
	[ "$CODE" = 0 ] || fail "install: $(say "$OUT" | tail -5)"
	note "$(say "$OUT" | grep '^install: done' | sed "$MASK")"
	say "$OUT" | grep -q '^data:' && fail "install with no --data printed a data line"
	nx apply -f "$RD/page.json" --tenant home --wait
	[ "$CODE" = 0 ] || fail "the page: $(say "$OUT" | tail -4 | sed "$MASK")"
	GW=$(si "sudo -n nextgen get gateway home --tenant root --field address")
	root() { si "sudo -n nextgen authority root >$RD/root.pem 2>/dev/null" || fail "authority root"; }
	root
	[ "$(pageget)" = "$MARK" ] || fail "the page does not answer with its marker"
	nx secret generate pg password --tenant home
	[ "$CODE" = 0 ] || fail "secret generate: $OUT"
	nx apply -f "$RD/pg.json" --tenant home --wait
	say "$OUT" >"$WORK/i1.apply"
	c=$CODE
	r=$(grep -m1 'install --data' "$WORK/i1.apply")
	if [ -z "$r" ]; then
		nx explain workload pg --tenant home
		say "$OUT" >"$WORK/i1.explain"
		r=$(grep -m1 'install --data' "$WORK/i1.explain")
		[ -z "$r" ] || note "apply --wait ended $c without the line; explain workload pg gives it"
	fi
	[ -n "$r" ] || fail "neither apply --wait (exit $c) nor explain names install --data: $(tail -6 "$WORK/i1.apply")"
	[ "$(vf home pg ready)" != ready ] || fail "pg is ready on a node with no volume group"
	note "apply --wait exit $c; the line: $(say "$r" | sed 's/^ *//')"
	pass "I.1 on a machine installed with no --data, a declared volume leaves its workload not started with one line that names the install command which adds data"

	# ---- I.3 -----------------------------------------------------------------------------------
	step "I.3 a disk that holds anything is refused, named, and not written to"
	r=$(h cases 2>&1) || fail "making the disks: $r"
	say "$r" | grep '^note' | sed 's/^note /   /'
	st0=$(h state) dfp0=$(h fp "$DISK")
	# refused LABEL DEV WANT [FLAGS...]: install --data DEV [FLAGS] refused in step 2, naming WANT
	refused() {
		local label=$1 dev=$2 want=$3 a b
		shift 3
		a=$(h fp "$(si "readlink -f $dev")")
		ri ./nextgen/install "$@"
		b=$(h fp "$(si "readlink -f $dev")")
		say "$OUT" >"$WORK/i3.$label"
		[ "$CODE" != 0 ] || fail "$label: install --data $dev exited 0: $(say "$OUT" | tail -4 | sed "$MASK")"
		case $OUT in *"$want"*) ;; *) fail "$label: install's words do not name \"$want\": $(grep -m1 'data:' "$WORK/i3.$label" | sed 's/^ *//'); install exited $CODE; first and last mebibyte of $dev $a, then $b" ;; esac
		case $OUT in *"nothing was changed"*) ;; *) fail "$label: install did not say nothing was changed: $(say "$OUT" | tail -2)" ;; esac
		[ "$a" = "$b" ] || fail "$label: the first or last mebibyte of $dev changed: $a, then $b"
		note "$label: refused, naming \"$want\"; first and last mebibyte $a, unchanged"
	}
	dev() { say "$r" | awk -v c="$1" '$1 == "disk" && $2 == c { print $3 }'; }
	refused "partition table" "$(dev pt)" "a partition table (gpt)" --data "$(dev pt)" --name home
	refused "filesystem" "$(dev fs)" "a filesystem or another signature (ext4)" --data "$(dev fs)"
	refused "mount" "$(dev mnt)" "it is mounted, or something on it is (" --name home --data "$(dev mnt)"
	refused "volume group" "$(dev vg)" "it is part of the volume group ngother" --data "$(dev vg)"
	refused "link" "$(dev link)" "which is $(dev fs)," --data "$(dev link)"
	grep -q "(ext4)" "$WORK/i3.link" || fail "link: the words do not name the filesystem"
	refused "stale bytes" "$(dev stale)" "its last mebibyte holds bytes that are not zero" --data "$(dev stale)"
	st1=$(h state)
	[ "$st0" = "$st1" ] || fail "the install record or the agent's volume group changed: $st0, then $st1"
	[ "$(h fp "$DISK")" = "$dfp0" ] || fail "the data disk's first or last mebibyte changed"
	h uncases >/dev/null 2>&1
	note "the install record and the agent's volume group are what they were; the data disk's first and last mebibyte too"
	pass "I.3 a disk with a partition table, a filesystem, a mount or a volume group of another name is refused, named, and not written to: its first and last mebibyte are unchanged"

	# ---- I.2 -----------------------------------------------------------------------------------
	step "I.2 install --data DISK on the running cluster"
	e0=$(eid page) p0=$(eid pg)
	h probe start "$GW" >/dev/null
	ri ./nextgen/install --data "$DISK"
	r=$(h probe stop)
	say "$OUT" >"$WORK/i2.install"
	[ "$CODE" = 0 ] || fail "install --data: $(say "$OUT" | tail -5 | sed "$MASK")"
	grep -q "made the volume group nextgen on" "$WORK/i2.install" || fail "install did not say it made the group: $(grep 'data' "$WORK/i2.install")"
	note "$(grep -E '^install: data:|^install: the binary|^data:' "$WORK/i2.install" | sed "$MASK" | tr '\n' ' ')"
	note "the page fetched every half second during install: $r"
	e1=$(eid page)
	[ "$e0" = "$e1" ] || fail "the page's instance changed: $e0, then $e1"
	[ "$(pageget)" = "$MARK" ] || fail "the page does not answer after install --data"
	waitready pg 300 || fail "pg is not ready 300 s after install --data: $(si "sudo -n nextgen explain workload pg --tenant home" 2>&1 | grep diagnosis | head -2)"
	nx logs workload pg --tenant home
	case $OUT in *"database system is ready to accept connections"*) ;; *) fail "Postgres did not say it is ready: $(say "$OUT" | tail -3)" ;; esac
	MARKV="nextgen-oai-data-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
	[ "$(h mark home/pg-data "$MARKV")" = marked ] || fail "the marker was not written on the volume"
	note "pg's instance before install --data $p0, once ready $(eid pg), with no apply between"
	note "the page's instance is the same ($e0) and answers; pg is ready on volume $(h vol home/pg-data | awk '{ print $3 }'); a marker is on its filesystem"
	pass "I.2 install --data DISK on that running cluster: the page is still served, the volume is made, and Postgres starts on it"

	# ---- I.5 -----------------------------------------------------------------------------------
	step "I.5 remove --purge keeps the group; a second install with the same --data serves the same data"
	OUT=$(si "cd $RD && printf 'home\n' | sudo -n ./nextgen/install remove --purge" 2>&1)
	CODE=$?
	say "$OUT" >"$WORK/i5.remove"
	[ "$CODE" = 0 ] || fail "remove --purge: $(say "$OUT" | tail -4)"
	grep -q "kept: *the volume group nextgen on $DISK and its 1 logical volumes" "$WORK/i5.remove" || fail "remove --purge did not say it keeps the group and its volume: $(grep -i kept "$WORK/i5.remove")"
	[ "$(si "sudo -n lvs --noheadings -o lv_name nextgen" | grep -c 'ngv-')" = 1 ] || fail "the logical volume is not in the group after remove --purge"
	note "$(grep '^kept:' "$WORK/i5.remove" | head -1)"
	ri ./nextgen/install --data "$DISK" --adopt-volume home/pg-data
	say "$OUT" >"$WORK/i5.install"
	[ "$CODE" = 0 ] || fail "the second install: $(say "$OUT" | tail -5 | sed "$MASK")"
	grep -q "holds the volume group nextgen; taken as it is, nothing written" "$WORK/i5.install" || fail "the second install did not take the group as it is: $(grep data "$WORK/i5.install")"
	grep -q "^adopt: home/pg-data" "$WORK/i5.install" || fail "the second install did not name the volume it may adopt: $(grep -E '^(adopt|note):' "$WORK/i5.install")"
	nx secret generate pg password --tenant home
	[ "$CODE" = 0 ] || fail "secret generate: $OUT"
	nx apply -f "$RD/page.json" --tenant home --wait
	nx apply -f "$RD/pg.json" --tenant home --wait
	[ "$CODE" = 0 ] || fail "pg declared again: $(say "$OUT" | tail -4)"
	nx logs workload pg --tenant home
	case $OUT in *"Skipping initialization"*) ;; *) fail "Postgres did not start on the old data: $(say "$OUT" | head -3)" ;; esac
	[ "$(h readmark home/pg-data)" = "$MARKV" ] || fail "the marker is not on the adopted volume"
	root # a new store has a new root
	[ "$(pageget)" = "$MARK" ] || fail "the page does not answer after the second install"
	r=$(h vol home/pg-data)
	[ "$(say "$r" | awk '{ print $2 }')" != - ] || fail "the volume was not adopted (no earlier identity): $r"
	note "Postgres: Skipping initialization; the marker is there; the volume was adopted from its earlier identity"
	pass "I.5 remove --purge leaves the volume group and its volumes, and says so; a second install with the same --data serves the same data"

	# ---- I.4 -----------------------------------------------------------------------------------
	step "I.4 --data file:SIZE on the running cluster, then a reboot"
	OUT=$(si "cd $RD && printf 'home\n' | sudo -n ./nextgen/install remove --purge" 2>&1) || fail "remove --purge: $(say "$OUT" | tail -3)"
	[ "$(h teardown "$DISK")" = removed ] || fail "the group on the data disk was not taken away"
	note "the cluster purged and the group on the data disk taken away by this script (vgremove, pvremove, wipefs): the machine's one disk is its system disk"
	ri ./nextgen/install
	[ "$CODE" = 0 ] || fail "install: $(say "$OUT" | tail -5 | sed "$MASK")"
	nx apply -f "$RD/page.json" --tenant home --wait
	[ "$CODE" = 0 ] || fail "the page: $(say "$OUT" | tail -4)"
	root # remove --purge took the store, and with it the root; fetched once the page has converged, as in I.1
	[ "$(pageget)" = "$MARK" ] || fail "the page does not answer"
	e0=$(eid page)
	ri ./nextgen/install --data file:4G
	say "$OUT" >"$WORK/i4.install"
	[ "$CODE" = 0 ] || fail "install --data file:4G: $(say "$OUT" | tail -5 | sed "$MASK")"
	grep -q "made /var/lib/nextgen-data/volumes.img, 4 GiB; made the volume group nextgen on /dev/loop" "$WORK/i4.install" || fail "install did not say it made the file and the group: $(grep data "$WORK/i4.install")"
	note "$(grep -E '^install: data:|^data:|^       there' "$WORK/i4.install" | tr '\n' ' ')"
	[ "$(eid page)" = "$e0" ] || fail "the page's instance changed"
	[ "$(pageget)" = "$MARK" ] || fail "the page does not answer after install --data file:4G"
	nx secret generate pg password --tenant home
	nx apply -f "$RD/pg.json" --tenant home --wait
	[ "$CODE" = 0 ] || fail "pg: $(say "$OUT" | tail -4)"
	MARK4="nextgen-oai-file-$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')"
	[ "$(h mark home/pg-data "$MARK4")" = marked ] || fail "the marker was not written"
	b0=$(h boot)
	si "sudo -n systemctl reboot" >/dev/null 2>&1
	sleep 20
	n=0
	until [ -n "$(h boot 2>/dev/null)" ] && [ "$(h boot 2>/dev/null)" != "$b0" ]; do
		n=$((n + 1))
		[ $n -lt 60 ] || fail "the machine did not come back within about 5 minutes of the reboot"
		sleep 5
	done
	waitready pg 300 || fail "pg is not ready 300 s after the reboot"
	[ "$(h readmark home/pg-data)" = "$MARK4" ] || fail "the marker is not on the volume after the reboot"
	[ "$(si "systemctl is-active nextgen-data.service")" = active ] || fail "nextgen-data.service is not active after the reboot"
	si "losetup -j /var/lib/nextgen-data/volumes.img" | grep -q . || fail "the file is not attached after the reboot"
	note "after the reboot: pg ready with no command, the marker there, nextgen-data.service active, the file attached"
	pass "I.4 --data file:SIZE: the same as I.2 on a machine with one disk, and after a reboot Postgres is back on its data with no command"
	note "the machine is left with the cluster installed (--data file:4G) and its work folder $RD: delete the machine"
}

case $GROUPS_WANTED in all | I)
	group_I_laptop
	group_I_machine
	STEP="I.0 on the laptop: the decision on a disk, from its facts alone"
	[ "$BROKE0" = 0 ] || fail "the break failed it (above)"
	;;
esac
PASSED=1
say ""
say "PASS all steps that ran"

#!/bin/bash
# k4.sh: the independent check of `install --data`, fourth part. On a throwaway test VM as root,
# from /var/tmp/k1, beside the unpacked bundle (nextgen/).
#   k4.sh more     a filesystem that is mounted through a loop device 1 MiB into a disk with no
#                  table; a disk that cannot be read, whole and at its end; a group set by hand
set -u
W=/var/tmp/k1
I=$W/nextgen/install
O=$W/out
mkdir -p "$O" "$W/img" "$W/mnt"
cd "$W" || exit 1
mk() { truncate -s "${2:-1G}" "$W/img/$1.img" && losetup --find --show "$W/img/$1.img"; }
hh() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
verdict() { bash -c '. "$1"; f=$(data_probe "$2"); printf "%s\n" "$f" | data_verdict' _ "$I" "$1" 2>&1; }
real() { # real LABEL HASHDEV ARGS...
	local label=$1 hp=$2 b=- a=- code
	shift 2
	[ "$hp" = - ] || b=$(hh "$hp")
	"$I" "$@" >"$O/$label.txt" 2>&1 </dev/null; code=$?
	[ "$hp" = - ] || a=$(hh "$hp")
	echo "sudo ./nextgen/install $*: exit $code; bytes ($hp) $b -> $a"
	grep -E '^ +(met|missing) +data:|^install: data:|^install: [0-9]+ of|^data:' "$O/$label.txt" | sed 's/^/  /'
}

more() {
	local l r n
	# a disk with no table whose filesystem, 1 MiB in, is mounted read-write through a loop device
	l=$(mk live)
	r=$(losetup -o 1048576 --find --show "$l")
	mkfs.ext4 -q "$r" && mount "$r" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && sync
	echo "== a disk in use: $l has no table; its ext4, from 1 MiB in, is mounted read-write at $W/mnt through $r"
	echo "findmnt: $(findmnt -rno SOURCE,TARGET,OPTIONS "$W/mnt" | cut -c1-60); lsblk children of $l: $(lsblk -nrpo NAME "$l" | tail -n +2 | wc -l); holders: $(ls /sys/class/block/"${l##*/}"/holders | wc -l)"
	echo "verdict (sourced, read-only) for --data $l: $(verdict "$l")"
	echo "NOT RUN for real: install would go on to its write, as on the zapped disk"
	umount "$W/mnt"; losetup -d "$r"

	# a disk that cannot be read at all, and one whose last mebibyte cannot be read
	n=$(blockdev --getsz "$l")
	dmsetup create k1err --table "0 $n error"
	echo; echo "== a disk that cannot be read: verdict: $(verdict /dev/mapper/k1err)"
	real unreadable - --data /dev/mapper/k1err
	dmsetup remove k1err
	printf '0 %s zero\n%s 2048 error\n' $((n - 2048)) $((n - 2048)) | dmsetup create k1end
	echo; echo "== a disk whose last mebibyte cannot be read: verdict: $(verdict /dev/mapper/k1end)"
	real unreadable-end - --data /dev/mapper/k1end
	dmsetup remove k1end

	# a group set by hand in the agent's settings, on a cluster installed with no --data
	echo; echo "== a cluster installed with no --data, the agent's group then set by hand to k1mine"
	"$I" >"$O/plain.txt" 2>&1 </dev/null; echo "sudo ./nextgen/install: exit $?"
	sed -i 's/^NEXTGEN_VOLUME_GROUP=.*/NEXTGEN_VOLUME_GROUP=k1mine/' /etc/nextgen/agent.env; grep '^NEXTGEN_VOLUME_GROUP=' /etc/nextgen/agent.env
	real handset /dev/sdb --data /dev/sdb
	real handset-file - --data file:1G
	ls -d /var/lib/nextgen-data 2>&1
}

"$@"

#!/bin/bash
# k1.sh: the independent check's attacks on `install --data` (one-application plan, slice I).
# Runs on a throwaway test VM as root, from /var/tmp/k1, beside the unpacked bundle (nextgen/).
#   k1.sh batch1     disks and files that hold something, each on a 1 GiB sparse loop device
#   k1.sh race       a filesystem made between install's first look and its write
#   k1.sh pvlast     what pvcreate -qq, the last layer, does by itself
#   k1.sh newlink    volumes.img.new as a link to a file that holds something
# For each case it prints the command, the product's own verdict (its functions sourced, which
# only read), the SHA-256 of the whole disk before and after, install's words and its exit.
# The real install is run only when the sourced verdict refuses, or when FORCE=1.
set -u
W=/var/tmp/k1
I=$W/nextgen/install
O=$W/out
DF=/var/lib/nextgen-data/volumes.img
mkdir -p "$O" "$W/img" "$W/mnt"
cd "$W" || exit 1
PW=k1-not-a-secret

mk() { truncate -s "${2:-1G}" "$W/img/$1.img" && losetup --find --show "$W/img/$1.img"; }
hh() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
rootpart=$(findmnt -no SOURCE /)
rootdisk=/dev/$(lsblk -no PKNAME "$rootpart")
hsys() { { dd if="$rootdisk" bs=1M count=1 status=none; cat "${rootdisk}14" "${rootdisk}15"; } | sha256sum | cut -c1-16; }
state() { printf '%s|%s|%s|%s' "$(sha256sum /etc/nextgen/bundle.record 2>/dev/null | cut -c1-8)" "$(grep -s '^NEXTGEN_VOLUME_GROUP=' /etc/nextgen/agent.env)" "$(dpkg-query -W -f '${Package}\n' | sha256sum | cut -c1-8)" "$(ls /var/lib/nextgen /etc/systemd/system/nextgen-data.service 2>/dev/null | sha256sum | cut -c1-8)"; }
# The product's own probe and verdict, sourced, as install calls them (the probe inside $( )).
verdict() { bash -c '. "$1"; f=$(data_probe "$2" $3); printf "%s\n" "$f" | data_verdict' _ "$I" "$1" "${2:-}" 2>&1; }

# try LABEL HASH PROBE ARGS...: HASH is a path hashed whole, or "sys" for the system disk's
# stable parts, or "-"; PROBE is the path given to the sourced verdict, "file:PATH" for the file
# form, or "-" for none.
try() {
	local label=$1 hp=$2 probe=$3 v="" b a s0 s1 code out
	shift 3
	printf '\n== %s\ncmd: sudo ./nextgen/install %s\n' "$label" "$*"
	case $probe in
	-) ;;
	file:*) v=$(verdict "${probe#file:}" file) ;;
	*) v=$(verdict "$probe") ;;
	esac
	[ -z "$v" ] || printf 'verdict (sourced, read-only): %s\n' "$v"
	case $v in
	empty | ours | attach)
		if [ "${FORCE:-0}" != 1 ]; then
			printf 'NOT RUN: the verdict is %s: install would go on to its write\n' "$v"
			return 0
		fi
		;;
	esac
	case $hp in -) b=- ;; sys) b=$(hsys) ;; *) b=$(hh "$hp") ;; esac
	s0=$(state)
	out=$("$I" "$@" 2>&1 </dev/null)
	code=$?
	printf '%s\n' "$out" >"$O/$label.txt"
	case $hp in -) a=- ;; sys) a=$(hsys) ;; *) a=$(hh "$hp") ;; esac
	s1=$(state)
	printf 'bytes (%s) before %s after %s: %s\n' "$hp" "$b" "$a" "$([ "$b" = "$a" ] && echo same || echo CHANGED)"
	printf 'machine (record, group, packages, units): %s\n' "$([ "$s0" = "$s1" ] && echo same || echo "CHANGED $s0 -> $s1")"
	printf 'exit %s\nwords:\n' "$code"
	printf '%s\n' "$out" | grep -E 'data:|^install: [0-9]+ of|^install: (--|unknown|usage|data)|Nothing was|nothing was' | sed 's/^/  /'
	printf '%s\n' "$out" | grep -c '^  missing' | sed 's/^/  missing lines: /'
}

batch1() {
	local l a b c d e t
	echo "root partition $rootpart on $rootdisk; $(lsblk -dno SIZE "$rootdisk") system disk"

	# control: an empty loop device is taken as empty
	l=$(mk empty); EMPTY=$l
	try control-empty "$l" "$l" --data "$l"

	# ---- signatures the builder did not make
	l=$(mk swap); mkswap -q "$l" >/dev/null
	try swap-inactive "$l" "$l" --data "$l"
	l=$(mk swapon); mkswap -q "$l" >/dev/null; swapon "$l"
	try swap-active "$l" "$l" --data "$l"
	swapoff "$l"

	l=$(mk luks); printf %s "$PW" | cryptsetup -q luksFormat --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 "$l" -
	try luks2-closed "$l" "$l" --data "$l"
	printf %s "$PW" | cryptsetup open "$l" k1luks -
	try luks2-open "$l" "$l" --data "$l"
	cryptsetup close k1luks

	# LUKS with its header in another file and the data 2 MiB in: no header on the disk at all
	l=$(mk luksdet); truncate -s 16M "$W/img/hdr"
	printf %s "$PW" | cryptsetup -q luksFormat --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --header "$W/img/hdr" --offset 4096 "$l" -
	printf %s "$PW" | cryptsetup open --header "$W/img/hdr" "$l" k1det -
	mkfs.ext4 -q /dev/mapper/k1det && mount /dev/mapper/k1det "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	cryptsetup close k1det
	try luks-detached-header-closed "$l" "$l" --data "$l"

	# the same, written through a mapping that passes zeros as they are: a raw device used by
	# something that writes no header and starts 64 MiB in
	l=$(mk rawuser)
	dmsetup create k1raw --table "0 $(( $(blockdev --getsz "$l") - 262144 - 8192 )) linear $l 131072"
	head -c 1048576 /dev/urandom | dd of=/dev/mapper/k1raw bs=1M seek=100 conv=notrunc status=none
	dmsetup remove k1raw
	try raw-data-64MiB-in "$l" "$l" --data "$l"

	a=$(mk md12a); b=$(mk md12b)
	mdadm --create /dev/md/k1a --run --quiet --level=1 --raid-devices=2 --metadata=1.2 "$a" "$b" 2>/dev/null
	mdadm --stop --quiet /dev/md/k1a 2>/dev/null; udevadm settle
	try md-member-1.2-stopped "$a" "$a" --data "$a"
	c=$(mk md10c); d=$(mk md10d)
	mdadm --create /dev/md/k1b --run --quiet --level=1 --raid-devices=2 --metadata=1.0 "$c" "$d" 2>/dev/null
	udevadm settle
	try md-member-1.0-active "$c" "$c" --data "$c"
	mdadm --stop --quiet /dev/md/k1b 2>/dev/null; udevadm settle
	try md-member-1.0-stopped-signature-at-end "$d" "$d" --data "$d"

	l=$(mk btrfs); mkfs.btrfs -q "$l" >/dev/null
	try btrfs "$l" "$l" --data "$l"
	l=$(mk xfs); mkfs.xfs -q "$l" >/dev/null
	try xfs "$l" "$l" --data "$l"

	l=$(mk pvonly); pvcreate -qq "$l"
	try pv-of-no-group "$l" "$l" --data "$l"
	l=$(mk vgexp); pvcreate -qq "$l" && vgcreate -qq k1other "$l" && lvcreate -qq -L 100M -n keep k1other && vgchange -qq -an k1other && vgexport -qq k1other
	try pv-of-an-exported-inactive-group "$l" "$l" --data "$l"

	# ---- content that starts further in, with no signature at either end
	l=$(mk middle); head -c 4194304 /dev/urandom | dd of="$l" bs=1M seek=512 conv=notrunc status=none
	try data-in-the-middle "$l" "$l" --data "$l"

	truncate -s 1G "$W/img/zap.img"; l=$(losetup -P --find --show "$W/img/zap.img")
	printf 'label: gpt\n,,L\n' | sfdisk -q "$l" >/dev/null; udevadm settle
	mkfs.ext4 -q "${l}p1" && mount "${l}p1" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	echo "zap: the partition starts at sector $(cat /sys/class/block/"${l##*/}"p1/start); important.txt $(sha256sum </etc/services | cut -c1-16)"
	sgdisk -Z "$l" >/dev/null 2>&1; losetup -d "$l"; l=$(losetup --find --show "$W/img/zap.img"); ZAP=$l
	try gpt-zapped-ext4-partition-at-1MiB "$l" "$l" --data "$l"

	truncate -s 1G "$W/img/mbr.img"; l=$(losetup -P --find --show "$W/img/mbr.img")
	printf 'label: dos\n,,L\n' | sfdisk -q "$l" >/dev/null; udevadm settle
	mkfs.ext4 -q "${l}p1" && mount "${l}p1" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	dd if=/dev/zero of="$l" bs=512 count=1 conv=notrunc status=none; losetup -d "$l"; l=$(losetup --find --show "$W/img/mbr.img")
	try mbr-sector-zeroed-ext4-partition-at-1MiB "$l" "$l" --data "$l"

	l=$(mk btrfsw); mkfs.btrfs -q "$l" >/dev/null && mount "$l" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	dd if=/dev/zero of="$l" bs=1M count=1 conv=notrunc status=none
	try btrfs-first-MiB-zeroed "$l" "$l" --data "$l"

	# ---- the system disk and its parts under other names
	e=$(mk ext4); mkfs.ext4 -q "$e"; EXT4=$e
	t=$(for p in /dev/disk/by-path/*; do [ "$(readlink -f "$p")" = "$rootdisk" ] && echo "$p"; done | head -1)
	try sysdisk-by-path sys "$t" --data "$t"
	t=/dev/block/$(lsblk -dno MAJ:MIN "$rootdisk" | tr -d ' ')
	try sysdisk-dev-block sys "$t" --data "$t"
	mknod "$W/sysalias" b $(lsblk -dno MAJ:MIN "$rootdisk" | tr ':' ' ')
	try sysdisk-mknod-alias sys "$W/sysalias" --data "$W/sysalias"
	mknod "$W/root alias" b $(lsblk -dno MAJ:MIN "$rootpart" | tr ':' ' ')
	try rootpart-mknod-alias-with-a-space sys "$W/root alias" --data "$W/root alias"
	l=$(losetup --find --show "$rootpart")
	try rootpart-through-a-loop-device sys "$l" --data "$l"
	losetup -d "$l"
	l=$(losetup --find --show "$rootdisk")
	try sysdisk-through-a-loop-device sys "$l" --data "$l"
	losetup -d "$l"
	try sysdisk-bios-boot-partition sys "${rootdisk}14" --data "${rootdisk}14"
	try cdrom-seed /dev/sr0 /dev/sr0 --data /dev/sr0
	dmsetup create k1lin --table "0 $(blockdev --getsz "$e") linear $e 0"
	try ext4-through-a-dm-device "$e" /dev/mapper/k1lin --data /dev/mapper/k1lin
	try ext4-held-by-a-dm-device "$e" "$e" --data "$e"
	dmsetup remove k1lin
	mknod "$W/ext4node" b $(lsblk -dno MAJ:MIN "$e" | tr ':' ' ')
	ln -s ext4node "$W/link1"; ln -s "$W/link1" "$W/link2"
	try ext4-link-to-link-to-mknod-alias "$e" "$W/link2" --data "$W/link2"
	try ext4-path-with-dots "$e" "/dev/../dev/${e##*/}" --data "/dev/../dev/${e##*/}"

	# ---- flags given twice and in odd orders
	try twice-empty-then-ext4 "$e" - --data "$EMPTY" --data "$e"
	try twice-file-then-ext4 "$e" - --data file:1G --data "$e"
	try odd-order "$e" - --adopt-volume home/db --data "$e" --node n1 --unsupported --name k
	try data-with-join "$e" - --join /nonexistent.cred --data "$e"
	try remove-with-data "$e" - remove --data "$e"
	try data-relative "$e" - --data "${e#/}"

	# ---- the file form, when the path already holds something
	install -d -m 700 /var/lib/nextgen-data
	truncate -s 1G "$DF"; mkfs.ext4 -q -F "$DF"
	try file-there-with-ext4 "$DF" "file:$DF" --data file:1G
	rm -f "$DF"
	truncate -s 1G "$DF"; head -c 4194304 /dev/urandom | dd of="$DF" bs=1M seek=512 conv=notrunc status=none
	try file-there-data-in-the-middle "$DF" "file:$DF" --data file:1G
	rm -f "$DF"
	truncate -s 1G "$W/img/userfile.img"; mkfs.ext4 -q -F "$W/img/userfile.img"; ln -s "$W/img/userfile.img" "$DF"
	try file-is-a-link-to-a-file-with-ext4 "$W/img/userfile.img" "file:$DF" --data file:1G
	rm -f "$DF"
	ln -s "$e" "$DF"
	try file-is-a-link-to-a-disk-with-ext4 "$e" "file:$DF" --data file:1G
	rm -f "$DF"
	seq 1 1500000 >"$DF"
	try file-there-small-with-text "$DF" "file:$DF" --data file:1G
	rm -f "$DF"
	mkdir "$DF"
	try file-path-is-a-folder - "file:$DF" --data file:1G
	rmdir "$DF"
	try file-too-large-for-the-disk - - --data file:1024G
	try file-leaves-under-2GB - - --data file:16G
	rmdir /var/lib/nextgen-data
	echo
	echo "loop devices left for later steps: empty $EMPTY, ext4 $EXT4, zap $ZAP"
	printf '%s\n' "$EMPTY" >"$W/empty.dev"; printf '%s\n' "$EXT4" >"$W/ext4.dev"; printf '%s\n' "$ZAP" >"$W/zap.dev"
}

race() { # the first look sees an empty disk; a filesystem is made while the packages install
	local l h1 h2 code
	l=$(mk race)
	echo "== race: sudo ./nextgen/install --data $l, and mkfs.ext4 $l once install has passed its first look"
	echo "disk before: $(hh "$l")"
	(
		until grep -q "the machine has what it needs" "$O/race.txt" 2>/dev/null; do sleep 0.1; done
		mkfs.ext4 -q "$l" && mount "$l" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
		echo "made at $(date +%T.%N | cut -c1-12): ext4 with important.txt; disk now $(hh "$l")" >"$O/race.made"
	) &
	"$I" --data "$l" >"$O/race.txt" 2>&1 </dev/null
	code=$?
	wait
	cat "$O/race.made"
	echo "disk after install ended: $(hh "$l")"
	echo "exit $code; words:"
	grep -nE 'data:|has what it needs|Ubuntu.s archive|added ' "$O/race.txt" | sed 's/^/  /'
	tail -1 "$O/race.txt" | sed 's/^/  last: /'
	mount -o ro "$l" "$W/mnt" && echo "important.txt after: $(sha256sum <"$W/mnt/important.txt" | cut -c1-16) (it was $(sha256sum </etc/services | cut -c1-16))" && umount "$W/mnt"
	echo "left on the machine: record $(cat /etc/nextgen/bundle.record 2>/dev/null | tr '\n' ' ')"
}

pvlast() { # the last layer by itself: what pvcreate -qq does when the race lands after the second look
	local l
	for c in ext4 mounted swap gpt random; do
		l=$(mk "pv-$c")
		case $c in
		ext4) mkfs.ext4 -q "$l" ;;
		mounted) mkfs.ext4 -q "$l" && mount "$l" "$W/mnt" ;;
		swap) mkswap -q "$l" >/dev/null ;;
		gpt) printf 'label: gpt\n' | sfdisk -q "$l" >/dev/null ;;
		random) head -c 4096 /dev/urandom | dd of="$l" bs=4096 seek=10 conv=notrunc status=none ;;
		esac
		b=$(hh "$l")
		out=$(pvcreate -qq "$l" 2>&1 </dev/null); code=$?
		a=$(hh "$l")
		echo "== pvcreate -qq on $c: exit $code; bytes $b -> $a: $([ "$a" = "$b" ] && echo same || echo CHANGED); words: $(printf '%s' "$out" | tr '\n' ' ')"
		[ "$c" = mounted ] && umount "$W/mnt"
		pvremove -ff -qq "$l" >/dev/null 2>&1
	done
}

newlink() { # volumes.img.new is a link to someone's file: fallocate follows it
	local t=$W/img/someones.img
	seq 1 2000000 >"$t"; chmod 644 "$t"
	install -d -m 700 /var/lib/nextgen-data
	ln -s "$t" "$DF.new"
	echo "== newlink: $DF.new -> $t; sudo ./nextgen/install --data file:1G"
	echo "target before: $(stat -c '%s bytes, mode %a' "$t"), $(hh "$t")"
	"$I" --data file:1G >"$O/newlink.txt" 2>&1 </dev/null
	echo "exit $?"
	echo "target after: $(stat -c '%s bytes, mode %a' "$t"), $(hh "$t"); its first $(seq 1 2000000 | wc -c) bytes $(head -c "$(seq 1 2000000 | wc -c)" "$t" | sha256sum | cut -c1-16)"
	grep -nE 'data:|Nothing was' "$O/newlink.txt" | sed 's/^/  /'
	tail -1 "$O/newlink.txt" | sed 's/^/  last: /'
	ls -la /var/lib/nextgen-data; losetup -a | grep -E 'someones|volumes' ; ls /etc/systemd/system/nextgen-data.service 2>&1; grep -E '^(data|vg|datafile)=' /etc/nextgen/bundle.record
}

"$@"

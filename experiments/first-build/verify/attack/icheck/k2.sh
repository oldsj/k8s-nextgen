#!/bin/bash
# k2.sh: the independent check's attacks on `install --data` that go past install's first look.
# Runs on a throwaway test VM as root, from /var/tmp/k1, beside the unpacked bundle (nextgen/).
#   k2.sh zapfull    a disk whose partition table was zapped, its ext4 partition intact from 1 MiB:
#                    the whole install, then one declared volume
#   k2.sh after      on that cluster: a second --data, flags twice, a re-install, remove, remove
#                    --purge, a second disk after the purge, --adopt-volume for another group's volume
#   k2.sh filefull   --data file:1G, a volume, remove, remove --purge: the file and its bytes
set -u
W=/var/tmp/k1
I=$W/nextgen/install
O=$W/out
DF=/var/lib/nextgen-data/volumes.img
mkdir -p "$O" "$W/img" "$W/mnt"
cd "$W" || exit 1
hh() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
tailh() { tail -c +1048577 "$1" | sha256sum | cut -c1-16; } # everything after the first mebibyte
words() { grep -E '^ +(met|missing) +data:|^install: data:|^data:|^kept:|^it keeps|^note:|^adopt:|^removed|Nothing was|nothing was|^install: [0-9]+ of|^install: the binary|^install: done' "$1" | sed 's/^/  /'; }
decl() { # decl NAME...: a volume and a busybox that keeps a marker on it, for each name
	local n first=1
	printf '{"changes":['
	for n in "$@"; do
		[ $first = 1 ] || printf ','
		first=0
		printf '{"op":"put","kind":"volume","name":"%s","fields":{"class":"pinned","size":"256Mi"}},' "$n"
		printf '{"op":"put","kind":"workload","name":"w%s","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","command":["sh","-c","[ -e /data/k1-marker ] || echo made-$(date +%%s)-$$ >/data/k1-marker; exec sleep 1000000"],"memory":"128Mi","mounts":[{"volume":"%s","path":"/data"}]}}' "$n" "$n"
	done
	printf ']}\n'
}
markers() { # each mounted logical volume of the group, with its marker
	local m
	for m in $(findmnt -rno TARGET,SOURCE | awk '$2 ~ /^\/dev\/mapper\/nextgen-/ { print $1 }'); do
		printf '  %s: %s\n' "$(findmnt -rno SOURCE "$m" | head -1)" "$(cat "$m/data/k1-marker" 2>/dev/null || echo no-marker)"
	done
}
lvsay() { lvs --noheadings -o vg_name,lv_name,lv_size,lv_tags 2>/dev/null | sed 's/^ */  lv: /'; }

zapfull() {
	local l code
	truncate -s 1G "$W/img/zap.img"; l=$(losetup -P --find --show "$W/img/zap.img")
	printf 'label: gpt\n,,L\n' | sfdisk -q "$l" >/dev/null; udevadm settle
	mkfs.ext4 -q "${l}p1" && mount "${l}p1" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	echo "the disk: GPT, one ext4 partition from sector $(cat /sys/class/block/"${l##*/}"p1/start), important.txt in it ($(sha256sum </etc/services | cut -c1-16)); then sgdisk -Z"
	sgdisk -Z "$l" >/dev/null 2>&1; losetup -d "$l"; l=$(losetup --find --show "$W/img/zap.img")
	printf '%s\n' "$l" >"$W/zap.dev"
	recover() { # is the old filesystem still there, 1 MiB in? Read-only.
		local r
		r=$(losetup -r -o 1048576 --find --show "$W/img/zap.img") || return 1
		if mount -o ro,noload "$r" "$W/mnt" 2>/dev/null; then
			echo "  the old filesystem mounts read-only from 1 MiB in; important.txt $(sha256sum <"$W/mnt/important.txt" | cut -c1-16)"
			umount "$W/mnt"
		else
			echo "  the old filesystem no longer mounts from 1 MiB in: $(blkid -p -o value -s TYPE "$r" 2>/dev/null || true)"
		fi
		losetup -d "$r"
	}
	echo "before: whole disk $(hh "$l"); after its first mebibyte $(tailh "$l"); blkid -p: [$(blkid -p "$l" 2>&1)]; lsblk children: $(lsblk -nrpo NAME "$l" | tail -n +2 | wc -l)"
	recover
	echo "== sudo ./nextgen/install --data $l"
	"$I" --data "$l" >"$O/zapfull.txt" 2>&1 </dev/null
	code=$?
	echo "exit $code"
	words "$O/zapfull.txt"
	echo "after install: whole disk $(hh "$l"); after its first mebibyte $(tailh "$l")"
	pvs --noheadings -o pv_name,vg_name,pe_start 2>/dev/null | sed 's/^ */  pv: /'
	recover
	[ "$code" = 0 ] || { tail -5 "$O/zapfull.txt"; return 1; }
	echo "== one declared volume: sudo nextgen apply -f notes.json --tenant home --wait"
	decl notes >"$W/notes.json"
	/usr/local/bin/nextgen apply -f "$W/notes.json" --tenant home --wait >"$O/zapfull.apply" 2>&1
	echo "apply exit $?: $(tail -2 "$O/zapfull.apply" | tr '\n' ' ')"
	lvsay
	echo "after the volume: after the disk's first mebibyte $(tailh "$l")"
	recover
	markers
}

after() {
	local l b a code x o
	l=$(cat "$W/zap.dev")
	echo "the node's group is on $l; markers now:"; markers
	run() { # run LABEL HASHDEV ARGS...
		local label=$1 hp=$2; shift 2
		printf '\n== %s: sudo ./nextgen/install %s\n' "$label" "$*"
		[ "$hp" = - ] || b=$(hh "$hp")
		"$I" "$@" >"$O/$label.txt" 2>&1 </dev/null; code=$?
		[ "$hp" = - ] || { a=$(hh "$hp"); echo "bytes ($hp) before $b after $a: $([ "$a" = "$b" ] && echo same || echo CHANGED)"; }
		echo "exit $code"; words "$O/$label.txt"
	}
	run second-disk /dev/sdb --data /dev/sdb
	run file-when-group-on-disk - --data file:1G
	ls -la /var/lib/nextgen-data 2>&1 | head -3
	run twice-ours-then-second /dev/sdb --data "$l" --data /dev/sdb
	x=$(/usr/local/bin/nextgen view workload wnotes --tenant home --field instance.id 2>/dev/null)-$(/usr/local/bin/nextgen view workload wnotes --tenant home --field instance.generation 2>/dev/null)
	run reinstall-over-volumes - --data /dev/sdb --data "$l"
	echo "instance of wnotes before $x, after $(/usr/local/bin/nextgen view workload wnotes --tenant home --field instance.id 2>/dev/null)-$(/usr/local/bin/nextgen view workload wnotes --tenant home --field instance.generation 2>/dev/null)"
	markers; lvsay

	printf '\n== remove: sudo ./nextgen/install remove\n'
	"$I" remove >"$O/remove.txt" 2>&1 </dev/null; echo "exit $?"; words "$O/remove.txt"
	a=$(hh "$l"); echo "disk after remove: $a"; lvsay
	printf '\n== purge: echo home | sudo ./nextgen/install remove --purge\n'
	echo home | "$I" remove --purge >"$O/purge.txt" 2>&1; echo "exit $?"; words "$O/purge.txt"
	b=$(hh "$l"); echo "disk after remove --purge: $b: $([ "$a" = "$b" ] && echo same || echo CHANGED)"; lvsay
	vgs --noheadings -o vg_name,pv_count,lv_count 2>/dev/null | sed 's/^ */  vg: /'

	run second-disk-after-purge /dev/sdb --data /dev/sdb
	run file-after-purge - --data file:1G

	# a labelled volume in another group, and --adopt-volume naming it
	truncate -s 1G "$W/img/other.img"; o=$(losetup --find --show "$W/img/other.img")
	pvcreate -qq "$o" && vgcreate -qq k1other "$o" && lvcreate -qq -y -L 256M -n ngv-elsewhere k1other >/dev/null
	mkfs.ext4 -q /dev/k1other/ngv-elsewhere && mount /dev/k1other/ngv-elsewhere "$W/mnt" && mkdir "$W/mnt/data" && echo "another group data" >"$W/mnt/data/k1-marker" && umount "$W/mnt"
	lvchange -q --addtag nextgen.name=home/elsewhere --addtag "nextgen.fs=$(blkid -o value -s UUID /dev/k1other/ngv-elsewhere)" k1other/ngv-elsewhere
	vgchange -qq -an k1other; vgchange -qq -ay k1other
	x=$(hh "$o")
	run reinstall-adopt - --data "$l" --adopt-volume home/notes --adopt-volume home/elsewhere
	if [ "$code" = 0 ]; then
		decl notes elsewhere >"$W/two.json"
		/usr/local/bin/nextgen apply -f "$W/two.json" --tenant home --wait >"$O/adopt.apply" 2>&1
		echo "apply exit $?: $(tail -2 "$O/adopt.apply" | tr '\n' ' ')"
		markers; lvsay
		echo "the other group's disk before $x after $(hh "$o"): $([ "$x" = "$(hh "$o")" ] && echo same || echo CHANGED)"
	fi
}

filefull() {
	local a b c code
	echo "== sudo ./nextgen/install --data file:1G"
	"$I" --data file:1G >"$O/filefull.txt" 2>&1 </dev/null; echo "exit $?"; words "$O/filefull.txt"
	decl notes >"$W/notes.json"
	/usr/local/bin/nextgen apply -f "$W/notes.json" --tenant home --wait >"$O/filefull.apply" 2>&1
	echo "apply exit $?: $(tail -2 "$O/filefull.apply" | tr '\n' ' ')"
	markers; lvsay; losetup -a | grep volumes
	printf '\n== a second --data file:2G, and --data /dev/sdb, on the running cluster\n'
	b=$(hh /dev/sdb)
	"$I" --data file:2G >"$O/file2.txt" 2>&1 </dev/null; echo "file:2G exit $?"; words "$O/file2.txt"; stat -c '  the file: %s bytes' "$DF"
	"$I" --data /dev/sdb >"$O/file3.txt" 2>&1 </dev/null; echo "/dev/sdb exit $?"; words "$O/file3.txt"
	echo "  /dev/sdb before $b after $(hh /dev/sdb)"
	markers
	printf '\n== remove\n'
	"$I" remove >"$O/fremove.txt" 2>&1 </dev/null; echo "exit $?"; words "$O/fremove.txt"
	echo "  still mounted after remove: $(findmnt -rno TARGET,SOURCE | grep -c nextgen-) of the group's volumes; processes of instances left: $(pgrep -fc 'runsc|sleep 1000000')"
	sync; a=$(hh "$DF"); echo "the file after remove: $a, $(stat -c '%s bytes, mode %a' "$DF")"
	cp --sparse=always "$DF" "$W/img/after-remove.img"
	printf '\n== echo home | remove --purge\n'
	echo home | "$I" remove --purge >"$O/fpurge.txt" 2>&1; echo "exit $?"; words "$O/fpurge.txt"
	sync; c=$(hh "$DF"); echo "the file after remove --purge: $c: $([ "$a" = "$c" ] && echo same || echo CHANGED), $(stat -c '%s bytes, mode %a' "$DF")"
	echo "  still mounted after remove --purge: $(findmnt -rno TARGET,SOURCE | grep -c nextgen-)"
	cmp -l "$W/img/after-remove.img" "$DF" | awk 'NR == 1 { f = $1 } { l = $1 } END { printf "  bytes that differ between the two: %d, from offset %d to %d\n", NR, f, l }'
	for x in /dev/nextgen/ngv-*; do [ -e "$x" ] && echo "  fsck -n $x: $(fsck.ext4 -n "$x" 2>&1 | tail -1)"; done
	lvsay; losetup -a | grep volumes; ls /etc/systemd/system/nextgen-data.service 2>&1
	printf '\n== after the purge: --data /dev/sdb, then --data file:1G --adopt-volume home/notes\n'
	b=$(hh /dev/sdb)
	"$I" --data /dev/sdb >"$O/file4.txt" 2>&1 </dev/null; echo "/dev/sdb exit $?"; words "$O/file4.txt"
	echo "  /dev/sdb before $b after $(hh /dev/sdb)"
	"$I" --data file:1G --adopt-volume home/notes >"$O/file5.txt" 2>&1 </dev/null; echo "file:1G exit $?"; words "$O/file5.txt"
	/usr/local/bin/nextgen apply -f "$W/notes.json" --tenant home --wait >"$O/file5.apply" 2>&1
	echo "apply exit $?: $(tail -2 "$O/file5.apply" | tr '\n' ' ')"
	markers; lvsay
}

"$@"

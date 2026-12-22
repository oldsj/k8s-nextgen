#!/bin/bash
# k3.sh: the independent check of `install --data`, third part. On a throwaway test VM as root,
# from /var/tmp/k1, beside the unpacked bundle (nextgen/).
#   k3.sh fixtry    the smallest fix tried on a copy: the zero check widened from 1 MiB to 64 MiB
#                   at each end; verdicts of the product's functions, sourced, before and after
#   k3.sh pvro      pvcreate -qq on a disk mounted read-only
#   k3.sh foreign   a disk that carries someone else's volume group which happens to be named nextgen
set -u
W=/var/tmp/k1
I=$W/nextgen/install
O=$W/out
mkdir -p "$O" "$W/img" "$W/mnt"
cd "$W" || exit 1
mk() { truncate -s "${2:-1G}" "$W/img/$1.img" && losetup --find --show "$W/img/$1.img"; }
hh() { sha256sum "$1" 2>/dev/null | cut -c1-16; }
verdict() { bash -c '. "$1"; f=$(data_probe "$2"); printf "%s\n" "$f" | data_verdict' _ "$1" "$2" 2>&1; }

fixtry() {
	local l n
	cp "$I" "$W/install.fix"
	# only inside data_probe's python: the window read at each end
	sed -i '/^python3 -I - "\$dev" <<.PY.$/,/^PY$/ s/1048576/67108864/g' "$W/install.fix"
	diff "$I" "$W/install.fix" | sed 's/^/  /'
	l=$(mk f-empty); echo "empty $l" >"$W/fix.devs"
	l=$(mk f-middle); head -c 4194304 /dev/urandom | dd of="$l" bs=1M seek=512 conv=notrunc status=none; echo "data-in-the-middle $l" >>"$W/fix.devs"
	for n in gpt dos; do
		truncate -s 1G "$W/img/f-$n.img"; l=$(losetup -P --find --show "$W/img/f-$n.img")
		printf 'label: %s\n,,L\n' "$n" | sfdisk -q "$l" >/dev/null; udevadm settle
		mkfs.ext4 -q "${l}p1" && mount "${l}p1" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
		if [ $n = gpt ]; then sgdisk -Z "$l" >/dev/null 2>&1; else dd if=/dev/zero of="$l" bs=512 count=1 conv=notrunc status=none; fi
		losetup -d "$l"; l=$(losetup --find --show "$W/img/f-$n.img"); echo "$n-table-gone-ext4-from-1MiB $l" >>"$W/fix.devs"
	done
	l=$(mk f-btrfs); mkfs.btrfs -q "$l" >/dev/null && mount "$l" "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	dd if=/dev/zero of="$l" bs=1M count=1 conv=notrunc status=none; echo "btrfs-first-MiB-zeroed $l" >>"$W/fix.devs"
	echo "second-disk-8GiB /dev/sdb" >>"$W/fix.devs"
	while read -r n l; do
		printf '%s (%s)\n  as shipped: %s\n  64 MiB at each end: %s\n' "$n" "$l" "$(verdict "$I" "$l")" "$(verdict "$W/install.fix" "$l")"
	done <"$W/fix.devs"
	echo "the probe's time on /dev/sdb, 8 GiB: as shipped $( { /usr/bin/time -f %es bash -c '. "$1"; data_probe /dev/sdb >/dev/null' _ "$I"; } 2>&1 | tail -1), widened $( { /usr/bin/time -f %es bash -c '. "$1"; data_probe /dev/sdb >/dev/null' _ "$W/install.fix"; } 2>&1 | tail -1)"
	echo "reading all of /dev/sdb for a byte that is not zero: $( { /usr/bin/time -f %es cmp -s -n "$(blockdev --getsize64 /dev/sdb)" /dev/sdb /dev/zero; } 2>&1 | tail -1)"
}

pvro() {
	local l b a out code
	l=$(mk pv-ro); mkfs.ext4 -q "$l" && mount -o ro,noload "$l" "$W/mnt"
	b=$(hh "$l"); out=$(pvcreate -qq "$l" 2>&1 </dev/null); code=$?; a=$(hh "$l")
	echo "== pvcreate -qq on a disk mounted read-only: exit $code; bytes $b -> $a: $([ "$a" = "$b" ] && echo same || echo CHANGED); words: $(printf '%s' "$out" | tr '\n' ' ')"
	umount "$W/mnt"
}

foreign() {
	local l b a code
	l=$(mk foreign 2G)
	pvcreate -qq "$l" && vgcreate -qq nextgen "$l" && lvcreate -qq -y -L 512M -n userdata nextgen >/dev/null
	mkfs.ext4 -q /dev/nextgen/userdata && mount /dev/nextgen/userdata "$W/mnt" && cp /etc/services "$W/mnt/important.txt" && umount "$W/mnt"
	echo "the disk $l: someone's volume group named nextgen, one logical volume userdata, ext4, important.txt"
	b=$(hh /dev/nextgen/userdata); echo "userdata before: $b; whole disk $(hh "$l")"
	echo "== sudo ./nextgen/install --data $l (a machine never installed)"
	"$I" --data "$l" >"$O/foreign.txt" 2>&1 </dev/null; code=$?
	echo "exit $code"
	grep -E '^ +(met|missing) +data:|^install: data:|^data:|^note:|^adopt:|^install: done' "$O/foreign.txt" | sed 's/^/  /'
	echo "userdata after install: $(hh /dev/nextgen/userdata); whole disk $(hh "$l")"
	[ "$code" = 0 ] || return 0
	printf '{"changes":[{"op":"put","kind":"volume","name":"notes","fields":{"class":"pinned","size":"256Mi"}},{"op":"put","kind":"workload","name":"wnotes","fields":{"image":"docker.io/library/busybox:1.37","user":"1000","command":["sh","-c","echo k1 >/data/k1-marker; exec sleep 1000000"],"memory":"128Mi","mounts":[{"volume":"notes","path":"/data"}]}}]}\n' >"$W/notes.json"
	/usr/local/bin/nextgen apply -f "$W/notes.json" --tenant home --wait >"$O/foreign.apply" 2>&1
	echo "apply exit $?: $(tail -1 "$O/foreign.apply")"
	lvs --noheadings -o vg_name,lv_name,lv_size,lv_tags 2>/dev/null | sed 's/^ */  lv: /'
	/usr/local/bin/nextgen agent volumes --volume-group nextgen --json | python3 -I -c 'import json,sys
for l in json.load(sys.stdin): print("  agent volumes:", l["lv"], "name=%r aside=%s open=%s" % (l["name"], l["aside"], l["open"]))'
	a=$(hh /dev/nextgen/userdata); echo "userdata after a declared volume: $a: $([ "$a" = "$b" ] && echo same || echo CHANGED); whole disk $(hh "$l")"
	echo home | "$I" remove --purge >"$O/foreign.purge" 2>&1; echo "remove --purge exit $?"
	grep -E '^kept:|^it keeps' "$O/foreign.purge" | sed 's/^/  /'
	a=$(hh /dev/nextgen/userdata); echo "userdata after remove --purge: $a: $([ "$a" = "$b" ] && echo same || echo CHANGED)"
	lvs --noheadings -o vg_name,lv_name 2>/dev/null | sed 's/^ */  lv: /'
}

"$@"

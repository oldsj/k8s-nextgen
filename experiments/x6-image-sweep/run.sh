#!/usr/bin/env bash
# x6: which public container images start and serve in the Sandbox class as it is: under runsc,
# as a fixed non-root user, with no added capabilities, a read-only root, and listeners that must
# be reachable on IPv6?
#
# For each image in a list file, one short run:
#   1. the user the image declares (config User, and whether /etc/passwd names it);
#   2. started under runsc as that user by number, or 1000:1000 when it declares root; umoci's
#      default capabilities (three, none usable by a user other than root) and nothing added;
#      a read-only root, with /tmp as a tmpfs (mode 1777) and each VOLUME the image declares as
#      a tmpfs owned by the user it runs as (mode 0755), as the build gives a new volume's root;
#      the image's own environment plus what the list adds;
#   3. up for 60 s, or the exit and the last lines of its output;
#   4. its listeners, read from the sandbox's /proc/net/{tcp,tcp6,udp,udp6} with a static busybox
#      copied into the root (/.x6/busybox), and each TCP port probed from the node over IPv6 and
#      IPv4;
#   5. memory after 60 s: the sandbox's cgroup (memory.current) and runsc events' own figure;
#   6. whether the reference has a linux/amd64 image.
#
# The list file: an image reference on a line of its own, then optional settings for it, each on
# an indented line (# starts a comment):
#   docker.io/library/postgres:17
#     name pg                     a label for the results (default: from the reference)
#     user 999:999                the user to run as, instead of the rule above
#     env POSTGRES_PASSWORD=x     added to the environment (repeatable)
#     tmpfs /var/lib/postgresql   another writable path (repeatable)
#     arg postgres                the process's arguments, one per line, replacing the image's
#     file apps/a.js /app/a.js    a file from this folder copied into the root before the start
#     novolume /etc/app           no tmpfs over this declared VOLUME: the image's files stay seen
#     rw                          a writable root (runsc's overlay) instead of a read-only one
# A reference with both a tag and a digest is pulled by the digest.
#
# Run on the laptop. The machine is MICROVM_SSH from experiments/local.env (X6_ENV names another
# file). The script copies itself, the list and apps/ to the machine and runs there as root.
#
#   run.sh LIST     test each image; results go to X6_OUT (default: a new temporary folder)
#   run.sh clean    remove everything a run made on the machine
#
# X6_PAR: images tested at once (default 2). X6_MAX_MB: skip an image whose compressed layers
# are larger (default 7000). X6_UP: seconds an image must stay up (default 60).
set -uo pipefail

W=/var/tmp/x6 # the machine's scratch folder: bundles, logs, results
if [ "${1:-}" != remote ]; then
	here=$(cd "$(dirname "$0")" && pwd)
	if [ -z "${MICROVM_SSH:-}" ]; then
		# shellcheck disable=SC1090
		. "${X6_ENV:-$here/../local.env}"
	fi
	H=${MICROVM_SSH:?MICROVM_SSH is not set: see experiments/local.env}
	ssh -o BatchMode=yes "$H" "sudo mkdir -p $W/apps && sudo tee $W/run.sh >/dev/null" <"$0" || exit 1
	case ${1:-} in
	clean)
		ssh -o BatchMode=yes "$H" "sudo bash $W/run.sh remote clean" </dev/null
		exit ;;
	''|-*) echo "usage: run.sh LIST | clean" >&2; exit 2 ;;
	esac
	list=$1
	[ -r "$list" ] || { echo "no list file $list" >&2; exit 2; }
	ssh -o BatchMode=yes "$H" "sudo tee $W/list >/dev/null" <"$list" || exit 1
	tar -C "$here" -cf - apps | ssh -o BatchMode=yes "$H" "sudo tar -C $W -xf -" || exit 1
	# shellcheck disable=SC2029
	ssh -o BatchMode=yes "$H" "sudo X6_PAR='${X6_PAR:-}' X6_MAX_MB='${X6_MAX_MB:-}' X6_UP='${X6_UP:-}' bash $W/run.sh remote run" </dev/null
	out=${X6_OUT:-$(mktemp -d)}
	mkdir -p "$out"
	ssh -o BatchMode=yes "$H" "sudo tar -C $W -cf - out" | tar -C "$out" -xf - &&
		echo "results: $out/out/results.jsonl, logs in $out/out"
	exit
fi

# ---- on the machine, as root
R=/run/x6 # runsc's state
OUT=$W/out
PAR=${X6_PAR:-2}
[ -n "$PAR" ] || PAR=2
MAXMB=${X6_MAX_MB:-7000}
[ -n "$MAXMB" ] || MAXMB=7000
UP=${X6_UP:-60}
[ -n "$UP" ] || UP=60
KEEP_GIB=8
MEM=$((3 << 30)) # each sandbox's memory limit
RUNSC="runsc --root $R"

say() { printf '%s\n' "$*"; }

clean() {
	for id in $($RUNSC list -quiet 2>/dev/null | grep '^x6-'); do
		$RUNSC kill "$id" KILL >/dev/null 2>&1
		$RUNSC delete --force "$id" >/dev/null 2>&1
	done
	for n in $(ip netns list | awk '/^x6n/ {print $1}'); do ip netns del "$n"; done
	for l in $(ip -o link | awk -F': ' '$2 ~ /^x6h/ {sub(/@.*/, "", $2); print $2}'); do ip link del "$l"; done
	nft delete table ip x6 2>/dev/null
	[ -f $W/ip_forward.orig ] && sysctl -qw net.ipv4.ip_forward="$(cat $W/ip_forward.orig)"
	for c in /sys/fs/cgroup/x6/*/; do [ -d "$c" ] && rmdir "$c" 2>/dev/null; done
	rmdir /sys/fs/cgroup/x6 2>/dev/null
	# runsc leaves a network namespace bound at null-netns in its root
	grep -o " $R/[^ ]*" /proc/mounts | while read -r m; do umount "$m"; done
	rm -rf "$W" "$R"
	say "clean: $(ls -d $W $R /sys/fs/cgroup/x6 2>/dev/null | tr '\n' ' ')(nothing listed is left)"
}

setup() {
	mkdir -p "$OUT" "$R" $W/j
	: >"$OUT/results.jsonl"
	[ -f $W/ip_forward.orig ] || sysctl -n net.ipv4.ip_forward >$W/ip_forward.orig
	sysctl -qw net.ipv4.ip_forward=1
	nft delete table ip x6 2>/dev/null
	# Outbound IPv4 for images that fetch something as they start; nothing inbound from outside.
	nft -f - <<-'EOF'
	table ip x6 {
		chain post { type nat hook postrouting priority 100; ip saddr 10.66.0.0/16 oifname != "x6h*" masquerade; }
	}
	EOF
	# The node's upstream resolver, as the sandbox's nameserver.
	DNS=$(awk '/^nameserver/ {print $2; exit}' /run/systemd/resolve/resolv.conf 2>/dev/null)
	[ -n "$DNS" ] || DNS=$(awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)
	echo "$DNS" >$W/dns
	say "machine: $(uname -m), kernel $(uname -r), $(runsc --version | head -1), $(skopeo --version), $(umoci --version)"
}

# net N: the workload's namespace x6nN, eth0 10.66.N.2/24 and fd66:0:0:N::2/64, the node's side
# x6hN with .1 and ::1 in the machine's own namespace.
net() {
	local n=$1 ns=x6n$1 h=x6h$1
	ip netns del $ns 2>/dev/null
	ip link del $h 2>/dev/null
	ip netns add $ns &&
		ip link add $h type veth peer name eth0 netns $ns &&
		ip link set $h up &&
		ip addr add 10.66.$n.1/24 dev $h &&
		ip addr add fd66:0:0:$n::1/64 dev $h nodad &&
		ip -n $ns link set lo up &&
		ip -n $ns link set eth0 up &&
		ip -n $ns addr add 10.66.$n.2/24 dev eth0 &&
		ip -n $ns addr add fd66:0:0:$n::2/64 dev eth0 nodad &&
		ip -n $ns route add default via 10.66.$n.1 &&
		ip -n $ns -6 route add default via fd66:0:0:$n::1
}

# inroot ROOTFS CMD...: run our busybox chrooted into the image's root, so that a path is
# resolved inside it (an image's symlink cannot lead a write out of the root).
inroot() { local r=$1; shift; chroot "$r" /.x6/busybox "$@"; }

# hex4 HEX: an address from /proc/net/tcp (little-endian, 8 hex digits) in dotted form
hex4() { local h=$1; printf '%d.%d.%d.%d' $((16#${h:6:2})) $((16#${h:4:2})) $((16#${h:2:2})) $((16#${h:0:2})); }
# hex6 HEX: an address from /proc/net/tcp6 (32 hex digits), named when it is one of interest
hex6() {
	case $1 in
	00000000000000000000000000000000) echo '::' ;;
	00000000000000000000000001000000) echo '::1' ;;
	0000000000000000FFFF0000*) echo "::ffff:$(hex4 "${1:24:8}")" ;;
	*) echo "$1" ;;
	esac
}

# listeners FILE: "proto addr port" for each listening TCP socket and each bound UDP socket
listeners() {
	local proto _sl laddr st rest a p
	while read -r proto _sl laddr _ st rest; do
		a=${laddr%:*}
		p=$((16#${laddr##*:}))
		case $proto in
		tcp) [ "$st" = 0A ] || continue; a=$(hex4 "$a") ;;
		tcp6) [ "$st" = 0A ] || continue; a=$(hex6 "$a") ;;
		udp) a=$(hex4 "$a") ;;
		udp6) a=$(hex6 "$a") ;;
		*) continue ;;
		esac
		[ "$p" = 0 ] && continue
		echo "$proto $a $p"
	done <"$1" | sort -u
}

# probe ADDR PORT: does a TCP connect from the node reach it?
probe() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo yes || echo no; }

# job N: test the image at entry N of the parsed list
job() {
	local n=$1 e=$W/j/$1
	local ref name user rw
	ref=$(cat $e/ref) name=$(cat $e/name) user=$(cat $e/user 2>/dev/null)
	rw=$([ -f $e/rw ] && echo 1 || echo 0)
	local id=x6-$n d=$e/w log=$e/log
	mkdir -p "$d"
	local pull=$ref
	# docker://name:tag@digest is refused by containers/image: pull by the digest
	if [[ $ref == *@sha256:* ]]; then
		local base=${ref%@*} dig=${ref#*@}
		local last=${base##*/}
		[[ $last == *:* ]] && base=${base%:*}
		pull=$base@$dig
	fi
	local amd64 verdict="" note=""
	emit() {
		jq -cn --arg n "$n" --arg name "$name" --arg ref "$ref" --arg verdict "$verdict" --arg note "$note" \
			--arg amd64 "${amd64:-}" --arg mb "${mb:-}" --arg cfguser "${cfguser:-}" --arg pwname "${pwname:-}" \
			--arg ranas "${ranas:-}" --arg up "${up:-}" --arg exit "${exitst:-}" --arg tail "${tail:-}" \
			--arg listen "${listen:-}" --arg cls "${cls:-}" --arg v6 "${v6:-}" --arg v4 "${v4:-}" \
			--arg memcg "${memcg:-}" --arg memev "${memev:-}" --arg added "${added:-}" --arg tmpfs "${tmpfsl:-}" \
			--arg rw "$rw" '$ARGS.named' >>"$OUT/results.jsonl"
		say "[$n] $name: ${verdict} ${up:-} ${cls:-} ${note}"
	}
	# 6. an amd64 image, and the credential question
	if ! skopeo inspect --raw "docker://$pull" >$e/raw.json 2>$e/inspect.err; then
		if grep -qiE 'unauthorized|authentication required|denied|requested access' $e/inspect.err; then
			verdict=private note="not tested: needs a pull credential"
		else
			verdict=error note="inspect: $(tail -1 $e/inspect.err | cut -c1-200)"
		fi
		emit; return
	fi
	if jq -e '.manifests' $e/raw.json >/dev/null 2>&1; then
		amd64=$(jq -r '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64")] | if length > 0 then "yes" else "no" end' $e/raw.json)
	else
		amd64=$(skopeo inspect --config "docker://$pull" 2>/dev/null | jq -r 'if .architecture == "amd64" then "yes" else "no (" + .architecture + ")" end')
	fi
	if [ "$amd64" != yes ]; then
		verdict=no note="no linux/amd64 image"; emit; return
	fi
	skopeo inspect --override-os linux --override-arch amd64 --config "docker://$pull" >$e/cfg.json 2>>$e/inspect.err
	local mb
	mb=$(skopeo inspect --override-os linux --override-arch amd64 "docker://$pull" 2>/dev/null | jq '[.LayersData[].Size] | add / 1048576 | floor')
	if [ "${mb:-0}" -gt "$MAXMB" ]; then
		verdict=skipped note="compressed layers ${mb} MiB, over X6_MAX_MB"; emit; return
	fi
	local avail
	avail=$(df -BM --output=avail $W | tail -1 | tr -dc 0-9)
	if [ $((avail - mb * 3)) -lt $((KEEP_GIB * 1024)) ]; then
		verdict=skipped note="disk: ${avail} MiB free, image ${mb} MiB compressed"; emit; return
	fi
	if ! skopeo copy -q --override-os linux --override-arch amd64 "docker://$pull" "oci:$d/oci:img" >>$log.pull 2>&1; then
		verdict=error note="pull failed: $(tail -1 $log.pull | cut -c1-200)"; emit; rm -rf "$d"; return
	fi
	# umoci 0.4.7 cannot read zstd layers: copy those again, recompressed with gzip
	local unpacked=0
	if umoci unpack --image "$d/oci:img" "$d/b" >>$log.pull 2>&1; then
		unpacked=1
	elif grep -q 'not correct mediatype' $log.pull; then
		rm -rf "$d/oci" "$d/b"
		skopeo copy -q --dest-compress --dest-compress-format gzip --override-os linux --override-arch amd64 "docker://$pull" "oci:$d/oci:img" >>$log.pull 2>&1 &&
			umoci unpack --image "$d/oci:img" "$d/b" >>$log.pull 2>&1 && unpacked=1
	fi
	if [ $unpacked = 0 ]; then
		verdict=error note="unpack failed: $(tail -1 $log.pull | cut -c1-200)"; emit; rm -rf "$d"; return
	fi
	rm -rf "$d/oci"
	local root=$d/b/rootfs
	mkdir -p "$root/.x6" && cp /usr/bin/busybox "$root/.x6/busybox"

	# 1. the user
	local cfguser pwname uid gid ranas
	cfguser=$(jq -r '.config.User // ""' $e/cfg.json)
	uid=$(jq -r '.process.user.uid' $d/b/config.json) gid=$(jq -r '.process.user.gid' $d/b/config.json)
	if [ -n "$user" ]; then
		uid=${user%%:*} gid=${user#*:}
		[ "$gid" = "$user" ] && gid=$uid
	elif [ "$uid" = 0 ]; then
		uid=1000 gid=1000
	fi
	ranas=$uid:$gid
	pwname=$(inroot "$root" awk -F: -v u="$uid" '$3 == u {print $1; exit}' /etc/passwd 2>/dev/null)
	[ -n "$pwname" ] || pwname=-

	# 2. the spec: read-only root, tmpfs for /tmp and the declared volumes, the namespace
	local tmpfsl added
	tmpfsl=$( { echo /tmp; jq -r '.config.Volumes // {} | keys[]' $e/cfg.json; cat $e/tmpfs 2>/dev/null; } |
		sort -u | grep -vxFf <(cat $e/novolume 2>/dev/null; echo /nonexistent-x6) | tr '\n' ' ')
	added=$(cat $e/env 2>/dev/null | tr '\n' ' ')
	for t in $tmpfsl; do inroot "$root" mkdir -p "$t"; done
	if [ -f $e/files ]; then
		while read -r src dst; do
			inroot "$root" mkdir -p "$(dirname "$dst")"
			inroot "$root" sh -c "/.x6/busybox cat > '$dst' && /.x6/busybox chmod 0644 '$dst'" <"$W/$src"
		done <$e/files
	fi
	printf '127.0.0.1\tlocalhost\n::1\tlocalhost\n10.66.%s.2\t%s\n' "$n" "$id" | inroot "$root" sh -c '/.x6/busybox rm -f /etc/hosts; /.x6/busybox cat > /etc/hosts'
	echo "nameserver $(cat $W/dns)" | inroot "$root" sh -c '/.x6/busybox rm -f /etc/resolv.conf; /.x6/busybox cat > /etc/resolv.conf'
	net "$n" || { verdict=error note="network namespace"; emit; rm -rf "$d"; return; }
	local argsj='null' envj tmpj
	[ -f $e/args ] && argsj=$(jq -R . $e/args | jq -s .)
	envj=$( (cat $e/env 2>/dev/null || true) | jq -R . | jq -s .)
	tmpj=$(for t in $tmpfsl; do echo "$t"; done | jq -R . | jq -s .)
	jq --argjson uid "$uid" --argjson gid "$gid" --argjson args "$argsj" --argjson env "$envj" \
		--argjson tmp "$tmpj" --arg ns /run/netns/x6n$n --arg cg /x6/$id --argjson mem $MEM \
		--argjson rw "$rw" --arg host "$id" '
		.process.terminal = false
		| .process.user = {uid: $uid, gid: $gid}
		| (if $args != null then .process.args = $args else . end)
		| ($env | map(split("=")[0])) as $keys
		| .process.env = ([.process.env[] | select((split("=")[0]) as $k | $keys | index($k) | not)] + $env)
		| .hostname = $host
		| .root.readonly = ($rw == 0)
		| .linux.namespaces = ([.linux.namespaces[] | select(.type != "network")] + [{type: "network", path: $ns}])
		| .linux.cgroupsPath = $cg
		| .linux.resources.memory = {limit: $mem, swap: $mem}
		| .mounts += [$tmp[] | {destination: ., type: "tmpfs", source: "tmpfs", options: (if . == "/tmp" then ["nosuid", "nodev", "mode=1777"] else ["nosuid", "nodev", "mode=0755", "uid=\($uid)", "gid=\($gid)"] end)}]
		| (if any(.mounts[]; .destination == "/dev/shm") then . else .mounts += [{destination: "/dev/shm", type: "tmpfs", source: "shm", options: ["nosuid", "noexec", "nodev", "mode=1777", "size=65536k"]}] end)
		' $d/b/config.json >$d/b/c.json && mv $d/b/c.json $d/b/config.json

	# 3. up for UP seconds?
	$RUNSC run --detach --bundle "$d/b" $id >>$log 2>&1 </dev/null
	$RUNSC wait $id >$e/wait.json 2>/dev/null &
	local waiter=$!
	local t0=$SECONDS st up exitst tail
	while :; do
		st=$($RUNSC state $id 2>/dev/null | jq -r .status)
		[ "$st" = running ] || break
		[ $((SECONDS - t0)) -ge "$UP" ] && break
		sleep 2
	done
	local listen="" cls="" v6="" v4="" memcg="" memev=""
	if [ "$st" = running ]; then
		up="up ${UP}s"
		# 4. listeners
		$RUNSC exec $id /.x6/busybox sh -c 'for f in tcp tcp6 udp udp6; do /.x6/busybox sed "1d; s/^/$f /" /proc/net/$f; done' >$e/net.txt 2>>$log
		listeners $e/net.txt >$e/listen.txt
		listen=$(awk '{printf "%s %s:%s; ", $1, $2, $3}' $e/listen.txt)
		local p6=() p4=() a p
		while read -r pr a p; do
			[[ $pr == tcp* ]] || continue
			case $a in 127.*|::1|::ffff:127.*) continue ;; esac
			[ "$(probe fd66:0:0:$n::2 "$p")" = yes ] && p6+=("$p")
			[ "$(probe 10.66.$n.2 "$p")" = yes ] && p4+=("$p")
		done <$e/listen.txt
		v6=${p6[*]:-} v4=${p4[*]:-}
		if grep -qE '^(tcp6|udp6) :: ' $e/listen.txt; then cls='::'
		elif grep -qE '^(tcp|udp) 0\.0\.0\.0 ' $e/listen.txt; then cls='0.0.0.0 only'
		elif [ -s $e/listen.txt ]; then cls='loopback only'
		else cls='none'
		fi
		# 5. memory
		local cgdir
		cgdir=$(find /sys/fs/cgroup/x6 -maxdepth 2 -type d -name "$id*" 2>/dev/null | head -1)
		[ -n "$cgdir" ] && memcg=$(( $(cat "$cgdir/memory.current") / 1048576 ))
		memev=$($RUNSC events --stats $id 2>/dev/null | jq -r '.data.memory.usage.usage // empty | . / 1048576 | floor')
		verdict=up
	else
		sleep 1
		exitst=$(jq -r '.exitStatus // empty' $e/wait.json 2>/dev/null)
		up="exited after $((SECONDS - t0))s"
		verdict=exited
	fi
	tail=$(grep -v '^\s*$' $log | tail -6 | cut -c1-240)
	kill "$waiter" 2>/dev/null
	$RUNSC kill $id KILL >/dev/null 2>&1
	$RUNSC delete --force $id >/dev/null 2>&1
	ip netns del x6n$n 2>/dev/null
	ip link del x6h$n 2>/dev/null
	emit
	cp $log "$OUT/$n-$name.log" 2>/dev/null
	cp $e/listen.txt "$OUT/$n-$name.listen" 2>/dev/null
	rm -rf "$d"
}

# parse: the list into $W/j/N/{ref,name,user,env,tmpfs,args,files,rw}
parse() {
	local n=0 e="" line key val
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%%$'\r'}
		[[ $line =~ ^[[:space:]]*(#|$) ]] && continue
		if [[ $line =~ ^[^[:space:]] ]]; then
			n=$((n + 1)) e=$W/j/$n
			rm -rf "$e" && mkdir -p "$e"
			echo "${line%% *}" >$e/ref
			local nm=${line%% *}
			nm=${nm%@*}; nm=${nm##*/}; nm=${nm//:/-}
			echo "$nm" >$e/name
			continue
		fi
		[ -n "$e" ] || continue
		line=${line#"${line%%[![:space:]]*}"}
		key=${line%% *} val=${line#* }
		[ "$key" = "$line" ] && val=""
		case $key in
		name) echo "$val" >$e/name ;;
		user) echo "$val" >$e/user ;;
		env) echo "$val" >>$e/env ;;
		tmpfs) echo "$val" >>$e/tmpfs ;;
		novolume) echo "$val" >>$e/novolume ;;
		arg) printf '%s\n' "$val" >>$e/args ;;
		file) echo "$val" >>$e/files ;;
		rw) : >$e/rw ;;
		*) say "list: unknown setting $key" ;;
		esac
	done <$W/list
	echo $n
}

case ${2:-} in
clean) clean ;;
run)
	setup
	total=$(parse)
	say "images: $total, $PAR at a time, up ${UP}s each"
	for i in $(seq 1 "$total"); do
		while [ "$(jobs -rp | wc -l)" -ge "$PAR" ]; do sleep 1; done
		job "$i" &
		sleep 1
	done
	wait
	say "done: $(wc -l <"$OUT/results.jsonl") results"
	;;
esac

#!/usr/bin/env bash
# The two pages are true: every command of docs/getting-started.md and docs/an-application.md, in
# order and as it stands there, on a clean machine (PLAN.md, B13).
#
# Usage, as someone who may use sudo with no password: one-machine.sh BUNDLE [reboot|rebooted]
#
#   BUNDLE     the file that bundle/build.sh made. The pages are read from it too
#   reboot     restarts this machine by itself where a page does. Without it that is left out. Then,
#   rebooted   each time it is up again, goes on from there; the second page restarts it once more
#
# It needs a machine that is no node and has nobody's work on it, and the registry of the images. It
# works in ~/nextgen-one-machine.
#
# Each `sh` block runs in a shell of its own, which ends at the first command that fails. It must end
# with 0. A comment before a block says what else it takes, parts divided by ", ":
#   <!-- run: has TEXT -->      its output has this, which is the application's word or a code page's
#   <!-- run: has no TEXT -->   its output has not
#   <!-- run: ends N -->        it ends with N
#   <!-- run: put WORD -->      WORD stands for something that an earlier output has: `value` finds it
#   <!-- run: reboot -->        it restarts the machine
#   <!-- run: last -->          it is run after both pages, since it takes the cluster away
#   <!-- run: not, REASON -->   it is not run
#
# It also judges T1: what listens at the end and did not before is 443, 80 and 7643 on the machine's
# address, and nothing else that another machine reaches.
#
# Ends ONE-MACHINE PASS or ONE-MACHINE FAIL. After a failure the machine is left as it is:
# `sudo nextgen remove --purge home` takes the cluster off.
set -euo pipefail
export LC_ALL=C
W=$HOME/nextgen-one-machine
fail() { echo "one-machine: $*"; echo "ONE-MACHINE FAIL"; exit 1; }
[ -f "${1:-}" ] && [ "$#" -le 2 ] || { echo "usage: one-machine.sh BUNDLE [reboot|rebooted]" >&2; exit 2; }
MODE=${2:-}
case $MODE in '' | reboot | rebooted) ;; *) echo "one-machine.sh: no such mode: $MODE" >&2; exit 2 ;; esac

listening() { ss -Hltnu | awk '{ print $1, $5 }' | sort -u; }

# Writes each block of a page to blocks/NN.sh and what its comment says to blocks/NN.how. One that is
# `last` goes behind all others.
blocks() {
	awk -v at="$W/blocks/$1" -v page="$2" '
		/^ *<!-- run: .* -->$/ { how = $0; sub(/^ *<!-- run: /, "", how); sub(/ -->$/, "", how); next }
		/^ *```sh$/ { n++; file = sprintf("%s%02d", (how == "last" ? substr(at, 1, length(at) - 1) "9" : at), n); on = 1
			match($0, /^ */); indent = RLENGTH; print page ": " how > (file ".how"); printf "" > (file ".sh"); how = ""; next }
		/^ *```$/ && on { on = 0; close(file ".sh"); next }
		on { print substr($0, indent + 1) > (file ".sh") }' "$W/run/nextgen/docs/$2"
}

# What stands for a word of a page, from what was printed so far.
value() {
	case $1 in
	CODE) sed -n 's/.*<strong id="code">\([A-Z0-9]*\)<.*/\1/p' "$W/said" ;;
	HASH) awk '$2 == "sam" { print $1 }' "$W/said" ;;
	READ) sed -n 's/.*read at index \([0-9.]*\)$/\1/p' "$W/said" ;;
	APPLIED) sed -n 's/^applied at index \([0-9.]*\):.*/\1/p' "$W/said" ;;
	esac | tail -n 1
}

# What another machine reaches of what listens here now and did not before.
reached() {
	local rules at port
	rules=$(sudo nft list ruleset)
	listening | comm -13 "$W/listened" - | while read -r _ at; do
		port=${at##*:} at=${at%:*} at=${at#[} at=${at%]}
		case $at in 127.* | ::1) continue ;; esac
		# The resolver for the programs here: the node's own rule drops what comes from elsewhere.
		grep -qE "ip6 daddr $at .*dport \{ ([0-9]+, )*$port(, [0-9]+)* \} .*drop$" <<<"$rules" && continue
		echo "$port"
	done | sort -n | uniq | paste -sd' '
}

if [ "$MODE" = rebooted ]; then
	[ -f "$W/next" ] || fail "no run waits for a restart here"
	[ "$(cat "$W/boot")" != "$(cat /proc/sys/kernel/random/boot_id)" ] || fail "the machine was not restarted"
	start=$SECONDS
	until sudo nextgen problems >"$W/problems" 2>&1; do
		[ $((SECONDS - start)) -lt 180 ] || fail "three minutes after the restart: $(cat "$W/problems")"
		sleep 2
	done
	echo "no problem is open $(cut -d. -f1 /proc/uptime) s after the restart; the wait was $((SECONDS - start)) s"
else
	[ ! -e "$W" ] || fail "$W is there from an earlier run"
	mkdir -p "$W/run" "$W/blocks"
	listening >"$W/listened"
	: >"$W/said"
	cp "$1" "$W/run/nextgen-$(dpkg --print-architecture).tar.gz"
	tar -xzf "$1" -C "$W/run" nextgen/docs
	blocks 1 getting-started.md
	blocks 2 an-application.md
	echo 0 >"$W/next"
	date +%s >"$W/began"
fi
cd "$W/run"

for file in "$W"/blocks/*.sh; do
	name=$(basename "$file" .sh)
	[ "$name" -ge "$(cat "$W/next")" ] || continue
	echo $((name + 1)) >"$W/next"
	how=$(cat "${file%.sh}.how") page=
	page=${how%%: *} how=${how#*: }
	block=$(cat "$file") code=0 want=0 has=() hasnt=()
	case $how in
	not,*) printf '== %s %s is not run:%s\n%s\n' "$page" "$name" "${how#not,}" "$block"; continue ;;
	last)
		ports=$(reached)
		[ "$ports" = "80 443 7643" ] || fail "T1: another machine reaches the ports $ports"
		echo "T1: another machine reaches the ports $ports and no other new one"
		;;
	reboot)
		if [ -z "$MODE" ]; then
			printf '== %s %s is left out: it restarts the machine\n' "$page" "$name"
			continue
		fi
		cat /proc/sys/kernel/random/boot_id >"$W/boot"
		;;
	esac
	while read -r part; do
		case $part in
		"has no "*) hasnt+=("${part#has no }") ;;
		"has "*) has+=("${part#has }") ;;
		"ends "*) want=${part#ends } ;;
		"put "*)
			word=${part#put }
			found=$(value "$word")
			[ -n "$found" ] || fail "$page $name: nothing that was printed gives $word"
			block=${block//$word/$found}
			;;
		'' | last | reboot) ;;
		*) fail "$page $name: the comment says $part, which means nothing here" ;;
		esac
	done <<<"${how//, /$'\n'}"
	printf '== %s %s\n%s\n--\n' "$page" "$name" "$block"
	began=$SECONDS
	bash -e -o pipefail -c "$block" </dev/null >"$W/out" 2>&1 || code=$?
	cat "$W/out" | tee -a "$W/said"
	echo "-- ended $code after $((SECONDS - began)) s"
	[ "$code" = "$want" ] || fail "$page $name ended with $code, and the page says $want"
	for text in "${has[@]}"; do grep -qF -- "$text" "$W/out" || fail "$page $name: its output has no $text"; done
	for text in "${hasnt[@]}"; do ! grep -qF -- "$text" "$W/out" || fail "$page $name: its output has $text"; done
	# A here-document is part of the command that it is given to.
	awk '/<<.?END/ { print; doc = 1; next } doc { doc = $0 != "END"; next } NF' "$file" | wc -l >>"$W/count.$page"
	if [ "$how" = reboot ]; then
		echo "one-machine: the machine restarts; go on with: one-machine.sh BUNDLE rebooted"
		exit 0
	fi
done

for page in getting-started.md an-application.md; do
	echo "$page: $(awk '{ n += $1 } END { print n }' "$W/count.$page") commands, $(wc -w <"nextgen/docs/$page") words"
done
echo "$(($(date +%s) - $(cat "$W/began"))) s in all"
rm -rf "$W"
echo "ONE-MACHINE PASS"

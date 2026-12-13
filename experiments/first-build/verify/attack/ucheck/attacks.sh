#!/usr/bin/env bash
# attacks.sh NAME, on the test VM as root: one attack on the hand-over, each once. Every one
# samples the kernel (sampler.py) from before its first apply until after its last start, then
# reads the volume's file and the samples (analyze.py) and prints the agent's log.
# The marks (MARK in the environment, m<N> in the file's lines) number the applies in order.
set -u
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
A_=$IMG_A
B_=$(img_b)
quiet() { sleep "${1:-3}"; }
case ${1:-} in
a1) # a plain image change; the old instance exits on TERM
	begin a1
	ap "$B_" 1 term 3
	await '^started ' 120 && quiet 2
	finish
	;;
a2pre) # make the running instance ignore TERM, stop grace 6 s
	begin a2pre
	ap "$A_" 2 ign 6
	await '^started ' 120 && quiet 2
	finish
	;;
a2) # an image change while the old instance ignores TERM for its whole stop grace
	begin a2
	ap "$B_" 3 ign 6
	await '^started ' 120 && quiet 2
	finish
	;;
a3a) # three changes quickly, no pull held: 0.3 s apart
	begin a3a
	ap "$A_" 4 ign 6
	sleep 0.3
	ap "$B_" 5 ign 6
	sleep 0.3
	ap "$A_" 6 ign 6
	await '^started ' 120 && quiet 9
	finish
	;;
a3w) # no pull held: a change, and two more while the next generation waits for the old one
	begin a3w
	ap "$B_" 7 ign 6
	await '^prepared ' 60
	sleep 1
	ap "$A_" 8 ign 6
	sleep 2
	ap "$B_" 9 ign 6
	await '^started ' 120 && quiet 9
	finish
	;;
a3h) # a pull held: N prepares (held), N+1 arrives and takes over, N+2 arrives while N+1 waits
	begin a3h
	printf '%s\n' "$B_" >"$W/hold"
	rm -f "$W/hold.pulled"
	ap "$B_" 10 ign 6
	until [ -e "$W/hold.pulled" ]; do sleep 0.05; done
	say "$(now) m10 pulled and held"
	sleep 1
	ap "$A_" 11 ign 6
	await '^prepared ' 60
	sleep 1
	ap "$A_" 12 ign 6
	sleep 3
	rm -f "$W/hold"
	say "$(now) hold released"
	await '^started ' 120 && quiet 9
	finish
	;;
a3t) # timed: a newer generation applied at the moment the old instance ends, when the waiting
	# one has just read that it was not told to stop and goes on to make its sandbox (by reading
	# exe.go: nothing reads the stop again between that and the supervisor's start)
	begin a3t
	ap "$B_" 12t1 ign 6
	wl "$A_" 12t2 ign 6 >"$W/wl.t.json"
	await '^prepared ' 60
	until since | grep -q '^stopped '; do :; done
	t=$(now)
	o=$(nx apply -f "$W/wl.t.json" --tenant $T --no-wait)
	say "$t saw the old instance's stopped line; $(now) apply m12t2 returned: $(printf '%s' "$o" | tail -1 | cut -c1-100)"
	await '^started ' 120 && quiet 9
	finish
	;;
a4t) # timed: the workload held at the moment the old instance ends
	begin a4t
	ap "$B_" 12t3 ign 6
	wl "$B_" 12t3 ign 6 recovering >"$W/wl.t.json"
	await '^prepared ' 60
	until since | grep -q '^stopped '; do :; done
	t=$(now)
	o=$(nx apply -f "$W/wl.t.json" --tenant $T --no-wait)
	say "$t saw the old instance's stopped line; $(now) the hold's apply returned: $(printf '%s' "$o" | tail -1 | cut -c1-100)"
	quiet 12
	say "while held: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	ap "$B_" 12t3 ign 6 none
	await '^started ' 120 && quiet 2
	finish
	;;
a4hp) # the workload held while the next generation prepares (held after its pull)
	begin a4hp
	printf '%s\n' "$B_" >"$W/hold"
	rm -f "$W/hold.pulled"
	ap "$B_" 13 ign 6
	until [ -e "$W/hold.pulled" ]; do sleep 0.05; done
	say "$(now) m13 pulled and held"
	sleep 1
	ap "$B_" 13 ign 6 recovering
	sleep 2
	rm -f "$W/hold"
	say "$(now) hold file released"
	quiet 12
	say "while held: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	ap "$B_" 13 ign 6 none
	await '^started ' 120 && quiet 2
	finish
	;;
a4hw) # the workload held while the next generation waits for the old one
	begin a4hw
	ap "$A_" 14 ign 6
	await '^prepared ' 60
	sleep 1
	ap "$A_" 14 ign 6 recovering
	quiet 12
	say "while held: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	ap "$A_" 14 ign 6 none
	await '^started ' 120 && quiet 2
	finish
	;;
a4dp) # the workload deleted while the next generation prepares (held after its pull)
	begin a4dp
	printf '%s\n' "$B_" >"$W/hold"
	rm -f "$W/hold.pulled"
	ap "$B_" 15 ign 6
	until [ -e "$W/hold.pulled" ]; do sleep 0.05; done
	say "$(now) m15 pulled and held"
	sleep 1
	del
	sleep 2
	rm -f "$W/hold"
	say "$(now) hold file released"
	quiet 12
	say "while deleted: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	ap "$A_" 16 ign 6
	await '^started ' 120 && quiet 2
	finish
	;;
a4dw) # the workload deleted while the next generation waits for the old one
	begin a4dw
	ap "$B_" 17 ign 6
	await '^prepared ' 60
	sleep 1
	del
	quiet 12
	say "while deleted: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	ap "$A_" 18 ign 6
	await '^started ' 120 && quiet 2
	finish
	;;
a5w) # the agent killed with SIGKILL while a generation waits for the old one, then started
	begin a5w
	ap "$B_" 19 ign 6
	await '^prepared ' 60
	sleep 0.5
	kill -9 "$(cat "$W/agent.pid")"
	say "$(now) the agent got SIGKILL"
	sleep 4
	say "with no agent: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	start_agent
	say "$(now) the agent started again"
	await '^started ' 120 && quiet 3
	finish
	;;
a5p) # the agent killed with SIGKILL while a generation prepares (held after its pull), then started
	begin a5p
	printf '%s\n' "$B_" >"$W/hold"
	rm -f "$W/hold.pulled"
	ap "$B_" 20 ign 6
	until [ -e "$W/hold.pulled" ]; do sleep 0.05; done
	say "$(now) m20 pulled and held"
	sleep 0.5
	kill -9 "$(cat "$W/agent.pid")"
	say "$(now) the agent got SIGKILL"
	rm -f "$W/hold"
	sleep 2
	say "with no agent: runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' '); the file's last line: $(tail -1 "$LOG")"
	start_agent
	say "$(now) the agent started again"
	await '^started ' 120 && quiet 3
	finish
	;;
a6) # the node rebooted, with no sync and no shutdown, during a hand-over
	begin a6
	ap "$A_" 21 ign 6
	await '^prepared ' 60
	sleep 0.5
	say "$(now) reboot -f; the file has $(wc -l <"$LOG") lines; runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' ')"
	touch "$W/s.a6.stop"
	sleep 0.2
	cp "$W/s.a6" "$W/s.a6.before"
	sync "$W/s.a6.before"
	echo "$L0 $AL0" >"$W/a6.marks"
	sync "$W/a6.marks"
	reboot -f
	;;
a6up) # after the reboot: the server and the agent started by hand, as before it
	read -r L0 AL0 <"$W/a6.marks"
	NAME=a6up
	rm -f "$W/s.a6up" "$W/s.a6up.stop"
	say "after the reboot: uptime $(cut -d' ' -f1 /proc/uptime) s; mounts of the group: $(findmnt -rn -o TARGET,SOURCE | grep -c $VG); lvs: $(lvs --noheadings -o lv_name,lv_active $VG | tr -s ' ' | tr '\n' ';')"
	start_server || exit 1
	start_agent
	sleep 1
	until [ -n "$(vlog)" ] && findmnt -rn -S "$(readlink -f "$(vdev)")" >/dev/null; do sleep 0.05; done
	LOG=$(vlog)
	setsid python3 -I "$RD/sampler.py" "$(vdev)" "$W/s.a6up" "$LOG" >/dev/null 2>"$W/s.a6up.err" </dev/null &
	SPID=$!
	since | grep -q -E '^started ' || await '^started ' 180
	quiet 4
	finish
	;;
end) # the workload held, the agent stopped, the volume unmounted and checked
	begin end
	ap "$A_" 21 ign 6 recovering
	quiet 10
	finish
	DEV=$(readlink -f "$(vdev)")
	say "runsc list: $(runsc --root /run/nextgen/runsc list -quiet | tr '\n' ' ')"
	kill -TERM "$(cat "$W/agent.pid")"
	sleep 3
	cp "$LOG" "$RD/log.final"
	for m in $(findmnt -rn -o TARGET -S "$DEV"); do umount "$m" || say "umount $m failed"; done
	say "mounts of the device after the unmount: $(findmnt -rn -S "$DEV" | wc -l); open count: $(dmsetup info -c --noheadings -o open "$DEV")"
	fsck -n -f "$DEV"
	say "fsck -n -f exit: $?"
	;;
*) say "usage: attacks.sh a1|a2pre|a2|a3a|a3w|a3h|a3t|a4t|a4hp|a4hw|a4dp|a4dw|a5w|a5p|a6|a6up|end"; exit 2 ;;
esac

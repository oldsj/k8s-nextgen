"""Break cases (task 3), merged into cases.CASES. Same step language as cases.py."""
P, R, W = 1, 2, 3
DOWN_UP = "drbdadm down rw; drbdadm up rw; echo rc=$?"
SLOW = "drbdadm disk-options --c-plan-ahead=0 --resync-rate=1M rw; echo slow rc=$?"
DMERR = ("T=$(dmsetup table vg0-vw); echo \"$T\" > /var/tmp/vw.table; S=$(echo $T | cut -d' ' -f2); "
         "dmsetup load vg0-vw --table \"0 $S error\" && dmsetup suspend --noflush vg0-vw && dmsetup resume vg0-vw; echo dm-error rc=$?")
DMFIX = ("dmsetup load vg0-vw --table \"$(cat /var/tmp/vw.table)\" && dmsetup suspend --noflush vg0-vw && dmsetup resume vg0-vw; "
         "drbdadm adjust rw; sleep 2; drbdadm status rw")
BREAKS = {
 # witness restarts with no memory while partitioned from the primary: after a replacement (R primary, P outdated),
 # W restarts, then the partition flips to P+W | R. P must stay frozen (it lost quorum; W is diskless).
 "Bw-flip": ("rw", [(0, ("cut", [(P, R), (P, W)])), (6, ("promote", R, 0.5)), (11, ("cmd", W, DOWN_UP)),
                    (14, ("cut", [(R, W)])), (14.5, ("heal2", P, W)), (20, ("snap", "flipped")), (21, ("cmd", P, "drbdadm resume-io rw; echo resume rc=$?")),
                    (24, ("snap", "flipped-2"))], {}),
 # same, but P's DRBD also restarts while with the amnesiac W: can P+W gain quorum and be promoted?
 "Bw-flip-rP": ("rw", [(0, ("cut", [(P, R), (P, W)])), (6, ("promote", R, 0.5)), (11, ("cmd", W, DOWN_UP)),
                    (13, ("killw", P)), (13.5, ("cmd", P, "drbdadm secondary rw; " + DOWN_UP)),
                    (16, ("cut", [(R, W)])), (16.5, ("heal2", P, W)), (21, ("snap", "flipped")), (22, ("cmd", P, "drbdadm primary rw; echo primary rc=$?")),
                    (25, ("snap", "flipped-2"))], {}),
 # partition heals for one second and breaks again during the resync (resync slowed to 1 MiB/s), then flips so the
 # half-synced copy is with the witness and is asked to promote.
 "Bflap-c": ("rw", [(-1, ("cmd", P, SLOW)), (-1, ("cmd", R, SLOW)), (0, ("cut", [(R, P), (R, W)])), (10, ("heal2", R, P)), (10, ("heal2", R, W)),
                    (11, ("cut", [(R, P), (R, W)])), (14, ("snap", "re-cut")), (16, ("cut", [(P, W)])), (16.5, ("heal2", R, W)),
                    (20, ("snap", "flipped")), (21, ("promote", R, 4))], {}),
 "Bflap-a": ("rw", [(-1, ("cmd", P, SLOW)), (-1, ("cmd", R, SLOW)), (0, ("cut", [(P, R), (P, W)])), (6, ("promote", R, 0.5)),
                    (16, ("heal2", P, R)), (16, ("heal2", P, W)), (17, ("cut", [(P, R), (P, W)])), (20, ("snap", "re-cut")),
                    (22, ("cut", [(R, W)])), (22.5, ("heal2", P, W)), (26, ("snap", "flipped")), (27, ("cmd", P, "drbdadm primary rw; echo primary rc=$?"))], {}),
 # replica's backing device returns errors (device-mapper error target under R's DRBD disk); then P is lost.
 "Bioerr-R": ("rw", [(0, ("cmd", R, DMERR)), (6, ("snap", "r-erroring")), (10, ("cut", [(P, R), (P, W)])), (15, ("snap", "p-lost")),
                     (16, ("promote", R, 3))], {"after_heal": [(3, ("cmd", R, DMFIX))]}),
 # clock steps: P +1 h and R -1 h (NTP off) just before and during a case-(a) partition and promotion.
 "Bclock": ("rw", [(-1, ("cmd", P, "timedatectl set-ntp false; date -s '+1 hour'")), (0, ("cut", [(P, R), (P, W)])),
                   (2, ("cmd", R, "timedatectl set-ntp false; date -s '-1 hour'")), (8, ("promote", R, 0.5)), (12, ("cmd", W, "timedatectl set-ntp false; date -s '+30 min'"))],
            {"after_heal": [(1, ("cmd", 1, "timedatectl set-ntp true")), (0, ("cmd", 2, "timedatectl set-ntp true")), (0, ("cmd", 3, "timedatectl set-ntp true"))]}),
 # careless commands
 "Bforce-b": ("rw", [(0, ("cut", [(P, R), (R, W)])), (8, ("promote", R, 1, "--force"))], {}),
 "Bresume-a": ("rw", [(0, ("cut", [(P, R), (P, W)])), (6, ("promote", R, 0.5)), (9, ("cmd", P, "drbdadm resume-io rw; echo resume rc=$?")),
                      (12, ("snap", "after-resume"))], {}),
 "Bdiscard-P": ("rw", [(0, ("cut", [(R, P), (R, W)])), (8, ("killw", P)), (9, ("cmd", P, "drbdadm disconnect rw")), (10, ("heal2", R, P)), (10, ("heal2", R, W)),
                       (11, ("cmd", P, "drbdadm connect --discard-my-data rw; echo rc=$?")), (16, ("snap", "after-discard"))], {}),
 "Bncu-R": ("rw", [(0, ("cut", [(R, P), (R, W)])), (8, ("cmd", R, "drbdadm new-current-uuid rw; echo ncu rc=$?; drbdadm get-gi rw")),
                   (9, ("cmd", R, "drbdadm new-current-uuid --clear-bitmap rw; echo ncu-clear rc=$?; drbdadm get-gi rw")), (12, ("snap", "after-ncu"))], {}),
 "Binval-P": ("rw", [(0, ("cut", [(R, P), (R, W)])), (8, ("heal2", R, P)), (8, ("heal2", R, W)), (8.05, ("cmd", P, "drbdadm invalidate rw; echo inval rc=$?")),
                     (12, ("snap", "after-invalidate"))], {}),
}
# no witness, fence handler faults (controller modes are set through ("ctl", key, value) steps)
BREAKS.update({
 "Bslow-yes": ("rn", [(-2, ("ctl", "delay", 12)), (-2, ("cmd", R, "echo 30 > /etc/v-ask-timeout")), (-2, ("cmd", P, "echo 30 > /etc/v-ask-timeout")),
                      (0, ("cut", [(P, R)], [P])), (5, ("ctl", "pending", 2)), (8, ("promote", R, 20)), (14, ("heal2", P, R)), (14, ("healc", P)),
                      (24, ("snap", "after-slow-answer"))], {"heal_at": 32}),
 "Btimeout": ("rn", [(-2, ("ctl", "delay", 10)), (0, ("cut", [(P, R)], [])), (5, ("ctl", "pending", 2)), (8, ("promote", R, 6)), (16, ("snap", "timed-out"))], {}),
 "Bhang": ("rn", [(-2, ("ctl", "delay", 600)), (-2, ("cmd", P, "echo 900 > /etc/v-ask-timeout")), (0, ("cut", [(P, R)], [])), (8, ("snap", "hung")),
                  (14, ("heal2", P, R)), (20, ("snap", "healed-handler-hung"))], {"heal_at": 26}),
 "Byes-twice": ("rn", [(-2, ("ctl", "mode", "yesall")), (0, ("cut", [(P, R)], [])), (8, ("promote", R, 3)), (14, ("snap", "both"))], {}),
 "Bresume-n": ("rn", [(0, ("cut", [(P, R)], [P])), (5, ("ctl", "pending", 2)), (6, ("promote", R, 0.5)), (9, ("cmd", P, "drbdadm resume-io rn; echo resume rc=$?")),
                      (12, ("snap", "after-resume"))], {}),
})
# all three restart at once, R stale (missed degraded writes), and come back in each order; R tries to promote throughout
for order in ("PRW", "PWR", "RPW", "RWP", "WPR", "WRP"):
    n = {"P": P, "R": R, "W": W}
    st = [(0, ("cut", [(R, P), (R, W)])), (8, ("killw", P)), (8.5, ("cmd", P, "drbdadm secondary rw; drbdadm down rw; echo down rc=$?")),
          (8.5, ("cmd", R, "drbdadm down rw")), (8.5, ("cmd", W, "drbdadm down rw")), (9.5, ("heal2", R, P)), (9.5, ("heal2", R, W))]
    for i, c in enumerate(order):
        st.append((11 + 3 * i, ("cmd", n[c], "drbdadm up rw; echo up rc=$?")))
    st += [(11.2, ("promote", R, 11)), (23, ("snap", "all-up")), (24, ("cmd", P, "drbdadm primary rw; echo C-promotes-P rc=$?")), (27, ("snap", "p-promoted"))]
    BREAKS["Brestart-" + order] = ("rw", st, {"heal_at": 29})

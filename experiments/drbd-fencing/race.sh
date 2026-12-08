#!/usr/bin/env bash
# race.sh N RES : N runs of W-r (RES=rw) or N-r (RES=rn) with random cut timing; one summary line each.
source "$(dirname "$0")/lib.sh"
n=$1; r=$2; s=W-r; [ $r = rn ] && s=N-r; other=rn; [ $r = rn ] && other=rw
for x in 1 2 3; do vm $x "drbdadm down $other 2>/dev/null; true"; done
for x in 1 2 3; do [ $r = rn ] && [ $x = 3 ] && continue; vm $x "drbdadm status $r >/dev/null 2>&1 || drbdadm up $r"; done
for i in $(seq $n); do
  "$D/reset.sh" $r >/dev/null 2>&1
  "$D/scen3.sh" $s > "$STATE/last-$s.out" 2>&1
  d=$(ls -td "$D"/runs/$s-* | head -1)
  python3 - "$d" <<'PY'
import json, sys, re, os
d = sys.argv[1]; v = json.load(open(d + "/verify.json")); env = open(d + "/run.env").read()
rep = open(d + "/replace-2.txt").read() if os.path.exists(d + "/replace-2.txt") else ""
print(os.path.basename(d), re.search(r"STAGGER=(\S+)", env).group(1), "promoted" if "PRIMARY_RC 0" in rep else "refused",
      "acks", v["acks"], "after_cut", v.get("acks_after_cut"), "two_writers", v.get("two_writers"),
      "lost", v["lost_acked_per_copy"], "same", v["copies_identical"], "oos", v["out_of_sync_kib_after_verify"])
PY
done

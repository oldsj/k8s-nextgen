#!/usr/bin/env python3
"""The decision budget's rule, searched for a schedule that breaks its bound.

The rule is the one internal/controllers/hold.go states (budgetEnd), written again here:
with b or more decisions stored, a decision asked for at `now` is held until
min(newest + refill, bth_newest + b * refill). The bound it is built for: any n consecutive
decisions span at least (n - b) refills, so any T holds at most b + T/refill.

An adversary asks for decisions at moments it chooses: at once, exactly when a hold ends,
just before it, a random time later, or after a pause near one refill or near b refills.
Every window of consecutive decisions is then checked.

  exact    times are kept as they are
  stored   the store keeps whole milliseconds: the rule reads floored times, the new
           decision is stamped at or after the check, and the bound is checked on the
           floored times, as a reader of the store would

Prints one line per case: CASE b REFILL schedules decisions worst-excess, where excess is
n - b - floor(T / refill) for the worst window (above 0 breaks the bound).
"""
import math
import random
import sys


def until(times, b, refill):
    if len(times) < b:
        return None
    return min(times[-1] + refill, times[-b] + b * refill)


def worst(times, b, refill):
    w = -10**9
    n = len(times)
    for i in range(n):
        # Only windows that end soon after they start can be worst; check all, n is small.
        for j in range(i, n):
            e = (j - i + 1) - b - math.floor((times[j] - times[i]) / refill + 1e-9)
            if e > w:
                w = e
    return w


def run(rng, b, refill, stored, steps):
    seen = []  # what the rule reads
    now = 0.0
    for _ in range(steps):
        u = until(seen, b, refill)
        move = rng.randrange(8)
        if move == 0:
            now += rng.random() * 0.01 * refill
        elif move == 1 and u is not None:
            now = max(now, u)  # exactly at the hold's end
        elif move == 2 and u is not None:
            now = max(now, u - rng.random() * 0.002 * refill)  # just before it
        elif move == 3:
            now += refill * (1 - rng.random() * 0.01)  # a pause just under one refill
        elif move == 4:
            now += b * refill * (1 - rng.random() * 0.02)  # a pause just under b refills
        elif move == 5 and seen:
            now = max(now, seen[max(0, len(seen) - b)] + b * refill - rng.random() * 0.001 * refill)
        elif move == 6:
            now += rng.random() * refill * 2
        u = until(seen, b, refill)
        if u is not None and now < u:
            continue  # held: nothing is proposed
        stamp = now + rng.random() * 0.004  # the entry is stamped after the check
        seen.append(math.floor(stamp) if stored else stamp)
        now = stamp + rng.random() * 0.01
    return seen


def main():
    rng = random.Random(4)
    bad = 0
    for case, stored in (("exact", False), ("stored", True)):
        for b, refill in ((1, 300.0), (2, 100.0), (5, 100.0), (20, 3000.0), (20, 30000.0 / 7), (3, 1.5)):
            w, total, n = -10**9, 0, 300
            for _ in range(n):
                t = run(rng, b, refill, stored, 400)
                total += len(t)
                w = max(w, worst(t, b, refill))
            print(f"{case} {b} {refill:.3f} {n} {total} {w}")
            if w > 0 and case == "exact":
                bad = 1
    return bad


if __name__ == "__main__":
    sys.exit(main())

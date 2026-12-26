#!/usr/bin/env python3
"""The CPU ngd takes to place 500 instances on one of 5 nodes that are no machines, for one new
command, and for a start until every node is heard: row n1 of PLAN.md, section 5, which scripts/budget.sh judges.

Usage: placing.py BIN      BIN holds ngd and ng-fakenode. It needs no root.
"""

import os
import time

from fakes import Ngd, check, main, soon, workload
from machine import Machine

COUNT = 500


def cpu(ngd):
    """What its threads used, in milliseconds."""
    task = f"/proc/{ngd.process.pid}/task"
    return sum(int(open(f"{task}/{t}/schedstat").read().split()[0]) for t in os.listdir(task)) / 1e6


def quiet(ngd, seconds=1.0):
    """What it had used once it used next to nothing for a while."""
    last, since = cpu(ngd), time.monotonic()
    while time.monotonic() < since + seconds:
        time.sleep(0.05)
        now = cpu(ngd)
        if now > last + 10:
            last, since = now, time.monotonic()
    return cpu(ngd)


def run():
    # No audit within the run: it asks about every object, whatever changed.
    ngd = Ngd("--audit-every", "3600")
    # All work goes to one node, the one with the most room.
    nodes = [Machine(ngd, f"n{n}", 11 if n else 55, every=3600) for n in range(5)]
    page = lambda n, *command: workload(f"w{n}", memory="32Mi", command=list(command))
    runs = lambda: sum(len(n.runs) for n in nodes)
    before, began = quiet(ngd), time.monotonic()
    for n in range(0, COUNT, 100):
        ngd.apply(*[page(n + i) for i in range(100)])
    soon("all are placed", lambda: runs() == COUNT, 120)
    took = time.monotonic() - began
    print(f"row\tn1.place\t{(quiet(ngd) - before) / 1000:.2f}\n{COUNT} placed in {took:.1f} s")
    # Each has an outcome once it was ready for 10 s.
    before = cpu(ngd)
    time.sleep(12)
    print(f"their outcomes: {(quiet(ngd) - before) / 1000:.2f} s of CPU")

    before, generations = cpu(ngd), lambda: sum(r["generation"] for n in nodes for r in list(n.runs.values()))
    for n in range(20):
        ngd.apply(page(n, "/new"))
        soon("it runs", lambda: runs() == COUNT and generations() == COUNT + n + 1)
        time.sleep(0.3)
    print(f"row\tn1.change\t{(quiet(ngd) - before) / 20:.1f}")
    time.sleep(12)

    ngd.kill()
    for n in nodes:
        check("a node is back", n.connected.wait(10))
    print(f"row\tn1.start\t{quiet(ngd) / 1000:.2f}")


main("PLACING", run)

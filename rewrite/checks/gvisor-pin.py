#!/usr/bin/env python3
"""Whether the pinned gVisor is at most 7 days older than the newest release.

The pin is RELEASE of bundle/build.sh; the other places that name it must say the same. A release's tag
is its date, and the tags are read with `git ls-remote`, which needs no token.

Usage: python3 -I checks/gvisor-pin.py      Ends PIN PASS or PIN FAIL, after one line on what to do.
"""

import re
import subprocess
import sys
from datetime import date
from pathlib import Path

DAYS = 7
SOURCE = "https://github.com/gvisor/gvisor"
ROOT = Path(__file__).resolve().parent.parent


def fail(what):
    # The form that GitHub shows on the run's page.
    print(f"::error title=gVisor::{what}\nPIN FAIL")
    sys.exit(1)


def day(release):
    return date(int(release[:4]), int(release[4:6]), int(release[6:8]))


pin = re.search(r"^RELEASE=(\d{8}\.\d+)$", (ROOT / "bundle/build.sh").read_text(), re.M)
if not pin:
    fail("bundle/build.sh names no RELEASE: mend this check or that file")
pin = pin[1]
for path, form in ((ROOT.parent / ".github/workflows/rewrite.yml", r"releases/release/([\d.]+)/"), (ROOT / "PLAN.md", r"\*\*The pins\.\*\* gVisor release-([\d.]+),")):
    named = set(re.findall(form, path.read_text()))
    if named != {pin}:
        fail(f"{path.name} names {sorted(named)} and bundle/build.sh {pin}: make them one")

tags = subprocess.run(["git", "ls-remote", "--tags", "--refs", SOURCE, "release-*"], capture_output=True, text=True, timeout=120)
releases = re.findall(r"refs/tags/release-(\d{8}\.\d+)$", tags.stdout, re.M)
if tags.returncode or not releases:
    fail(f"the releases of {SOURCE} could not be read, so nothing is known: run this again ({tags.stderr.strip()[-200:]})")
newest = max(releases, key=lambda r: tuple(map(int, r.split("."))))
behind = (day(newest) - day(pin)).days
if behind > DAYS:
    fail(f"the pin {pin} is {behind} days behind {newest}: read {SOURCE}/compare/release-{pin}...release-{newest}, and take a newer one as rewrite/PLAN.md says under 'The pins'")
print(f"gVisor {pin}, {behind} days behind {newest}\nPIN PASS")

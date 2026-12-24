#!/usr/bin/env python3
"""Whether the pinned gVisor is at most 7 days older than the newest release, and no advisory reaches it.

The pin is RELEASE of bundle/build.sh; the other places that name it must say the same. A release's tag
is its date, and the tags are read with `git ls-remote`, which needs no token.

gVisor's security advisories are read at GitHub's API. One fails the check when it names an affected
version at or after the pin, or when its versions cannot be judged. GITHUB_TOKEN is used only when the
API refuses this address without one.

Usage: python3 -I checks/gvisor-pin.py      Ends PIN PASS or PIN FAIL, after one line on what to do.
"""

import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import date
from pathlib import Path

DAYS = 7
SOURCE = "https://github.com/gvisor/gvisor"
MOST = 100
ADVISORIES = f"https://api.github.com/repos/gvisor/gvisor/security-advisories?state=published&per_page={MOST}"
ROOT = Path(__file__).resolve().parent.parent


def fail(what):
    # The form that GitHub shows on the run's page.
    print(f"::error title=gVisor::{what}\nPIN FAIL")
    sys.exit(1)


def day(release):
    return date(int(release[:4]), int(release[4:6]), int(release[6:8]))


def number(release):
    return tuple(map(int, release.split(".")))


def ask(token=None):
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "gvisor-pin"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    with urllib.request.urlopen(urllib.request.Request(ADVISORIES, headers=headers), timeout=60) as answer:
        return json.load(answer)


def advisories():
    try:
        try:
            found = ask()
        except urllib.error.HTTPError as e:
            token = os.environ.get("GITHUB_TOKEN")
            if e.code not in (403, 429) or not token:
                raise
            found = ask(token)
    except (OSError, ValueError) as e:
        fail(f"gVisor's advisories could not be read, so nothing is known of them: run this again ({e})")
    if not isinstance(found, list) or not all(isinstance(a, dict) for a in found) or len(found) >= MOST:
        fail(f"gVisor's advisories came in a form or a number that this check does not read, so nothing is known of them: read {SOURCE}/security/advisories, and mend this check")
    return found


def reaches(versions, pin):
    """Whether a range such as ">= 20261101.0, < 20261207.0" has a version at or after the pin. None: it cannot be judged."""
    terms = [re.fullmatch(r"(<=|>=|<|>|=)?\s*(?:release-)?(\d{8}\.\d+)", t.strip()) for t in (versions or "").split(",")]
    if not all(terms):
        return None
    terms = [(t[1] or "=", number(t[2])) for t in terms]
    for (op, version), (after, _) in zip(terms, terms[1:] + [(">", None)]):
        # A range that only begins has every later version in it.
        if op in (">", ">=") and after not in ("<", "<="):
            return True
        if op == "<" and version > number(pin) or op in ("<=", "=") and version >= number(pin):
            return True
    return False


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
newest = max(releases, key=number)
behind = (day(newest) - day(pin)).days
if behind > DAYS:
    fail(f"the pin {pin} is {behind} days behind {newest}: read {SOURCE}/compare/release-{pin}...release-{newest}, and take a newer one as rewrite/PLAN.md says under 'The pins'")

for a in advisories():
    if a.get("withdrawn_at"):
        continue
    judged = [reaches(v.get("vulnerable_version_range"), pin) for v in a.get("vulnerabilities") or []]
    if not judged or any(j is not False for j in judged):
        why = "names a version at or after" if True in judged else "cannot be judged against"
        fail(f"gVisor's advisory {a.get('ghsa_id')} {why} the pin {pin}: read {SOURCE}/security/advisories/{a.get('ghsa_id')}, and take a release that has its fix as rewrite/PLAN.md says under 'The pins'")
print(f"gVisor {pin}, {behind} days behind {newest}, and no advisory reaches it\nPIN PASS")

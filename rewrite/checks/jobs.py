#!/usr/bin/env python3
"""Every script is run by a job, or is listed here as a run by hand.

A script under scripts/ or scripts/node/ must be named by a command of check-all.sh or of
.github/workflows/rewrite.yml, or stand in BY_HAND. A Python file there, or in scripts/node/agent/,
must be started or imported by a script that is. And the parts that the job `check` runs must be
those that check-all.sh has.

Comments, and the names of a workflow's jobs and steps, do not count. It reads names and runs nothing:
a command under a condition that never holds would pass.

Usage: python3 -I checks/jobs.py      Ends JOBS PASS or JOBS FAIL.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
CHECK_ALL = ROOT / "check-all.sh"
WORKFLOW = ROOT.parent / ".github/workflows/rewrite.yml"

BY_HAND = {
    "boundary.sh": "the tenant boundary, for a pass on it",
    "budget.sh": "figures, over an hour on a machine that does nothing else",
    "fair.sh": "three minutes of load on a machine that does nothing else",
    "fault-one.sh": "a store's member under load and faults, for as long as it is told",
    "fault-three.sh": "three members through six faults",
    "measure.sh": "figures, on a machine that does nothing else",
    "node/figures.sh": "figures, on a machine that does nothing else",
    "node/images-run.sh": "fetches gigabytes of public images",
}

wrong = []


def code(path):
    lines = path.read_text().splitlines()
    return "\n".join(line for line in lines if not re.match(r"\s*(#|(- )?name:)", line))


def named(path, ending):
    """The files with this ending that its commands name, from scripts/ on."""
    found = re.findall(r"[\w./-]+\." + ending + r"\b", re.sub(r"\$\{?\w+\}?/", "", code(path)))
    return {name.split("scripts/")[-1].lstrip("/") for name in found}


def uses(path):
    """The Python files of ours that a script starts or imports."""
    names = named(path, "py")
    for modules in re.findall(r"^\s*(?:from (\w+) import|import ([\w, ]+))", code(path), re.M):
        names |= {f"{name.strip()}.py" for part in modules for name in part.split(",") if name.strip()}
    folders = (path.parent, SCRIPTS, SCRIPTS / "node", SCRIPTS / "node/agent")
    return {f for name in names for folder in folders if (f := (folder / name).resolve()).is_file()}


run = named(CHECK_ALL, "sh") | named(CHECK_ALL, "py") | named(WORKFLOW, "sh")
for name in BY_HAND:
    if not (SCRIPTS / name).is_file():
        wrong.append(f"scripts/{name} is listed as a run by hand, and is not there")
    if name in run:
        wrong.append(f"scripts/{name} is listed as a run by hand, and a job runs it")

shell = {str(f.relative_to(SCRIPTS)) for folder in (SCRIPTS, SCRIPTS / "node") for f in folder.glob("*.sh")}
for name in sorted(shell - run - set(BY_HAND)):
    wrong.append(f"no job runs scripts/{name}: name it in check-all.sh or rewrite.yml, or in BY_HAND of checks/jobs.py")

known, left = set(), [SCRIPTS / name for name in run | set(BY_HAND) if (SCRIPTS / name).is_file()]
while left:
    f = left.pop()
    if f not in known:
        known.add(f)
        left += uses(f)
for folder in (SCRIPTS, SCRIPTS / "node", SCRIPTS / "node/agent"):
    for f in sorted(folder.glob("*.py")):
        if f not in known:
            wrong.append(f"no script that is run uses scripts/{f.relative_to(SCRIPTS)}")

has = re.search(r"^PARTS=\(([\w ]+)\)$", CHECK_ALL.read_text(), re.M)
# The first list of the job's parts is that of the run once a day.
runs = re.search(r"^ +part: .*?'\[([\w\", ]+)\]'", WORKFLOW.read_text(), re.M)
has, runs = (sorted(re.findall(r"\w+", m[1])) if m else [] for m in (has, runs))
if not has or has != runs:
    wrong.append(f"check-all.sh has the parts {has}, and the job `check` runs {runs}")

for line in wrong:
    print(f"jobs: {line}")
print("JOBS FAIL" if wrong else f"JOBS PASS {len(shell - set(BY_HAND))} scripts, {len(BY_HAND)} by hand")
sys.exit(1 if wrong else 0)

"""Score a walk (plans/one-application.md, "What is counted"). Run by scripts/oneapp/walk.sh as:

    python3 -I score.py WORK [CONCEPTS]       print the row and the three lists; write WORK/walk.md
    python3 -I score.py --selftest            each rule on a made-up walk, with no machine

It reads the work folder alone: WORK/steps.tsv (as scripts/oneapp/m and b write it: number, began,
ended, where, exit, task, command), WORK/out/N.txt, every page in WORK/pages/ (the public documents
the walker was given), WORK/stuck.txt, and WORK/done.tsv when the harness's check has written it
(task, "done" or "not done", why). CONCEPTS is scripts/oneapp/concepts.txt.

The rules for commands, files, copied values, retries and guesses are scripts/first/score.py's,
imported from it and applied unchanged: its norm, page_commands, pattern, unesc, VALUE and WRITES,
and its loop's tests, run over the commands of every page in WORK/pages/ together. What it adds:

- A command is a line whose where is node, device or local. A browser line (./b) is not a command:
  it stands for a person's eyes and fingers. A task line (./m --task) and a hint line (./m --hint)
  are not commands.
- A look: a command that the first scorer would call a guess and that only reads: its first word
  after sudo is nextgen and its second is get, list, view, explain, logs, status, usage or none, or
  it holds --help, -h or help as a word. It is counted as a look and not as a guess, and a look
  run again is a look, not a retry: the first scorer's walk was one task, this one is nine.
- The sign-in code: a command holding "sign-in admit CODE". It is counted apart as code and its
  value is never a copied value (it is shorter than VALUE's shortest run anyway).
- Hints: hint lines. Each is listed with its task and the command that came next.
- Concepts: each line of CONCEPTS that is not blank or a comment is a term; a term is found in a
  command (any where but hint and task, the browser's text included, since a person types it there)
  as a whole word, any case. Each term is counted once, in the task that first holds it.
- Details, by pattern on a command (DETAILS below): a path under /etc/nextgen or /var/lib/nextgen,
  systemctl, journalctl, an LVM command, restic, a nextgen debug or nextgen agent command, the
  inner install script (lib/install.sh), a logical volume's device path, a backup repository's
  path. Each matching command is listed once, with the patterns it matched.
- Manual: a hosts line (a command that writes /etc/hosts), trusting the root (certutil, or
  update-ca-certificates), typing the code (sign-in admit), and a browser fill or click in any
  task but 3 and 4, which ask for the browser.
- Minutes: the commands' own time (the sum of every line's ended minus began, browser lines
  included); Thinking: the time from a task's first line to its last line's end, less that.

A row is never edited after its run: walk.md is written only when it is not there, and otherwise
printed beside the row computed now with a note that the kept one stands.
"""

import importlib.util
import os
import re
import sys
import tempfile

sys.dont_write_bytecode = True  # importing the first scorer leaves no __pycache__ beside it
HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("first_score", os.path.join(HERE, "..", "first", "score.py"))
first = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(first)
norm, page_commands, pattern, unesc, VALUE, WRITES = first.norm, first.page_commands, first.pattern, first.unesc, first.VALUE, first.WRITES

COMMAND_WHERE = ("node", "device", "local")
READS = ("get", "list", "view", "explain", "logs", "status", "usage")
DETAILS = [
    ("a path under /etc/nextgen", re.compile(r"/etc/nextgen\b")),
    ("a path under /var/lib/nextgen", re.compile(r"/var/lib/nextgen\b")),
    ("systemctl", re.compile(r"\bsystemctl\b")),
    ("journalctl", re.compile(r"\bjournalctl\b")),
    ("an LVM command", re.compile(r"\b(?:pvcreate|vgcreate|lvcreate|pvs|vgs|lvs|pvdisplay|vgdisplay|lvdisplay|lvremove|vgremove|pvremove|lvextend|lvm)\b")),
    ("restic", re.compile(r"\brestic\b")),
    ("a debug command", re.compile(r"\bnextgen\s+debug\b")),
    ("an agent command", re.compile(r"\bnextgen\s+agent\b")),
    ("the inner install script", re.compile(r"\blib/install\.sh\b")),
    ("a logical volume's path", re.compile(r"/dev/mapper/|/dev/[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+")),
    ("a repository's path", re.compile(r"/root(?:\.[a-z0-9-]+)+\.[a-z0-9-]+\b|\bstore\b(?=[^\n]*\brepo)")),
]
CODE = re.compile(r"sign-in\s+admit\s+([A-Za-z0-9-]+)")
HOSTS = re.compile(r"/etc/hosts\b")
TRUST = re.compile(r"\bcertutil\b|\bupdate-ca-certificates\b")
COLS = ["Task", "Done", "Commands", "Files", "Copied", "Retries", "Guesses", "Looks", "Hints", "Concepts",
        "Details", "Manual", "Minutes", "Thinking"]


def is_look(cmd):
    words = cmd.split()
    while words and (words[0] in ("sudo", "env") or "=" in words[0]):
        words = words[1:]
    if not words:
        return False
    if any(w in ("--help", "-h", "help") for w in words):
        return True
    if os.path.basename(words[0]) != "nextgen":
        return False
    return len(words) == 1 or words[1] in READS


def read_steps(work):
    steps = []
    for ln in open(os.path.join(work, "steps.tsv")):
        if ln.startswith("#") or not ln.strip():
            continue
        f = ln.rstrip("\n").split("\t", 6)
        steps.append({"n": f[0], "began": float(f[1]), "ended": float(f[2]), "where": f[3], "rc": int(f[4]),
                      "task": int(f[5]), "cmd": unesc(f[6])})
    return steps


def read_pages(work):
    d = os.path.join(work, "pages")
    text, pats = "", []
    if os.path.isdir(d):
        for name in sorted(os.listdir(d)):
            if name.endswith(".md"):
                t = open(os.path.join(d, name)).read()
                text += t
                cmds, ph = page_commands(t)
                pats += [(c, pattern(c, ph)) for c in cmds]
    return text, pats


def read_concepts(path):
    if not path or not os.path.exists(path):
        return []
    out = []
    for ln in open(path):
        t = ln.split("#", 1)[0].strip()
        if t:
            out.append((t, re.compile(r"(?<![A-Za-z0-9_-])" + re.escape(t) + r"(?![A-Za-z0-9_-])", re.I)))
    return out


def read_done(work):
    done = {}
    p = os.path.join(work, "done.tsv")
    if os.path.exists(p):
        for ln in open(p):
            f = ln.rstrip("\n").split("\t")
            if len(f) >= 2 and f[0].isdigit():
                done[int(f[0])] = f[1]
    return done


def score(work, concepts_path):
    steps = read_steps(work)
    text, pats = read_pages(work)
    concepts = read_concepts(concepts_path)
    done = read_done(work)
    tasks = sorted({s["task"] for s in steps} | set(range(1, 10)))
    row = {t: dict.fromkeys(COLS[2:], 0) for t in tasks}
    first_at, last_at = {}, {}
    seen, outputs = {}, []
    hints, concept_first, details, codes = [], {}, [], 0
    pending_hint = None
    for s in steps:
        t, c, w = s["task"], norm(s["cmd"]), s["where"]
        r = row[t]
        first_at.setdefault(t, s["began"])
        last_at[t] = s["ended"]
        r["Minutes"] += s["ended"] - s["began"]
        out = ""
        try:
            out = open(os.path.join(work, "out", s["n"] + ".txt"), errors="replace").read()
        except OSError:
            pass
        if w == "hint":
            r["Hints"] += 1
            pending_hint = {"hint": c, "task": t, "next": None}
            hints.append(pending_hint)
            outputs.append(out)
            continue
        if w == "task":
            outputs.append(out)
            continue
        if pending_hint is not None and pending_hint["next"] is None:
            pending_hint["next"] = s["cmd"].split("\n")[0][:120]
        for term, rx in concepts:
            if term not in concept_first and rx.search(s["cmd"]):
                concept_first[term] = t
                r["Concepts"] += 1
        m = CODE.search(s["cmd"])
        manual = bool(m) or bool(HOSTS.search(s["cmd"]) and WRITES.search(s["cmd"].split("\n")[0])) or bool(TRUST.search(s["cmd"]))
        if m:
            codes += 1
        if w == "browser":
            if re.match(r"b (fill|click)\b", c) and t not in (3, 4):
                manual = True
            if manual:
                r["Manual"] += 1
            outputs.append(out)
            continue
        if manual:
            r["Manual"] += 1
        # the first scorer's rules, unchanged, over every page's commands
        r["Commands"] += 1
        given = sum(1 for _, p in pats if p.match(c))
        if seen.get(c, 0) >= max(given, 1):
            if is_look(c):
                r["Looks"] += 1  # a read run again, such as a status in each task, is a look, not a retry
            else:
                r["Retries"] += 1
        elif given == 0:
            if is_look(c):
                r["Looks"] += 1
            else:
                r["Guesses"] += 1
        seen[c] = seen.get(c, 0) + 1
        if WRITES.search(s["cmd"].split("\n")[0]):
            r["Files"] += 1
        vals = {v for v in VALUE.findall(s["cmd"]) if v not in text and any(v in o for o in outputs)}
        if m:
            vals.discard(m.group(1))
        r["Copied"] += len(vals)
        hit = [name for name, rx in DETAILS if rx.search(s["cmd"])]
        if hit:
            r["Details"] += 1
            details.append((t, s["n"], ", ".join(hit), s["cmd"].split("\n")[0][:120]))
        outputs.append(out)
    try:
        stuck = open(os.path.join(work, "stuck.txt")).read().strip()
    except OSError:
        stuck = ""
    for t in tasks:
        r = row[t]
        wall = last_at.get(t, 0) - first_at.get(t, 0)
        r["Thinking"] = max(wall - r["Minutes"], 0.0)
    return {"row": row, "tasks": tasks, "done": done, "hints": hints, "concepts": concept_first,
            "details": details, "codes": codes, "stuck": stuck}


def render(res):
    row, tasks, done = res["row"], res["tasks"], res["done"]
    lines = ["| " + " | ".join(COLS) + " |", "|" + "---|" * len(COLS)]
    total = dict.fromkeys(COLS[2:], 0)
    for t in tasks:
        if t == 0 and not any(row[0].values()):
            continue
        r = row[t]
        for k in total:
            total[k] += r[k]
        lines.append("| %s | %s | " % (t if t else "before 1", done.get(t, "?")) + " | ".join(
            ("%.1f" % (r[k] / 60)) if k in ("Minutes", "Thinking") else str(r[k]) for k in COLS[2:]) + " |")
    nd = sum(1 for t in range(1, 10) if done.get(t) == "done")
    lines.append("| total | %d of 9 | " % nd + " | ".join(
        ("%.1f" % (total[k] / 60)) if k in ("Minutes", "Thinking") else str(total[k]) for k in COLS[2:]) + " |")
    lines += ["", "The sign-in code was typed %d times (counted apart, not as copied)." % res["codes"]]
    if res["stuck"]:
        lines.append("stuck.txt: " + res["stuck"].replace("\n", " / ")[:300])
    lines += ["", "Hints taken:"]
    lines += ["- task %d: %s; then: %s" % (h["task"], h["hint"], h["next"] or "(nothing)") for h in res["hints"]] or ["- none"]
    lines += ["", "Concepts, with the task that first needed each:"]
    lines += ["- %s: task %d" % (k, v) for k, v in sorted(res["concepts"].items(), key=lambda kv: (kv[1], kv[0].lower()))] or ["- none"]
    lines += ["", "Implementation details, with their commands:"]
    lines += ["- task %d, step %s (%s): %s" % d for d in res["details"]] or ["- none"]
    return "\n".join(lines) + "\n"


def selftest():
    w = tempfile.mkdtemp(prefix="oneapp-score-self.")
    os.makedirs(w + "/pages")
    os.makedirs(w + "/out")
    open(w + "/pages/page.md", "w").write("```sh\nsudo ./nextgen/install\nnextgen apply -f FILE --tenant root/home --wait\n```\n<!-- end of the path -->\n<!-- placeholders: FILE -->\n")
    open(w + "/concepts.txt", "w").write("# made up\nworkload\nvolume\nbackup target\n")
    rows = [
        # n, where, exit, task, command, output
        ("1", "task", 0, 1, "task 1", "task 1 begins"),
        ("2", "node", 0, 1, "sudo ./nextgen/install", "installed; token AAAAAAAAAAAAAAAAAAAAAAAAAAAA"),
        ("3", "node", 0, 1, "nextgen status", "ok"),
        ("4", "task", 0, 2, "task 2", "task 2 begins"),
        ("5", "hint", 0, 2, "hint 2.1", "## 2.1 a volume needs a volume group"),
        ("6", "node", 0, 2, "sudo vgcreate data /dev/vdb", "made"),
        ("7", "node", 0, 2, "cat > app.ts <<'EOF'\nworkload(\"a\", {}) // volume\nEOF", ""),
        ("8", "node", 1, 2, "nextgen apply -f app.ts --tenant root/home --wait", "refused"),
        ("9", "node", 0, 2, "nextgen apply -f app.ts --tenant root/home --wait", "ok"),
        ("10", "node", 0, 2, "echo AAAAAAAAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAAAAAAAA"),
        ("11", "node", 0, 2, "sudo cat /etc/nextgen/backup.env", "x"),
        ("12", "task", 0, 3, "task 3", ""),
        ("13", "device", 0, 3, "echo '10.0.0.1 tasks.home.internal' | sudo tee -a /etc/hosts", ""),
        ("14", "device", 0, 3, "certutil -d sql:$HOME/.pki/nssdb -A -t C,, -n root -i root.pem", ""),
        ("15", "browser", 0, 3, "b open https://tasks.home.internal/", "code K7Q2M9"),
        ("16", "node", 0, 3, "sudo nextgen sign-in admit K7Q2M9", "admitted"),
        ("17", "browser", 0, 3, "b click Register", ""),
        ("18", "task", 0, 5, "task 5", ""),
        ("19", "browser", 0, 5, "b click Settings", ""),
        ("20", "node", 0, 5, "nextgen frobnicate", "unknown"),
    ]
    with open(w + "/steps.tsv", "w") as f:
        f.write("#n\tbegan\tended\twhere\texit\ttask\tcommand\n")
        t = 1000.0
        for n, where, rc, task, cmd, out in rows:
            f.write("%s\t%.3f\t%.3f\t%s\t%d\t%d\t%s\n" % (n, t, t + 2, where, rc, task, cmd.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n")))
            open(w + "/out/" + n + ".txt", "w").write(out)
            t += 10
    open(w + "/done.tsv", "w").write("1\tdone\n2\tdone\n3\tnot done\tno session\n")
    res = score(w, w + "/concepts.txt")
    row = res["row"]
    ok = True

    def chk(what, got, want):
        nonlocal ok
        if got == want:
            print("PASS selftest %s = %s" % (what, want))
        else:
            print("FAIL selftest %s is %s, want %s" % (what, got, want))
            ok = False
    chk("task 1 commands (task lines not counted)", row[1]["Commands"], 2)
    chk("task 1 looks (nextgen status, not on the page)", row[1]["Looks"], 1)
    chk("task 1 guesses", row[1]["Guesses"], 0)
    chk("task 2 hints", row[2]["Hints"], 1)
    chk("task 2 files (the heredoc)", row[2]["Files"], 1)
    chk("task 2 retries (the apply run again after its failure, given once)", row[2]["Retries"], 1)
    chk("task 2 guesses (vgcreate, the heredoc, echo and a cat: none on the page, none a read by nextgen)", row[2]["Guesses"], 4)
    chk("task 2 copied (the token printed by step 2 typed in step 10)", row[2]["Copied"], 1)
    chk("task 2 details (vgcreate and its device path; /etc/nextgen)", row[2]["Details"], 2)
    chk("task 3 commands (browser lines are not commands)", row[3]["Commands"], 3)
    chk("task 3 manual (the hosts line, certutil, the admit; a click in task 3 is not)", row[3]["Manual"], 3)
    chk("task 5 manual (a click in task 5)", row[5]["Manual"], 1)
    chk("the code typed, counted apart", res["codes"], 1)
    chk("the code is not a copied value", row[3]["Copied"], 0)
    chk("concepts found (workload, volume; not backup target)", sorted(res["concepts"].items()), [("volume", 2), ("workload", 2)])
    chk("the hint's next command", res["hints"][0]["next"], "sudo vgcreate data /dev/vdb")
    chk("task 2 minutes (each line 2 s, 8 lines)", round(row[2]["Minutes"], 1), 16.0)
    chk("task 2 thinking (from 30 s to 102 s, less 16 s)", round(row[2]["Thinking"], 1), 56.0)
    text = render(res)
    chk("the row's header", text.splitlines()[0], "| " + " | ".join(COLS) + " |")
    chk("the total says how many tasks are done", "| total | 2 of 9 |" in text, True)
    for name in os.listdir(w + "/out"):
        os.remove(w + "/out/" + name)
    for name in ("steps.tsv", "done.tsv", "concepts.txt", "pages/page.md"):
        os.remove(w + "/" + name)
    os.rmdir(w + "/out")
    os.rmdir(w + "/pages")
    os.rmdir(w)
    print("selftest %s" % ("ok" if ok else "FAILED"))
    return 0 if ok else 1


def main():
    a = sys.argv[1:]
    if a == ["--selftest"]:
        return selftest()
    if not a:
        print(__doc__)
        return 2
    work = a[0]
    res = score(work, a[1] if len(a) > 1 else os.path.join(HERE, "concepts.txt"))
    text = render(res)
    print(text, end="")
    p = os.path.join(work, "walk.md")
    if os.path.exists(p):
        if open(p).read() != text:
            print("note: %s was written by an earlier score and is kept: a row is never edited after its run" % p)
    else:
        with open(p, "w") as f:
            f.write(text)
        print("wrote %s" % p)
    return 0


if __name__ == "__main__":
    sys.exit(main())

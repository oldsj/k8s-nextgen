"""Score a measurement's steps.tsv against the getting-started page (plans/first-fifteen-minutes.md,
decision 15). Run by scripts/first/measure.sh as: python3 -I score.py PAGE WORK [SECTION]

It reads only the page, WORK/steps.tsv, WORK/out/N.txt and WORK/stuck.txt, and prints one line per
step with what it counted, then "key value" lines measure.sh reads. The rules, each from the log alone:

- A step is one line of steps.tsv: one command typed through ./m.
- The page's commands are the lines of its ```sh blocks above "<!-- end of the path", a heredoc
  joined with its body into one command. With SECTION, the text of a heading "## SECTION", they
  are the lines of the ```sh blocks from that heading to "<!-- end of the section", or to the next
  "## " heading when there is no such marker (plans/second-node.md, decision 7). "<!-- placeholders: A B -->" names the words that stand
  for a value the reader puts in (ADDRESS).
- A command matches the page when, with every run of white space made one space, it equals a
  page command, a placeholder standing for any run of characters with no space, quote or bracket.
- A retry: the command, so normalised, equals an earlier step's, more times than the page gives
  it (step 6's fetch is step 5's, given twice). A command run again after a failure or a wait is
  a retry, whether or not it is on the page.
- A guess: a command that is not a retry and matches no page command, so the reader typed
  something the page did not give. A stuck.txt in WORK counts one more: the reader stopped.
- A file: a step whose first line writes a file: a > or >> to a path other than /dev/null, tee, or
  an editor, cp, mv, touch or sed -i at the start.
- A copied value: a value in a step's command that appears in an earlier step's output and not on
  the page: an IPv6 or IPv4 address, a UUID, or a run of 24 or more letters, digits, - and _.
  Each distinct value counts once in each step that holds it.
- The install: the step that matches the page's "sudo ./nextgen/install". The reboot: from the
  step that matches "sudo reboot" to the end of the first step after it that exits 0 and matches
  a page command holding "curl". The last step reached: the reboot's fetch, when it exits 0.
"""

import re
import sys


def norm(s):
    return " ".join(s.split())


def section(text, name):
    m = re.search(r"^## " + re.escape(name) + r"[ \t]*$", text, re.M)
    if not m:
        sys.exit("score.py: no heading \"## %s\" on the page" % name)
    rest = text[m.end():]
    end = len(rest)
    marker = rest.find("<!-- end of the section")
    heading = re.search(r"^## ", rest, re.M)
    for i in (marker, heading.start() if heading else -1):
        if 0 <= i < end:
            end = i
    return rest[:end]


def page_commands(text, name=None):
    if name:
        path = section(text, name)
    else:
        end = text.find("<!-- end of the path")
        path = text if end < 0 else text[:end]
    m = re.search(r"<!--\s*placeholders:([^>]*)-->", text)
    ph = m.group(1).split() if m else []
    cmds = []
    for block in re.findall(r"```sh\n(.*?)```", path, re.S):
        lines = block.split("\n")
        i = 0
        while i < len(lines):
            ln = lines[i]
            if not ln.strip():
                i += 1
                continue
            hd = re.search(r"<<-?\s*'?\"?(\w+)'?\"?\s*$", ln)
            if hd:
                body = [ln]
                i += 1
                while i < len(lines) and lines[i].strip() != hd.group(1):
                    body.append(lines[i])
                    i += 1
                if i < len(lines):
                    body.append(lines[i])
                cmds.append("\n".join(body))
            else:
                while ln.endswith("\\") and i + 1 < len(lines):
                    i += 1
                    ln = ln[:-1] + " " + lines[i]
                cmds.append(ln)
            i += 1
    return cmds, ph


def pattern(cmd, ph):
    p = re.escape(norm(cmd))
    for w in ph:
        p = p.replace(re.escape(w), r"[^\s\"'\[\]]+")
    return re.compile("^" + p + "$")


def unesc(s):
    out, i = [], 0
    while i < len(s):
        if s[i] == "\\" and i + 1 < len(s):
            out.append({"t": "\t", "n": "\n", "\\": "\\"}.get(s[i + 1], s[i + 1]))
            i += 2
        else:
            out.append(s[i])
            i += 1
    return "".join(out)


VALUE = re.compile(
    r"(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}"
    r"|\b\d{1,3}(?:\.\d{1,3}){3}\b"
    r"|\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"
    r"|[A-Za-z0-9_-]{24,}"
)
WRITES = re.compile(r"(?<![0-9&>])>>?\s*(?!/dev/null|&)[^\s|&;]|\btee\b|^\s*(?:sudo\s+)?(?:nano|vi|vim|emacs|ed|cp|mv|touch|sed\s+-i)\b")


def main():
    page, work = sys.argv[1], sys.argv[2]
    text = open(page).read()
    cmds, ph = page_commands(text, sys.argv[3] if len(sys.argv) > 3 else None)
    pats = [(c, pattern(c, ph)) for c in cmds]
    install = [p for c, p in pats if norm(c) == "sudo ./nextgen/install"]
    reboot = [p for c, p in pats if norm(c) == "sudo reboot"]
    fetch = [p for c, p in pats if "curl" in c]
    steps = []
    for ln in open(work + "/steps.tsv"):
        if ln.startswith("#") or not ln.strip():
            continue
        f = ln.rstrip("\n").split("\t", 5)
        steps.append({"n": f[0], "began": float(f[1]), "ended": float(f[2]), "where": f[3], "rc": int(f[4]), "cmd": unesc(f[5])})
    seen, outputs = {}, []
    total = {"steps": 0, "files": 0, "copied": 0, "retries": 0, "guesses": 0}
    install_s, reboot_at, reboot_s, last = 0.0, None, None, False
    for s in steps:
        c = norm(s["cmd"])
        tags = []
        total["steps"] += 1
        given = sum(1 for _, p in pats if p.match(c))
        onpage = given > 0
        if seen.get(c, 0) >= max(given, 1):
            total["retries"] += 1
            tags.append("retry")
        elif not onpage:
            total["guesses"] += 1
            tags.append("guess")
        else:
            tags.append("page")
        seen[c] = seen.get(c, 0) + 1
        if WRITES.search(s["cmd"].split("\n")[0]):
            total["files"] += 1
            tags.append("file")
        vals = {v for v in VALUE.findall(s["cmd"]) if v not in text and any(v in o for o in outputs)}
        if vals:
            total["copied"] += len(vals)
            tags.append("copied %d" % len(vals))
        if any(p.match(c) for p in install):
            install_s += s["ended"] - s["began"]
        if any(p.match(c) for p in reboot):
            reboot_at = s["began"]
        elif reboot_at is not None and reboot_s is None and s["rc"] == 0 and any(p.match(c) for p in fetch):
            reboot_s = s["ended"] - reboot_at
            last = True
        try:
            outputs.append(open("%s/out/%s.txt" % (work, s["n"]), errors="replace").read())
        except OSError:
            outputs.append("")
        print("step %s\t%s\texit %d\t%.1f s\t%s" % (s["n"], s["where"], s["rc"], s["ended"] - s["began"], " ".join(tags)))
    try:
        stuck = open(work + "/stuck.txt").read().strip()
    except OSError:
        stuck = ""
    if stuck:
        total["guesses"] += 1
        print("stuck.txt: " + stuck.replace("\n", " / ")[:300])
    busy = sum(s["ended"] - s["began"] for s in steps)
    wall = (steps[-1]["ended"] - steps[0]["began"]) if steps else 0.0
    for k, v in total.items():
        print("%s %d" % (k, v))
    print("busy_s %.1f" % busy)
    print("thinking_s %.1f" % (wall - busy))
    print("install_s %.1f" % install_s)
    print("reboot_s %s" % ("%.1f" % reboot_s if reboot_s is not None else "none"))
    print("last %s" % ("yes" if last else "no"))
    print("stuck %s" % ("yes" if stuck else "no"))
    print("page_commands %d" % len(cmds))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Every command of `nextgen`, against a running ngd on a disk store with one node that is no machine.
Started by scripts/cli.sh, which has the refusals of source files and the token.

Usage: commands.py BIN      BIN holds ngd, ng-fakenode and nextgen. It needs no root.

   1. each command that `nextgen help` lists is run, but for install, join and remove, which would
      change the machine: of those the help alone;
   2. each next command that any of them prints is run too, and is one that there is;
   3. each command that reads is asked by a token of another tenant, by name and by identity: it is
      refused, says what was asked, and nothing of the tenant is in its output;
   4. a secret's value comes from a file, the input or a terminal that does not show it, and is in no
      output, no argument and no file of the command's; a token is in no output but that of the
      command that makes it;
   5. a command that changes one field of an object leaves the others as they were.

Ends COMMANDS PASS or COMMANDS FAIL. The one break: the test of the token's tenant out of `explain`.
"""

import json
import os
import pty
import re
import shlex
import subprocess
import time

from fakes import BIN, SERVER, Ngd, check, main, path, soon
from machine import DOES, PRINTS, Machine

HOME, OTHER = "root/amber", "root/birch"
VALUES = ["peridot-from-a-file", "peridot-from-the-input", "peridot-from-the-keys", "peridot-from-an-env"]
# In what this release does not have yet.
NOT_BUILT = "P0525"
# The words of every command that ran, all that was printed, and the next commands in it.
RAN, SAID, NEXT = set(), [], {}


def credential(ngd, who, token):
    file = path(f"credential-{who}")
    with open(os.open(file, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600), "w") as f:
        json.dump({"server": SERVER, "authority": [ngd.pin], "token": token}, f)
    return {**os.environ, "NEXTGEN_CREDENTIAL": file}


def kept(words, text):
    """Remembers what a command printed, and what it says to do next."""
    SAID.append(text)
    for line in text.splitlines():
        if found := re.search(r"(?:next|to end it|help): .*?(nextgen [a-z].*)$", line):
            command = re.split(r"[;,]|\. | prints | and there| which ", found[1])[0].strip().rstrip(".")
            NEXT.setdefault(command, " ".join(words))


class Person:
    def __init__(self, ngd, name, token):
        self.env = credential(ngd, name, token)

    def ask(self, *words, input=None):
        done = subprocess.run([f"{BIN}/nextgen", *words], input=input, capture_output=True, text=True, env=self.env, cwd=path("."), timeout=60)
        RAN.add(tuple(words))
        text = done.stdout + done.stderr
        if words[:2] == ("token", "add"):
            text = "\n".join(text.splitlines()[:-1])
        kept(words, text)
        return done.returncode, done.stdout, done.stderr

    def run(self, line, *more, want=0, input=None):
        code, out, err = self.ask(*shlex.split(line), *more, input=input)
        check(f"nextgen {line} exits {want}", code == want, (code, out[-1500:], err[-1500:]))
        return out + err

    def json(self, line, want=0):
        code, out, err = self.ask(*shlex.split(line), "--json")
        check(f"nextgen {line} --json is one document", code == want and not err, (code, out, err))
        return json.loads(out)


def write(name, text):
    with open(path(name), "w") as f:
        f.write(text)


def typed(who, keys, *words):
    """Runs a command at a terminal of its own, and gives what that shows."""
    pid, terminal = pty.fork()
    if pid == 0:
        os.execve(f"{BIN}/nextgen", ["nextgen", *words], who.env)
    shown, sent = b"", False
    while True:
        try:
            shown += os.read(terminal, 4096)
        except OSError:
            break
        if not sent and b"not shown: " in shown:
            sent = os.write(terminal, keys.encode() + b"\r")
    os.close(terminal)
    code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
    RAN.add(words)
    text = shown.decode()
    kept(words, text)
    return code, text


def declares(ann):
    """What a person writes, reads and takes back."""
    write("amber.ts", 'tenant("amber", {}); tenant("birch", {});')
    ann.run("apply -f amber.ts --tenant root")
    write("vault.ts", """
const disk = volume("disk", { class: "pinned", size: "64Mi" });
workload("garnet", { image: "example.test/page:1", command: ["garnet"], memory: "80Mi", env: { STONE: "onyx" }, ports: [{ port: 80 }],
  files: [{ path: "/etc/garnet", text: "onyx\\n" }, { path: "/etc/empty", text: "" }, { path: "/etc/bytes", base64: "AP8=" }],
  mounts: [{ volume: disk, path: "/data" }],
  secrets: [{ secret: ref("secret", "gem"), field: "password", path: "/run/secrets/gem" }] });
""")
    said = ann.run(f"plan -f vault.ts --tenant {HOME}", want=2)
    check("a secret that is not there is refused with its line", "vault.ts:" in said, said)


def secrets(ann):
    write("value", VALUES[0] + "\n")
    write("env", f"# of the application\nexport TOKEN='{VALUES[3]}'\nMODE=on\n")
    said = ann.run(f"secret set gem password={VALUES[0]} --tenant {HOME}", want=1)
    check("a value in an argument is refused and not repeated", VALUES[0] not in said and "@FILE" in said, said)
    RAN.discard(("secret", "set", "gem", f"password={VALUES[0]}", "--tenant", HOME))
    ann.run(f"secret set gem password=@value --tenant {HOME}")
    write("no-tty", "")
    code, said = typed(ann, VALUES[2], "secret", "set", "gem", "typed", "--tenant", HOME)
    check("a value is typed", code == 0 and "typed: given, 21 bytes" in said, said)
    check("  and not shown", VALUES[2] not in said, said)
    code, said = typed(ann, "peridot\x03", "secret", "set", "gem", "typed", "--tenant", HOME)
    check("Ctrl-C sends nothing", code == 1 and "nothing was sent" in said, said)
    ann.run(f"secret import gem --env-file env --tenant {HOME}")
    ann.run(f"secret generate gem key --tenant {HOME}")
    ann.run(f"secret unset gem MODE --tenant {HOME}")
    check("--plan writes nothing", "nothing was written" in ann.run(f"secret set gem more=- --tenant {HOME} --plan", input="x"))
    said = ann.run(f"secret show gem --tenant {HOME}")
    check("its versions", "version 5" in said and "TOKEN, key, password, typed" in said, said)
    check("the list", "gem  version 5" in ann.run(f"secret list --tenant {HOME}"))


def runs(ann, node):
    said = ann.run(f"apply -f vault.ts --tenant {HOME}")
    check("apply waits until it runs", "converged: 5 outcomes" in said, said)
    changeset = ann.json(f"changesets --tenant {HOME}")[-1]["id"]
    ann.run(f"changesets --tenant {HOME}")
    ann.run(f"outcomes {changeset}")
    ann.run(f"outcomes {changeset} --wait --timeout 5s")
    ann.run(f"get workload garnet --tenant {HOME}")
    ann.run(f"list workload --tenant {HOME}")
    ann.run(f"history workload garnet --tenant {HOME}")
    ann.run(f"diff --from {ann.json(f'changesets --tenant {HOME}')[0]['index']} --tenant {HOME}")
    ann.run(f"view workload garnet --tenant {HOME}")
    check("explain names its volume", "disk" in ann.run(f"explain workload garnet --tenant {HOME}"))
    check("no problem is open", "no problems" in ann.run(f"problems --tenant {HOME}"))
    ann.run(f"kinds --tenant {HOME}")
    ann.run(f"kinds --tenant {HOME} --types types")
    check("the declarations are written", "declare function workload(" in open(path("types/kinds.d.ts")).read())
    said = ann.run("what-if node jade --form silent")
    check("what a node's loss does", "garnet" in said, said)

    # An approval is applied as it was planned.
    write("scale.ts", open(path("vault.ts")).read().replace('"80Mi"', '"96Mi"'))
    approval = ann.json(f"approve -f scale.ts --tenant {HOME}")["approved"]["approval"]
    ann.run(f"approve -f scale.ts --tenant {HOME}")
    ann.run(f"apply --approval {approval} --tenant {HOME}")
    check("what was approved is written", ann.json(f"get workload garnet --tenant {HOME}")["fields"][6]["value"] == 96 << 20)

    said = ann.run(f"plan -f broken.ts --tenant {HOME}", want=2)
    check("no such file", "broken.ts" in said, said)
    return changeset


def fields(ann, kind, name):
    return {f["name"]: f["value"] for f in ann.json(f"get {kind} {name} --tenant {HOME}")["fields"]}


def one_field(ann, node):
    """Commands that change one thing of an object."""
    before = fields(ann, "workload", "garnet")
    ann.run(f"secret stage gem password=- --tenant {HOME}", input=VALUES[1])
    check("a staged version moves nobody", fields(ann, "workload", "garnet") == before)
    said = ann.run(f"secret roll gem --tenant {HOME}")
    check("roll moves who reads it", "garnet" in said, said)
    ann.run(f"secret hold gem --workload garnet --version 5 --tenant {HOME}")
    after = fields(ann, "workload", "garnet")
    changed = {k for k in before if before[k] != after[k]}
    check("hold changes the version alone", changed == {"secrets"} and after["secrets"][0]["version"] == 5 and after["secret_versions"] == {"gem": 5}, (changed, after))
    ann.run(f"secret hold gem --workload disk --version 5 --tenant {HOME}", want=1)
    said = ann.run(f"secret destroy gem --version 5 --tenant {HOME}", want=2)
    ann.run(f"secret destroy gem --version 1 --tenant {HOME}")
    check("a destroyed version says so", "destroyed at" in ann.run(f"secret show gem --tenant {HOME}"))

    check("no backup is said", "no backup target" in ann.run(f"volume list --tenant {HOME}"))
    ann.run(f"backup list --volume disk --tenant {HOME}")
    check("nor is one made", "P0526" in ann.run(f"backup now disk --tenant {HOME}", want=2))
    check("nor restored", "R0904" in ann.run(f"volume restore disk --yes --tenant {HOME}", want=2))
    ann.run(f"volume show disk --tenant {HOME}")
    ann.run(f"volume replace disk --tenant {HOME}", want=1)
    ann.run(f"volume replace disk --empty --tenant {HOME}", want=2)
    with node.lock:
        (instance,) = node.runs
        (disk,) = node.disk
        node.end(instance, {"signal": 9})
        del node.disk[disk]
    lost = lambda: (a := ann.ask("problems", "--tenant", HOME))[0] == 5 and "volume replace disk" in a[1]
    soon("a lost volume is a problem, with the command that ends it", lost, 40)
    ann.run(f"explain workload garnet --tenant {HOME}")
    before = fields(ann, "volume", "disk")
    ann.run(f"volume replace disk --empty --tenant {HOME}")
    after = fields(ann, "volume", "disk")
    check("replace changes one field", {k for k in before if before[k] != after[k]} == {"replacements"}, after)
    soon("it runs again", lambda: ann.ask("problems", "--tenant", HOME)[0] == 0, 40)


def logs(ann, node):
    PRINTS["speaks"] = "".join(f"line {n} of onyx\n" for n in range(4)) + "\x1b[2J\n"
    write("speaks.ts", 'workload("speaks", { image: "example.test/page:1", command: ["speaks"], memory: "64Mi" });')
    ann.run(f"apply -f speaks.ts --tenant {HOME}")
    ask = f"logs workload speaks --tenant {HOME}"
    said = soon("it has output", lambda: (a := ann.ask(*shlex.split(ask)))[0] == 0 and a[1])
    check("its output as it is", said == PRINTS["speaks"], said)
    head = ann.json(ask)["head"]
    check("a page of it", ann.run(f"{ask} --from {len(said) - 5}") == said[-5:], head)
    code, shown = typed(ann, "", *shlex.split(ask))
    check("a terminal gets no control character", code == 0 and "\x1b" not in shown and "\\u{1b}[2J" in shown, shown)
    ann.run(f"{ask} --previous", want=1)
    follows = subprocess.Popen([f"{BIN}/nextgen", *shlex.split(ask), "--follow"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ann.env)
    time.sleep(1)
    PRINTS["speaks"] += "and then this\n"
    time.sleep(1)
    PRINTS["again"] = "a second\n"
    write("again.ts", open(path("speaks.ts")).read().replace('["speaks"]', '["again"]'))
    ann.run(f"apply -f again.ts --tenant {HOME}")
    out, err = follows.communicate(timeout=40)
    check("follow prints what comes, and ends with it", out == PRINTS["speaks"] and "has ended" in err, (out, err))
    soon("the one before", lambda: ann.ask(*shlex.split(ask), "--previous")[1] == PRINTS["speaks"])
    ann.run(f"{ask} --follow --json", want=1)


def the_cluster(ann, node):
    ann.run("node list")
    said = ann.run("node add opal")
    with open(path("opal.join")) as f:
        join = f.read()
    check("the join file is its owner's, and not printed", os.stat(path("opal.join")).st_mode & 0o777 == 0o600 and not any(w in said for w in re.findall(r"[\w+/=-]{24,}", join)), said)
    ann.run("node add beryl --out opal.join", want=1)
    check("  and one that is there stays", open(path("opal.join")).read() == join)
    said = ann.json("node add topaz")
    check("  nor in JSON", "join" not in said and said["file"] == "topaz.join", said)
    ann.run("node remove opal --plan")
    check("a plan removes nothing", "opal" in ann.run("node list"))
    ann.run("node remove opal")
    check("a removed node is in no list", "opal" not in ann.run("node list"))
    let_in = ann.json("sign-in admit ABCD-EFGH --yes")["id"]
    check("who is signed in is listed", [s["id"] for s in ann.json("sign-in list")["sign_ins"]] == [let_in])
    ann.run("sign-in list")
    ann.run(f"sign-in end {let_in}")
    check("  until it is ended", not ann.json("sign-in list")["sign_ins"])
    for line in ("authority", "authority root"):
        code, out, err = ann.ask(*shlex.split(line))
        check(f"nextgen {line} is answered, or said not to be built", code in (0, 1, 2, 5) and (code != 1 or NOT_BUILT in err or "H01" in err or "no domain" in err), (code, out, err))
    for line in ("install", "join", "raise", "remove"):
        ann.run(f"{line} --help")


def tokens(ngd, ann):
    file = path("tokens")
    said = ann.run(f"token add --person wren --role reader --tenant {OTHER} --file {file}")
    token = said.splitlines()[-1]
    check("it ends in 90 days unless said", "90d" in said, said)
    wren = Person(ngd, "wren", token)
    soon("the token is known", lambda: wren.ask("list", "workload", "--tenant", OTHER)[0] == 0)
    ann.run(f"token add --person sage --role admin --tenant {OTHER} --expires 1h --file {file} --out sage.credential")
    sage = json.load(open(path("sage.credential")))
    check("a credential file", sage["tenant"] == OTHER and sage["server"] == SERVER and os.stat(path("sage.credential")).st_mode & 0o777 == 0o600)
    said = ann.run(f"token list --file {file}")
    check("a list has no token", token not in said and sage["token"] not in said and "wren  reader in root/birch  ends 20" in said, said)
    of = next(line.split()[0] for line in said.splitlines() if "sage" in line)
    env = {**os.environ, "NEXTGEN_CREDENTIAL": path("sage.credential")}
    works = lambda: subprocess.run([f"{BIN}/nextgen", "list", "workload"], capture_output=True, env=env).returncode == 0
    soon("it is one", works)
    ann.run(f"token remove --hash {of} --file {file}")
    soon("a removed one is refused", lambda: not works())
    ann.run(f"token remove --hash {of} --file {file}", want=1)
    return wren, [token, sage["token"]]


def another(ann, wren, changeset):
    """Each command that reads, asked about amber by birch's token."""
    ids = {name: ann.json(f"get {kind} {name} --tenant {HOME}")["id"] for kind, name in (("workload", "garnet"), ("volume", "disk"), ("secret", "gem"))}
    lines = [f"{c} workload garnet --tenant {HOME}" for c in ("get", "history", "explain", "view", "logs")]
    lines += [f"{c} --id {i}" for c in ("get", "history", "explain") for i in ids.values()] + [f"view --id {ids['garnet']}"]
    lines += [f"{c} --tenant {HOME}" for c in ("list workload", "list volume", "problems", "changesets", "kinds", "secret list", "volume list", "diff --from 1.1", "kinds --types stolen")]
    lines += [f"logs workload speaks --tenant {HOME} {how}" for how in ("--previous", "--from 0", "--follow")]
    lines += [f"secret show gem --tenant {HOME}", f"volume show disk --tenant {HOME}", f"outcomes {changeset}", f"outcomes {changeset} --wait --timeout 1s"]
    lines += ["node list", "what-if node jade --form silent", "sign-in list", "authority root"]
    # What a plan says is read too, and these read before they write.
    lines += [f"plan -f scale.ts --tenant {HOME}", f"apply -f scale.ts --tenant {HOME} --plan", f"approve -f scale.ts --tenant {HOME}", f"delete workload garnet --tenant {HOME} --plan"]
    lines += [f"secret hold gem --workload garnet --version 5 --tenant {HOME}", f"volume replace disk --empty --tenant {HOME}", f"secret roll gem --tenant {HOME} --plan"]
    marks = ["example.test", "onyx", "STONE", "pinned", "TOKEN", "jade", "ann", *ids.values()]
    for line in lines:
        code, out, err = wren.ask(*shlex.split(line))
        text = out + err
        for word in shlex.split(line):
            text = text.replace(word, "")
        check(f"birch's token: {line} is refused", code in (1, 2), (code, out, err))
        check(f"birch's token: {line} says nothing of amber", not (m := [m for m in marks if re.search(rf"\b{re.escape(m)}\b", text)]), (m, out, err))
    check("no file was written for it", not os.path.exists(path("stolen")))
    said = wren.run(f"list workload --tenant {HOME}", want=1)
    said += wren.run(f"apply -f speaks.ts --tenant {OTHER}", want=2)
    check("what was asked is said with the general sentence", "asked for: nextgen apply, in root/birch" in said, said)
    return len(lines)


def ends(ann):
    ann.run(f"delete workload speaks --tenant {HOME}")
    ann.run(f"delete workload garnet --tenant {HOME} --no-wait")


def what_is_next(ann):
    """Runs what was printed as the next step. What it is about may be gone by now."""
    done = 0
    for command, by in list(NEXT.items()):
        words = shlex.split(command)[1:]
        if any(w.isupper() or "..." in w for w in words) or words[0] in ("install", "join", "raise", "remove"):
            continue
        words += ["--no-wait"] if words[0] in ("apply", "delete") and "--no-wait" not in words else []
        code, out, err = ann.ask(*words)
        if "needs --tenant" in err:
            # A code's help names no tenant, which the line above it does.
            code, out, err = ann.ask(*words, "--tenant", HOME)
        check(f"{by} says: {command}", not re.search("there is no such command|has no |needs --|takes ", err), err)
        check(f"{by} says: {command}", code in (0, 5, 6) or re.search(rf"{NOT_BUILT}|\[[A-Z]\d+\]", err), (code, out, err))
        done += 1
    check("some were printed", done > 7, NEXT)
    return done


def run():
    ngd = Ngd()
    ann = Person(ngd, "ann", ngd.token)
    declares(ann)
    node = Machine(ngd, "jade", 4, "delivers", "Calls,Volumes,Secrets,Files,Outside", "group", "10")
    secrets(ann)
    changeset = runs(ann, node)
    one_field(ann, node)
    logs(ann, node)
    the_cluster(ann, node)
    wren, made = tokens(ngd, ann)
    refused = another(ann, wren, changeset)
    done = what_is_next(ann)
    ends(ann)
    listed = re.findall(r"^  nextgen (.*?)  ", ann.run("help"), re.M)
    ran = {" ".join(words) for words in RAN}
    of = lambda line: re.match(r"[a-z-]+( [a-z-]+)*", re.sub(r" [A-Z].*", "", line))[0]
    never = [line for line in listed if not any(r == of(line) or r.startswith(of(line) + " ") for r in ran)]
    check("each command ran", len(listed) > 40 and not never, never)
    everything = "\n".join([*SAID, open(path("ngd.log")).read(), *(" ".join(w) for w in RAN)])
    found = [v for v in [*VALUES, *made, ngd.token] if v in everything]
    check("no value and no token is in any output", not found, f"{len(found)} are")
    print(f"commands: {len(listed)} listed and run, {done} next commands run, {refused} questions of another tenant's token refused")


main("COMMANDS", run)

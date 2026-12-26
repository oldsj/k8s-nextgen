"""See ../restore.sh."""
import atexit, base64, hashlib, json, os, re, shutil, stat, sys, time, uuid

if len(sys.argv) != 2:
    sys.exit("usage: restore.sh BIN")
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from backups import PASSWORD, USER, Target  # noqa: E402
from backups_run import AWAY, GROUP, HOME, Home, database, names, on, volume  # noqa: E402
from fakes import BIN, Ngd, changeset, check, soon  # noqa: E402
from joined import Joined  # noqa: E402
from node import RUN, W, machine, read, run  # noqa: E402
from volumes import F, GB, MB, RUNSC, Disks, own  # noqa: E402

RESTORE = ("volume", "restore", "files")
UNDO = (*RESTORE, "--undo")
ASIDE = "ngv-aside-"
# Longer than the agent's own minute, in which it looks at every volume whether it was told anything or not.
MINUTE = 65

# As the writer of backups.py. First it says how many numbers the file has and which is its last, and the same
# of the database.
WRITER = r"""
use strict; use IPC::Open2; use IO::Handle; use Time::HiRes qw(time sleep);
my ($n, $lines) = (0, 0);
if (open(my $f, "<", "/data/numbers")) { while (<$f>) { if (/^(\d+) \d+$/) { $n = $1; $lines++ } } }
open(my $f, ">>", "/data/numbers") or die "open: $!";
my ($out, $in);
for (1 .. 300) {
  open2($out, $in, "psql -h db -U postgres -qAt -v ON_ERROR_STOP=1 2>&1");
  print $in "set client_min_messages = error; create table if not exists kept (n int primary key, x text); select 'ready';\n"; $in->flush;
  my $said = <$out> // ""; last if $said =~ /ready/; close $in; close $out; sleep 0.2;
}
print $in "select count(*) || ' ' || coalesce(max(n), 0) from kept;\n"; $in->flush;
my $has = <$out> // "nothing"; chomp $has;
print "found $lines $n $has\n"; STDOUT->flush;
while (1) {
  $n++;
  print $in "insert into kept values ($n, repeat('x', 200)) on conflict do nothing; select $n;\n"; $in->flush;
  my $got = <$out> // "nothing"; chomp $got; $got eq $n or die "the database says $got and not $n";
  printf $f "%d %d\n", $n, time() * 1000; $f->flush or die "write: $!"; $f->sync or die "fsync: $!";
  sleep 0.005;
}
"""

VOLUMES = {"pg": volume("pg", "1Gi", backup_every="1h"), "files": volume("files", "256Mi", backup_every="1h"), "extra": volume("extra", "128Mi", backup_every="1h")}
SLEEPS = ["sleep", "1000000"]


def app(**more):
    return on("app", "files", "/data", command=["perl", "-e", WRITER], memory="192Mi", calls=["db"], **more)


def db(**more):
    return database("db", "pg", **more)


def spare(**more):
    """Its second volume is of the application too, and asks for no backup."""
    it = on("spare", "extra", "/data", command=SLEEPS, memory="64Mi", calls=["db"], **more)
    it["fields"]["mounts"].append({"volume": "cache", "path": "/cache"})
    return it


WORKLOADS = {"db": db, "app": app, "spare": spare}


def gone(kind, name):
    return {"op": "delete", "kind": kind, "name": name}


def beside(name, *of):
    """A workload that is no part of the application, with volumes that go."""
    it = on(name, of[0], f"/{of[0]}", command=SLEEPS, memory="64Mi")
    it["fields"]["mounts"] = [{"volume": v, "path": f"/{v}"} for v in of]
    return it


def furnish(data):
    """Puts one of everything that a file can be into a folder."""
    at = data + "/kept"
    os.makedirs(at + "/shared/empty")
    os.mkdir(at + "/shut")
    for name, owner, mode, size in (("shared/plain", (70, 71), 0o640, 5000), ("shared/runs", (0, 72), 0o6755, 10), ("shut/only", (1000000999, 1000000070), 0o400, 0), ("large", (70, 70), 0o604, 20 * MB)):
        with open(f"{at}/{name}", "wb") as f:
            f.write(hashlib.sha256(name.encode()).digest() * (size // 32) + b"." * (size % 32))
        os.chown(f"{at}/{name}", *owner)
        os.chmod(f"{at}/{name}", mode)
    os.link(at + "/large", at + "/shared/same")
    os.symlink("shared/plain", at + "/link")
    os.lchown(at + "/link", 73, 74)
    os.setxattr(at + "/shared/plain", "user.note", b"a word \x00\xff")
    os.setxattr(at + "/shared", "user.of", b"a folder")
    os.chown(at + "/shared", 70, 71)
    os.chmod(at + "/shared", 0o3770)
    os.chmod(at + "/shut", 0o500)
    for n, path in enumerate(("shared/plain", "large", "shared/empty", "shared", "shut")):
        os.utime(f"{at}/{path}", ns=(1_600_000_000_123_456_789 + n, 1_500_000_000_987_654_321 + n))


def described(data):
    """All that is said of each file of a folder but the numbers: what a restore gives back."""
    out, links = {}, {}
    for at, folders, files in os.walk(data):
        for path in [at, *(f"{at}/{f}" for f in files), *(p for f in folders if os.path.islink(p := f"{at}/{f}"))]:
            s, name = os.lstat(path), os.path.relpath(path, data)
            if name == "numbers":
                continue
            attributes = {a: os.getxattr(path, a, follow_symlinks=False) for a in os.listxattr(path, follow_symlinks=False)}
            content = None
            if stat.S_ISLNK(s.st_mode):
                content = os.readlink(path)
            elif stat.S_ISREG(s.st_mode):
                with open(path, "rb") as f:
                    content = hashlib.sha256(f.read()).hexdigest()
                links.setdefault(s.st_ino, []).append(name)
            out[name] = (oct(s.st_mode), s.st_uid, s.st_gid, s.st_mtime_ns, attributes, content)
    return out, sorted(sorted(l) for l in links.values())


class Tools:
    """What stands before three tools of LVM: a call that has a word is held, and does nothing once it is let go."""

    def __init__(self):
        self.folder = F + "/tools"
        os.mkdir(self.folder)
        for tool in ("lvchange", "lvremove", "lvrename"):
            with open(f"{self.folder}/{tool}", "w") as f:
                f.write(f'#!/bin/sh\nword=$(cat {F}/hold-{tool} 2>/dev/null) && case "$*" in *"$word"*)\n'
                        f"  touch {F}/in-{tool}; while [ -e {F}/hold-{tool} ]; do sleep 0.05; done; exit 1;; esac\n"
                        f'exec {shutil.which(tool)} "$@"\n')
            os.chmod(f"{self.folder}/{tool}", 0o755)

    def hold(self, tool, word):
        with open(f"{F}/.word", "w") as f:
            f.write(word)
        os.rename(f"{F}/.word", f"{F}/hold-{tool}")

    def is_held(self, tool):
        soon(f"{tool} is held", lambda: os.path.exists(f"{F}/in-{tool}"), 60)

    def let_go(self, tool):
        os.remove(f"{F}/hold-{tool}")
        os.remove(f"{F}/in-{tool}")


class Shop(Home):
    """The application that is restored."""

    def __init__(self, ngd, node, target):
        super().__init__(ngd)
        self.node, self.target, self.bounds = node, target, {}

    def nextgen(self, *words, code=0, tenant=HOME):
        with self.ngd.command(tenant, *words) as p:
            said = p.communicate(timeout=300)[0]
        check(f"nextgen {' '.join(words)} ends with {code}", p.returncode == code, (p.returncode, said))
        return said

    def generation(self):
        return self.ngd.rows("instance", HOME)["app/0"]["generation"]

    def run_now(self):
        """A run of backups that is good, and the numbers that it has: at least, and at most."""
        self.nextgen("backup", "now", "files")
        return self.known(self.runs()[-1])

    def known(self, run):
        check("a run has all three", run["state"] == "good" and names(run) == ["extra", "files", "pg"], run)
        soon("the writer goes on", lambda: self.numbers()[-1][1] > run["instant"] + 2000, 30)
        live, ends = self.numbers(), run["instant"] + run["frozen_ms"] + 1000
        least = max(n for (n, _), (_, after) in zip(live, live[1:]) if after < run["instant"])
        self.bounds[run["name"]] = least, max(n for n, at in live if at <= ends)
        return run

    def is_as_of(self, run, before):
        """What the first writer after a generation found is what a run has, in both volumes. How many."""
        last, (least, most) = self.found(before), self.bounds[run["name"]]
        check(f"it is what the run {run['name']} has", least <= last <= most, (least, last, most))
        return last

    def found(self, before):
        """How many numbers the first writer after a generation found, the same in both volumes."""
        def says():
            row = self.ngd.rows("instance", HOME).get("app/0")
            if row and row["state"] == "placed" and row["generation"] > before:
                with self.ngd.command(HOME, "logs", "workload", "app") as p:
                    said = re.search(r"^found (\d+) (\d+) (\d+) (\d+)$", p.communicate(timeout=20)[0], re.M)
                return said and tuple(map(int, said.groups()))
        lines, last, rows, top = seen = soon("the writer says what it finds", says, 120)
        check("the file's last number is the database's, or one below", top - last in (0, 1), seen)
        check("and none is missing in either", (lines, rows) == (last, top), seen)
        return last

    def volumes(self):
        return {v: self.ident("volume", v) for v in VOLUMES}

    def contents(self, name):
        rows = self.ngd.rows("volume_node", HOME)
        of = self.ident("volume", name)
        return next((r["contents"] for n, r in rows.items() if n.startswith(name + "/") and r["name"].split("/")[1] in of), None)

    def copies(self, name):
        """What is set aside of a volume's name, the newest first."""
        rows = [r for n, r in self.ngd.rows("volume_node", HOME).items() if n.startswith(name + "/") and r["state"] == "aside"]
        of = lambda r: next(l.removeprefix(ASIDE) for l in on_disk() if l.startswith(ASIDE) and l.endswith(r["name"].split("/")[1]))
        return [of(r) for r in sorted(rows, key=lambda r: -r["due_ms"])]

    def runs_nothing(self):
        its = {n: r for n, r in self.ngd.rows("instance", HOME).items() if n in ("app/0", "db/0", "spare/0") and r["state"] not in ("held", "stopped")}
        executions = [e for e in os.listdir("/sys/fs/cgroup/nextgen.slice") if e.startswith("i-")]
        check("nothing of the application runs", not its and len(executions) <= len(self.besides), (its, executions))

    # What runs of others, by the name of each.
    besides = ("theirs", "bin")


def on_disk():
    return {l.strip() for l in run("lvs", "--noheadings", "-o", "lv_name", GROUP).stdout.splitlines()}


def label(lv):
    return run("lvs", "--noheadings", "-o", "lv_tags", f"{GROUP}/{lv}").stdout.strip().split(",")


def made_as(ident):
    """What each `mkfs` draws anew. The file system's UUID is in the volume's label, and stays."""
    said = run("dumpe2fs", "-h", f"/dev/{GROUP}/ngv-{ident}").stdout
    return re.search(r"^Directory Hash Seed: +(\S+)$", said, re.M).group(1)


def free():
    return int(run("vgs", "--noheadings", "--nosuffix", "--units", "b", "-o", "vg_free", GROUP).stdout)


def told(node, ngd, what, of):
    """An agent says what room there is when it opens its session, and otherwise once a minute."""
    node.kill_agent()
    node.start_agent()
    soon(what, lambda: of(ngd.rows("node_facts")["one"]["group"]["free"]), 60)


def fill(node, ngd, leaves):
    """Has the group so many bytes free and no more, which the control plane knows then."""
    made = run("lvcreate", "-q", "-y", "-Wn", "-Zn", "-an", "-n", "filler", "-L", f"{(free() - leaves) // (4 * MB) * 4}m", GROUP)
    check("the group is filled", made.returncode == 0, made.stderr)
    told(node, ngd, "ngd knows that the group is nearly full", lambda free: free < leaves + 256 * MB)


def empty(node, ngd):
    run("lvremove", "-q", "-y", f"{GROUP}/filler", check=True)
    told(node, ngd, "ngd knows that there is room again", lambda free: free > 8 * GB)


def numbers_aside(shop, ident):
    """The numbers in a copy that was set aside."""
    device, at = f"/dev/{GROUP}/{ASIDE}{ident}", F + "/at"
    os.makedirs(at, exist_ok=True)
    run("lvchange", "-ay", f"{GROUP}/{ASIDE}{ident}", check=True)
    mounted = run("mount", "-o", "ro,noload", device, at)
    check("a copy set aside can be mounted by hand", mounted.returncode == 0, mounted.stderr)
    try:
        return shop.numbers(at + "/data")
    finally:
        run("umount", at, check=True)


def back_in_time(shop, ngd):
    print("1. back to the instant of a run")
    first = shop.known(shop.next("good"))
    check("what asks for no backup is in none", "cache" not in json.dumps(first["members"]), first)
    started = lambda n: soon(f"its generation {n} starts", lambda: f"generation {n} started" in read(W + "/agent.log"), 30)
    shop.apply(spare(env={"AGAIN": "1"}))
    started(2)
    soon("the other tenant's run is over", lambda: any(r["state"] == "good" for r in ngd.rows("backup_run", AWAY).values()), 60)
    shop.target.holds()
    asks = ngd.command(HOME, "backup", "now", "files")
    check("a run sends", shop.target.sending.wait(60))
    shop.apply(spare())
    started(3)
    shop.target.lets_go()
    asks.communicate(timeout=60)
    check("a run is cut by a workload that starts, which waits for none", shop.runs()[-1]["state"] == "failed", shop.runs()[-1])
    print("   a workload starts again on a volume that was backed up, and on one that is being")
    shop.apply(spare(hold="recovering"))
    soon("one is held", lambda: ngd.rows("instance", HOME)["spare/0"]["state"] == "held", 30)
    data = shop.data("files")
    with open(data + "/kept/late", "w") as f:
        f.write("after the run\n")
    os.remove(data + "/kept/shared/plain")
    old, before, at = shop.volumes(), shop.generation(), time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(first["instant"] // 1000))
    shop.nextgen(*RESTORE, "--at", at, "--plan")
    check("a plan writes nothing", shop.volumes() == old and shop.generation() == before)
    known, began = shop.numbers()[-1][0], int(time.time() * 1000)
    said = shop.nextgen(*RESTORE, "--at", at, "--yes")
    check("what stays as it is is named", "cache" in said, said)
    last = shop.is_as_of(first, before)
    late = [(n, t) for n, t in shop.numbers() if first["instant"] + first["frozen_ms"] + 1000 < t < began]
    check("what was written since is not there", last < known and not late, (last, known, late[:3]))
    now, was = described(shop.data("files")), shop.furnished
    check("every file is as it was", now == was, [(k, was[0].get(k), now[0].get(k)) for k in {**was[0], **now[0]} if was[0].get(k) != now[0].get(k)] or (was[1], now[1]))
    holds = {w: next((f["value"] for f in ngd.call("GET", f"/v1/object?tenant={HOME}&kind=workload&name={w}")["fields"] if f["name"] == "hold"), "none") for w in WORKLOADS}
    check("the one that was held is held, and the others are not", holds == {"spare": "recovering", "db": "none", "app": "none"}, holds)
    copies = {ASIDE + i for i in old.values()}
    check("what was replaced is set aside", copies <= on_disk(), on_disk())
    kept = numbers_aside(shop, old["files"])
    check("with all that it holds", kept[-1][0] >= known, (kept[-1], known))
    print(f"   back to {last} of {kept[-1][0]} numbers, in both; {len(was[0])} files are as they were")

    scrap = ngd.call("GET", f"/v1/object?tenant={AWAY}&kind=volume&name=scrap-1")["id"].replace("-", "")
    ngd.apply(beside("theirs", "other", "scrap-2"), gone("volume", "scrap-1"), tenant=AWAY)
    soon("a deleted volume is set aside", lambda: ASIDE + scrap in on_disk(), 60)
    fill(shop.node, ngd, GB)
    soon("it goes once the group is nearly full", lambda: ASIDE + scrap not in on_disk(), 60)
    time.sleep(2)
    check("what the restore replaced does not", copies <= on_disk(), on_disk())
    empty(shop.node, ngd)
    shop.apply(spare(hold="none"))
    print("   with the group nearly full a copy of another tenant went, and the three of the restore stayed")
    return first, old, kept[-1][0]


def put_back(shop, ngd, node, tools, copies, kept):
    print("2. what the restore replaced is put back, and that is undone too")
    before, now = shop.generation(), shop.volumes()
    shop.nextgen(*UNDO, "--plan")
    check("a plan writes nothing", (shop.volumes(), shop.generation()) == (now, before))
    shop.nextgen(*UNDO, "--yes")
    last, data = shop.found(before), shop.data("files") + "/kept"
    check("every number is there that was there before the restore, and none since", last == kept, (last, kept))
    check("and the other files are as they were then", os.path.exists(data + "/late") and not os.path.exists(data + "/shared/plain"))
    there = on_disk()
    check("what was there meanwhile is set aside, and the copies are none any more", {ASIDE + i for i in now.values()} <= there and not {ASIDE + i for i in copies.values()} & there, there)
    print(f"   {last} numbers were back in both, all that there were before the restore")

    present, before, copy = shop.numbers()[-1][0], shop.generation(), now["files"]
    kept = numbers_aside(shop, copy)[-1][0]
    tools.hold("lvrename", f"{ASIDE}{copy} ")
    asks = ngd.command(HOME, *UNDO, "--yes")
    tools.is_held("lvrename")
    asks.kill()
    asks.communicate()
    node.kill_agent()
    tools.let_go("lvrename")
    new = shop.volumes()["files"]
    check("the copy is the new volume by its label, and is not called so", {f"nextgen.volume={new}", f"nextgen.was={copy}"} <= set(label(ASIDE + copy)) and "ngv-" + new not in on_disk(), on_disk())
    check("which is not told as made", shop.contents("files") == "new")
    refused = ngd.asked("POST", "/v1/apply", changeset([app(hold="none")], HOME))
    check("a lift is refused with P0530", refused.returncode != 0 and "P0530" in refused.stdout + refused.stderr, refused.stdout + refused.stderr)
    shop.runs_nothing()
    node.start_agent()
    shop.nextgen(*UNDO)
    check("they are the same volumes, and the copy is one of them", shop.volumes()["files"] == new and ASIDE + copy not in on_disk())
    last, data = shop.found(before), shop.data("files") + "/kept"
    check("the undo of the undo has all that was written after the restore", last == kept, (last, kept))
    check("with the files that the restore brought", os.path.exists(data + "/shared/plain") and not os.path.exists(data + "/late"))
    aside = numbers_aside(shop, shop.copies("files")[0])
    check("and what that replaced is set aside", aside[-1][0] >= present, (aside[-1], present))
    print(f"   an agent that was killed between the label and the name went on: {last} numbers in both")


def cut_off(shop, ngd, node, target, tools, of):
    print("3. cut off five times")
    before = shop.generation()
    target.holds_reads(2)
    asks = ngd.command(HOME, *RESTORE, "--run", of["name"], "--yes")
    check("a pack is read", target.reading.wait(90))
    asks.kill()
    asks.communicate()
    held = lambda: [p for p in ngd.call("GET", f"/v1/problems?tenant={HOME}")["problems"] if p["code"] == "R0113"]
    problems = soon("each that is held is a problem", lambda: len(p := held()) == 3 and p, 30)
    check("which says what goes on with it", all(p["next"][0].startswith("nextgen volume restore ") for p in problems), problems)
    ngd.kill()
    new = shop.volumes()
    making, = [i for i in new.values() if os.path.ismount(f"{RUN}/volumes/{i}")]
    was = made_as(making)
    time.sleep(MINUTE)
    check("restic has the volume for as long as it takes", os.path.ismount(f"{RUN}/volumes/{making}") and made_as(making) == was)
    shop.runs_nothing()

    target.reading.clear()
    node.kill_agent()
    node.start_agent()
    check("another agent begins again", target.reading.wait(90))
    check("from an empty file system", made_as(making) != was)
    tools.hold("lvchange", "--deltag")
    target.lets_read()
    tools.is_held("lvchange")
    last, = [i for i in new.values() if (ASIDE + i) not in on_disk() and "nextgen.being-made" in label("ngv-" + i)]
    was = made_as(last)
    node.kill_agent()
    tools.let_go("lvchange")
    shop.runs_nothing()
    node.start_agent()
    shop.nextgen(*RESTORE)
    check("one that was not told as made is made once more", made_as(last) != was)
    check("they are the same volumes", shop.volumes() == new)
    print(f"   the same command ended it, with {shop.is_as_of(of, before)} numbers in both")


def replaced(shop, is_):
    """The changeset of a restore as it was planned, fenced by what it replaces alone."""
    volumes = [{**VOLUMES[v["name"]], "op": "replace", "fields": VOLUMES[v["name"]]["fields"] | {"from_backup": v["run"]}, "made_from": {"id": v["id"], "rev": v["rev"]}} for v in is_["volumes"]]
    return volumes + [WORKLOADS[w["name"]](hold="recovering") for w in is_["workloads"]]


def two_at_once(shop, ngd, target, one, other):
    print("4. two restores, planned from one state")
    planned = ngd.call("POST", "/v1/volume/restore", {"tenant": HOME, "volume": "files", "run": other["name"], "only": ["files"]})
    before = shop.generation()
    target.holds_reads()
    asks = ngd.command(HOME, *RESTORE, "--run", one["name"], "--yes")
    check("the first goes on", target.reading.wait(90))
    said = shop.nextgen(*RESTORE, "--run", other["name"], "--yes", code=2)
    check("one that comes meanwhile is refused with R0309", "R0309" in said, said)
    target.lets_read()
    said = asks.communicate(timeout=240)[0]
    check("the first ends", asks.returncode == 0, said)
    shop.is_as_of(one, before)
    before = shop.generation()
    late = ngd.asked("POST", "/v1/apply", changeset(replaced(shop, planned), HOME))
    if late.returncode == 0:
        # It should not have been taken. What is there then says why.
        shop.nextgen(*RESTORE)
        shop.is_as_of(one, before)
    check("one that was planned before the first is refused with P0529", late.returncode != 0 and "P0529" in late.stdout + late.stderr, late.stdout + late.stderr)
    print("   the second was refused with R0309 while the first went on, and with P0529 after it")


def lost_at_the_target(shop, ngd, target, of):
    print("5. the target has lost one of three")
    old, before = shop.volumes(), shop.generation()
    target.lost = {run_repository(shop, "pg")}
    asks = ngd.command(HOME, *RESTORE, "--run", of["name"], "--yes")
    soon("the others are made", lambda: shop.volumes()["pg"] != old["pg"] and [shop.contents(v) for v in ("files", "extra")] == ["existing"] * 2, 120)
    # The day in which what was replaced stays is not what keeps this one, which was deleted.
    spent = shop.ident("volume", "spent")
    shop.apply(beside("bin", "junk"), gone("volume", "spent"))
    soon("a volume that was deleted is set aside", lambda: ASIDE + spent in on_disk(), 60)
    scrap = ngd.call("GET", f"/v1/object?tenant={AWAY}&kind=volume&name=scrap-2")["id"].replace("-", "")
    ngd.apply(beside("theirs", "other"), gone("volume", "scrap-2"), tenant=AWAY)
    fill(shop.node, ngd, GB)
    soon("a copy of another tenant goes, as the group is nearly full", lambda: not {ASIDE + scrap, "ngv-" + scrap} & on_disk(), 90)
    check("every copy of what was replaced is there", {ASIDE + i for i in old.values()} <= on_disk(), on_disk())
    check("and one of the same tenant that was deleted, which is older than the one that went", ASIDE + spent in on_disk(), on_disk())
    refused = ngd.asked("POST", "/v1/apply", changeset([app(hold="none")], HOME))
    check("a lift is refused with P0530", refused.returncode != 0 and "P0530" in refused.stdout + refused.stderr, refused.stdout + refused.stderr)
    shop.nextgen("backup", "now", "other", tenant=AWAY)
    check("the restore goes on after that backup", shop.contents("pg") == "new" and asks.poll() is None)
    shop.runs_nothing()
    asks.kill()
    asks.communicate()
    shop.nextgen("volume", "replace", "pg", "--empty")
    target.lost = set()
    soon("the restore is no more, and the deleted one goes", lambda: ASIDE + spent not in on_disk(), 60)
    time.sleep(2)
    check("what was replaced does not, the only data of the database with it", {ASIDE + i for i in old.values()} <= on_disk(), on_disk())
    shop.runs_nothing()
    kept = numbers_aside(shop, old["files"])[-1][0]
    shop.nextgen(*UNDO, "--yes")
    last = shop.found(before)
    check("all three are as they were before the restore", last == kept, (last, kept))
    empty(shop.node, ngd)
    print(f"   it was given up for an empty one, and all of it was put back in the full group: {last} numbers in both")


def run_repository(shop, name):
    """The folder at the target that has a volume's backups."""
    of = run(f"{BIN}/repository", fakes.path("root-key"), shop.ident("tenant", HOME.split("/")[1], "root"), name, check=True)
    return of.stdout.split()[0]


def decided_before(shop, ngd, node, target, tools, of):
    print("6. a copy that is to go, and a restore that comes before its node heard")
    before, junk = shop.generation(), shop.ident("volume", "junk")
    fill(shop.node, ngd, 2 * GB)
    tools.hold("lvremove", ASIDE + junk)
    shop.apply(gone("workload", "bin"), gone("volume", "junk"))
    tools.is_held("lvremove")
    node.kill_agent()
    tools.let_go("lvremove")
    state = lambda: next(r["state"] for n, r in ngd.rows("volume_node", HOME).items() if n.startswith("junk/"))
    check("it is decided", state() == "removing" and ASIDE + junk in on_disk(), (state(), on_disk()))
    again = volume("junk", "64Mi", backup="off")
    shop.apply(again)
    said = shop.nextgen("volume", "restore", "junk", "--undo", "--yes", code=2)
    check("no undo takes it", "P0104" in said, said)
    of_it = {**again, "op": "replace", "made_from": {k: ngd.call("GET", f"/v1/object?tenant={HOME}&kind=volume&name=junk")[k] for k in ("id", "rev")}, "fields": again["fields"] | {"from_copy": str(uuid.UUID(junk))}}
    late = ngd.asked("POST", "/v1/apply", changeset([of_it], HOME))
    check("and no changeset that names it", late.returncode != 0 and "P0104" in late.stdout + late.stderr, late.stdout + late.stderr)
    target.holds_reads()
    shop.nextgen(*RESTORE, "--run", of["name"], "--yes", "--no-wait")
    node.start_agent()
    check("the restore goes on", target.reading.wait(90))
    soon("the node says that it keeps the copy", lambda: f"volume {junk}: VolumeHeld" in read(W + "/agent.log"), 30)
    time.sleep(2)
    check("and it is there", state() == "removing" and ASIDE + junk in on_disk(), (state(), on_disk()))
    target.lets_read()
    shop.nextgen(*RESTORE)
    shop.is_as_of(of, before)
    soon("it goes once the restore is over", lambda: ASIDE + junk not in on_disk(), 90)
    empty(shop.node, ngd)
    print("   the node kept it until the restore was over, and removed it then")


def no_room(shop, ngd, of):
    print("7. no room for a second set")
    was = shop.volumes(), shop.generation()
    fill(shop.node, ngd, 512 * MB)
    said = shop.nextgen(*RESTORE, "--run", of["name"], "--yes", code=2)
    check("refused with P0531", "P0531" in said, said)
    check("and nothing has changed", (shop.volumes(), shop.generation()) == was)
    empty(shop.node, ngd)
    print("   it was refused, and nothing had changed")


def run_it():
    print(f"restore: {machine()}")
    disks = Disks(False)
    device = disks.new("disk", 32 * GB)
    disks.group(GROUP, device)
    made = run(f"{BIN}/ng-agent", "volume-group", "--state", F + "/state", "--group", GROUP, "--on", own(device))
    check("a volume group", made.returncode == 0, made.stderr)
    target, tools, ngd = Target(BIN), Tools(), Ngd()
    node = Joined(ngd, BIN, RUNSC, images=os.environ.get("CACHE"), arguments=["--group", GROUP], env={"PATH": f"{tools.folder}:{os.environ['PATH']}"})
    # Before the node is taken away, when this ends in the middle of a freeze.
    atexit.register(lambda: os.path.exists(RUN + "/backup/freeze") and run(f"{BIN}/ng-agent", "thaw", RUN + "/backup/freeze"))
    ngd.apply(*({"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {}} for t in (HOME, AWAY)))
    shop = Shop(ngd, node, target)
    try:
        shop.apply(*VOLUMES.values(), *(volume(n, "64Mi", backup="off") for n in ("cache", "junk", "spent")), db(), app(), spare(), beside("bin", "junk", "spent"))
        ngd.apply(volume("other", "64Mi", backup_every="1h"), *(volume(n, "64Mi", backup="off") for n in ("scrap-1", "scrap-2")), beside("theirs", "other", "scrap-1", "scrap-2"), tenant=AWAY)
        soon("the writer writes", lambda: os.path.exists(shop.data("files") + "/numbers") and len(shop.numbers()) > 20, 300)
        soon("all volumes are made", lambda: len([l for l in on_disk() if l.startswith("ngv-")]) == 9, 60)
        soon("and known", lambda: all(shop.contents(v) == "existing" for v in VOLUMES), 30)
        furnish(shop.data("files"))
        shop.furnished = described(shop.data("files"))
        encoded = lambda text: base64.b64encode(text.encode()).decode()
        ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "target-login", "request_id": str(uuid.uuid4()), "set": {"username": encoded(USER), "password": encoded(PASSWORD)}})
        with open(F + "/ca.pem") as ca:
            ngd.apply({"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": "https://%s:%d/" % target.ADDRESS, "credential": "target-login", "ca": ca.read()}})
        start = time.monotonic()
        took = lambda: print(f"   {time.monotonic() - start:.0f} s from the first run on")
        one, copies, kept = back_in_time(shop, ngd)
        took()
        soon("all of it runs again", lambda: ngd.rows("instance", HOME)["spare/0"]["state"] == "placed", 60)
        put_back(shop, ngd, node, tools, copies, kept)
        took()
        cut_off(shop, ngd, node, target, tools, one)
        took()
        other = shop.run_now()
        two_at_once(shop, ngd, target, one, other)
        took()
        lost_at_the_target(shop, ngd, target, other)
        took()
        decided_before(shop, ngd, node, target, tools, one)
        took()
        no_room(shop, ngd, one)
        ngd.audited()
        took()
    except fakes.Wrong:
        print("".join(l for l in open(fakes.path("ngd.log")) if "the audit found" in l), file=sys.stderr)
        for words in (("logs", "workload", "app"), ("problems",), ("volume", "list")):
            with ngd.command(HOME, *words) as p:
                print(f"--- nextgen {' '.join(words)}\n" + p.communicate(timeout=20)[0][-1500:], file=sys.stderr)
        print("--- the end of agent.log\n" + read(W + "/agent.log")[-5000:], file=sys.stderr)
        raise


if __name__ == "__main__":
    fakes.main("RESTORE", run_it)

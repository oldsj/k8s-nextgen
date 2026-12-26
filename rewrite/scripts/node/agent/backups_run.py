"""See ../backups-run.sh."""
import atexit, base64, os, secrets, subprocess, sys, uuid

if len(sys.argv) != 2:
    sys.exit("usage: backups-run.sh BIN")
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path[:0] = [HERE, HERE + "/.."]
import fakes  # noqa: E402
from backups import PASSWORD, USER, WRITER, Target  # noqa: E402
from fakes import BIN, Ngd, check, soon, workload  # noqa: E402
from joined import Joined  # noqa: E402
from node import RUN, W, machine, read, run  # noqa: E402
from volumes import F, GB, RUNSC, Db, Disks, own  # noqa: E402

HOME, AWAY = "root/amber", "root/birch"
# By the name that the pages have. The other registry of it refuses a hosted machine for minutes at times.
POSTGRES = "docker.io/library/postgres:18"
GROUP = "ngtest" + secrets.token_hex(3)


def volume(name, size, **fields):
    return {"op": "put", "kind": "volume", "name": name, "fields": {"class": "pinned", "size": size, **fields}}


def on(name, of, path, **fields):
    return workload(name, image=POSTGRES, mounts=[{"volume": of, "path": path}], **fields)


def database(name, of, **fields):
    return on(name, of, "/var/lib/postgresql", env={"POSTGRES_HOST_AUTH_METHOD": "trust"}, ports=[{"port": 5432}], memory="384Mi", root_size="1Gi", **fields)


class Home:
    """The tenant whose application is backed up."""

    def __init__(self, ngd):
        self.ngd = ngd

    def apply(self, *changes):
        self.ngd.apply(*changes, tenant=HOME)

    def ident(self, kind, name, tenant=HOME):
        return self.ngd.call("GET", f"/v1/object?tenant={tenant}&kind={kind}&name={name}")["id"].replace("-", "")

    def data(self, name):
        """The volume as this machine has it mounted."""
        return f"{RUN}/volumes/{self.ident('volume', name)}/data"

    def numbers(self, folder=None):
        """The numbers in the file, each with its time in milliseconds."""
        with open((folder or self.data("files")) + "/numbers") as f:
            return [tuple(map(int, line.split())) for line in f.read().split("\n")[:-1]]

    def runs(self):
        """The records, the oldest first."""
        return sorted(self.ngd.rows("backup_run", HOME).values(), key=lambda r: r["ordered_at"])

    def next(self, state, after=None, within=90):
        """The first run after one, once it is in this state. One that has ended as anything else is an error."""
        def it():
            run = next((r for r in self.runs() if not after or r["ordered_at"] > after["ordered_at"]), None)
            check(f"a run is {state}", not run or run["state"] in ("ordered", state), run)
            return run and run["state"] == state and run
        return soon(f"a run is {state}", it, within)

    def restored(self, target, run, name):
        """The folder with a volume's backup of a run, by a key of the script's own making."""
        of = subprocess.run([f"{BIN}/repository", fakes.path("root-key"), self.ident("tenant", HOME.split("/")[1], "root"), name], capture_output=True, text=True, check=True)
        repository, key = of.stdout.split()
        login = "".join(f"%{b:02x}" for b in USER.encode()) + ":" + "".join(f"%{b:02x}" for b in PASSWORD.encode())
        env = os.environ | {"RESTIC_REPOSITORY": f"rest:https://{login}@{'%s:%d' % target.ADDRESS}/{repository}/", "RESTIC_PASSWORD": key, "RESTIC_CACHE_DIR": F + "/cache"}
        backup = next(m["backup"] for m in run["members"] if m["name"] == name)
        done = subprocess.run([f"{BIN}/restic", "--cacert", F + "/ca.pem", "restore", backup, "--target", f"{F}/restored-{name}"], capture_output=True, text=True, env=env)
        check(f"the backup of {name} is restored", done.returncode == 0, done.stderr)
        return f"{F}/restored-{name}/data"


def names(run):
    return sorted(m["name"] for m in run["members"])


def sends(home, target, after):
    """The run after one, once its first pack is on its way. It does not arrive until the target lets go."""
    check("a pack is sent", target.sending.wait(90))
    run = home.runs()[-1]
    check("by another run, which goes on", run["state"] == "ordered" and run["name"] != after["name"], run)
    return run


def unasked(ngd, home, target):
    print("1. an application is backed up unasked, and restored")
    home.apply(volume("pg", "1Gi", backup_every="1m"), volume("files", "512Mi", backup_every="1m"),
               database("db", "pg"), on("app", "files", "/data", command=["perl", "-e", WRITER], memory="192Mi", calls=["db"]))
    soon("the writer writes", lambda: os.path.exists(home.data("files") + "/numbers") and len(home.numbers()) > 20, 240)
    check("without a target no run is ordered", not home.runs())
    encoded = lambda text: base64.b64encode(text.encode()).decode()
    ngd.call("POST", "/v1/secret/apply", {"tenant": "root", "name": "target-login", "request_id": str(uuid.uuid4()), "set": {"username": encoded(USER), "password": encoded(PASSWORD)}})
    with open(F + "/ca.pem") as ca:
        ngd.apply({"op": "put", "kind": "backup_target", "name": "default", "fields": {"address": "https://%s:%d/" % target.ADDRESS, "credential": "target-login", "ca": ca.read()}})
    first = home.next("good")
    check("its record has both volumes, and nobody asked", names(first) == ["files", "pg"] and not first.get("asked_by") and not first.get("left_out"), first)
    soon("the writer goes on", lambda: home.numbers()[-1][1] > first["instant"] + 1000)
    live = home.numbers()
    file = [n for n, _ in home.numbers(home.restored(target, first, "files"))]
    restored = home.restored(target, first, "pg")

    # The database is put on a new volume, and started there.
    home.apply(volume("back", "1Gi", backup="off"), on("db2", "back", "/var/lib/postgresql", command=["sleep", "1000000"], memory="384Mi", root_size="1Gi"))
    # Its folder is there before that for a moment, while the volume is made, and goes again.
    started = lambda: (db2 := ngd.rows("instance", HOME).get("db2/0")) and f"instance {db2['id'].replace('-', '')}: generation 1 started" in read(W + "/agent.log")
    soon("a new volume is mounted for a workload", started, 60)
    copied = run("cp", "-a", restored + "/.", home.data("back") + "/")
    check("the backup is put on it", copied.returncode == 0, copied.stderr)
    home.apply(database("db2", "back"))

    def ask():
        try:
            db = Db(ngd.rows("instance", HOME)["db2/0"]["address"])
            return set(map(int, db.ask("select n from kept")))
        except OSError:
            return None
    base = soon("the restored database answers", ask, 60)
    home.apply(*({"op": "delete", "kind": k, "name": n} for k, n in (("workload", "db2"), ("volume", "back"))))
    check("the file's last number is the database's, or one below", max(base) - file[-1] in (0, 1), (max(base), file[-1]))
    # When number n was written down, all before it were on both disks.
    acked = {n for (n, _), (_, after) in zip(live, live[1:]) if after < first["instant"]}
    check("what was acknowledged before the instant is in both", acked and acked <= base and acked <= set(file), (len(acked), sorted(acked - base)[:5], sorted(acked - set(file))[:5]))
    print(f"   {len(acked)} numbers were acknowledged before the instant, and are in both; the database ends at {max(base)}, the file at {file[-1]}; frozen for {first['frozen_ms']} ms")

    second = home.next("good", first)
    check("the next is of both, a period later", names(second) == ["files", "pg"] and second["ordered_at"] - first["ordered_at"] >= 60_000, (first, second))
    return second


def restarted(ngd, home, target, node, before):
    print("2. the agent killed while restic sends")
    target.holds()
    going = sends(home, target, before)
    node.kill_agent()
    node.start_agent()
    cut = home.next("failed", before)
    check("the record says cut, of both", cut["name"] == going["name"] and {m["name"]: m["why"] for m in cut["members"]} == {"files": "cut", "pg": "cut"}, cut)
    left = lambda: [l for l in run("lvs", "--noheadings", "-o", "lv_name", GROUP).stdout.split() if l.startswith("ngsnap-")]
    soon("no snapshot is left", lambda: not left())
    target.lets_go()
    good = home.next("good", cut)
    print(f"   the run after it was ordered {(good['ordered_at'] - cut['ordered_at']) / 1000:.0f} s after it, and is good")
    return good


def asked_for(ngd, home, target):
    print("3. a person asks, and ngd is killed")
    # None is due while this looks.
    home.apply(*(volume(n, size, backup_every="1h") for n, size in (("pg", "1Gi"), ("files", "512Mi"))))
    soon("no run goes on", lambda: home.runs()[-1]["state"] == "good", 60)
    before = home.runs()
    target.holds()
    asks = ngd.command(HOME, "backup", "now", "files")
    mine = sends(home, target, before[-1])
    ngd.kill()
    check("the run goes on, and the command waits", home.runs()[-1]["name"] == mine["name"] and home.runs()[-1]["state"] == "ordered" and asks.poll() is None)
    target.lets_go()
    said = asks.communicate(timeout=90)[0]
    check("the command ends with its run", asks.returncode == 0 and mine["name"] in said, (asks.returncode, said))
    came = [r for r in home.runs() if r["name"] not in {b["name"] for b in before}]
    check("one run came of it", [r["name"] for r in came] == [mine["name"]], came)
    run, = came
    check("it is good, of both volumes, and names who asked", (run["state"], names(run), run["asked_by"]) == ("good", ["files", "pg"], "ann"), run)

    reader = ngd.person("bea", role="reader", tenant=AWAY)
    for method, path, body in (("GET", "/v1/backup/list?tenant={}", None), ("GET", "/v1/objects?tenant={}&kind=backup_run", None), ("POST", "/v1/backup/now", {"volume": "files", "ask": str(uuid.uuid4())})):
        answers = [ngd.asked(method, path.format(t), body and {"tenant": t, **body}, reader) for t in (HOME, "root/no-such")]
        check(f"{path}: as of what is not there", answers[0].returncode != 0 and (answers[0].stdout, answers[0].stderr) == (answers[1].stdout, answers[1].stderr), answers)
    own_list = ngd.call("GET", f"/v1/backup/list?tenant={AWAY}", token=reader)
    check("their own list has nothing of it", not own_list["runs"] and not own_list["volumes"], own_list)


def run_it():
    print(f"backups: {machine()}")
    disks = Disks(False)
    device = disks.new("disk", 8 * GB)
    disks.group(GROUP, device)
    made = run(f"{BIN}/ng-agent", "volume-group", "--state", F + "/state", "--group", GROUP, "--on", own(device))
    check("a volume group", made.returncode == 0, made.stderr)
    target = Target(BIN)
    ngd = Ngd()
    node = Joined(ngd, BIN, RUNSC, images=os.environ.get("CACHE"), arguments=["--group", GROUP])
    # Before the node is taken away, when this ends in the middle of a freeze.
    atexit.register(lambda: os.path.exists(RUN + "/backup/freeze") and run(f"{BIN}/ng-agent", "thaw", RUN + "/backup/freeze"))
    ngd.apply(*({"op": "put", "kind": "tenant", "name": t.split("/")[1], "fields": {}} for t in (HOME, AWAY)))
    home = Home(ngd)
    try:
        second = unasked(ngd, home, target)
        restarted(ngd, home, target, node, second)
        asked_for(ngd, home, target)
        ngd.audited()
    except fakes.Wrong:
        print("--- the end of agent.log\n" + read(W + "/agent.log")[-4000:], file=sys.stderr)
        raise


if __name__ == "__main__":
    fakes.main("BACKUPS-RUN", run_it)

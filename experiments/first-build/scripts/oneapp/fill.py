"""fill.py: the walk's generated data, and the harness's reads of the application (plans/one-application.md,
the task card's 4 and 9). Everything it makes comes from one fixed seed, so two walks hold the same data.

  python3 -I fill.py --dry                 on any computer: make the data in memory and print what it is
  python3 -I fill.py --named               print the task the card names for task 4 (title, then code word)
  VERB [ARGS]                              on the device, in /opt/oneapp-b with the venv's Python:

  fill URL          20 projects, 1,000 tasks, 40 attachments of 0.5 MiB, through the application's API
  check URL         the generated data is there whole: prints "have P projects, T tasks, A attachments"
  named URL         the named task is there and its text holds the code word: prints its id
  info URL          the application's own info: "version V registration R"
  register URL      a new account is tried: prints "register: refused (HTTP N)" or "register: allowed"
  rw URL            a read and a write: one new task made and read back, then deleted
  mark URL OUT      before task 9: one project deleted and one task made, both written to OUT (JSON)
  restored URL IN   after task 9: the project in IN is back with an attachment that matches; the task
                    made after the mark is gone. Prints one line for each.
  count URL         "projects N": the projects the account can see, for the mark's comparison

The device's verbs run in the walker's browser: they connect to the Chromium b.py keeps on
127.0.0.1:9222, open a page at the application's address, read the application's session from the
page's own storage (the account the walker made in task 3), and send each request as that page's
own fetch, so the browser's trust, its gateway cookie and its network are used, as for the
application's own page. The session's token is never printed. A request that
the gateway sends to the sign-in host, or answers 401, fails the verb with that said.

URL is the application's address, https://tasks.home.internal/ in the walk.
"""

import base64
import hashlib
import json
import os
import random
import sys

SEED = 20261212
PROJECTS = 20
TASKS = 1000
ATTACH = 40
ATTACH_BYTES = 512 * 1024
WORDS = ("apple basil cedar delta ember fable garnet harbor indigo juniper kestrel lantern meadow nickel "
         "orchard pepper quartz raven saffron thistle umber velvet willow yarrow zephyr bramble cobalt "
         "dune fennel glacier hazel iris jasper kelp lilac maple nettle olive pine quince reed sage tansy").split()
CHORES = ("Fix the", "Clean the", "Paint the", "Order a new", "Check the", "Replace the", "Sort the",
          "Call about the", "Book a visit for the", "Measure the")
THINGS = ("gate latch", "gutter", "kitchen tap", "bike chain", "smoke alarm", "garden hose", "shed door",
          "boiler", "window seal", "porch light", "fridge filter", "attic hatch", "fence post")
NAMED_PROJECT = 6       # the named task's project, by order
NAMED_TASK = 17         # and its order within that project's tasks
MARK_PROJECT = 12       # the project the mark deletes


def data():
    """The whole data set, made from the seed: projects, each with its tasks; and the attachments."""
    r = random.Random(SEED)
    projects = []
    for i in range(PROJECTS):
        projects.append({"title": "Project %02d %s" % (i + 1, r.choice(WORDS).title()),
                         "description": "Generated for the walk; seed %d." % SEED, "tasks": []})
    for t in range(TASKS):
        p = projects[t % PROJECTS]
        k = len(p["tasks"])
        title = "%s %s %d" % (r.choice(CHORES), r.choice(THINGS), t + 1)
        desc = " ".join(r.choice(WORDS) for _ in range(12))
        p["tasks"].append({"title": title, "description": desc})
        if k == NAMED_TASK and t % PROJECTS == NAMED_PROJECT:
            code = "%s-%s-%04d" % (r.choice(WORDS), r.choice(WORDS), r.randrange(10000))
            p["tasks"][-1]["description"] = "The code word is %s. %s" % (code, desc)
            p["tasks"][-1]["code"] = code
    attachments = []
    for a in range(ATTACH):
        pi = a % PROJECTS
        ti = (a * 7) % len(projects[pi]["tasks"])
        body = r.randbytes(ATTACH_BYTES)
        attachments.append({"project": pi, "task": ti, "name": "receipt-%02d.bin" % (a + 1), "body": body,
                            "sha256": hashlib.sha256(body).hexdigest()})
    return projects, attachments


def named(projects):
    for t in projects[NAMED_PROJECT]["tasks"]:
        if "code" in t:
            return projects[NAMED_PROJECT]["title"], t["title"], t["code"]
    raise SystemExit("fill.py: no named task: the seed's data is not what this file expects")


def dry():
    projects, attachments = data()
    h = hashlib.sha256()
    for p in projects:
        h.update(json.dumps(p, sort_keys=True).encode())
    for a in attachments:
        h.update(a["sha256"].encode())
    ntasks = sum(len(p["tasks"]) for p in projects)
    nbytes = sum(len(a["body"]) for a in attachments)
    pt, tt, _ = named(projects)
    print("seed %d: %d projects, %d tasks, %d attachments of %d bytes (%d bytes in all)"
          % (SEED, len(projects), ntasks, len(attachments), ATTACH_BYTES, nbytes))
    print("the data's digest: sha256:%s" % h.hexdigest())
    print("the named task: %r in the project %r (its code word is not printed)" % (tt, pt))
    print("the mark deletes the project %r" % projects[MARK_PROJECT]["title"])
    return 0


# ---- on the device ---------------------------------------------------------------------------

FETCH = """async ({url, method, token, body, file}) => {
  const h = {};
  if (token) h['Authorization'] = 'Bearer ' + token;
  let b;
  if (file) {
    const bin = Uint8Array.from(atob(file.b64), c => c.charCodeAt(0));
    b = new FormData();
    b.append('files', new Blob([bin]), file.name);
  } else if (body !== null) {
    h['Content-Type'] = 'application/json';
    b = body;
  }
  const r = await fetch(url, {method, headers: h, body: b, redirect: 'manual', credentials: 'include'});
  const ct = r.headers.get('content-type') || '';
  if (ct.includes('json')) return {status: r.status, json: await r.json()};
  const buf = new Uint8Array(await r.arrayBuffer());
  let s = '';
  for (let i = 0; i < buf.length; i += 8192) s += String.fromCharCode.apply(null, buf.subarray(i, i + 8192));
  return {status: r.status, b64: btoa(s)};
}"""


class App:
    """The application, reached from a page of the walker's browser at its address: each request is
    the page's own fetch, so the browser's trust, its gateway cookie and its network are used, as
    for anything the application's own page does."""

    def __init__(self, p, url):
        here = os.path.dirname(os.path.abspath(__file__))
        sys.path.insert(0, here)
        import b  # b.py beside it: the same browser and profile
        b.ensure(p)
        self.browser = p.chromium.connect_over_cdp(b.CDP)
        self.ctx = self.browser.contexts[0] if self.browser.contexts else self.browser.new_context()
        self.base = url.rstrip("/")
        self.page = self.ctx.new_page()
        self.page.goto(self.base + "/", wait_until="domcontentloaded", timeout=60000)
        if not self.page.url.startswith(self.base):
            raise SystemExit("fill.py: the gateway sent the browser to %s: it is not signed in" % self.page.url)
        self.token = self.page.evaluate("() => window.localStorage.getItem('token')")

    def close(self):
        try:
            self.page.close()
        except Exception:
            pass

    def raw(self, method, path, body=None, file=None, auth=True):
        if auth and not self.token:
            raise SystemExit("fill.py: the application holds no session in this browser: no account is signed in")
        r = self.page.evaluate(FETCH, {"url": self.base + "/api/v1" + path, "method": method,
                                       "token": self.token if auth else None,
                                       "body": json.dumps(body) if body is not None else None, "file": file})
        if r["status"] in (0, 401):
            raise SystemExit("fill.py: the gateway did not let %s %s through (HTTP %d): the browser's sign-in has ended" % (method, path, r["status"]))
        return r

    def call(self, method, path, body=None, file=None, ok=(200, 201)):
        r = self.raw(method, path, body, file)
        if r["status"] not in ok:
            raise SystemExit("fill.py: %s %s answered HTTP %d" % (method, path, r["status"]))
        if "json" in r:
            return r["json"]
        return base64.b64decode(r.get("b64", ""))

    def pages(self, path):
        out, page = [], 1
        while True:
            got = self.call("GET", "%s%sper_page=50&page=%d" % (path, "&" if "?" in path else "?", page))
            if not got:
                return out
            out.extend(got)
            if len(got) < 50:
                return out
            page += 1

    def projects(self):
        return [p for p in self.pages("/projects") if p.get("id", 0) > 0]

    def tasks(self):
        return self.pages("/tasks")


def by_title(items, title):
    return [i for i in items if i.get("title") == title]


def do_fill(app):
    projects, attachments = data()
    have = {p["title"] for p in app.projects()}
    if any(p["title"] in have for p in projects):
        print("fill: the generated projects are there already; nothing was added")
        return 0
    ids, tids = [], []
    for p in projects:
        got = app.call("PUT", "/projects", {"title": p["title"], "description": p["description"]})
        ids.append(got["id"])
        tids.append([])
    for pi, p in enumerate(projects):
        for t in p["tasks"]:
            got = app.call("PUT", "/projects/%d/tasks" % ids[pi], {"title": t["title"], "description": t["description"]})
            tids[pi].append(got["id"])
    for a in attachments:
        tid = tids[a["project"]][a["task"]]
        app.call("PUT", "/tasks/%d/attachments" % tid, file={"name": a["name"], "b64": base64.b64encode(a["body"]).decode()})
    print("fill: made %d projects, %d tasks and %d attachments" % (len(ids), sum(len(x) for x in tids), len(attachments)))
    return 0


def do_check(app):
    projects, attachments = data()
    titles = {p["title"] for p in projects}
    mine = [p for p in app.projects() if p["title"] in titles]
    tasks = app.tasks()
    ptitles = {p["id"] for p in mine}
    ntasks = sum(1 for t in tasks if t.get("project_id") in ptitles)
    natt = sum(len(t.get("attachments") or []) for t in tasks if t.get("project_id") in ptitles)
    print("have %d projects, %d tasks, %d attachments of the generated %d, %d, %d"
          % (len(mine), ntasks, natt, len(projects), TASKS, len(attachments)))
    return 0 if (len(mine), ntasks, natt) == (len(projects), TASKS, len(attachments)) else 1


def find_named(app):
    projects, _ = data()
    _, tt, code = named(projects)
    for t in by_title(app.tasks(), tt):
        if code in (t.get("description") or ""):
            return t, code
    return None, code


def do_named(app):
    t, _ = find_named(app)
    if t is None:
        print("named: the named task is not there")
        return 1
    print("named: task %d" % t["id"])
    return 0


def do_info(app):
    r = app.raw("GET", "/info", auth=False)
    if r["status"] != 200 or "json" not in r:
        print("info: HTTP %d" % r["status"])
        return 1
    j = r["json"]
    reg = ((j.get("auth") or {}).get("local") or {}).get("registration_enabled")
    print("version %s registration %s" % (j.get("version", "?"), "on" if reg else "off"))
    return 0


def do_register(app):
    # A name and a password made here, used once and thrown away; neither is printed.
    r = random.SystemRandom()
    user = "probe%08d" % r.randrange(10 ** 8)
    pw = "".join(r.choice("abcdefghijkmnpqrstuvwxyz23456789") for _ in range(20))
    res = app.raw("POST", "/register", {"username": user, "email": user + "@example.invalid", "password": pw}, auth=False)
    if res["status"] == 200:
        print("register: allowed (HTTP 200)")
        return 1
    print("register: refused (HTTP %d)" % res["status"])
    return 0


def do_rw(app):
    p = app.projects()
    if not p:
        print("rw: no project to write in")
        return 1
    title = "harness read-write %d" % random.SystemRandom().randrange(10 ** 9)
    got = app.call("PUT", "/projects/%d/tasks" % p[0]["id"], {"title": title})
    back = app.call("GET", "/tasks/%d" % got["id"])
    app.call("DELETE", "/tasks/%d" % got["id"])
    ok = back.get("title") == title
    print("rw: a task written and read back: %s" % ("yes" if ok else "no"))
    return 0 if ok else 1


def do_mark(app, out):
    projects, attachments = data()
    title = projects[MARK_PROJECT]["title"]
    hit = by_title(app.projects(), title)
    if not hit:
        print("mark: the project %r is not there" % title)
        return 1
    pid = hit[0]["id"]
    tasks = [t for t in app.tasks() if t.get("project_id") == pid]
    att = None
    for t in tasks:
        for a in t.get("attachments") or []:
            body = app.call("GET", "/tasks/%d/attachments/%d" % (t["id"], a["id"]))
            att = {"task": t["id"], "id": a["id"], "sha256": hashlib.sha256(body).hexdigest()}
            break
        if att:
            break
    others = by_title(app.projects(), projects[0]["title"])
    newt = "Made after the mark %s" % random.Random(SEED + 1).choice(WORDS)
    got = app.call("PUT", "/projects/%d/tasks" % others[0]["id"], {"title": newt})
    app.call("DELETE", "/projects/%d" % pid)
    rec = {"project": title, "project_id": pid, "tasks": len(tasks), "attachment": att,
           "after_mark_task": newt, "after_mark_id": got["id"], "projects_before": len(app.projects()) + 1}
    with open(out, "w") as f:
        json.dump(rec, f)
    print("mark: deleted the project %r (%d tasks); made the task %r" % (title, len(tasks), newt))
    return 0


def do_restored(app, inp):
    rec = json.load(open(inp))
    ok = True
    hit = by_title(app.projects(), rec["project"])
    print("restored: the project %r: %s" % (rec["project"], "back" if hit else "NOT back"))
    ok &= bool(hit)
    if hit:
        n = sum(1 for t in app.tasks() if t.get("project_id") == hit[0]["id"])
        print("restored: its tasks: %d of %d" % (n, rec["tasks"]))
        ok &= n == rec["tasks"]
    a = rec.get("attachment")
    if a:
        try:
            body = app.call("GET", "/tasks/%d/attachments/%d" % (a["task"], a["id"]))
            same = hashlib.sha256(body).hexdigest() == a["sha256"]
        except SystemExit:
            same = False
        print("restored: one of its attachments, the same bytes: %s" % ("yes" if same else "no"))
        ok &= same
    gone = not by_title(app.tasks(), rec["after_mark_task"])
    print("restored: the task made after the mark: %s" % ("gone" if gone else "STILL THERE"))
    ok &= gone
    n = len(app.projects())
    print("restored: projects now %d, before the mark %d" % (n, rec["projects_before"]))
    ok &= n == rec["projects_before"]
    return 0 if ok else 1


def do_count(app):
    print("projects %d" % len(app.projects()))
    return 0


VERBS = {"fill": do_fill, "check": do_check, "named": do_named, "info": do_info, "register": do_register,
         "rw": do_rw, "count": do_count}


def verb(app, a):
    if a[0] in VERBS and len(a) == 2:
        return VERBS[a[0]](app)
    if a[0] == "mark" and len(a) == 3:
        return do_mark(app, a[2])
    if a[0] == "restored" and len(a) == 3:
        return do_restored(app, a[2])
    print(__doc__)
    return 2


def main():
    a = sys.argv[1:]
    if a == ["--dry"]:
        return dry()
    if a == ["--named"]:
        pt, tt, code = named(data()[0])
        print(tt)
        print(code)
        return 0
    if len(a) < 2:
        print(__doc__)
        return 2
    from playwright.sync_api import sync_playwright
    with sync_playwright() as p:
        app = App(p, a[1])
        try:
            return verb(app, a)
        finally:
            app.close()


if __name__ == "__main__":
    sys.exit(main())

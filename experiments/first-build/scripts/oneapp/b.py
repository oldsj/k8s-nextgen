"""b.py: the browser's verbs on the device (plans/one-application.md, "Another device"). scripts/oneapp/b
copies it to /opt/oneapp-b on the device and runs it there with the venv's Python, one verb a call:

  open URL | text | fill LABEL TEXT | click TEXT | shot        the walker's five verbs
  version | signed-in URL | trace URL | wait-at URL SECONDS | stop    the harness's

One Chromium (Playwright's build, at the pinned release) runs headless with one profile in
~/.oneapp-b/profile and a debugging port on 127.0.0.1 only. Each call connects to it over that port,
works on its open page and leaves it running, so a page, its cookies and its storage carry over
from one call to the next. The browser is started by the first call that needs it.

Chromium runs with --no-sandbox, as Playwright starts it by default: Ubuntu 24.04 refuses the
unprivileged user namespaces its own sandbox needs to a program that has no AppArmor profile. The
trust store is the user's NSS database (~/.pki/nssdb), which Chromium on Linux reads for roots a
person added; this file adds nothing to it.

Nothing a field is filled with is printed, since a person types passwords into a browser.
"""

import json
import os
import re
import signal
import subprocess
import sys
import time
import urllib.request

HOME = os.path.expanduser("~")
STATE = os.path.join(HOME, ".oneapp-b")
PROFILE = os.path.join(STATE, "profile")
PORT = 9222
CDP = "http://127.0.0.1:%d" % PORT
TEXT_MAX = 6000


def up():
    try:
        with urllib.request.urlopen(CDP + "/json/version", timeout=2) as r:
            return r.status == 200
    except OSError:
        return False


def ensure(p):
    if up():
        return
    os.makedirs(PROFILE, exist_ok=True)
    os.makedirs(os.path.join(STATE, "shots"), exist_ok=True)
    exe = p.chromium.executable_path
    log = open(os.path.join(STATE, "chromium.log"), "ab")
    proc = subprocess.Popen(
        [exe, "--headless=new", "--no-sandbox", "--remote-debugging-address=127.0.0.1",
         "--remote-debugging-port=%d" % PORT, "--user-data-dir=" + PROFILE, "--no-first-run",
         "--no-default-browser-check", "--disable-gpu", "--window-size=1280,900", "about:blank"],
        stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
    with open(os.path.join(STATE, "pid"), "w") as f:
        f.write(str(proc.pid))
    for _ in range(100):
        if up():
            return
        time.sleep(0.2)
    sys.exit("b: the browser did not start; see %s/chromium.log on the device" % STATE)


def page_of(p):
    ensure(p)
    browser = p.chromium.connect_over_cdp(CDP)
    ctx = browser.contexts[0] if browser.contexts else browser.new_context()
    pages = [pg for pg in ctx.pages if not pg.is_closed()]
    page = pages[-1] if pages else ctx.new_page()
    return browser, ctx, page


def settle(page):
    try:
        page.wait_for_load_state("networkidle", timeout=8000)
    except Exception:
        pass


def show(page):
    try:
        title = page.title()
    except Exception:
        title = ""
    try:
        text = page.inner_text("body", timeout=5000)
    except Exception:
        text = ""
    text = re.sub(r"\n\s*\n+", "\n", text).strip()
    print("title: " + title)
    print("address: " + page.url)
    print("text:")
    print(text[:TEXT_MAX] + ("\n[... %d more characters]" % (len(text) - TEXT_MAX) if len(text) > TEXT_MAX else ""))


def refused(err):
    m = re.search(r"net::(ERR_[A-Z_]+)", str(err))
    if m:
        print("the browser did not load the page: " + m.group(1))
    else:
        print("the browser did not load the page: " + str(err).splitlines()[0])
    return 1


def first_visible(cands):
    for loc in cands:
        try:
            n = loc.count()
        except Exception:
            continue
        for i in range(n):
            el = loc.nth(i)
            try:
                if el.is_visible():
                    return el
            except Exception:
                pass
    return None


def verb_open(page, url):
    try:
        page.goto(url, wait_until="domcontentloaded", timeout=60000)
    except Exception as e:
        return refused(e)
    settle(page)
    show(page)
    return 0


def verb_text(page):
    if page.url in ("", "about:blank"):
        print("no page is open: ./b open URL first")
        return 1
    try:
        page.reload(wait_until="domcontentloaded", timeout=60000)
    except Exception as e:
        return refused(e)
    settle(page)
    show(page)
    return 0


def verb_fill(page, label, value):
    css = label.replace("\\", "\\\\").replace("'", "\\'")
    el = first_visible([page.get_by_label(label), page.get_by_placeholder(label),
                        page.locator("[name='%s']" % css), page.locator("[id='%s']" % css)])
    if el is None:
        print("no field labelled, named or showing %r on this page" % label)
        return 1
    el.fill(value)
    print("filled %r (%d characters, not shown)" % (label, len(value)))
    return 0


def verb_click(page, text):
    el = first_visible([page.get_by_role("button", name=text), page.get_by_role("link", name=text),
                        page.get_by_role("menuitem", name=text), page.get_by_text(text, exact=True),
                        page.get_by_text(text)])
    if el is None:
        print("no button or link with the text %r on this page" % text)
        return 1
    try:
        el.click(timeout=10000)
    except Exception as e:
        print("the click did not happen: " + str(e).splitlines()[0])
        return 1
    try:
        page.wait_for_load_state("domcontentloaded", timeout=10000)
    except Exception:
        pass
    settle(page)
    show(page)
    return 0


def verb_shot(page):
    d = os.path.join(STATE, "shots")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "shot-%d.png" % int(time.time() * 1000))
    page.screenshot(path=path, full_page=True)
    print("saved " + path)
    return 0


# ---- the harness's verbs ---------------------------------------------------------------------

def origin(url):
    m = re.match(r"(https?://[^/]+)", url)
    return m.group(1) if m else url


def verb_signed_in(ctx, url):
    """Load URL in a new page of the same profile; say whether the gateway let it through and
    whether the application holds a session (its token in local storage, and /api/v1/user
    answers with it). The token is never printed."""
    page = ctx.new_page()
    try:
        try:
            page.goto(url, wait_until="domcontentloaded", timeout=60000)
        except Exception as e:
            return refused(e)
        settle(page)
        at = page.url
        gw = origin(at) == origin(url)
        print("gateway: %s (the page is at %s)" % ("signed in" if gw else "NOT signed in", at))
        token = None
        if gw:
            try:
                token = page.evaluate("() => window.localStorage.getItem('token')")
            except Exception:
                token = None
        who = ""
        if token:
            # The page's own fetch: the browser's trust and cookies, as the application's page has.
            r = page.evaluate("""async (t) => { const r = await fetch('/api/v1/user', {headers: {Authorization: 'Bearer ' + t}});
                let u = ''; try { u = (await r.json()).username || ''; } catch (e) {} return {status: r.status, who: u}; }""", token)
            who = r["who"] if r["status"] == 200 else ""
            print("application: %s (GET /api/v1/user: %d)" % ("signed in as " + who if who else "NOT signed in", r["status"]))
        else:
            print("application: NOT signed in (no session in the page's storage)")
        return 0 if gw and who else 1
    finally:
        page.close()


def verb_trace(ctx, url):
    """Load URL in a new page and list what the browser did on the way: each response with its
    status and protocol, each cookie set with its attributes (names only, no value), a reload
    the page asks for, and the code a sign-in page shows."""
    page = ctx.new_page()
    seen = []

    def on_response(r):
        try:
            sd = r.security_details() or {}
        except Exception:
            sd = {}
        cookies = []
        try:
            for h in r.headers_array():
                if h["name"].lower() == "set-cookie":
                    v = h["value"]
                    name = v.split("=", 1)[0]
                    attrs = [a.strip().split("=")[0] for a in v.split(";")[1:]]
                    cookies.append("%s (%s)" % (name, ", ".join(attrs)))
        except Exception:
            pass
        loc = r.headers.get("location", "")
        seen.append("%d %s %s%s%s%s" % (r.status, r.request.method, r.url,
                                        (" -> " + loc) if loc else "",
                                        (" [" + sd.get("protocol", "") + "]") if sd.get("protocol") else "",
                                        ("; sets " + "; ".join(cookies)) if cookies else ""))

    page.on("response", on_response)
    rc = 0
    try:
        page.goto(url, wait_until="domcontentloaded", timeout=60000)
        settle(page)
    except Exception as e:
        rc = refused(e)
    for s in seen:
        print("response " + s)
    try:
        html = page.content()
    except Exception:
        html = ""
    m = re.search(r'<meta[^>]+http-equiv="?refresh"?[^>]*content="?([^">]+)', html, re.I)
    if m:
        print("reload: the page asks to be loaded again: " + m.group(1))
    m = re.search(r"sign-in admit ([A-Za-z0-9]{6,16})", html)
    if m:
        print("code " + m.group(1))
    print("at " + page.url)
    page.close()
    return rc


def verb_wait_at(page, url, seconds):
    """Wait, without loading anything, until the open page is at URL's origin: the page's own reload
    (the sign-in page's) is what moves it. Print how long it took and where the page is."""
    t0 = time.time()
    want = origin(url)
    # Playwright's sync API takes in the page's events only inside its own calls, so a
    # time.sleep loop would read a stale page.url forever: wait_for_url waits inside one.
    try:
        page.wait_for_url(lambda u: u.startswith(want), timeout=seconds * 1000, wait_until="commit")
    except Exception:
        print("the page is still at %s after %d s" % (page.url, seconds))
        return 1
    settle(page)
    print("the page went on by itself to %s after %.0f s" % (page.url, time.time() - t0))
    show(page)
    return 0


def verb_stop():
    try:
        pid = int(open(os.path.join(STATE, "pid")).read().strip())
        os.killpg(pid, signal.SIGTERM)
        print("stopped the browser")
    except (OSError, ValueError):
        print("no browser was running")
    return 0


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit("usage: b.py open URL | text | fill LABEL TEXT | click TEXT | shot")
    v = args[0]
    if v == "stop":
        sys.exit(verb_stop())
    from playwright.sync_api import sync_playwright
    with sync_playwright() as p:
        if v == "version":
            print("playwright ok; chromium at " + p.chromium.executable_path)
            return 0
        browser, ctx, page = page_of(p)
        if v == "open" and len(args) == 2:
            return verb_open(page, args[1])
        if v == "text":
            return verb_text(page)
        if v == "fill" and len(args) == 3:
            return verb_fill(page, args[1], args[2])
        if v == "click" and len(args) == 2:
            return verb_click(page, args[1])
        if v == "shot":
            return verb_shot(page)
        if v == "signed-in" and len(args) == 2:
            return verb_signed_in(ctx, args[1])
        if v == "trace" and len(args) == 2:
            return verb_trace(ctx, args[1])
        if v == "wait-at" and len(args) == 3:
            return verb_wait_at(page, args[1], int(args[2]))
        print("usage: b.py open URL | text | fill LABEL TEXT | click TEXT | shot")
        return 2


if __name__ == "__main__":
    sys.exit(main())

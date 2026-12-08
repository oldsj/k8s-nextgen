#!/usr/bin/env python3
"""vctl.py: the verifier's stand-in controller (port 8766). Same grant policy as ../ctl.py, plus fault modes.
  vctl.py serve
  vctl.py reset HOLDER CURRENT          e.g. reset 1 1,2
  vctl.py set KEY VALUE                 allow_degraded 0|1, pending N|none, mode normal|yesall, delay SECONDS
  vctl.py show
GET /fence?res=&from=&peer= answers 7 (grant) or 1 (refuse), after `delay` seconds."""
import fcntl, http.server, json, os, sys, time, urllib.parse
SD = os.path.expanduser("~/.cache/nextgen-drbd-verify"); os.makedirs(SD, exist_ok=True)
SF = os.path.join(SD, "vctl.json")

def locked(fn):
    with open(SF + ".lock", "a") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        st = json.load(open(SF)) if os.path.exists(SF) else {}
        r = fn(st); json.dump(st, open(SF, "w"), indent=1); return r

def note(st, m): st.setdefault("log", []).append("%.3f %s" % (time.time(), m))

def fence(st, frm):
    n = int(frm.rsplit("-", 1)[1])
    if st.get("mode") == "yesall":
        st["epoch"] += 1; note(st, f"fence from {n}: yesall -> 7 (epoch {st['epoch']})"); return 7
    if n == st["holder"] and st.get("allow_degraded"):
        st["epoch"] += 1; st["current"] = [n]; note(st, f"fence from {n}: holder degraded, epoch {st['epoch']} -> 7"); return 7
    if n == st.get("pending") and n in st["current"]:
        st["epoch"] += 1; st["holder"] = n; st["current"] = [n]; st["pending"] = None
        note(st, f"fence from {n}: pending granted, epoch {st['epoch']} -> 7"); return 7
    note(st, f"fence from {n} refused (holder {st['holder']} pending {st.get('pending')} current {st['current']}) -> 1"); return 1

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        t0 = time.time()
        d = locked(lambda st: st.get("delay", 0))
        if d: time.sleep(d)
        rc = locked(lambda st: (note(st, f"request from {q['from'][0]} at {t0:.3f} answered after {time.time()-t0:.1f}s"), fence(st, q["from"][0]))[1])
        self.send_response(200); self.end_headers(); self.wfile.write(str(rc).encode())
    def log_message(self, *a): pass

cmd = sys.argv[1]
if cmd == "serve":
    http.server.ThreadingHTTPServer(("127.0.0.1", 8766), H).serve_forever()
elif cmd == "reset":
    locked(lambda st: (st.clear(), st.update(epoch=1, holder=int(sys.argv[2]), current=[int(x) for x in sys.argv[3].split(",")],
                                             pending=None, allow_degraded=False, mode="normal", delay=0, log=[])))
elif cmd == "set":
    k, v = sys.argv[2], sys.argv[3]
    v = None if v == "none" else (v if k == "mode" else float(v) if k == "delay" else int(v))
    locked(lambda st: (st.update({k: v}), note(st, f"set {k}={v}")))
elif cmd == "show":
    print(open(SF).read())

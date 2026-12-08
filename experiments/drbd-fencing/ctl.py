#!/usr/bin/env python3
"""C, the stand-in controller. One vote in the N config (answers fence-peer over HTTP); proposer only in W.

ctl.py serve                      HTTP on 127.0.0.1:8765, GET /fence?res=&from=
ctl.py reset HOLDER CURRENT       e.g. reset 1 1,2  (epoch back to 1)
ctl.py degraded on|off            allow the holder to run degraded on one copy
ctl.py replace RES NODE [START]   propose NODE as new holder; promote it and time one write
ctl.py pending NODE                mark NODE as the move destination
ctl.py show
"""
import fcntl, http.server, json, os, subprocess, sys, time, urllib.parse

STATE = os.environ.get("SPIKE_STATE", os.path.expanduser("~/.cache/nextgen-drbd-spike"))
SF = os.path.join(STATE, "ctl-state.json")
LOCK = SF + ".lock"


def locked(fn):
    with open(LOCK, "a") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        st = json.load(open(SF)) if os.path.exists(SF) else {}
        r = fn(st)
        json.dump(st, open(SF, "w"), indent=1)
        return r


def note(st, msg):
    st.setdefault("log", []).append("%.3f %s" % (time.time(), msg))


def node_of(host):
    return int(host.rsplit("-", 1)[1])


def fence(st, res, frm):
    n = node_of(frm)
    if n == st["holder"] and st.get("allow_degraded"):
        st["epoch"] += 1; st["current"] = [n]
        note(st, f"fence from {n}: holder runs degraded, epoch {st['epoch']} current {st['current']} -> 7")
        return 7
    if n == st.get("pending") and n in st["current"]:
        st["epoch"] += 1; st["holder"] = n; st["current"] = [n]; st["pending"] = None
        note(st, f"fence from {n}: pending replacement granted, epoch {st['epoch']} -> 7")
        return 7
    note(st, f"fence from {n} refused (holder {st['holder']} pending {st.get('pending')} current {st['current']}) -> 1")
    return 1


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
        rc = locked(lambda st: fence(st, q["res"][0], q["from"][0]))
        self.send_response(200); self.end_headers(); self.wfile.write(str(rc).encode())

    def log_message(self, *a):
        pass


def main():
    cmd = sys.argv[1]
    if cmd == "serve":
        http.server.ThreadingHTTPServer(("127.0.0.1", 8765), H).serve_forever()
    elif cmd == "reset":
        def f(st):
            st.clear(); st.update(epoch=1, holder=int(sys.argv[2]), current=[int(x) for x in sys.argv[3].split(",")],
                                  pending=None, allow_degraded=False, log=[])
        locked(f)
    elif cmd == "degraded":
        locked(lambda st: st.update(allow_degraded=sys.argv[2] == "on") or note(st, "allow_degraded " + sys.argv[2]))
    elif cmd == "pending":   # a move in progress: NODE is the destination (used by the dual-primary run D-c)
        locked(lambda st: st.update(pending=int(sys.argv[2])) or note(st, "pending " + sys.argv[2]))
    elif cmd == "show":
        print(open(SF).read())
    elif cmd == "replace":
        res, node = sys.argv[2], int(sys.argv[3])
        start = sys.argv[4] if len(sys.argv) > 4 else "60000"
        cutc = open(os.path.join(STATE, "cut-c")).read().split() if os.path.exists(os.path.join(STATE, "cut-c")) else []
        if str(node) in cutc:
            print("C cannot reach node", node); sys.exit(4)
        if res == "rn":
            def f(st):
                if node not in st["current"]:
                    note(st, f"replace {node} REFUSED: not current {st['current']}"); return False
                st["pending"] = node; note(st, f"replace {node}: pending"); return True
            if not locked(f):
                print(f"REFUSED: node {node} is not a current copy"); sys.exit(3)
        dev = "/dev/drbd0" if res == "rw" else "/dev/drbd1"
        script = (f"echo DECIDE $(date +%s.%N); drbdadm primary {res} 2>&1; rc=$?; echo PRIMARY_RC $rc $(date +%s.%N); "
                  f"[ $rc = 0 ] && printf '%-4095s\\n' 'run=probe node={node} seq=0' | dd of={dev} bs=4096 seek={start} count=1 "
                  f"oflag=direct,dsync status=none 2>&1 && echo WRITE_ACK $(date +%s.%N); exit $rc")
        r = subprocess.run(["limactl", "shell", "--workdir", "/", f"nextgen-drbd-{node}", "sudo", "bash", "-c", script],
                           capture_output=True, text=True)
        print(r.stdout + r.stderr, end="")
        if res == "rn" and r.returncode != 0:
            locked(lambda st: note(st, f"replace {node}: drbdadm primary failed rc={r.returncode}"))
        sys.exit(r.returncode)


main()

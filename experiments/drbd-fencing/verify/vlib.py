"""Laptop-side helpers for the verifier's scenarios. Machine-specific state (VM addresses) is read from the
spike's state folder outside the repository; nothing here names hosts or addresses."""
import shlex, json, os, random, re, subprocess, threading, time
HERE = os.path.dirname(os.path.abspath(__file__))
AST = os.environ.get("SPIKE_STATE", os.path.expanduser("~/.cache/nextgen-drbd-spike"))
IP = {int(k[2:]): v for k, v in (l.strip().split("=") for l in open(os.path.join(AST, "ips.env")) if l.strip())}
RUNS = os.path.join(HERE, "runs"); os.makedirs(RUNS, exist_ok=True)
DEV = {"rw": "/dev/drbd0", "rn": "/dev/drbd1"}; LV = {"rw": "/dev/vg0/vw", "rn": "/dev/vg0/vn"}
P_START, R_START, SPAN = 0, 30000, 29000

def vm_new(n, cmd, timeout=120):  # a new SSH session (Lima's user-mode forwarder can stall new dials during cuts)
    try:
        r = subprocess.run(["limactl", "shell", "--workdir", "/", f"nextgen-drbd-{n}", "sudo", "bash", "-c", cmd],
                           capture_output=True, text=True, timeout=timeout)
        return r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return "TIMEOUT"

import base64, queue, uuid
class PShell:
    """One long-lived root shell per VM, opened before any cut. Each command runs under `timeout`."""
    def __init__(self, n):
        self.n = n; self.lock = threading.Lock(); self.p = None
    def start(self):
        self.p = subprocess.Popen(["limactl", "shell", "--workdir", "/", f"nextgen-drbd-{self.n}", "sudo", "bash"],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
        self.q = queue.Queue()
        def rd(p=self.p, q=self.q):
            for line in p.stdout: q.put(line)
            q.put(None)
        threading.Thread(target=rd, daemon=True).start()
    def run(self, cmd, timeout):
        with self.lock:
            if self.p is None or self.p.poll() is not None: self.start()
            tok = uuid.uuid4().hex; b = base64.b64encode(cmd.encode()).decode()
            try:
                self.p.stdin.write(f"echo {b} | base64 -d > /tmp/pc-{tok}; timeout -k 2 {int(timeout)} bash /tmp/pc-{tok} < /dev/null 2>&1; rm -f /tmp/pc-{tok}; echo __END_{tok}__\n")
                self.p.stdin.flush()
            except (BrokenPipeError, OSError):
                self.p = None; return "PSHELL-DEAD"
            out = []; end = time.time() + timeout + 10
            while True:
                try: line = self.q.get(timeout=max(0.1, end - time.time()))
                except queue.Empty:
                    self.p.kill(); self.p = None; return "".join(out) + "TIMEOUT"
                if line is None: self.p = None; return "".join(out) + "PSHELL-DEAD"
                if line.startswith(f"__END_{tok}__"): return "".join(out)
                out.append(line)
SH = {n: PShell(n) for n in (1, 2, 3)}
def vm(n, cmd, timeout=120): return SH[n].run(cmd, timeout)

def par(fns):
    out = [None] * len(fns)
    def go(i, f): out[i] = f()
    ts = [threading.Thread(target=go, args=(i, f)) for i, f in enumerate(fns)]
    [t.start() for t in ts]; [t.join() for t in ts]; return out

def vm_all(nodes, cmd, timeout=120): return dict(zip(nodes, par([lambda n=n: vm(n, cmd, timeout) for n in nodes])))

def bg(n, cmd, path):
    f = open(path, "w")
    return subprocess.Popen(["limactl", "shell", "--workdir", "/", f"nextgen-drbd-{n}", "sudo", "bash", "-c", cmd],
                            stdout=f, stderr=subprocess.STDOUT)

def sanitize(text):
    for n, ip in IP.items(): text = text.replace(ip, f"IP{n}")
    return re.sub(r"\b(\d{1,3}\.){3}\d{1,3}\b", "IPx", text)

def drop_rules(a, b):  # iptables commands on node a that cut a<->b
    return f"iptables -A SPIKE -s {IP[b]} -j DROP; iptables -A SPIKE -d {IP[b]} -j DROP"
def undrop_rules(a, b):
    return f"iptables -D SPIKE -s {IP[b]} -j DROP 2>/dev/null; iptables -D SPIKE -d {IP[b]} -j DROP 2>/dev/null"
CUTC = "iptables -A SPIKE -p tcp --dport 8766 -j DROP"; HEALC = "iptables -D SPIKE -p tcp --dport 8766 -j DROP 2>/dev/null"

def cut(a, b): par([lambda: vm(a, drop_rules(a, b)), lambda: vm(b, drop_rules(b, a))])
def heal2(a, b): par([lambda: vm(a, undrop_rules(a, b)), lambda: vm(b, undrop_rules(b, a))])
def heal_all(): vm_all([1, 2, 3], "iptables -F SPIKE")

def sched(n, t, cmd):  # run cmd on node n at epoch t (in-VM clock, NTP-synced)
    vm(n, f"nohup setsid /usr/local/sbin/v-at.py {t:.3f} {shlex.quote(cmd)} >/dev/null 2>&1 < /dev/null &")

def sched_cut(t, a, b): par([lambda: sched(a, t, drop_rules(a, b)), lambda: sched(b, t, drop_rules(b, a))])

def status_json(n, res):
    o = vm(n, f"drbdsetup status --json {res} 2>/dev/null")
    try: return json.loads(o)[0]
    except Exception: return None

def status_text(nodes, res):
    o = par([lambda n=n: f"== node {n}\n" + vm(n, f"timeout 5 drbdadm status {res} 2>&1; echo gi: $(timeout 5 drbdadm get-gi {res} 2>&1 | tr '\\n' ' ')", timeout=25) for n in nodes])
    return "\n".join(o)

class Run:
    def __init__(self, name, res):
        self.res = res; self.nodes = [1, 2, 3] if res == "rw" else [1, 2]
        self.dir = os.path.join(RUNS, name); os.makedirs(self.dir, exist_ok=True)
        self.id = name.replace("/", "_") + "-" + time.strftime("%H%M%S")
        self.t0 = time.time(); self.procs = []; self.steps = open(os.path.join(self.dir, "steps.log"), "a")
        vm_all([1, 2, 3], "rm -f /var/tmp/vstop-* /var/tmp/vnet.log /var/tmp/vhandler.log; true")
        self.log("BEGIN", self.id)
    def log(self, *a):
        s = "%.3f %s" % (time.time(), " ".join(str(x) for x in a)); self.steps.write(s + "\n"); self.steps.flush(); print(s, flush=True)
    def snap(self, label):
        open(os.path.join(self.dir, f"status-{label}.txt"), "w").write(sanitize(status_text(self.nodes if self.res == "rn" else [1, 2, 3], self.res)))
        self.log("SNAP", label)
    def writer(self, n, start, nt=4, pause=None, count=SPAN, sleep=0.004):
        pa = f" {pause[0]:.3f} {pause[1]:.3f}" if pause else ""
        p = bg(n, f"VSLEEP={sleep} /usr/local/sbin/v-writer.py {DEV[self.res]} {self.id} {n} {start} {count} {nt}{pa}", os.path.join(self.dir, f"w{n}.log"))
        self.procs.append(p); self.log("WRITER", n, start); return p
    def promote_loop(self, n, t_from, t_to, extra="", sleep=0.004):
        p = bg(n, f"/usr/local/sbin/v-promote.sh {self.res} {t_from:.3f} {t_to:.3f} {extra}; "
                  f"[ $? = 0 ] && VSLEEP={sleep} exec /usr/local/sbin/v-writer.py {DEV[self.res]} {self.id} {n} {R_START} {SPAN} 4",
               os.path.join(self.dir, f"w{n}.log"))
        self.procs.append(p); self.log("PROMOTE-LOOP", n, "%.3f-%.3f" % (t_from, t_to)); return p
    def stop_writers(self, wait=8):
        vm_all([1, 2, 3], f"touch /var/tmp/vstop-{self.id}")
        end = time.time() + wait
        for p in self.procs:
            try: p.wait(max(0.1, end - time.time()))
            except subprocess.TimeoutExpired: pass
        self.log("WRITERS STOPPED", [p.poll() for p in self.procs])
    def kill_writers(self):
        vm_all([1, 2, 3], f"touch /var/tmp/vstop-{self.id}; pkill -f v-writer.py; pkill -f v-promote.sh; true")
        for p in self.procs:
            try: p.wait(5)
            except subprocess.TimeoutExpired: p.kill()
    def wait_synced(self, timeout=90):
        end = time.time() + timeout
        while time.time() < end:
            s = status_text(self.nodes, self.res)
            if not re.search(r"Inconsistent|Outdated|Consistent|DUnknown|Sync|Connecting|StandAlone|Unconnected|suspended|quorum:no|done:|force-io", s):
                self.log("SYNCED"); return True
            time.sleep(2)
        self.log("NOT SYNCED"); open(os.path.join(self.dir, "not-synced.txt"), "w").write(sanitize(s)); return False
    def collect(self):
        for n in [1, 2, 3]:
            k = vm(n, f"journalctl -k --since @{int(self.t0)} --no-pager -o short-unix | grep -iE 'drbd|quorum'; echo ---net; cat /var/tmp/vnet.log 2>/dev/null; echo ---handler; cat /var/tmp/vhandler.log 2>/dev/null")
            open(os.path.join(self.dir, f"kern-{n}.log"), "w").write(sanitize(k))
        for f in os.listdir(self.dir):
            if f.startswith("w") and f.endswith(".log"):
                p = os.path.join(self.dir, f); t = sanitize(open(p).read()); open(p, "w").write(t)
    def fetch_local_logs(self):  # the writer's own log inside the VM is the record if the SSH stream stalled
        for n in (1, 2):
            t = vm(n, f"cat /var/tmp/vw-{self.id}-{n}.log 2>/dev/null")
            if t.strip(): open(os.path.join(self.dir, f"w{n}-local.log"), "w").write(t)
    def acks(self):
        a = {}
        for n in self.nodes:
            ps = [os.path.join(self.dir, f) for f in (f"w{n}.log", f"w{n}-local.log") if os.path.exists(os.path.join(self.dir, f))]
            if not ps: continue
            d = {}; beg = {}; pro = None; errs = set()
            for l in (l for p in ps for l in open(p)):
                x = l.split()
                if not x: continue
                if x[0] == "B": beg[int(x[1])] = float(x[2])
                elif x[0] == "A": d[int(x[1])] = (beg.get(int(x[1])), float(x[2]))
                elif x[0] == "E": errs.add((x[1], x[2]))
                elif x[0] == "PROMOTED": pro = float(x[1])
            a[n] = {"acks": d, "promoted": pro, "errs": len(errs)}
        return a
    def verify(self, cut_t=None, synced=True):
        a = self.acks(); out = {"run": self.id}
        out["acks"] = {n: len(v["acks"]) for n, v in a.items()}; out["errs"] = {n: v["errs"] for n, v in a.items()}
        found = {}
        for n in (1, 2):
            txt = vm(n, f"/usr/local/sbin/v-read.py {LV[self.res]} {self.id} 0 {R_START + SPAN}", timeout=300)
            found[n] = {int(l.split()[0]): l.split()[1] for l in txt.splitlines() if l and l[0].isdigit()}
        lost = {n: sorted(b for w, v in a.items() for b in v["acks"] if found[n].get(b) != str(w)) for n in (1, 2)}
        out["lost"] = {n: len(v) for n, v in lost.items()}; out["lost_examples"] = {n: v[:8] for n, v in lost.items() if v}
        if cut_t:
            out["acks_after_cut"] = {n: sum(1 for (b0, t) in v["acks"].values() if t > cut_t) for n, v in a.items()}
            out["last_ack_after_cut_s"] = {n: round(max([t for (b0, t) in v["acks"].values() if t > cut_t], default=cut_t) - cut_t, 3) for n, v in a.items()}
        # two writers: an old-primary ack later than the new primary's promotion (or first ack)
        prom = [v["promoted"] or (min(t for _, t in v["acks"].values()) if v["acks"] else None) for n, v in a.items() if n == 2]
        prom = prom[0] if prom else None
        out["promoted_at"] = prom
        out["p_acks_after_promotion"] = sum(1 for (b0, t) in a.get(1, {"acks": {}})["acks"].values() if prom and t > prom) if prom else 0
        sz = vm(1, f"cat /sys/block/drbd{0 if self.res == 'rw' else 1}/size").strip()
        if sz.isdigit():
            out["sha"] = {n: vm(n, f"dd if={LV[self.res]} bs=1M count={int(sz)*512//1048576} iflag=direct status=none | sha256sum").split()[0][:16] for n in (1, 2)}
            out["identical"] = len(set(out["sha"].values())) == 1
        kern = "".join(vm(n, f"journalctl -k --since @{int(self.t0)} --no-pager | grep -ciE 'split-brain'") for n in (1, 2))
        out["split_brain_lines"] = sum(int(x) for x in kern.split() if x.isdigit())
        out["synced"] = synced
        out["unsafe"] = bool(sum(out["lost"].values()) or out["p_acks_after_promotion"] or out["split_brain_lines"] or not out.get("identical", True))
        json.dump(out, open(os.path.join(self.dir, "verify.json"), "w"), indent=1)
        self.log("VERIFY", json.dumps({k: v for k, v in out.items() if k != "lost_examples"}))
        return out

def reset(res, primary=1, ctl_current="1,2"):
    """Heal, stop writers, make every node secondary, adjust, resolve any split brain by discarding node 2, then
    make `primary` the only primary and wait for UpToDate everywhere."""
    nodes = [1, 2, 3] if res == "rw" else [1, 2]
    heal_all(); vm_all([1, 2, 3], "touch /var/tmp/vstop-all; pkill -f v-writer.py; pkill -f v-promote.sh; pkill -f v-at.py; rm -f /etc/v-ask-timeout; pkill -f v-ask; pkill -f curl; timedatectl set-ntp true; true")
    subprocess.run(["python3", os.path.join(HERE, "vctl.py"), "reset", str(primary), ctl_current])
    vm_all(nodes, f"drbdadm resume-io {res} 2>/dev/null; drbdadm secondary {res} 2>/dev/null; drbdadm adjust {res} 2>/dev/null; true")
    for i in range(40):
        s = status_text(nodes, res)
        if "StandAlone" in s and i > 3:
            vm(2, f"drbdadm secondary --force {res}; drbdadm disconnect {res}; drbdadm connect --discard-my-data {res}")
            vm_all([n for n in nodes if n != 2], f"drbdadm connect {res} 2>/dev/null; true")
        if not re.search(r"Connecting|StandAlone|Unconnected|Sync|Inconsistent|Outdated|DUnknown|Consistent", s): break
        time.sleep(2)
    vm(primary, f"drbdadm primary {res}")
    s = status_text(nodes, res)
    ok = f"role:Primary" in s and not re.search(r"Connecting|StandAlone|Sync|Inconsistent|Outdated|DUnknown|suspended|quorum:no", s)
    return ok, s

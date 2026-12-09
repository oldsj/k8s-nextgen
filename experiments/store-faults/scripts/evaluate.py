#!/usr/bin/env python3
"""Apply PLAN.md's pass rules to the saved results.

    python3 -I scripts/evaluate.py            writes results/evaluation.md and results/evaluation.json

Reads each run's summary.json, check.json, events.jsonl, status.csv, the
request log (results/... or the copy kept outside the repository) and the
faultfs per-sync log. Recovery is recomputed here with the threshold the
plan sets: the larger of 50 ms and twice the seed's steady-state p99
(the median of the 6a runs).
"""
import csv
import glob
import re
import gzip
import io
import json
import math
import os
import statistics
import sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "results")
BIG = os.path.expanduser("~/.cache/store-faults-big")


def pct(xs, q):
    if not xs:
        return float("nan")
    s = sorted(xs)
    i = min(len(s) - 1, max(0, math.ceil(q * len(s)) - 1))
    return s[i]


def opengz(rel):
    for base in (ROOT, BIG):
        p = os.path.join(base, rel)
        for c in (p, p + ".gz"):
            if os.path.exists(c):
                if c.endswith(".gz"):
                    return io.TextIOWrapper(gzip.open(c))
                return open(c)
    return None


class Run:
    def __init__(self, d):
        self.dir = d
        self.rel = os.path.relpath(d, ROOT)
        self.id = os.path.basename(d)
        self.size = "1k" if "-1k" in self.id else "homelab"
        rd = lambda n: json.load(open(os.path.join(d, n))) if os.path.exists(os.path.join(d, n)) else {}
        self.summary = rd("summary.json")
        self.check = rd("check.json")
        self.rev = open(os.path.join(d, "REV")).read().strip() if os.path.exists(os.path.join(d, "REV")) else "?"
        self.events = []
        if os.path.exists(os.path.join(d, "events.jsonl")):
            for line in open(os.path.join(d, "events.jsonl")):
                try:
                    self.events.append(json.loads(line))
                except ValueError:
                    pass
        # The member's own start lines: the database check (f285bcb on) and the time to lead.
        self.checks, self.leads, self.rebuilt = [], [], []
        mo = os.path.join(d, "member.out")
        if os.path.exists(mo):
            for line in open(mo, errors="replace"):
                m = re.search(r"start check (\w+) took ([\d.]+) s; (?:last stop \"(?:[^\"\\\\]|\\\\.)*\"; )?damage \"(.*)\"", line)
                if m:
                    self.checks.append((m.group(1), float(m.group(2)), m.group(3)))
                m = re.search(r"leads at term \d+ after ([\d.]+) s;.*rebuilt from (\d+)", line)
                if m:
                    self.leads.append(float(m.group(1)))
                    self.rebuilt.append(int(m.group(2)))
        self.variant = self.id.split("@", 1)[1] if "@" in self.id else self.rev
        self.load_unix = next((e["unix_ms"] for e in self.events if e["event"] == "load_begin"), 0)
        self.recs = []
        f = opengz(os.path.join(self.rel, "reqlog.csv"))
        if f:
            lines = [l for l in f if not l.startswith("#")]
            for r in csv.DictReader(lines):
                r["intended"] = float(r["intended_ms"])
                r["replied"] = float(r["replied_ms"])
                r["lat"] = r["replied"] - r["intended"] if r["replied"] >= 0 else None
                self.recs.append(r)
        self.recs.sort(key=lambda r: r["intended"])
        self.dur = max((r["intended"] for r in self.recs), default=0) / 1000

    def ev(self, kind):
        return [e for e in self.events if e["event"] == kind]

    def lat(self, a=None, b=None, actor=None):
        out = []
        for r in self.recs:
            if r["lat"] is None:
                continue
            if actor and r["actor"] != actor:
                continue
            t = r["intended"] / 1000
            if a is not None and t < a:
                continue
            if b is not None and t >= b:
                continue
            out.append(r["lat"])
        return out

    def recovery(self, end, thr, skip_slow=False, limit=None):
        """First T >= end (1 s steps) meeting the plan's three conditions; T - end.
        skip_slow (the replacement rule, beside the original): a 10 s window that holds a sync
        over thr/2 drawn from the distribution does not count against recovery, because at 12
        decisions a second a window's p99 is nearly its maximum, so one tail sync decides it."""
        recs = self.recs
        slow = []
        if skip_slow:
            if not hasattr(self, "_sl"):
                self._sl = self.synclog()
            slow = [t for t, _, ms in self._sl if ms > thr / 2]
        applied_after = sorted(r["intended"] for r in recs if r["outcome"] == "applied")
        T = math.ceil(end)
        stop = min(self.dur, limit) if limit else self.dur
        while T <= stop:
            if not any(x >= T * 1000 for x in applied_after[-1:]):
                return None
            ok = True
            for r in recs:
                if r["intended"] >= T * 1000:
                    break
                if r["replied"] < 0 or r["replied"] > T * 1000:
                    ok = False
                    break
            if ok:
                for k in range(6):
                    a, b = T + 10 * k, T + 10 * k + 10
                    if a >= stop:
                        break
                    b = min(b, stop)
                    l = self.lat(a, b)
                    if skip_slow and any(a - 1 <= x < b for x in slow):
                        continue
                    if l and pct(l, 0.99) > thr:
                        ok = False
                        break
            if ok:
                return T - end
            T += 1
        return None

    def synclog(self):
        f = opengz(os.path.join(self.rel, "synclog.tsv"))
        out = []
        if not f:
            return out
        t0 = 0
        for line in f:
            if line.startswith("# t0_unix_ms="):
                t0 = float(line.split("=")[1].split()[0])
                continue
            p = line.rstrip("\n").split("\t")
            if line.startswith("#") or len(p) < 7 or p[1] not in ("fsync", "fdatasync", "dir"):
                continue
            out.append(((t0 + float(p[0]) - self.load_unix) / 1000, p[2], float(p[6])))
        return out

    def status_max(self, col):
        p = os.path.join(self.dir, "status.csv")
        if not os.path.exists(p):
            return None
        m = None
        for r in csv.DictReader(open(p)):
            try:
                v = float(r[col])
            except (ValueError, KeyError, TypeError):
                continue
            m = v if m is None else max(m, v)
        return m

    def restarts(self):
        return [e["t"] for e in self.ev("member_start") if e.get("n", 1) > 1]

    def unexpected(self):
        return len(self.ev("member_exit_unexpected"))

    def exits(self):
        return self.ev("member_exit")


def runs(pattern):
    return [Run(d) for d in sorted(glob.glob(os.path.join(ROOT, pattern))) if os.path.isdir(d)]


def fmt(x, n=1):
    if x is None or (isinstance(x, float) and math.isnan(x)):
        return "-"
    return f"{x:.{n}f}"


OUT = {"rules": [], "runs": {}}
MD = []


def rule(scen, rid, desc, ok, detail, scored=True):
    OUT["rules"].append({"scenario": scen, "rule": rid, "pass": ok, "detail": detail, "scored": scored})


def C(r, lost=False):
    c = r.check
    if not c:
        return False, "no check report"
    return bool(c.get("Pass")), "; ".join(c.get("Problems") or []) or "ok"


def main():
    # Steady state from 6a (the median of its runs' p99 without the injected syncs).
    steady = {}
    for size in ("homelab", "1k"):
        p = [r.summary.get("AllExcl", {}).get("P99") for r in runs(f"s6/6a-{size}-*") if r.summary]
        p = [x for x in p if x]
        steady[size] = statistics.median(p) if p else None
    thr = {s: max(50.0, 2 * (steady[s] or 0)) for s in steady}
    OUT["steady_p99"] = steady
    OUT["thr"] = thr
    OUT["check_cost"] = {}
    OUT["s5_classes"] = {}

    # ---- C rules everywhere
    for r in runs("s*/*"):
        if r.id.startswith("t-"):
            continue
        lost = r.id.startswith("5")
        ok, why = C(r, lost)
        c = r.check
        OUT["runs"][r.rel] = {
            "rev": r.rev, "check_pass": ok, "problems": why,
            "acked": c.get("Acked"), "acked_lost": c.get("AckedLost"), "unknown": c.get("Unknown"),
            "failed": c.get("Failed"), "twice": c.get("HistoryTwice"), "rebuild_equal": c.get("RebuildEqual"),
            "replay_equal": c.get("ReplayEqual"), "integrity": c.get("Integrity"),
            "p50": r.summary.get("All", {}).get("P50"), "p99": r.summary.get("All", {}).get("P99"),
            "p99_excl": r.summary.get("AllExcl", {}).get("P99"), "max": r.summary.get("All", {}).get("Max"),
            "blackout_ms": r.summary.get("BlackoutMs"), "starts": r.summary.get("MemberStarts"),
            "unexpected_exits": r.unexpected(), "exit_tails": r.summary.get("ExitTails"),
        }

    # ---- scenario 1
    for r in runs("s1/*"):
        t = thr[r.size]
        sub = r.id[:2]
        stall_end = None
        for e in r.events:
            pass
        faults = r.summary.get("Faults") or []
        stalls = [f for f in faults if f["Kind"].startswith("stall")]
        stall_end = stalls[0]["End"] if stalls else None
        if sub in ("1a", "1b", "1c", "1d"):
            rule("1", "1.1 " + r.id, "member does not exit", r.unexpected() == 0,
                 f"unexpected exits {r.unexpected()}; {r.summary.get('ExitTails')}")
            s = r.summary
            rule("1", "1.2 " + r.id, "every decision replied, none failed", s.get("Failed") == 0 and s.get("Unknown") == 0,
                 f"failed {s.get('Failed')}, unknown {s.get('Unknown')}")
            mx = s.get("All", {}).get("Max")
            rule("1", "1.3 " + r.id, "slowest <= 22 s", mx is not None and mx <= 22000, f"max {fmt(mx)} ms")
            rec = r.recovery(stall_end, t) if stall_end else None
            rule("1", "1.4 " + r.id, "recovered within 10 s of the stall's end", rec is not None and rec <= 10,
                 f"stall ends at {fmt(stall_end)} s; recovery {fmt(rec, 0)} s (threshold {fmt(t)} ms); blackout {fmt(s.get('BlackoutMs'))} ms")
            rec2 = r.recovery(stall_end, t, True) if stall_end else None
            rule("1", "1.4' " + r.id + " (replacement)", "recovered within 10 s, windows with a tail sync not counted", rec2 is not None and rec2 <= 10, f"recovery {fmt(rec2, 0)} s", False)
        if sub == "1e":
            serv = [e["t"] for e in r.ev("member_serving")]
            after = [x for x in serv if stall_end and x >= stall_end - 25]
            first = None
            if stall_end:
                later = [x for x in serv if x > stall_end - 20]
                first = (later[0] - stall_end) if later else None
            ok = first is not None and first <= 10 and r.unexpected() <= 1 and (r.check.get("AckedLost") == 0)
            rule("1", "1.5 " + r.id, "serves within 10 s of the stall's end, <= 1 supervisor restart, nothing lost", ok,
                 f"stall ends {fmt(stall_end)} s; serving {fmt(first)} s after it; supervisor restarts {r.unexpected()}; lost {r.check.get('AckedLost')}; exits {r.summary.get('ExitTails')}")
        if sub == "1f":
            slows = [f for f in faults if f["Kind"].startswith("slow")]
            worst_ok, rec_ok, det = True, True, []
            for f in slows:
                L = float(f["Kind"].split()[1])
                a = f["End"] - L / 1000
                l = r.lat(a - 1, f["End"] + 5)
                m = max(l) if l else None
                base = pct(r.lat(a - 30, a - 1), 0.5)
                ok = m is not None and m <= L + 100 + 0  # its length plus 100 ms
                starts = sorted(g["End"] - float(g["Kind"].split()[1]) / 1000 for g in slows)
                nx = next((x for x in starts if x > f["End"]), None)  # judged up to the next slow sync
                rec = r.recovery(f["End"], t, limit=nx)
                rec2 = r.recovery(f["End"], t, True, nx)
                rec2_ok = locals().get("rec2_ok", True) and rec2 is not None and rec2 <= 2
                worst_ok &= ok
                rec_ok &= rec is not None and rec <= 2
                det.append(f"{int(L)} ms at {fmt(a,0)} s: max {fmt(m,0)} ms, recovery {fmt(rec,0)} s")
            rule("1", "1.6a " + r.id, "each slow sync delays decisions by <= its length + 100 ms", worst_ok, "; ".join(det))
            rule("1", "1.6b " + r.id, "recovery after each slow sync within 2 s", rec_ok, "; ".join(det))
            rule("1", "1.6b' " + r.id + " (replacement)", "the same, windows with a tail sync not counted", rec2_ok, "", False)
            p = r.summary.get("AllExcl", {}).get("P99")
            rule("1", "1.6c " + r.id, "p99 without the 5 s after each <= 50 ms", p is not None and p <= 50, f"p99 excl {fmt(p)} ms")

    # ---- scenario 2
    for r in runs("s2/*"):
        t = thr[r.size]
        se = r.ev("steal_end")
        sb = r.ev("steal_begin")
        a = sb[0]["t"] if sb else 120
        b = se[-1]["t"] if se else 1020
        if r.id.startswith("2c"):
            a, b = 120, 1020
        tag = "" if r.id.startswith("2a") else " (recorded)"
        scored = r.id.startswith("2a")
        rule("2", "2.1 " + r.id + tag, "member does not exit", r.unexpected() == 0, f"unexpected {r.unexpected()}", scored)
        l = r.lat(a, b)
        p = pct(l, 0.99)
        rule("2", "2.2 " + r.id + tag, "p99 over the steal <= 200 ms", p <= 200, f"p99 {fmt(p)} ms, p50 {fmt(pct(l,.5))} ms, n {len(l)}; steal ratio achieved {fmt(se[-1].get('ratio') if se else None, 3)}", scored)
        mx = max(r.lat()) if r.lat() else None
        rule("2", "2.3 " + r.id + tag, "no decision over 2 s", mx is not None and mx <= 2000, f"max {fmt(mx)} ms", scored)
        k = r.summary.get("MinKeepUp60")
        rule("2", "2.4 " + r.id + tag, "replies >= 99% of offered in every 60 s window", k is not None and k >= 0.99, f"min ratio {fmt(k,3)}", scored)
        rec = r.recovery(b, t)
        rule("2", "2.5 " + r.id + tag, "recovered within 10 s after the last SIGCONT", rec is not None and rec <= 10, f"steal ends {fmt(b)} s, recovery {fmt(rec,0)} s", scored)
        rec2 = r.recovery(b, t, True)
        rule("2", "2.5' " + r.id + " (replacement)", "recovered within 10 s, windows with a tail sync not counted", rec2 is not None and rec2 <= 10, f"recovery {fmt(rec2,0)} s", False)

    # ---- scenario 3
    for r in runs("s3/*"):
        t1 = 10 if r.size == "homelab" else 30
        t = thr[r.size]
        cuts = len(r.ev("power_back"))
        restarts = r.restarts()
        failed = r.ev("member_start_failed") + r.ev("first_start_failed")
        crash = r.id.startswith("3a")
        unexpected = r.unexpected() - (1 if crash else 0)
        ok = cuts > 0 and len(restarts) >= cuts and not failed and unexpected <= 0
        rule("3", "3.1 " + r.id, "member starts without help after every cut", ok,
             f"cuts {cuts}, restarts {len(restarts)}, failed starts {len(failed)}, other exits {unexpected}; {r.summary.get('ExitTails') if not ok else ''}")
        okc, why = C(r)
        unk = r.check.get("Unknown")
        rule("3", "3.2 " + r.id, "checker passes; every unknown request resolved", okc and unk == 0, f"{why}; unknown at end {unk}; acked {r.check.get('Acked')}")
        if r.id.startswith("3f"):
            continue
        # Several cuts in one run: each restart's recovery is judged only up to the next
        # fault (its 5 s burst before the next cut), as if the run ended there.
        cutt = sorted(e["t"] for e in r.ev("cut"))
        nxt = lambda x: next((c - 5 for c in cutt if c > x), None)
        recs = [r.recovery(x, t, limit=nxt(x)) for x in restarts]
        ok3 = recs and all(x is not None and x <= t1 for x in recs)
        recs2 = [r.recovery(x, t, True, nxt(x)) for x in restarts]
        ok3b = recs2 and all(x is not None and x <= t1 for x in recs2)
        rule("3", "3.3' " + r.id + " (replacement)", f"recovered within {t1} s, windows with a tail sync over {fmt(t/2)} ms not counted", bool(ok3b),
             "recovery " + ", ".join(fmt(x, 0) for x in recs2) + " s", False)
        chk = ", ".join(f"{m} {fmt(x, 2)}" for m, x, _ in r.checks) or "none"
        rule("3", "3.3 " + r.id, f"recovered within {t1} s of process start", bool(ok3),
             "recovery " + ", ".join(fmt(x, 0) for x in recs) + f" s; open to leading {', '.join(fmt(x, 2) for x in r.leads)} s; start checks {chk} s")
        g = OUT["check_cost"].setdefault(f"{r.id.split('@')[0].rsplit('-', 1)[0] if r.id[:2] in ('3b','3c','3d') else r.id[:2]} {r.size} {r.variant}", {"runs": 0, "pass33": 0, "recs": [], "leads": [], "checks": []})
        g["runs"] += 1
        g["pass33"] += bool(ok3)
        g["recs"] += [x for x in recs if x is not None]
        g["leads"] += r.leads
        g["checks"] += [x for _, x, _ in r.checks]

    # ---- scenario 4
    for r in runs("s4/4a*"):
        t = thr[r.size]
        ra, rb = (60, 360) if r.id.startswith("4a5") else (180, 780)
        pre = pct(r.lat(0, ra, "base"), 0.99)
        dur = pct(r.lat(ra, rb, "base"), 0.99)
        lim = max(50, 1.5 * pre)
        rule("4", "4.1 " + r.id, "baseline p99 during the runaway <= max(50, 1.5 x before)", dur <= lim, f"before {fmt(pre)} ms, during {fmt(dur)} ms, limit {fmt(lim)} ms")
        try:
            b = json.load(open(os.path.join(r.dir, "dbstat-before.json")))
            a = json.load(open(os.path.join(r.dir, "dbstat-after.json")))
            grow = {k: (a.get(k, 0) - b.get(k, 0)) / max(1, b.get(k, 0)) for k in a if not k.startswith("_") and k not in ("history", "sqlite_autoindex_history_1")}
            nonreq = {k: v for k, v in grow.items() if not k.startswith("requests") and not k.startswith("sqlite_autoindex_requests")}
            hist_rows = a.get("_history_rows", 0) - b.get("_history_rows", 0)
            hb = (a.get("history", 0) - b.get("history", 0)) / max(1, hist_rows)
            ok = all(v <= 0.10 for v in nonreq.values()) and hb <= 2048
            rule("4", "4.2 " + r.id, "non-history growth <= 10%; history <= 2 KB per decision", ok,
                 f"growth {json.dumps({k: round(v, 3) for k, v in grow.items()})}; requests bytes after {a.get('requests')}; history {hb:.0f} B per decision over {hist_rows} rows")
        except (OSError, ValueError) as e:
            rule("4", "4.2 " + r.id, "dbstat", False, f"no dbstat: {e}")
        wp = r.status_max("wal_peak")
        mb = wp * 4120 / 2**20 if wp else None
        rule("4", "4.3 " + r.id, "WAL peak <= 64 MiB + one step", mb is not None and mb <= 65, f"peak {fmt(wp,0)} frames, {fmt(mb)} MiB")
        rec = r.recovery(rb, t)
        rule("4", "4.4 " + r.id, "recovered within 10 s after the runaway stops", rec is not None and rec <= 10, f"recovery {fmt(rec,0)} s")
        rec2 = r.recovery(rb, t, True)
        rule("4", "4.4' " + r.id + " (replacement)", "recovered within 10 s, windows with a tail sync not counted", rec2 is not None and rec2 <= 10, f"recovery {fmt(rec2,0)} s", False)
    for r in runs("s4/4b-*"):
        steps = r.ev("ramp_step")
        passing = [e["rate"] for e in steps if e["p99_ms"] <= 200 and e["ratio"] >= 0.95]
        cap = max(passing) if passing else None
        det = "; ".join(f"{e['rate']:.0f}/s p99 {e['p99_ms']:.0f} ms ratio {e['ratio']:.3f}" for e in steps)
        scored = r.size == "homelab"
        rule("4", "4.5 " + r.id + ("" if scored else " (recorded)"), "capacity >= 148 a second", cap is not None and cap >= 148, f"capacity {fmt(cap,0)}/s; {det}", scored)

    # ---- scenario 5
    for r in runs("s5/*"):
        c = r.check
        started = len(r.ev("power_back")) > 0 and len([e for e in r.ev("member_serving")]) >= 2
        whole = bool(c.get("Pass")) and c.get("Prefix") and not c.get("HistoryTwice") and c.get("RebuildEqual") and c.get("Integrity") == "ok"
        tail = r.summary.get("ExitTails")
        if r.id.startswith("5a"):
            rule("5", "5.1 " + r.id, "starts and serves a whole earlier state", started and whole,
                 f"started {started}; {C(r)[1]}; acked lost {c.get('AckedLost')}, indexes reused {c.get('ObsIndexReused')}, terms reused {c.get('TermsReused')}")
        else:
            names = ("malformed", "corrupt", "refus", "storage fault", "integrity", "mismatch", "damaged")
            refused = not started and any(any(n in (x or "").lower() for n in names) for x in (tail or []))
            dmg = [x for _, _, x in r.checks if x]
            if started and whole:
                cls = ("rebuilt after the start check found damage" if dmg else
                       "rebuilt at start (database behind the snapshot, or the last stop not clean)" if any(r.rebuilt[1:]) else "whole earlier state")
            elif refused:
                cls = "refused, naming the damage"
            elif not c:
                cls = "no check report"
            elif c.get("Integrity") != "ok":
                cls = "served damaged pages (integrity check fails)"
            else:
                cls = "served a stale state (pages valid; database disagrees with the log)"
            w = r.id.split("-")[1]
            OUT["s5_classes"].setdefault(f"{r.variant} W={w}", {}).setdefault(cls, []).append(r.id.split("@")[0])
            rule("5", "5.2 " + r.id, "a whole earlier state, or a refusal naming the damage", (started and whole) or refused,
                 f"{cls}; start check damage {dmg[:1]}; started {started}; refused {refused}: {(tail or [''])[-1][-160:] if refused else ''}; {C(r)[1]}; acked lost {c.get('AckedLost')}, indexes reused {c.get('ObsIndexReused')}, terms reused {c.get('TermsReused')}; db-not-in-log {c.get('DBNotInLog')}, history-without-instance {c.get('HistoryWithoutInst')}")

    # ---- scenario 6
    for size in ("homelab", "1k"):
        rs = runs(f"s6/6a-{size}-*")
        ps = [r.summary.get("AllExcl", {}).get("P99") for r in rs if r.summary]
        if ps:
            m = statistics.median(ps)
            verdict = m <= 50
            rule("6", f"6.1 6a-{size}", "median p99 without injected syncs <= 50 ms (fail over 200)", verdict,
                 f"median {fmt(m)} ms; runs {', '.join(fmt(p) for p in ps)} ms; {'marginal' if 50 < m <= 200 else ''}")
    for r in runs("s6/6b-*") + runs("s6/6d-*") + runs("s6/6e-*"):
        p = r.summary.get("AllExcl", {}).get("P99")
        rule("6", "6.1 " + r.id + " (recorded)", "p99 without injected syncs <= 50 ms", p is not None and p <= 50, f"p99 excl {fmt(p)} ms, p99.9 {fmt(r.summary.get('All',{}).get('P999'))}, max {fmt(r.summary.get('All',{}).get('Max'))}, rev {r.rev}", False)
    for r in runs("s6/6c-*"):
        t = thr[r.size]
        sl = r.synclog()
        if r.id == "6c-phases":
            ph = [("trim", 120, 420), ("dumps", 540, 600), ("qd32", 720, 840)]
        else:
            ph = [("qd32+neighbour", 60, 240)]
        for name, a, b in ph:
            sp = pct([x[2] for x in sl if a <= x[0] < b and x[1] != "dir"], 0.99)
            dp = pct(r.lat(a, b), 0.99)
            rec = r.recovery(b, t)
            ok = dp <= 2 * sp + 10 and rec is not None and rec <= 10
            rule("6", f"6.2 {r.id} {name}", "decision p99 <= 2 x sync p99 + 10 ms; recovered within 10 s", ok,
                 f"decision p99 {fmt(dp)} ms, sync p99 {fmt(sp)} ms, limit {fmt(2*sp+10)} ms; recovery {fmt(rec,0)} s")

    json.dump(OUT, open(os.path.join(ROOT, "evaluation.json"), "w"), indent=1, default=str)
    md = ["# Evaluation (generated by scripts/evaluate.py)", "",
          f"Steady-state p99 (6a median): {json.dumps(steady)}; recovery thresholds: {json.dumps(thr)}", "",
          "| Rule | Scored | Pass | Detail |", "|---|---|---|---|"]
    for x in OUT["rules"]:
        md.append(f"| {x['rule']} | {'yes' if x['scored'] else 'no'} | {'pass' if x['pass'] else 'FAIL'} | {str(x['detail']).replace('|', '/')} |")
    md += ["", "## Scenario 3: what the start check costs", "",
           "Group: sub-scenario, size, commit and check. Times in seconds.", "",
           "| Group | Runs | 3.3 pass | Recovery median | Recovery max | Open to leading median | max | Check median | Check max |",
           "|---|---|---|---|---|---|---|---|---|"]
    for k, g in sorted(OUT["check_cost"].items()):
        md.append(f"| {k} | {g['runs']} | {g['pass33']} | {fmt(statistics.median(g['recs']) if g['recs'] else None, 0)} | {fmt(max(g['recs']) if g['recs'] else None, 0)} | {fmt(statistics.median(g['leads']) if g['leads'] else None, 2)} | {fmt(max(g['leads']) if g['leads'] else None, 2)} | {fmt(statistics.median(g['checks']) if g['checks'] else None, 2)} | {fmt(max(g['checks']) if g['checks'] else None, 2)} |")
    md += ["", "## Scenario 5b: outcomes by commit and window", "", "| Commit, window | Outcome | Runs |", "|---|---|---|"]
    for k, g in sorted(OUT["s5_classes"].items()):
        for cls, ids in sorted(g.items()):
            md.append(f"| {k} | {cls} | {len(ids)}: {' '.join(ids)} |")
    md += ["", "## C rules per run", "", "| Run | Rev | C | Acked | Lost | Unknown | p50 | p99 | p99 excl | Max | Blackout ms | Problems |", "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for k, v in sorted(OUT["runs"].items()):
        md.append(f"| {k} | {v['rev']} | {'pass' if v['check_pass'] else 'FAIL'} | {v['acked']} | {v['acked_lost']} | {v['unknown']} | {fmt(v['p50'])} | {fmt(v['p99'])} | {fmt(v['p99_excl'])} | {fmt(v['max'])} | {fmt(v['blackout_ms'],0)} | {str(v['problems'])[:160].replace('|','/')} |")
    open(os.path.join(ROOT, "evaluation.md"), "w").write("\n".join(md) + "\n")
    fails = [x for x in OUT["rules"] if x["scored"] and not x["pass"]]
    print(f"{len(OUT['rules'])} rules, {len(fails)} scored failures")
    for x in fails:
        print("FAIL", x["rule"], x["detail"][:200])


if __name__ == "__main__":
    main()

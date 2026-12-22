"""The report of scripts/measure.sh, from its files alone (plans/home-cluster.md, "Build log:
measuring an install"; plans/one-application.md, slice M). Standard library only; run with
python3 -I.

    python3 -I scripts/measure_report.py --out DIR [--since T] [--until T] [--tsv] [--idle-guard S]
                                         [--around S]
    python3 -I scripts/measure_report.py --out DIR --states [--settle S] [--tsv]
    python3 -I scripts/measure_report.py --out DIR --check-sample first|last

Availability, per label, from probe.tsv: requests, the share ok, each outage (from the first
failed request to the first ok one after it) with its start and length, and the longest. A
gap is two heartbeats further apart than 1.5 times the probe's interval plus 2 s: nothing was
measured then (the prober was stopped, or the laptop slept). A gap is not an outage; an outage
that spans a gap says so.

Resources, per component, from sample.tsv: the median memory over idle samples and the largest
over all, for each of RSS, PSS (pages shared between processes counted once, as shares) and
the cgroup's own figure; CPU as a share of one core between two samples of the same process or
execution (same identity), the median over idle intervals and the largest over all; the
machine's memory left and its CPU busy, as a share of all its cores. Idle: no intervention note
in the interval, nor in the guard (default 900 s) before its start; a sample is idle when no
note falls in the guard before it. Disk per item: the first and last values and the growth per
day between them; a backup's snapshots, the largest room they took. Reboots: the boot id
changes. Releases: a server's, agent's or gateway's executable hash changes; restarts: its pid
or start time changes. Around each note, for --around seconds (600) after it: the machine's
least memory left and each component's largest memory.

--states: one table across the states that scripts/measure-app.sh marks with the notes
"state NAME begin" and "state NAME end". In each state: memory, the median over the samples
after its first --settle seconds (600; all of them, marked ~, when there are none after) and
the largest over all; CPU, the mean share of one core after the settle and the largest share
between two samples; disk at the state's last sample; the machine's memory left (median and
smallest) and CPU busy; for each probed label, the seconds not answered in the state; and in
the state "backup", each backup run the agent's journal reported (app-backup.tsv), with the
largest memory of the agent and of restic and the largest room the snapshots took.

--check-sample: the figures slice M's step M.1 asks of one sample (the first or last that is
not light, among those with an instance running when there are any), each by name, and every
one that is missing, empty or "-". Exit 0 when none is.

A sample.tsv written before PSS, restic, the machine's CPU and the snapshots were added reads
the same: a figure a sample does not have is left out of its line.
"""

import argparse
import datetime as dt
import os
import re
import statistics
import sys


def parse_time(s):
    s = s.strip()
    if s.endswith("Z"):
        s = s[:-1]
    t = dt.datetime.fromisoformat(s)
    if t.tzinfo is None:
        t = t.replace(tzinfo=dt.timezone.utc)
    return t.timestamp()


def fmt_time(ts):
    return dt.datetime.fromtimestamp(ts, dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")


def fmt_len(s):
    s = int(round(s))
    if s < 120:
        return f"{s} s"
    if s < 7200:
        return f"{s // 60} min {s % 60} s"
    return f"{s // 3600} h {(s % 3600) // 60} min"


def mib(b):
    return f"{b / 1048576:.1f} MiB"


def size(b):
    a = abs(b)
    if a >= 1 << 30:
        return f"{b / (1 << 30):.2f} GiB"
    if a >= 1 << 20:
        return f"{b / (1 << 20):.1f} MiB"
    if a >= 1 << 10:
        return f"{b / (1 << 10):.1f} KiB"
    return f"{b} B"


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return None


def read_tsv(path, ncol):
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) < ncol:
                continue
            try:
                p[0] = parse_time(p[0])
            except ValueError:
                continue
            rows.append(p)
    return rows


MEM_FIGURES = (("rss_b", "rss"), ("pss_b", "pss"), ("cg_mem_b", "cgroup"))
CPU_FIGURES = (("cpu_usec", "cpu"), ("cg_cpu_usec", "cgroup cpu"))
COMPONENTS = ("server", "agent", "gateway", "supervisors", "restic")


def is_component(c):
    return c in COMPONENTS or c.startswith(("server-", "agent-", "gateway-", "inst:"))


def outages_of(rs):
    """The outages of one label's requests, sorted by time: (start, end, first status, still)."""
    outages = []
    start = None
    for r in rs:
        if r[4] != "ok" and start is None:
            start = r
        elif r[4] == "ok" and start is not None:
            outages.append((start[0], r[0], start[2], False))
            start = None
    if start is not None:
        outages.append((start[0], rs[-1][0], start[2], True))
    return outages


def cpu_shares(by_time, times, c, figure):
    """(t0, t1, share %) between consecutive samples of the same identity."""
    out = []
    prev = None
    for t in times:
        d = by_time[t].get(c)
        if not d or num(d.get(figure)) is None:
            prev = None
            continue
        cur = (t, d.get("ident"), num(d.get(figure)))
        if prev and prev[1] == cur[1] and cur[2] >= prev[2] and cur[0] > prev[0]:
            out.append((prev[0], cur[0], 100.0 * (cur[2] - prev[2]) / ((cur[0] - prev[0]) * 1e6),
                        cur[2] - prev[2]))
        prev = cur
    return out


def machine_busy(by_time, times):
    """(t0, t1, busy % of all cores, busy usec, total usec) between samples of one boot."""
    out = []
    prev = None
    for t in times:
        m = by_time[t].get("machine", {})
        b, tot, boot = num(m.get("cpu_busy_usec")), num(m.get("cpu_total_usec")), m.get("boot_id")
        if b is None or tot is None:
            prev = None
            continue
        if prev and prev[3] == boot and tot > prev[2]:
            out.append((prev[0], t, 100.0 * (b - prev[1]) / (tot - prev[2]), b - prev[1], tot - prev[2]))
        prev = (t, b, tot, boot)
    return out


def load(a):
    lo = parse_time(a.since) if a.since else float("-inf")
    hi = parse_time(a.until) if a.until else float("inf")

    def inwin(rows):
        return [r for r in rows if lo <= r[0] <= hi]

    probes = inwin(read_tsv(os.path.join(a.out, "probe.tsv"), 5))
    samples = inwin(read_tsv(os.path.join(a.out, "sample.tsv"), 4))
    notes = inwin(read_tsv(os.path.join(a.out, "interventions.tsv"), 2))
    notes.sort(key=lambda r: r[0])
    by_time = {}
    for t, comp, figure, value in ((r[0], r[1], r[2], r[3]) for r in samples):
        by_time.setdefault(t, {}).setdefault(comp, {})[figure] = value
    return probes, samples, notes, by_time, sorted(by_time)


# ---- the report -----------------------------------------------------------------------------

def report(a):
    probes, samples, notes, by_time, times = load(a)
    note_times = [n[0] for n in notes]
    out = []  # (section, key, figure, value)
    text = []

    def fig(section, key, figure, value):
        out.append((section, key, figure, str(value)))

    def quiet(t0, t1):
        """No note in [t0 - guard, t1]."""
        return not any(t0 - a.idle_guard <= n <= t1 for n in note_times)

    # ---- availability ----
    beats = [r for r in probes if r[1] == "-" and r[2] == "heartbeat"]
    reqs = [r for r in probes if r[1] != "-"]
    gaps = []
    for p, q in zip(beats, beats[1:]):
        try:
            every = float(p[3])
        except ValueError:
            every = 10.0
        if q[0] - p[0] > 1.5 * every + 2:
            gaps.append((p[0], q[0]))
    text.append("AVAILABILITY")
    if beats:
        text.append(f"  probed {fmt_time(beats[0][0])} to {fmt_time(beats[-1][0])} "
                    f"({fmt_len(beats[-1][0] - beats[0][0])}), {len(beats)} rounds")
    else:
        text.append("  no probe rounds in the window")
    labels = sorted({r[1] for r in reqs})
    for lab in labels:
        rs = sorted((r for r in reqs if r[1] == lab), key=lambda r: r[0])
        ok = sum(1 for r in rs if r[4] == "ok")
        outages = outages_of(rs)
        share = 100.0 * ok / len(rs) if rs else 0.0
        text.append(f"  {lab}: {len(rs)} requests, {ok} ok ({share:.2f}%), {len(outages)} outage(s)")
        fig("availability", lab, "requests", len(rs))
        fig("availability", lab, "ok", ok)
        fig("availability", lab, "ok_share_pct", f"{share:.3f}")
        longest = 0.0
        for o0, o1, first, still in outages:
            ln = o1 - o0
            longest = max(longest, ln)
            spans = [g for g in gaps if g[0] < o1 and g[1] > o0]
            extra = ""
            if spans:
                extra = f", spans a gap of {fmt_len(sum(g[1] - g[0] for g in spans))} with no samples"
            if still:
                text.append(f"    from {fmt_time(o0)}: still failing at the last request "
                            f"({fmt_len(ln)} so far, first failure {first}{extra})")
            else:
                text.append(f"    {fmt_time(o0)}  {fmt_len(ln)}  (first failure {first}{extra})")
            fig("outage", lab, fmt_time(o0), f"{ln:.0f}")
        if outages:
            text.append(f"    longest: {fmt_len(longest)}")
        fig("availability", lab, "longest_outage_s", f"{longest:.0f}")
    if gaps:
        text.append(f"  gaps with no samples (not outages): {len(gaps)}")
        for g0, g1 in gaps:
            text.append(f"    {fmt_time(g0)}  {fmt_len(g1 - g0)}")
            fig("probe_gap", "-", fmt_time(g0), f"{g1 - g0:.0f}")
    else:
        text.append("  gaps with no samples: none")

    # ---- samples ----
    text.append("")
    text.append("RESOURCES")
    if not times:
        text.append("  no samples in the window")
    else:
        nlight = sum(1 for t in times if by_time[t].get("sample", {}).get("light") == "1")
        text.append(f"  sampled {fmt_time(times[0])} to {fmt_time(times[-1])}, {len(times)} samples, "
                    f"access {sorted({by_time[t].get('sample', {}).get('access', '?') for t in times})}"
                    + (f", {nlight} of them light (after a note: no du, index or hash)" if nlight else ""))
        errs = [t for t in times if "error" in by_time[t].get("sample", {})]
        if errs:
            text.append(f"  samples that failed: {len(errs)}, the first at {fmt_time(errs[0])}: "
                        f"{by_time[errs[0]]['sample']['error']}")
        sgaps = []
        for p, q in zip(times, times[1:]):
            # The interval the sampler meant: the larger of the two samples' own, since a dense
            # sample (every 10 s) can be followed by a sparse one and the other way round.
            every = max(num(by_time[p].get("sample", {}).get("every_s", "300")) or 300.0,
                        num(by_time[q].get("sample", {}).get("every_s", "300")) or 300.0)
            if q - p > 1.5 * every + 30:
                sgaps.append((p, q))
        for g0, g1 in sgaps:
            text.append(f"  sampler gap: {fmt_time(g0)}  {fmt_len(g1 - g0)}")
            fig("sample_gap", "-", fmt_time(g0), f"{g1 - g0:.0f}")
        unread = sorted({r[3] for r in samples if r[1] == "sample" and r[2] == "unreadable"})
        for u in unread:
            text.append(f"  not read: {u}")

        comps = sorted({c for t in times for c in by_time[t] if is_component(c)})
        text.append("  memory (median when idle / largest) and CPU, % of one core (median when idle / largest):")
        for c in comps:
            row = [f"    {c:<28}"]
            for figure, name in MEM_FIGURES:
                pts = [(t, num(by_time[t][c].get(figure))) for t in times if c in by_time[t]]
                pts = [(t, v) for t, v in pts if v is not None]
                if not pts:
                    continue
                idle = [v for t, v in pts if quiet(t, t)]
                med = statistics.median(idle) if idle else None
                mx = max(v for _, v in pts)
                row.append(f"{name} {mib(med) if med is not None else 'n/a'} / {mib(mx)}")
                fig("memory", c, figure + "_median_idle", f"{med:.0f}" if med is not None else "")
                fig("memory", c, figure + "_max", f"{mx:.0f}")
            for figure, name in CPU_FIGURES:
                sh = cpu_shares(by_time, times, c, figure)
                if not sh:
                    continue
                shares = [s for _, _, s, _ in sh]
                idle = [s for t0, t1, s, _ in sh if quiet(t0, t1)]
                med = statistics.median(idle) if idle else None
                row.append(f"{name} {f'{med:.2f}%' if med is not None else 'n/a'} / {max(shares):.2f}%")
                fig("cpu", c, figure + "_median_idle_pct", f"{med:.3f}" if med is not None else "")
                fig("cpu", c, figure + "_max_pct", f"{max(shares):.3f}")
            text.append(", ".join([row[0].rstrip()] + row[1:]) if len(row) > 1 else row[0] + " no figures")
        mach = [(t, num(by_time[t].get("machine", {}).get("mem_available_b"))) for t in times]
        mach = [(t, v) for t, v in mach if v is not None]
        if mach:
            idle = [v for t, v in mach if quiet(t, t)]
            text.append(f"    {'machine MemAvailable':<28} median when idle "
                        f"{mib(statistics.median(idle)) if idle else 'n/a'}, smallest {mib(min(v for _, v in mach))}")
            fig("memory", "machine", "mem_available_min", f"{min(v for _, v in mach):.0f}")
        busy = machine_busy(by_time, times)
        if busy:
            idle = [s for t0, t1, s, _, _ in busy if quiet(t0, t1)]
            text.append(f"    {'machine CPU busy':<28} % of all cores, median when idle "
                        f"{f'{statistics.median(idle):.2f}%' if idle else 'n/a'}, largest {max(s for _, _, s, _, _ in busy):.2f}%")
            fig("cpu", "machine", "busy_median_idle_pct", f"{statistics.median(idle):.3f}" if idle else "")
            fig("cpu", "machine", "busy_max_pct", f"{max(s for _, _, s, _, _ in busy):.3f}")
        loads = [num(by_time[t].get("machine", {}).get("load1")) for t in times]
        loads = [v for v in loads if v is not None]
        if loads:
            text.append(f"    {'machine load1':<28} median {statistics.median(loads):.2f}, largest {max(loads):.2f}")

        # Disk.
        text.append("  disk (first, last, growth per day):")
        items = sorted({c for t in times for c in by_time[t] if c.startswith(("disk:", "volume:", "vg:"))})
        for c in items:
            for figure in ("used_b", "fs_used_b", "free_b"):
                pts = [(t, num(by_time[t][c].get(figure))) for t in times if c in by_time[t]]
                pts = [(t, v) for t, v in pts if v is not None]
                if not pts:
                    continue
                (t0, v0), (t1, v1) = pts[0], pts[-1]
                span = t1 - t0
                per_day = (v1 - v0) / span * 86400 if span > 0 else 0.0
                note = f"{size(per_day)}/day over {fmt_len(span)}" if span > 0 else "one sample"
                text.append(f"    {c + ' ' + figure:<40} {size(int(v0)):>11} -> {size(int(v1)):>11}  {note}")
                fig("disk", c, figure + "_first", f"{v0:.0f}")
                fig("disk", c, figure + "_last", f"{v1:.0f}")
                fig("disk", c, figure + "_per_day", f"{per_day:.0f}")
        for c in sorted(i for i in items if i.startswith("vg:")):
            pts = [(num(by_time[t][c].get("snap_room_b")), num(by_time[t][c].get("snap_used_b")))
                   for t in times if c in by_time[t]]
            pts = [(r, u) for r, u in pts if r is not None and r > 0]
            if pts:
                text.append(f"    {c} backup snapshots: seen in {len(pts)} samples, the largest room given "
                            f"{size(int(max(r for r, _ in pts)))}, the largest used {size(int(max(u or 0 for _, u in pts)))}")
                fig("disk", c, "snap_room_max", f"{max(r for r, _ in pts):.0f}")
                fig("disk", c, "snap_used_max", f"{max(u or 0 for _, u in pts):.0f}")
        idx = sorted({c for t in times for c in by_time[t] if c.startswith("store:")})
        for c in idx:
            pts = [(t, num(by_time[t][c].get("last_index"))) for t in times if c in by_time[t]]
            pts = [(t, v) for t, v in pts if v is not None]
            if pts:
                text.append(f"    {c} last index {pts[0][1]:.0f} -> {pts[-1][1]:.0f}")
                fig("store", c, "last_index_first", f"{pts[0][1]:.0f}")
                fig("store", c, "last_index_last", f"{pts[-1][1]:.0f}")

        # Reboots, releases, restarts.
        text.append("")
        text.append("EVENTS")
        prev = None
        nre = 0
        for t in times:
            b = by_time[t].get("machine", {}).get("boot_id")
            if b is None:
                continue
            if prev and prev[1] != b:
                nre += 1
                up = by_time[t]["machine"].get("uptime_s", "?")
                text.append(f"  reboot between {fmt_time(prev[0])} and {fmt_time(t)} (up {up} s at the later sample)")
                fig("reboot", "machine", fmt_time(t), up)
            prev = (t, b)
        if nre == 0:
            text.append("  reboots seen: none")
        ran = [t for t in times if "processes" in by_time[t]]
        for c in ("server", "agent", "gateway"):
            none = [t for t in ran if by_time[t]["processes"].get(c) == "0"]
            if none and len(none) < len(ran):
                text.append(f"  no {c} process in {len(none)} of {len(ran)} samples, the first at {fmt_time(none[0])}")
                fig("absent", c, "samples", len(none))
        for c in ("server", "agent", "gateway"):
            ps, pi = None, None
            for t in times:
                d = by_time[t].get(c)
                if not d:
                    continue
                sha, ident = d.get("exe_sha"), d.get("ident")
                if pi and ident and pi[1] != ident:
                    text.append(f"  {c} restarted between {fmt_time(pi[0])} and {fmt_time(t)}")
                    fig("restart", c, fmt_time(t), ident)
                if ps and sha and ps[1] != sha:
                    text.append(f"  {c} executable changed between {fmt_time(ps[0])} and {fmt_time(t)}: {ps[1]} -> {sha}")
                    fig("release", c, fmt_time(t), f"{ps[1]}->{sha}")
                if sha:
                    ps = (t, sha)
                if ident:
                    pi = (t, ident)
        text.append("  the release number needs a token; a changed executable hash stands for a release change")

    text.append("")
    text.append("INTERVENTIONS")
    if not notes:
        text.append("  none")
    for n in notes:
        text.append(f"  {fmt_time(n[0])}  {n[1]}")
        fig("note", "-", fmt_time(n[0]), n[1])
    text.append(f"(idle: no note in the interval nor in the {a.idle_guard} s before it)")

    # ---- around each note ----
    if notes and times:
        text.append("")
        text.append(f"AROUND EACH NOTE (the {a.around} s after it)")
        for n in notes:
            ts = [t for t in times if n[0] <= t <= n[0] + a.around]
            if not ts:
                text.append(f"  {fmt_time(n[0])}  {n[1]}: no sample")
                continue
            parts = []
            left = [num(by_time[t].get("machine", {}).get("mem_available_b")) for t in ts]
            left = [v for v in left if v is not None]
            if left:
                parts.append(f"machine left at least {mib(min(left))}")
                fig("around", fmt_time(n[0]), "machine_mem_available_min", f"{min(left):.0f}")
            for c in sorted({c for t in ts for c in by_time[t] if is_component(c)}):
                for figure, name in (("pss_b", "pss"), ("cg_mem_b", "cgroup")):
                    v = [num(by_time[t].get(c, {}).get(figure)) for t in ts]
                    v = [x for x in v if x is not None]
                    if v and max(v) > 0:
                        parts.append(f"{c} {name} {mib(max(v))}")
                        fig("around", fmt_time(n[0]), f"{c} {figure}_max", f"{max(v):.0f}")
                        break
            for c in sorted({c for t in ts for c in by_time[t] if c.startswith("vg:")}):
                v = [num(by_time[t][c].get("snap_used_b")) for t in ts if c in by_time[t]]
                r = [num(by_time[t][c].get("snap_room_b")) for t in ts if c in by_time[t]]
                v, r = [x for x in v if x is not None], [x for x in r if x is not None]
                if r and max(r) > 0:
                    parts.append(f"{c} snapshots used {size(int(max(v or [0])))} of {size(int(max(r)))}")
            text.append(f"  {fmt_time(n[0])}  {n[1]}: {len(ts)} samples; " + "; ".join(parts))

    emit(a, out, text)


def emit(a, out, text):
    if a.tsv:
        for r in out:
            print("\t".join(r))
    else:
        print("\n".join(text))


# ---- the states table -----------------------------------------------------------------------

STATE_RE = re.compile(r"^state (\S+) (begin|end)\b")
BACKUP_RE = re.compile(r"backup run \S+ of (\S+): done: backup (\S+), (\d+) bytes added of (\d+) read, "
                       r"\d+ backups listed at the target, ([\d.]+) s")


def states_of(notes, last):
    """[(name, begin, end)] from the notes, in order; a state with no end ends at the next begin."""
    begins = []
    ends = {}
    for t, text in ((n[0], n[1]) for n in notes):
        m = STATE_RE.match(text)
        if not m:
            continue
        if m.group(2) == "begin":
            begins.append((m.group(1), t))
        else:
            ends.setdefault(m.group(1), []).append(t)
    out = []
    for i, (name, t0) in enumerate(begins):
        nxt = begins[i + 1][1] if i + 1 < len(begins) else last
        e = [t for t in ends.get(name, []) if t0 <= t <= nxt]
        out.append((name, t0, e[0] if e else nxt))
    return out


def states(a):
    probes, samples, notes, by_time, times = load(a)
    out = []
    text = []

    def fig(section, key, figure, value):
        out.append((section, key, figure, str(value)))

    cands = ([times[-1]] if times else []) + [p[0] for p in probes[-1:]]
    st = states_of(notes, max(cands) if cands else 0)
    text.append('STATES (from the notes "state NAME begin" and "state NAME end")')
    if not st:
        text.append("  no state in the notes")
        emit(a, out, text)
        return 1
    win = {}
    for name, t0, t1 in st:
        ts = [t for t in times if t0 <= t <= t1]
        settled = [t for t in ts if t >= t0 + a.settle]
        win[name] = (t0, t1, ts, settled)
        text.append(f"  {name:<16} {fmt_time(t0)}  {fmt_len(t1 - t0):>12}  {len(ts)} samples, "
                    f"{len(settled)} after the first {a.settle} s")
        fig("state", name, "begin", fmt_time(t0))
        fig("state", name, "seconds", f"{t1 - t0:.0f}")
        fig("state", name, "samples", len(ts))
    names = [s[0] for s in st]
    w = max(15, max(len(n) for n in names))
    lw = 36

    def head(title):
        text.append("")
        text.append(title)
        text.append(f"  {'':<{lw}}" + "".join(f"  {n:>{w}}" for n in names))

    def line(label, cells):
        text.append(f"  {label:<{lw}}" + "".join(f"  {c:>{w}}" for c in cells))

    comps = sorted({c for t in times for c in by_time[t] if is_component(c)},
                   key=lambda c: (COMPONENTS.index(c) if c in COMPONENTS else len(COMPONENTS), c))
    head(f"MEMORY, MiB: median after the first {a.settle} s (largest); ~ where the state is shorter")
    for c in comps:
        for figure, fname in MEM_FIGURES:
            if not any(num(by_time[t].get(c, {}).get(figure)) is not None for t in times):
                continue
            cells = []
            for n in names:
                t0, t1, ts, settled = win[n]
                allv = [num(by_time[t].get(c, {}).get(figure)) for t in ts]
                allv = [v for v in allv if v is not None]
                sv = [num(by_time[t].get(c, {}).get(figure)) for t in settled]
                sv = [v for v in sv if v is not None]
                if not allv:
                    cells.append("-")
                    continue
                med, mark = (statistics.median(sv), "") if sv else (statistics.median(allv), "~")
                cells.append(f"{mark}{med / 1048576:.1f} ({max(allv) / 1048576:.1f})")
                fig("state_memory", f"{n} {c}", figure + "_median", f"{med:.0f}")
                fig("state_memory", f"{n} {c}", figure + "_max", f"{max(allv):.0f}")
            line(f"{c} {fname}", cells)
    cells = []
    for n in names:
        t0, t1, ts, settled = win[n]
        allv = [num(by_time[t].get("machine", {}).get("mem_available_b")) for t in ts]
        allv = [v for v in allv if v is not None]
        sv = [num(by_time[t].get("machine", {}).get("mem_available_b")) for t in settled]
        sv = [v for v in sv if v is not None]
        if not allv:
            cells.append("-")
            continue
        med, mark = (statistics.median(sv), "") if sv else (statistics.median(allv), "~")
        cells.append(f"{mark}{med / 1048576:.1f} ({min(allv) / 1048576:.1f})")
        fig("state_memory", f"{n} machine", "mem_available_median", f"{med:.0f}")
        fig("state_memory", f"{n} machine", "mem_available_min", f"{min(allv):.0f}")
    line("machine left (median (smallest))", cells)

    head(f"CPU, % of one core: mean after the first {a.settle} s (largest between two samples)")
    for c in comps:
        for figure, fname in CPU_FIGURES:
            sh = cpu_shares(by_time, times, c, figure)
            if not sh:
                continue
            cells = []
            for n in names:
                t0, t1, ts, settled = win[n]
                ins = [x for x in sh if t0 <= x[0] and x[1] <= t1]
                if not ins:
                    cells.append("-")
                    continue
                aft = [x for x in ins if x[0] >= t0 + a.settle]
                mark = "" if aft else "~"
                aft = aft or ins
                mean = 100.0 * sum(x[3] for x in aft) / (sum(x[1] - x[0] for x in aft) * 1e6)
                cells.append(f"{mark}{mean:.2f} ({max(x[2] for x in ins):.2f})")
                fig("state_cpu", f"{n} {c}", figure + "_mean_pct", f"{mean:.3f}")
                fig("state_cpu", f"{n} {c}", figure + "_max_pct", f"{max(x[2] for x in ins):.3f}")
            line(f"{c} {fname}", cells)
    busy = machine_busy(by_time, times)
    if busy:
        cells = []
        for n in names:
            t0, t1, ts, settled = win[n]
            ins = [x for x in busy if t0 <= x[0] and x[1] <= t1]
            if not ins:
                cells.append("-")
                continue
            aft = [x for x in ins if x[0] >= t0 + a.settle] or ins
            mean = 100.0 * sum(x[3] for x in aft) / sum(x[4] for x in aft)
            cells.append(f"{mean:.2f} ({max(x[2] for x in ins):.2f})")
            fig("state_cpu", f"{n} machine", "busy_mean_pct", f"{mean:.3f}")
        line("machine busy, % of all cores", cells)

    head("DISK at the state's last sample that has it")
    items = sorted({c for t in times for c in by_time[t] if c.startswith(("disk:", "volume:", "vg:"))})
    for c in items:
        for figure in ("used_b", "fs_used_b", "lv_size_b", "free_b"):
            if not any(num(by_time[t].get(c, {}).get(figure)) is not None for t in times):
                continue
            cells = []
            for n in names:
                t0, t1, ts, settled = win[n]
                v = [num(by_time[t].get(c, {}).get(figure)) for t in ts]
                v = [x for x in v if x is not None]
                cells.append(size(int(v[-1])) if v else "-")
                if v:
                    fig("state_disk", f"{n} {c}", figure, f"{v[-1]:.0f}")
            line(f"{c} {figure}", cells)
        if c.startswith("vg:"):
            cells = []
            for n in names:
                t0, t1, ts, settled = win[n]
                r = [num(by_time[t].get(c, {}).get("snap_room_b")) for t in ts]
                u = [num(by_time[t].get(c, {}).get("snap_used_b")) for t in ts]
                r, u = [x for x in r if x is not None], [x for x in u if x is not None]
                if r and max(r) > 0:
                    cells.append(f"{size(int(max(u or [0])))}/{size(int(max(r)))}")
                    fig("state_disk", f"{n} {c}", "snap_used_max", f"{max(u or [0]):.0f}")
                    fig("state_disk", f"{n} {c}", "snap_room_max", f"{max(r):.0f}")
                else:
                    cells.append("-")
            line(f"{c} snapshot used/given", cells)

    reqs = [r for r in probes if r[1] != "-"]
    labels = sorted({r[1] for r in reqs})
    if labels:
        head("NOT ANSWERED, seconds in the state (the longest outage), from the prober")
        for lab in labels:
            rs = sorted((r for r in reqs if r[1] == lab), key=lambda r: r[0])
            outs = outages_of(rs)
            cells = []
            for n in names:
                t0, t1, ts, settled = win[n]
                inr = [r for r in rs if t0 <= r[0] <= t1]
                if not inr:
                    cells.append("-")
                    continue
                clipped = [max(0.0, min(o1, t1) - max(o0, t0)) for o0, o1, _, _ in outs if o0 < t1 and o1 > t0]
                cells.append(f"{sum(clipped):.0f} ({max(clipped or [0]):.0f})")
                fig("state_down", f"{n} {lab}", "seconds", f"{sum(clipped):.0f}")
                fig("state_down", f"{n} {lab}", "longest_s", f"{max(clipped or [0]):.0f}")
            line(lab, cells)

    if "backup" in win:
        t0, t1, ts, settled = win["backup"]
        text.append("")
        text.append("BACKUP (the state \"backup\")")
        runs = [r for r in read_tsv(os.path.join(a.out, "app-backup.tsv"), 2) if t0 <= r[0] <= t1]
        found = 0
        for r in runs:
            m = BACKUP_RE.search(r[1])
            if not m:
                continue
            found += 1
            vol, bid, added, read, secs = m.group(1), m.group(2), int(m.group(3)), int(m.group(4)), float(m.group(5))
            text.append(f"  {vol}: {secs:.1f} s, {size(added)} added (sent to the target) of {size(read)} read, backup {bid}")
            fig("backup", vol, "seconds", f"{secs:.1f}")
            fig("backup", vol, "bytes_added", added)
            fig("backup", vol, "bytes_read", read)
        if not found:
            text.append("  no backup run reported in the state (app-backup.tsv)")
        for c, figure in (("agent", "cg_mem_b"), ("agent", "pss_b"), ("restic", "pss_b"), ("restic", "rss_b")):
            v = [num(by_time[t].get(c, {}).get(figure)) for t in ts]
            v = [x for x in v if x is not None and x > 0]
            text.append(f"  largest {c} {figure}: {mib(max(v)) if v else 'not seen in a sample'}")
            if v:
                fig("backup", c, figure + "_max", f"{max(v):.0f}")
        rooms = []
        for t in ts:
            for c, d in by_time[t].items():
                if c.startswith("vg:") and (num(d.get("snap_room_b")) or 0) > 0:
                    rooms.append((num(d.get("snap_used_b")) or 0, num(d.get("snap_room_b"))))
        if rooms:
            text.append(f"  snapshot room: the largest used {size(int(max(u for u, _ in rooms)))} "
                        f"of {size(int(max(r for _, r in rooms)))} given, in {len(rooms)} samples")
            fig("backup", "snapshot", "used_max", f"{max(u for u, _ in rooms):.0f}")
            fig("backup", "snapshot", "room_max", f"{max(r for _, r in rooms):.0f}")
        else:
            text.append("  snapshot room: no snapshot standing at a sample")

    # The largest figures, as candidates for the costs that could be avoided (M.5 names them).
    text.append("")
    text.append("LARGEST, in the last state with samples (candidates for M.5; a person names what is avoidable)")
    lastn = next((n for n in reversed(names) if win[n][2]), None)
    if lastn:
        t0, t1, ts, settled = win[lastn]
        use = settled or ts
        mem = []
        for c in comps:
            for figure in ("pss_b", "cg_mem_b"):
                v = [num(by_time[t].get(c, {}).get(figure)) for t in use]
                v = [x for x in v if x is not None]
                if v:
                    mem.append((statistics.median(v), f"{c} {figure}"))
                    break
        for v, label in sorted(mem, reverse=True)[:3]:
            text.append(f"  memory  {label:<40} {mib(v)}  ({lastn})")
        dsk = []
        for c in items:
            for figure in ("used_b", "fs_used_b"):
                v = [num(by_time[t].get(c, {}).get(figure)) for t in ts]
                v = [x for x in v if x is not None]
                if v and c != "disk:root":
                    dsk.append((v[-1], f"{c} {figure}"))
        for v, label in sorted(dsk, reverse=True)[:3]:
            text.append(f"  disk    {label:<40} {size(int(v))}  ({lastn})")
    emit(a, out, text)
    return 0


# ---- the check of one sample (M.1) ----------------------------------------------------------

def check_sample(a):
    probes, samples, notes, by_time, times = load(a)
    full = [t for t in times if by_time[t].get("sample", {}).get("light") != "1"
            and "error" not in by_time[t].get("sample", {})]
    if not full:
        print("M.1 no full sample in the folder")
        return 1
    # A sample with an instance running, when there is one: the first state of a measurement is
    # the install at rest, with no sandbox to read.
    running = [t for t in full if (num(by_time[t].get("supervisors", {}).get("count")) or 0) > 0]
    full = running or full
    t = full[0] if a.check_sample == "first" else full[-1]
    s = by_time[t]
    want = []
    want += [("machine", f) for f in ("boot_id", "mem_total_b", "mem_available_b", "load1", "ncpu",
                                      "cpu_busy_usec", "cpu_total_usec")]
    for c in ("server", "agent", "gateway"):
        want += [(c, f) for f in ("ident", "cpu_usec", "rss_b", "pss_b", "unit", "cg_mem_b", "cg_cpu_usec", "exe_sha")]
    # restic runs only during a backup or a restore: its count may be 0, and its identity then "-".
    want += [("supervisors", f) for f in ("count", "rss_b", "pss_b", "cpu_usec", "ident")]
    want += [("restic", f) for f in ("count", "rss_b", "pss_b", "cpu_usec")]
    insts = sorted(c for c in s if c.startswith("inst:"))
    for c in insts:
        want += [(c, f) for f in ("ident", "cg_mem_b", "cg_mem_peak_b", "cg_cpu_usec", "rss_b", "pss_b", "procs")]
    want += [(c, "used_b") for c in ("disk:server-dir", "disk:server-store-log", "disk:server-store-db",
                                     "disk:agent-image-cache", "disk:agent-roots", "disk:agent-dir",
                                     "disk:journal", "disk:root")]
    vgs = sorted(c for c in s if c.startswith("vg:"))
    for c in vgs:
        want += [(c, f) for f in ("size_b", "free_b", "snapshots", "snap_room_b", "snap_used_b")]
    for c in sorted(c for c in s if c.startswith("volume:")):
        want += [(c, "lv_size_b")]
    bad = []
    for c, f in want:
        v = s.get(c, {}).get(f)
        if v is None or v.strip() in ("", "-"):
            bad.append(f"{c} {f}")
    if s.get("agent", {}).get("unit", "shared") == "shared":
        bad.append("agent unit (not its own nextgen-*.service, so no cgroup of its own)")
    nsup = s.get("supervisors", {}).get("count")
    ninst = s.get("processes", {}).get("instances")
    if nsup is not None and ninst is not None and nsup != ninst:
        bad.append(f"processes instances ({ninst} sandboxes found by their cgroup, {nsup} supervisors)")
    if not insts:
        bad.append("inst:* (no sandbox found by its cgroup)")
    unread = sorted({r[3] for r in samples if r[0] == t and r[1] == "sample" and r[2] == "unreadable"})
    bad += [f"unreadable: {u}" for u in unread]
    print(f"M.1 sample at {fmt_time(t)}: {len(want)} figures asked, {len(insts)} sandboxes, {len(vgs)} volume groups")
    for b in bad:
        print(f"M.1 empty: {b}")
    return 1 if bad else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--since")
    ap.add_argument("--until")
    ap.add_argument("--tsv", action="store_true")
    ap.add_argument("--idle-guard", type=int, default=900)
    ap.add_argument("--around", type=int, default=600)
    ap.add_argument("--states", action="store_true")
    ap.add_argument("--settle", type=int, default=600)
    ap.add_argument("--check-sample", choices=("first", "last"))
    a = ap.parse_args()
    if a.check_sample:
        return check_sample(a)
    if a.states:
        return states(a)
    report(a)
    return 0


if __name__ == "__main__":
    sys.exit(main())

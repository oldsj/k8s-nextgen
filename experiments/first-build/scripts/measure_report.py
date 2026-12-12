"""The report of scripts/measure.sh, from its files alone (plans/home-cluster.md, "Build log:
measuring an install"). Standard library only; run with python3 -I.

    python3 -I scripts/measure_report.py --out DIR [--since T] [--until T] [--tsv] [--idle-guard S]

Availability, per label, from probe.tsv: requests, the share ok, each outage (from the first
failed request to the first ok one after it) with its start and length, and the longest. A
gap is two heartbeats further apart than 1.5 times the probe's interval plus 2 s: nothing was
measured then (the prober was stopped, or the laptop slept). A gap is not an outage; an outage
that spans a gap says so.

Resources, per component, from sample.tsv: the median memory over idle samples and the largest
over all; CPU as a share of one core between two samples of the same process or execution
(same identity), the median over idle intervals and the largest over all. Idle: no
intervention note in the interval, nor in the guard (default 900 s) before its start; a sample
is idle when no note falls in the guard before it. Disk per item: the first and last values
and the growth per day between them. Reboots: the boot id changes. Releases: a server's,
agent's or gateway's executable hash changes; restarts: its pid or start time changes.
"""

import argparse
import datetime as dt
import os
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--since")
    ap.add_argument("--until")
    ap.add_argument("--tsv", action="store_true")
    ap.add_argument("--idle-guard", type=int, default=900)
    a = ap.parse_args()
    lo = parse_time(a.since) if a.since else float("-inf")
    hi = parse_time(a.until) if a.until else float("inf")

    def inwin(rows):
        return [r for r in rows if lo <= r[0] <= hi]

    probes = inwin(read_tsv(os.path.join(a.out, "probe.tsv"), 5))
    samples = inwin(read_tsv(os.path.join(a.out, "sample.tsv"), 4))
    notes = inwin(read_tsv(os.path.join(a.out, "interventions.tsv"), 2))
    notes.sort(key=lambda r: r[0])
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
    by_time = {}
    for t, comp, figure, value in ((r[0], r[1], r[2], r[3]) for r in samples):
        by_time.setdefault(t, {}).setdefault(comp, {})[figure] = value
    times = sorted(by_time)
    text.append("")
    text.append("RESOURCES")
    if not times:
        text.append("  no samples in the window")
    else:
        text.append(f"  sampled {fmt_time(times[0])} to {fmt_time(times[-1])}, {len(times)} samples, "
                    f"access {sorted({by_time[t].get('sample', {}).get('access', '?') for t in times})}")
        errs = [t for t in times if "error" in by_time[t].get("sample", {})]
        if errs:
            text.append(f"  samples that failed: {len(errs)}, the first at {fmt_time(errs[0])}: "
                        f"{by_time[errs[0]]['sample']['error']}")
        sgaps = []
        for p, q in zip(times, times[1:]):
            try:
                every = float(by_time[p].get("sample", {}).get("every_s", "300"))
            except ValueError:
                every = 300.0
            if q - p > 1.5 * every + 30:
                sgaps.append((p, q))
        for g0, g1 in sgaps:
            text.append(f"  sampler gap: {fmt_time(g0)}  {fmt_len(g1 - g0)}")
            fig("sample_gap", "-", fmt_time(g0), f"{g1 - g0:.0f}")
        unread = sorted({r[3] for r in samples if r[1] == "sample" and r[2] == "unreadable"})
        for u in unread:
            text.append(f"  not read: {u}")

        def num(v):
            try:
                return float(v)
            except (TypeError, ValueError):
                return None

        comps = sorted({c for t in times for c in by_time[t]
                        if c in ("server", "agent", "gateway", "supervisors") or c.startswith(("server-", "agent-", "gateway-", "inst:"))})
        text.append("  memory (median when idle / largest) and CPU, % of one core (median when idle / largest):")
        for c in comps:
            row = [f"    {c:<28}"]
            for figure in ("rss_b", "cg_mem_b"):
                pts = [(t, num(by_time[t][c].get(figure))) for t in times if c in by_time[t]]
                pts = [(t, v) for t, v in pts if v is not None]
                if not pts:
                    continue
                idle = [v for t, v in pts if quiet(t, t)]
                med = statistics.median(idle) if idle else None
                mx = max(v for _, v in pts)
                name = "rss" if figure == "rss_b" else "cgroup"
                row.append(f"{name} {mib(med) if med is not None else 'n/a'} / {mib(mx)}")
                fig("memory", c, figure + "_median_idle", f"{med:.0f}" if med is not None else "")
                fig("memory", c, figure + "_max", f"{mx:.0f}")
            for figure in ("cpu_usec", "cg_cpu_usec"):
                shares, idle = [], []
                prev = None
                for t in times:
                    d = by_time[t].get(c)
                    if not d or num(d.get(figure)) is None:
                        prev = None
                        continue
                    cur = (t, d.get("ident"), num(d.get(figure)))
                    if prev and prev[1] == cur[1] and cur[2] >= prev[2] and cur[0] > prev[0]:
                        s = 100.0 * (cur[2] - prev[2]) / ((cur[0] - prev[0]) * 1e6)
                        shares.append(s)
                        if quiet(prev[0], cur[0]):
                            idle.append(s)
                    prev = cur
                if not shares:
                    continue
                med = statistics.median(idle) if idle else None
                name = "cpu" if figure == "cpu_usec" else "cgroup cpu"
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

    if a.tsv:
        for r in out:
            print("\t".join(r))
    else:
        print("\n".join(text))
    return 0


if __name__ == "__main__":
    sys.exit(main())

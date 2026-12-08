package main

import (
	"bufio"
	"compress/gzip"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

type latStats struct {
	N                   int
	P50, P99, P999, Max float64
}

func stats(lat []float64) latStats {
	if len(lat) == 0 {
		return latStats{}
	}
	return latStats{N: len(lat), P50: pct(lat, .5), P99: pct(lat, .99), P999: pct(lat, .999), Max: pct(lat, 1)}
}

type faultEnd struct {
	Kind     string
	End      float64  // seconds
	Recovery *float64 // seconds after End; nil if never
	Note     string
}

type summary struct {
	Run                               string
	Offered, Applied, Failed, Unknown int
	All, Base, BaseExcl, AllExcl      latStats
	Excluded                          string
	Thr                               float64
	Per10s                            []map[string]float64
	BlackoutMs                        float64
	BlackoutAt                        float64
	KeepUp60                          []float64
	MinKeepUp60                       float64
	Faults                            []faultEnd
	Syncs                             map[string]latStats
	SyncBytesWaited                   int64
	MemberStarts, MemberExits         int
	Unexpected                        int
	ExitTails                         []string
	Events                            int
	Actors                            map[string]latStats
}

func summarizeMain(args []string) error {
	fs := flag.NewFlagSet("summarize", flag.ExitOnError)
	thr := fs.Float64("thr", 50, "recovery p99 threshold, ms")
	excl := fs.String("excl", "", "a:b,... seconds excluded from the p99")
	fs.Parse(args)
	for _, d := range fs.Args() {
		if err := summarize(d, *thr, *excl); err != nil {
			return err
		}
	}
	return nil
}

type ev map[string]any

func (e ev) f(k string) float64 { v, _ := e[k].(float64); return v }
func (e ev) s(k string) string  { v, _ := e[k].(string); return v }

func summarize(run string, thr float64, excl string) error {
	_, recs, err := readReqLog(filepath.Join(run, "reqlog.csv.gz"))
	if err != nil {
		return err
	}
	var evs []ev
	if f, err := os.Open(filepath.Join(run, "events.jsonl")); err == nil {
		sc := bufio.NewScanner(f)
		sc.Buffer(make([]byte, 1<<20), 1<<20)
		for sc.Scan() {
			var e ev
			if json.Unmarshal(sc.Bytes(), &e) == nil {
				evs = append(evs, e)
			}
		}
		f.Close()
	}
	var loadUnix float64
	for _, e := range evs {
		if e.s("event") == "load_begin" {
			loadUnix = e.f("unix_ms")
		}
	}
	S := &summary{Run: run, Thr: thr, Excluded: excl, Events: len(evs), Actors: map[string]latStats{}}
	type win struct{ a, b float64 }
	var wins []win
	for _, w := range strings.Split(excl, ",") {
		if a, b, ok := strings.Cut(w, ":"); ok {
			x, _ := strconv.ParseFloat(a, 64)
			y, _ := strconv.ParseFloat(b, 64)
			wins = append(wins, win{x, y})
		}
	}
	excluded := func(ms float64) bool {
		for _, w := range wins {
			if ms >= w.a*1000 && ms < w.b*1000 {
				return true
			}
		}
		return false
	}
	var all, base, baseX, allX []float64
	byActor := map[string][]float64{}
	var dur float64
	for _, r := range recs {
		S.Offered++
		dur = math.Max(dur, r.Intended/1000)
		switch r.Outcome {
		case "applied":
			S.Applied++
		case "failed":
			S.Failed++
		default:
			S.Unknown++
		}
		if r.Replied < 0 {
			continue
		}
		l := r.Replied - r.Intended
		all = append(all, l)
		byActor[r.Actor] = append(byActor[r.Actor], l)
		if !excluded(r.Intended) {
			allX = append(allX, l)
		}
		if r.Actor == "base" {
			base = append(base, l)
			if !excluded(r.Intended) {
				baseX = append(baseX, l)
			}
		}
	}
	S.All, S.Base, S.BaseExcl, S.AllExcl = stats(all), stats(base), stats(baseX), stats(allX)
	for a, l := range byActor {
		S.Actors[a] = stats(l)
	}
	sort.Slice(recs, func(i, j int) bool { return recs[i].Intended < recs[j].Intended })

	// Per second and per 10 s, by intended time.
	nsec := int(dur) + 1
	type bucket struct {
		lat     []float64
		offered int
	}
	sec := make([]bucket, nsec+1)
	for _, r := range recs {
		i := int(r.Intended / 1000)
		if i > nsec {
			continue
		}
		sec[i].offered++
		if r.Replied >= 0 {
			sec[i].lat = append(sec[i].lat, r.Replied-r.Intended)
		}
	}
	cf, _ := os.Create(filepath.Join(run, "per-second.csv"))
	fmt.Fprintln(cf, "sec,offered,replied,p50_ms,p99_ms,max_ms")
	for i, b := range sec {
		st := stats(b.lat)
		fmt.Fprintf(cf, "%d,%d,%d,%.1f,%.1f,%.1f\n", i, b.offered, len(b.lat), st.P50, st.P99, st.Max)
	}
	cf.Close()
	for t := 0; t < nsec; t += 10 {
		var l []float64
		for i := t; i < t+10 && i <= nsec; i++ {
			l = append(l, sec[i].lat...)
		}
		S.Per10s = append(S.Per10s, map[string]float64{"t": float64(t), "n": float64(len(l)), "p99": nz(pct(l, .99))})
	}

	// Blackout: the longest gap between two replies while load ran.
	var rt []float64
	for _, r := range recs {
		if r.Replied >= 0 {
			rt = append(rt, r.Replied)
		}
	}
	sort.Float64s(rt)
	for i := 1; i < len(rt); i++ {
		if rt[i] > dur*1000 {
			break
		}
		if g := rt[i] - rt[i-1]; g > S.BlackoutMs {
			S.BlackoutMs, S.BlackoutAt = g, rt[i-1]/1000
		}
	}

	// Keeping up: replies received in each 60 s window over decisions offered in it.
	S.MinKeepUp60 = math.Inf(1)
	for t := 0.0; t+60 <= dur+0.001; t += 60 {
		off, rep := 0, 0
		for _, r := range recs {
			if r.Intended >= t*1000 && r.Intended < (t+60)*1000 {
				off++
			}
		}
		for _, x := range rt {
			if x >= t*1000 && x < (t+60)*1000 {
				rep++
			}
		}
		k := float64(rep) / math.Max(1, float64(off))
		S.KeepUp60 = append(S.KeepUp60, k)
		S.MinKeepUp60 = math.Min(S.MinKeepUp60, k)
	}
	if math.IsInf(S.MinKeepUp60, 1) {
		S.MinKeepUp60 = 0
	}

	// Fault ends, from the events and the faultfs log.
	toT := func(unix float64) float64 { return (unix - loadUnix) / 1000 }
	for _, e := range evs {
		switch e.s("event") {
		case "ctl":
			c := strings.Fields(e.s("cmd"))
			if len(c) == 0 {
				continue
			}
			switch c[0] {
			case "slow":
				v, _ := strconv.ParseFloat(c[1], 64)
				S.Faults = append(S.Faults, faultEnd{Kind: "slow " + c[1], End: e.f("t") + v/1000})
			case "phase":
				S.Faults = append(S.Faults, faultEnd{Kind: "phase " + c[1], End: e.f("t")})
			case "neighbour":
				S.Faults = append(S.Faults, faultEnd{Kind: "neighbour " + c[1], End: e.f("t")})
			}
		case "member_start":
			if e.f("n") > 1 {
				S.Faults = append(S.Faults, faultEnd{Kind: "member restart", End: e.f("t")})
			}
			S.MemberStarts++
		case "member_exit":
			S.MemberExits++
			S.ExitTails = append(S.ExitTails, fmt.Sprintf("t=%.1f code=%v signal=%s: %s", e.f("t"), e["code"], e.s("signal"), e.s("tail")))
		case "member_exit_unexpected":
			S.Unexpected++
		case "steal_end":
			S.Faults = append(S.Faults, faultEnd{Kind: "steal", End: e.f("t")})
		}
	}
	// Stalls, from the faultfs log, which knows when an armed one began.
	syncLat := map[string][]float64{}
	if r, err := openMaybeGz(filepath.Join(run, "synclog.tsv")); err == nil {
		sc := bufio.NewScanner(r)
		var t0 float64
		for sc.Scan() {
			l := sc.Text()
			if strings.HasPrefix(l, "# t0_unix_ms=") {
				f := strings.Fields(strings.TrimPrefix(l, "# t0_unix_ms="))
				t0, _ = strconv.ParseFloat(f[0], 64)
				continue
			}
			f := strings.Split(l, "\t")
			if len(f) < 3 || strings.HasPrefix(l, "#") {
				continue
			}
			tms, _ := strconv.ParseFloat(f[0], 64)
			switch f[1] {
			case "STALL":
				secs, _ := strconv.ParseFloat(f[3], 64)
				S.Faults = append(S.Faults, faultEnd{Kind: "stall " + f[2], End: toT(t0+tms) + secs})
			case "fsync", "fdatasync", "dir":
				if len(f) < 7 {
					continue
				}
				tot, _ := strconv.ParseFloat(f[6], 64)
				wb, _ := strconv.ParseInt(f[3], 10, 64)
				S.SyncBytesWaited += wb
				cls := syncClass(f[2], f[1])
				syncLat[cls] = append(syncLat[cls], tot)
				syncLat["all"] = append(syncLat["all"], tot)
			}
		}
		r.Close()
	}
	S.Syncs = map[string]latStats{}
	for k, v := range syncLat {
		S.Syncs[k] = stats(v)
	}
	sort.Slice(S.Faults, func(i, j int) bool { return S.Faults[i].End < S.Faults[j].End })
	for i := range S.Faults {
		S.Faults[i].Recovery, S.Faults[i].Note = recovery(recs, S.Faults[i].End, dur, thr)
	}
	b, _ := json.MarshalIndent(S, "", "  ")
	return os.WriteFile(filepath.Join(run, "summary.json"), b, 0o644)
}

func nz(x float64) float64 {
	if math.IsNaN(x) {
		return -1
	}
	return x
}

func syncClass(file, kind string) string {
	switch {
	case kind == "dir":
		return "dir"
	case strings.HasSuffix(file, ".seg"):
		return "raft"
	case strings.HasSuffix(file, "state.db"):
		return "db"
	case strings.HasSuffix(file, "-wal"):
		return "wal"
	case strings.Contains(file, "snap"):
		return "snap"
	}
	return "other"
}

type rc struct {
	io.Reader
	c []io.Closer
}

func (r rc) Close() error {
	for _, c := range r.c {
		c.Close()
	}
	return nil
}

func openMaybeGz(path string) (io.ReadCloser, error) {
	if f, err := os.Open(path); err == nil {
		return f, nil
	}
	f, err := os.Open(path + ".gz")
	if err != nil {
		return nil, err
	}
	z, err := gzip.NewReader(f)
	if err != nil {
		f.Close()
		return nil, err
	}
	return rc{z, []io.Closer{z, f}}, nil
}

// recovery finds the first T at or after end (1 s steps) at which a decision
// intended after T has applied, every decision intended before T has a reply
// by T, and every 10 s window from T to T+60 has p99 <= thr.
func recovery(recs []*reqRec, end, dur, thr float64) (*float64, string) {
	for T := math.Ceil(end); T <= dur; T++ {
		ok1 := false
		for _, r := range recs {
			if r.Intended >= T*1000 && r.Outcome == "applied" {
				ok1 = true
				break
			}
		}
		if !ok1 {
			continue
		}
		ok2 := true
		for _, r := range recs {
			if r.Intended >= T*1000 {
				break
			}
			if r.Replied < 0 || r.Replied > T*1000 {
				ok2 = false
				break
			}
		}
		if !ok2 {
			continue
		}
		ok3, note := true, ""
		for k := 0; k < 6; k++ {
			a, b := (T+float64(10*k))*1000, (T+float64(10*k+10))*1000
			if a >= dur*1000 {
				note = fmt.Sprintf("only %d windows before the load ended", k)
				break
			}
			var l []float64
			for _, r := range recs {
				if r.Intended >= a && r.Intended < b && r.Replied >= 0 {
					l = append(l, r.Replied-r.Intended)
				}
			}
			if len(l) > 0 && pct(l, .99) > thr {
				ok3 = false
				break
			}
		}
		if ok3 {
			v := T - end
			return &v, note
		}
	}
	return nil, "not recovered before the load ended"
}

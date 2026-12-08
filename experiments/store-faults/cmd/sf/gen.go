package main

// sfgen: open-loop decisions with Poisson arrivals. Every request is
// retried with the same request ID every 2 s after a timeout or a broken
// connection, until it gets a reply or the run's deadline passes.

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"math/rand"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

type genCfg struct {
	Addr      string
	Rate      float64 // base actor, decisions a second
	Dur       time.Duration
	Grace     time.Duration // after Dur, retries continue this long
	Instances int
	Nodes     int
	Seed      int64
	Timeout   time.Duration
	Retry     time.Duration
	Windows   []rateWindow // extra load: bursts and the runaway actor
	Ramp      *ramp
}

// rateWindow adds Rate a second from actor Actor between From and To
// (seconds from the start). Op "create" makes a new v7 object and retires
// it 5 s later.
type rateWindow struct {
	From, To float64
	Rate     float64
	Actor    string
	Op       string
}

// ramp multiplies the base rate by Factor every Step, from Start, until stop() says so.
type ramp struct {
	Factor float64
	Step   time.Duration
	stop   func(rate float64) bool
}

type reqRec struct {
	Req, Actor, Op          string
	Intended, Sent, Replied float64 // ms from the generator's start
	Idx, Term               uint64
	Outcome                 string // applied | failed | unknown
	Attempts                int
	LastErr                 string
}

type generator struct {
	cfg    genCfg
	t0     time.Time
	client *http.Client
	mu     sync.Mutex
	recs   []*reqRec
	wg     sync.WaitGroup
	seq    map[string]int
	rate   float64 // current base rate (ramp)
}

func newGenerator(cfg genCfg) *generator {
	if cfg.Timeout == 0 {
		cfg.Timeout = 60 * time.Second
	}
	if cfg.Retry == 0 {
		cfg.Retry = 2 * time.Second
	}
	return &generator{cfg: cfg, seq: map[string]int{}, rate: cfg.Rate,
		client: &http.Client{Timeout: cfg.Timeout, Transport: &http.Transport{MaxIdleConnsPerHost: 1024, MaxIdleConns: 1024}}}
}

func (g *generator) ms(t time.Time) float64 { return float64(t.Sub(g.t0).Microseconds()) / 1000 }

func (g *generator) nextID(actor string) string {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.seq[actor]++
	return fmt.Sprintf("%s-%d-%d", actor, g.cfg.Seed, g.seq[actor])
}

// v7ish returns a time-ordered identity: a 48-bit millisecond prefix and random bits.
func v7ish(r *rand.Rand) string {
	return fmt.Sprintf("v-%012x%08x", time.Now().UnixMilli(), r.Uint32())
}

// run sends until Dur, then waits for replies until Dur+Grace.
func (g *generator) run(t0 time.Time) {
	g.t0 = t0
	deadline := t0.Add(g.cfg.Dur + g.cfg.Grace)
	end := t0.Add(g.cfg.Dur)
	var lanes sync.WaitGroup
	lane := func(actor, op string, rateAt func(sec float64) float64, seed int64) {
		defer lanes.Done()
		r := rand.New(rand.NewSource(seed))
		next := t0
		for {
			sec := next.Sub(t0).Seconds()
			rate := rateAt(sec)
			if rate <= 0 {
				next = next.Add(100 * time.Millisecond)
			} else {
				next = next.Add(time.Duration(r.ExpFloat64() / rate * 1e9))
				if rateAt(next.Sub(t0).Seconds()) <= 0 {
					continue
				}
			}
			if !next.Before(end) {
				return
			}
			time.Sleep(time.Until(next))
			if rate <= 0 {
				continue
			}
			intended := next
			var p payload
			switch op {
			case "create":
				p = payload{O: "create", I: v7ish(r), N: nodeID(r.Intn(g.cfg.Nodes)), A: actor}
			default:
				p = payload{O: "update", I: instanceID(r.Intn(g.cfg.Instances)), N: nodeID(r.Intn(g.cfg.Nodes)), A: actor}
			}
			p.R = g.nextID(actor)
			rec := &reqRec{Req: p.R, Actor: actor, Op: p.O, Intended: g.ms(intended), Sent: -1, Replied: -1, Outcome: "unknown"}
			g.mu.Lock()
			g.recs = append(g.recs, rec)
			g.mu.Unlock()
			g.wg.Add(1)
			go func(p payload) {
				defer g.wg.Done()
				g.send(p, rec, deadline)
				if p.O == "create" && rec.Outcome == "applied" {
					// Retire it 5 s after its intended send.
					time.Sleep(time.Until(intended.Add(5 * time.Second)))
					q := payload{O: "retire", I: p.I, A: actor, R: g.nextID(actor + "r")}
					rr := &reqRec{Req: q.R, Actor: actor, Op: "retire", Intended: g.ms(time.Now()), Sent: -1, Replied: -1, Outcome: "unknown"}
					g.mu.Lock()
					g.recs = append(g.recs, rr)
					g.mu.Unlock()
					g.send(q, rr, deadline)
				}
			}(p)
		}
	}
	base := func(sec float64) float64 {
		g.mu.Lock()
		defer g.mu.Unlock()
		return g.rate
	}
	lanes.Add(1)
	go lane("base", "update", base, g.cfg.Seed)
	for k, w := range g.cfg.Windows {
		w := w
		lanes.Add(1)
		go lane(w.Actor, w.Op, func(sec float64) float64 {
			if sec >= w.From && sec < w.To {
				return w.Rate
			}
			if sec >= w.To {
				return -1 // done
			}
			return 0
		}, g.cfg.Seed*100+int64(k)+1)
	}
	if g.cfg.Ramp != nil {
		go func() {
			for {
				time.Sleep(g.cfg.Ramp.Step)
				if time.Now().After(end) {
					return
				}
				g.mu.Lock()
				cur := g.rate
				g.mu.Unlock()
				if g.cfg.Ramp.stop(cur) {
					g.mu.Lock()
					g.rate = 0
					g.mu.Unlock()
					return
				}
				g.mu.Lock()
				g.rate = cur * g.cfg.Ramp.Factor
				g.mu.Unlock()
			}
		}()
	}
	lanes.Wait()
	g.wg.Wait()
}

func (g *generator) send(p payload, rec *reqRec, deadline time.Time) {
	b, _ := json.Marshal(p)
	for {
		if rec.Sent < 0 {
			rec.Sent = g.ms(time.Now())
		}
		rec.Attempts++
		resp, err := g.client.Post("http://"+g.cfg.Addr+"/propose", "application/json", bytes.NewReader(b))
		if err == nil {
			body, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if resp.StatusCode == 200 {
				var out struct {
					Idx    uint64 `json:"idx"`
					Term   uint64 `json:"term"`
					Result string `json:"result"`
					Failed string `json:"failed"`
				}
				if json.Unmarshal(body, &out) == nil {
					g.mu.Lock()
					rec.Replied = g.ms(time.Now())
					rec.Term = out.Term
					rec.Idx = out.Idx
					// A retry of a request already applied gets the stored
					// reply, which names the index it applied at.
					if strings.HasPrefix(out.Result, `{"rev":`) {
						if v, e := strconv.ParseUint(strings.TrimSuffix(strings.TrimPrefix(out.Result, `{"rev":`), "}"), 10, 64); e == nil {
							rec.Idx = v
						}
					}
					rec.Outcome = "applied"
					if out.Failed != "" {
						rec.Outcome = "failed"
						rec.LastErr = out.Failed
					}
					g.mu.Unlock()
					return
				}
			}
			err = fmt.Errorf("%s: %s", resp.Status, strings.TrimSpace(string(body)))
		}
		g.mu.Lock()
		rec.LastErr = err.Error()
		g.mu.Unlock()
		if time.Now().Add(g.cfg.Retry).After(deadline) {
			return
		}
		time.Sleep(g.cfg.Retry)
	}
}

func (g *generator) offeredSince(sec float64) (offered, replied int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	for _, r := range g.recs {
		if r.Intended >= sec*1000 {
			offered++
			if r.Replied >= 0 {
				replied++
			}
		}
	}
	return
}

// writeLog writes every request as one line of a gzipped CSV.
func (g *generator) writeLog(path string) error {
	f, err := os.Create(path)
	if err != nil {
		return err
	}
	defer f.Close()
	zw := gzip.NewWriter(f)
	w := bufio.NewWriter(zw)
	fmt.Fprintf(w, "# t0_unix_ms=%d\nreq,actor,op,intended_ms,sent_ms,replied_ms,idx,term,outcome,attempts,last_err\n", g.t0.UnixMilli())
	g.mu.Lock()
	recs := append([]*reqRec(nil), g.recs...)
	g.mu.Unlock()
	sort.Slice(recs, func(i, j int) bool { return recs[i].Intended < recs[j].Intended })
	for _, r := range recs {
		e := strings.NewReplacer(",", ";", "\n", " ").Replace(r.LastErr)
		if len(e) > 80 {
			e = e[:80]
		}
		if r.Outcome == "applied" {
			e = ""
		}
		fmt.Fprintf(w, "%s,%s,%s,%.3f,%.3f,%.3f,%d,%d,%s,%d,%s\n", r.Req, r.Actor, r.Op, r.Intended, r.Sent, r.Replied, r.Idx, r.Term, r.Outcome, r.Attempts, e)
	}
	w.Flush()
	return zw.Close()
}

// readReqLog reads a log written by writeLog.
func readReqLog(path string) (t0ms int64, recs []*reqRec, err error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, nil, err
	}
	defer f.Close()
	zr, err := gzip.NewReader(f)
	if err != nil {
		return 0, nil, err
	}
	sc := bufio.NewScanner(zr)
	sc.Buffer(make([]byte, 1<<20), 1<<20)
	for sc.Scan() {
		l := sc.Text()
		if strings.HasPrefix(l, "# t0_unix_ms=") {
			t0ms, _ = strconv.ParseInt(strings.TrimPrefix(l, "# t0_unix_ms="), 10, 64)
			continue
		}
		if strings.HasPrefix(l, "req,") || l == "" {
			continue
		}
		f := strings.Split(l, ",")
		if len(f) < 10 {
			continue
		}
		r := &reqRec{Req: f[0], Actor: f[1], Op: f[2], Outcome: f[8]}
		r.Intended, _ = strconv.ParseFloat(f[3], 64)
		r.Sent, _ = strconv.ParseFloat(f[4], 64)
		r.Replied, _ = strconv.ParseFloat(f[5], 64)
		r.Idx, _ = strconv.ParseUint(f[6], 10, 64)
		r.Term, _ = strconv.ParseUint(f[7], 10, 64)
		r.Attempts, _ = strconv.Atoi(f[9])
		if len(f) > 10 {
			r.LastErr = f[10]
		}
		recs = append(recs, r)
	}
	return t0ms, recs, sc.Err()
}

func pct(xs []float64, q float64) float64 {
	if len(xs) == 0 {
		return math.NaN()
	}
	s := append([]float64(nil), xs...)
	sort.Float64s(s)
	i := int(math.Ceil(q*float64(len(s)))) - 1
	if i < 0 {
		i = 0
	}
	return s[i]
}

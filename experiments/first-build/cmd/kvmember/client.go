package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

var client = &http.Client{
	Timeout:   20 * time.Second,
	Transport: &http.Transport{MaxIdleConnsPerHost: 256},
}

// base returns the running member's URL, from the address file it writes
// once it leads.
func base(dir string) (string, error) {
	b, err := os.ReadFile(filepath.Join(dir, "kvmember.addr"))
	if err != nil {
		return "", fmt.Errorf("no running member in %s: %w", dir, err)
	}
	return "http://" + string(b), nil
}

func dirFlag(name string, args []string) (*flag.FlagSet, *string) {
	fs := flag.NewFlagSet(name, flag.ExitOnError)
	return fs, fs.String("dir", "", "member directory")
}

func call(method, url, body string, out any) error {
	req, err := http.NewRequest(method, url, strings.NewReader(body))
	if err != nil {
		return err
	}
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return err
	}
	if resp.StatusCode != 200 {
		return fmt.Errorf("%s: %s", resp.Status, strings.TrimSpace(string(b)))
	}
	return json.Unmarshal(b, out)
}

func proposeOne(dir, payload string) (member.Reply, error) {
	var r member.Reply
	u, err := base(dir)
	if err != nil {
		return r, err
	}
	err = call("POST", u+"/propose", payload, &r)
	return r, err
}

func getStatus(dir string) (member.Status, error) {
	var s member.Status
	u, err := base(dir)
	if err != nil {
		return s, err
	}
	err = call("GET", u+"/status", "", &s)
	return s, err
}

// record is what a proposer learned of one put.
type record struct {
	key     string
	outcome string // ack, failed or lost
	index   uint64
	latency time.Duration
}

// propose sends puts open loop: each at its intended time, whether or not
// earlier ones have been answered, with latency counted from that time.
func propose(args []string) error {
	fs, dir := dirFlag("propose", args)
	n := fs.Int("n", 200, "puts to send")
	rate := fs.Int("rate", 100, "puts a second")
	prefix := fs.String("prefix", "k", "key prefix")
	out := fs.String("out", "", "file to record each key's outcome in")
	fs.Parse(args)
	u, err := base(*dir)
	if err != nil {
		return err
	}
	recs := make([]record, *n)
	var wg sync.WaitGroup
	start := time.Now().Add(20 * time.Millisecond)
	for i := range *n {
		at := start.Add(time.Duration(i) * time.Second / time.Duration(*rate))
		time.Sleep(time.Until(at))
		wg.Go(func() {
			key := fmt.Sprintf("%s-%05d", *prefix, i)
			var r member.Reply
			err := call("POST", u+"/propose", "put "+key+" v", &r)
			rec := record{key: key, outcome: "ack", index: r.Index, latency: time.Since(at)}
			switch {
			case err != nil:
				rec.outcome = "lost"
			case r.Failed != "":
				rec.outcome = "failed"
			}
			recs[i] = rec
		})
	}
	wg.Wait()

	var lat []time.Duration
	count := map[string]int{}
	var w strings.Builder
	for _, r := range recs {
		count[r.outcome]++
		fmt.Fprintf(&w, "%s %s %d\n", r.key, r.outcome, r.index)
		if r.outcome == "ack" {
			lat = append(lat, r.latency)
		}
	}
	if *out != "" {
		if err := os.WriteFile(*out, []byte(w.String()), 0o644); err != nil {
			return err
		}
	}
	fmt.Printf("sent %d at %d a second: acknowledged %d, failed %d, lost %d", *n, *rate, count["ack"], count["failed"], count["lost"])
	if len(lat) > 0 {
		slices.Sort(lat)
		pct := func(p int) float64 { return float64(lat[min(len(lat)-1, len(lat)*p/100)].Microseconds()) / 1000 }
		fmt.Printf("; latency p50 %.1f ms, p99 %.1f ms, max %.1f ms", pct(50), pct(99), float64(lat[len(lat)-1].Microseconds())/1000)
	}
	fmt.Println()
	return nil
}

// check reads every recorded key back through the log, with read-only
// check entries, and holds each to its record.
func check(args []string) error {
	fs, dir := dirFlag("check", args)
	fs.Parse(args)
	var recs []record
	for _, file := range fs.Args() {
		f, err := os.Open(file)
		if err != nil {
			return err
		}
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			p := strings.Fields(sc.Text())
			if len(p) != 3 {
				continue
			}
			idx, _ := strconv.ParseUint(p[2], 10, 64)
			recs = append(recs, record{key: p[0], outcome: p[1], index: idx})
		}
		f.Close()
	}
	type row struct{ idx, applies uint64 }
	rows := map[string]row{}
	for lo := 0; lo < len(recs); lo += 500 {
		keys := []string{"check"}
		for _, r := range recs[lo:min(lo+500, len(recs))] {
			keys = append(keys, r.key)
		}
		reply, err := proposeOne(*dir, strings.Join(keys, " "))
		if err != nil {
			return err
		}
		if reply.Failed != "" {
			return errors.New("check entry failed: " + reply.Failed)
		}
		for _, line := range strings.Split(strings.TrimSpace(string(reply.Result)), "\n") {
			var key string
			var r row
			fmt.Sscan(line, &key, &r.idx, &r.applies)
			rows[key] = r
		}
	}

	var bad []string
	var acked, failed, lost, once, never, twice int
	for _, rec := range recs {
		got := rows[rec.key]
		if got.applies > 1 {
			twice++
		}
		switch rec.outcome {
		case "ack":
			acked++
			if got.applies != 1 || got.idx != rec.index {
				bad = append(bad, fmt.Sprintf("%s: acknowledged at %d, but applied %d times, last at %d", rec.key, rec.index, got.applies, got.idx))
			}
		case "failed":
			failed++
			if got.applies != 0 {
				bad = append(bad, fmt.Sprintf("%s: failed, but its row is there", rec.key))
			}
		default:
			lost++
			switch got.applies {
			case 0:
				never++
			case 1:
				once++
			}
		}
	}
	if twice > 0 {
		bad = append(bad, fmt.Sprintf("%d keys applied more than once", twice))
	}
	fmt.Printf("acknowledged %d, each applied once at its index; unacknowledged %d: %d applied once, %d never, %d twice", acked, lost, once, never, twice)
	if failed > 0 {
		fmt.Printf("; failed %d, none applied", failed)
	}
	fmt.Println()
	if len(bad) > 0 {
		for _, b := range bad[:min(10, len(bad))] {
			fmt.Println("  " + b)
		}
		return fmt.Errorf("%d keys do not match their records", len(bad))
	}

	// The check entries were the last proposals: the member settles with
	// every entry it holds applied.
	var st member.Status
	for range 50 {
		var err error
		if st, err = getStatus(*dir); err != nil {
			return err
		}
		if st.Applied == st.Commit && st.Commit == st.LastIndex {
			fmt.Printf("applied = commit = last log index = %d\n", st.Applied)
			return nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("applied %d, commit %d, last log index %d do not meet", st.Applied, st.Commit, st.LastIndex)
}

func send(args []string) error {
	fs, dir := dirFlag("send", args)
	fs.Parse(args)
	r, err := proposeOne(*dir, strings.Join(fs.Args(), " "))
	if err != nil {
		return err
	}
	if r.Failed != "" {
		fmt.Printf("entry %d failed: %q\n", r.Index, r.Failed)
	} else {
		fmt.Printf("entry %d applied: %s\n", r.Index, strings.TrimSpace(string(r.Result)))
	}
	return nil
}

func subscribe(args []string) error {
	fs, dir := dirFlag("subscribe", args)
	from := fs.Uint64("from", 1, "first index")
	fs.Parse(args)
	st, err := getStatus(*dir)
	if err != nil {
		return err
	}
	u, _ := base(*dir)
	var s subscription
	if err := call("GET", fmt.Sprintf("%s/subscribe?from=%d&to=%d", u, *from, st.Applied), "", &s); err != nil {
		return err
	}
	if s.Gaps > 0 || s.Count != st.Applied-*from+1 || s.Last != st.Applied {
		return fmt.Errorf("subscription from %d: %d entries to %d with %d gaps; applied is %d", *from, s.Count, s.Last, s.Gaps, st.Applied)
	}
	fmt.Printf("subscription from %d: %d entries, no gap\n", *from, s.Count)
	for _, f := range s.Failed {
		fmt.Printf("entry %d failed: %q\n", f.Index, f.Reason)
	}
	return nil
}

func snapshot(args []string) error {
	fs, dir := dirFlag("snapshot", args)
	fs.Parse(args)
	u, err := base(*dir)
	if err != nil {
		return err
	}
	var idx uint64
	if err := call("POST", u+"/snapshot", "", &idx); err != nil {
		return err
	}
	st, err := getStatus(*dir)
	if err != nil {
		return err
	}
	fmt.Printf("snapshot at %d; log now %d..%d\n", idx, st.FirstIndex, st.LastIndex)
	return nil
}

// status prints one name=value a line, for the script to pick from.
func status(args []string) error {
	fs, dir := dirFlag("status", args)
	fs.Parse(args)
	st, err := getStatus(*dir)
	if err != nil {
		return err
	}
	fmt.Printf("leader=%d\nterm=%d\nvoters=%v\napplied=%d\ncommit=%d\nfirst=%d\nlast=%d\nsnapshot=%d\n",
		st.Leader, st.Term, st.Voters, st.Applied, st.Commit, st.FirstIndex, st.LastIndex, st.Snapshot)
	fmt.Printf("wal_frames=%d\nwal_peak=%d\nwal_restarts=%d\ncheckpoints_background=%d\ncheckpoints_apply_loop=%d\ncheckpoints_restart=%d\ncheckpoints_backstop=%d\ndb_syncs=%d\nlog_sync=%s\npragmas=%s\n",
		st.WALFrames, st.WALPeak, st.WALRestarts, st.CheckpointsBackground, st.CheckpointsApplyLoop, st.CheckpointsRestart, st.CheckpointsBackstop, st.DBSyncs, st.LogSync, st.Pragmas)
	return nil
}

// Command loadgen drives a member that speaks kvmember's HTTP contract (POST /propose, the
// address in DIR/kvmember.addr): kvmember itself or rstore. C workers each send "put KEY VALUE"
// with a fresh key, one at a time, for a duration. Each outcome is written to the acks file:
// "KEY ack INDEX" when the member answered, "KEY unknown 0" when the request failed (the member
// was killed). It keeps going across restarts, re-reading the address file.
//
// With --addrs it drives a cluster instead: it sends to the member it believes leads, follows a
// 421 "leader N" answer, and tries the next member on any other failure. A write whose outcome is
// unknown is never retried under the same key, so a key applied twice is the store's doing. It
// prints the gaps between acknowledgements longer than 200 ms.
//
//	loadgen --dir D --c 64 --dur 10s --prefix p --out acks.txt
//	loadgen --addrs 1=IP:7000,2=IP:7000,3=IP:7000 --c 32 --dur 30s --prefix p --out acks.txt
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	dir := flag.String("dir", "", "member directory holding kvmember.addr")
	c := flag.Int("c", 1, "concurrent workers, each with one request in flight")
	dur := flag.Duration("dur", 10*time.Second, "how long to send")
	prefix := flag.String("prefix", "k", "key prefix")
	out := flag.String("out", "", "acks file")
	vsize := flag.Int("value", 16, "value bytes")
	addrs := flag.String("addrs", "", "cluster members, ID=HOST:PORT,...")
	timeout := flag.Duration("timeout", 30*time.Second, "per-request timeout")
	flag.Parse()

	type member struct {
		id   string
		addr string
	}
	var members []member
	for _, kv := range strings.Split(*addrs, ",") {
		if id, a, ok := strings.Cut(kv, "="); ok {
			members = append(members, member{id, a})
		}
	}
	var leader atomic.Int64 // index into members
	var redirects, refused atomic.Int64

	var addr atomic.Value
	readAddr := func() string {
		b, err := os.ReadFile(filepath.Join(*dir, "kvmember.addr"))
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(b))
	}
	if len(members) > 0 {
		addr.Store("")
	} else {
		for addr.Store(readAddr()); addr.Load().(string) == ""; addr.Store(readAddr()) {
			time.Sleep(20 * time.Millisecond)
		}
	}
	tr := &http.Transport{MaxIdleConnsPerHost: *c, MaxConnsPerHost: *c, DisableCompression: true}
	if len(members) > 0 {
		tr.MaxConnsPerHost = 0
	}
	cl := &http.Client{Transport: tr, Timeout: *timeout}

	f, err := os.Create(*out)
	if err != nil {
		panic(err)
	}
	w := bufio.NewWriterSize(f, 1<<20)
	var mu sync.Mutex
	val := strings.Repeat("v", *vsize)
	deadline := time.Now().Add(*dur)
	lat := make([][]time.Duration, *c)
	var acked, failed atomic.Int64
	var ackTimes []int64
	var wg sync.WaitGroup
	start := time.Now()
	for i := 0; i < *c; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			for n := 0; time.Now().Before(deadline); n++ {
				key := fmt.Sprintf("%s-%d-%d", *prefix, i, n)
				t0 := time.Now()
				target := addr.Load().(string)
				li := leader.Load()
				if len(members) > 0 {
					target = members[li].addr
				}
				resp, err := cl.Post("http://"+target+"/propose", "text/plain", bytes.NewBufferString("put "+key+" "+val))
				line := key + " unknown 0\n"
				ok := false
				if err == nil {
					body, rerr := io.ReadAll(resp.Body)
					resp.Body.Close()
					var r struct {
						Index  uint64
						Failed string
					}
					if rerr == nil && resp.StatusCode == 200 && json.Unmarshal(body, &r) == nil && r.Failed == "" {
						line = fmt.Sprintf("%s ack %d\n", key, r.Index)
						ok = true
					} else if len(members) > 0 && resp.StatusCode == 421 {
						// Refused before it was proposed: the outcome is known, nothing written.
						redirects.Add(1)
						id := strings.TrimSpace(strings.TrimPrefix(string(body), "leader "))
						for j, m := range members {
							if m.id == id {
								leader.CompareAndSwap(li, int64(j))
							}
						}
					} else if len(members) > 0 && resp.StatusCode == 503 {
						refused.Add(1)
					}
				}
				if ok {
					lat[i] = append(lat[i], time.Since(t0))
					acked.Add(1)
				} else {
					failed.Add(1)
					if len(members) > 0 {
						if err != nil || (resp != nil && resp.StatusCode != 421) {
							leader.CompareAndSwap(li, (li+1)%int64(len(members)))
						}
						time.Sleep(20 * time.Millisecond)
					} else {
						time.Sleep(50 * time.Millisecond)
						if a := readAddr(); a != "" {
							addr.Store(a)
						}
					}
				}
				mu.Lock()
				w.WriteString(line)
				if ok {
					ackTimes = append(ackTimes, time.Since(start).Nanoseconds())
				}
				mu.Unlock()
			}
		}(i)
	}
	wg.Wait()
	el := time.Since(start)
	w.Flush()
	f.Close()
	var all []time.Duration
	for _, l := range lat {
		all = append(all, l...)
	}
	sort.Slice(all, func(a, b int) bool { return all[a] < all[b] })
	q := func(p float64) time.Duration {
		if len(all) == 0 {
			return 0
		}
		return all[int(float64(len(all)-1)*p)]
	}
	fmt.Printf("c=%d %s: acknowledged %d, failed %d, %.0f commits/s, p50 %s, p99 %s, max %s\n",
		*c, el.Round(time.Millisecond), acked.Load(), failed.Load(), float64(acked.Load())/el.Seconds(),
		q(0.5).Round(time.Microsecond), q(0.99).Round(time.Microsecond), q(1).Round(time.Microsecond))
	if len(members) > 0 {
		sort.Slice(ackTimes, func(a, b int) bool { return ackTimes[a] < ackTimes[b] })
		var maxGap, at int64
		for j := 1; j < len(ackTimes); j++ {
			g := ackTimes[j] - ackTimes[j-1]
			if g > 200*int64(time.Millisecond) {
				fmt.Printf("  gap %s with no acknowledgement, from %s\n", time.Duration(g).Round(time.Millisecond), time.Duration(ackTimes[j-1]).Round(time.Millisecond))
			}
			if g > maxGap {
				maxGap, at = g, ackTimes[j-1]
			}
		}
		fmt.Printf("  longest gap %s from %s; redirects %d, refused 503 %d\n", time.Duration(maxGap).Round(time.Millisecond), time.Duration(at).Round(time.Millisecond), redirects.Load(), refused.Load())
	}
}

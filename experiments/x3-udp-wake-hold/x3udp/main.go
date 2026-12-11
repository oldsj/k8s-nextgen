// x3udp is the one binary of experiment x3: can the node hold a client's first UDP datagram
// while a stopped server wakes in a sandbox, and deliver it so the client connects?
//
//	x3udp server -listen 0.0.0.0:19132 [-delay 5s] [-mem 256]   the workload: a UDP echo server
//	x3udp client -to 172.31.0.1:19132 [-interval 500ms] ...      a client that resends until answered
//	x3udp probe  -target 10.78.0.2:19132                         one readiness probe: answered, refused or silent
//	x3udp fwd    -listen ... -target ... -wake CMD               shape (a): the hold in a userspace forwarder
//	x3udp nfq    -queue 0 -target ... -wake CMD                  shape (b): the kernel holds the datagram (NFQUEUE)
//
// Times in logs are Unix seconds with microseconds, from one clock: everything runs on one machine.
package main

import (
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: x3udp server|client|probe|fwd|nfq [flags]")
		os.Exit(2)
	}
	args := os.Args[2:]
	switch os.Args[1] {
	case "server":
		server(args)
	case "client":
		client(args)
	case "probe":
		probeCmd(args)
	case "fwd":
		fwd(args)
	case "nfq":
		nfq(args)
	default:
		fmt.Fprintln(os.Stderr, "unknown command", os.Args[1])
		os.Exit(2)
	}
}

func stamp() string { return fmt.Sprintf("%.6f", float64(time.Now().UnixNano())/1e9) }

func logf(format string, a ...any) {
	fmt.Fprintf(os.Stdout, "%s %s\n", stamp(), fmt.Sprintf(format, a...))
}

// event writes one JSON line to stderr: the forwarder's and the helper's record.
func event(ev string, kv ...any) {
	m := map[string]any{"t": float64(time.Now().UnixNano()) / 1e9, "ev": ev}
	for i := 0; i+1 < len(kv); i += 2 {
		m[fmt.Sprint(kv[i])] = kv[i+1]
	}
	b, _ := json.Marshal(m)
	fmt.Fprintln(os.Stderr, string(b))
}

func mustAddr(s string) *net.UDPAddr {
	a, err := net.ResolveUDPAddr("udp4", s)
	if err != nil {
		fmt.Fprintln(os.Stderr, "address", s, err)
		os.Exit(2)
	}
	return a
}

// ---- the workload

// server answers every datagram with what it saw: the sender's address, the length, a hash and
// the sequence number the client put in it. "-delay" and "-mem" make it a stand-in for a game
// server that loads a world before it binds its port; "-touch" makes it read that world before
// every reply, the worst case after a restore whose image is still loading.
func server(args []string) {
	fs := flag.NewFlagSet("server", flag.ExitOnError)
	listen := fs.String("listen", "0.0.0.0:19132", "")
	delay := fs.Duration("delay", 0, "time spent loading before the port is bound")
	mem := fs.Int("mem", 0, "MiB allocated and touched while loading")
	exit := fs.Int("exit", -1, "exit with this code at once, a server that fails to start")
	touch := fs.Bool("touch", false, "read every page of -mem before each reply, as a server that walks its whole world")
	fs.Parse(args)
	logf("server start pid=%d delay=%s mem=%dMiB", os.Getpid(), *delay, *mem)
	if *exit >= 0 {
		logf("server exits %d", *exit)
		os.Exit(*exit)
	}
	time.Sleep(*delay)
	ballast = make([][]byte, 0, *mem)
	for i := 0; i < *mem; i++ {
		b := make([]byte, 1<<20)
		for j := 0; j < len(b); j += 4096 {
			b[j] = byte(i) | 1 // never a zero page, which a checkpoint leaves out
		}
		ballast = append(ballast, b)
	}
	c, err := net.ListenUDP("udp4", mustAddr(*listen))
	if err != nil {
		logf("server listen: %v", err)
		os.Exit(1)
	}
	logf("server ready listen=%s", *listen)
	buf := make([]byte, 65536)
	counts := map[string]int{}
	for {
		n, src, err := c.ReadFromUDP(buf)
		if err != nil {
			logf("server read: %v", err)
			continue
		}
		d := buf[:n]
		if *touch {
			var x byte
			for _, b := range ballast {
				for j := 0; j < len(b); j += 4096 {
					x ^= b[j]
				}
			}
			touchSink += int(x)
		}
		counts[src.String()]++
		sum := sha256.Sum256(d)
		f := strings.Fields(string(d[:min(n, 64)]))
		seq, big := "-", 0
		if len(f) >= 3 && f[0] == "X3" {
			seq = f[2]
		}
		if len(f) >= 5 && f[3] == "BIG" {
			big, _ = strconv.Atoi(f[4])
		}
		reply := []byte(fmt.Sprintf("ECHO from=%s len=%d sum=%x seq=%s n=%d ", src, n, sum[:4], seq, counts[src.String()]))
		if big > len(reply) && big <= 65507 {
			pad := make([]byte, big-len(reply))
			for i := range pad {
				pad[i] = 'y'
			}
			reply = append(reply, pad...)
		}
		if _, err := c.WriteToUDP(reply, src); err != nil {
			logf("server write to %s: %v", src, err)
		}
		logf("in from=%s len=%d seq=%s n=%d", src, n, seq, counts[src.String()])
	}
}

// ballast is the stand-in's loaded world, kept reachable so its memory stays touched.
var ballast [][]byte

// touchSink keeps the reads of -touch from being optimised away.
var touchSink int

// ---- the client

type result struct {
	ID              string  `json:"id"`
	To              string  `json:"to"`
	Size            int     `json:"size"`
	FirstReplyMs    float64 `json:"first_reply_ms"` // from the first send; -1: none
	Sends           int     `json:"sends"`
	SendsBefore     int     `json:"sends_before_reply"`
	Replies         int     `json:"replies"`
	SeqsAnswered    int     `json:"seqs_answered"`
	FirstSeqReplied string  `json:"first_seq_replied"`
	ReplySrcOK      bool    `json:"reply_src_ok"` // every reply came from the address and port sent to
	ReplySrc        string  `json:"reply_src"`
	ServerSaw       string  `json:"server_saw"` // the sender's address as the server saw it
	LenOK           bool    `json:"len_ok"`     // the server saw the length sent and the hash matched
	ReplyBytes      int     `json:"reply_bytes"`
	GaveUp          bool    `json:"gave_up"`
}

// client sends "X3 <id> <seq>" padded to -size and resends it every -interval until a reply
// comes or -giveup passes, as a game client resends its first datagram. With -count it sends
// exactly that many at the interval, answered or not, and then waits -linger for replies.
func client(args []string) {
	fs := flag.NewFlagSet("client", flag.ExitOnError)
	to := fs.String("to", "", "")
	id := fs.String("id", "c1", "")
	bind := fs.String("bind", "", "local address")
	interval := fs.Duration("interval", 500*time.Millisecond, "")
	giveup := fs.Duration("giveup", 30*time.Second, "")
	size := fs.Int("size", 64, "")
	count := fs.Int("count", 0, "")
	big := fs.Int("big", 0, "ask for a reply of this many bytes")
	linger := fs.Duration("linger", 2*time.Second, "")
	fs.Parse(args)
	dst := mustAddr(*to)
	var laddr *net.UDPAddr
	if *bind != "" {
		laddr = mustAddr(*bind)
	}
	c, err := net.ListenUDP("udp4", laddr)
	if err != nil {
		fmt.Fprintln(os.Stderr, "listen:", err)
		os.Exit(1)
	}
	res := result{ID: *id, To: dst.String(), Size: *size, FirstReplyMs: -1, ReplySrcOK: true}
	type reply struct {
		at   time.Time
		src  *net.UDPAddr
		body string
		n    int
	}
	replies := make(chan reply, 1024)
	go func() {
		buf := make([]byte, 65536)
		for {
			n, src, err := c.ReadFromUDP(buf)
			if err != nil {
				return
			}
			replies <- reply{time.Now(), src, string(buf[:min(n, 200)]), n}
		}
	}()
	sums := map[string]string{} // seq -> the hash of what was sent
	payload := func(seq int) []byte {
		h := fmt.Sprintf("X3 %s %d ", *id, seq)
		if *big > 0 {
			h += fmt.Sprintf("BIG %d ", *big)
		}
		p := []byte(h)
		for len(p) < *size {
			p = append(p, 'x')
		}
		s := sha256.Sum256(p)
		sums[strconv.Itoa(seq)] = fmt.Sprintf("%x", s[:4])
		return p
	}
	seqs := map[string]bool{}
	lenOK := true
	take := func(r reply, start time.Time) {
		res.Replies++
		if r.src.String() != dst.String() {
			res.ReplySrcOK = false
		}
		res.ReplySrc = r.src.String()
		res.ReplyBytes = r.n
		kv := map[string]string{}
		for _, f := range strings.Fields(r.body) {
			if k, v, ok := strings.Cut(f, "="); ok {
				kv[k] = v
			}
		}
		res.ServerSaw = kv["from"]
		if kv["len"] != strconv.Itoa(*size) || kv["sum"] != sums[kv["seq"]] {
			lenOK = false
		}
		if !seqs[kv["seq"]] {
			seqs[kv["seq"]] = true
		}
		if res.FirstReplyMs < 0 {
			res.FirstReplyMs = float64(r.at.Sub(start).Microseconds()) / 1000
			res.SendsBefore = res.Sends
			res.FirstSeqReplied = kv["seq"]
		}
	}
	start := time.Now()
	if *count > 0 {
		for i := 1; i <= *count; i++ {
			c.WriteToUDP(payload(i), dst)
			res.Sends++
			wait := time.After(*interval)
		drain:
			for {
				select {
				case r := <-replies:
					take(r, start)
				case <-wait:
					break drain
				}
			}
		}
		end := time.After(*linger)
	lingerLoop:
		for {
			select {
			case r := <-replies:
				take(r, start)
			case <-end:
				break lingerLoop
			}
		}
	} else {
		stop := time.After(*giveup)
		seq := 0
	loop:
		for {
			seq++
			c.WriteToUDP(payload(seq), dst)
			res.Sends++
			wait := time.After(*interval)
			select {
			case r := <-replies:
				take(r, start)
				// a moment for the replies to the other held datagrams
				end := time.After(300 * time.Millisecond)
				for {
					select {
					case r := <-replies:
						take(r, start)
					case <-end:
						break loop
					}
				}
			case <-wait:
			case <-stop:
				res.GaveUp = true
				break loop
			}
		}
	}
	res.SeqsAnswered = len(seqs)
	res.LenOK = lenOK && res.Replies > 0
	b, _ := json.Marshal(res)
	fmt.Println(string(b))
}

// ---- readiness

// probeOnce sends one zero-length datagram from a connected socket and reads for wait:
// "answered" (anything came back), "refused" (an ICMP port unreachable came back: nothing is
// bound there yet) or "silent". A connected UDP socket is what reports the ICMP error.
func probeOnce(target *net.UDPAddr, wait time.Duration) string {
	c, err := net.DialUDP("udp4", nil, target)
	if err != nil {
		return "error"
	}
	defer c.Close()
	if _, err := c.Write([]byte{}); err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) {
			return "refused"
		}
		return "error"
	}
	c.SetReadDeadline(time.Now().Add(wait))
	buf := make([]byte, 2048)
	_, err = c.Read(buf)
	switch {
	case err == nil:
		return "answered"
	case errors.Is(err, syscall.ECONNREFUSED):
		return "refused"
	default:
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return "silent"
		}
		return "error"
	}
}

// waitReady probes until the port answers, or is silent twice running (bound by a server that
// does not answer an empty datagram), or the deadline passes. A refusal means not bound yet.
// Silence is also what a sandbox that has stopped gives (runsc took the namespace's address and
// nothing answers for it any more), so before silence counts as bound, alive must say the
// workload still runs; a workload that has stopped ends the wait as a failure at once.
func waitReady(target *net.UDPAddr, deadline time.Time, alive func() bool) (ok bool, probes, refused int) {
	silent := 0
	for time.Now().Before(deadline) {
		probes++
		switch probeOnce(target, 30*time.Millisecond) {
		case "answered":
			return true, probes, refused
		case "silent":
			if alive != nil && !alive() {
				return false, probes, refused
			}
			silent++
			if silent >= 2 {
				return true, probes, refused
			}
		case "refused":
			refused++
			silent = 0
			time.Sleep(10 * time.Millisecond)
		default:
			silent = 0
			time.Sleep(10 * time.Millisecond)
		}
	}
	return false, probes, refused
}

func probeCmd(args []string) {
	fs := flag.NewFlagSet("probe", flag.ExitOnError)
	target := fs.String("target", "", "")
	n := fs.Int("n", 1, "probes; with -until, the most")
	wait := fs.Duration("wait", 200*time.Millisecond, "")
	every := fs.Duration("every", 0, "pause between probes")
	until := fs.String("until", "", "stop at the first probe with this outcome")
	fs.Parse(args)
	t := mustAddr(*target)
	start := time.Now()
	for i := 0; i < *n; i++ {
		r := probeOnce(t, *wait)
		fmt.Printf("%.1f %s\n", ms(time.Since(start)), r)
		if r == *until {
			return
		}
		time.Sleep(*every)
	}
	if *until != "" {
		os.Exit(1)
	}
}

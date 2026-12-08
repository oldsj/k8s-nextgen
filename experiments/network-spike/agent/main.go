package main

import (
	"bufio"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.zx2c4.com/wireguard/wgctrl"
)

func main() {
	log.SetFlags(log.Ltime | log.Lmicroseconds)
	if len(os.Args) < 2 {
		log.Fatal("usage: agent wgls|keygen|keyx|echo|probe|tcpclient|ctl|resolver|relay|espudp ...")
	}
	args := os.Args[2:]
	switch os.Args[1] {
	case "wgls":
		c, err := wgctrl.New()
		must(err)
		d, err := c.Device("wg0")
		must(err)
		for _, p := range d.Peers {
			fmt.Printf("peer %s endpoint %v allowed %v lastHandshake %v psk=%v\n", p.PublicKey, p.Endpoint, p.AllowedIPs, p.LastHandshakeTime.Format(time.RFC3339), p.PresharedKey != [32]byte{})
		}
	case "keygen":
		cmdKeygen(args)
	case "keyx":
		cmdKeyx(args)
	case "echo":
		cmdEcho(args)
	case "probe":
		cmdProbe(args)
	case "tcpclient":
		cmdTCPClient(args)
	case "ctl":
		cmdCtl(args)
	case "resolver":
		cmdResolver(args)
	case "relay":
		cmdRelay(args)
	case "espudp":
		cmdESPUDP(args)
	default:
		log.Fatal("unknown command")
	}
}

// echo: UDP echo that answers "<seq> <name>" and a TCP line echo, both bound to -addr.
func cmdEcho(args []string) {
	fs := flag.NewFlagSet("echo", flag.ExitOnError)
	addr := fs.String("addr", "", "address to bind")
	port := fs.Int("port", 9000, "")
	name, _ := os.Hostname()
	fs.StringVar(&name, "name", name, "")
	fs.Parse(args)
	hp := net.JoinHostPort(*addr, fmt.Sprint(*port))
	uc, err := net.ListenPacket("udp", hp)
	must(err)
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := uc.ReadFrom(buf)
			if err != nil {
				continue
			}
			uc.WriteTo([]byte(strings.TrimSpace(string(buf[:n]))+" "+name), from)
		}
	}()
	ln, err := net.Listen("tcp", hp)
	must(err)
	log.Printf("echo %s on %s", name, hp)
	for {
		c, err := ln.Accept()
		if err != nil {
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			r := bufio.NewReader(c)
			for {
				l, err := r.ReadString('\n')
				if err != nil {
					return
				}
				c.Write([]byte(strings.TrimSpace(l) + " " + name + "\n"))
			}
		}(c)
	}
}

// probe: UDP sequence probes every -i to -to from -from; reports losses, longest gap and
// every change of the answering node, with timestamps.
func cmdProbe(args []string) {
	fs := flag.NewFlagSet("probe", flag.ExitOnError)
	from := fs.String("from", "", "")
	to := fs.String("to", "", "")
	port := fs.Int("port", 9000, "")
	iv := fs.Duration("i", time.Millisecond, "")
	dur := fs.Duration("d", 10*time.Second, "")
	fs.Parse(args)
	la := &net.UDPAddr{IP: net.ParseIP(*from)}
	ra := &net.UDPAddr{IP: net.ParseIP(*to), Port: *port}
	c, err := net.DialUDP("udp", la, ra)
	must(err)
	var mu sync.Mutex
	sent := map[int]time.Time{}
	got := 0
	var lastReply time.Time
	var maxGap time.Duration
	var maxGapEnd time.Time
	lastNode := ""
	start := time.Now()
	go func() {
		buf := make([]byte, 2048)
		for {
			n, err := c.Read(buf)
			if err != nil {
				continue
			}
			now := time.Now()
			var seq int
			var node string
			fmt.Sscanf(string(buf[:n]), "%d %s", &seq, &node)
			mu.Lock()
			if _, ok := sent[seq]; ok {
				delete(sent, seq)
				got++
				if !lastReply.IsZero() && now.Sub(lastReply) > maxGap {
					maxGap, maxGapEnd = now.Sub(lastReply), now
				}
				if node != lastNode {
					fmt.Printf("%s answered-by %s (seq %d, last reply from %q at %s, gap %s)\n", now.Format("15:04:05.000000"), node, seq, lastNode, lastReply.Format("15:04:05.000000"), now.Sub(lastReply).Round(time.Microsecond))
					lastNode = node
				}
				lastReply = now
			}
			mu.Unlock()
		}
	}()
	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM)
	t := time.NewTicker(*iv)
	seq := 0
	sendErr := 0
loop:
	for time.Since(start) < *dur {
		select {
		case <-sig:
			break loop
		case <-t.C:
		}
		seq++
		mu.Lock()
		sent[seq] = time.Now()
		mu.Unlock()
		if _, err := c.Write([]byte(fmt.Sprint(seq))); err != nil {
			sendErr++
		}
	}
	time.Sleep(300 * time.Millisecond)
	mu.Lock()
	fmt.Printf("probe sent=%d replies=%d lost=%d send_errors=%d max_gap=%s (ended %s)\n", seq, got, seq-got, sendErr, maxGap.Round(time.Microsecond), maxGapEnd.Format("15:04:05.000000"))
	mu.Unlock()
}

// tcpclient: holds one TCP connection, sends a line every -i, reports when and how it fails.
func cmdTCPClient(args []string) {
	fs := flag.NewFlagSet("tcpclient", flag.ExitOnError)
	from := fs.String("from", "", "")
	to := fs.String("to", "", "")
	port := fs.Int("port", 9000, "")
	iv := fs.Duration("i", 10*time.Millisecond, "")
	dur := fs.Duration("d", 10*time.Second, "")
	fs.Parse(args)
	d := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP(*from)}, Timeout: 3 * time.Second}
	c, err := d.Dial("tcp", net.JoinHostPort(*to, fmt.Sprint(*port)))
	must(err)
	r := bufio.NewReader(c)
	start := time.Now()
	var lastOK time.Time
	n := 0
	for time.Since(start) < *dur {
		c.SetDeadline(time.Now().Add(30 * time.Second))
		if _, err := fmt.Fprintf(c, "%d\n", n); err != nil {
			fmt.Printf("%s tcp write error after %d ok, last ok %s: %v\n", time.Now().Format("15:04:05.000000"), n, lastOK.Format("15:04:05.000000"), err)
			return
		}
		if _, err := r.ReadString('\n'); err != nil {
			fmt.Printf("%s tcp read error after %d ok, last ok %s (%s since): %v\n", time.Now().Format("15:04:05.000000"), n, lastOK.Format("15:04:05.000000"), time.Since(lastOK).Round(time.Millisecond), err)
			return
		}
		lastOK = time.Now()
		n++
		time.Sleep(*iv)
	}
	fmt.Printf("tcp ok for %s, %d round trips\n", *dur, n)
}

package main

import (
	"context"
	"encoding/binary"
	"flag"
	"fmt"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"strings"
	"syscall"
	"time"

	nfqueue "github.com/florianl/go-nfqueue/v2"
	"github.com/mdlayher/netlink"
)

// nfq is shape (b): the kernel holds the datagram. An nftables rule on the node's forward path,
// after the public port is translated to the workload's address, sends datagrams for a sleeping
// workload to a queue. This helper reads the queue: on the first datagram it starts the wake; it
// keeps every packet's verdict until the port is bound, then takes the workload out of the rule
// (-awake) and accepts them. The packets never leave the kernel and are delivered unchanged: the
// workload sees the client's own address, and connection tracking sends replies back from the
// public port. Only the first 64 bytes of each packet are copied up, to read who sent it.
func nfq(args []string) {
	fs := flag.NewFlagSet("nfq", flag.ExitOnError)
	queue := fs.Uint("queue", 0, "")
	target := fs.String("target", "10.78.0.2:19132", "the workload's address and port, for the readiness probe")
	cmd := fs.String("wake", "true", "shell command that starts the workload")
	alive := fs.String("alive", "", "shell command that succeeds while the workload runs")
	awake := fs.String("awake", "true", "shell command that takes the workload out of the queue rule, run before the verdicts")
	mode := fs.String("mode", "hold", "hold, or drop: drop while asleep, as a hook that cannot hold would")
	holdMax := fs.Int("hold", 32, "packets held per client; more are dropped")
	readyTimeout := fs.Duration("ready-timeout", 90*time.Second, "")
	failBackoff := fs.Duration("fail-backoff", 2*time.Second, "")
	fs.Parse(args)
	nf, err := nfqueue.Open(&nfqueue.Config{NfQueue: uint16(*queue), MaxPacketLen: 64, MaxQueueLen: 1024,
		Copymode: nfqueue.NfQnlCopyPacket, WriteTimeout: 50 * time.Millisecond})
	if err != nil {
		event("fatal", "err", err.Error())
		os.Exit(1)
	}
	defer nf.Close()
	_ = nf.SetOption(netlink.NoENOBUFS, true)
	type pkt struct {
		id     uint32
		client string
	}
	var held []pkt
	perClient := map[string]int{}
	in, dropped, accepted, heldMax := map[string]int{}, map[string]int{}, map[string]int{}, map[string]int{}
	order := []string{}
	w := &waker{state: "asleep", target: mustAddr(*target), cmd: *cmd, aliveCmd: *alive, readyTimeout: *readyTimeout, failBackoff: *failBackoff}
	w.release = func() {
		out, err := exec.Command("sh", "-c", *awake).CombinedOutput()
		if err != nil {
			event("awake-cmd", "err", err.Error(), "out", strings.TrimSpace(string(out)))
		}
		n := map[string]int{}
		for _, p := range held {
			nf.SetVerdict(p.id, nfqueue.NfAccept)
			accepted[p.client]++
			n[p.client]++
		}
		for c, k := range n {
			event("release", "client", c, "datagrams", k, "dropped", dropped[c])
		}
		held, perClient = nil, map[string]int{}
	}
	w.fail = func() {
		for _, p := range held {
			nf.SetVerdict(p.id, nfqueue.NfDrop)
			dropped[p.client]++
		}
		if len(held) > 0 {
			event("discard", "datagrams", len(held))
		}
		held, perClient = nil, map[string]int{}
	}
	fn := func(a nfqueue.Attribute) int {
		id := *a.PacketID
		client, n := "?", 0
		if a.Payload != nil {
			client, n = ipv4UDPSource(*a.Payload)
		}
		w.mu.Lock()
		defer w.mu.Unlock()
		if in[client] == 0 {
			order = append(order, client)
			event("first-in", "client", client, "state", w.state, "len", n)
		}
		in[client]++
		switch w.admit() {
		case "pass":
			nf.SetVerdict(id, nfqueue.NfAccept)
			accepted[client]++
		case "drop":
			nf.SetVerdict(id, nfqueue.NfDrop)
			dropped[client]++
		case "hold":
			if *mode == "drop" || perClient[client] >= *holdMax {
				nf.SetVerdict(id, nfqueue.NfDrop)
				dropped[client]++
				break
			}
			held = append(held, pkt{id, client})
			perClient[client]++
			heldMax[client] = max(heldMax[client], perClient[client])
		}
		return 0
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	if err := nf.RegisterWithErrorFunc(ctx, fn, func(e error) int {
		event("nfqueue-error", "err", e.Error())
		return 0
	}); err != nil {
		event("fatal", "err", err.Error())
		os.Exit(1)
	}
	event("listening", "queue", *queue, "target", *target, "mode", *mode, "hold", *holdMax)
	s := make(chan os.Signal, 1)
	signal.Notify(s, syscall.SIGTERM, syscall.SIGINT)
	<-s
	w.mu.Lock()
	for _, c := range order {
		event("flow", "client", c, "in", in[c], "held_max", heldMax[c], "dropped", dropped[c], "delivered", accepted[c])
	}
	w.mu.Unlock()
}

// ipv4UDPSource reads the sender's address and port and the packet's total length from the
// start of an IPv4 packet.
func ipv4UDPSource(p []byte) (string, int) {
	if len(p) < 20 || p[0]>>4 != 4 {
		return "?", len(p)
	}
	ihl := int(p[0]&0x0f) * 4
	total := int(binary.BigEndian.Uint16(p[2:4]))
	src := net.IP(p[12:16]).String()
	if p[9] != 17 || len(p) < ihl+2 {
		return src, total
	}
	return fmt.Sprintf("%s:%d", src, binary.BigEndian.Uint16(p[ihl:ihl+2])), total
}

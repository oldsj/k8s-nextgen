// Package probe checks an instance's declared ports from the node's root namespace
// (plans/stage4.md, "Readiness"): a TCP handshake at the IPv6 address and at the IPv4 address.
// It also reads the ports an instance listens on from /proc/net/tcp inside the sandbox.
package probe

import (
	"net"
	"net/netip"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Every is the agent's probe period, and Timeout one probe's limit. The real agent never
// scales them.
const (
	Every   = time.Second
	Timeout = 500 * time.Millisecond
)

// Result is one port's check.
type Result struct {
	Port      int
	Accepting bool // a handshake completed at the IPv6 address
	Error     string
	IPv4      bool // a handshake completed at the IPv4 address
}

// Ports probes every port at both addresses, all at once, and returns the results in port
// order. A gVisor netstack completes the handshake before the process calls accept, so this
// says the port listens, not that the process answers.
func Ports(v6, v4 netip.Addr, ports []int) []Result {
	out := make([]Result, len(ports))
	var wg sync.WaitGroup
	for i, p := range ports {
		out[i].Port = p
		wg.Add(1)
		go func(r *Result) {
			defer wg.Done()
			if err := dial(v6, r.Port); err != nil {
				r.Error = err.Error()
			} else {
				r.Accepting = true
			}
			if v4.IsValid() && dial(v4, r.Port) == nil {
				r.IPv4 = true
			}
		}(&out[i])
	}
	wg.Wait()
	return out
}

func dial(a netip.Addr, port int) error {
	if !a.IsValid() {
		return &net.AddrError{Err: "no address", Addr: ""}
	}
	c, err := net.DialTimeout("tcp", netip.AddrPortFrom(a, uint16(port)).String(), Timeout)
	if err != nil {
		return err
	}
	return c.Close()
}

// All says whether every result accepted at the IPv6 address. No ports: true.
func All(rs []Result) bool {
	for _, r := range rs {
		if !r.Accepting {
			return false
		}
	}
	return true
}

// Listening parses the output of `cat /proc/net/tcp /proc/net/tcp6` and returns the ports in
// state LISTEN, sorted, each once.
func Listening(procNetTCP string) []int {
	seen := map[int]bool{}
	for _, l := range strings.Split(procNetTCP, "\n") {
		f := strings.Fields(l)
		if len(f) < 4 || f[3] != "0A" { // 0A is LISTEN
			continue
		}
		i := strings.LastIndexByte(f[1], ':')
		if i < 0 {
			continue
		}
		if n, err := strconv.ParseInt(f[1][i+1:], 16, 32); err == nil {
			seen[int(n)] = true
		}
	}
	out := []int{}
	for p := range seen {
		out = append(out, p)
	}
	sort.Ints(out)
	return out
}

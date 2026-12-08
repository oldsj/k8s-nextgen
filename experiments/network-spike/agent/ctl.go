package main

// ctl: a stand-in control plane for Q3. Each node runs "ctl serve"; one node runs "ctl move".
//   claim   X: add X/128 to inst0 and start an echo listener on it (answers with this node's name)
//   release X: stop the listener and remove X from inst0
//   route   X -> node N: one wgctrl call adds X/128 to peer N's AllowedIPs (WireGuard removes it
//           from the previous peer by itself). If peer N does not exist yet, add it (endpoint and
//           keys from the published bundle), run the hybrid exchange, then add the route.

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"os/exec"
	"strings"
	"sync"
	"time"

	"golang.zx2c4.com/wireguard/wgctrl"
	"golang.zx2c4.com/wireguard/wgctrl/wgtypes"
)

type ctlReq struct {
	Op     string   `json:"op"` // claim, release, route, peer
	X      string   `json:"x"`
	Node   string   `json:"node"`   // route: the node that now holds X; peer: node to add
	Extra  []string `json:"extra"`  // peer: allowed IPs for the new peer
	Prefix string   `json:"prefix"` // cluster prefix, for the node address
}

type ctlResp struct {
	OK      bool   `json:"ok"`
	Err     string `json:"err,omitempty"`
	Applied string `json:"applied"` // time the change was in the kernel
	Detail  string `json:"detail,omitempty"`
}

var echoMu sync.Mutex
var echoes = map[string][]func(){}

func startEcho(addr, name string) error {
	hp := net.JoinHostPort(addr, "9000")
	var uc net.PacketConn
	var ln net.Listener
	var err error
	for i := 0; i < 50; i++ { // the address may still be tentative for a moment
		uc, err = net.ListenPacket("udp", hp)
		if err == nil {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err != nil {
		return err
	}
	ln, err = net.Listen("tcp", hp)
	if err != nil {
		uc.Close()
		return err
	}
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := uc.ReadFrom(buf)
			if err != nil {
				return
			}
			uc.WriteTo([]byte(strings.TrimSpace(string(buf[:n]))+" "+name), from)
		}
	}()
	var conns sync.Map
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			conns.Store(c, true)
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
	}()
	echoMu.Lock()
	echoes[addr] = append(echoes[addr], func() {
		uc.Close()
		ln.Close()
		// The process does not move: open connections die with it, silently (no RST sent,
		// as a crashed or frozen process on the old node would leave them).
		conns.Range(func(k, _ any) bool {
			if tc, ok := k.(*net.TCPConn); ok {
				tc.SetLinger(0)
			}
			k.(net.Conn).Close()
			return true
		})
	})
	echoMu.Unlock()
	return nil
}

func run(cmd string) error {
	out, err := exec.Command("sh", "-c", cmd).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s: %v: %s", cmd, err, out)
	}
	return nil
}

func cmdCtl(args []string) {
	if len(args) == 0 {
		log.Fatal("ctl serve|move|call")
	}
	fs := flag.NewFlagSet("ctl", flag.ExitOnError)
	port := fs.Int("port", 7100, "")
	delay := fs.Duration("delay", 0, "serve: apply route changes this much later")
	name := fs.String("name", "", "this node's name")
	x := fs.String("x", "", "address that moves")
	from := fs.String("from", "", "move: old node")
	to := fs.String("to", "", "move: new node")
	routes := fs.String("routes", "", "move: nodes holding a route to x, comma separated")
	prefix := fs.String("prefix", "", "cluster /48 prefix")
	pubs := fs.String("pubs", "/tmp/peers.json", "")
	fs.Parse(args[1:])
	var list []Pub
	must(readJSON(*pubs, &list))
	byNode := map[string]Pub{}
	for _, p := range list {
		byNode[p.Node] = p
	}
	call := func(node string, r ctlReq) (ctlResp, time.Duration) {
		t0 := time.Now()
		c, err := net.DialTimeout("tcp", net.JoinHostPort(byNode[node].Addr, fmt.Sprint(*port)), 3*time.Second)
		if err != nil {
			return ctlResp{Err: err.Error()}, 0
		}
		defer c.Close()
		json.NewEncoder(c).Encode(r)
		var resp ctlResp
		json.NewDecoder(c).Decode(&resp)
		return resp, time.Since(t0)
	}
	switch args[0] {
	case "serve":
		ln, err := net.Listen("tcp", fmt.Sprintf(":%d", *port))
		must(err)
		k := loadKeys("/tmp/keys/static.json", *pubs)
		log.Printf("ctl %s on :%d delay=%s", *name, *port, *delay)
		for {
			c, err := ln.Accept()
			if err != nil {
				continue
			}
			go func(c net.Conn) {
				defer c.Close()
				var r ctlReq
				if json.NewDecoder(c).Decode(&r) != nil {
					return
				}
				resp := ctlResp{OK: true}
				var err error
				switch r.Op {
				case "claim":
					if err = run("ip -6 addr add " + r.X + "/128 dev inst0 nodad"); err == nil {
						err = startEcho(r.X, *name)
					}
				case "release":
					echoMu.Lock()
					for _, f := range echoes[r.X] {
						f()
					}
					delete(echoes, r.X)
					echoMu.Unlock()
					err = run("ip -6 addr del " + r.X + "/128 dev inst0")
				case "peer":
					resp.Detail, err = ensurePeer(k, byNode[r.Node], r.Extra)
				case "route":
					if *delay > 0 {
						time.Sleep(*delay)
					}
					resp.Detail, err = routeTo(k, byNode[r.Node], r.X, r.Prefix)
				}
				if err != nil {
					resp.OK, resp.Err = false, err.Error()
				}
				resp.Applied = time.Now().Format("15:04:05.000000")
				log.Printf("%s %s -> %s: %+v", r.Op, r.X, r.Node, resp)
				json.NewEncoder(c).Encode(resp)
			}(c)
		}
	case "move":
		// The control plane's view of one live move. Times are measured here.
		t0 := time.Now()
		r1, d1 := call(*from, ctlReq{Op: "release", X: *x})
		r2, d2 := call(*to, ctlReq{Op: "claim", X: *x})
		tPush := time.Now()
		fmt.Printf("move %s %s->%s release=%s(%v) claim=%s(%v) push_start=%s\n", *x, *from, *to, d1.Round(time.Microsecond), r1.OK, d2.Round(time.Microsecond), r2.OK, tPush.Format("15:04:05.000000"))
		var wg sync.WaitGroup
		for _, n := range strings.Split(*routes, ",") {
			wg.Add(1)
			go func(n string) {
				defer wg.Done()
				r, d := call(n, ctlReq{Op: "route", X: *x, Node: *to, Prefix: *prefix})
				fmt.Printf("  route at %s: ack after %s, applied %s ok=%v %s %s\n", n, d.Round(time.Microsecond), r.Applied, r.OK, r.Detail, r.Err)
			}(n)
		}
		wg.Wait()
		fmt.Printf("  all routes acknowledged %s after push, %s after release\n", time.Since(tPush).Round(time.Microsecond), time.Since(t0).Round(time.Microsecond))
	case "call":
		// ctl call -node n1 op x node extra...
		rest := fs.Args()
		r := ctlReq{Op: rest[0], X: *x, Node: *to, Prefix: *prefix}
		if len(rest) > 1 {
			r.Extra = rest[1:]
		}
		resp, d := call(*from, r)
		fmt.Printf("%s on %s: %+v in %s\n", r.Op, *from, resp, d.Round(time.Microsecond))
	}
}

// ensurePeer adds peer p if it is missing (endpoint, underlay MTU route, its node address and
// any extra allowed IPs), then runs the hybrid exchange as initiator and forces the first
// handshake. Returns what it did and how long each part took.
func ensurePeer(k *keys, p Pub, extra []string) (string, error) {
	c, err := wgctrl.New()
	if err != nil {
		return "", err
	}
	defer c.Close()
	pk, _ := wgtypes.ParseKey(p.WG)
	d, err := c.Device("wg0")
	if err != nil {
		return "", err
	}
	for _, q := range d.Peers {
		if q.PublicKey == pk {
			return "peer exists", nil
		}
	}
	t0 := time.Now()
	gw, _ := exec.Command("sh", "-c", "ip route show default | awk '{print $3}'").Output()
	if err := run(fmt.Sprintf("ip route replace %s/32 via %s dev eth0 mtu 1370", p.Addr, strings.TrimSpace(string(gw)))); err != nil {
		return "", err
	}
	var aips []net.IPNet
	for _, a := range extra {
		_, n, err := net.ParseCIDR(a)
		if err != nil {
			return "", err
		}
		aips = append(aips, *n)
	}
	ep := &net.UDPAddr{IP: net.ParseIP(p.Addr), Port: 51820}
	if err := c.ConfigureDevice("wg0", wgtypes.Config{Peers: []wgtypes.PeerConfig{{PublicKey: pk, Endpoint: ep, AllowedIPs: aips}}}); err != nil {
		return "", err
	}
	tPeer := time.Since(t0)
	t1 := time.Now()
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(p.Addr, "7000"), 3*time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	counter := uint64(time.Now().UnixNano())
	_, err = k.initiate(conn, p, counter, false, func(psk [32]byte) {
		install(installOpts{dev: "wg0"}, p.WG, psk, counter)
	})
	if err != nil {
		return "", err
	}
	// Wait for the responder's "installed" (keyx serve -ack) so the first handshake cannot race it.
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := readMsg(conn); err != nil {
		return "", fmt.Errorf("no installed message: %v", err)
	}
	return fmt.Sprintf("added peer in %s, exchange+install+ack in %s", tPeer.Round(time.Microsecond), time.Since(t1).Round(time.Microsecond)), nil
}

func routeTo(k *keys, p Pub, x, prefix string) (string, error) {
	t0 := time.Now()
	detail := ""
	// The new holder's node address always rides with its first route.
	nd, err := ensurePeer(k, p, []string{fmt.Sprintf("%s::%s/128", prefix, strings.TrimPrefix(p.Node, "n"))})
	if err != nil {
		return "", err
	}
	if nd != "peer exists" {
		detail = nd + "; "
	}
	c, err := wgctrl.New()
	if err != nil {
		return "", err
	}
	defer c.Close()
	pk, _ := wgtypes.ParseKey(p.WG)
	_, n, _ := net.ParseCIDR(x + "/128")
	err = c.ConfigureDevice("wg0", wgtypes.Config{Peers: []wgtypes.PeerConfig{{PublicKey: pk, UpdateOnly: true, AllowedIPs: []net.IPNet{*n}}}})
	return detail + fmt.Sprintf("route in %s", time.Since(t0).Round(time.Microsecond)), err
}

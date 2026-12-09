// Command nodelink is the independent verifier's driver for the node link's live attacks
// (plans/node-link.md, "Independent verification"). trust_test.go holds the in-process ones.
//
//	nodelink impostor -listen 127.0.0.1:PORT
//	    A plain-HTTP control plane impostor on loopback: it answers the node upgrade, reads the
//	    hello and sends S0110 with stop_all. Nothing in it holds a key or a pin.
//	nodelink crossbind -plain http://127.0.0.1:P -tls https://127.0.0.1:Q -authority PIN -token T -node N -dir AGENTDIR
//	    A hello proven with a TLS connection's binding, sent on the plain loopback link; a
//	    hello proven with an empty binding on a TLS connection; a plain nonce signed with a TLS
//	    binding; then a correct proof on the plain link as the control.
//	nodelink hold -tls IP:PORT -authority PIN -mode silent|slowhdr|slowbody -for 30s
//	    How long the TLS listener lets an unauthenticated, slow client hold a connection.
//	nodelink relay -listen 127.0.0.1:0 -tls IP:PORT -dir CPDIR -token CPDIR.key
//	    A TLS-terminating relay holding a leaf from the real authority (it is given the root
//	    key); an agent pointed at it must not be welcomed.
package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority"
	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: nodelink impostor|crossbind|hold ...")
		os.Exit(2)
	}
	fs := flag.NewFlagSet(os.Args[1], flag.ExitOnError)
	listen := fs.String("listen", "", "")
	plain := fs.String("plain", "", "")
	tlsAddr := fs.String("tls", "", "")
	pin := fs.String("authority", "", "")
	token := fs.String("token", "", "")
	node := fs.String("node", "", "")
	dir := fs.String("dir", "", "")
	mode := fs.String("mode", "", "")
	dur := fs.Duration("for", 30*time.Second, "")
	fs.Parse(os.Args[2:])
	switch os.Args[1] {
	case "impostor":
		impostor(*listen)
	case "crossbind":
		os.Exit(crossbind(*plain, *tlsAddr, *pin, *token, *node, *dir))
	case "hold":
		hold(*tlsAddr, *pin, *mode, *dur)
	case "relay":
		relay(*listen, *tlsAddr, *dir, *token)
	}
}

// relay is a TLS-terminating relay that holds a leaf from the real authority: it is given the
// control plane's directory and root key (-dir, -token as the key's path), as an attacker who
// had stolen the root key would be. The agent's TLS ends at the relay; the relay opens its own
// TLS connection to the control plane and copies bytes both ways, nonce included. The
// agent's proof is bound to its connection to the relay, so the control plane must refuse it.
func relay(listen, to, dir, keyPath string) {
	sp, err := secrets.Open(dir, keyPath)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	seed := sp.AuthoritySeed()
	a, err := authority.New(seed, "relay", 0)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	ln, err := tls.Listen("tcp", listen, a.ServerConfig())
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	fmt.Printf("relay on %s with the pin %s, to %s\n", ln.Addr(), a.Pin(), to)
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer c.Close()
			up, err := tls.Dial("tcp", to, trust.ClientConfig([]string{a.Pin()}))
			if err != nil {
				fmt.Println("relay: upstream:", err)
				return
			}
			defer up.Close()
			fmt.Println("relay: a connection relayed")
			go io.Copy(up, c)
			io.Copy(c, up)
		}()
	}
}

func impostor(addr string) {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		fmt.Println("listen:", err)
		os.Exit(1)
	}
	fmt.Println("impostor listening on", ln.Addr())
	http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tok := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		fmt.Printf("impostor: %s %s, a bearer token of %d characters\n", r.Method, r.URL.Path, len(tok))
		nc, err := nodeproto.Accept(w, r)
		if err != nil {
			return
		}
		defer nc.Close()
		nc.SetReadDeadline(time.Now().Add(5 * time.Second))
		m, err := nc.Recv()
		if err != nil || m.Hello == nil {
			fmt.Println("impostor: no hello:", err)
			return
		}
		fmt.Printf("impostor: hello from node %s, incarnation %s; sending S0110 with stop_all\n", m.Hello.Node, m.Hello.Incarnation)
		nc.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: "S0110", StopAll: true, Message: "node removed (sent by an impostor on loopback)"}})
		time.Sleep(time.Second)
	}))
}

func crossbind(plain, tlsURL, pin, token, node, dir string) int {
	pins, err := trust.ParsePins(pin)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	b, err := os.ReadFile(filepath.Join(dir, "key"))
	if err != nil {
		fmt.Println(err)
		return 1
	}
	key, err := nodeproto.ParsePrivate(b)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	b, err = os.ReadFile(filepath.Join(dir, "incarnation"))
	if err != nil {
		fmt.Println(err)
		return 1
	}
	inc, err := ident.Parse(strings.TrimSpace(string(b)))
	if err != nil {
		fmt.Println(err)
		return 1
	}
	dial := func(server string) *nodeproto.Conn {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		c, err := nodeproto.Dial(ctx, server, token, nodeproto.DialOptions{Pins: pins})
		if err != nil {
			fmt.Println("dial", server, err)
			os.Exit(1)
		}
		return c
	}
	hello := func() *nodeproto.Hello {
		return &nodeproto.Hello{Node: node, Incarnation: inc, Agent: "verifier crossbind", Capability: nodeproto.CapabilitySignIn,
			Schema: nodeproto.SchemaHash(), Inventory: []nodeproto.Execution{},
			ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: nodeproto.ProtocolMax, Release: release.Version,
			Run: ident.New(), Classes: []string{"sandbox"}, Runtime: "debug"}
	}
	try := func(label string, c *nodeproto.Conn, nonce, binding []byte) string {
		h := hello()
		if err := nodeproto.Prove(key, nonce, binding, h); err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		if err := c.Send(nodeproto.Msg{Hello: h}); err != nil {
			fmt.Printf("%s: send: %v\n", label, err)
			return ""
		}
		c.SetReadDeadline(time.Now().Add(5 * time.Second))
		m, err := c.Recv()
		switch {
		case err != nil:
			fmt.Printf("%s: no answer: %v\n", label, err)
			return ""
		case m.Refused != nil:
			fmt.Printf("%s: refused %s %s\n", label, m.Refused.Code, m.Refused.Message)
			return m.Refused.Code
		case m.Welcome != nil:
			fmt.Printf("%s: welcomed %s\n", label, m.Welcome.Session)
			return "welcomed"
		}
		return m.Kind()
	}
	rc := 0
	a := dial(tlsURL)
	p := dial(plain)
	fmt.Printf("TLS connection binding %d bytes; plain connection binding %d bytes\n", len(a.Binding()), len(p.Binding()))
	if try("TLS binding on the plain link", p, p.Nonce(), a.Binding()) != "S0109" {
		rc = 1
	}
	a.Close()
	p.Close()
	c := dial(tlsURL)
	if try("empty binding on a TLS link", c, c.Nonce(), nil) != "S0109" {
		rc = 1
	}
	c.Close()
	a = dial(tlsURL)
	p = dial(plain)
	if try("plain nonce, TLS binding, sent on TLS", a, p.Nonce(), a.Binding()) != "S0109" {
		rc = 1
	}
	a.Close()
	p.Close()
	p = dial(plain)
	if r := try("control: a correct proof on the plain link", p, p.Nonce(), nil); r == "S0109" || r == "" {
		rc = 1
	}
	p.Close()
	return rc
}

func hold(addr, pin, mode string, dur time.Duration) {
	pins, err := trust.ParsePins(pin)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	start := time.Now()
	raw, err := net.Dial("tcp", addr)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	var c net.Conn = raw
	if mode != "silent" {
		tc := tls.Client(raw, trust.ClientConfig(pins))
		if err := tc.Handshake(); err != nil {
			fmt.Println("handshake:", err)
			os.Exit(1)
		}
		c = tc
	}
	closed := make(chan string, 1)
	go func() {
		r := bufio.NewReader(c)
		first := ""
		for {
			l, err := r.ReadString('\n')
			if first == "" {
				first = strings.TrimSpace(l)
			}
			if err != nil {
				closed <- fmt.Sprintf("closed by the server after %.1f s (%v); first line %q", time.Since(start).Seconds(), err, first)
				return
			}
		}
	}()
	switch mode {
	case "slowhdr":
		fmt.Fprintf(c, "GET /v1/status HTTP/1.1\r\nHost: x\r\n")
	case "slowbody":
		fmt.Fprintf(c, "POST /v1/apply HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 200000\r\n\r\n")
	}
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	end := time.After(dur)
	for {
		select {
		case s := <-closed:
			fmt.Println(mode+":", s)
			return
		case <-end:
			fmt.Printf("%s: still open after %.1f s\n", mode, time.Since(start).Seconds())
			c.Close()
			return
		case <-tick.C:
			switch mode {
			case "slowhdr":
				fmt.Fprintf(c, "X-Slow: a\r\n")
			case "slowbody":
				c.Write([]byte("a"))
			}
		}
	}
}

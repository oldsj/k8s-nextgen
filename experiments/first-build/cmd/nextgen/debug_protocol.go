package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

const debugProtocolUsage = "debug protocol [--check] [--hash] [--newest] [--sample MSG] [--loopback]"

// debugProtocol checks the node protocol's schema, prints its hash or a sample message, or
// runs one session's first four frames through a real upgrade on 127.0.0.1.
func debugProtocol(args []string) int {
	fs := flag.NewFlagSet("debug protocol", flag.ContinueOnError)
	check := fs.Bool("check", false, "check the schema's four rules and that its hash is the newest protocol version's pin; print ok and the hash")
	hash := fs.Bool("hash", false, "print the schema hash")
	newest := fs.Bool("newest", false, "print the newest pinned protocol version")
	sample := fs.String("sample", "", "print a sample message: hello, welcome, refused, assign, report, ack or ping")
	loop := fs.Bool("loopback", false, "run Hello, Welcome, Report and Ack through an upgrade on 127.0.0.1")
	fs.String("dir", "", "accepted and ignored, as every client command takes it")
	if fs.Parse(args) != nil || fs.NArg() > 0 || (!*check && !*hash && !*newest && *sample == "" && !*loop) {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugProtocolUsage)
		return exitError
	}
	code := exitOK
	if *check {
		if v := nodeproto.Check(); len(v) > 0 {
			for _, s := range v {
				fmt.Println(s)
			}
			return exitRejected
		}
		if err := nodeproto.CheckPin(); err != nil {
			fmt.Println(err)
			return exitRejected
		}
		fmt.Println("ok", nodeproto.SchemaHash())
	}
	if *hash {
		fmt.Println(nodeproto.SchemaHash())
	}
	if *newest {
		fmt.Println(nodeproto.Newest())
	}
	if *sample != "" {
		m, ok := sampleMsg(*sample)
		if !ok {
			fmt.Fprintf(os.Stderr, "nextgen debug protocol: no message %q\n", *sample)
			return exitError
		}
		b, _ := json.MarshalIndent(m, "", "  ")
		fmt.Println(string(b))
	}
	if *loop {
		if err := loopback(); err != nil {
			fmt.Fprintln(os.Stderr, "nextgen debug protocol --loopback:", err)
			code = exitError
		}
	}
	return code
}

func sampleMsg(name string) (nodeproto.Msg, bool) {
	sess := nodeproto.SessionNo{Gen: rev.First, Term: 5, N: 3}
	port := 8080
	inst, wl, pl, vol := ident.New(), ident.New(), ident.New(), ident.New()
	exec := nodeproto.Execution{
		Instance: inst, Generation: 1, State: "running", UpMs: 9200, Ready: false,
		PortsAccepting: []nodeproto.PortResult{{Port: 8080, Accepting: false, Error: "connection refused"}},
		Listening:      []int{9090}, MemoryLimit: 64 << 20, MemoryPeak: 12 << 20,
		Output: []string{"listening on :9090"},
	}
	switch name {
	case "hello":
		return nodeproto.Msg{Hello: &nodeproto.Hello{Node: "fake-a", Incarnation: ident.New(), Agent: "fake/stage2",
			Capability: nodeproto.Capability, Schema: nodeproto.SchemaHash(), Inventory: []nodeproto.Execution{exec},
			ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: nodeproto.ProtocolMax, Release: release.Version,
			Run: ident.New(), Classes: []string{"sandbox"}, Runtime: "fake", Boot: ident.New()}}, true
	case "welcome":
		return nodeproto.Msg{Welcome: &nodeproto.Welcome{Session: sess, PingMs: 5000, SilenceMs: 15000,
			ReconnectMs: 500, ReconnectCapMs: 30000}}, true
	case "refused":
		return nodeproto.Msg{Refused: &nodeproto.Refused{Code: "S0101", RetryAfterMs: 2400,
			Message: "node fake-d has a live session 1.7.1 from another agent (incarnation " + ident.New().String() +
				"); a second agent waits until it expires, 2.4 s from now"}}, true
	case "assign":
		return nodeproto.Msg{Assign: &nodeproto.Assign{Session: sess, Version: 1, Instances: []nodeproto.Assignment{{
			Instance: inst, Name: "listener/0", Workload: wl, WorkloadName: "listener", Generation: 1, Placement: pl,
			Image: "registry/listener:1", Command: []string{"/listener"}, Ports: []nodeproto.Port{{Port: port, Protocol: "tcp"}}, Memory: 64 << 20,
			Env: map[string]string{}, Lifecycle: "service", ReadyWithinMs: 1000, StopGraceMs: 10000,
			Volumes: []nodeproto.Attach{{Volume: vol, Path: "/data"}},
			Outside: []nodeproto.Outside{{Kind: "name", Destination: "api.example.com", Port: 443, Protocol: "tcp"},
				{Kind: "prefix", Destination: "192.0.2.0/24", Port: 5432, Protocol: "tcp"},
				{Kind: "internet", Destination: "internet", Port: 443, Protocol: "tcp"}},
			Secrets: []nodeproto.SecretDelivery{{Secret: "db", Version: 2, Field: "password", Deliver: "file",
				Path: "/run/secrets/db-password", Mode: 0o400, User: -1,
				Values: []nodeproto.SecretValue{{Field: "password", Value: []byte("(the value; never logged)")}}}}}},
			Volumes: []nodeproto.Volume{{ID: vol, Name: "demo/data", Class: "pinned", SizeBytes: 1 << 30, State: "active"}},
			Gateways: []nodeproto.Gateway{{Name: "home", Class: "built-in", Address: "192.0.2.10", Reach: "private",
				Routes: []nodeproto.Route{{Name: "demo/listener", Host: "listener.home.example.com", Who: "public", Where: "private",
					Workload: "listener", Port: port, Backends: []nodeproto.Backend{{Instance: inst, Address: "fd00:0:0:1::2"}},
					Domain: "home.example.com", ID: wl}}}},
			SignIns: []nodeproto.SignIn{{Gateway: "home", Host: "sign-in.home.example.com", Domain: "home.example.com", Provider: "home",
				Issuer: "https://id.example.com", ClientID: "nextgen", ClientSecret: "(the value; never logged)", TokenAuth: "basic",
				AuthorizationEndpoint: "https://id.example.com/authorize", TokenEndpoint: "https://id.example.com/token",
				Scopes: []string{"openid", "profile", "email"}, Algs: []string{"ES384"}, JWKS: `{"keys":[]}`, NameClaim: "sub",
				SignedInForMs: 12 * 3600 * 1000, Keys: []nodeproto.SignInKey{{ID: "2", Key: "(32 bytes, base64; never logged)"}}}},
			Certificates: []nodeproto.Certificate{{Domain: "home.example.com", Names: []string{"*.home.example.com"},
				NotAfter: "2026-03-01T00:00:00Z", ChainPEM: "-----BEGIN CERTIFICATE-----\n...", KeyPEM: "(the key; never logged)"}}}}, true
	case "report":
		return nodeproto.Msg{Report: &nodeproto.Report{Session: sess, Seq: 18, Echo: 4, AssignVersion: 1,
			Executions: []nodeproto.Execution{exec}, Volumes: []nodeproto.VolumeReport{{Volume: vol, State: "attached"}},
			Gateways: []nodeproto.GatewayReport{{Name: "home", State: "refused", Error: "address 192.0.2.10 is not held by this node; not served"}}}}, true
	case "ack":
		return nodeproto.Msg{Ack: &nodeproto.Ack{Session: sess, Seq: 18, Refused: []nodeproto.ItemRefused{{
			Instance: inst, Code: "E0102", Message: "instance " + inst.String() + " is not placed on node fake-b"}}}}, true
	case "ping":
		return nodeproto.Msg{Ping: &nodeproto.Ping{Tick: 4}}, true
	}
	return nodeproto.Msg{}, false
}

// loopback serves the upgrade route on 127.0.0.1, dials it as an agent, and passes Hello,
// Welcome, Report and Ack, printing each frame as it is received.
func loopback() error {
	const token = "loopback-node-token"
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer ln.Close()
	served := make(chan error, 1)
	mux := http.NewServeMux()
	mux.HandleFunc("GET "+nodeproto.Path, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "no such token", http.StatusUnauthorized)
			return
		}
		c, err := nodeproto.Accept(w, r)
		if err != nil {
			served <- err
			return
		}
		served <- serveLoopback(c)
	})
	srv := &http.Server{Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	go srv.Serve(ln)
	defer srv.Close()
	base := "http://" + ln.Addr().String()
	fmt.Printf("server on %s, route %s, upgrade %s\n", base, nodeproto.Path, nodeproto.Upgrade)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := nodeproto.Dial(ctx, base, "wrong-token", nodeproto.DialOptions{}); err != nil {
		var ue *nodeproto.UpgradeError
		if !errors.As(err, &ue) || ue.Status != http.StatusUnauthorized {
			return fmt.Errorf("a wrong token: %v, want 401", err)
		}
		fmt.Println("agent: a wrong token is refused:", err)
	} else {
		return errors.New("a wrong token was upgraded")
	}
	c, err := nodeproto.Dial(ctx, base, token, nodeproto.DialOptions{})
	if err != nil {
		return err
	}
	defer c.Close()
	fmt.Println("agent: upgraded")
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	hello, _ := sampleMsg("hello")
	key, err := nodeproto.NewKey()
	if err != nil {
		return err
	}
	if err := nodeproto.Prove(key, c.Nonce(), c.Binding(), hello.Hello); err != nil {
		return err
	}
	if err := c.Send(hello); err != nil {
		return err
	}
	w, err := c.Recv()
	if err != nil || w.Welcome == nil {
		return fmt.Errorf("want a welcome, got %q: %v", w.Kind(), err)
	}
	printFrame("agent", w)
	rep, _ := sampleMsg("report")
	rep.Report.Session = w.Welcome.Session
	rep.Report.Seq, rep.Report.Echo = 1, 0
	if err := c.Send(rep); err != nil {
		return err
	}
	a, err := c.Recv()
	if err != nil || a.Ack == nil {
		return fmt.Errorf("want an ack, got %q: %v", a.Kind(), err)
	}
	printFrame("agent", a)
	if err := <-served; err != nil {
		return fmt.Errorf("server: %v", err)
	}
	fmt.Println("ok: hello, welcome, report and ack passed through", nodeproto.Upgrade)
	return nil
}

func serveLoopback(c *nodeproto.Conn) error {
	defer c.Close()
	c.SetReadDeadline(time.Now().Add(5 * time.Second))
	h, err := c.Recv()
	if err != nil || h.Hello == nil {
		return fmt.Errorf("want a hello, got %q: %v", h.Kind(), err)
	}
	printFrame("server", h)
	v, code, msg := nodeproto.Negotiate(h.Hello, release.Version)
	if code == "" {
		if err := nodeproto.VerifyProof(c.Nonce(), c.Binding(), h.Hello); err != nil {
			code, msg = "S0109", err.Error()
		}
	}
	if code != "" {
		return c.Send(nodeproto.Msg{Refused: &nodeproto.Refused{Code: code, Message: msg}})
	}
	sess := nodeproto.SessionNo{Gen: rev.First, Term: 1, N: 1}
	if err := c.Send(nodeproto.Msg{Welcome: &nodeproto.Welcome{Session: sess, PingMs: 5000, SilenceMs: 15000,
		ReconnectMs: 500, ReconnectCapMs: 30000, Protocol: v, ClusterVersion: release.Version}}); err != nil {
		return err
	}
	r, err := c.Recv()
	if err != nil || r.Report == nil {
		return fmt.Errorf("want a report, got %q: %v", r.Kind(), err)
	}
	printFrame("server", r)
	ack := nodeproto.Msg{Ack: &nodeproto.Ack{Session: r.Report.Session, Seq: r.Report.Seq, Refused: []nodeproto.ItemRefused{}}}
	return c.Send(ack)
}

func printFrame(who string, m nodeproto.Msg) {
	b, _ := json.Marshal(m)
	fmt.Printf("%s: received %s %s\n", who, strings.ToUpper(m.Kind()[:1])+m.Kind()[1:], b)
}

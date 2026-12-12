package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/release"
)

// debugBind is the channel-binding attack (plans/node-link.md, N2, step 2.3). It is a test hook:
// hidden, and refused without NEXTGEN_TEST_HOOKS=1.
//
// It holds a node's key and incarnation (the agent's DIR/key and DIR/incarnation), as a relay
// would hold a proof the real node made, and plays the relay: it opens two TLS connections to
// the control plane, A and B, signs B's nonce with A's channel binding, and sends that hello on
// B. That is the proof a node would make on its own TLS connection to a relay (A) when the relay
// passed along the nonce of its own connection to the control plane (B). It prints
// `attack: refused CODE MESSAGE` or `attack: welcomed`. A second attack signs B's nonce with no
// binding, as on a plain link, and prints `attack, no binding: ...`.
//
// With --control, a third connection C then sends a hello proven correctly for C (its nonce and
// its own binding), with a new run, and prints `control: ...`. While the real agent's
// connection is open that is S0108, which shows that the key, the incarnation and the hello
// were right in the attacks and only the binding was not. The control never takes the node's
// session while the agent's connection is open; without the agent it could, so the test runs
// it only then.
//
// It exits 0 when each attack was refused with S0109, 1 otherwise.
func debugBind(args []string) int {
	fs := flag.NewFlagSet("debug bind", flag.ContinueOnError)
	server := fs.String("server", "", "https://IP:PORT")
	pin := authorityFlag(fs)
	token := fs.String("token", "", "the node's token")
	node := fs.String("node", "", "the node's name")
	dir := fs.String("dir", "", "the agent's state directory: its key and incarnation files")
	control := fs.Bool("control", false, "then send a correct hello on a third connection")
	fail := func(a ...any) int {
		fmt.Fprintln(os.Stderr, append([]any{"nextgen debug bind:"}, a...)...)
		return exitError
	}
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return fail("a test hook; it needs NEXTGEN_TEST_HOOKS=1")
	}
	if fs.Parse(args) != nil || fs.NArg() > 0 || *server == "" || *token == "" || *node == "" || *dir == "" {
		return fail("usage: nextgen debug bind --server https://IP:PORT --authority PIN [--token T] --node NAME --dir AGENTDIR [--control]   (the token: --token, or NEXTGEN_TOKEN)")
	}
	if !strings.HasPrefix(*server, "https://") {
		return fail("--server is https://: the attack is on the TLS channel binding")
	}
	pins, err := dialPins(*pin)
	if err != nil {
		return fail(err)
	}
	b, err := os.ReadFile(filepath.Join(*dir, "key"))
	if err != nil {
		return fail(err)
	}
	key, err := nodeproto.ParsePrivate(b)
	if err != nil {
		return fail(err)
	}
	b, err = os.ReadFile(filepath.Join(*dir, "incarnation"))
	if err != nil {
		return fail(err)
	}
	inc, err := ident.Parse(strings.TrimSpace(string(b)))
	if err != nil {
		return fail(err)
	}
	dial := func() (*nodeproto.Conn, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return nodeproto.Dial(ctx, *server, *token, nodeproto.DialOptions{Pins: pins})
	}
	hello := func() *nodeproto.Hello {
		return &nodeproto.Hello{Node: *node, Incarnation: inc, Agent: "nextgen debug bind", Capability: nodeproto.CapabilitySignIn,
			Schema: nodeproto.SchemaHash(), Inventory: []nodeproto.Execution{},
			ProtocolMin: nodeproto.ProtocolMin, ProtocolMax: nodeproto.ProtocolMax, Release: release.Version,
			Run: ident.New(), Classes: []string{"sandbox"}, Runtime: "debug"}
	}
	// try sends h on c and prints what came back.
	try := func(label string, c *nodeproto.Conn, h *nodeproto.Hello) string {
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
		fmt.Printf("%s: answered %s\n", label, m.Kind())
		return m.Kind()
	}

	a, err := dial()
	if err != nil {
		return fail("connection A:", err)
	}
	defer a.Close()
	ok := true
	for _, at := range []struct {
		label   string
		binding []byte
	}{{"attack", a.Binding()}, {"attack, no binding", nil}} {
		c, err := dial()
		if err != nil {
			return fail("connection B:", err)
		}
		h := hello()
		if err := nodeproto.Prove(key, c.Nonce(), at.binding, h); err != nil {
			c.Close()
			return fail(err)
		}
		if try(at.label, c, h) != "S0109" {
			ok = false
		}
		c.Close()
	}
	if *control {
		c, err := dial()
		if err != nil {
			return fail("connection C:", err)
		}
		h := hello()
		if err := nodeproto.Prove(key, c.Nonce(), c.Binding(), h); err != nil {
			c.Close()
			return fail(err)
		}
		try("control", c, h)
		c.Close()
	}
	if !ok {
		return exitError
	}
	return 0
}

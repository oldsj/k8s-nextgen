package main

// `nextgen gateway` is the built-in gateway (plans/home-trial.md, slice 7). It runs as its own
// unprivileged user, from its own unit, and takes everything it serves from the agent's socket.

import (
	"flag"
	"fmt"
	"os"
	"slices"

	"github.com/oldsj/k8s-nextgen/internal/agent/gateway"
	"github.com/oldsj/k8s-nextgen/internal/derive"
)

const gatewayUsage = "gateway [--socket PATH]   (the built-in gateway: 443 and 80 on the gateway's address; run by its unit, not as root; with NEXTGEN_TEST_HOOKS=1: --test-snapshot FILE --test-https PORT --test-http PORT)"

func init() { modes["gateway"] = mode{gatewayUsage, runGateway} }

func runGateway(args []string) int {
	fs := flag.NewFlagSet("gateway", flag.ContinueOnError)
	sock := fs.String("socket", gateway.Socket, "the agent's socket")
	// The test hooks: a snapshot from a file in place of the agent's socket, and other ports,
	// so the gateway runs with no agent and no capability (scripts/home-sign-in.sh).
	snap := fs.String("test-snapshot", "", "test hook: serve this file's snapshot; the socket is not used")
	https := fs.Int("test-https", 0, "test hook: listen here in place of 443")
	plain := fs.Int("test-http", 0, "test hook: listen here in place of 80")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+gatewayUsage)
		return exitError
	}
	if (*snap != "" || *https != 0 || *plain != 0) && os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		fmt.Fprintln(os.Stderr, "nextgen gateway: --test-snapshot, --test-https and --test-http need NEXTGEN_TEST_HOOKS=1")
		return exitError
	}
	if *https < 0 || *https > 65535 || *plain < 0 || *plain > 65535 {
		fmt.Fprintln(os.Stderr, "nextgen gateway: a port is 1 to 65535")
		return exitError
	}
	if os.Geteuid() == 0 {
		fmt.Fprintln(os.Stderr, "nextgen gateway: refusing to run as root; the node's rules limit the gateway's own user")
		return exitError
	}
	if got := gateway.SignInAlgs(); !slices.Equal(got, slices.Sorted(slices.Values(derive.SignInAlgs))) {
		fmt.Fprintln(os.Stderr, "nextgen gateway: the gateway's ID token algorithms differ from the control plane's list; this binary is not built right")
		return exitError
	}
	return gateway.Run(gateway.Options{Socket: *sock, TestSnapshot: *snap, TestHTTPS: *https, TestHTTP: *plain})
}

// The names and limits the control plane prints and checks (internal/derive) are the ones the
// gateway serves and enforces. The agent's packages may not import internal/derive, so the
// two copies meet here: a map literal with the key false twice does not compile, and that is
// what each line below becomes when its two values differ.
var (
	_ = map[bool]int{false: 0, gateway.SignInPrefix == derive.SignInPrefix: 1}
	_ = map[bool]int{false: 0, gateway.SignInCallbackPath == derive.SignInCallbackPath: 1}
	_ = map[bool]int{false: 0, gateway.SignInDonePath == derive.SignInDonePath: 1}
	_ = map[bool]int{false: 0, gateway.SignOutPath == derive.SignOutPath: 1}
	_ = map[bool]int{false: 0, gateway.HeaderUser == derive.HeaderUser: 1}
	_ = map[bool]int{false: 0, gateway.CodeAlphabet == derive.SignInCodeAlphabet: 1}
	_ = map[bool]int{false: 0, gateway.CodeLength == derive.SignInCodeLen: 1}
	_ = map[bool]int{false: 0, gateway.HeaderSubject == derive.HeaderSubject: 1}
	_ = map[bool]int{false: 0, gateway.HeaderIssuer == derive.HeaderIssuer: 1}
	_ = map[bool]int{false: 0, gateway.HeaderEmail == derive.HeaderEmail: 1}
	_ = map[bool]int{false: 0, gateway.HeaderGroups == derive.HeaderGroups: 1}
	_ = map[bool]int{false: 0, gateway.SignInRSAMinBits == derive.SignInRSAMinBits: 1}
	_ = map[bool]int{false: 0, gateway.SignInRSAMaxBits == derive.SignInRSAMaxBits: 1}
)

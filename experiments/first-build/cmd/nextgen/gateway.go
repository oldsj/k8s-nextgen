package main

// `nextgen gateway` is the built-in gateway (plans/home-trial.md, slice 7). It runs as its own
// unprivileged user, from its own unit, and takes everything it serves from the agent's socket.

import (
	"flag"
	"fmt"
	"os"

	"github.com/oldsj/k8s-nextgen/internal/agent/gateway"
)

const gatewayUsage = "gateway [--socket PATH]   (the built-in gateway: 443 and 80 on the gateway's address; run by its unit, not as root)"

func init() { modes["gateway"] = mode{gatewayUsage, runGateway} }

func runGateway(args []string) int {
	fs := flag.NewFlagSet("gateway", flag.ContinueOnError)
	sock := fs.String("socket", gateway.Socket, "the agent's socket")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+gatewayUsage)
		return exitError
	}
	if os.Geteuid() == 0 {
		fmt.Fprintln(os.Stderr, "nextgen gateway: refusing to run as root; the node's rules limit the gateway's own user")
		return exitError
	}
	return gateway.Run(*sock)
}

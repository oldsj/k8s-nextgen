//go:build linux

package main

// `nextgen agent` is the node agent (plans/stage4.md, "The agent"); `agent clean` removes
// this stage's names from the machine; `agent try` is slice 1's hidden runner.

import (
	"flag"
	"fmt"
	"net/netip"
	"net/url"
	"os"
	"strings"

	nodeagent "github.com/oldsj/k8s-nextgen/internal/agent/agent"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/release"
)

func runAgent(args []string) int {
	if len(args) > 0 {
		switch args[0] {
		case "try":
			return agentTry(args[1:])
		case "clean":
			return agentClean(args[1:])
		}
	}
	fs := flag.NewFlagSet("agent", flag.ContinueOnError)
	server := fs.String("server", "", "the control plane's URL: https://IP:PORT with --authority, or http:// to a loopback IP")
	pin := authorityFlag(fs)
	node := fs.String("node", "", "this node's name")
	token := fs.String("token", os.Getenv("NEXTGEN_TOKEN"), "the node's token (default $NEXTGEN_TOKEN)")
	dir := fs.String("dir", "/var/lib/nextgen/agent", "state directory")
	cache := fs.String("image-cache", "", "OCI layout shared across runs (default DIR/images)")
	pool := fs.String("ipv4-pool", "10.89.0.0/24", "node-local IPv4 pool")
	prefix := fs.String("prefix", "fd6e:6774:7279::/48", "cluster prefix when the welcome names none")
	runscPath := fs.String("runsc", "runsc", "runsc binary")
	die := fs.String("die-after-ready", "", "test hook: exit with no cleanup after the first report showing WORKLOAD ready")
	machine := fs.String("machine-id", "", "test hook: the machine ID")
	vg := fs.String("volume-group", "", "the LVM volume group that holds this node's Pinned volumes")
	gwUser := fs.String("gateway-user", "", "the gateway's user: the agent opens the gateway's socket for it and limits its connections")
	gwCert := fs.String("gateway-test-cert", "", "test hook: a certificate chain (PEM) for the gateway to serve")
	gwKey := fs.String("gateway-test-key", "", "test hook: its key (PEM)")
	bootFile := fs.String("boot-id-file", "", "test hook: read the boot ID from this file instead of /proc/sys/kernel/random/boot_id")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+agentUsage)
		return exitError
	}
	if (*die != "" || *machine != "" || *bootFile != "" || *gwCert != "" || *gwKey != "") && os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		fmt.Fprintln(os.Stderr, "nextgen agent: --die-after-ready, --machine-id, --boot-id-file and --gateway-test-* need NEXTGEN_TEST_HOOKS=1")
		return exitError
	}
	if (*gwCert == "") != (*gwKey == "") || (*gwCert != "" && *gwUser == "") {
		fmt.Fprintln(os.Stderr, "nextgen agent: --gateway-test-cert and --gateway-test-key go together, with --gateway-user")
		return exitError
	}
	if *server == "" || *node == "" || *token == "" {
		fmt.Fprintln(os.Stderr, "nextgen agent: --server, --node and --token are required")
		return exitError
	}
	pins, err := dialPins(*pin)
	if err == nil {
		err = nodeproto.CheckServer(strings.TrimSuffix(*server, "/"), pins)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err) // refuses to start (plans/node-link.md, N0 and N2)
		return exitError
	}
	// The real agent dials only https:// with a pinned authority, on loopback too: on a plain
	// link whoever holds the port while the control plane is down answers for it, and could
	// send S0110, which stops every instance and deletes the node's key (plans/node-link.md,
	// "Build log: verification fixes", M1). Plain loopback stays for the stage scripts, under
	// the test hook. `fake run` is not the real agent and keeps plain loopback.
	if u, _ := url.Parse(*server); (u == nil || u.Scheme != "https") && os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		fmt.Fprintf(os.Stderr, "nextgen agent: --server %s: the agent dials only https:// with --authority, on loopback too: on plain http:// any local user who takes the port while the control plane is down could tell it the node was removed. Give the control plane --listen-tls 127.0.0.1:PORT and the agent --server https://127.0.0.1:PORT --authority PIN (nextgen authority --dir DIR prints it). Plain http:// on loopback is a test hook (NEXTGEN_TEST_HOOKS=1)\n", *server)
		return exitError
	}
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "nextgen agent: runs as root")
		return exitError
	}
	p4, err := netip.ParsePrefix(*pool)
	if err != nil || !p4.Addr().Is4() {
		fmt.Fprintln(os.Stderr, "nextgen agent: --ipv4-pool:", *pool)
		return exitError
	}
	p6, err := netip.ParsePrefix(*prefix)
	if err != nil || !p6.Addr().Is6() {
		fmt.Fprintln(os.Stderr, "nextgen agent: --prefix:", *prefix)
		return exitError
	}
	rp, err := lookPath(*runscPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return exitError
	}
	if err := os.MkdirAll(*dir, 0o700); err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return exitError
	}
	return nodeagent.Run(nodeagent.Options{Server: strings.TrimSuffix(*server, "/"), Pins: pins, Node: *node, Token: *token,
		Dir: *dir, ImageCache: *cache, Runsc: rp, IPv4Pool: p4.Masked(), Prefix: p6.Masked(),
		Release: release.Version, RootfsWrites: release.RootfsWrites, Version: fmt.Sprintf("nextgen-agent release %d", release.Version),
		DieAfterReady: *die, MachineID: *machine, BootIDFile: *bootFile, VolumeGroup: *vg,
		GatewayUser: *gwUser, GatewayTestCert: *gwCert, GatewayTestKey: *gwKey})
}

func agentClean(args []string) int {
	fs := flag.NewFlagSet("agent clean", flag.ContinueOnError)
	runscPath := fs.String("runsc", "runsc", "runsc binary")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen agent clean [--runsc PATH]")
		return exitError
	}
	rp, err := lookPath(*runscPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent clean:", err)
		return exitError
	}
	return nodeagent.Clean(rp)
}

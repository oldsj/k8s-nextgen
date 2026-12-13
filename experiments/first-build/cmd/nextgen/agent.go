//go:build linux

package main

// `nextgen agent` is the node agent (plans/stage4.md, "The agent"); `agent clean` removes
// this stage's names from the machine; `agent volumes` lists the node's volumes with their
// labels (plans/recoverable.md, A1); `agent drain` stops every instance cleanly at machine
// shutdown, run by its own unit once the agent has stopped (plans/home-cluster.md, 2.1);
// `agent backup` runs one backup of a volume, as the agent does for an order
// (plans/lose-the-machine.md, L3; agent_backup.go); `agent try` is slice 1's hidden runner.

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/netip"
	"net/url"
	"os"
	"strings"

	nodeagent "github.com/oldsj/k8s-nextgen/internal/agent/agent"
	"github.com/oldsj/k8s-nextgen/internal/agent/drain"
	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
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
		case "volumes":
			return agentVolumes(args[1:])
		case "drain":
			return agentDrain(args[1:])
		case "backup":
			return agentBackup(args[1:])
		case "restore":
			return agentRestore(args[1:])
		}
	}
	if tokenArg(args) {
		return refuseAgentToken()
	}
	fs := flag.NewFlagSet("agent", flag.ContinueOnError)
	server := fs.String("server", "", "the control plane's URL: https://IP:PORT with --authority, or http:// to a loopback IP")
	pin := authorityFlag(fs)
	node := fs.String("node", "", "this node's name")
	tokenFile := fs.String("token-file", "", "a file holding the node's token, mode 0600 (default: $NEXTGEN_TOKEN); --token is refused")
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
	pathPort := fs.Int("path-port", nodeagent.PathPort, "the UDP port of the path between nodes, which the hello publishes as the endpoint :PORT")
	var adopt names
	fs.Var(&adopt, "adopt-volume", "leave to adopt the labelled logical volume of the volume NAME (\"home/db\") from an earlier store, when told to make it new; repeatable")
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
	tok, cr, err := nodeToken(*tokenFile)
	if err == nil {
		// A credential file names its server, the authority's pin and its node, and the agent
		// takes them from it (plans/second-node.md, slice J): install --join gives only the file.
		err = fromCredential(*tokenFile, cr, server, pin, node)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent:", err)
		return exitError
	}
	token := &tok
	if *server == "" || *node == "" || *token == "" {
		fmt.Fprintln(os.Stderr, "nextgen agent: --server and --node are required, and the node's token in --token-file FILE or NEXTGEN_TOKEN; a credential file gives all three")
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
	if *pathPort < 1 || *pathPort > 65535 {
		fmt.Fprintln(os.Stderr, "nextgen agent: --path-port: a UDP port is 1 to 65535:", *pathPort)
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
		DieAfterReady: *die, MachineID: *machine, BootIDFile: *bootFile, VolumeGroup: *vg, AdoptVolumes: adopt,
		GatewayUser: *gwUser, GatewayTestCert: *gwCert, GatewayTestKey: *gwKey, PathPort: *pathPort})
}

// names is a repeatable flag of volume names as the Assign gives them.
type names []string

func (n *names) String() string { return strings.Join(*n, ",") }
func (n *names) Set(s string) error {
	if s == "" || strings.Trim(s, "abcdefghijklmnopqrstuvwxyz0123456789-/") != "" || strings.HasPrefix(s, "/") || strings.HasSuffix(s, "/") {
		return fmt.Errorf("%q is not a volume's name as the Assign gives it: the tenant's path below the root, then the volume, such as home/db", s)
	}
	*n = append(*n, s)
	return nil
}

// agentVolumes is `agent volumes`: every ngv- logical volume in the group, with its identity,
// its label, its size, whether its filesystem is the labelled one, and whether it is mounted,
// open or set aside. It reads only, and needs no agent running.
func agentVolumes(args []string) int {
	fs := flag.NewFlagSet("agent volumes", flag.ContinueOnError)
	vg := fs.String("volume-group", "", "the LVM volume group that holds this node's Pinned volumes")
	asJSON := fs.Bool("json", false, "print a JSON array")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 || *vg == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen agent volumes --volume-group VG [--json]")
		return exitError
	}
	all, err := volume.LVM{VG: *vg}.Inventory()
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent volumes:", err)
		return exitError
	}
	if *asJSON {
		if all == nil {
			all = []volume.LV{}
		}
		b, _ := json.MarshalIndent(all, "", "  ")
		fmt.Println(string(b))
		return exitOK
	}
	if len(all) == 0 {
		fmt.Printf("no ngv- logical volumes in %s\n", *vg)
	}
	for _, l := range all {
		label := "unlabelled"
		if l.Name != "" {
			label = "labelled " + l.Name
		}
		fsys := "no filesystem read (not active, or blank)"
		switch {
		case l.FSUUID != "" && l.FSMatches():
			fsys = "filesystem " + l.FSUUID + ", the labelled one"
		case l.FSUUID != "" && l.FSLabel != "":
			fsys = "filesystem " + l.FSUUID + ", NOT the labelled " + l.FSLabel
		case l.FSUUID != "":
			fsys = "filesystem " + l.FSUUID
		}
		use := "not mounted"
		switch {
		case l.Mounted != "":
			use = "mounted at " + l.Mounted
		case l.Open:
			use = "open (mounted in another namespace, or held by a process)"
		}
		if l.Aside {
			use += "; set aside"
		}
		was := ""
		if l.Was != "" {
			was = "; adopted, was " + l.Was
		}
		fmt.Printf("%s  identity %s  %s  %d bytes  %s  %s%s\n", l.Path(), l.ID, label, l.Size, fsys, use, was)
	}
	return exitOK
}

// agentDrain is `agent drain`: TERM to every execution that has not ended, all at once, KILL
// after each one's stop grace. nextgen-drain.service runs it at shutdown, after the agent has
// stopped. Beside a live agent it refuses and stops nothing.
func agentDrain(args []string) int {
	fs := flag.NewFlagSet("agent drain", flag.ContinueOnError)
	dir := fs.String("dir", "/var/lib/nextgen/agent", "the agent's state directory")
	runscPath := fs.String("runsc", "runsc", "runsc binary")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		fmt.Fprintln(os.Stderr, "usage: nextgen agent drain [--dir DIR] [--runsc PATH]")
		return exitError
	}
	if os.Geteuid() != 0 {
		fmt.Fprintln(os.Stderr, "nextgen agent drain: runs as root")
		return exitError
	}
	rp, err := lookPath(*runscPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent drain:", err)
		return exitError
	}
	return drain.Run(drain.Options{Dir: *dir, Sandbox: sandbox.Runsc{Path: rp, Root: sandbox.Root}, Out: os.Stdout})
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

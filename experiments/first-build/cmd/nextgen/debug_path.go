package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/netip"
	"os"
	"runtime"
	"strconv"

	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/netaddr"
)

// debugPath drives a node's half of the path between nodes by hand, from a description in a file
// (plans/second-node.md, slice N0), until release 12 feeds it from the assignment. It is hidden
// from the usage line: the agent does not call it, and nothing in the store knows of it.
const debugPathUsage = `usage: nextgen debug path key [--dir D]          make the node's WireGuard key if there is none; print its public half
       nextgen debug path check FILE              check a description and print the rules it makes; changes nothing
       nextgen debug path apply [--dir D] FILE    make this node's half of the path what FILE describes
       nextgen debug path show [--dir D]          the device, its peers, routes, rules and counters, and whether they are as applied
       nextgen debug path remove [--dir D]        take the device, its routes and the rules away; the key file stays
       nextgen debug path addresses NODES INSTANCES   a cluster prefix and addresses as internal/netaddr gives them, for new identities
D is the agent's state directory, /var/lib/nextgen/agent when not given; the key is D/path.key, mode 0600.`

func debugPath(args []string) int {
	fail := func(a ...any) int {
		fmt.Fprintln(os.Stderr, append([]any{"nextgen debug path:"}, a...)...)
		return exitError
	}
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, debugPathUsage)
		return exitError
	}
	fs := flag.NewFlagSet("debug path "+args[0], flag.ContinueOnError)
	dir := fs.String("dir", "/var/lib/nextgen/agent", "the agent's state directory: the key file and the record of the last apply")
	if fs.Parse(args[1:]) != nil {
		fmt.Fprintln(os.Stderr, debugPathUsage)
		return exitError
	}
	rest := fs.Args()
	linux := func() bool { return runtime.GOOS == "linux" }
	switch args[0] {
	case "check":
		if len(rest) != 1 {
			return fail("usage: nextgen debug path check FILE")
		}
		d, err := readDescription(rest[0])
		if err != nil {
			return fail(err)
		}
		fmt.Printf("ok: %d peers, %d instances, %d node calls; allowed addresses:\n", len(d.Peers), len(d.Instances), len(d.NodeCalls))
		for _, pe := range d.Peers {
			fmt.Printf("  %s: %v\n", pe.Name, pe.Allowed())
		}
		fmt.Print(nodepath.Ruleset(d))
		return exitOK
	case "key":
		if len(rest) != 0 || !linux() {
			return fail("usage: nextgen debug path key [--dir D], on Linux")
		}
		pub, made, err := nodepath.EnsureKey(*dir)
		if err != nil {
			return fail(err)
		}
		if made {
			fmt.Fprintf(os.Stderr, "made %s, mode 0600\n", nodepath.KeyPath(*dir))
		}
		fmt.Println(pub)
		return exitOK
	case "apply":
		if len(rest) != 1 || !linux() {
			return fail("usage: nextgen debug path apply [--dir D] FILE, on Linux")
		}
		d, err := readDescription(rest[0])
		if err != nil {
			return fail(err)
		}
		did, err := nodepath.Apply(d, *dir)
		for _, s := range did {
			fmt.Println("changed:", s)
		}
		if err != nil {
			return fail(err)
		}
		if len(did) == 0 {
			fmt.Println("no change: the path is as described")
		}
		return exitOK
	case "show":
		if len(rest) != 0 || !linux() {
			return fail("usage: nextgen debug path show [--dir D], on Linux")
		}
		s, err := nodepath.Show(*dir)
		fmt.Print(s)
		if err != nil {
			return fail(err)
		}
		return exitOK
	case "remove":
		if len(rest) != 0 || !linux() {
			return fail("usage: nextgen debug path remove [--dir D], on Linux")
		}
		removed, kept, err := nodepath.Remove(*dir)
		for _, s := range removed {
			fmt.Println("removed:", s)
		}
		for _, s := range kept {
			fmt.Println("kept:", s)
		}
		if err != nil {
			return fail(err)
		}
		if len(removed) == 0 {
			fmt.Println("nothing to remove")
		}
		return exitOK
	case "addresses":
		if len(rest) != 2 {
			return fail("usage: nextgen debug path addresses NODES INSTANCES")
		}
		n, err1 := strconv.Atoi(rest[0])
		m, err2 := strconv.Atoi(rest[1])
		if err1 != nil || err2 != nil || n < 0 || m < 0 || n > 64 || m > 1024 {
			return fail("NODES and INSTANCES are counts: at most 64 and 1024")
		}
		p := netaddr.Prefix(ident.New())
		out := struct {
			Prefix    netip.Prefix `json:"prefix"`
			Nodes     []netip.Addr `json:"nodes"`
			Instances []netip.Addr `json:"instances"`
		}{Prefix: p, Nodes: []netip.Addr{}, Instances: []netip.Addr{}}
		for range n {
			out.Nodes = append(out.Nodes, netaddr.Node(p, ident.New()))
		}
		for range m {
			out.Instances = append(out.Instances, netaddr.Instance(p, ident.New(), 0))
		}
		b, _ := json.MarshalIndent(out, "", "  ")
		fmt.Println(string(b))
		return exitOK
	}
	return fail(fmt.Sprintf("no command %q\n%s", args[0], debugPathUsage))
}

func readDescription(path string) (*nodepath.Description, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return nodepath.Parse(b)
}

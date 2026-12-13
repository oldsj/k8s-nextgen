//go:build linux

package agent

import (
	"net/netip"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
)

// The L4 rules are rebuilt whole from the held executions and their live calls: at once when
// an execution's network is made (before its sandbox starts), and soon after every
// assignment and every end. A rebuild that would not change the table is skipped. An agent
// restart leaves the table in place; the first assignment after the welcome rebuilds it.
//
// The path between nodes follows the agent's table at each rebuild (pathnode.go): the table
// first, which lets an instance's interface and the path's device reach each other and leaves
// what crosses to the path's own table; then the path, only when its description changed.

// rulesLater asks the rules goroutine for a rebuild.
func (ag *Agent) rulesLater() {
	select {
	case ag.rulesc <- struct{}{}:
	default:
	}
}

// rulesLoop runs for the life of the process once welcomed. Between rebuilds, every
// pathLookEvery, it reads the path's peers' handshakes (pathLook), which changes nothing; its
// timer is slower than the gateway's 0.5 s and the session's 50 ms.
func (ag *Agent) rulesLoop() {
	look := time.NewTicker(pathLookEvery)
	defer look.Stop()
	for {
		select {
		case <-ag.rulesc:
			if err := ag.rulesNow(); err != nil {
				ag.logf("rules: %v", err)
			}
		case <-look.C:
			ag.pathLook()
		}
	}
}

// rulesNow builds the table and loads it if it changed.
func (ag *Agent) rulesNow() error {
	ag.rulesMu.Lock()
	defer ag.rulesMu.Unlock()
	if ag.rulesOff {
		return nil
	}
	gw := ag.gatewayOut() // before the lock: it takes it
	pd, apply := ag.pathWanted(gw)
	dev := ""
	if pd != nil || pathDevice() {
		dev = nodepath.Device
	}
	text := ag.ruleset(gw, dev)
	if text != ag.rulesText {
		if err := netns.Apply(text); err != nil {
			return err
		}
		ag.rulesText = text
	}
	if apply {
		ag.pathApply(pd)
	}
	return nil
}

// ruleset is the table for the executions held now. dev is the path's device, or "" when the
// node has no path.
func (ag *Agent) ruleset(gw *netns.GatewayOut, dev string) string {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	var insts []netns.Instance
	var flows []netns.Flow
	live := func(x *exe) bool { return x.r != nil && !x.ended && x.r.Veth != "" }
	all := append([]*exe{}, ag.old...)
	for _, x := range ag.execs {
		all = append(all, x)
	}
	for _, x := range all {
		if !live(x) {
			continue
		}
		a6, _ := netip.ParseAddr(x.r.Address)
		a4, _ := netip.ParseAddr(x.r.IPv4)
		insts = append(insts, netns.Instance{Veth: x.r.Veth, Addr: a6, IPv4: a4})
	}
	for _, x := range ag.execs {
		if !live(x) {
			continue
		}
		from, _ := netip.ParseAddr(x.r.Address)
		for _, c := range x.a.Calls {
			to, err := netip.ParseAddr(c.Address)
			if err != nil {
				continue
			}
			veth := ""
			if y := ag.execs[c.Instance]; y != nil && live(y) {
				veth = y.r.Veth
			}
			for _, p := range portList(c.Ports) {
				flows = append(flows, netns.Flow{CallerVeth: x.r.Veth, CallerAddr: from, CalleeVeth: veth, CalleeAddr: to, Port: p})
			}
		}
	}
	return netns.Ruleset(insts, flows, gw, ag.outbound(live), ag.forward6Ours(), dev)
}

// outbound is the IPv4 outbound block for the executions held now. The caller holds ag.mu.
func (ag *Agent) outbound(live func(*exe) bool) *netns.Outbound {
	pool := ag.o.IPv4Pool.Masked()
	if !pool.IsValid() {
		return nil
	}
	o := &netns.Outbound{Pool: pool, Resolver: pool.Addr().Next(), Own: netns.OwnIPv4(), Guard: ag.forwardOurs()}
	allow, inet := ag.outsideAllowed(live)
	for _, a := range allow {
		o.Allow = append(o.Allow, netns.AllowOut{Veth: a.Veth, Prefix: a.Prefix, Port: a.Port})
	}
	for _, i := range inet {
		o.Internet = append(o.Internet, netns.InternetOut{Veth: i.Veth, Port: i.Port})
	}
	for _, x := range ag.execs {
		if !live(x) {
			continue
		}
		for _, d := range x.a.Outside {
			if d.Kind == "name" {
				o.DNS = append(o.DNS, x.r.Veth)
				break
			}
		}
	}
	return o
}

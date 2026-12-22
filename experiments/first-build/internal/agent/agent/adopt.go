//go:build linux

package agent

import (
	"encoding/json"
	"fmt"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/oldsj/k8s-nextgen/internal/agent/netns"
	"github.com/oldsj/k8s-nextgen/internal/agent/nodepath"
	"github.com/oldsj/k8s-nextgen/internal/agent/sandbox"
	"github.com/oldsj/k8s-nextgen/internal/agent/state"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// adoption is what the start-up read found, acted on after the first welcome.
type adoption struct {
	running, exited, dropped int
	booted                   []*state.Record // from a previous boot: ended after the welcome
	clean                    []*state.Record // preparing or dropped: cleaned up after the welcome
	again                    []*state.Record // preparing: its directory is removed, so it may start again
	waits                    []*exe          // running with a dead supervisor: supervise --wait after the welcome
}

// adoptRead is step 2 of "Adoption, when the agent starts". It only reads the machine: the
// executions it adopts are probed once, so the hello reports them ready, and their watchers
// start after the welcome.
func (ag *Agent) adoptRead() {
	ad := &adoption{}
	ag.adopt = ad
	recs, err := ag.d.Records()
	if err != nil {
		ag.logf("adoption: %v", err)
		return
	}
	for _, r := range recs {
		if r.Phase == state.Ended {
			continue
		}
		if ag.newBoot {
			// Left out of the hello's full inventory, so the server counts each as lost and the
			// controller places a new execution at once, as for a node that really restarted.
			// Marked finished: an assignment of it that arrives before that decision is not
			// started and not reported, so it is not counted as a failure.
			ad.booted = append(ad.booted, r)
			ag.finished[r.ID] = true
			continue
		}
		var a nodeproto.Assignment
		if len(r.Assignment) == 0 || json.Unmarshal(r.Assignment, &a) != nil {
			ad.clean = append(ad.clean, r) // not the agent's: try's, or unreadable
			continue
		}
		dir := ag.d.ExecDir(r.ID)
		e, _ := state.ReadExit(dir)
		st := ""
		if e == nil {
			st = ag.rs.State(r.ID)
		}
		x := ag.newExe(a, nil)
		x.r, x.adopted, x.startBoot = r, true, r.StartedBoot
		x.everReady, x.maxReadyMs, x.digest = r.EverReady, r.MaxReadyMs, r.Digest
		x.limit = r.Memory
		switch {
		case e != nil && r.Phase == state.Started:
			ad.exited++
			x.end(e, false, false)
		case r.Phase == state.Started && (st == "running" || supervised(r, dir)):
			ad.running++
			x.state = "running"
			m := sandbox.ReadMem(r.ID)
			// Kills before this agent saw the execution are counted from zero: the cgroup is new
			// with the execution.
			x.oomCount, x.peak = m.OOMKill, m.Peak
			if m.OOMKill > 0 {
				x.oomBoot = state.BootNanos()
			}
			x.probe()
			if !supervised(r, dir) {
				ad.waits = append(ad.waits, x)
			}
		case r.Phase == state.Preparing:
			ad.again = append(ad.again, r)
			continue
		default:
			ad.dropped++
			ad.clean = append(ad.clean, r)
			continue
		}
		ag.execs[a.Instance] = x
		ag.finished[r.ID] = true
	}
}

// afterWelcome is step 5: start the watchers, clean up what adoption dropped, remove orphans,
// and log the adoption.
func (ag *Agent) afterWelcome() {
	ad := ag.adopt
	if ad == nil {
		ad = &adoption{}
	}
	for _, x := range ad.waits {
		pid, start, err := sandbox.StartSupervisor(x.dir, true)
		if err != nil {
			ag.logf("%s: supervise --wait: %v", x.id, err)
			continue
		}
		x.r.SupervisorPID, x.r.SupervisorStart = pid, start
		ag.d.WriteRecord(x.r)
	}
	if ag.newBoot {
		ag.endBoot(ad.booted)
	}
	for _, r := range ad.clean {
		cleanup(ag.d, ag.rs, r)
	}
	for _, r := range ad.again {
		cleanup(ag.d, ag.rs, r)
		os.RemoveAll(ag.d.ExecDir(r.ID))
	}
	ag.mu.Lock()
	known := map[string]bool{}
	live := map[string]bool{}
	var xs []*exe
	for _, x := range ag.execs {
		known[x.id] = true
		live[x.r.NetNS], live[x.r.Veth] = true, true
		xs = append(xs, x)
	}
	ag.mu.Unlock()
	orphans := removeOrphans(ag.rs, known, live, nil)
	for _, x := range xs {
		if x.unclean {
			x.cleanup(x.r)
			close(x.done)
			continue
		}
		go x.run()
	}
	ag.logf("took back %d running, %d exited, %d dropped, %d orphans removed", ad.running, ad.exited, ad.dropped, orphans)
	ag.adopt = nil
}

// removeOrphans removes containers, namespaces, veths and cgroups with this stage's names that
// no live execution holds. say, when set, is told each one.
func removeOrphans(rs sandbox.Runsc, known, live map[string]bool, say func(string)) int {
	n := 0
	note := func(s string) {
		n++
		if say != nil {
			say(s)
		}
	}
	if ids, err := rs.List(); err == nil {
		for _, id := range ids {
			if !known[id] && rs.Delete(id) == nil {
				note("container " + id)
			}
		}
	}
	nss, veths := netns.Ours()
	for _, ns := range nss {
		if !live[ns] {
			netns.Teardown(ns, "ngh"+strings.TrimPrefix(ns, "ng-"))
			note("namespace " + ns)
		}
	}
	for _, v := range veths {
		if !live[v] {
			if _, err := os.Stat("/sys/class/net/" + v); err == nil {
				netns.Teardown("ng-"+strings.TrimPrefix(v, "ngh"), v)
				note("veth " + v)
			}
		}
	}
	for _, c := range sandbox.Cgroups() {
		if !known[c] && sandbox.RemoveCgroup(c) == nil {
			note("cgroup " + c)
		}
	}
	// A tenant's group left with no execution in it (sandbox.Group).
	for _, g := range sandbox.Groups() {
		if sandbox.RemoveGroup(g) == nil {
			note("cgroup " + g)
		}
	}
	// The secret values of an execution that is gone: its directory in the agent's ramfs.
	for _, id := range sandbox.SecretDirs() {
		if !known[id] && sandbox.RemoveSecrets(id) == nil {
			note("secrets of " + id)
		}
	}
	return n
}

// LiveMarker marks a machine whose instances matter (scripts/home-trial/install.sh --live).
// What removes instances wholesale refuses to run where it exists: `agent clean`,
// scripts/stage4.sh and scripts/stage4-vm.sh clean.
const LiveMarker = "/etc/nextgen/live"

// Clean is `nextgen agent clean`: it removes every container under the agent's runsc root,
// and every namespace, veth, cgroup and nft table with this stage's names. It prints each, then
// `removed N`. It reads no state directory, so run it with no agent running.
func Clean(runsc string) int {
	if _, err := os.Stat(LiveMarker); err == nil {
		fmt.Fprintf(os.Stderr, "nextgen agent clean: refusing: %s marks this machine live\n", LiveMarker)
		return ExitError
	}
	rs := sandbox.Runsc{Path: runsc, Root: sandbox.Root}
	if ids, err := rs.List(); err == nil {
		for _, id := range ids {
			rs.Kill(id, "KILL")
		}
	}
	n := removeOrphans(rs, map[string]bool{}, map[string]bool{}, func(s string) { fmt.Println("removed", s) })
	for _, f := range []family{fam4, fam6} {
		if f.unforward() { // before the table goes: its guard is what keeps other traffic from passing
			n++
			fmt.Printf("turned %s forwarding off, as the agent had turned it on\n", f.name)
		}
	}
	// The path between nodes: the device first, then its table (N0-i); the key stays with the
	// state directory, as the node's key does.
	removed, _, err := nodepath.Remove("")
	for _, r := range removed {
		n++
		fmt.Println("removed", r)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen agent clean:", err)
	}
	if netns.RemoveTable() {
		n++
		fmt.Println("removed nft table inet nextgen")
	}
	fmt.Printf("removed %d\n", n)
	return ExitOK
}

// hostSetup is the agent's change to the whole machine at a welcome: the node's address on
// nextgen0, and accept_ra 2 on the uplink when the kernel takes its router from router
// advertisements, so IPv6 forwarding (forward6) does not stop the uplink taking its route.
// The nft table is slice 6.
func hostSetup(node netip.Addr) error {
	if err := netns.NodeSetup(node); err != nil {
		return err
	}
	if up := uplink(); up != "" {
		p := "/proc/sys/net/ipv6/conf/" + up + "/accept_ra"
		if b, err := os.ReadFile(p); err == nil && strings.TrimSpace(string(b)) == "1" {
			if err := os.WriteFile(p, []byte("2"), 0o644); err != nil {
				return err
			}
		}
	}
	return nil
}

// A family's forwarding: the setting, and the marker that says the agent turned it on. The
// machine forwarded nothing of that family before, so the rules drop every forwarded packet of
// it that is not an instance's (the guard). The marker is under /run, so it lasts exactly as
// long as the setting: both go at a reboot.
//
// IPv4 is for the instances' outbound (C5). IPv6 is for calls between instances on one node:
// each instance has its own namespace and veth, so a call goes in on the caller's veth and out
// on the callee's, which the kernel forwards only with IPv6 forwarding on.
type family struct {
	name, setting, marker string
}

var (
	fam4 = family{"IPv4", "/proc/sys/net/ipv4/ip_forward", "/run/nextgen/ipv4-forwarding"}
	fam6 = family{"IPv6", "/proc/sys/net/ipv6/conf/all/forwarding", "/run/nextgen/ipv6-forwarding"}
)

func (f family) ours() bool {
	_, err := os.Stat(f.marker)
	return err == nil
}

func (ag *Agent) forwardOurs() bool  { return fam4.ours() }
func (ag *Agent) forward6Ours() bool { return fam6.ours() }

// forward turns a family's forwarding on, at a welcome. When it is off, the agent marks that it
// turns it on, loads the rules with the guard, and only then turns it on, so the machine never
// forwards other traffic of that family for a moment. When it is already on, the machine was
// forwarding before the agent: the agent leaves it, adds no guard, and never turns it off.
func (ag *Agent) forward(f family) error {
	b, err := os.ReadFile(f.setting)
	if err != nil {
		return err
	}
	if strings.TrimSpace(string(b)) == "1" && !f.ours() {
		return nil
	}
	if !f.ours() {
		if err := os.MkdirAll(filepath.Dir(f.marker), 0o755); err != nil {
			return err
		}
		if err := state.WriteFile(f.marker, []byte("turned on by the agent\n"), 0o600); err != nil {
			return err
		}
	}
	if err := ag.rulesNow(); err != nil {
		return err
	}
	return os.WriteFile(f.setting, []byte("1"), 0o644)
}

func (ag *Agent) forward4() error { return ag.forward(fam4) }
func (ag *Agent) forward6() error { return ag.forward(fam6) }

// unforward turns a family's forwarding off again if the agent turned it on: `agent clean` and
// a stop of everything. It runs before the table goes: the guard is what keeps other traffic
// from passing while the setting is on.
func (f family) unforward() bool {
	if !f.ours() {
		return false
	}
	if os.WriteFile(f.setting, []byte("0"), 0o644) != nil {
		return false
	}
	os.Remove(f.marker)
	return true
}

func unforward4() bool { return fam4.unforward() }
func unforward6() bool { return fam6.unforward() }

// uplink is the interface of the IPv6 default route, or "".
func uplink() string {
	out, err := exec.Command("ip", "-6", "route", "show", "default").Output()
	if err != nil {
		return ""
	}
	f := strings.Fields(string(out))
	for i := 0; i+1 < len(f); i++ {
		if f[i] == "dev" {
			return f[i+1]
		}
	}
	return ""
}

// supervised says whether the execution's supervisor lives. A record without the supervisor's
// PID (the agent died just after starting it) is matched by command line; the PID found is
// kept in memory, and written to the record after the welcome.
func supervised(r *state.Record, dir string) bool {
	if sandbox.SupervisorAlive(r) {
		return true
	}
	if pid, start, ok := sandbox.FindSupervisor(dir); ok {
		r.SupervisorPID, r.SupervisorStart = pid, start
		return true
	}
	return false
}

// bootFile holds the boot ID the state was written in.
const bootFile = "boot_id"

// bootCheck compares the boot ID with the one in the state. A state from another boot is a
// node restart: nothing from it is taken back. A state with no boot ID (a first start, or one
// from before boot IDs) is taken as this boot's.
func (ag *Agent) bootCheck() error {
	id, err := state.BootID(ag.o.BootIDFile)
	if err != nil {
		return err
	}
	ag.bootID = id
	p := filepath.Join(ag.o.Dir, bootFile)
	b, err := os.ReadFile(p)
	switch {
	case err == nil:
		if prev := strings.TrimSpace(string(b)); prev != id {
			ag.newBoot = true
			ag.logf("new boot: the state is from boot %s, this is boot %s", prev, id)
		}
		return nil
	case os.IsNotExist(err):
		return state.WriteFile(p, []byte(id+"\n"), 0o600)
	default:
		return err
	}
}

// endBoot ends every execution from a previous boot, after the welcome. After a real reboot
// none of them runs. One that still runs (the boot ID was replaced, or a kernel kept
// processes across a boot) is ended too, not taken back: the hello has already left it out,
// so the controller is placing a new execution, and its times are on another boot's clock.
// Its supervisor is killed first so it writes nothing more; then the container, namespace and
// cgroup go. The whole nft table goes, and the rules are written again from what runs now.
// The new boot ID is written last, so an agent that dies part way does all of it again.
func (ag *Agent) endBoot(recs []*state.Record) {
	for _, r := range recs {
		if sandbox.SupervisorAlive(r) {
			syscall.Kill(r.SupervisorPID, syscall.SIGKILL)
		} else if pid, _, ok := sandbox.FindSupervisor(ag.d.ExecDir(r.ID)); ok {
			syscall.Kill(pid, syscall.SIGKILL)
		}
		ag.rs.Kill(r.ID, "KILL")
		cleanup(ag.d, ag.rs, r)
	}
	ag.rulesMu.Lock()
	netns.RemoveTable()
	ag.rulesText = ""
	ag.rulesMu.Unlock()
	if err := state.WriteFile(filepath.Join(ag.o.Dir, bootFile), []byte(ag.bootID+"\n"), 0o600); err != nil {
		ag.logf("new boot: %v", err)
	}
	ag.logf("new boot: dropped %d executions from the previous boot (node restarted)", len(recs))
}

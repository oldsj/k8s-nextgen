package fakenode

import (
	"bufio"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/timing"
)

// The state directory's files.
const (
	fileIncarnation = "incarnation"
	fileBoot        = "boot"
	fileKey         = "key"
	fileLock        = "lock"
	fileInstances   = "instances.json"
	fileControl     = "control.log"
)

// state is instances.json.
type state struct {
	Instances []*record `json:"instances"`
	Died      bool      `json:"died"` // a +die modifier has fired in this directory
	// Ended is each instance's last ended execution, kept for its output after the next
	// generation starts (plans/home-cluster.md, 1.1), as the agent keeps its directory.
	Ended []*record `json:"ended"`
}

// Node is one fake node's simulation on its state directory, which it holds locked.
type Node struct {
	Dir         string
	Incarnation ident.ID
	Key         *ecdsa.PrivateKey // made in the directory on first use; it never leaves it
	Run         ident.ID          // new for each Open: this process's run identity
	Boot        ident.ID          // the pretend boot: kept in the directory until Reboot
	times       Times
	script      Script
	lock        *os.File
	st          state
	adopted     []Adopted
	events      []exitEvent
	ctlSize     int64
	last        map[ident.ID]string // each execution's signature at the last Changed
	dieAt       time.Time
	missing     map[ident.ID]string // volumes the last SyncVolumes found missing, with why
	backups     backupState         // the backup runs the node answers (backups.go)
}

// Adopted is an instance found in the state directory when the node opened.
type Adopted struct {
	Name       string
	Instance   ident.ID
	Generation int64
	Behaviour  string
	Age        time.Duration // since its execution was assigned
}

// TimesOf takes the fake node's built-in times from the settings in force.
func TimesOf(t timing.Settings) Times {
	return Times{PullMs: ms(t.FakePull), MinUpMs: ms(t.MinUp), ExitOnStartMs: ms(t.FakeExitOnStart)}
}

// Open takes the state directory: it makes it and its incarnation on first use, holds its lock
// with flock, and adopts every instance it holds. A second Open on a held directory fails at once.
func Open(dir string, script Script, t Times) (*Node, error) {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	lf, err := os.OpenFile(filepath.Join(dir, fileLock), os.O_CREATE|os.O_RDWR, 0o644)
	if err != nil {
		return nil, err
	}
	if err := syscall.Flock(int(lf.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lf.Close()
		if errors.Is(err, syscall.EWOULDBLOCK) {
			return nil, fmt.Errorf("state directory %s is held by another fake node", dir)
		}
		return nil, fmt.Errorf("lock %s: %v", dir, err)
	}
	lf.Truncate(0)
	fmt.Fprintf(lf, "%d\n", os.Getpid())
	n := &Node{Dir: dir, times: t, script: script, lock: lf, last: map[ident.ID]string{}, Run: ident.New()}
	if err := n.key(); err != nil {
		n.Close()
		return nil, err
	}
	if err := n.incarnation(); err != nil {
		n.Close()
		return nil, err
	}
	if err := n.boot(); err != nil {
		n.Close()
		return nil, err
	}
	if b, err := os.ReadFile(filepath.Join(dir, fileInstances)); err == nil {
		if err := json.Unmarshal(b, &n.st); err != nil {
			n.Close()
			return nil, fmt.Errorf("%s: %v", filepath.Join(dir, fileInstances), err)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		n.Close()
		return nil, err
	}
	now := time.Now()
	for _, r := range n.st.Instances {
		n.adopted = append(n.adopted, Adopted{Name: r.Assignment.Name, Instance: r.Assignment.Instance,
			Generation: r.Assignment.Generation, Behaviour: r.Behaviour, Age: now.Sub(r.Start)})
	}
	if err := n.readControl(); err != nil {
		n.Close()
		return nil, err
	}
	return n, nil
}

func (n *Node) incarnation() error {
	p := filepath.Join(n.Dir, fileIncarnation)
	b, err := os.ReadFile(p)
	if err == nil {
		n.Incarnation, err = ident.Parse(strings.TrimSpace(string(b)))
		if err != nil {
			return fmt.Errorf("%s: %v", p, err)
		}
		return nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	n.Incarnation = ident.New()
	return writeFile(p, []byte(n.Incarnation.String()+"\n"))
}

// boot loads the pretend boot identifier, or makes one on first use.
func (n *Node) boot() error {
	p := filepath.Join(n.Dir, fileBoot)
	b, err := os.ReadFile(p)
	if err == nil {
		n.Boot, err = ident.Parse(strings.TrimSpace(string(b)))
		if err != nil {
			return fmt.Errorf("%s: %v", p, err)
		}
		return nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	n.Boot = ident.New()
	return writeFile(p, []byte(n.Boot.String()+"\n"))
}

// Reboot pretends the node's machine restarted: a new boot identifier, and every execution
// gone with the old boot. The key and incarnation are kept, as on a real node.
func (n *Node) Reboot() error {
	n.Boot = ident.New()
	if err := writeFile(filepath.Join(n.Dir, fileBoot), []byte(n.Boot.String()+"\n")); err != nil {
		return err
	}
	n.st.Instances, n.adopted = nil, nil
	return n.save()
}

// key loads the node's key, or makes it on first use, mode 0600.
func (n *Node) key() error {
	p := filepath.Join(n.Dir, fileKey)
	b, err := os.ReadFile(p)
	if err == nil {
		n.Key, err = nodeproto.ParsePrivate(b)
		if err != nil {
			return fmt.Errorf("%s: %v", p, err)
		}
		return nil
	}
	if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	if n.Key, err = nodeproto.NewKey(); err != nil {
		return err
	}
	if b, err = nodeproto.MarshalPrivate(n.Key); err != nil {
		return err
	}
	if err := os.WriteFile(p+".tmp", b, 0o600); err != nil {
		return err
	}
	return os.Rename(p+".tmp", p)
}

// Forget deletes the key and the incarnation, as S0110 asks: the node was removed, and its
// next start joins as a new node.
func (n *Node) Forget() error {
	for _, f := range []string{fileKey, fileIncarnation} {
		if err := os.Remove(filepath.Join(n.Dir, f)); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	return nil
}

// Close releases the directory's lock. Instances keep their state in the directory.
func (n *Node) Close() error { return n.lock.Close() }

// Adopted lists the instances the directory held when the node opened.
func (n *Node) Adopted() []Adopted { return n.adopted }

// Held lists the assignments of the executions the node holds, stopped ones included.
func (n *Node) Held() []nodeproto.Assignment {
	var out []nodeproto.Assignment
	for _, r := range n.st.Instances {
		out = append(out, r.Assignment)
	}
	return out
}

// Assign applies the whole assignment set. An instance new to the node, or at a new
// generation, starts a new execution now. A held instance missing from the set is stopped at
// once. An execution already stopped before this set is dropped from the inventory.
func (n *Node) Assign(set []nodeproto.Assignment, now time.Time) error {
	want := map[ident.ID]nodeproto.Assignment{}
	for _, a := range set {
		want[a.Instance] = withoutValues(a)
	}
	var keep []*record
	for _, r := range n.st.Instances {
		a, ok := want[r.Assignment.Instance]
		switch {
		case !ok && r.StoppedAt != nil && r.StopSent:
			n.keepEnded(r, now)
			continue // stopped and reported under an earlier set: dropped
		case !ok && r.StoppedAt != nil:
			// stopped, but no report has shown it yet: kept until one does
		case !ok:
			t := now
			r.StoppedAt = &t
		case a.Generation != r.Assignment.Generation:
			n.keepEnded(r, now)
			r = n.start(a, now)
		default:
			r.Assignment = a // live fields
		}
		delete(want, a.Instance)
		keep = append(keep, r)
	}
	for _, a := range set {
		if w, ok := want[a.Instance]; ok {
			keep = append(keep, n.start(w, now)) // w, not a: a still holds the secrets' values
		}
	}
	slices.SortFunc(keep, func(x, y *record) int { return strings.Compare(x.Assignment.Name, y.Assignment.Name) })
	n.st.Instances = keep
	return n.save()
}

// withoutValues is a with each secret's values dropped and only their fields' names kept, and
// each declared file's content dropped. The fake node keeps its assignments in a file, so it
// keeps no secret's value.
func withoutValues(a nodeproto.Assignment) nodeproto.Assignment {
	a.Secrets = slices.Clone(a.Secrets)
	for i := range a.Secrets {
		vs := make([]nodeproto.SecretValue, len(a.Secrets[i].Values))
		for j, v := range a.Secrets[i].Values {
			vs[j] = nodeproto.SecretValue{Field: v.Field}
		}
		a.Secrets[i].Values = vs
	}
	// A declared file's content is not kept either: the fake node runs nothing, and its state
	// file would carry up to 512 KiB for each instance.
	a.Files = slices.Clone(a.Files)
	for i := range a.Files {
		a.Files[i].Content = nil
	}
	return a
}

func (n *Node) start(a nodeproto.Assignment, now time.Time) *record {
	r := &record{Assignment: a, Behaviour: n.script.Of(a.WorkloadName).Text, Start: now, Times: n.times}
	for _, at := range a.Volumes {
		if why := n.missing[at.Volume]; why != "" {
			r.MissingVolume, r.MissingError = at.Volume, why
			break
		}
	}
	return r
}

// StopAll stops every execution at once, as told by S0102, and returns how many were running.
func (n *Node) StopAll(now time.Time) (int, error) {
	k := 0
	for _, r := range n.st.Instances {
		if r.StoppedAt == nil {
			t := now
			r.StoppedAt = &t
			k++
		}
	}
	return k, n.save()
}

// Inventory is every execution the node holds, evaluated at now, in name order. It first
// applies any new lines of the control log.
func (n *Node) Inventory(now time.Time) []nodeproto.Execution {
	n.readControl()
	c := n.ctx()
	out := make([]nodeproto.Execution, 0, len(n.st.Instances))
	for _, r := range n.st.Instances {
		out = append(out, c.eval(r, now))
	}
	return out
}

// ctx is what evaluating a record needs: the control events read so far, and the running
// records by workload name.
func (n *Node) ctx() evalCtx {
	c := evalCtx{events: n.events, byName: map[string]*record{}}
	for _, r := range n.st.Instances {
		if r.StoppedAt == nil {
			c.byName[r.Assignment.WorkloadName] = r
		}
	}
	return c
}

// Changed gives the inventory at now, and whether any execution changed since the last call:
// its state, readiness, exit, pull error, ports or the set of executions itself. Durations that
// count up are not changes. A backup run that appears, changes or goes is a change too.
func (n *Node) Changed(now time.Time) ([]nodeproto.Execution, bool) {
	inv := n.Inventory(now)
	sig := map[ident.ID]string{}
	changed := n.backupsChanged()
	for _, e := range inv {
		s := signature(e)
		sig[e.Instance] = s
		if n.last[e.Instance] != s {
			changed = true
		}
	}
	if len(sig) != len(n.last) {
		changed = true
	}
	n.last = sig
	return inv, changed
}

func signature(e nodeproto.Execution) string {
	x := e
	x.UpMs, x.ReadyForMs, x.MaxReadyForMs, x.Output = 0, 0, 0, nil
	b, _ := json.Marshal(x)
	return string(b)
}

// Sent tells the node a report carrying inv went out at now. The first one that shows an
// instance with a +die modifier ready arms the node's death, once per directory.
func (n *Node) Sent(inv []nodeproto.Execution, now time.Time) {
	for _, e := range inv {
		if r := n.record(e.Instance); r != nil && r.StoppedAt != nil && e.State == "stopped" && !r.StopSent {
			r.StopSent = true
			n.save()
		}
	}
	if n.st.Died || !n.dieAt.IsZero() {
		return
	}
	for _, e := range inv {
		r := n.record(e.Instance)
		if r == nil || !e.Ready {
			continue
		}
		if b, err := ParseBehaviour(r.Behaviour); err == nil && b.HasDie {
			n.dieAt = now.Add(b.Die)
			return
		}
	}
}

// DieDue says whether the node should now exit with no goodbye. It records the death in the
// directory first, so a restarted node does not die again.
func (n *Node) DieDue(now time.Time) bool {
	if n.dieAt.IsZero() || now.Before(n.dieAt) {
		return false
	}
	n.st.Died = true
	n.save()
	return true
}

func (n *Node) record(id ident.ID) *record {
	for _, r := range n.st.Instances {
		if r.Assignment.Instance == id {
			return r
		}
	}
	return nil
}

// Behaviour gives the behaviour an instance runs, as recorded when its execution started.
func (n *Node) Behaviour(id ident.ID) string {
	if r := n.record(id); r != nil {
		return r.Behaviour
	}
	return ""
}

func (n *Node) save() error {
	b, err := json.MarshalIndent(n.st, "", "  ")
	if err != nil {
		return err
	}
	return writeFile(filepath.Join(n.Dir, fileInstances), b)
}

// writeFile replaces a file by rename. It does not sync: the fake node's state must survive the
// process, not the machine.
func writeFile(p string, b []byte) error {
	tmp := p + ".tmp"
	if err := os.WriteFile(tmp, b, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, p)
}

// readControl reads control.log again when it has grown. Each line is
// "exit WORKLOAD CODE WALLTIME", the wall time in RFC 3339 with nanoseconds.
func (n *Node) readControl() error {
	p := filepath.Join(n.Dir, fileControl)
	fi, err := os.Stat(p)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if fi.Size() == n.ctlSize {
		return nil
	}
	f, err := os.Open(p)
	if err != nil {
		return err
	}
	defer f.Close()
	var evs []exitEvent
	sc := bufio.NewScanner(f)
	for line := 1; sc.Scan(); line++ {
		w := strings.Fields(sc.Text())
		if len(w) == 0 {
			continue
		}
		if len(w) != 4 || w[0] != "exit" {
			return fmt.Errorf("%s:%d: want exit WORKLOAD CODE TIME", p, line)
		}
		code, err1 := strconv.Atoi(w[2])
		at, err2 := time.Parse(time.RFC3339Nano, w[3])
		if err1 != nil || err2 != nil {
			return fmt.Errorf("%s:%d: want exit WORKLOAD CODE TIME", p, line)
		}
		evs = append(evs, exitEvent{Workload: w[1], Code: code, At: at})
	}
	n.events, n.ctlSize = evs, fi.Size()
	return sc.Err()
}

// AppendExit appends "exit WORKLOAD CODE TIME" to the directory's control log. A running fake
// node applies it at its next tick, and a stopped one when it next opens, as having happened at.
// It needs no lock: each line is one append.
func AppendExit(dir, workload string, code int, at time.Time) error {
	if workload == "" || strings.ContainsAny(workload, " \t\n") {
		return fmt.Errorf("workload %q is not a workload name", workload)
	}
	if _, err := os.Stat(filepath.Join(dir, fileIncarnation)); err != nil {
		return fmt.Errorf("%s is not a fake node's state directory: %v", dir, err)
	}
	f, err := os.OpenFile(filepath.Join(dir, fileControl), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	if _, err := fmt.Fprintf(f, "exit %s %d %s\n", workload, code, at.UTC().Format(time.RFC3339Nano)); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

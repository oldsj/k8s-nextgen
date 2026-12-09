//go:build linux

package agent

import (
	"fmt"
	"path/filepath"
	"sort"
	"sync"

	"github.com/oldsj/k8s-nextgen/internal/agent/volume"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
)

// vols keeps the node's volumes (protocol version 4). The Assign's set is applied in the
// background, and an execution that attaches a volume makes and mounts it itself before it
// starts, so the two meet under one lock. Mounts stay in place across an agent restart and
// are re-used; after a boot they are mounted again by the first execution or the first set.
type vols struct {
	ag  *Agent
	lvm volume.LVM

	op sync.Mutex // one LVM or mount operation at a time

	mu    sync.Mutex
	want  map[ident.ID]nodeproto.Volume
	state map[ident.ID]volState // what the node holds, as last seen
	kick  chan struct{}
}

type volState struct {
	state string // "made", "missing" or "aside"
	err   string
}

func newVols(ag *Agent) *vols {
	v := &vols{ag: ag, lvm: volume.LVM{VG: ag.o.VolumeGroup}, want: map[ident.ID]nodeproto.Volume{},
		state: map[ident.ID]volState{}, kick: make(chan struct{}, 1)}
	return v
}

// dir is where a volume is mounted on the node.
func (v *vols) dir(id ident.ID) string { return filepath.Join(v.ag.o.Dir, "volumes", id.String()) }

// scan records what the group already holds, for the first reports.
func (v *vols) scan() {
	if v.lvm.VG == "" || v.lvm.Check() != nil {
		return
	}
	active, aside, err := v.lvm.List()
	if err != nil {
		return
	}
	v.mu.Lock()
	defer v.mu.Unlock()
	for _, s := range active {
		if id, err := ident.Parse(s); err == nil {
			v.state[id] = volState{state: "made"}
		}
	}
	for _, s := range aside {
		if id, err := ident.Parse(s); err == nil {
			v.state[id] = volState{state: "aside"}
		}
	}
}

// set takes the Assign's volumes and applies them in the background.
func (v *vols) set(all []nodeproto.Volume) {
	v.mu.Lock()
	v.want = map[ident.ID]nodeproto.Volume{}
	for _, x := range all {
		v.want[x.ID] = x
	}
	v.mu.Unlock()
	select {
	case v.kick <- struct{}{}:
	default:
	}
}

func (v *vols) loop() {
	for range v.kick {
		v.mu.Lock()
		var list []nodeproto.Volume
		for _, x := range v.want {
			list = append(list, x)
		}
		v.mu.Unlock()
		sort.Slice(list, func(i, j int) bool { return list[i].ID.String() < list[j].ID.String() })
		for _, x := range list {
			if x.State == "aside" {
				v.aside(x)
			} else {
				v.ready(x.ID)
			}
		}
	}
}

func (v *vols) record(id ident.ID, s volState) {
	v.mu.Lock()
	old := v.state[id]
	v.state[id] = s
	v.mu.Unlock()
	if old != s {
		v.ag.poke()
	}
}

// ready makes and mounts a volume and returns the directory to pass into the sandbox. The
// error is one line a person can act on.
func (v *vols) ready(id ident.ID) (string, error) {
	v.mu.Lock()
	x, ok := v.want[id]
	v.mu.Unlock()
	if !ok || x.State != "active" {
		err := fmt.Errorf("volume %s is not among this node's active volumes", id)
		v.record(id, volState{state: "missing", err: err.Error()})
		return "", err
	}
	v.op.Lock()
	defer v.op.Unlock()
	dev, err := v.lvm.Ensure(id.String(), x.SizeBytes)
	if err == nil {
		var data string
		was := volume.Mounted(v.dir(id))
		if data, err = volume.Mount(dev, v.dir(id)); err == nil {
			if !was {
				v.ag.logf("volume %s (%s): mounted", x.Name, id) // after a boot, before its instance starts
			}
			v.record(id, volState{state: "made"})
			return data, nil
		}
	}
	v.ag.logf("volume %s (%s): %v", x.Name, id, err)
	v.record(id, volState{state: "missing", err: err.Error()})
	return "", err
}

// aside unmounts a deleted volume and renames its logical volume. An instance still running
// with it keeps the mount busy; the next set tries again.
func (v *vols) aside(x nodeproto.Volume) {
	v.mu.Lock()
	done := v.state[x.ID].state == "aside"
	v.mu.Unlock()
	if done || v.lvm.VG == "" {
		return
	}
	v.op.Lock()
	err := v.lvm.Aside(x.ID.String(), v.dir(x.ID))
	v.op.Unlock()
	if err != nil {
		v.ag.logf("volume %s (%s): setting aside: %v", x.Name, x.ID, err)
		return
	}
	v.ag.logf("volume %s (%s) set aside as %s/%s%s", x.Name, x.ID, v.lvm.VG, volume.AsidePrefix, x.ID)
	v.record(x.ID, volState{state: "aside"})
}

// reports is every volume the node holds or was asked for and could not make; the caller
// holds ag.mu, which says which volumes a running instance has.
func (v *vols) reports(attached map[ident.ID]bool) []nodeproto.VolumeReport {
	v.mu.Lock()
	defer v.mu.Unlock()
	out := []nodeproto.VolumeReport{}
	for id, s := range v.state {
		r := nodeproto.VolumeReport{Volume: id, State: s.state, Error: s.err}
		if s.state == "made" && attached[id] {
			r.State = "attached"
		}
		out = append(out, r)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Volume.String() < out[j].Volume.String() })
	return out
}

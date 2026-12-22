//go:build linux

package agent

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/agent/state"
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

	noGroup bool // the group was not there at the last try: logged once until it is

	labelled map[ident.ID]string // the label last written or found on each volume, "name fs"; under op

	retry    map[ident.ID]bool // a try again is pending for the volume (retryLater)
	roomSaid map[ident.ID]bool // the volume's lack of room is logged, until it is made
}

// volRetry is how often the agent tries again to make a volume it cannot make yet: while its
// group is not there (after a boot), and while the group has too little free room for it.
const volRetry = 2 * time.Second

// noRoomError is a volume to be made whose logical volume is not there, in a group with less
// free room than its size: nothing is made, and the agent tries again every volRetry.
type noRoomError struct {
	vg         string
	free, need int64
}

func (e *noRoomError) Error() string {
	return fmt.Sprintf("no room to make it: the volume group %s has %d MiB free, and the volume needs %d MiB; nothing was made, and this node tries again every %s until there is room",
		e.vg, e.free>>20, (e.need+1<<20-1)>>20, volRetry)
}

// roomFor is nil when the group has the room to make the volume x, else a *noRoomError. When
// the free room cannot be read it is nil, and lvcreate says what is wrong.
func (v *vols) roomFor(x nodeproto.Volume) error {
	free, err := v.lvm.Free()
	if err != nil || free >= x.SizeBytes {
		return nil
	}
	return &noRoomError{vg: v.lvm.VG, free: free, need: x.SizeBytes}
}

// noRoom says whether err is a volume not made for lack of room: the check before (roomFor), or
// lvcreate's own refusal, as when the room went to something else between the two or LVM's
// rounding up to its extent took more than was free.
func noRoom(err error) bool {
	var nr *noRoomError
	return errors.As(err, &nr) || err != nil && strings.Contains(err.Error(), "insufficient free space")
}

// retryLater tries again to make the volume id in volRetry, once at a time for each volume,
// while the Assign holds it active and it is not made (plans/one-application.md, "Build log: R,
// the check and its fix"). Without it a volume not made for lack of room was tried again only at
// the next Assign that changed, or the agent's next start: a restore waited, its workloads held,
// after room was made.
func (v *vols) retryLater(id ident.ID) {
	v.mu.Lock()
	pending := v.retry[id]
	v.retry[id] = true
	v.mu.Unlock()
	if pending {
		return
	}
	time.AfterFunc(volRetry, func() {
		v.mu.Lock()
		delete(v.retry, id)
		x, in := v.want[id]
		made := v.state[id].state == "made"
		v.mu.Unlock()
		if in && x.State == "active" && !made {
			v.ready(id)
		}
	})
}

type volState struct {
	state string // "made", "missing" or "aside"
	err   string
}

func newVols(ag *Agent) *vols {
	v := &vols{ag: ag, lvm: volume.LVM{VG: ag.o.VolumeGroup}, want: map[ident.ID]nodeproto.Volume{},
		state: map[ident.ID]volState{}, kick: make(chan struct{}, 1), labelled: map[ident.ID]string{},
		retry: map[ident.ID]bool{}, roomSaid: map[ident.ID]bool{}}
	return v
}

// dir is where a volume is mounted on the node.
func (v *vols) dir(id ident.ID) string { return filepath.Join(v.ag.o.Dir, "volumes", id.String()) }

// made is the agent's record of a volume it made: written, and synced, once the volume's
// filesystem is first mounted. A volume with a record is never made again, empty, under the
// same id, whatever the Assign says: if it is gone it is reported missing.
type made struct {
	VG     string    `json:"vg"`
	FSUUID string    `json:"fs_uuid"`
	At     time.Time `json:"at"`
}

func (v *vols) recordPath(id ident.ID) string {
	return filepath.Join(v.ag.o.Dir, "volume-records", id.String()+".json")
}

// mkdirSynced makes dir, if it is not there, and syncs its parent so the entry survives a cut.
func mkdirSynced(dir string) error {
	if _, err := os.Stat(dir); err == nil {
		return nil
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	p, err := os.Open(filepath.Dir(dir))
	if err != nil {
		return err
	}
	defer p.Close()
	return p.Sync()
}

func (v *vols) readMade(id ident.ID) (made, bool) {
	var m made
	b, err := os.ReadFile(v.recordPath(id))
	if err != nil || json.Unmarshal(b, &m) != nil {
		return made{}, false
	}
	return m, true
}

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
	if s.state == "made" {
		delete(v.roomSaid, id)
	}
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
	// A volume may be made, and formatted, only when the control plane says it is new
	// (existing false: never reported made, or its loss acknowledged with volume replace
	// --empty). Told it exists, the agent never makes it: a missing logical volume, a blank
	// one, or a filesystem other than the one it recorded making is reported missing. The
	// agent's record is the second line of defence: it holds the filesystem's UUID, which
	// the control plane does not know.
	v.mu.Lock()
	if v.noGroup && v.lvm.Check() == nil {
		v.noGroup = false
		v.ag.logf("volume group %s: there; making volumes ready", v.lvm.VG)
	}
	v.mu.Unlock()
	rec, wasMade := v.readMade(id)
	create := !x.Existing
	uuid := rec.FSUUID
	if create {
		uuid = "" // new, or a loss acknowledged: what was recorded no longer binds
	}
	var err error
	// A volume made from a backup (restore.go; plans/lose-the-machine.md, L5). A logical volume
	// that carries the mark of a restore is half made: it is made again only under a restore
	// order, and is otherwise not a volume. Under an order, one that is there unmarked must have
	// been made from a backup: nothing else stands in for it.
	marks, err := v.lvm.Marks(id.String())
	restore := err == nil && create && x.Restore != nil && (!marks.Exists || marks.Restoring != "")
	// A volume to be made whose logical volume is not there needs its size free in the group.
	// Without it nothing is made, the target is not asked, and the agent tries again (retryLater).
	var room error
	if err == nil && create && !marks.Exists && v.lvm.VG != "" {
		room = v.roomFor(x)
	}
	switch {
	case err != nil:
	case restore && room != nil:
		// The restore is not begun. Its run says why, so the volume's backup record and the
		// wait of `volume restore` carry the words.
		err = room
		v.ag.restoreSet(nodeproto.BackupRun{Volume: id, Run: x.Restore.Run, Order: "restore", State: "failed", Error: room.Error()})
	case restore:
		var data string
		if data, err = v.restoreReady(x); err == nil {
			dev := v.lvm.Dev(id.String())
			fs := volume.FSUUID(dev)
			m := made{VG: v.lvm.VG, FSUUID: fs, At: time.Now().UTC()}
			if err = mkdirSynced(filepath.Dir(v.recordPath(id))); err == nil {
				err = state.WriteJSON(v.recordPath(id), m)
			}
			if err == nil {
				v.labelled[id] = x.Name + " " + fs
				v.ag.logf("volume %s (%s): made from a backup, labelled and mounted", x.Name, id)
				v.record(id, volState{state: "made"})
				return data, nil
			}
			err = fmt.Errorf("recording volume %s as made: %v", id, err)
		}
	case marks.Restoring != "":
		err = fmt.Errorf("the logical volume %s/%s%s was being made from a backup (run %s) and the restore did not finish; it is not a volume, "+
			"and nothing is started on it: the restore order makes it again, or set it aside by hand (lvrename %s %s%s %s%s)",
			v.lvm.VG, volume.Prefix, id, marks.Restoring, v.lvm.VG, volume.Prefix, id, volume.AsidePrefix, id)
	case create && x.Restore != nil && marks.From == "":
		err = fmt.Errorf("the logical volume %s/%s%s is there and was not made from a backup; it is not restored over, and nothing is started on it in place of the backup: "+
			"set it aside by hand (lvrename %s %s%s %s%s)", v.lvm.VG, volume.Prefix, id, v.lvm.VG, volume.Prefix, id, volume.AsidePrefix, id)
	}
	if err == nil && create {
		// Never an empty volume beside labelled data of the same name (plans/recoverable.md,
		// A1): with a candidate the agent adopts it, given leave and every check passed, or
		// makes nothing and reports the volume missing with the reason.
		var got *volume.LV
		if got, err = v.lvm.Beside(volume.Want{ID: id.String(), Name: x.Name, Size: x.SizeBytes}, v.claimed(), v.ag.adoptable(x.Name), v.ag.attachedVolumes()); err == nil && got != nil {
			v.ag.logf("volume %s (%s): adopted %s by leave of --adopt-volume: old identity %s, new identity %s, filesystem %s",
				x.Name, id, got.Path(), got.ID, id, got.FSUUID)
			create, uuid = false, got.FSUUID // from here the existing path: mounted as it is, never formatted
		} else if err == nil && room != nil {
			err = room
		}
	}
	var dev string
	if err == nil {
		dev, err = v.lvm.Ensure(id.String(), x.SizeBytes, create)
	}
	if err == nil {
		var data string
		was := volume.Mounted(v.dir(id))
		uid, gid := -1, -1 // the root of a volume made now is owned by its workload's user
		if u, g, ok := nodeproto.ParseUser(x.Owner); ok {
			uid, gid = u, g
		}
		if data, err = volume.MountOwned(dev, v.dir(id), create, uuid, uid, gid); err == nil {
			if !was {
				v.ag.logf("volume %s (%s): mounted", x.Name, id) // after a boot, before its instance starts
			}
			fs := volume.FSUUID(dev)
			if !wasMade || fs != rec.FSUUID {
				if wasMade {
					v.ag.logf("volume %s (%s): made again empty, as the control plane says it is new; the record of %s is replaced",
						x.Name, id, rec.At.Format(time.RFC3339))
				}
				m := made{VG: v.lvm.VG, FSUUID: fs, At: time.Now().UTC()}
				if err = mkdirSynced(filepath.Dir(v.recordPath(id))); err == nil {
					err = state.WriteJSON(v.recordPath(id), m)
				}
				if err != nil {
					err = fmt.Errorf("recording volume %s as made: %v", id, err)
				}
			}
			if err == nil {
				v.label(id, x.Name, fs)
				v.record(id, volState{state: "made"})
				return data, nil
			}
		}
	}
	if errors.Is(err, volume.ErrNoGroup) {
		// Not there yet, after a boot, or not at all: not ready. The volume is not reported
		// missing for it, and is tried again in 2 s.
		v.mu.Lock()
		first := !v.noGroup
		v.noGroup = true
		v.mu.Unlock()
		if first {
			v.ag.logf("volume %s (%s): waiting: %v", x.Name, id, err)
		}
		time.AfterFunc(volRetry, func() {
			select {
			case v.kick <- struct{}{}:
			default:
			}
		})
		return "", err
	}
	if noRoom(err) {
		var nr *noRoomError
		if !errors.As(err, &nr) {
			err = fmt.Errorf("%v; this node tries again every %s until there is room", err, volRetry)
		}
		v.mu.Lock()
		said := v.roomSaid[id]
		v.roomSaid[id] = true
		v.mu.Unlock()
		if !said {
			v.ag.logf("volume %s (%s): waiting: %v", x.Name, id, err)
		}
		v.record(id, volState{state: "missing", err: err.Error()})
		v.retryLater(id)
		return "", err
	}
	v.ag.logf("volume %s (%s): %v", x.Name, id, err)
	v.record(id, volState{state: "missing", err: err.Error()})
	return "", err
}

// claimed is the identity of every volume in the Assign, whatever its state: none of them is a
// candidate for adoption.
func (v *vols) claimed() map[string]bool {
	v.mu.Lock()
	defer v.mu.Unlock()
	out := map[string]bool{}
	for id := range v.want {
		out[id.String()] = true
	}
	return out
}

// label writes the volume's name and its filesystem's UUID on its logical volume, if they are
// not there (plans/recoverable.md, A1). It runs each time a volume is made ready, so volumes
// made before are labelled at the first start of an agent that labels; once done for a name and
// a filesystem it is not asked of LVM again in this process. A failure is logged, and the
// volume is ready all the same: the label is evidence for a later store, not a condition now.
// The caller holds v.op.
func (v *vols) label(id ident.ID, name, fs string) {
	key := name + " " + fs
	if v.labelled[id] == key {
		return
	}
	changed, err := v.lvm.Label(id.String(), name, fs)
	if err != nil {
		v.ag.logf("volume %s (%s): %v", name, id, err)
		return
	}
	v.labelled[id] = key
	if changed {
		v.ag.logf("volume %s (%s): labelled %s%s, %s%s", name, id, volume.TagName, name, volume.TagFS, fs)
	}
}

// adoptable says the agent was given leave to adopt the volume called name (--adopt-volume).
func (ag *Agent) adoptable(name string) bool {
	for _, n := range ag.o.AdoptVolumes {
		if n == name {
			return true
		}
	}
	return false
}

// attachedVolumes is the identity of every volume a running instance on this node attaches.
func (ag *Agent) attachedVolumes() map[string]bool {
	ag.mu.Lock()
	defer ag.mu.Unlock()
	out := map[string]bool{}
	xs := append([]*exe{}, ag.old...)
	for _, x := range ag.execs {
		xs = append(xs, x)
	}
	for _, x := range xs {
		if x.state == "running" {
			for _, a := range x.a.Volumes {
				out[a.Volume.String()] = true
			}
		}
	}
	return out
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

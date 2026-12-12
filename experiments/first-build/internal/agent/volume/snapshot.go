//go:build linux

package volume

// A volume's snapshot for the length of one backup run (plans/lose-the-machine.md, L3). It is an
// LVM snapshot of the volume's thick logical volume: copy-on-write, so while it stands the
// first write to each region of the volume copies that region into the snapshot's own space.
// lvcreate suspends the device to take it, and the suspend freezes the mounted filesystem
// first, so the snapshot is the filesystem as a power cut at that instant would leave it, with
// its journal flushed: what an application wrote and did not sync may be missing, as after a
// cut, and Postgres replays its own log over it.
//
// The snapshot's name is "ngsnap-<id>". It does not start with Prefix, so List, Inventory and
// the candidate rule never see it. It is mounted read-only, never formatted and never written
// by the build, and removed at the end of the run, or at the next start of the agent after a
// kill (CleanSnapshots).

import (
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"
)

// SnapPrefix names a volume's snapshot: SnapPrefix + the volume's identity.
const SnapPrefix = "ngsnap-"

// SnapMin is the least room a snapshot is given; a tenth of the volume's size when that is more.
const SnapMin = 64 << 20

// SnapNeed is the room a snapshot of a volume of size bytes takes in the group while it
// stands: a tenth of the size, at least SnapMin, rounded up to 4 MiB, LVM's default extent.
func SnapNeed(size int64) int64 {
	n := size / 10
	if n < SnapMin {
		n = SnapMin
	}
	const ext = 4 << 20
	return (n + ext - 1) / ext * ext
}

// NoRoomError is a group without the room for a snapshot: both figures, in bytes.
type NoRoomError struct {
	VG         string
	Free, Need int64
	Size       int64 // the volume's
}

func (e *NoRoomError) Error() string {
	return fmt.Sprintf("no room for a snapshot: the volume group %s has %d bytes free, and a snapshot of this volume needs %d "+
		"(a tenth of its %d bytes, at least %d); nothing was changed: free room in the group, or make it larger",
		e.VG, e.Free, e.Need, e.Size, int64(SnapMin))
}

// Free is the group's free room in bytes.
func (l LVM) Free() (int64, error) {
	out, err := run("vgs", "--noheadings", "--units", "b", "--nosuffix", "-o", "vg_free", l.VG)
	if err != nil {
		return 0, err
	}
	return strconv.ParseInt(strings.TrimSpace(out), 10, 64)
}

// SnapDev is the device path of a volume's snapshot.
func (l LVM) SnapDev(id string) string { return "/dev/" + l.VG + "/" + SnapPrefix + id }

// Size is the volume's logical volume's size in bytes, or an error when it is not there.
func (l LVM) Size(id string) (int64, error) {
	n, err := l.size(Prefix + id)
	if err == nil && n < 0 {
		err = fmt.Errorf("%w: the logical volume %s/%s%s is not in the group", ErrGone, l.VG, Prefix, id)
	}
	return n, err
}

// Snapshot takes a snapshot of the volume id and returns its device. With too little room in
// the group it makes nothing and returns a *NoRoomError. A snapshot of the volume already there
// is an error: the caller removes a left one first (CleanSnapshots).
func (l LVM) Snapshot(id string) (string, error) {
	if err := l.Check(); err != nil {
		return "", err
	}
	size, err := l.Size(id)
	if err != nil {
		return "", err
	}
	if have, err := l.size(SnapPrefix + id); err != nil {
		return "", err
	} else if have >= 0 {
		return "", fmt.Errorf("a snapshot of this volume is there already (%s/%s%s): another run holds it, or a run was cut", l.VG, SnapPrefix, id)
	}
	need := SnapNeed(size)
	free, err := l.Free()
	if err != nil {
		return "", err
	}
	if free < need {
		return "", &NoRoomError{VG: l.VG, Free: free, Need: need, Size: size}
	}
	if _, err := run("lvcreate", "-q", "-y", "--snapshot", "-L", strconv.FormatInt(need, 10)+"b", "-n", SnapPrefix+id, l.VG+"/"+Prefix+id); err != nil {
		return "", fmt.Errorf("taking a snapshot of %s/%s%s: %v", l.VG, Prefix, id, err)
	}
	dev := l.SnapDev(id)
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(dev); err == nil {
			return dev, nil
		}
		if i == 0 {
			run("udevadm", "settle", "--timeout=5")
		}
		time.Sleep(100 * time.Millisecond)
	}
	return dev, fmt.Errorf("%s did not appear (udev)", dev)
}

// SnapshotFilled says the snapshot ran out of its room while it stood. LVM then marks it
// invalid, and what is read from it is not the volume at the instant it was taken.
func (l LVM) SnapshotFilled(id string) (bool, error) {
	out, err := run("lvs", "--noheadings", "-o", "lv_attr,snap_percent", l.VG+"/"+SnapPrefix+id)
	if err != nil {
		return false, err
	}
	f := strings.Fields(out)
	if len(f) == 0 {
		return false, fmt.Errorf("lvs said nothing of %s/%s%s", l.VG, SnapPrefix, id)
	}
	// lv_attr's fifth character is the state: "I" for an invalid snapshot.
	if a := f[0]; len(a) >= 5 && a[4] == 'I' {
		return true, nil
	}
	if len(f) > 1 {
		if p, err := strconv.ParseFloat(strings.TrimSuffix(f[1], "%"), 64); err == nil && p >= 100 {
			return true, nil
		}
	}
	return false, nil
}

// RemoveSnapshot removes the volume's snapshot, if it is there.
func (l LVM) RemoveSnapshot(id string) error {
	if have, err := l.size(SnapPrefix + id); err != nil || have < 0 {
		return err
	}
	_, err := run("lvremove", "-q", "-y", l.VG+"/"+SnapPrefix+id)
	return err
}

// Snapshots is the identity of every volume with a snapshot in the group.
func (l LVM) Snapshots() ([]string, error) {
	out, err := run("lvs", "--noheadings", "-o", "lv_name", l.VG)
	if err != nil {
		return nil, err
	}
	var ids []string
	for _, f := range strings.Fields(out) {
		if strings.HasPrefix(f, SnapPrefix) {
			ids = append(ids, strings.TrimPrefix(f, SnapPrefix))
		}
	}
	return ids, nil
}

// MountRO mounts a snapshot read-only at dir, which it makes. The snapshot's filesystem has the
// volume's UUID; ext4 mounts it beside the volume all the same.
func MountRO(dev, dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if got := mountedAt(dir); got != "" {
		return fmt.Errorf("%s has a device mounted already (%s)", dir, got)
	}
	if _, err := run("mount", "-t", "ext4", "-o", "ro,nodev,nosuid,noexec,noatime", dev, dir); err != nil {
		return fmt.Errorf("mounting the snapshot read-only: %v", err)
	}
	return nil
}

// Unmount unmounts whatever is mounted at dir, if anything, and removes the empty directory.
func Unmount(dir string) error {
	if mountedAt(dir) != "" {
		if _, err := run("umount", dir); err != nil {
			return err
		}
	}
	os.Remove(dir)
	return nil
}

// MountsUnder is every mount point at or below dir, the deepest first.
func MountsUnder(dir string) []string {
	out, err := run("findmnt", "-rn", "-o", "TARGET")
	if err != nil {
		return nil
	}
	var ms []string
	for _, t := range strings.Split(out, "\n") {
		t = strings.TrimSpace(t)
		if t == dir || strings.HasPrefix(t, dir+"/") {
			ms = append(ms, t)
		}
	}
	for i, j := 0, len(ms)-1; i < j; i, j = i+1, j-1 {
		ms[i], ms[j] = ms[j], ms[i]
	}
	return ms
}
